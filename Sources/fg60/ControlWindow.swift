import Accelerate
import AppKit
import AVFoundation
import Carbon.HIToolbox
import ImageIO
import IOKit
import UniformTypeIdentifiers
import WebKit

// The control window (ui/app/BRIDGE.md, ui/KONZEPT.md §2/§5/§6/§7): an NSWindow with a WKWebView showing an HTML theme
// (ui/app/themes/<id>.html) that talks to fg60 through `fg60App` (ui/app/bridge.js): commands in, the state as JSON out,
// 4 times a second and right after each command. The Metal window of main.swift is the output window: the game picture
// only, nothing on top (that is what lets macOS hand it straight to the display), fullscreen on the chosen display.
// `--no-ui` / FG_NOUI=1: no control window, as before.

// MARK: Settings

let uiTest = ProcessInfo.processInfo.environment["FG_UITEST"] == "1"
/// Remembered settings. The binary carries the app's bundle id (embedded Info.plist), so any run would change the
/// installed app's settings: FG_PREFS=<suite> and the self-test (FG_UITEST=1, starts empty) use a domain of their own.
let prefs: UserDefaults = {
    guard let suite = ProcessInfo.processInfo.environment["FG_PREFS"] ?? (uiTest ? "local.fg60.uitest" : nil) else { return .standard }
    if uiTest { UserDefaults.standard.removePersistentDomain(forName: suite) }
    return UserDefaults(suiteName: suite) ?? .standard
}()

/// The theme files: `Contents/Resources/ui` in the app, `<repo>/ui/app` in a development build (found from this file).
let uiDir: URL = {
    if let r = Bundle.main.resourceURL?.appendingPathComponent("ui"), FileManager.default.fileExists(atPath: r.appendingPathComponent("bridge.js").path) { return r }
    return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ui/app")
}()
private let uiRoot = uiDir.resolvingSymlinksInPath().path

private var outputWindow: NSWindow { window }

/// `v` rounded to `places` decimals as JSON writes it (68.6, where a Double comes out as 68.599999999999994).
func decimal(_ v: Double, _ places: Int) -> NSDecimalNumber {
    let n = (v * pow(10, Double(places))).rounded()
    return NSDecimalNumber(mantissa: UInt64(abs(n)), exponent: Int16(-places), isNegative: n < 0)
}

// MARK: Rates, presets, modes

/// Rates the display shows evenly (every picture the same number of refreshes), from 60 up: 180 Hz → 60, 90, 180.
func evenRates(_ hz: Int) -> [Int] {
    let r = (1...max(1, hz / 60)).compactMap { hz % $0 == 0 && hz / $0 >= 60 ? hz / $0 : nil }.sorted()
    return r.isEmpty ? [60] : r
}
/// What the user can choose: multiples of the game's 30 fps (×2 ×3 ×4) up to the display's rate, 180 left out on purpose.
func fpsRates(_ hz: Int) -> [Int] { [60, 90, 120].filter { $0 <= max(hz, 60) } }
/// All that can be asked for (KONZEPT S8): the even rates and the usual ones up to the display's rate.
func allRates(_ hz: Int) -> [Int] { Array(Set(evenRates(hz) + [60, 90, 100, 120, 144, 180].filter { $0 <= hz })).sorted() }
let presetNames = ["fluessig": "Smooth", "ausgewogen": "Balanced", "schnell": "Responsive"]
/// KONZEPT §4.3: Ausgewogen takes the smallest even rate, Flüssig and Schnelle Reaktion the largest even one up to 120
/// (180 Hz: 90 / 60 / 90 fps at lag 83 / 66 / 58).
func presetValues(_ p: String) -> (fps: Int, lag: Int)? {
    let even = evenRates(displayHz), calm = even[0], quick = even.filter { $0 <= 120 }.max() ?? calm
    switch p {
    case "fluessig": return (quick, 83)
    case "ausgewogen": return (calm, 66)
    case "schnell": return (quick, 58)
    default: return nil
    }
}
func currentLag() -> Int { Int((renderer.lag * 1000).rounded()) }
/// BRIDGE `preset`: from mode/fps/lag against the table for the output display (protect does not count).
func currentPreset() -> String? {
    guard currentMode() == "fg60" else { return nil }
    return ["fluessig", "ausgewogen", "schnell"].first { p in presetValues(p).map { $0.fps == targetFps && $0.lag == currentLag() } ?? false }
}
func lagName(_ ms: Int) -> String { [58: "Quick", 66: "Normal", 83: "Calm"][ms].map { "\($0) (\(ms) ms)" } ?? "lag \(ms) ms" }

/// The original is shown while V is held (or `original` true): frame generation off, the mode itself unchanged.
private(set) var originalHeld = false
private var modeBeforeOriginal = "fg60"
/// "fg60" (our motion), "apple" (Apple's interpolation, 60 fps) or "aus" (the source as it is).
func currentMode() -> String { originalHeld ? modeBeforeOriginal : !renderer.generate ? "aus" : renderer.standard ? "apple" : "fg60" }
func setMode(_ m: String) {
    guard ["fg60", "apple", "aus"].contains(m) else { return }
    setStandard(m == "apple")
    if originalHeld { modeBeforeOriginal = m } else { renderer.generate = m != "aus" }
    updateHud()
    print("Mode: \(m)")
}
func setOriginal(_ on: Bool) {
    guard on != originalHeld else { return }
    if on {
        modeBeforeOriginal = currentMode(); originalHeld = true; renderer.generate = false
        showToast("Original", seconds: 3600)
    } else {
        originalHeld = false; renderer.generate = modeBeforeOriginal != "aus"
        if hudToast == "Original" { hudToast = "" }
        updateHud()
    }
    print("Original \(on ? "shown" : "off")")
}
func applyPreset(_ p: String) {
    guard let v = presetValues(p) else { return }
    setMode("fg60")
    setFps(v.fps)
    renderer.lag = Double(v.lag) / 1000
    renderer.protectStatic = true
    showToast("Preset · \(presetNames[p] ?? p)")
    print("Preset \(p): \(v.fps) fps, lag \(v.lag) ms")
}
/// [ ]: the next even rate down or up.
func stepRate(_ dir: Int) {
    guard !renderer.standard else { showToast("Apple always runs at 60 fps"); return }
    let even = fpsRates(displayHz)
    guard let next = dir > 0 ? even.first(where: { $0 > targetFps }) : even.last(where: { $0 < targetFps }) else { showToast("\(targetFps) fps"); return }
    setFps(next); showToast("\(next) fps")
}
/// ← →: a lag step shorter (reacts sooner) or longer (calmer picture).
func stepLag(_ dir: Int) {
    let now = renderer.lag * 1000
    guard let next = dir > 0 ? lagSteps.first(where: { $0 > now + 0.5 }) : lagSteps.last(where: { $0 < now - 0.5 }) else { return }
    renderer.lag = next / 1000
    showToast("Response · \(lagName(Int(next)))")
    print("Lag \(Int(next)) ms")
}
func setOverlayLevel(_ level: OverlayLevel) {
    overlayLevel = level
    if level == .aus { showToast("Performance overlay off") } else { updateHud() }
}
func cycleOverlay() { setOverlayLevel(overlayLevel == .aus ? .kompakt : overlayLevel == .kompakt ? .ausfuehrlich : .aus) }

// MARK: Sound

func currentVolume() -> Float { deviceSource?.volume ?? prefs.object(forKey: "volume") as? Float ?? 1 }
func isMuted() -> Bool { deviceSource?.volume != nil ? deviceSource!.muted : prefs.bool(forKey: "muted") }
func setVolume(_ v: Float) {
    let v = max(0, min(1, v))
    if let d = deviceSource, d.volume != nil { d.volume = v; if d.muted { d.muted = false } }
    else { prefs.set(v, forKey: "volume"); prefs.set(false, forKey: "muted") }
    showToast("Volume \(Int((v * 100).rounded())) %")
}
func setMuted(_ m: Bool) {
    if let d = deviceSource, d.volume != nil { d.muted = m } else { prefs.set(m, forKey: "muted") }
    showToast(m ? "Ton aus" : "Ton an · \(Int((currentVolume() * 100).rounded())) %")
}
func setAudioOut(_ uid: String) {
    if let d = deviceSource, d.volume != nil { d.outputUID = uid.isEmpty ? nil : uid } else { prefs.set(uid.isEmpty ? nil : uid, forKey: "audioOutput") }
    print("Audio output: \(uid.isEmpty ? "system default" : uid)")
}

// MARK: Output (start / stop, display, fullscreen)

/// The output runs: its window is shown and frames are generated. Stopped, the source stays connected (preview).
private(set) var outputRunning = true
/// When the output was last started (BRIDGE runSeconds); the output runs from launch (read in ControlUI.init: globals start lazily).
private(set) var outputSince = CACurrentMediaTime()
/// Fullscreen whenever the output starts (KONZEPT M10). App launch: remembered, else on when there is a second display.
var wantFullscreen = false
/// The output display, by name (display ids change when a display comes back).
var outputDisplayName = homeScreen.localizedName
func chosenScreen() -> NSScreen? { NSScreen.screens.first { $0.localizedName == outputDisplayName } }
func screenID(_ s: NSScreen) -> String { String((s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0) }

/// Pauses and resumes the display link on the render thread itself.
final class RenderControl: NSObject {
    @objc func pause() { displayLink.isPaused = true; metalLink?.isPaused = true }
    @objc func resume() { displayLink.isPaused = false; metalLink?.isPaused = false }
}
private let renderControl = RenderControl()

func startOutput() {
    guard !outputRunning else { return }
    outputRunning = true; outputSince = CACurrentMediaTime()
    pipeline.generating = true
    if let s = chosenScreen(), outputWindow.screen != s { moveOutput(to: s) }
    renderControl.perform(#selector(RenderControl.resume), on: renderThread, with: nil, waitUntilDone: false)
    if let controlUI { controlUI.dock() } else { outputWindow.orderFront(nil) }
    followDisplay()
    if wantFullscreen { setFullscreen(true) }
    updateHud()
    print("Output started")
}
/// The monitor is free at once; capture goes on for the preview, motion and drawing stop.
func stopOutput() {
    guard outputRunning else { return }
    outputRunning = false
    renderControl.perform(#selector(RenderControl.pause), on: renderThread, with: nil, waitUntilDone: true)
    let wasFullscreen = isFullscreen
    isFullscreen = false
    controlUI?.outputStopped()  // out of the preview; the control window back if fullscreen had hidden it
    outputWindow.orderOut(nil)
    if wasFullscreen {  // as setFullscreen(false), without bringing the window back
        renderer.resetQueue(view.metalLayer, fullscreen: false)
        if controlUI == nil {
            outputWindow.styleMask = windowedStyle; outputWindow.level = .normal; outputWindow.hasShadow = true
            outputWindow.setFrame(windowedFrame, display: false)
        }
        setOpaque(windowSource == nil)
    }
    pipeline.generating = false
    print("Output stopped")
}
func toggleOutput() { outputRunning ? stopOutput() : startOutput() }
func setFullscreenWanted(_ on: Bool) {
    wantFullscreen = on
    if outputRunning { setFullscreen(on) }
}
/// The output to another display: centred there (windowed) or covering it (fullscreen); rates that the new display
/// does not show evenly step to the nearest even one.
func moveOutput(to screen: NSScreen) {
    outputDisplayName = screen.localizedName
    if let controlUI { controlUI.move(to: screen) }  // the output is in the control window's preview: both go
    else {
        let vf = screen.visibleFrame
        let w = min(windowedFrame.width, vf.width), h = min(windowedFrame.height, vf.height)
        windowedFrame = NSRect(x: vf.midX - w / 2, y: vf.midY - h / 2, width: w, height: h)
        outputWindow.setFrame(isFullscreen ? screen.frame : windowedFrame, display: outputRunning)
    }
    guard outputRunning else { return }
    followDisplay()
    if !renderer.standard, !fpsRates(displayHz).contains(targetFps) {
        let even = fpsRates(displayHz)
        setFps(even.last { $0 <= targetFps } ?? even[0])
    }
    updateHud()
    print("Output on \(screen.localizedName) (\(displayHz) Hz)")
}

// MARK: Recording and screenshots

private(set) var recording: (path: String, start: Double)? = recordFile != nil ? recordPath.map { ($0, CACurrentMediaTime()) } : nil
var recFolder: String {
    get { prefs.string(forKey: "recFolder") ?? defaultRecFolder() }
    set { prefs.set(newValue, forKey: "recFolder") }
}
/// The recordings drive when it is mounted (where all recordings so far are), else ~/Movies/fg60.
func defaultRecFolder() -> String {
    if uiTest { return ProcessInfo.processInfo.environment["FG_UITEST_DIR"] ?? NSTemporaryDirectory() + "fg60-uitest" }
    return FileManager.default.fileExists(atPath: "/Volumes/DA-DRIVE") ? "/Volumes/DA-DRIVE/fg60-aufnahmen" : NSHomeDirectory() + "/Movies/fg60"
}
private func stamp() -> String { let f = DateFormatter(); f.dateFormat = "yyyyMMdd_HHmmss"; return f.string(from: Date()) }
/// Every new source frame into `recFolder`/fg60_<date>.rec (Recording.swift, as `--record`).
func setRecording(_ on: Bool) {
    if on, recording == nil {
        let folder = recFolder, path = folder + "/fg60_" + stamp() + ".rec"
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: path, contents: nil), let handle = FileHandle(forWritingAtPath: path) else {
            showToast("Can’t record to \(folder)"); print("Recording: cannot write \(path)"); return
        }
        Recording.begin()
        recordLock.lock(); recordFile = handle; recordLock.unlock()
        recording = (path, CACurrentMediaTime())
        showToast("Recording")
        print("Recording to \(path)")
    } else if !on, let r = recording {
        recordLock.lock(); let handle = recordFile; recordFile = nil; recordLock.unlock()
        recording = nil
        let name = (r.path as NSString).lastPathComponent
        // A frame read the handle just before: give it a moment, then wait until everything is on disk.
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.1) {
            Recording.flush(); try? handle?.close()
            let p = Recording.progress
            print("Recording saved: \(r.path), \(p.written) frames, \(p.dropped) left out")
            DispatchQueue.main.async { lastSaved = r.path; showToast("Saved · \(name)"); controlUI?.changed(save: false) }
        }
    }
}
private(set) var lastScreenshot: String?
/// The newest recording or screenshot (BRIDGE `reveal` without a path).
private(set) var lastSaved: String?
/// BRIDGE `reveal`: a file selected in Finder, a folder opened; nothing given: the newest recording/screenshot, else recFolder.
func reveal(_ path: String?) {
    let p = path ?? lastSaved ?? recFolder
    var dir: ObjCBool = false
    guard FileManager.default.fileExists(atPath: p, isDirectory: &dir) else { showToast("Not found · \((p as NSString).lastPathComponent)"); return }
    if dir.boolValue { NSWorkspace.shared.open(URL(fileURLWithPath: p)) } else { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)]) }
}
/// Free space where recordings go (GB), read at most every 2 s (BRIDGE recFreeGB); the folder may not exist yet.
private var freeCache: (at: Double, folder: String, gb: Double?) = (0, "", nil)
func recFreeGB() -> Double? {
    let now = CACurrentMediaTime(), folder = recFolder
    if now - freeCache.at < 2, freeCache.folder == folder { return freeCache.gb }
    var url = URL(fileURLWithPath: folder)
    while !FileManager.default.fileExists(atPath: url.path), url.path != "/" { url.deleteLastPathComponent() }
    let bytes = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity
    freeCache = (now, folder, bytes.map { Double($0) / 1e9 })
    return freeCache.gb
}
func takeScreenshot() {
    let folder = recFolder, path = folder + "/fg60_" + stamp() + ".png"
    try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
    saveSnapshot(to: path) { ok in
        if ok { lastScreenshot = path; lastSaved = path }
        showToast(ok ? "Bildschirmfoto: \((path as NSString).lastPathComponent)" : "Bildschirmfoto fehlgeschlagen")
        controlUI?.changed(save: false)
    }
}

// MARK: Keys

