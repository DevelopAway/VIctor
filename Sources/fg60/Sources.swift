import CoreAudio
import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

struct Fail: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

private let captureQueue = DispatchQueue(label: "fg60.capture", qos: .userInteractive)

// MARK: Window (PS Remote Play, chiaki-ng, any other window)

final class WindowSource: NSObject, SCStreamOutput, SCStreamDelegate {
    private var stream: SCStream?
    private let onFrame: (CVPixelBuffer) -> Void

    init(onFrame: @escaping (CVPixelBuffer) -> Void) { self.onFrame = onFrame }

    static func windows() async throws -> [SCWindow] {
        try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false).windows
            .filter { $0.frame.width >= 320 && $0.frame.height >= 180 && $0.owningApplication != nil
                && $0.owningApplication?.processID != getpid() }  // never fg60's own window
    }

    static func describe(_ w: SCWindow) -> String {
        "\(w.owningApplication?.applicationName ?? "?") — \(w.title ?? "") (\(Int(w.frame.width))x\(Int(w.frame.height)))"
    }

    private let config = SCStreamConfiguration()
    private var windowID: CGWindowID = 0
    private var size = CGSize.zero  // the captured window's size the crop was made for
    private var cropTitleBar: Double?, underTitleBar = false
    private var follow: DispatchSourceTimer?  // made on success only: releasing a never-started timer traps

    /// Whether the captured window is (mostly) on this screen.
    func isOn(_ screen: NSScreen?) -> Bool {
        guard let screen, let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]])?.first,
              let bounds = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds) else { return true }
        // CG window bounds count from the top left of the main display, NSScreen frames from its bottom left.
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let centre = CGPoint(x: frame.midX, y: mainHeight - frame.midY)
        return screen.frame.contains(centre)
    }

    /// Only the video: the largest centred 16:9 area below the title bar. Players letterbox the picture
    /// inside their window, and bars or a title bar in the capture would shrink the output.
    private func crop(for size: CGSize) -> CGRect {
        // PS Remote Play draws under its own title bar and centres the video in the whole window
        // (measured: with 28 the crop sat 14 points too low). Other players get the standard 28.
        let fullscreen = NSScreen.screens.contains { $0.frame.size == size }
        let bar = cropTitleBar ?? (fullscreen || underTitleBar ? 0 : 28)
        let areaH = size.height - bar
        let videoW = min(size.width, areaH * 16 / 9), videoH = videoW * 9 / 16
        return CGRect(x: (size.width - videoW) / 2, y: hiddenStrip() + bar + (areaH - videoH) / 2, width: videoW, height: videoH)
    }

    /// A window in macOS fullscreen keeps its title bar as a separate, hidden window just above the
    /// screen edge, and the capture puts that strip on top of the picture (measured with PS Remote Play:
    /// 44 points of black above the video, and the video's last 44 points missing). Returns its height.
    private func hiddenStrip() -> Double {
        let windows = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] ?? []
        func bounds(_ w: [String: Any]) -> CGRect? { (w[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }
        guard let main = windows.first(where: { $0[kCGWindowNumber as String] as? CGWindowID == windowID }),
              let frame = bounds(main), let pid = main[kCGWindowOwnerPID as String] as? pid_t else { return 0 }
        let strip = windows.compactMap { w -> CGRect? in
            guard w[kCGWindowOwnerPID as String] as? pid_t == pid, let b = bounds(w) else { return nil }
            // Only a strip pushed off the display is drawn into the capture. On a display with a notch the
            // strip stays on screen beside the notch, the window starts below it and the capture has none
            // (measured there: counting it put the picture 39 points too low).
            var onDisplays: UInt32 = 0
            CGGetDisplaysWithRect(b, 0, nil, &onDisplays)
            return b.minX == frame.minX && b.width == frame.width && b.maxY == frame.minY && b.height < 100 && onDisplays == 0 ? b : nil
        }.first
        return strip.map { Double($0.height) } ?? 0
    }

    /// `titleBar`: height in points of the window's title bar; nil = pick by window (see `crop`).
    func start(matching text: String, titleBar: Double?) async throws -> String {
        // The app's name counts before the window title: a browser tab titled "PS Remote Play" is not the player.
        let all = try await WindowSource.windows()
        let byApp = all.filter { $0.owningApplication?.applicationName.localizedCaseInsensitiveContains(text) == true }
        let hits = byApp.isEmpty ? all.filter { WindowSource.describe($0).localizedCaseInsensitiveContains(text) } : byApp
        // Apps also own invisible helper windows, some of them screen-sized: a visible, normal window comes first, then size.
        func rank(_ w: SCWindow) -> Double { (w.isOnScreen ? 1e12 : 0) + (w.windowLayer == 0 ? 1e11 : 0) + (w.title?.isEmpty == false ? 1e10 : 0) + w.frame.width * w.frame.height }
        guard let window = hits.max(by: { rank($0) < rank($1) }) else {
            throw Fail("No window matches \"\(text)\". Run `fg60 list` to see what is open.")
        }
        windowID = window.windowID
        appName = window.owningApplication?.applicationName ?? text
        size = window.frame.size
        cropTitleBar = titleBar
        underTitleBar = WindowSource.describe(window).localizedCaseInsensitiveContains("Remote Play")
        config.sourceRect = crop(for: size)
        config.width = frameW; config.height = frameH
        // Without this a window with fewer pixels than the working size (any normal window on a non-Retina
        // display) is not enlarged: it sits in the top left corner with black around it.
        config.scalesToFit = true
        config.pixelFormat = pixelFormat
        config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        // Far more often than the picture changes, on purpose. At 60 a second a new frame waits for the
        // next sampling point, and macOS skips refreshes on a 180 Hz display while it composites.
        // Measured, 60 against 240: a frame arrives 6.5 ms sooner (median) and more evenly (4 instead of
        // 12 ms spread), and 97-99 % instead of 84-89 % of output frames are on their refresh.
        config.minimumFrameInterval = CMTime(value: 1, timescale: 240)
        config.queueDepth = 6  // we hold on to a few frames (previous frame + display queue)
        config.showsCursor = false
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let s = SCStream(filter: filter, configuration: config, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: captureQueue)
        try await s.startCapture()
        stream = s

        // The window gets resized (by hand, or by macOS when a display is plugged in): keep the crop on the video.
        let follow = DispatchSource.makeTimerSource(queue: .main)
        self.follow = follow
        follow.schedule(deadline: .now() + 1, repeating: 1)
        follow.setEventHandler { [weak self] in  // weak: stop() may release us while a tick is already queued
            guard let self, let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], self.windowID) as? [[String: Any]])?.first,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.size != self.size else { return }
            self.size = frame.size
            self.config.sourceRect = self.crop(for: frame.size)
            self.stream?.updateConfiguration(self.config) { error in
                if let error { print("Could not follow the resized window: \(error.localizedDescription)") }
            }
            print("Captured window is now \(Int(frame.width))x\(Int(frame.height)), crop updated")
        }
        follow.resume()
        return WindowSource.describe(window)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        // Frames with status idle/blank carry no image; this already drops repeats of a static window.
        guard type == .screen, let pb = sb.imageBuffer else { return }
        onFrame(pb)
    }

    /// Called on the main queue when the capture ends by itself (window closed, permission withdrawn). Nil: quit, as before.
    var onStop: ((Error) -> Void)?
    /// The app whose window is captured (for the control window's source list).
    private(set) var appName = ""

    /// Ends the capture (switching sources). Returns once macOS has stopped the stream.
    func stop() async {
        follow?.cancel(); follow = nil
        onStop = nil
        let s = stream; stream = nil
        try? await s?.stopCapture()
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        print("Window capture stopped: \(error.localizedDescription)")
        guard let onStop else { exit(1) }
        DispatchQueue.main.async { onStop(error) }
    }
}