/// Output-window keys (KONZEPT §7). True: the key was fg60's.
func outputKey(_ event: NSEvent) -> Bool {
    guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else { return false }
    let key = Int(event.keyCode), shift = event.modifierFlags.contains(.shift)
    if event.type == .keyUp {
        guard key == kVK_ANSI_V, originalHeld else { return false }
        setOriginal(false); controlUI?.changed(save: false); return true
    }
    if event.isARepeat, ![kVK_UpArrow, kVK_DownArrow, kVK_LeftArrow, kVK_RightArrow].contains(key) { return key == kVK_ANSI_V }
    switch key {
    case kVK_Escape: guard isFullscreen else { return false }; wantFullscreen = false; setFullscreen(false)
    case kVK_ANSI_F: wantFullscreen = !isFullscreen; setFullscreen(wantFullscreen)
    case kVK_ANSI_1: applyPreset("fluessig")
    case kVK_ANSI_2: applyPreset("ausgewogen")
    case kVK_ANSI_3: applyPreset("schnell")
    case kVK_ANSI_LeftBracket: stepRate(-1)
    case kVK_ANSI_RightBracket: stepRate(1)
    case kVK_LeftArrow: stepLag(-1)
    case kVK_RightArrow: stepLag(1)
    case kVK_ANSI_M: setMode(renderer.standard ? "fg60" : "apple"); showToast("Frame generation · \(renderer.standard ? "Apple" : brand)")
    case kVK_ANSI_V where shift: setMode(currentMode() == "aus" ? "fg60" : "aus"); showToast(currentMode() == "aus" ? "Original, until you switch back" : "Frame generation on")
    case kVK_ANSI_V: setOriginal(true)
    case kVK_ANSI_H: cycleOverlay()
    case kVK_ANSI_R: setRecording(recording == nil)
    case kVK_ANSI_S where shift: takeScreenshot()
    case kVK_UpArrow: setVolume(currentVolume() + 0.1)
    case kVK_DownArrow: setVolume(currentVolume() - 0.1)
    case kVK_ANSI_0: setMuted(!isMuted())
    case kVK_Space: toggleOutput()
    case kVK_ANSI_J: toggleTiming()
    case kVK_ANSI_B where devMode && controlUI != nil: marker.mark()
    default: return false
    }
    print("Key: \(event.charactersIgnoringModifiers ?? "?") (output window)")
    controlUI?.changed()
    return true
}
/// Ctrl+Option + key from anywhere (Carbon hot keys, main.swift). Not Ctrl+Option+Space: that is macOS's next input source.
let globalKeys: [(Int, UInt32)] = [(kVK_ANSI_1, 21), (kVK_ANSI_2, 22), (kVK_ANSI_3, 23), (kVK_ANSI_V, 24), (kVK_ANSI_H, 25),
                                   (kVK_UpArrow, 26), (kVK_DownArrow, 27), (kVK_ANSI_0, 28), (kVK_ANSI_R, 29), (kVK_ANSI_B, 30)]
func globalKey(_ id: UInt32, down: Bool) {
    if id == 1 { if down { print("Key pressed: Ctrl+Option+Q (hot key)"); exit(0) }; return }
    if id == 24 { setOriginal(down); controlUI?.changed(save: false); return }  // V: held
    guard down else { return }
    switch id {
    case 21: applyPreset("fluessig")
    case 22: applyPreset("ausgewogen")
    case 23: applyPreset("schnell")
    case 25: cycleOverlay()
    case 26: setVolume(currentVolume() + 0.1)
    case 27: setVolume(currentVolume() - 0.1)
    case 28: setMuted(!isMuted())
    case 29: setRecording(recording == nil)
    case 30 where devMode && controlUI != nil: marker.mark()  // ponytail: ⌃⌥B stays registered with developer mode off (ignored)
    default: return
    }
    print("Key pressed: Ctrl+Option hot key \(id)")
    controlUI?.changed()
}

// MARK: Numbers

/// The last second's numbers (Stats.report) and what the control window and the compact display make of them.
final class Metrics {
    private(set) var last = StatsNumbers(), seen = false
    /// `used` measured while fg60 showed the original (mode off or V held, 2 s and more), by output rate.
    private var originalUsed: [Int: Double] = [:], originalSeconds = 0
    let gpu = GpuMeter()
    func add(_ n: StatsNumbers) {
        last = n; seen = true
        if !renderer.generate, outputRunning, n.out > 0, let used = n.used {
            originalSeconds += 1
            if originalSeconds >= 2 { originalUsed[targetFps] = used }  // the first second still holds generated pictures
        } else { originalSeconds = 0 }
    }
    /// "+ ms gegenüber Original" (BRIDGE m.plus) = used − original.
    /// used: median ms from a real frame's arrival to the first picture on the display made with it (Stats.used,
    /// measured live from the display's presented times). original: the same number when fg60 shows the frames as they
    /// are (mode off / V held) at the same output rate, measured there once that ran 2 s at this rate (measured: true).
    /// Until then it is estimated from parts measured now (measured: false): a frame arrives at a random moment and
    /// waits for the next output picture, half an output frame on average (500 / fps ms), then is on screen `lead` ms
    /// after it is drawn (Stats.lead, median from the draw to the refresh it is shown on). The capture card and the
    /// monitor are not in it: they add the same with and without fg60.
    var plus: (ms: Double, measured: Bool)? {
        guard outputRunning, let used = last.used else { return nil }
        if !renderer.generate { return (0, true) }
        if let base = originalUsed[targetFps] { return (max(0, used - base), true) }
        guard let lead = last.lead else { return nil }
        return (max(0, used - (500 / Double(targetFps) + lead)), false)
    }
}
let metrics = Metrics()

/// "Kompakt" in the picture (KONZEPT §5.4): `30 → 90 fps   99 %` / `+16 ms   GPU 24 / 32 %` / `VIctor · Ruhig`.
func compactHud() -> String {
    metrics.gpu.start()
    let n = metrics.last, gpu = metrics.gpu.values
    func f(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "–" }
    let plus = metrics.plus.map { ($0.measured ? "+" : "ca. +") + String(format: "%.0f", $0.ms) + " ms" } ?? "+– ms"
    let mode = currentMode()
    let what = mode == "fg60" ? brand + " · " + (currentPreset().flatMap { presetNames[$0] } ?? lagName(currentLag())) : mode == "apple" ? "Apple · 60 fps" : "Aus · Original"
    return "\(f(n.game)) → \(f(n.out)) fps   \(f(n.punkt)) %\n\(plus)   GPU \(f(gpu.own)) / \(f(gpu.total)) %\n\(what)"
}

/// The Glas theme's display (HudCard.swift): only what matters while playing.
func glasHud(detailed: Bool = false) -> GlasHud {
    metrics.gpu.start()
    let n = metrics.last, gpu = metrics.gpu.values
    func f(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "–" }
    let mode = currentMode(), hitches = stats.lastMinute
    var h = GlasHud()
    h.detail = mode == "fg60" ? (currentPreset().flatMap { presetNames[$0] } ?? lagName(currentLag())) : mode == "apple" ? "Apple" : "Original"
    h.fps = f(n.out); h.game = f(n.game) + " fps"
    h.latency = metrics.plus.map { ($0.measured ? "+" : "~+") + String(format: "%.0f", $0.ms) + " ms" } ?? "–"
    h.punkt = n.punkt.map { String(format: "%.0f %%", $0) } ?? "–"; h.punktWarn = (n.punkt ?? 100) < 95
    h.stalls = "\(hitches)"; h.stallsWarn = hitches > 0
    h.state = n.game < 1 ? .off : h.punktWarn || h.stallsWarn ? .warn : .ok
    h.footer = stand + (gpu.own.map { "  ·  GPU " + String(format: "%.0f", $0) + " %" } ?? "")
    guard detailed else { return h }
    // Detailed: what matters while playing, a little deeper. The footer becomes the keys; the stand moves to the header.
    h.footer = "1 2 3 Preset  ·  [ ] fps  ·  ← → Lag  ·  H Overlay  ·  F Fullscreen"
    h.standName = stand
    h.factor = n.game >= 1 && mode == "fg60" ? "×" + String(format: "%.0f", (n.out / n.game).rounded()) : ""
    h.lag = mode == "fg60" ? "Lag \(Int((renderer.lag * 1000).rounded())) ms" : ""
    let pic = n.stages["pic"], hold = n.stages["hold"], std = n.stages["std"]
    let work = (n.stages["chain"] ?? n.motion ?? 0) + (std ?? pic.map { max(0, $0 - (hold ?? 0)) } ?? 0)
    let made = generatedTotal >= 1e6 ? String(format: "%.1f M", generatedTotal / 1e6) : generatedTotal >= 1e3 ? String(format: "%.0f k", generatedTotal / 1e3) : String(format: "%.0f", generatedTotal)
    h.rows = [("Added latency", h.latency, false), ("Hitches/min", h.stalls, h.stallsWarn), ("Input", n.capture > 0 ? String(format: "%.0f /s", n.capture) : "–", n.capture > 0 && n.capture < 57),
              ("GPU VIctor", gpu.own.map { String(format: "%.0f %%", $0) } ?? "–", (gpu.total ?? 0) > 90),
              ("Compute", work > 0 ? String(format: "%.1f ms", work) : "–", work > 1000 / Double(max(targetFps, 1))),
              ("Generated", made, false)]
    h.shown = stats.recentShown(); h.now = CACurrentMediaTime()
    h.target = 1000 / Double(max(targetFps, 1)); h.tick = 1000 / Double(max(displayHz, 1))
    return h
}

/// GPU use: fg60's own (the GPU time macOS accounts to this process: IORegistry, AGXDeviceUserClient entries created
/// by this pid, AppUsage accumulatedGPUTime in ns, over wall time) and the whole GPU's (IOAccelerator
/// PerformanceStatistics "Device Utilization %"). Twice a second on a utility queue. (task_power_info_v2's GPU time
/// stays 0 on Apple Silicon.)
final class GpuMeter {
    private let queue = DispatchQueue(label: "fg60.gpu", qos: .utility)
    private let lock = NSLock()
    private var own: Double?, total: Double?
    private var history: [(at: Double, ns: UInt64, util: Double?)] = []  // on queue
    private var timer: DispatchSourceTimer?
    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: 0.5, leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.sample() }
        t.resume(); timer = t
    }
    /// Percent over about the last second (nil until two samples).
    var values: (own: Double?, total: Double?) { lock.lock(); defer { lock.unlock() }; return (own, total) }
    private func sample() {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iterator) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iterator) }
        let prefix = "pid \(getpid()),"
        var ns: UInt64 = 0, util: Double?
        while true {
            let accelerator = IOIteratorNext(iterator)
            if accelerator == 0 { break }
            defer { IOObjectRelease(accelerator) }
            if let s = IORegistryEntryCreateCFProperty(accelerator, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
               let u = (s["Device Utilization %"] as? NSNumber)?.doubleValue { util = max(util ?? 0, u) }
            var clients: io_iterator_t = 0
            guard IORegistryEntryGetChildIterator(accelerator, kIOServicePlane, &clients) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(clients) }
            while true {
                let client = IOIteratorNext(clients)
                if client == 0 { break }
                defer { IOObjectRelease(client) }
                guard let creator = IORegistryEntryCreateCFProperty(client, "IOUserClientCreator" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
                      creator.hasPrefix(prefix),
                      let usage = IORegistryEntryCreateCFProperty(client, "AppUsage" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [[String: Any]] else { continue }
                for u in usage { ns &+= (u["accumulatedGPUTime"] as? NSNumber)?.uint64Value ?? 0 }
            }
        }
        let now = CACurrentMediaTime()
        history.append((now, ns, util)); if history.count > 3 { history.removeFirst() }
        let first = history[0]
        // A user client that went away takes its time with it: then the sum shrinks and that span says nothing.
        let ownPct = history.count > 1 && ns >= first.ns && now > first.at ? min(100, Double(ns - first.ns) / 1e9 / (now - first.at) * 100) : nil
        let utils = history.suffix(2).compactMap(\.util)
        lock.lock(); own = ownPct ?? own; total = utils.isEmpty ? nil : utils.reduce(0, +) / Double(utils.count); lock.unlock()
    }
}

// MARK: Preview

/// `fg60://app/preview.jpg`: the newest source frame (`pipeline.latestFrame`) as a JPEG 960 px wide, quality 0.75. Made
/// only when asked for (the control window is visible and its theme draws the preview), at most 30 a second, on its own
/// utility queue with vImage on the CPU: never on the main or the render thread, and no GPU work next to the output's.
final class PreviewMaker {
    let width: Int, height: Int
    private let queue = DispatchQueue(label: "fg60.preview", qos: .utility)
    private var cached: (count: Int, data: Data, at: Double)?
    private var busy = false, waiting: [(Data?) -> Void] = []
    private var conversion = vImage_YpCbCrToARGB()
    private var y = vImage_Buffer(), cbcr = vImage_Buffer(), argb = vImage_Buffer()
    // for the log (main thread)
    private(set) var requests = 0, made = 0, madeMs: [Double] = [], bytes = 0

    /// 960x540 for the preview; the Glas glow (`tint.jpg`) takes 64x36: it is blurred anyway, made in well under a millisecond.
    init(width: Int = 960, height: Int = 540) {
        self.width = width; self.height = height
        // BT.709, video range: what the capture card, the recordings and the demo deliver.
        var range = vImage_YpCbCrPixelRange(Yp_bias: 16, CbCr_bias: 128, YpRangeMax: 235, CbCrRangeMax: 240, YpMax: 235, YpMin: 16, CbCrMax: 240, CbCrMin: 16)
        vImageConvert_YpCbCrToARGB_GenerateConversion(kvImage_YpCbCrToARGBMatrix_ITU_R_709_2, &range, &conversion, kvImage420Yp8_CbCr8, kvImageARGB8888, vImage_Flags(kvImageNoFlags))
        let w = width, h = height
        y = vImage_Buffer(data: malloc(w * h), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w)
        cbcr = vImage_Buffer(data: malloc(w * h / 2), height: vImagePixelCount(h / 2), width: vImagePixelCount(w / 2), rowBytes: w)
        argb = vImage_Buffer(data: malloc(w * h * 4), height: vImagePixelCount(h), width: vImagePixelCount(w), rowBytes: w * 4)
    }

    /// New pictures at most this often (FG_PREVIEW_FPS, default 30; 0 = no preview).
    static let fps = Double(ProcessInfo.processInfo.environment["FG_PREVIEW_FPS"] ?? "") ?? 30
    /// FG_PREVIEW_FPS set above 0: the preview keeps running even while FG_UI_FREEZE holds everything else.
    static let explicit = fps > 0 && ProcessInfo.processInfo.environment["FG_PREVIEW_FPS"] != nil
    /// Main thread; `done` on the main thread with the JPEG, nil when there is no frame yet (or no preview).
    func jpeg(_ done: @escaping (Data?) -> Void, since: Double? = nil) {
        let now = CACurrentMediaTime()
        if since == nil { requests += 1 }
        guard PreviewMaker.fps > 0, let frame = pipeline.latestFrame else { done(nil); return }
        let (buffer, count) = frame
        if let c = cached, c.count == count || now - c.at < 1 / PreviewMaker.fps {
            // Nothing new yet: the answer waits for the next picture (up to 0.1 s), so the theme does not draw the same
            // image again (each draw costs the web view and the window server a frame next to the output).
            if now - (since ?? now) < 0.1 { DispatchQueue.main.asyncAfter(deadline: .now() + 0.005) { self.jpeg(done, since: since ?? now) }; return }
            done(c.data); return
        }
        waiting.append(done)
        guard !busy else { return }
        busy = true
        queue.async { [self] in
            let t0 = CACurrentMediaTime()  // the rate counts from the start of a picture
            let data = encode(buffer)
            let ms = (CACurrentMediaTime() - t0) * 1000
            DispatchQueue.main.async { [self] in
                busy = false
                if let data { cached = (count, data, t0); made += 1; madeMs.append(ms); bytes = data.count }
                let w = waiting; waiting = []
                w.forEach { $0(data ?? cached?.data) }
            }
        }
    }
    /// Requests, new pictures and the median time to make one since the last call (for the log).
    func drainCounts() -> (requests: Int, made: Int, ms: Double?, bytes: Int) {
        defer { requests = 0; made = 0; madeMs = [] }
        return (requests, made, madeMs.isEmpty ? nil : madeMs.sorted()[madeMs.count / 2], bytes)
    }

    private func encode(_ frame: CVPixelBuffer) -> Data? {
        guard CVPixelBufferGetPlaneCount(frame) == 2 else { return nil }
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        func plane(_ i: Int) -> vImage_Buffer {
            vImage_Buffer(data: CVPixelBufferGetBaseAddressOfPlane(frame, i), height: vImagePixelCount(CVPixelBufferGetHeightOfPlane(frame, i)),
                          width: vImagePixelCount(CVPixelBufferGetWidthOfPlane(frame, i)), rowBytes: CVPixelBufferGetBytesPerRowOfPlane(frame, i))
        }
        var srcY = plane(0), srcC = plane(1)
        // Scaled first (2560x1440 to 960x540, chroma 1280x720 to 480x270), then converted: a seventh of the pixels.
        guard vImageScale_Planar8(&srcY, &y, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
              vImageScale_CbCr8(&srcC, &cbcr, nil, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
              vImageConvert_420Yp8_CbCr8ToARGB8888(&y, &cbcr, &argb, &conversion, nil, 255, vImage_Flags(kvImageNoFlags)) == kvImageNoError,
              let space = CGColorSpace(name: CGColorSpace.itur_709),
              let context = CGContext(data: argb.data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: argb.rowBytes,
                                      space: space, bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
              let image = context.makeImage() else { return nil }
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.75] as CFDictionary)
        return CGImageDestinationFinalize(out) ? data as Data : nil
    }
}

// MARK: fg60:// files

/// `fg60://app/<path>`: files of the ui folder (never outside it), `fg60://app/preview.jpg` the live preview (204 while
/// there is no picture or the control window is hidden).
final class SchemeHandler: NSObject, WKURLSchemeHandler {
    weak var ui: ControlUI?
    private var live = Set<ObjectIdentifier>()
    static let types = ["html": "text/html; charset=utf-8", "js": "text/javascript; charset=utf-8", "mjs": "text/javascript; charset=utf-8",
                        "css": "text/css; charset=utf-8", "json": "application/json", "svg": "image/svg+xml", "png": "image/png",
                        "jpg": "image/jpeg", "jpeg": "image/jpeg", "gif": "image/gif", "webp": "image/webp", "avif": "image/avif",
                        "ico": "image/x-icon", "woff2": "font/woff2", "woff": "font/woff", "ttf": "font/ttf", "otf": "font/otf",
                        "mp4": "video/mp4", "webm": "video/webm", "txt": "text/plain; charset=utf-8", "md": "text/plain; charset=utf-8", "wasm": "application/wasm"]

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        live.insert(ObjectIdentifier(task))
        guard let url = task.request.url else { return finish(task, 400, nil, "text/plain") }
        if url.path == "/preview.jpg" || url.path == "/tint.jpg" {
            // preview: 204 too while the output itself is in the preview (it covers the page's picture);
            // tint (the Glas theme's background glow, every few seconds) gets the picture then as well
            guard let ui, ui.visible, url.path == "/tint.jpg" || !(outputRunning && outputInPreview) else { return finish(task, 204, nil, "image/jpeg") }
            let answer = { [weak self, weak ui] in
                guard let ui else { return }
                (url.path == "/tint.jpg" ? ui.tint : ui.preview).jpeg { data in self?.finish(task, data == nil ? 204 : 200, data, "image/jpeg") }
            }
            if ui.frozen, !PreviewMaker.explicit { ui.park(answer) } else { answer() }
            return
        }
        let file = uiDir.appendingPathComponent(String(url.path.dropFirst())).standardizedFileURL.resolvingSymlinksInPath()
        guard file.path.hasPrefix(uiRoot + "/"), let data = try? Data(contentsOf: file) else {
            if url.path.hasPrefix("/themes/"), url.pathExtension == "html" { return finish(task, 200, Data(SchemeHandler.missingTheme.utf8), SchemeHandler.types["html"]!) }
            return finish(task, 404, Data("not found".utf8), "text/plain")
        }
        finish(task, 200, data, SchemeHandler.types[file.pathExtension.lowercased()] ?? "application/octet-stream")
    }
    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) { live.remove(ObjectIdentifier(task)) }

    private func finish(_ task: WKURLSchemeTask, _ status: Int, _ data: Data?, _ type: String) {
        guard live.remove(ObjectIdentifier(task)) != nil else { return }  // stopped meanwhile: WebKit throws if answered
        let headers = ["Content-Type": type, "Content-Length": String(data?.count ?? 0), "Cache-Control": "no-store"]
        task.didReceive(HTTPURLResponse(url: task.request.url ?? URL(string: "fg60://app/")!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!)
        if let data, !data.isEmpty { task.didReceive(data) }
        task.didFinish()
    }

    /// When a theme file is missing (an installed app without themes, a theme removed).
    static let missingTheme = """
    <!doctype html><html><head><meta charset="utf-8"><script src="../bridge.js"></script>
    <style>html,body{margin:0;height:100%;background:#1C1C1B;color:#E4E4E0;font:13px -apple-system,sans-serif}
    main{padding:72px 32px}h1{font-size:20px;font-weight:600;margin:0 0 8px}p{color:#A3A39E;margin:4px 0}
    i.l{position:absolute;left:20px;top:22px;width:52px;height:12px}</style></head>
    <body><i class="l" id="l"></i><main><h1>VIctor</h1><p>Dieses Theme fehlt. Darstellung → anderes Theme wählen.</p><p id="s"></p></main>
    <script>fg60App.chrome(document.getElementById('l'));fg60App.on(s=>{document.getElementById('s').textContent=
    (s.running?'Läuft':'Gestoppt')+' · '+s.source.name+' · '+s.mode+' · '+s.fps+' fps · lag '+s.lag+' ms';});</script></body></html>
    """
}

// MARK: Web view

/// The theme fills the whole window, title bar area included. The top band (down to twice the traffic lights' centre)
/// moves the window where the page has nothing to click (the page tells, see `dragScript`), double-click zooms.
final class ControlWebView: WKWebView {
    var dragFree = false
    var band: CGFloat = 28
    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let fromTop = isFlipped ? p.y : bounds.height - p.y
        if dragFree, fromTop < band, let w = window {
            if event.clickCount == 2 {
                switch UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") {
                case "Minimize": w.miniaturize(nil)
                case "None": break
                default: w.zoom(nil)
                }
            } else { w.performDrag(with: event) }
            return
        }
        super.mouseDown(with: event)
    }
    /// The pointer entered or left the page (the control window then checks whether it is in use).
    var onHover: (() -> Void)?
    private var hoverArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if hoverArea == nil {
            let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
            addTrackingArea(a); hoverArea = a
        }
    }
    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        if event.trackingArea == hoverArea { onHover?() }
    }
    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if event.trackingArea == hoverArea { onHover?() }
    }
}

// MARK: Control window