// MARK: Capture card (Elgato and other UVC devices)

final class DeviceSource: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    /// The frame and when it reached fg60 (CACurrentMediaTime), called on `ingestQueue`.
    private let onFrame: (CVPixelBuffer, Double) -> Void
    /// S27: the frames are worked on here, not in the capture callback. In the callback the whole pipeline (difference,
    /// motion 13-30 ms) held AVFoundation up: under GPU load it dropped frames (live 15:16:46 at 90 fps: 32 of 60 frames in,
    /// 7 game frames lost, 8 stalls). The callback now only takes the time.
    /// `.workItem`: every frame's autoreleased Metal/CoreVideo objects go right after it. Without it (S27-takt-test2) they
    /// kept the card's pixel buffers, its small pool ran dry after a few frames and no video came at all.
    private let ingestQueue = DispatchQueue(label: "fg60.ingest", qos: .userInteractive, autoreleaseFrequency: .workItem)
    private let pendingLock = NSLock()
    private var pending = 0

    private var audioPreview: AVCaptureAudioPreviewOutput?
    private var level = prefs.object(forKey: "volume") as? Float ?? 1
    /// Game audio volume, 0 to 1 (kept between runs). Nil while the card has no audio.
    var volume: Float? {
        get { audioPreview == nil ? nil : level }
        set { guard let v = newValue, let audioPreview else { return }
              level = max(0, min(1, v)); prefs.set(level, forKey: "volume"); audioPreview.volume = muted ? 0 : level }
    }
    /// Sound off without forgetting the volume (kept between runs).
    var muted = prefs.bool(forKey: "muted") {
        didSet { prefs.set(muted, forKey: "muted"); audioPreview?.volume = muted ? 0 : level }
    }
    /// Where the game audio plays: a Core Audio device UID, nil for the system default (kept between runs).
    var outputUID: String? {
        get { audioPreview?.outputDeviceUniqueID }
        set { audioPreview?.outputDeviceUniqueID = newValue; prefs.set(newValue, forKey: "audioOutput") }
    }
    /// The video device, its format (e.g. "2560×1440 · 60 Hz") and the card's frames AVFoundation dropped since the start.
    private(set) var device: AVCaptureDevice?
    private(set) var format = ""
    private let dropLock = NSLock()
    private var droppedFrames = 0
    var dropped: Int { dropLock.lock(); defer { dropLock.unlock() }; return droppedFrames }
    /// The loudest sample of the last second in dB (nil before the first second or without audio).
    private(set) var levelDb: Float?

    /// Ends the capture (switching sources, card gone). Blocks while AVFoundation stops: call it off the main thread.
    func stop() {
        session.stopRunning()
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.commitConfiguration()
    }
    var isRunning: Bool { session.isRunning }
    /// Audio outputs as (name, UID), for the menu.
    static func outputDevices() -> [(name: String, uid: String)] {
        func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        }
        var all = address(kAudioHardwarePropertyDevices), size: UInt32 = 0
        AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &all, 0, nil, &size)
        var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
        AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &all, 0, nil, &size, &ids)
        return ids.compactMap { id in
            var streams = address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput), n: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &n) == noErr, n > 0 else { return nil }
            func text(_ selector: AudioObjectPropertySelector) -> String? {
                var a = address(selector), value: Unmanaged<CFString>?, sz = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
                guard AudioObjectGetPropertyData(id, &a, 0, nil, &sz, &value) == noErr, let value else { return nil }
                return value.takeRetainedValue() as String
            }
            guard let name = text(kAudioObjectPropertyName), let uid = text(kAudioDevicePropertyDeviceUID) else { return nil }
            return (name, uid)
        }
    }

    init(onFrame: @escaping (CVPixelBuffer, Double) -> Void) { self.onFrame = onFrame }

    static func devices(_ media: AVMediaType) -> [AVCaptureDevice] {
        let types: [AVCaptureDevice.DeviceType] = media == .video ? [.external, .builtInWideAngleCamera] : [.external, .microphone]
        return AVCaptureDevice.DiscoverySession(deviceTypes: types, mediaType: media, position: .unspecified).devices
    }

    private static func isCompressed(_ f: AVCaptureDevice.Format) -> Bool {
        let subtype = CMFormatDescriptionGetMediaSubType(f.formatDescription)
        return subtype == kCMVideoCodecType_JPEG || subtype == kCMVideoCodecType_JPEG_OpenDML
    }

    static func describe(_ f: AVCaptureDevice.Format) -> String {
        let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
        let fps = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
        return "\(d.width)x\(d.height) @ \(Int(fps.rounded())) fps \(String(fourCC: CMFormatDescriptionGetMediaSubType(f.formatDescription)))\(isCompressed(f) ? " (MJPEG, slower)" : "")"
    }

    /// Best format for the pipeline: its working size first, then 60 fps, then uncompressed.
    static func bestFormat(_ device: AVCaptureDevice) -> AVCaptureDevice.Format? {
        func score(_ f: AVCaptureDevice.Format) -> Double {
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            let fps = f.videoSupportedFrameRateRanges.map(\.maxFrameRate).max() ?? 0
            return (d.width == frameW && d.height == frameH ? 1000 : 0) + (d.height >= frameH ? 400 : 0)
                + (fps >= 59 ? 200 : 0) + (isCompressed(f) ? 0 : 100) + min(fps, 60)
        }
        return device.formats.max { score($0) < score($1) }
    }

    /// `uniqueID`: that device exactly (the control window's source list); otherwise the first whose name contains `text`.
    func start(matching text: String, uniqueID: String? = nil) async throws -> String {
        // Without camera permission the session starts fine and then never delivers a frame.
        guard await AVCaptureDevice.requestAccess(for: .video) else {
            throw Fail("No camera permission. Allow Camera for your terminal in System Settings > Privacy & Security, then start again.")
        }
        _ = await AVCaptureDevice.requestAccess(for: .audio)  // optional: without it there is just no sound
        guard let device = DeviceSource.devices(.video).first(where: { d in uniqueID.map { d.uniqueID == $0 } ?? d.localizedName.localizedCaseInsensitiveContains(text) }) else {
            throw Fail("No video device matches \"\(text)\". Run `fg60 list` to see what is connected.")
        }
        guard let format = DeviceSource.bestFormat(device) else { throw Fail("\(device.localizedName) reports no video formats.") }
        self.device = device
        // Highest rate up to 60 fps that this format offers.
        let ranges = format.videoSupportedFrameRateRanges
        let range = ranges.filter { $0.maxFrameRate <= 60.5 }.max { $0.maxFrameRate < $1.maxFrameRate } ?? ranges[0]
        let duration = range.maxFrameRate <= 60.5 ? range.minFrameDuration : CMTime(value: 1, timescale: 60)

        session.beginConfiguration()
        session.addInput(try AVCaptureDeviceInput(device: device))
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
            kCVPixelBufferWidthKey as String: frameW,
            kCVPixelBufferHeightKey as String: frameH,
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: captureQueue)
        session.addOutput(output)

        // Setting the format on the device (not a session preset) and the frame duration in both places
        // is what keeps UVC cards from silently falling back to 30 fps.
        try device.lockForConfiguration()
        device.activeFormat = format
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        device.unlockForConfiguration()
        if let connection = output.connection(with: .video), connection.isVideoMinFrameDurationSupported {
            connection.videoMinFrameDuration = duration
        }

        // Game audio straight through to the default output.
        // ponytail: audio is not delayed to match the video (about 30 ms early). Add a delay line if lip-sync bothers.
        var audioNote = "no audio device found"
        if let audio = DeviceSource.devices(.audio).first(where: { $0.localizedName.localizedCaseInsensitiveContains(uniqueID == nil ? text : device.localizedName) }),
           let input = try? AVCaptureDeviceInput(device: audio), session.canAddInput(input) {
            session.addInput(input)
            let preview = AVCaptureAudioPreviewOutput()
            preview.volume = muted ? 0 : level
            if let saved = prefs.string(forKey: "audioOutput"), DeviceSource.outputDevices().contains(where: { $0.uid == saved }) {
                preview.outputDeviceUniqueID = saved
            }
            // The loudest sample each second goes into the log, to tell "no sound from the card" from "sound goes elsewhere".
            let meter = AVCaptureAudioDataOutput()
            meter.audioSettings = [AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMIsFloatKey: true, AVLinearPCMBitDepthKey: 32,
                                   AVLinearPCMIsNonInterleaved: false]
            meter.setSampleBufferDelegate(self, queue: audioQueue)
            if session.canAddOutput(meter) { session.addOutput(meter) }
            print("Audio permission: \(["not asked", "restricted", "denied", "allowed"][AVCaptureDevice.authorizationStatus(for: .audio).rawValue]), output: \(preview.outputDeviceUniqueID ?? "system default")")
            if session.canAddOutput(preview) {
                session.addOutput(preview); audioPreview = preview
                audioNote = "audio from \(audio.localizedName) at \(Int((preview.volume * 100).rounded())) %"
            }
        }
        session.commitConfiguration()
        session.startRunning()
        let d = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        self.format = "\(d.width)×\(d.height) · \(Int((1 / max(duration.seconds, 0.001)).rounded())) Hz"
        return "\(device.localizedName), \(DeviceSource.describe(format)), \(audioNote)"
    }

    private let audioQueue = DispatchQueue(label: "fg60.audio")
    private var peak: Float = 0, counted = 0  // on audioQueue
    func captureOutput(_ output: AVCaptureOutput, didOutput sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output is AVCaptureAudioDataOutput {
            guard let block = sb.dataBuffer else { return }
            var length = 0, data: UnsafeMutablePointer<CChar>?
            guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &length, dataPointerOut: &data) == noErr,
                  let data else { return }
            data.withMemoryRebound(to: Float.self, capacity: length / 4) { f in for i in 0..<(length / 4) { peak = max(peak, abs(f[i])) } }
            counted += sb.numSamples
            if counted >= 48000 {
                levelDb = 20 * log10(max(peak, 1e-6))
                print(String(format: "audio peak %.0f dB at volume %.0f %%", 20 * log10(max(peak, 1e-6)), (audioPreview?.volume ?? 0) * 100))
                peak = 0; counted = 0
            }
            return
        }
        guard let pb = sb.imageBuffer else { return }
        // T14: how long AVFoundation held the frame (arrival here minus the card's time stamp), every 300 frames.
        let stamp = CMSyncConvertTime(sb.presentationTimeStamp, from: session.synchronizationClock ?? CMClockGetHostTimeClock(), to: CMClockGetHostTimeClock())
        let arrived = CACurrentMediaTime()
        delays.append((arrived - stamp.seconds) * 1000)
        if delays.count == 300 {
            let d = delays.sorted(); delays = []
            print(String(format: "capture delay (arrival - card time stamp): P50 %.1f P90 %.1f max %.1f ms, buffers ", d[150], d[270], d[299])
                  + String(fourCC: CVPixelBufferGetPixelFormatType(pb)))
        }
        // ponytail: at most 3 waiting (the card's pool is small); past that fg60 is far behind anyway, so drop like AVFoundation.
        pendingLock.lock(); let full = pending >= 3; if !full { pending += 1 }; pendingLock.unlock()
        if full { dropLock.lock(); droppedFrames += 1; dropLock.unlock(); return }
        ingestQueue.async { [self] in
            autoreleasepool { onFrame(pb, arrived) }
            pendingLock.lock(); pending -= 1; pendingLock.unlock()
        }
    }
    private var delays: [Double] = []  // on captureQueue

    /// A frame AVFoundation dropped (late, `alwaysDiscardsLateVideoFrames`): counted for the control window ("lost").
    func captureOutput(_ output: AVCaptureOutput, didDrop sb: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard output is AVCaptureVideoDataOutput else { return }
        dropLock.lock(); droppedFrames += 1; dropLock.unlock()
    }
}

// MARK: Demo (no hardware)

/// Sends the demo scene the way a console sends a 30 fps game: a 60 Hz signal with every frame doubled.
final class DemoSource {
    private let scene = DemoScene()
    private let timer = DispatchSource.makeTimerSource(flags: .strict, queue: captureQueue)
    private var tick = 0

    init(onFrame: @escaping (CVPixelBuffer) -> Void) {
        timer.schedule(deadline: .now(), repeating: 1.0 / 60.0, leeway: .nanoseconds(0))
        timer.setEventHandler { [weak self] in  // weak: a tick already latched may still run after stop() released us
            guard let self else { return }
            onFrame(self.scene.frame(time: self.tick / 2 * DemoScene.step))
            self.tick += 1
        }
    }

    private var running = false
    func start() { running = true; timer.resume() }
    /// Ends the scene for good (switching sources). A timer is only cancelled once it ran: releasing a never-started one traps.
    func stop() { if running { running = false; timer.cancel() } }
}