final class ControlUI: NSObject, NSWindowDelegate, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler, NSApplicationDelegate, NSMenuDelegate {
    let controlWindow: NSWindow
    let web: ControlWebView
    let sources = SourceManager()
    let preview = PreviewMaker()
    private(set) var glow: Glow!
    let tint = PreviewMaker(width: 64, height: 36)
    private let scheme: SchemeHandler
    private(set) var themeID: String
    private var loaded = false, shownOnce = false
    /// The control window can be seen (not hidden, minimized or covered): only then previews are made, state goes out 4x/s.
    private(set) var visible = false
    private var chrome: CGPoint?, placing = false
    private var ticks = 0
    private(set) var pushes = 0, commands = 0
    private var statusItem: StatusItem?
    private let themeMenu = FgMenu(title: "Darstellung"), controlMenu = FgMenu(title: "Steuerung"), devMenu = FgMenu(title: "Entwickler")
    private var themeList: [(id: String, name: String)] = []
    private var audioOuts: [[String: String]] = [], perm: [String: Any] = [:]
    private var selfTest: UISelfTest?
    private var audit: UIAudit?
    /// The theme's preview element (page points from the top left, corner radius): `fg60App.attachPreview` reports it.
    private var previewBox: (rect: NSRect, radius: CGFloat)?
    private var morphing = false
    private lazy var fullButton = FullscreenButton { [weak self] in self?.toggleFullscreen() }
    static let push4 = ProcessInfo.processInfo.environment["FG_UI_PUSH4"] == "1"
    /// Paused (state `paused`): while the output runs fullscreen and the control window is not in use, no state goes out and
    /// preview requests are held unanswered (the page keeps its last picture and draws nothing), unless FG_PREVIEW_FPS is
    /// set above 0. Every page update costs the output's pacing next to it (REPORT.txt, runs 5-6: 88.6 % on time live,
    /// 95.1 % paused, S21 93.2 %). FG_UI_FREEZE=0: never paused.
    static let freezeMode = ProcessInfo.processInfo.environment["FG_UI_FREEZE"] != "0"
    /// FG_UI_HIDE=1 (measuring): the web view is hidden (no drawing, no commits) while the output runs fullscreen and the
    /// control window is not key; shown again when it becomes key.
    static let hideMode = ProcessInfo.processInfo.environment["FG_UI_HIDE"] == "1"
    var frozen: Bool { ControlUI.freezeMode && outputRunning && isFullscreen && pushes > 0 && !live }
    /// In use: key or under the pointer, with input to the Mac in the last 5 s (a PS5 controller never reaches the Mac: the
    /// control window stays key all evening after a click on Start), or a command from the page in the last 5 s.
    var live: Bool { ((controlWindow.isKeyWindow || pointerOver) && ControlUI.idle() < 5) || CACurrentMediaTime() - pageCommandAt < 5 }
    /// The pointer is over the control window and nothing covers it there (a window appearing under a resting pointer gets
    /// no mouseEntered).
    var pointerOver: Bool { NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0) == controlWindow.windowNumber }
    /// Seconds since the last keyboard, mouse or trackpad input to this Mac (any app). The self-test sets `testIdle`.
    static var testIdle: Double?
    static func idle() -> Double { testIdle ?? CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
    var pageCommandAt = 0.0
    private var wasFrozen = false
    private var parked: [() -> Void] = []
    /// Preview request while frozen: answered once live again.
    func park(_ answer: @escaping () -> Void) { parked.append(answer) }
    /// In tick and on key/pointer changes: on every change exactly one state goes out (the page sees `paused`); thawing
    /// answers the held preview requests.
    @objc func checkFrozen() {
        let now = frozen
        guard now != wasFrozen else { return }
        wasFrozen = now
        print(String(format: "Control window: %@ (key %@, pointer over %@, idle %.1f s)", now ? "paused" : "live",
                     "\(controlWindow.isKeyWindow)", "\(pointerOver)", ControlUI.idle()))
        if !now { let p = parked; parked = []; p.forEach { $0() } }
        pushState(force: true)
    }

    override init() {
        _ = outputSince  // the output runs from here on
        themeID = ControlUI.initialTheme()
        // On the output's display: the output is the preview in this window (F morphs it to the whole display).
        let screen = homeScreen
        let vf = screen.visibleFrame, w = min(1360, vf.width), h = min(860, vf.height)
        // As main.swift places the output: with `screen:` the rect is relative to that screen's origin.
        controlWindow = NSWindow(contentRect: NSRect(x: vf.midX - screen.frame.minX - w / 2, y: vf.midY - screen.frame.minY - h / 2, width: w, height: h),
                                 styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false, screen: screen)
        let config = WKWebViewConfiguration()
        scheme = SchemeHandler()
        config.setURLSchemeHandler(scheme, forURLScheme: "fg60")
        web = ControlWebView(frame: NSRect(x: 0, y: 0, width: w, height: h), configuration: config)
        super.init()
        scheme.ui = self

        controlWindow.title = brand
        controlWindow.titleVisibility = .hidden
        controlWindow.titlebarAppearsTransparent = true
        controlWindow.contentMinSize = NSSize(width: min(1100, vf.width), height: min(720, vf.height))
        controlWindow.isReleasedWhenClosed = false
        controlWindow.tabbingMode = .disallowed
        controlWindow.delegate = self
        let bg = ControlUI.savedBackground(themeID)
        controlWindow.backgroundColor = bg
        if fg60.command == "app" { controlWindow.setFrameAutosaveName("fg60.control") }

        // No white flash: the web view draws no background of its own until the theme paints, the window shows the
        // theme's colour (remembered from its last load) and only appears once the theme has loaded.
        web.setValue(false, forKey: "drawsBackground")
        web.underPageBackgroundColor = bg
        web.navigationDelegate = self
        web.uiDelegate = self
        web.isInspectable = true  // Safari > Develop
        web.configuration.userContentController.add(self, name: "fg60")
        web.configuration.userContentController.addUserScript(WKUserScript(source: ControlUI.dragScript, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        if ProcessInfo.processInfo.environment["FG_UI_NORAF"] == "1" {  // measuring: page without requestAnimationFrame (30 Hz timers)
            web.configuration.userContentController.addUserScript(WKUserScript(source: "window.requestAnimationFrame = (cb) => setTimeout(() => cb(performance.now()), 33); window.cancelAnimationFrame = (id) => clearTimeout(id);",
                                                                               injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        if ProcessInfo.processInfo.environment["FG_UI_NOBLUR"] == "1" {  // measuring: what the themes' backdrop blur costs the output
            let css = "*{backdrop-filter:none!important;-webkit-backdrop-filter:none!important}"
            web.configuration.userContentController.addUserScript(WKUserScript(source: "document.head.appendChild(Object.assign(document.createElement('style'),{textContent:'\(css)'}))",
                                                                               injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        }
        // Glas glow: a native layer behind the (see-through) page, fed from the source frames (Glow.swift)
        if Glow.hz > 0 {
            web.configuration.userContentController.addUserScript(WKUserScript(source: "document.documentElement.classList.add('fg60-nglow');window.fg60NativeGlow=true;",
                                                                               injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let host = NSView(frame: web.frame)
        glow = Glow(background: bg)
        for v in [glow.view, web] { v.frame = host.bounds; v.autoresizingMask = [.width, .height]; host.addSubview(v) }
        controlWindow.contentView = host

        glow.start { [weak self] in self.map { $0.visible && !$0.frozen } ?? false }
        Renderer.measureGpu = true
        stats.keepFrames = true
        metrics.gpu.start()
        app.delegate = self
        outputWindow.delegate = self
        outputWindow.title = "\(brand) – Ausgabe"
        let twice = NSClickGestureRecognizer(target: self, action: #selector(toggleFullscreen))
        twice.numberOfClicksRequired = 2
        view.addGestureRecognizer(twice)  // double-click on the picture: fullscreen and back
        buildMenus()
        statusItem = StatusItem()
        if recordFile != nil, let recordPath { print("Recording (--record) to \(recordPath)") }

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(occlusionChanged), name: NSWindow.didChangeOcclusionStateNotification, object: controlWindow)
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                     NSWindow.didEndLiveResizeNotification, NSWindow.didExitFullScreenNotification, NSWindow.didDeminiaturizeNotification] {
            center.addObserver(self, selector: #selector(placeTrafficLightsSoon), name: name, object: controlWindow)
        }
        center.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if ControlUI.freezeMode {
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
                center.addObserver(self, selector: #selector(checkFrozen), name: name, object: controlWindow)
            }
            web.onHover = { [weak self] in self?.checkFrozen() }
        } else { print("Control window: FG_UI_FREEZE=0, never paused") }
        center.addObserver(self, selector: #selector(outputScreenChanged), name: NSWindow.didChangeScreenNotification, object: outputWindow)
        for b in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            guard let button = controlWindow.standardWindowButton(b) else { continue }
            button.postsFrameChangedNotifications = true
            center.addObserver(self, selector: #selector(buttonMoved), name: NSView.frameDidChangeNotification, object: button)
        }

        refreshLists()
        sources.refreshList()
        let timer = Timer(timeInterval: 0.25, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        web.load(URLRequest(url: ControlUI.themeURL(themeID)))
        // Shown anyway if the theme takes long.
        Timer.scheduledTimer(timeInterval: 3, target: self, selector: #selector(showFirstTime), userInfo: nil, repeats: false)
        print("Control window: theme \(themeID) from \(uiDir.path)")
    }

    /// Settings of the last run, on app launch only (scripts and tests start as their options say).
    func restore() {
        guard fg60.command == "app" else { return }
        if let name = prefs.string(forKey: "outputDisplay"), let s = NSScreen.screens.first(where: { $0.localizedName == name }), s != controlWindow.screen { moveOutput(to: s) }
        if prefs.object(forKey: "fps") == nil { applyPreset("ausgewogen") } else {
            setFps(prefs.integer(forKey: "fps"))
            renderer.lag = Double(prefs.integer(forKey: "lag")) / 1000
        }
        setMode(prefs.string(forKey: "mode") ?? "fg60")
        renderer.protectStatic = prefs.object(forKey: "protect") as? Bool ?? true
        overlayLevel = OverlayLevel(rawValue: prefs.string(forKey: "overlay") ?? "") ?? .aus
        wantFullscreen = false  // launch: the output in the preview; F, the button or a double-click make it fullscreen
        hudToast = ""
        updateHud()
    }

    /// Something changed (a command, a key, a menu): remember the settings and show it at once.
    func changed(save: Bool = true) {
        if save {
            prefs.set(currentMode(), forKey: "mode"); prefs.set(targetFps, forKey: "fps"); prefs.set(currentLag(), forKey: "lag")
            prefs.set(renderer.protectStatic, forKey: "protect"); prefs.set(overlayLevel.rawValue, forKey: "overlay")
            prefs.set(wantFullscreen, forKey: "fullscreen"); prefs.set(outputDisplayName, forKey: "outputDisplay")
        }
        pushState()
        statusItem?.update()
    }

    // MARK: Themes

    static let themeNames = ["v01": "Veyra nativ", "v02": "Hell", "v03": "Studio", "v04": "Docks", "v05": "Instrument",
                             "v06": "Swiss", "v07": "Cockpit", "v08": "Einfach", "v09": "Telemetrie", "v10": "Liquid Glass"]
    /// themes/*.html without the ones starting with "_" (tests), by file name.
    static func themes() -> [(id: String, name: String)] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: uiDir.appendingPathComponent("themes").path)) ?? []
        // Vorerst nur Glas (v10): die anderen Themes sind auskommentiert, ihre Dateien bleiben. Wieder alle: Zeile mit hasPrefix("v10") raus.
        return files.filter { $0.hasSuffix(".html") && !$0.hasPrefix("_") }
            .filter { $0.hasPrefix("v10") }
            .sorted().map { file in
            let id = String(file.dropLast(5))
            return (id, themeNames[String(id.prefix(3))] ?? id.split(separator: "-").dropFirst().joined(separator: " ").capitalized)
        }
    }
    static func initialTheme() -> String {
        if let t = ProcessInfo.processInfo.environment["FG_THEME"] { return t }
        if uiTest { return "_test" }
        let saved = prefs.string(forKey: "theme") ?? "v10-glas", all = themes()
        if all.contains(where: { $0.id == saved }) { return saved }
        if let first = all.first { return first.id }
        return FileManager.default.fileExists(atPath: uiDir.appendingPathComponent("themes/_test.html").path) ? "_test" : saved
    }
    static func themeURL(_ id: String) -> URL { URL(string: "fg60://app/themes/\(id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? id).html")! }
    static func savedBackground(_ id: String) -> NSColor {
        let rgb = (prefs.array(forKey: "themeBg." + id) as? [Double]) ?? [0x1C / 255.0, 0x1C / 255.0, 0x1B / 255.0]
        return rgb.count == 3 ? NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1) : .windowBackgroundColor
    }
    func setTheme(_ id: String) {
        guard FileManager.default.fileExists(atPath: uiDir.appendingPathComponent("themes/\(id).html").path) else { print("Theme \(id): no such file"); return }
        themeID = id
        if !id.hasPrefix("_") { prefs.set(id, forKey: "theme") }
        loaded = false
        let bg = ControlUI.savedBackground(id)
        controlWindow.backgroundColor = bg; web.underPageBackgroundColor = bg
        web.load(URLRequest(url: ControlUI.themeURL(id)))
        print("Theme: \(id)")
    }

    // MARK: Web view delegates

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        loaded = true
        pushState(force: true)
        // The theme's own colour behind everything (resizing, overscroll, the next launch before it has loaded).
        let js = "(()=>{for(const e of [document.querySelector('.win'),document.body,document.documentElement]){if(!e)continue;const c=getComputedStyle(e).backgroundColor;if(c&&!/rgba\\(.*,\\s*0\\)$/.test(c)&&c!=='transparent')return c}return ''})()"
        webView.evaluateJavaScript(js) { [weak self] result, _ in self?.adoptBackground(result as? String ?? "") }
        showFirstTime()
        if uiTest, selfTest == nil { selfTest = UISelfTest(ui: self); selfTest?.start() }
        if let dir = uiAuditDir {
            if audit == nil {
                let only = ProcessInfo.processInfo.environment["FG_UIAUDIT_THEMES"]?.split(separator: ",").map(String.init)  // optional: just these
                audit = UIAudit(ui: self, dir: dir, themes: themeList.map(\.id).filter { !$0.hasPrefix("_") && (only?.contains($0) ?? true) }); audit?.next()
            } else { audit?.pageLoaded() }
        }
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { print("Theme failed: \(error.localizedDescription)"); showFirstTime() }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { print("Theme failed: \(error.localizedDescription)"); showFirstTime() }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { print("Theme: web content process ended, reloading"); loaded = false; webView.reload() }
    /// fg60:// stays in the window; web links open in the browser.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url, let s = url.scheme?.lowercased() else { return decisionHandler(.cancel) }
        if s == "fg60" || s == "about" { return decisionHandler(.allow) }
        if ["http", "https", "mailto", "x-apple.systempreferences"].contains(s) { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") { NSWorkspace.shared.open(url) }
        return nil
    }

    private func adoptBackground(_ css: String) {
        let parts = css.components(separatedBy: CharacterSet(charactersIn: "0123456789.").inverted).compactMap(Double.init)
        guard parts.count >= 3 else { return }
        let rgb = parts.prefix(3).map { $0 / 255 }
        prefs.set(rgb, forKey: "themeBg." + themeID)
        let c = NSColor(srgbRed: rgb[0], green: rgb[1], blue: rgb[2], alpha: 1)
        controlWindow.backgroundColor = c; web.underPageBackgroundColor = c
    }
    @objc private func showFirstTime() {
        guard !shownOnce else { return }
        shownOnce = true
        // With the output fullscreen the keys stay with the output window; else the control window takes the focus.
        // Regardless: started from a terminal fg60 is not the active app, and a plain orderFront would leave the
        // window under the terminal's (occluded: no state pushes, no preview).
        if isFullscreen { controlWindow.orderFrontRegardless() } else { controlWindow.makeKeyAndOrderFront(nil) }
        visible = controlWindow.occlusionState.contains(.visible)
        placeTrafficLights()
        dock()
        print("Control window shown on \(controlWindow.screen?.localizedName ?? "?") at \(controlWindow.frame)")
    }

    // MARK: Commands (BRIDGE.md)

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let cmd = body["cmd"] as? String else { return }
        let value = body["value"].flatMap { $0 is NSNull ? nil : $0 }
        command(cmd, value)
    }
    private func number(_ v: Any?) -> Double? { (v as? NSNumber)?.doubleValue ?? (v as? String).flatMap(Double.init) }
    private func bool(_ v: Any?) -> Bool? { (v as? NSNumber)?.boolValue ?? (v as? String).map { $0 == "true" || $0 == "1" } }

    func command(_ cmd: String, _ value: Any?) {
        switch cmd {
        case "_drag": web.dragFree = bool(value) ?? false; return
        case "chrome":
            guard let d = value as? [String: Any], let x = number(d["x"]), let y = number(d["y"]) else { return }
            chrome = CGPoint(x: x, y: y); placeTrafficLights(); return
        case "log": print("UI: \(value.map { "\($0)" } ?? "")"); return
        case "previewRect":
            guard let d = value as? [String: Any], let x = number(d["x"]), let y = number(d["y"]), let w = number(d["w"]), let h = number(d["h"]) else { return }
            previewBox = (NSRect(x: x, y: y, width: w, height: h), CGFloat(number(d["r"]) ?? 0)); dock(); return
        default: break
        }
        commands += 1
        pageCommandAt = CACurrentMediaTime(); checkFrozen()
        if !["volume"].contains(cmd) { print("UI command: \(cmd)\(value.map { " \($0)" } ?? "")") }
        var save = true
        switch cmd {
        case "start": startOutput()
        case "stop": stopOutput()
        case "mode": if let m = value as? String { setMode(m) }
        case "fps":
            guard let n = number(value).map({ Int($0.rounded()) }) else { break }
            if renderer.standard { fpsBeforeStandard = n } else { setFps(n) }
        case "lag": if let ms = number(value) { renderer.lag = min(max(ms, 0), 200) / 1000; updateHud() }
        case "preset": if let p = value as? String { applyPreset(p) }
        case "protect": if let b = bool(value) { renderer.protectStatic = b; updateHud() }
        case "overlay": if let l = (value as? String).flatMap(OverlayLevel.init(rawValue:)) { setOverlayLevel(l) }
        case "original": setOriginal(bool(value) ?? false); save = false
        case "volume": if let v = number(value) { setVolume(Float(v / 100)) }
        case "muted": setMuted(bool(value) ?? !isMuted())
        case "audioOut": setAudioOut(value as? String ?? "")
        case "source": if let id = value as? String { sources.switchTo(id) }
        case "reconnect": sources.reconnect()
        case "display":
            let id = (value as? String) ?? number(value).map { String(Int($0)) }
            if let s = NSScreen.screens.first(where: { screenID($0) == id }) { moveOutput(to: s) }
        case "fullscreen": setFullscreenWanted(bool(value) ?? !wantFullscreen)
        case "record": setRecording(bool(value) ?? (recording == nil))
        case "recFolder": chooseRecFolder()
        case "screenshot": takeScreenshot()
        case "theme": if let id = value as? String { setTheme(id) }
        case "openSettings": openSettings(value as? String)
        case "reveal": reveal((value as? String).flatMap { $0.isEmpty ? nil : $0 }); save = false
        case "cancel": sources.cancel(); save = false
        case "mark": marker.mark(); save = false
        default: print("UI: unknown command \(cmd)"); return
        }
        changed(save: save)
    }

    private func chooseRecFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.prompt = "Wählen"; panel.message = "Ordner für Aufnahmen und Bildschirmfotos"
        panel.directoryURL = URL(fileURLWithPath: recFolder)
        panel.beginSheetModal(for: controlWindow) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            recFolder = url.path
            print("Recordings folder: \(url.path)")
            self?.changed(save: false)
        }
    }
    /// Camera / microphone never asked yet: macOS's own question; otherwise the privacy pane in System Settings.
    private func openSettings(_ what: String?) {
        let media: AVMediaType? = what == "kamera" ? .video : what == "mikrofon" ? .audio : nil
        if let media, AVCaptureDevice.authorizationStatus(for: media) == .notDetermined {
            AVCaptureDevice.requestAccess(for: media) { _ in DispatchQueue.main.async { controlUI?.permissionAnswered() } }
            return
        }
        let pane = what == "kamera" ? "Privacy_Camera" : what == "mikrofon" ? "Privacy_Microphone" : "Privacy_ScreenCapture"
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }
    func permissionAnswered() { refreshLists(); sources.retrySoon(); changed(save: false) }

    // MARK: State (BRIDGE.md), 4x a second and after each command

    private func j(_ v: Double?, _ digits: Double = 10) -> Any { v.flatMap { $0.isFinite ? decimal($0, digits == 100 ? 2 : 1) : nil } ?? NSNull() }

    func state() -> [String: Any] {
        let hz = displayHz
        var s: [String: Any] = ["v": 1]
        s["stand"] = ["name": stand, "note": standNote]
        s["running"] = outputRunning
        s["paused"] = frozen
        s["dev"] = devMode
        s["marks"] = marker.today()
        s["runSeconds"] = j(outputRunning ? CACurrentMediaTime() - outputSince : 0)
        s["mode"] = currentMode()
        s["fps"] = targetFps
        s["fpsChoices"] = fpsRates(hz)
        s["fpsAll"] = fpsRates(hz)
        s["lag"] = currentLag()
        s["lagSteps"] = lagSteps.map { Int($0) }
        s["protect"] = renderer.protectStatic
        s["overlay"] = overlayLevel.rawValue
        s["original"] = originalHeld
        s["preset"] = currentPreset() ?? "eigene"
        s["source"] = sources.current()
        s["sources"] = sources.list.map { ["id": $0.id, "name": $0.name, "kind": $0.kind, "available": $0.available] }
        s["display"] = displayInfo()
        s["displays"] = NSScreen.screens.map { ["id": screenID($0), "name": $0.localizedName, "hz": max($0.maximumFramesPerSecond, 60), "main": $0 == NSScreen.screens.first] as [String: Any] }
        let level: Double? = deviceSource?.levelDb.map(Double.init)
        s["audio"] = ["volume": Int((currentVolume() * 100).rounded()), "muted": isMuted(),
                      "out": deviceSource?.outputUID ?? prefs.string(forKey: "audioOutput") ?? "", "outs": audioOuts,
                      "level": j(level), "available": deviceSource?.volume != nil] as [String: Any]
        if let r = recording {
            let p = Recording.progress
            s["rec"] = ["seconds": j(CACurrentMediaTime() - r.start), "bytes": p.written * Recording.frameBytes, "frames": p.written,
                        "dropped": p.dropped, "failed": p.failed, "path": r.path] as [String: Any]
        } else { s["rec"] = NSNull() }
        s["recFolder"] = recFolder
        s["recFreeGB"] = j(recFreeGB())
        s["thermal"] = ["normal", "warm", "heiss", "kritisch"][min(3, ProcessInfo.processInfo.thermalState.rawValue)]
        s["screenshot"] = lastScreenshot ?? NSNull()
        s["perm"] = perm
        s["theme"] = themeID
        s["themes"] = themeList.map { ["id": $0.id, "name": $0.name] }
        s["toast"] = hudToast
        s["devFlags"] = ProcessInfo.processInfo.environment.keys.filter { $0.hasPrefix("FG_") && !["FG_UITEST", "FG_PREFS", "FG_THEME", "FG_UITEST_DIR"].contains($0) }
            .sorted().map { "\($0)=\(ProcessInfo.processInfo.environment[$0] ?? "")" }
        s["m"] = measured()
        return s
    }

    private func displayInfo() -> [String: Any] {
        let chosen = chosenScreen(), screen = chosen ?? outputWindow.screen ?? homeScreen
        var reason = ""
        if !outputRunning { reason = "Output stopped" }
        else if !isFullscreen { reason = "windowed" }
        else if let w = windowSource, w.isOn(outputWindow.screen) { reason = "source is on this display" }
        else if !outputWindow.isOpaque { reason = "window doesn’t cover everything" }
        return ["id": screenID(screen), "name": screen.localizedName, "hz": max(screen.maximumFramesPerSecond, 60),
                "fullscreen": outputRunning ? isFullscreen : wantFullscreen, "direct": reason.isEmpty, "why": reason, "connected": chosen != nil]
    }

    /// `drain` false (a mark): the frame gaps stay for the next state.
    func measured(drain: Bool = true) -> [String: Any] {
        let n = metrics.last, gaps = drain ? stats.drainFrames() : [], target = 1000 / Double(targetFps), gpu = metrics.gpu.values
        // GPU ms of a drawing command buffer: a new picture ("pic", the picture and the copy to the display) or the
        // same picture again ("hold", the copy alone); standard mode draws every refresh in full ("std").
        let pic = n.stages["pic"], hold = n.stages["hold"], std = n.stages["std"]
        let picture: Double? = std ?? pic.map { p in max(0, p - (hold ?? 0)) }
        return ["game": j(n.game), "out": j(outputRunning ? n.out : 0), "capture": j(n.capture), "punkt": j(outputRunning ? n.punkt : nil),
                "plus": j(metrics.plus?.ms), "plusMeasured": metrics.plus?.measured ?? false, "used": j(n.used), "motion": j(n.motion),
                "moment": j(n.age), "lead": j(n.lead), "gpuF": j(gpu.own), "gpuG": j(gpu.total),
                "stages": ["erfassung": j(n.stages["convert"], 100), "bewegung": j(n.motion, 100), "zwischenbild": j(picture, 100),
                           "anzeige": j(std == nil ? hold : nil, 100), "kette": j(n.stages["chain"], 100), "modell": j(n.stages["model"], 100)],
                "frames": gaps.map { decimal($0, 2) }, "late": gaps.filter { abs($0 - target) >= 1.5 }.count,
                "lost": sources.lost] as [String: Any]
    }

    func pushState(force: Bool = false) {
        guard loaded, force || !frozen, let data = try? JSONSerialization.data(withJSONObject: state()), let json = String(data: data, encoding: .utf8) else { return }
        web.evaluateJavaScript("window.fg60App && fg60App.receive(\(json))", completionHandler: nil)
        pushes += 1
    }

    @objc private func tick() {
        ticks += 1
        sources.tick()
        if let r = recording, Recording.progress.failed {
            print("Recording stopped after write errors: \(r.path)"); setRecording(false); showToast("Recording stopped — the drive couldn’t keep up")
        }
        if ticks % 8 == 0 { refreshLists(); sources.refreshList() }
        // 4x/s while it is seen; 1x/s when hidden, and while the output runs fullscreen and the control window is not the
        // key window (looked at in passing: each state makes the theme draw, next to the output; FG_UI_PUSH4=1: always 4x/s).
        let quiet = isFullscreen && outputRunning && !controlWindow.isKeyWindow && !pointerOver && !ControlUI.push4
        if ControlUI.hideMode, web.isHidden != (isFullscreen && outputRunning && !controlWindow.isKeyWindow) {
            web.isHidden.toggle(); print("Control window: web view \(web.isHidden ? "hidden" : "shown") (FG_UI_HIDE)")
        }
        if ControlUI.freezeMode { checkFrozen() }
        if (visible && !quiet) || ticks % 4 == 0 { pushState() }
        if ticks % 4 == 0 { statusItem?.update() }
        if ticks % 20 == 0 { logActivity() }
    }
    private var lastPushes = 0
    /// Every 5 s in the log: what goes to the theme and what the preview costs.
    private func logActivity() {
        let p = preview.drainCounts(), gpu = metrics.gpu.values
        let line = String(format: "UI: %.1f states/s, preview %.1f requests/s, %.1f new pictures/s (%@ ms each, %d KB), GPU fg60 %@ %% total %@ %%, %@",
                          Double(pushes - lastPushes) / 5, Double(p.requests) / 5, Double(p.made) / 5,
                          p.ms.map { String(format: "%.1f", $0) } ?? "-", p.bytes / 1024,
                          gpu.own.map { String(format: "%.1f", $0) } ?? "-", gpu.total.map { String(format: "%.0f", $0) } ?? "-",
                          visible ? "visible" : "hidden")
        lastPushes = pushes
        print(line)
    }
    private func refreshLists() {
        themeList = ControlUI.themes()
        audioOuts = [["uid": "", "name": "Systemstandard"]] + DeviceSource.outputDevices().map { ["uid": $0.uid, "name": $0.name] }
        let video = AVCaptureDevice.authorizationStatus(for: .video), audio = AVCaptureDevice.authorizationStatus(for: .audio)
        perm = ["camera": video == .authorized, "mic": audio == .authorized, "screen": CGPreflightScreenCaptureAccess(),
                "cameraAsked": video != .notDetermined, "micAsked": audio != .notDetermined]
    }

    // MARK: Windows

    @objc private func occlusionChanged() {
        let now = controlWindow.occlusionState.contains(.visible)
        guard now != visible else { return }
        visible = now
        if visible { pushState() }
    }
    /// Dock icon, status item, menu: fullscreen hides the control window, so this ends it (the picture goes back in the preview).
    func showControlWindow() {
        if isFullscreen, outputRunning { wantFullscreen = false; setFullscreen(false); changed(); return }
        controlWindow.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === outputWindow else { return true }
        stopOutput(); changed(save: false)  // closing the output stops it, fg60 stays
        return false
    }
    func windowWillClose(_ notification: Notification) {
        guard notification.object as? NSWindow === controlWindow else { return }
        print("Control window closed: quitting")
        app.terminate(nil)
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool { showControlWindow(); return true }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    @objc private func outputScreenChanged() {
        guard outputRunning, let s = outputWindow.screen, s.localizedName != outputDisplayName else { return }
        // Dragged there by hand (or macOS moved it): that is the output display now, unless the chosen one is gone.
        if chosenScreen() == nil { return }
        outputDisplayName = s.localizedName
        changed()
    }
    /// A display came or went: the output goes back to its display when that is there again.
    @objc private func screensChanged() {
        if let s = chosenScreen(), outputRunning, outputWindow.screen != s { moveOutput(to: s) }
        changed(save: false)
    }

    // MARK: Traffic lights

    /// The real window buttons where the theme's (hidden) dummies are: `chrome` = their left edge and vertical centre
    /// in page points from the top left. The title bar container is made tall enough (twice the centre) so the buttons
    /// are not clipped, then the three buttons are moved with their native spacing. AppKit lays the title bar out again
    /// on resizing, focus changes and the like: then it is done again (`buttonMoved`, the window notifications).
    @objc private func placeTrafficLightsSoon() { DispatchQueue.main.async { self.placeTrafficLights() } }
    @objc private func buttonMoved() { if !placing { placeTrafficLightsSoon() } }
    func placeTrafficLights() {
        guard let p = chrome, !controlWindow.styleMask.contains(.fullScreen),
              let close = controlWindow.standardWindowButton(.closeButton), let mini = controlWindow.standardWindowButton(.miniaturizeButton),
              let zoom = controlWindow.standardWindowButton(.zoomButton), let bar = close.superview, let box = bar.superview else { return }
        placing = true; defer { placing = false }
        let size = close.frame.size, gap = abs(mini.frame.minX - close.frame.minX)
        let height = max(ceil(2 * p.y), size.height + 4), winH = controlWindow.frame.height
        let frame = NSRect(x: 0, y: winH - height, width: controlWindow.frame.width, height: height)
        if box.frame != frame { box.frame = frame; box.layoutSubtreeIfNeeded() }
        // The circle is drawn centred in the button: its centre goes to (left edge + radius, centre line).
        let d = ControlUI.circle
        let centre = bar.convert(NSPoint(x: p.x + d / 2, y: winH - p.y), from: nil)
        for (i, b) in [close, mini, zoom].enumerated() {
            let origin = NSPoint(x: (centre.x - size.width / 2 + CGFloat(i) * gap).rounded(), y: (centre.y - size.height / 2).rounded())
            if b.frame.origin != origin { b.setFrameOrigin(origin) }
        }
    }
    /// Diameter of the buttons' circle in points (macOS 26: measured by `measureTrafficLights`).
    static var circle: CGFloat = 14

    /// Where the red close circle really is: the title bar drawn into a bitmap, red pixels found. (left, centre y, width)
    /// in points from the window's top left, nil if nothing red was found (window not key: the buttons are grey).
    func measureTrafficLights() -> (left: CGFloat, centreY: CGFloat, width: CGFloat, height: CGFloat)? {
        guard let frameView = controlWindow.contentView?.superview else { return nil }
        let rect = NSRect(x: 0, y: frameView.bounds.height - 120, width: 240, height: 120)
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: rect) else { return nil }
        frameView.cacheDisplay(in: rect, to: rep)
        let scale = CGFloat(rep.pixelsWide) / rect.width
        var minX = Int.max, maxX = -1, minY = Int.max, maxY = -1
        for py in 0..<rep.pixelsHigh {
            for px in 0..<(rep.pixelsWide / 2) {  // the close button is the leftmost: the left half is enough
                guard let c = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                if c.redComponent > 0.85, c.greenComponent < 0.5, c.blueComponent < 0.5, c.alphaComponent > 0.5 {
                    minX = min(minX, px); maxX = max(maxX, px); minY = min(minY, py); maxY = max(maxY, py)
                }
            }
        }
        guard maxX >= 0 else { return nil }
        return (CGFloat(minX) / scale, CGFloat(minY + maxY + 1) / 2 / scale, CGFloat(maxX - minX + 1) / scale, CGFloat(maxY - minY + 1) / scale)
    }
    var chromePoint: CGPoint? { chrome }
    func titlebarDescription() -> String {
        guard let close = controlWindow.standardWindowButton(.closeButton), let bar = close.superview, let box = bar.superview else { return "?" }
        return "close \(close.frame) in \(type(of: bar)) \(bar.frame) flipped \(bar.isFlipped) in \(type(of: box)) \(box.frame); mini \(controlWindow.standardWindowButton(.miniaturizeButton)?.frame ?? .zero)"
    }

    // MARK: Menus

    private func item(_ title: String, _ action: Selector?, _ key: String = "", _ mods: NSEvent.ModifierFlags = [], tag: Int = 0, target: AnyObject? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.keyEquivalentModifierMask = mods; i.tag = tag; i.target = target ?? (action == nil ? nil : self)
        return i
    }
    private static func key(_ code: Int) -> String { String(Character(UnicodeScalar(UInt32(code))!)) }
    private func buildMenus() {
        let main = FgMenu()
        func add(_ title: String, _ menu: NSMenu) { let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.submenu = menu; main.addItem(i) }
        let appMenu = FgMenu(title: "fg60")
        appMenu.addItem(item("Über \(brand)", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: app))
        appMenu.addItem(.separator())
        appMenu.addItem(item("Einstellungen …", #selector(menuShowControl), ",", [.command]))
        appMenu.addItem(.separator())
        appMenu.addItem(item("\(brand) beenden", #selector(NSApplication.terminate(_:)), "q", [.command], target: app))
        add(brand, appMenu)
        themeMenu.delegate = self
        add("Darstellung", themeMenu)
        controlMenu.delegate = self
        add("Steuerung", controlMenu)
        devMenu.delegate = self
        add("Entwickler", devMenu)
        let windows = FgMenu(title: "Fenster")
        windows.addItem(item("Steuerfenster", #selector(menuShowControl), "1", [.command]))
        windows.addItem(item("Ausgabefenster", #selector(menuShowOutput)))
        windows.addItem(.separator())
        windows.addItem(item("Im Dock ablegen", #selector(NSWindow.performMiniaturize(_:)), "m", [.command], target: nil))
        windows.items.last?.target = nil
        add("Fenster", windows)
        app.mainMenu = main
        app.windowsMenu = windows
        menuNeedsUpdate(themeMenu); menuNeedsUpdate(controlMenu)
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        if menu === themeMenu {
            for t in ControlUI.themes() {
                let i = item(t.name, #selector(menuTheme(_:))); i.representedObject = t.id; i.state = t.id == themeID ? .on : .off
                menu.addItem(i)
            }
            if menu.items.isEmpty { menu.addItem(item("Keine Themes in \(uiDir.path)", nil)) }
            return
        }
        if menu === devMenu {
            let on = item("Entwicklermodus", #selector(menuAction(_:)), tag: 51); on.state = devMode ? .on : .off
            menu.addItem(on)
            if devMode { menu.addItem(item("Bildfehler markieren", #selector(menuAction(_:)), "b", tag: 50)) }
            menu.addItem(item("Markierungen zeigen …", #selector(menuAction(_:)), tag: 52))
            return
        }
        guard menu === controlMenu else { return }
        let up = ControlUI.key(NSUpArrowFunctionKey), down = ControlUI.key(NSDownArrowFunctionKey)
        let left = ControlUI.key(NSLeftArrowFunctionKey), right = ControlUI.key(NSRightArrowFunctionKey)
        menu.addItem(item(outputRunning ? "Ausgabe stoppen" : "Ausgabe starten", #selector(menuAction(_:)), " ", tag: 1))
        menu.addItem(.separator())
        for (i, p) in ["fluessig", "ausgewogen", "schnell"].enumerated() {
            let it = item(presetNames[p]!, #selector(menuAction(_:)), "\(i + 1)", tag: 10 + i); it.state = currentPreset() == p ? .on : .off
            menu.addItem(it)
        }
        menu.addItem(.separator())
        menu.addItem(item("Bildrate runter", #selector(menuAction(_:)), "[", tag: 20))
        menu.addItem(item("Bildrate hoch", #selector(menuAction(_:)), "]", tag: 21))
        menu.addItem(item("Reaktion schneller", #selector(menuAction(_:)), left, tag: 22))
        menu.addItem(item("Bild ruhiger", #selector(menuAction(_:)), right, tag: 23))
        let apple = item("Zwischenbilder: Apple", #selector(menuAction(_:)), "m", tag: 24); apple.state = renderer.standard ? .on : .off
        menu.addItem(apple)
        let orig = item("Original zeigen (V halten)", #selector(menuAction(_:)), "v", [.shift], tag: 25); orig.state = currentMode() == "aus" ? .on : .off
        menu.addItem(orig)
        let names: [OverlayLevel: String] = [.aus: "aus", .kompakt: "kompakt", .ausfuehrlich: "ausführlich"]
        menu.addItem(item("Leistung im Spielbild: \(names[overlayLevel]!)", #selector(menuAction(_:)), "h", tag: 26))
        menu.addItem(.separator())
        let full = item("Vollbild", #selector(menuAction(_:)), "f", tag: 30); full.state = (outputRunning ? isFullscreen : wantFullscreen) ? .on : .off
        menu.addItem(full)
        menu.addItem(item("Lauter", #selector(menuAction(_:)), up, tag: 31))
        menu.addItem(item("Leiser", #selector(menuAction(_:)), down, tag: 32))
        let mute = item("Ton aus", #selector(menuAction(_:)), "0", tag: 33); mute.state = isMuted() ? .on : .off
        menu.addItem(mute)
        menu.addItem(.separator())
        menu.addItem(item(recording == nil ? "Aufnahme starten" : "Aufnahme beenden", #selector(menuAction(_:)), "r", tag: 40))
        menu.addItem(item("Bildschirmfoto", #selector(menuAction(_:)), "s", [.shift], tag: 41))
        menu.addItem(item("Aufnahmeordner zeigen", #selector(menuAction(_:)), tag: 42))
        menu.addItem(item("Quelle neu verbinden", #selector(menuAction(_:)), tag: 43))
    }
    @objc private func menuShowControl() { showControlWindow() }
    @objc private func menuShowOutput() { if !outputRunning { startOutput() } else if outputInPreview { showControlWindow() } else { outputWindow.makeKeyAndOrderFront(nil) }; changed(save: false) }
    @objc private func menuTheme(_ sender: NSMenuItem) { if let id = sender.representedObject as? String { setTheme(id); changed(save: false) } }
    @objc func menuAction(_ sender: NSMenuItem) {
        switch sender.tag {
        case 1: toggleOutput()
        case 10, 11, 12: applyPreset(["fluessig", "ausgewogen", "schnell"][sender.tag - 10])
        case 20: stepRate(-1)
        case 21: stepRate(1)
        case 22: stepLag(-1)
        case 23: stepLag(1)
        case 24: setMode(renderer.standard ? "fg60" : "apple")
        case 25: setMode(currentMode() == "aus" ? "fg60" : "aus")
        case 26: cycleOverlay()
        case 30: setFullscreenWanted(!(outputRunning ? isFullscreen : wantFullscreen))
        case 31: setVolume(currentVolume() + 0.1)
        case 32: setVolume(currentVolume() - 0.1)
        case 33: setMuted(!isMuted())
        case 40: setRecording(recording == nil)
        case 41: takeScreenshot()
        case 42:
            try? FileManager.default.createDirectory(atPath: recFolder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(URL(fileURLWithPath: recFolder))
        case 43: sources.reconnect()
        case 50: marker.mark()
        case 51: devMode.toggle(); print("Developer mode \(devMode ? "on" : "off")")
        case 52: reveal(FileManager.default.fileExists(atPath: recFolder + "/marks") ? recFolder + "/marks" : recFolder)
        default: return
        }
        changed(save: [10, 11, 12, 20, 21, 22, 23, 24, 25, 26, 30].contains(sender.tag))
    }

    static let dragScript = """
    (() => {
      const h = window.webkit && webkit.messageHandlers && webkit.messageHandlers.fg60; if (!h) return;
      const SEL = 'button,a[href],input,select,textarea,label,summary,details,[role=button],[role=slider],[role=switch],[role=tab],' +
        '[role=menuitem],[role=radio],[role=checkbox],[role=option],[role=listbox],[role=dialog],[role=menu],[contenteditable=""],' +
        '[contenteditable=true],[tabindex]:not([tabindex="-1"]),[data-nodrag],[data-act],[data-pop],[onclick]';
      let last = null;
      const tell = (free) => { if (free !== last) { last = free; h.postMessage({cmd: '_drag', value: free}); } };
      addEventListener('mousemove', (e) => {
        if (e.clientY > 120) return tell(false);
        const el = document.elementFromPoint(e.clientX, e.clientY);
        tell(!!el && !el.closest(SEL) && getComputedStyle(el).cursor !== 'pointer');
      }, {capture: true, passive: true});
      addEventListener('mouseleave', () => tell(false));
    })();
    """
}

/// Menus whose plain keys (and Shift + key) only show the output window's keys: they never take a key from the theme
/// or the output window's own handling. Command keys work as usual.
final class FgMenu: NSMenu {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option]).isEmpty { return false }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: Status item

/// The VI mark in the menu bar: output on/off, presets, volume. Red while recording, dimmed while the output is stopped.
final class StatusItem: NSObject, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let slider = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private var shown = ""

    override init() {
        super.init()
        // The app icon's mark as a template: V with one faint echo along its motion vector, and the I (brand/make-logo.py)
        let glyph = NSImage(size: NSSize(width: 24, height: 16), flipped: false) { _ in
            func v(_ dx: CGFloat, _ dy: CGFloat) -> NSBezierPath {
                let p = NSBezierPath(); p.move(to: NSPoint(x: 5 + dx, y: 13 + dy)); p.line(to: NSPoint(x: 10 + dx, y: 3 + dy)); p.line(to: NSPoint(x: 15 + dx, y: 13 + dy)); return p
            }
            let i = NSBezierPath(); i.move(to: NSPoint(x: 20, y: 13)); i.line(to: NSPoint(x: 20, y: 3))
            for (p, a) in [(v(-2, 1.4), 0.35), (v(0, 0), 1.0), (i, 1.0)] {
                p.lineWidth = 2.4; p.lineCapStyle = .round; p.lineJoinStyle = .round
                NSColor.black.withAlphaComponent(a).setStroke(); p.stroke()
            }
            return true
        }
        glyph.isTemplate = true
        item.button?.image = glyph
        item.button?.toolTip = brand
        slider.target = self; slider.action = #selector(volumeChanged); slider.isContinuous = true
        slider.frame = NSRect(x: 20, y: 4, width: 200, height: 24)
        let menu = NSMenu(); menu.delegate = self; item.menu = menu
        update()
    }
    func update() {
        let now = "\(outputRunning) \(recording != nil)"
        guard now != shown else { return }
        shown = now
        item.button?.contentTintColor = recording != nil ? .systemRed : nil
        item.button?.alphaValue = outputRunning ? 1 : 0.5
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let n = metrics.last
        let head = NSMenuItem(title: "\(brand) · \(outputRunning ? "läuft" : "bereit") · \(controlUI?.sources.name ?? "")", action: nil, keyEquivalent: "")
        head.isEnabled = false; menu.addItem(head)
        if outputRunning, metrics.seen {
            let gpu = metrics.gpu.values
            let line = String(format: "%.0f → %.0f fps · %@ · GPU %@ / %@ %%", n.game, n.out, n.punkt.map { String(format: "%.0f %%", $0) } ?? "–",
                              gpu.own.map { String(format: "%.0f", $0) } ?? "–", gpu.total.map { String(format: "%.0f", $0) } ?? "–")
            let m = NSMenuItem(title: line, action: nil, keyEquivalent: ""); m.isEnabled = false; menu.addItem(m)
        }
        menu.addItem(.separator())
        menu.addItem(entry(outputRunning ? "Ausgabe stoppen" : "Ausgabe starten", 1))
        menu.addItem(.separator())
        for (i, p) in ["fluessig", "ausgewogen", "schnell"].enumerated() {
            let e = entry(presetNames[p]!, 10 + i); e.state = currentPreset() == p ? .on : .off; menu.addItem(e)
        }
        menu.addItem(.separator())
        let title = NSMenuItem(title: "Lautstärke", action: nil, keyEquivalent: ""); title.isEnabled = false; menu.addItem(title)
        slider.doubleValue = Double(currentVolume())
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 32)); box.addSubview(slider)
        let row = NSMenuItem(); row.view = box; menu.addItem(row)
        let mute = entry("Ton aus", 33); mute.state = isMuted() ? .on : .off; menu.addItem(mute)
        menu.addItem(.separator())
        if devMode { menu.addItem(entry("Bildfehler markieren", 50)) }
        menu.addItem(entry("Steuerfenster öffnen", 2))
        let quit = NSMenuItem(title: "\(brand) beenden", action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""); quit.target = app
        menu.addItem(quit)
    }
    private func entry(_ title: String, _ tag: Int) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: #selector(pick(_:)), keyEquivalent: ""); i.target = self; i.tag = tag
        return i
    }
    @objc private func pick(_ sender: NSMenuItem) {
        if sender.tag == 2 { controlUI?.showControlWindow(); return }
        controlUI?.menuAction(sender)
    }
    @objc private func volumeChanged() { setVolume(Float(slider.doubleValue)); controlUI?.changed(save: false) }
}

// MARK: Sources

/// The source list (capture cards, PS Remote Play / chiaki windows, the demo, a replay), switching at runtime, and the
/// source's state: keine | verbinden | signal | kein-signal | getrennt. A card that goes away is connected again when
/// it is back (notifications, and a look every 2 s); with no source at all the first one that appears is taken.
final class SourceManager: NSObject {
    struct Entry { let id: String, name: String, kind: String, available: Bool }
    private(set) var id: String?, name = "", kind = "karte", state = "keine", format = "", note = ""
    private(set) var list: [Entry] = []
    private var lastCount = 0, lastFrameAt = 0.0, connectingSince = 0.0, retryAt = 0.0, attempts = 0, droppedBefore = 0
    private var busy = false
    /// `cancel`: no automatic attempts until a source is picked or reconnected; `generation` voids an attempt under way.
    private var cancelled = false, generation = 0

    override init() {
        super.init()
        let c = NotificationCenter.default
        c.addObserver(self, selector: #selector(deviceConnected(_:)), name: AVCaptureDevice.wasConnectedNotification, object: nil)
        c.addObserver(self, selector: #selector(deviceDisconnected(_:)), name: AVCaptureDevice.wasDisconnectedNotification, object: nil)
        c.addObserver(self, selector: #selector(sessionError(_:)), name: AVCaptureSession.runtimeErrorNotification, object: nil)
    }
    /// Card frames AVFoundation dropped since the start (all sessions).
    var lost: Int { droppedBefore + (deviceSource?.dropped ?? 0) }

    func current() -> [String: Any] {
        ["id": (id as Any?) ?? NSNull(), "name": name, "kind": kind, "state": state, "format": format, "audio": deviceSource?.volume != nil, "note": note]
    }

    /// Every 0.25 s: frames coming or not.
    func tick() {
        let now = CACurrentMediaTime(), count = pipeline.received
        if count != lastCount {
            lastCount = count; lastFrameAt = now
            if state == "verbinden" || state == "kein-signal" {
                if state == "kein-signal" { showToast("Signal’s back") }
                state = "signal"; attempts = 0; note = ""; controlUI?.changed(save: false)
            }
        } else if kind == "karte", !busy {
            // A card sends frames all the time (60 Hz, repeats included): none for a second means no picture on its input.
            if (state == "signal" && now - lastFrameAt > 1) || (state == "verbinden" && now - connectingSince > 1.5) {
                state = "kein-signal"; print("Source: no frames for 1 s (\(name))"); controlUI?.changed(save: false)
            }
        }
        if (state == "getrennt" || state == "keine"), !busy, !cancelled, now >= retryAt { retryAt = now + 2; retry() }
    }
    func retrySoon() { retryAt = 0 }

    func refreshList() {
        var l: [Entry] = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
            .map { Entry(id: "dev:" + $0.uniqueID, name: $0.localizedName, kind: "karte", available: true) }
        l += SourceManager.playerWindows().map { Entry(id: "win:" + $0, name: $0, kind: "fenster", available: true) }
        l.append(Entry(id: "demo", name: "Demo-Szene", kind: "demo", available: true))
        if command == "replay" { l.append(Entry(id: "replay", name: SourceManager.replayName, kind: "wiedergabe", available: true)) }
        if let id, !l.contains(where: { $0.id == id }) { l.insert(Entry(id: id, name: name, kind: kind, available: false), at: 0) }
        list = l
    }
    static var replayName: String { target.split(separator: " ").map { ($0 as NSString).lastPathComponent }.joined(separator: ", ") }
    /// Apps named PS Remote Play or chiaki with a normal window (owner names need no screen recording permission).
    static func playerWindows() -> [String] {
        let windows = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var names: [String] = []
        for w in windows {
            guard let owner = w[kCGWindowOwnerName as String] as? String, w[kCGWindowLayer as String] as? Int == 0,
                  w[kCGWindowOwnerPID as String] as? pid_t != getpid(),
                  ["Remote Play", "chiaki"].contains(where: { owner.localizedCaseInsensitiveContains($0) }),
                  let b = (w[kCGWindowBounds as String] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }), b.width >= 320, b.height >= 180,
                  !names.contains(owner) else { continue }
            names.append(owner)
        }
        return names
    }

    /// After main.swift started a source (command line, launch): take it as the current one.
    func adoptStarted() {
        let now = CACurrentMediaTime()
        if let d = deviceSource, let dev = d.device { id = "dev:" + dev.uniqueID; name = dev.localizedName; kind = "karte"; format = d.format }
        else if let w = windowSource {
            id = "win:" + w.appName; name = w.appName; kind = "fenster"; format = "Window · 2560×1440"
            w.onStop = { [weak self] error in self?.lostWindow(error.localizedDescription) }
        } else if demoSource != nil { id = "demo"; name = "Demo-Szene"; kind = "demo"; format = "2560×1440 · 60 Hz" }
        else if command == "replay", sourceGate.open { id = "replay"; name = SourceManager.replayName; kind = "wiedergabe"; format = "Recording" }
        else if command == "game", game != nil { id = "game"; name = "\(brand) game"; kind = "demo"; format = "2560×1440 · 60 Hz" }
        else { return }
        // Frames make it "signal" (tick); a window only sends frames when its picture changes.
        state = kind == "fenster" ? "signal" : "verbinden"; connectingSince = now; note = ""
        refreshList()
        controlUI?.changed(save: false)
        print("Source: \(name) (\(kind))")
    }
    func noneFound() { id = nil; name = ""; state = "keine"; note = "Keine Quelle gefunden"; retryAt = CACurrentMediaTime() + 2; print("Source: none found, looking again every 2 s") }
    func failed(_ message: String) { state = id == nil ? "keine" : "getrennt"; note = message; retryAt = CACurrentMediaTime() + 2; print("Source: \(message)") }
    /// App launch: the source of the last run, if it is there.
    func startRemembered() async -> Bool {
        refreshList()
        guard let saved = prefs.string(forKey: "source"), list.contains(where: { $0.id == saved && $0.available }) else { return false }
        await switchNow(saved)
        return state != "keine" && state != "getrennt"
    }

    /// Another source (from the list). The old one is stopped first and the pipeline forgets its frames.
    func switchTo(_ newID: String) {
        guard !busy else { print("Source: still switching"); return }
        guard command != "game" else { print("Source: the game's frames cannot be switched off"); return }
        cancelled = false
        Task { @MainActor in await self.switchNow(newID) }
    }
    func reconnect() { cancelled = false; if let id { switchTo(id) } else { retrySoon() } }
    /// BRIDGE `cancel`: stop a connection attempt (verbinden, kein-signal, getrennt): source off, state "keine".
    func cancel() {
        guard state != "signal" || busy else { print("Source: nothing to cancel (signal)"); return }
        cancelled = true; generation += 1
        print("Source: attempt cancelled (\(name))")
        id = nil; name = ""; kind = "karte"; state = "keine"; format = ""; note = "Cancelled"
        Task { @MainActor in await self.stopCurrent(); setOpaque(isFullscreen || windowSource == nil); controlUI?.changed(save: false) }
    }

    @MainActor private func switchNow(_ newID: String) async {
        busy = true; generation += 1
        let gen = generation, entry = list.first { $0.id == newID }
        id = newID; name = entry?.name ?? name; kind = entry?.kind ?? (newID.hasPrefix("win:") ? "fenster" : "karte")
        state = "verbinden"; format = ""; note = ""; connectingSince = CACurrentMediaTime()
        controlUI?.changed(save: false)
        await stopCurrent()
        pipeline.reset()
        do {
            try await start(newID)
            busy = false
            if gen != generation { await stopCurrent(); print("Source: \(newID) started after cancel, stopped again"); return }
            adoptStarted()
            if newID != "replay" { prefs.set(newID, forKey: "source") }
        } catch {
            busy = false
            if gen != generation { return }
            failed(error.localizedDescription)
        }
        setOpaque(isFullscreen || windowSource == nil)
        attempts += 1
        controlUI?.changed(save: false)
    }
    private func stopCurrent() async {
        sourceGate.open = false  // the old source's frames stop here
        if let d = deviceSource {
            deviceSource = nil; droppedBefore += d.dropped
            nonisolated(unsafe) let dev = d  // stopRunning blocks; the session is only touched here once it is gone from deviceSource
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in DispatchQueue.global(qos: .userInitiated).async { dev.stop(); done.resume() } }
        }
        if let w = windowSource { windowSource = nil; await w.stop() }
        if let demo = demoSource { demoSource = nil; demo.stop() }
        // a replay ends by itself at the closed gate
    }
    private func start(_ id: String) async throws {
        if id.hasPrefix("dev:") {
            let uid = String(id.dropFirst(4))
            try await startDevice(AVCaptureDevice(uniqueID: uid)?.localizedName ?? uid, uniqueID: uid)
        } else if id.hasPrefix("win:") { try await startWindow(String(id.dropFirst(4))) }
        else if id == "demo" { startDemo() }
        else if id == "replay", command == "replay" { startReplay(target) }
        else { throw Fail("Unknown source \(id)") }
    }

    /// Gone (card unplugged, window closed): look again every 2 s; nothing at all yet: take the first that appears.
    private func retry() {
        refreshList()
        if state == "getrennt", let id {
            guard list.contains(where: { $0.id == id && $0.available }) else { return }
            note = "Versuch \(attempts + 1)"
            print("Source: trying \(name) again")
            Task { @MainActor in await self.switchNow(id) }
        } else if state == "keine" {
            // Only what needs no question: a card once the camera is allowed, a window once screen recording is.
            let cardOK = AVCaptureDevice.authorizationStatus(for: .video) == .authorized
            guard let first = list.first(where: { ($0.kind == "karte" && cardOK) || ($0.kind == "fenster" && CGPreflightScreenCaptureAccess()) }) else { return }
            print("Source: found \(first.name)")
            Task { @MainActor in await self.switchNow(first.id) }
        }
    }
    private func lostWindow(_ why: String) {
        print("Source: window capture ended (\(why))")
        windowSource = nil
        state = "getrennt"; note = why; retryAt = CACurrentMediaTime() + 2
        showToast("Signal lost — reconnecting…")
        controlUI?.changed(save: false)
    }
    @objc private func deviceConnected(_ n: Notification) {
        let uid = (n.object as? AVCaptureDevice)?.uniqueID
        DispatchQueue.main.async { [self] in
            refreshList()
            if !cancelled, (state == "getrennt" && id == uid.map { "dev:" + $0 }) || state == "keine" { retryAt = 0 }
            controlUI?.changed(save: false)
        }
    }
    @objc private func deviceDisconnected(_ n: Notification) {
        let uid = (n.object as? AVCaptureDevice)?.uniqueID
        DispatchQueue.main.async { [self] in
            refreshList()
            guard let uid, id == "dev:" + uid, let d = deviceSource else { controlUI?.changed(save: false); return }
            print("Source: \(name) disconnected")
            deviceSource = nil; droppedBefore += d.dropped
            DispatchQueue.global(qos: .userInitiated).async { d.stop() }
            state = "getrennt"; note = ""; attempts = 0; retryAt = CACurrentMediaTime() + 2
            showToast("Signal lost — reconnecting…")
            controlUI?.changed(save: false)
        }
    }
    @objc private func sessionError(_ n: Notification) {
        let why = (n.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription ?? "?"
        DispatchQueue.main.async { [self] in
            guard kind == "karte", state != "getrennt", deviceSource != nil, !busy else { return }
            print("Source: capture session error (\(why)), connecting again")
            if let d = deviceSource { deviceSource = nil; droppedBefore += d.dropped; DispatchQueue.global(qos: .userInitiated).async { d.stop() } }
            state = "getrennt"; note = why; retryAt = CACurrentMediaTime() + 2
            controlUI?.changed(save: false)
        }
    }
}

// MARK: Self-test (FG_UITEST=1)

/// Drives every command of BRIDGE.md through the page (`fg60App.send`, as a theme does) and checks the state that comes
/// back (`fg60App.state`), plus the output-window keys, the menus' plain keys and the traffic lights. Results in the log.
/// FG_UIAUDIT=<dir> (with FG_PREFS=<own suite>, FG_UI_FREEZE=0): every theme at 1360×860 and 1100×720, output running
/// and stopped, measured in the real web view with ui/app/align-audit.js: one JSON line per case in <dir>/audit.jsonl and
/// a snapshot <dir>/<theme>_<w>x<h>_<run|stop>.png with the issues outlined in red; then quits. FG_UIAUDIT_JS=<file> runs
/// in the page before each case, FG_UIAUDIT_SIZES=1100x720,1600x1000 sets the sizes. Chrome renders fonts and layout
/// differently from WebKit, so this is the check that counts for the app.
let uiAuditDir = ProcessInfo.processInfo.environment["FG_UIAUDIT"]
final class UIAudit {
    private unowned let ui: ControlUI
    private let dir: String
    private var queue: [(id: String, w: CGFloat, h: CGFloat, run: Bool)] = []
    private var waiting: (id: String, w: CGFloat, h: CGFloat, run: Bool)?
    private var issues = 0, cases = 0
    init(ui: ControlUI, dir: String, themes: [String]) {
        self.ui = ui; self.dir = dir
        // FG_UIAUDIT_SIZES=1100x720,1240x800,… (default 1360x860,1100x720)
        let sizes: [(CGFloat, CGFloat)] = (ProcessInfo.processInfo.environment["FG_UIAUDIT_SIZES"] ?? "1360x860,1100x720").split(separator: ",").compactMap {
            let p = $0.split(separator: "x").compactMap { Double($0) }; return p.count == 2 ? (CGFloat(p[0]), CGFloat(p[1])) : nil
        }
        for id in themes { for run in [true, false] { for (w, h) in sizes { queue.append((id, w, h, run)) } } }
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? Data().write(to: URL(fileURLWithPath: dir + "/audit.jsonl"))
        print("uiaudit: \(queue.count) cases into \(dir)")
    }
    func next() {
        guard !queue.isEmpty else {
            print("uiaudit: done, \(cases) cases, \(issues) issues")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { app.terminate(nil) }
            return
        }
        let c = queue.removeFirst()
        if c.id != ui.themeID { waiting = c; ui.setTheme(c.id) } else { measure(c) }
    }
    func pageLoaded() { if let c = waiting { waiting = nil; measure(c) } }
    private func measure(_ c: (id: String, w: CGFloat, h: CGFloat, run: Bool)) {
        ui.controlWindow.setContentSize(NSSize(width: c.w, height: c.h))
        // FG_UIAUDIT_JS=<file>: runs in the page before each case (e.g. pretend `paused` to see the paused hint)
        if let f = ProcessInfo.processInfo.environment["FG_UIAUDIT_JS"], let js = try? String(contentsOfFile: f, encoding: .utf8) { ui.web.evaluateJavaScript(js, completionHandler: nil) }
        ui.web.evaluateJavaScript("fg60App.send('\(c.run ? "start" : "stop")')", completionHandler: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [self] in
            guard let src = try? String(contentsOf: uiDir.appendingPathComponent("align-audit.js"), encoding: .utf8) else { print("uiaudit: no align-audit.js"); return next() }
            // Laufende Übergänge (Roll-Ziffern, Balken) auf ihr Ende setzen: gemessen wird das Layout, nicht ein Zwischenbild.
            // Der Schnappschuss entsteht noch eingefroren (sonst starten Einblend-Animationen neu und Werte fehlen im Bild).
            let js = src + "\n;(()=>{const st=document.createElement('style');st.id='fg60-audit-freeze';st.textContent='*,*::before,*::after{transition:none!important;animation:none!important}';document.head.appendChild(st);for(const an of document.getAnimations()){try{an.finish()}catch(e){}}void document.body.offsetHeight;const r=alignAudit();alignAudit.show(r);const bad=[];const w=document.createTreeWalker(document.body,NodeFilter.SHOW_TEXT);while(w.nextNode()){const n=w.currentNode,t=n.textContent;if(!/NaN|undefined|null|Infinity|\\d[.,]\\d{4,}/.test(t))continue;const e=n.parentElement;if(!e||e.closest('script,style,[hidden]')||!e.getClientRects().length||getComputedStyle(e).visibility==='hidden')continue;bad.push(t.trim().slice(0,120))}return JSON.stringify({count:r.count,issues:r.issues,stats:r.stats,badText:bad})})()"
            ui.web.evaluateJavaScript(js) { [self] result, error in
                let name = "\(c.id)_\(Int(c.w))x\(Int(c.h))_\(c.run ? "run" : "stop")"
                let json = result as? String ?? "{\"error\":\"\(error?.localizedDescription ?? "no result")\"}"
                let n = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])?["count"] as? Int ?? -1
                cases += 1; issues += max(0, n)
                print("uiaudit: \(name) issues \(n)")
                if let h = FileHandle(forWritingAtPath: dir + "/audit.jsonl") {
                    h.seekToEndOfFile(); h.write(Data(("{\"case\":\"\(name)\",\"result\":" + json + "}\n").utf8)); try? h.close()
                }
                ui.web.takeSnapshot(with: nil) { [self] img, _ in
                    if let t = img?.tiffRepresentation, let png = NSBitmapImageRep(data: t)?.representation(using: .png, properties: [:]) {
                        try? png.write(to: URL(fileURLWithPath: dir + "/" + name + ".png"))
                    }
                    ui.web.evaluateJavaScript("document.querySelectorAll('.align-audit-mark,#fg60-audit-freeze').forEach(e=>e.remove())") { [self] _, _ in next() }
                }
            }
        }
    }
}

final class UISelfTest {
    private unowned let ui: ControlUI
    private var steps: [(name: String, run: () -> Void, wait: Double, check: ([String: Any]) -> String?)] = []
    private var passed = 0, failed: [String] = []
    init(ui: ControlUI) { self.ui = ui }

    private func send(_ cmd: String, _ value: String = "null") { ui.web.evaluateJavaScript("fg60App.send('\(cmd)', \(value))", completionHandler: nil) }
    private func add(_ name: String, wait: Double = 0.6, _ run: @escaping () -> Void, _ check: @escaping ([String: Any]) -> String?) { steps.append((name, run, wait, check)) }
    private func cmd(_ name: String, _ c: String, _ v: String = "null", wait: Double = 0.6, _ check: @escaping ([String: Any]) -> String?) {
        add(name, wait: wait, { self.send(c, v) }, check)
    }
    private static func path(_ s: [String: Any], _ keys: String) -> Any? {
        var v: Any? = s
        for k in keys.split(separator: ".") { v = (v as? [String: Any])?[String(k)] }
        return v
    }
    private func expect(_ keys: String, _ want: Any) -> ([String: Any]) -> String? {
        { s in
            let got = UISelfTest.path(s, keys)
            return "\(got ?? "nil")" == "\(want)" ? nil : "\(keys) = \(got ?? "nil"), wanted \(want)"
        }
    }
    private func all(_ checks: ([String: Any]) -> String?...) -> ([String: Any]) -> String? { { s in checks.lazy.compactMap { $0(s) }.first } }
    private func key(_ chars: String, _ code: Int, to w: NSWindow, up: Bool = false, shift: Bool = false, cmd: Bool = false) {
        guard let e = NSEvent.keyEvent(with: up ? .keyUp : .keyDown, location: .zero, modifierFlags: shift ? [.shift] : cmd ? [.command] : [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: w.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars, isARepeat: false, keyCode: UInt16(code)) else { return }
        app.postEvent(e, atStart: false)
    }

    func start() {
        let dir = recFolder
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let hz = displayHz, even = evenRates(hz), quick = even.filter { $0 <= 120 }.max() ?? even[0]
        let other = NSScreen.screens.first { $0.localizedName != outputDisplayName }
        let home = chosenScreen().map(screenID) ?? ""
        print("uitest: start, output display \(outputDisplayName) \(hz) Hz, folder \(dir)")
        add("state arrives", wait: 1.0, {}, all({ s in (s["themes"] as? [Any]) != nil ? nil : "no themes" }, expect("v", 1), expect("thermal", "normal"),
            { s in (s["recFreeGB"] as? Double ?? 0) > 0 ? nil : "recFreeGB \(s["recFreeGB"] ?? "nil")" }, { s in UISelfTest.path(s, "display.why") is String ? nil : "no display.why" },
            { s in (s["runSeconds"] as? Double ?? 0) > 0 ? nil : "runSeconds \(s["runSeconds"] ?? "nil")" }, expect("dev", 1), expect("paused", 0),
            { s in s["marks"] is Int ? nil : "marks \(s["marks"] ?? "nil")" }))
        cmd("log", "log", "'uitest: hello from the page'") { _ in nil }
        cmd("mode apple", "mode", "'apple'", all(expect("mode", "apple"), expect("fps", 60)))
        cmd("mode aus", "mode", "'aus'", expect("mode", "aus"))
        cmd("mode fg60", "mode", "'fg60'", expect("mode", "fg60"))
        cmd("fps \(even.last!)", "fps", "\(even.last!)", expect("fps", even.last!))
        cmd("lag 58", "lag", "58", expect("lag", 58))
        cmd("preset fluessig", "preset", "'fluessig'", all(expect("fps", quick), expect("lag", 83), expect("protect", 1), expect("preset", "fluessig")))
        cmd("preset schnell", "preset", "'schnell'", all(expect("fps", quick), expect("lag", 58)))
        cmd("preset ausgewogen", "preset", "'ausgewogen'", all(expect("fps", even[0]), expect("lag", 66), expect("preset", "ausgewogen")))
        cmd("protect off", "protect", "false", all(expect("protect", 0), expect("preset", "ausgewogen")))
        cmd("lag 70 = eigene", "lag", "70", expect("preset", "eigene"))
        cmd("preset ausgewogen back", "preset", "'ausgewogen'", expect("preset", "ausgewogen"))
        cmd("protect on", "protect", "true", expect("protect", 1))
        cmd("overlay kompakt", "overlay", "'kompakt'", expect("overlay", "kompakt"))
        cmd("overlay ausfuehrlich", "overlay", "'ausfuehrlich'", expect("overlay", "ausfuehrlich"))
        cmd("overlay aus", "overlay", "'aus'", expect("overlay", "aus"))
        cmd("original held", "original", "true", all(expect("original", 1), expect("mode", "fg60"), { _ in renderer.generate ? "still generating" : nil }))
        cmd("original released", "original", "false", all(expect("original", 0), { _ in renderer.generate ? nil : "not generating" }))
        cmd("volume 40", "volume", "40", expect("audio.volume", 40))
        cmd("muted", "muted", "true", all(expect("audio.muted", 1), expect("audio.volume", 40)))
        cmd("unmuted", "muted", "false", all(expect("audio.muted", 0), expect("audio.volume", 40)))
        cmd("audioOut system", "audioOut", "''", expect("audio.out", ""))
        cmd("fullscreen on", "fullscreen", "true", wait: 1.5, all(expect("display.fullscreen", 1), { _ in outputWindow.styleMask == [.borderless] ? nil : "window not borderless" }))
        cmd("fullscreen off", "fullscreen", "false", wait: 1.0, all(expect("display.fullscreen", 0), { _ in outputWindow.parent === self.ui.controlWindow ? nil : "output not back in the preview" }))
        if let other {
            cmd("display \(other.localizedName)", "display", "'\(screenID(other))'", wait: 1.2, all(expect("display.id", screenID(other)), { _ in outputWindow.screen == other ? nil : "window on \(outputWindow.screen?.localizedName ?? "?")" }))
            cmd("display back", "display", "'\(home)'", wait: 1.2, expect("display.id", home))
        }
        cmd("stop", "stop", wait: 1.0, all(expect("running", 0), expect("runSeconds", 0), expect("display.why", "Output stopped"), { _ in outputWindow.isVisible ? "output window still visible" : nil }))
        cmd("start", "start", wait: 1.5, all(expect("running", 1), { _ in outputWindow.isVisible ? nil : "output window not visible" }, { s in ((s["m"] as? [String: Any])?["out"] as? Double ?? 0) > 0 ? nil : "no output frames" }))
        var recPath = ""
        cmd("record on", "record", "true", wait: 2.0, all({ s in
            guard let r = s["rec"] as? [String: Any], let p = r["path"] as? String else { return "rec is null" }
            recPath = p; return (r["bytes"] as? Int ?? 0) > 0 ? nil : "no bytes written yet"
        }))
        // Marks (ui/MARKIEREN.md): with the output fullscreen and the recording running, then without a recording. The page
        // may be paused meanwhile (no command for 5 s): these checks read fg60's side.
        var marksBefore = 0, panelID: ObjectIdentifier?
        func lastMark() -> [String: Any] {
            let text = (try? String(contentsOfFile: dir + "/marks.jsonl", encoding: .utf8)) ?? ""
            return text.split(separator: "\n").last.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] } ?? [:]
        }
        func png(_ p: Any?) -> Bool { ((p as? String).flatMap { try? FileManager.default.attributesOfItem(atPath: $0)[.size] as? Int } ?? 0) > 100_000 }
        cmd("fullscreen for marks", "fullscreen", "true", wait: 1.5, all(expect("display.fullscreen", 1), expect("display.direct", 1)))
        add("mark: panel open, output still direct", wait: 1.0, { marksBefore = marker.today(); self.send("mark") }, { _ in
            guard let p = marker.open, p.isVisible else { return "no panel" }
            if NSScreen.screens.count > 1, p.screen == outputWindow.screen { return "panel on \(p.screen?.localizedName ?? "?")" }
            let d = self.ui.state()["display"] as? [String: Any] ?? [:]
            guard d["direct"] as? Bool == true, d["fullscreen"] as? Bool == true, outputWindow.styleMask == [.borderless] else { return "output with the panel open: \(d)" }
            guard p.firstResponder is NSTextView else { return "text field has no focus" }
            // Picture check: the panel's content (the glass behind it does not draw into a bitmap).
            if let v = (p.contentView as? NSGlassEffectView)?.contentView ?? p.contentView, let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) {
                v.cacheDisplay(in: v.bounds, to: rep); try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: dir + "/mark_panel.png"))
            }
            return marker.today() == marksBefore ? nil : "counted before saving"
        })
        add("key B with the panel open: no second mark", wait: 0.5, { panelID = marker.open.map(ObjectIdentifier.init); self.key("b", kVK_ANSI_B, to: outputWindow) }, { _ in
            guard let p = marker.open, ObjectIdentifier(p) == panelID else { return "another panel" }
            return hudToast == "Markierung noch offen" ? nil : "toast \(hudToast)"
        })
        add("panel: 7, text, cmd-8, return saves", wait: 1.5, {
            guard let p = marker.open else { return }
            self.key("7", kVK_ANSI_7, to: p)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                (p.field.currentEditor() as? NSTextView)?.insertText("uitest: Halo beim Drehen", replacementRange: NSRange(location: NSNotFound, length: 0))
                self.key("8", kVK_ANSI_8, to: p, cmd: true)
                self.key("\r", kVK_Return, to: p)
            }
        }, { _ in
            guard marker.open == nil else { return "panel still open" }
            let m = lastMark(), sc = m["screens"] as? [String: Any]
            guard marker.today() == marksBefore + 1 else { return "marks \(marker.today()), wanted \(marksBefore + 1)" }
            guard m["text"] as? String == "uitest: Halo beim Drehen", m["severity"] as? Int == 8 else { return "text \(m["text"] ?? "nil"), severity \(m["severity"] ?? "nil")" }
            guard let r = m["recording"] as? [String: Any], r["path"] as? String == recPath, let a = r["firstFrame"] as? Int, let b = r["lastFrame"] as? Int, a <= b,
                  let f = r["fromSec"] as? Double, let t = r["toSec"] as? Double, f <= t else { return "recording \(m["recording"] ?? "nil")" }
            for k in ["id", "time", "stand", "settings", "metrics"] where m[k] == nil { return "no \(k)" }
            guard png(sc?["out"]), png(sc?["src"]) else { return "pictures \(sc ?? [:])" }
            print("uitest: mark line: id \(m["id"]!), frames \(a)-\(b) (\(f)-\(t) s), \((m["metrics"] as? [String: Any])?.count ?? 0) numbers")
            return outputWindow.isKeyWindow ? nil : "output window not key again"
        })
        cmd("record off", "record", "false", wait: 1.0, all({ s in s["rec"] is NSNull ? nil : "rec not null" }, { _ in
            let size = (try? FileManager.default.attributesOfItem(atPath: recPath)[.size] as? Int) ?? 0
            return size > 0 && size % Recording.frameBytes == 0 ? nil : "file \(recPath) has \(size) bytes"
        }))
        add("key B without a recording: panel with hint", wait: 0.5, { self.key("b", kVK_ANSI_B, to: outputWindow) }, { _ in
            guard let p = marker.open else { return "no panel" }
            guard p.hint != nil else { return "no hint" }
            return hudToast == "Markiert" ? nil : "toast \(hudToast)"
        })
        add("Esc saves without text", wait: 1.5, { if let p = marker.open { self.key("\u{1b}", kVK_Escape, to: p) } }, { _ in
            guard marker.open == nil else { return "panel still open" }
            let m = lastMark(), sc = m["screens"] as? [String: Any]
            guard marker.today() == marksBefore + 2 else { return "marks \(marker.today()), wanted \(marksBefore + 2)" }
            guard m["recording"] is NSNull, m["text"] as? String == "", m["severity"] is NSNull else { return "line \(m)" }
            return png(sc?["out"]) && png(sc?["src"]) ? nil : "pictures \(sc ?? [:])"
        })
        // Paused (fullscreen, running): key without input for 5 s pauses, input makes it live again.
        var pushesAt = 0
        add("paused: key, no input for 5 s", wait: 1.0, { ControlUI.testIdle = 10; self.ui.pageCommandAt = 0; self.ui.controlWindow.makeKeyAndOrderFront(nil) },
            all(expect("paused", 1), { _ in pushesAt = self.ui.pushes; return nil }))
        add("paused: no state goes out", wait: 1.2, {}, { _ in self.ui.pushes == pushesAt ? nil : "\(self.ui.pushes - pushesAt) states while paused" })
        add("live again on input", wait: 0.8, { ControlUI.testIdle = 0 }, all(expect("paused", 0), { _ in self.ui.pushes > pushesAt ? nil : "no state" }))
        add("fullscreen off after marks", wait: 1.0, { ControlUI.testIdle = nil; self.send("fullscreen", "false") }, expect("display.fullscreen", 0))
        cmd("screenshot", "screenshot", wait: 2.0, { s in
            guard let p = s["screenshot"] as? String, let a = try? FileManager.default.attributesOfItem(atPath: p), (a[.size] as? Int ?? 0) > 100_000 else { return "no PNG" }
            return nil
        })
        add("recFolder opens a panel", wait: 1.0, { self.send("recFolder") }, { _ in
            guard let sheet = self.ui.controlWindow.attachedSheet else { return "no sheet" }
            self.ui.controlWindow.endSheet(sheet, returnCode: .cancel); return nil
        })
        cmd("source demo", "source", "'demo'", wait: 2.5, all(expect("source.id", "demo"), expect("source.state", "signal"), expect("source.kind", "demo")))
        cmd("reconnect", "reconnect", wait: 2.5, all(expect("source.id", "demo"), expect("source.state", "signal")))
        cmd("source missing card", "source", "'dev:fg60-uitest-none'", wait: 1.5, all(expect("source.id", "dev:fg60-uitest-none"), expect("source.state", "getrennt")))
        cmd("cancel", "cancel", wait: 2.6, all(expect("source.state", "keine"), expect("source.note", "Cancelled")))  // > 2 s: no retry came
        cmd("reveal missing file", "reveal", "'/fg60-uitest-none.rec'", wait: 0.4, expect("toast", "Nicht gefunden: fg60-uitest-none.rec"))
        if command == "replay" { cmd("source replay", "source", "'replay'", wait: 2.5, all(expect("source.id", "replay"), expect("source.state", "signal"))) }
        // Keys: the output window takes them, the control window leaves them to its theme (and the menus take none).
        var before = ""
        add("key H in the output window", wait: 0.6, { before = overlayLevel.rawValue; outputWindow.makeKeyAndOrderFront(nil); self.key("h", kVK_ANSI_H, to: outputWindow) },
            { s in "\(s["overlay"] ?? "")" != before ? nil : "overlay unchanged (\(before))" })
        add("key 1 in the output window", wait: 0.6, { self.key("1", kVK_ANSI_1, to: outputWindow) }, expect("preset", "fluessig"))
        add("key V held / released", wait: 0.4, { self.key("v", kVK_ANSI_V, to: outputWindow) }, expect("original", 1))
        add("key V up", wait: 0.4, { self.key("v", kVK_ANSI_V, to: outputWindow, up: true) }, expect("original", 0))
        add("key 2 then ←", wait: 0.6, { self.key("2", kVK_ANSI_2, to: outputWindow); self.key("←", kVK_LeftArrow, to: outputWindow) }, all(expect("lag", 62), expect("fps", even[0])))
        add("key H in the control window goes to the theme", wait: 0.8, {
            before = overlayLevel.rawValue; self.ui.showControlWindow(); self.ui.web.evaluateJavaScript("window.__keys = []", completionHandler: nil)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.key("h", kVK_ANSI_H, to: self.ui.controlWindow) }
        }, { s in "\(s["overlay"] ?? "")" == before ? nil : "overlay changed: the key did not reach the theme" })
        add("theme saw the key", wait: 0.3, {}, { _ in nil })  // read below with JS
        cmd("theme reload", "theme", "'_test'", wait: 2.0, expect("theme", "_test"))
        cmd("preset ausgewogen again", "preset", "'ausgewogen'", wait: 0.6, expect("preset", "ausgewogen"))
        run(0)
    }

    private func run(_ i: Int) {
        guard i < steps.count else { return finish() }
        let step = steps[i]
        step.run()
        DispatchQueue.main.asyncAfter(deadline: .now() + step.wait) { [self] in
            ui.web.evaluateJavaScript("JSON.stringify({s: fg60App.state, keys: window.__keys || []})") { [self] result, error in
                let obj = (result as? String).flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
                let s = obj?["s"] as? [String: Any] ?? [:]
                var problem = s.isEmpty ? "no state in the page (\(error?.localizedDescription ?? "?"))" : step.check(s)
                if step.name == "theme saw the key", !((obj?["keys"] as? [String]) ?? []).contains("h") { problem = "page keys: \(obj?["keys"] ?? "none")" }
                if let problem { failed.append(step.name); print("uitest: FAIL \(step.name): \(problem)") } else { passed += 1; print("uitest: ok   \(step.name)") }
                run(i + 1)
            }
        }
    }

    private func finish() {
        // Traffic lights: where the red circle is drawn against where the theme's dummies were.
        ui.showControlWindow()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [self] in
            print("uitest: title bar: \(ui.titlebarDescription())")
            if let p = ui.chromePoint, let m = ui.measureTrafficLights() {
                let dx = m.left - p.x, dy = m.centreY - p.y
                let ok = abs(dx) <= 0.5 && abs(dy) <= 0.5
                print(String(format: "uitest: %@ traffic lights: red circle left %.2f centre y %.2f (%.2f x %.2f pt), theme dummies left %.2f centre y %.2f: off by %.2f, %.2f pt",
                             ok ? "ok  " : "FAIL", m.left, m.centreY, m.width, m.height, p.x, p.y, dx, dy))
                if ok { passed += 1 } else { failed.append("traffic lights") }
            } else { print("uitest: FAIL traffic lights: \(ui.chromePoint == nil ? "no chrome message" : "red circle not found")"); failed.append("traffic lights") }
            print("uitest: \(passed) passed, \(failed.count) failed\(failed.isEmpty ? "" : ": " + failed.joined(separator: ", "))")
            print("uitest: \(ui.commands) commands, \(ui.pushes) states pushed")
        }
    }
}

// MARK: The output in the preview

/// The output window is the theme's preview: a borderless child window exactly over the preview element, with its corners.
/// F, the button at its bottom right or a double-click morph it to the whole display; then the control window is hidden
/// (the page draws nothing and gets no state) and the picture goes straight to the display. F, Esc or a double-click
/// morph it back.
extension ControlUI {
    /// The preview in screen coordinates (nil while the theme has not said where, or hides it).
    func previewFrame() -> NSRect? {
        guard let b = previewBox, b.rect.width >= 40, b.rect.height >= 30 else { return nil }
        let page = b.rect.intersection(NSRect(origin: .zero, size: web.bounds.size))
        guard !page.isEmpty else { return nil }
        let r = NSRect(x: page.minX, y: web.isFlipped ? page.minY : web.bounds.height - page.maxY, width: page.width, height: page.height)
        return controlWindow.convertToScreen(web.convert(r, to: nil))
    }
    /// Into the preview (output running, not fullscreen): again on every move of the preview element.
    func dock() {
        guard outputRunning, !isFullscreen, !morphing, controlWindow.isVisible else { return }
        guard let f = previewFrame() else { if outputInPreview { outputWindow.orderOut(nil) }; return }
        outputInPreview = true
        if outputWindow.styleMask != [.borderless] { outputWindow.styleMask = [.borderless] }
        outputWindow.level = .normal
        outputWindow.hasShadow = false
        setOpaque(windowSource == nil)
        if outputWindow.parent !== controlWindow { controlWindow.addChildWindow(outputWindow, ordered: .above) }
        if outputWindow.frame != f { outputWindow.setFrame(f, display: true) }
        corners(previewBox?.radius ?? 0)
        if !outputWindow.isVisible { outputWindow.orderFront(nil) }
        fullButton.attach(to: view)
    }
    /// The output stopped: out of the preview, and the control window back if fullscreen had hidden it.
    func outputStopped() {
        morphing = false
        fullButton.detach()
        if outputWindow.parent != nil { controlWindow.removeChildWindow(outputWindow) }
        outputInPreview = false
        outputWindow.level = .normal
        corners(0)
        if !controlWindow.isVisible || controlWindow.alphaValue < 1 { controlWindow.alphaValue = 1; controlWindow.makeKeyAndOrderFront(nil) }
    }
    /// Another output display: the control window goes there (centred), the output with it.
    func move(to screen: NSScreen) {
        let vf = screen.visibleFrame, w = min(controlWindow.frame.width, vf.width), h = min(controlWindow.frame.height, vf.height)
        controlWindow.setFrame(NSRect(x: (vf.midX - w / 2).rounded(), y: (vf.midY - h / 2).rounded(), width: w, height: h), display: true)
        if isFullscreen, outputRunning { outputWindow.setFrame(screen.frame, display: true) } else { dock() }
    }
    @objc func toggleFullscreen() {
        guard outputRunning else { return }
        wantFullscreen = !isFullscreen
        setFullscreen(wantFullscreen)
        changed()
    }
    /// From setFullscreen (main.swift), with `isFullscreen` already the new value.
    func morph(_ on: Bool) {
        let screen = outputWindow.screen ?? controlWindow.screen ?? NSScreen.main!
        let ease = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1), duration = 0.34
        morphing = true; outputInPreview = true
        fullButton.detach()
        if on {
            if outputWindow.parent != nil { controlWindow.removeChildWindow(outputWindow) }
            outputWindow.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)  // over menu bar and Dock
            outputWindow.orderFront(nil)
            corners(0, animated: duration)
            NSAnimationContext.runAnimationGroup({ c in
                c.duration = duration; c.timingFunction = ease
                outputWindow.animator().setFrame(screen.frame, display: true)
                controlWindow.animator().alphaValue = 0
            }, completionHandler: { [self] in
                guard isFullscreen else { return }
                morphing = false; outputInPreview = false
                controlWindow.orderOut(nil); controlWindow.alphaValue = 1  // hidden: the page draws nothing
                setOpaque(true)  // straight to the display ("direct")
                outputWindow.makeKeyAndOrderFront(nil)
                showToast("Fullscreen · F or Esc to return")
                pushState(force: true)
            })
        } else {
            let target = previewFrame() ?? screen.visibleFrame.insetBy(dx: screen.visibleFrame.width / 4, dy: screen.visibleFrame.height / 4)
            setOpaque(windowSource == nil)  // see-through again, for the rounded corners
            controlWindow.alphaValue = 0
            controlWindow.orderFront(nil)  // under the output, which is still above the menu bar
            corners(previewBox?.radius ?? 0, animated: duration)
            NSAnimationContext.runAnimationGroup({ c in
                c.duration = duration; c.timingFunction = ease
                outputWindow.animator().setFrame(target, display: true)
                controlWindow.animator().alphaValue = 1
            }, completionHandler: { [self] in
                guard !isFullscreen else { return }
                morphing = false
                controlWindow.alphaValue = 1
                controlWindow.makeKeyAndOrderFront(nil)
                dock()
                pushState(force: true)
            })
        }
    }
    private func corners(_ r: CGFloat, animated duration: Double = 0) {
        let layer = view.metalLayer
        guard layer.cornerRadius != r else { return }
        if duration > 0 {
            let a = CABasicAnimation(keyPath: "cornerRadius")
            a.fromValue = layer.cornerRadius; a.toValue = r; a.duration = duration
            a.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)
            layer.add(a, forKey: "corners")
        }
        layer.cornerCurve = .continuous
        layer.cornerRadius = r
        layer.masksToBounds = r > 0
    }
}

/// Round glass button at the bottom right of the preview, shown while the pointer is over the picture: fullscreen. Not in
/// fullscreen itself (any layer over the picture makes macOS composite instead of showing it directly).
final class FullscreenButton: NSObject {
    private final class Button: NSButton { override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true } }
    private let glass = NSGlassEffectView(), button = Button()
    /// "PRESS [F] FOR FULLSCREEN" pill, bottom centre, with the button
    private let hint = NSGlassEffectView()
    private var area: NSTrackingArea?
    private weak var host: NSView?
    private let action: () -> Void
    static let size: CGFloat = 36, inset: CGFloat = 12

    init(action: @escaping () -> Void) {
        self.action = action
        super.init()
        button.image = NSImage(systemSymbolName: "arrow.up.left.and.arrow.down.right", accessibilityDescription: "Fullscreen")
        button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)
        button.isBordered = false; button.imagePosition = .imageOnly
        button.contentTintColor = .white
        button.toolTip = "Fullscreen (F) — or double-click the picture"
        button.target = self; button.action = #selector(press)
        glass.cornerRadius = FullscreenButton.size / 2
        glass.contentView = button
        glass.frame = NSRect(x: 0, y: 0, width: FullscreenButton.size, height: FullscreenButton.size)
        glass.autoresizingMask = [.minXMargin, .maxYMargin]  // stays at the bottom right while the preview changes size
        glass.alphaValue = 0
        func label(_ s: String) -> NSTextField {
            let t = NSTextField(labelWithAttributedString: NSAttributedString(string: s, attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white, .kern: 0.8]))
            t.translatesAutoresizingMaskIntoConstraints = false
            return t
        }
        let cap = NSView(), f = label("F")  // the key: a rounded keycap with a hairline border
        cap.wantsLayer = true
        cap.layer?.cornerRadius = 5; cap.layer?.cornerCurve = .continuous; cap.layer?.borderWidth = 1
        cap.layer?.borderColor = NSColor(white: 1, alpha: 0.7).cgColor; cap.layer?.backgroundColor = NSColor(white: 1, alpha: 0.14).cgColor
        cap.translatesAutoresizingMaskIntoConstraints = false
        cap.addSubview(f)
        NSLayoutConstraint.activate([cap.widthAnchor.constraint(equalToConstant: 22), cap.heightAnchor.constraint(equalToConstant: 20),
                                     f.centerXAnchor.constraint(equalTo: cap.centerXAnchor, constant: 0.5), f.centerYAnchor.constraint(equalTo: cap.centerYAnchor)])
        let row = NSStackView(views: [label("PRESS"), cap, label("FOR FULLSCREEN")])
        row.spacing = 8; row.alignment = .centerY; row.edgeInsets = NSEdgeInsets(top: 0, left: 16, bottom: 0, right: 16)
        hint.contentView = row
        hint.cornerRadius = FullscreenButton.size / 2
        hint.frame = NSRect(x: 0, y: 0, width: ceil(row.fittingSize.width), height: FullscreenButton.size)
        hint.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        hint.alphaValue = 0
    }
    @objc private func press() { action() }
    func attach(to v: NSView) {
        if glass.superview !== v {
            v.addSubview(hint); v.addSubview(glass)
            let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
            v.addTrackingArea(a); area = a; host = v
        }
        let s = FullscreenButton.size, i = FullscreenButton.inset
        glass.frame = NSRect(x: v.bounds.maxX - s - i, y: v.isFlipped ? v.bounds.maxY - s - i : i, width: s, height: s)
        hint.setFrameOrigin(NSPoint(x: round(v.bounds.midX - hint.frame.width / 2), y: glass.frame.minY))
        let over = v.window.map { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? false
        fade(over ? 1 : 0)
    }
    func detach() {
        if let a = area { host?.removeTrackingArea(a) }
        area = nil; host = nil
        glass.removeFromSuperview(); glass.alphaValue = 0
        hint.removeFromSuperview(); hint.alphaValue = 0
    }
    @objc func mouseEntered(with event: NSEvent) { fade(1) }
    @objc func mouseExited(with event: NSEvent) { fade(0) }
    private func fade(_ a: CGFloat) {
        NSAnimationContext.runAnimationGroup { c in c.duration = 0.18; glass.animator().alphaValue = a; hint.animator().alphaValue = a }
    }
}
