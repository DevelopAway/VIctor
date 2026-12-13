import AppKit
import AVFoundation
import Carbon.HIToolbox
import ImageIO
import Metal
import QuartzCore
import UniformTypeIdentifiers

setvbuf(stdout, nil, _IOLBF, 0)

let usage = """
fg60 — native 1440p frame generation: 30 fps in, 60 to 180 fps out

  fg60                      find PS Remote Play or chiaki, else a capture card (what the app does on launch)
  fg60 window <text>        capture the window whose app or title contains <text>
  fg60 device <text>        capture the video device whose name contains <text> (Elgato)
  fg60 demo                 built-in moving test scene, no console needed
  fg60 game                 a 30 fps controller game (DualSense) fed in like a capture card, to feel each mode's
                            input lag (--capture-ms <n>: simulated Elgato delay, default 35, sources in Game.swift;
                            --mode 1-5 to start in; --auto steers by itself)
  fg60 replay <f.rec>...    play --record recordings into the pipeline at their own pace, then quit (--loop: again and again)
                            (with --record-output and --record: the same input again, for `fg60 inspect`;
                            --from <n>: start at frame n; --lossless: a capture-card recording, repeats by --dedup only;
                            --dups: each frame again every 1/60 s until the next, as a 60 Hz card delivers them)
  fg60 inspect <f.mov> <f.rec>  find artifacts in recorded output, without the true picture
  fg60 sim                  both modes on a synthetic scene whose true picture is known at every moment
                            (--lags 17,25,33  --seconds 6  --dump <dir>  --no-standard  --no-hold)
  fg60 list                 show capturable windows and video devices
  fg60 selftest             check quality and speed, no window
  fg60 selftest <picture>   the same check panning across a picture, e.g. a screenshot of a game
  fg60 selftest <video>     the quality check on real footage (a 240 fps video file; --spread <n> for more movement)

Keys (in the output window; the control window passes them to its theme)
  1  2  3          preset: smooth (fg60, 90 fps, lag 83), balanced (fg60, 60 fps, lag 66), quick (fg60, 90 fps, lag 58)
                   (on other displays the even rates that fit, see the control window)
  [  ]             output rate one even step down / up (rates the display shows evenly: 60, 90, 180 on 180 Hz)
  ←  →             lag one step shorter / longer: 8, 17, 25, 33, 40, 50, 58, 62, 66, 83 ms (see --lag)
  M                mode: fg60 (pixels moved along their motion, any rate; lag 66: pure interpolation, about
                   66 ms behind) or Apple (Apple's interpolation model, 60 fps)
  V                hold: the original (frame generation off while held); Shift+V: off / on for good
  H                performance display: off, compact, full
  F, Esc           fullscreen on/off, Esc leaves it
  R  Shift+S       record new source frames (.rec) / screenshot (PNG), into the recordings folder
  ↑ ↓  0           volume ±10 %, mute
  Space            output on/off (the source stays connected)
  J                output timing old / new (new: drawn 1 ms before the refresh the display link names instead of
                   right after the one before, output frames follow the source phase in whole refreshes;
                   FG_JIT=-1 FG_COUPLE=1 at start)
  Ctrl+Option+ Space, 1 2 3, V (hold), H, ↑ ↓ 0, R: the same from anywhere
  Ctrl+Option+Q    quit, from anywhere

Options
  --fullscreen     start in fullscreen
  --fps <n>        output rate: 60, 90, 120 or 180 (default: 90 on a 180 Hz display, else the display's rate up to 120)
  --lag <ms>       how far the shown moment trails the display (default 66: between the two newest real
                   frames, 1-3 % of pictures a tenth ahead). A new frame is in the picture once its motion
                   is ready (about 15-23 ms) at any lag: less only predicts further ahead from the last
                   motion (can overshoot when motion changes, and shows more of what moved in front);
                   below 20 a new frame is shown at once with the previous motion.
  --no-fg          start with frame generation off
  --standard       start in the standard mode instead of the fast one (see M)
  --no-hud         start without the performance display
  --no-protect     let generated frames change pixels that are identical in both source frames
                   (default: keep them, which holds HUD and text still)
  --display <n>    display to open on (0, 1, ...; default: the one with the highest refresh rate)
  --fill           zoom so the picture covers the whole display (cuts off the edges on a non-16:9 display)
  --titlebar <pt>  window capture: title bar height to cut off (default 28, or 0 for a fullscreen window)
  --dedup <x>      frames that differ less than this are repeats (default 0.4; 0.3 from a capture card)
  --ratio <x>      ...or less than this fraction of the last real frames' difference (default 0.2; window capture
                   only: a capture card's repeats differ by its noise alone, 0.1-0.25)
  --cut <x>        frames that differ more than this are a scene cut, not interpolated (default 40)
  --diffs          print every frame's difference to the one before (* = counted as new), to tune --dedup
  --snapshot <f>   save what is being captured as a PNG after 2 seconds (to check the crop)
  --record <f>     save every new source frame as it arrived (5.5 MB each), for `fg60 artifacts <f>`
  --record-output <f.mov>  save every output picture (ProRes, no performance display) and
                   what it was made from (<f.mov>.txt), for `fg60 inspect`
  --seconds <n>    quit after n seconds
  --no-ui          no control window (as before: the output window alone, closing it quits; also FG_NOUI=1)

Scripting: `kill -USR1 <pid>` toggles fullscreen, `kill -USR2 <pid>` toggles frame generation.
"""

var args = Array(CommandLine.arguments.dropFirst())
func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i); return true
}
func stringOption(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
    let v = args[i + 1]; args.removeSubrange(i...(i + 1)); return v
}
func option(_ name: String) -> Double? { stringOption(name).flatMap(Double.init) }

if flag("--help") || flag("-h") { print(usage); exit(0) }
// replay only: a capture-card recording, repeats in between, start frame (see usage)
let replayLossless = flag("--lossless"), replayDups = flag("--dups"), replayFrom = Int(option("--from") ?? 0)
let startFullscreen = flag("--fullscreen"), showDiffs = flag("--diffs"), fill = flag("--fill"), noHud = flag("--no-hud")
let fpsChoices = [60, 90, 120, 180], lagSteps = [8.0, 17, 25, 33, 40, 50, 58, 62, 66, 83]
let askedFps = option("--fps").map { Int($0) }
if let askedFps, !fpsChoices.contains(askedFps) { print("--fps takes 60, 90, 120 or 180"); exit(1) }
// 66: pure interpolation between the two newest frames (Sydney, 2026-12-05: lag 83's pure interpolation looked far better
// than lag 50's prediction). With the 960x540 flow a field is ready ~23 ms after its frame arrives, so 33 + 23 + 10 drawn
// ahead: at 66 only 1-3 % of pictures reach past the newest frame, by 0.1 interval (live replay, Audi clip).
let askedLag = option("--lag"), startLag = askedLag ?? 66
// Fast mode at lag 66 unless standard is asked for (Sydney, 2026-12-05: "mit Abstand der beste Stand", the default now).
// --fast is still taken, it is the start mode anyway.
let askedFast = flag("--fast"), askedStandard = flag("--standard")  // both taken off the arguments
let startOn = !flag("--no-fg"), startStandard = askedStandard && !askedFast && askedFps == nil && askedLag == nil
let protectStatic = !flag("--no-protect")
let titleBar = option("--titlebar"), snapshotPath = stringOption("--snapshot"), seconds = option("--seconds")
let recordOutput = stringOption("--record-output")
let loopReplay = flag("--loop")
/// New source frames are recorded into this file (`--record`, or R / the control window at runtime). Read on the capture
/// thread, set on the main thread: under `recordLock`.
let recordPath = stringOption("--record"), recordLock = NSLock()
var recordFile = recordPath.flatMap { path -> FileHandle? in
    FileManager.default.createFile(atPath: path, contents: nil)
    return FileHandle(forWritingAtPath: path)
}
atexit { Recording.flush() }  // nothing to wait for unless a recording ran
let askedDedup = option("--dedup"), dedupThreshold = askedDedup ?? 0.4, cutThreshold = option("--cut") ?? 40, dedupRatio = option("--ratio") ?? 0.2
let displayIndex = option("--display").map { Int($0) }
let noUI = flag("--no-ui") || ProcessInfo.processInfo.environment["FG_NOUI"] == "1"
let command = args.first ?? "app"
let target = args.dropFirst().joined(separator: " ")

// Opened as an app there is no terminal: keep the log where it can be read afterwards.
/// The app's name on screen (VI = GTA VI, VIctor = vector). Binary, bundle id, settings, env and files stay "fg60".
let brand = "VIctor"
let logPath = NSHomeDirectory() + "/Library/Logs/fg60.log"
if command == "app" && isatty(STDOUT_FILENO) == 0 {
    freopen(logPath, "w", stdout)
    setvbuf(stdout, nil, _IOLBF, 0)
}

let app = NSApplication.shared  // also gives ScreenCaptureKit its window-server connection
let stats = Stats()

/// Ends with a message: on stderr, and as a dialog when started as an app (no terminal to read).
func die(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    if command == "app", Thread.isMainThread {
        let alert = NSAlert(); alert.messageText = brand; alert.informativeText = message; alert.runModal()
    }
    exit(1)
}

// MARK: Pipeline (runs on the capture thread)

final class Pipeline {
    private let estimator: MotionEstimator
    private let renderer: Renderer
    /// Standard mode only, so the model is loaded when that mode is first used (a few seconds).
    private lazy var interpolator: Interpolator? = {
        do { return try Interpolator() } catch { print("Standard mode shows source frames only: \(error.localizedDescription)"); return nil }
    }()
    private var last: SourceFrame? {  // the newest new frame, also for the control window's preview (`latestFrame`)
        didSet { latestLock.lock(); newest = last?.buffer; newestCount &+= 1; latestLock.unlock() }
    }
    private let latestLock = NSLock()
    private var newest: CVPixelBuffer?, newestCount = 0, resetPending = false
    /// Off while the output is stopped: frames are still taken (preview, recording, counts), no motion and nothing drawn.
    var generating = true
    private var recent: [Double] = []     // arrival times of the last new frames
    private var uniqueDiffs = (0.0, 0.0)  // differences of the last two new frames; the smaller one ignores scene cuts
    private var recentDiffs: [Double] = []  // differences of the last 8 new frames, for `PairStats.kind`
    private var period = 1.0 / 30         // running estimate of the time between new frames
    private var still = false             // told the renderer the picture stands still
    private var afterBig = false          // the frame just before was new and changed a lot (>= the threshold): play at 30 fps
    /// A capture card (HDMI, lossless): a repeat differs only by the card's noise. Elgato 4K X, `dupMax` of all 7 live logs
    /// (4000 s): repeats 0.14-0.25 (peak 0.22), almost nothing at 0.26-0.36, then a pile at 0.38-0.40 = real frames of calm
    /// scenes dropped just under 0.4 (113 s). Real frames of the main recording: 0.46 and up. So 0.3, without the ratio rule.
    var lossless = false
    private let losslessThreshold = askedDedup ?? 0.3
    var latest: CVPixelBuffer? { latestFrame?.buffer }  // --snapshot, screenshots
    /// The newest new frame and a count that changes with every new one (any thread).
    var latestFrame: (buffer: CVPixelBuffer, count: Int)? {
        latestLock.lock(); defer { latestLock.unlock() }
        return newest.map { ($0, newestCount) }
    }
    /// Another source: forget the frames of the last one before the next frame is taken (any thread).
    func reset() { countLock.lock(); resetPending = true; countLock.unlock() }
    private let countLock = NSLock()
    private var count = 0
    /// Frames received from the source so far (any thread).
    var received: Int { countLock.lock(); defer { countLock.unlock() }; return count }

    init(renderer: Renderer) throws {
        self.renderer = renderer
        estimator = try MotionEstimator()
    }

    /// `arrival`: when the frame reached fg60, if it waited before being handed here (capture card, S27).
    func ingest(_ frame: CVPixelBuffer, arrival: Double? = nil) {
        stats.add("in")
        countLock.lock(); count += 1; let fresh = resetPending; resetPending = false; countLock.unlock()
        if fresh { last = nil; recent = []; uniqueDiffs = (0, 0); recentDiffs = []; period = 1.0 / 30; still = false; afterBig = false }
        guard CVPixelBufferGetWidth(frame) == frameW, CVPixelBufferGetHeight(frame) == frameH,
              CVPixelBufferGetPixelFormatType(frame) == pixelFormat else {
            die("Source delivered \(CVPixelBufferGetWidth(frame))x\(CVPixelBufferGetHeight(frame)), expected \(frameW)x\(frameH) 4:2:0.")
        }
        let now = arrival ?? CACurrentMediaTime()
        var difference = Double.infinity
        var pair = PairStats()
        if let last {
            pair = PairStats(last.buffer, frame)  // lumaDifference and the numbers for `kind`, one pass
            difference = pair.difference
            // A streamed repeat is not bit-identical: the encoder keeps refining it, more so in fast scenes
            // (measured with PS Remote Play: repeats 0.5-0.8 while real frames were around 7). So a frame is
            // also a repeat if it changed far less than the last two real frames did.
            // Not for a capture card: when the camera comes to rest the real frames (0.6-0.8 apart, film grain) fall below 0.2x the
            // moving frames' 6-20, and the picture froze for 66-500 ms until the change added up (23 times in the live recording).
            let soft = !afterBig && PairStats.softMean > 0 && difference >= PairStats.softMean && pair.blockMax >= PairStats.softBlock
            let blockNew = lossless && ((PairStats.blockNew > 0 && pair.blockMax >= PairStats.blockNew)
                                        || (PairStats.blockHitsNew > 0 && pair.blockHits >= PairStats.blockHitsNew) || soft)
            let duplicate = !blockNew && difference < (lossless ? losslessThreshold : max(dedupThreshold, dedupRatio * min(uniqueDiffs.0, uniqueDiffs.1)))
            stats.difference(difference, duplicate: duplicate)
            if lossless { stats.blocks(pair.blockMax, hits: pair.blockHits, duplicate: duplicate, rescued: blockNew && difference < losslessThreshold) }
            if lossless, PairStats.blockLog { print(String(format: "frame %.3f mean %.3f block %.2f hits %.3f %@", now, difference, pair.blockMax, pair.blockHits, duplicate ? "repeat" : "new")) }
            if showDiffs { print(String(format: "%.2f", difference), terminator: duplicate ? " " : "* ") }
            afterBig = !duplicate && difference >= losslessThreshold
            if duplicate {  // a 30 fps game arrives as 60 Hz with every frame doubled
                // No new frame when one was due: the picture stands still. Stop predicting motion.
                if !still, now - last.arrival > 1.25 * period {
                    still = true
                    renderer.markStill(at: now)
                }
                return
            }
        }
        stats.add("unique")
        recordLock.lock(); let recordFile = recordFile; recordLock.unlock()
        if let recordFile { Recording.append(frame, arrival: now, to: recordFile) }
        // What lies between the last frame and this one: moved, a cut or a fade (`PairStats.kind`).
        var kind = 0
        if difference.isFinite {
            let sorted = recentDiffs.sorted()
            kind = pair.kind(recent: sorted.isEmpty ? 0 : sorted[sorted.count / 2])
            uniqueDiffs = (uniqueDiffs.1, difference)
            recentDiffs.append(difference); if recentDiffs.count > 8 { recentDiffs.removeFirst() }
        }

        // The moment a frame stands for: its arrival, smoothed. A streamed source delivers frames a few
        // milliseconds early or late; taken at face value that jitter would show up as uneven motion.
        let gap = last.map { now - $0.arrival } ?? .infinity
        var time = now
        if let last, gap < 0.1, !still {
            if gap > 0.02 { period += 0.1 * (gap - period) }
            let expected = last.time + period
            time = expected + 0.2 * (now - expected)
        }
        still = false
        var current = SourceFrame(buffer: frame, time: time, arrival: now, kind: kind, still: Float(pair.still))

        // Motion only while the stream runs at about 30 new frames per second. True 60 fps input (menus)
        // is shown as it comes; across a long gap or a scene cut there is no motion to follow.
        recent.append(now); if recent.count > 16 { recent.removeFirst() }
        let rate = recent.count < 2 ? 30 : Double(recent.count - 1) / (now - recent[0])
        if !generating { last = current; return }  // output stopped: the source frame is kept for the preview, nothing more
        if renderer.standard {
            var mid: [CVPixelBuffer]?
            if let last, rate < 38, gap < 0.1, kind == 0 {
                mid = interpolator?.midpoint(prev: last.buffer, cur: frame)
                stats.motion((CACurrentMediaTime() - now) * 1000)
            }
            renderer.enqueue(mid: mid, prev: last, cur: current)
            last = current
            return
        }
        var motion: MotionField?
        if last == nil || rate >= 38 || gap >= 0.1 { current.kind = 0 }  // nothing in between anyway: shown as it comes
        let flowStart = CACurrentMediaTime()
        var flowDone = flowStart
        if let last, rate < 38, gap < 0.1, kind == 0 {
            renderer.preview(prev: last, cur: current)  // on screen 5 ms sooner than waiting for its own motion
            motion = estimator.estimate(prev: last.buffer, cur: frame)
            flowDone = CACurrentMediaTime()
            stats.motion((flowDone - now) * 1000)
            if motion?.doubt == true, PairStats.doubtKind != 0 { current.kind = PairStats.doubtKind; motion = nil }
        }
        renderer.publish(prev: last, cur: current, motion: motion)
        if Renderer.measureGpu, flowDone > flowStart {  // control window: GPU ms of the field chain, the flow's input conversion and model wait
            stats.stage("chain", renderer.lastChainGpuMs); stats.stage("convert", AppleFlow.last.convert); stats.stage("model", AppleFlow.last.model)
        }
        if let log = Renderer.readyLog {  // arrival, moment, gap, then ms after arrival: flow started, model done, flow+check done, field ready; chain gpu, convert, model, kind, moved
            let ready = CACurrentMediaTime(), f = AppleFlow.last, moved = flowDone > flowStart
            let line = String(format: "%.6f %.6f %.2f %.2f %.2f %.2f %.2f %.2f %.2f %.2f %d %d\n", now, time, min(gap, 9) * 1000, (flowStart - now) * 1000,
                              moved ? (f.done - now) * 1000 : 0, (flowDone - now) * 1000, (ready - now) * 1000, moved ? renderer.lastChainGpuMs : 0,
                              moved ? f.convert : 0, moved ? f.model : 0, current.kind, moved ? 1 : 0)
            Renderer.outQueue.async { log.write(line.data(using: .utf8)!) }
        }
        last = current
    }
}

// MARK: Commands without a window

// No `await` at the top level anywhere in this file: it would turn everything after it into a job on the
// main dispatch queue, app.run() would then occupy that queue for good, and nothing else dispatched to
// it (timers via asyncAfter, AppKit internals) would ever run.
if command == "list" {
    Task {
        print("Windows (fg60 window <text>):")
        do { for w in try await WindowSource.windows() { print("  " + WindowSource.describe(w)) } }
        catch { print("  not available: \(error.localizedDescription)\n  Allow Screen Recording for your terminal in System Settings > Privacy & Security.") }
        print("Video devices (fg60 device <text>):")
        for d in DeviceSource.devices(.video) {
            print("  \(d.localizedName) — best mode: \(DeviceSource.bestFormat(d).map(DeviceSource.describe) ?? "none")")
        }
        exit(0)
    }
    dispatchMain()
}
if command == "selftest" {
    let spread = Int(option("--spread") ?? 2)
    let file = args.dropFirst().joined(separator: " ")
    exit(selfTest(footage: file.isEmpty ? nil : file, spread: spread) ? 0 : 1)
}
if command == "inspect" {
    let dump = stringOption("--dump"), each = flag("--each")
    let show = stringOption("--show").flatMap { r -> ClosedRange<Int>? in
        let p = r.split(separator: "-").compactMap { Int($0) }; return p.count == 2 ? p[0]...p[1] : nil
    }
    guard args.count == 3 else { die("fg60 inspect <output.mov> <source.rec>: both recorded in one run with --record-output and --record") }
    exit(inspect(output: args[1], source: args[2], dump: dump, each: each, show: show) ? 0 : 1)
}
if command == "sim" {
    let dump = stringOption("--dump"), seconds = seconds ?? 6, noStandard = flag("--no-standard"), noHold = flag("--no-hold")
    let lags = stringOption("--lags").map { $0.split(separator: ",").compactMap { Double($0) } } ?? [17, 25, 33]
    exit(simulate(seconds: seconds, lags: lags, standard: !noStandard, hold: !noHold, dump: dump) ? 0 : 1)
}
if command == "artifacts" {
    let dump = stringOption("--dump"), limit = Int(option("--frames") ?? 30), each = flag("--each")
    let at = stringOption("--at").flatMap { r -> ClosedRange<Int>? in
        let p = r.split(separator: "-").compactMap { Int($0) }; return p.count == 2 ? p[0]...p[1] : p.first.map { $0...$0 }
    }
    let crop = stringOption("--crop").map { $0.split(separator: ",").compactMap { Int($0) } }.flatMap { $0.count == 4 ? $0 : nil }
    exit(artifactTest(recording: args.dropFirst().joined(separator: " "), dump: dump, limit: limit, each: each, at: at, crop: crop) ? 0 : 1)
}
if command == "bench" {
    let pairs = Int(option("--pairs") ?? 120), from = replayFrom  // --from is read with the replay options
    exit(bench(recording: args.dropFirst().joined(separator: " "), pairs: pairs, from: from) ? 0 : 1)
}
if command == "flowprobe" {
    let at = Int(option("--at") ?? 14), pt = stringOption("--point").map { $0.split(separator: ",").compactMap { Int($0) } } ?? [1316, 1124]
    exit(flowProbe(recording: args.dropFirst().joined(separator: " "), at: at, point: (pt[0], pt[1])) ? 0 : 1)
}
if command == "tracklive" {
    let box = stringOption("--box").map { $0.split(separator: ",").compactMap { Int($0) } } ?? [], from = Int(option("--from") ?? 0), dump = stringOption("--dump")
    guard box.count == 4 else { die("fg60 tracklive <output.mov> <source.rec> --from i --box x,y,w,h") }
    let rest = Array(args.dropFirst())
    guard rest.count == 2 else { die("fg60 tracklive <output.mov> <source.rec> --from i --box x,y,w,h") }
    exit(trackLive(output: rest[0], source: rest[1], from: from, box: box, dump: dump) ? 0 : 1)
}
if command == "track" {
    let at = stringOption("--at").flatMap { r -> ClosedRange<Int>? in
        let p = r.split(separator: "-").compactMap { Int($0) }; return p.count == 2 ? p[0]...p[1] : nil
    }
    guard let at, let box = stringOption("--box").map({ $0.split(separator: ",").compactMap { Int($0) } }), box.count == 4 else { die("fg60 track <recording> --at a-b --box x,y,w,h [--dump dir]") }
    let dump = stringOption("--dump")
    exit(trackTest(recording: args.dropFirst().joined(separator: " "), range: at, box: box, dump: dump) ? 0 : 1)
}
guard ["app", "window", "device", "demo", "replay", "game"].contains(command) else { print(usage); exit(1) }
if ["window", "device", "replay"].contains(command) && target.isEmpty { die("Say which one: fg60 \(command) <text>. Run `fg60 list` for names.") }

let renderer: Renderer, pipeline: Pipeline
do {
    renderer = try Renderer(stats: stats)
    pipeline = try Pipeline(renderer: renderer)
} catch { die(error.localizedDescription) }
renderer.fill = fill
renderer.protectStatic = protectStatic
renderer.generate = startOn
renderer.lag = startLag / 1000

// MARK: Window

app.setActivationPolicy(.regular)
let appMenu = NSMenu()
appMenu.addItem(withTitle: "Quit \(brand)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
let menuBar = NSMenu(), appMenuItem = NSMenuItem()
menuBar.addItem(appMenuItem)
appMenuItem.submenu = appMenu
app.mainMenu = menuBar

let windowedStyle: NSWindow.StyleMask = [.titled, .closable, .resizable, .miniaturizable]
// Opens on the fastest display unless told otherwise: that is where 90 and 120 fps can be shown.
let homeScreen = displayIndex.flatMap { NSScreen.screens.indices.contains($0) ? NSScreen.screens[$0] : nil }
    ?? NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond } ?? NSScreen.main!
let home = homeScreen.visibleFrame
/// With the control window the output sits in it, over the theme's preview, as a borderless child window (or is morphing
/// between there and fullscreen, ControlWindow.swift): it then leaves the keys and the focus to the control window.
var outputInPreview = false
final class KeyWindow: NSWindow {  // a borderless window refuses focus unless told otherwise
    override var canBecomeKey: Bool { isFullscreen || !outputInPreview }
    override var canBecomeMain: Bool { isFullscreen || !outputInPreview }
}
// With `screen:` the rectangle is relative to that screen; without it macOS put the window on the main display.
let window = KeyWindow(contentRect: NSRect(x: home.midX - homeScreen.frame.minX - 640, y: home.midY - homeScreen.frame.minY - 360, width: 1280, height: 720),
                      styleMask: windowedStyle, backing: .buffered, defer: false, screen: homeScreen)
window.title = brand
window.isReleasedWhenClosed = false
// Never opaque, window and layer both: under an opaque window macOS treats the captured window as
// hidden and may stop updating it.
window.isOpaque = false
window.backgroundColor = .clear
/// A view whose layer is the Metal layer the renderer draws into.
final class MetalView: NSView {
    let metalLayer = CAMetalLayer()
    override func makeBackingLayer() -> CALayer { metalLayer }
    override func layout() { super.layout(); fit() }
    override func viewDidChangeBackingProperties() { super.viewDidChangeBackingProperties(); fit() }
    private func fit() {
        metalLayer.contentsScale = window?.backingScaleFactor ?? 1
        metalLayer.drawableSize = convertToBacking(bounds.size)
    }
}
let view = MetalView(frame: window.contentLayoutRect)
view.wantsLayer = true
view.metalLayer.device = renderer.device
view.metalLayer.pixelFormat = .bgra8Unorm
view.metalLayer.isOpaque = false
// The Metal view is the window's only content, and the performance display is drawn into the picture
// itself: with any other layer on top (it used to be a text field) macOS composites the window
// instead of handing the picture straight to the display in fullscreen.
window.contentView = view
// Without the control window closing the output quits, as before; with it closing only stops the output (ControlWindow.swift).
if noUI { NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: nil) { _ in exit(0) } }

// A display link at the display's own rate, on its own thread. Every refresh gets a frame, made for
// that refresh and presented as soon as it is rendered, so it is at most one refresh old.
// Tried and dropped, all measured on a 180 Hz display:
// - drawing only every n-th refresh for lower output rates: frames landed a refresh off;
// - asking the link for 60 or 90 directly, and MTKView's own timer: uneven gaps;
// - present(atTime:) and rendering batches ahead: no steadier;
// - CAMetalDisplayLink: wants each frame 16.5 ms before it is shown (41 ms on the built-in display),
//   which is that much more delay and prediction, and was no steadier either.
var targetFps = 60, displayHz = 60
final class Ticker: NSObject {
    @objc func tick(_ link: CADisplayLink) {
        renderer.draw(into: view.metalLayer, at: link.targetTimestamp, refresh: 1 / Double(displayHz), fps: Double(targetFps))
    }
}
let ticker = Ticker()
let displayLink = view.displayLink(target: ticker, selector: #selector(Ticker.tick(_:)))
/// FG_METALLINK=1|2 (T14, research latency_topclass §2.2): CAMetalDisplayLink with preferredFrameLatency 1 or 2 refreshes
/// instead of the display link above (the try noted there ran with the default). It hands over the drawable; FG_JIT is
/// not applied then. ponytail: env knob while testing live.
final class MetalTicker: NSObject, CAMetalDisplayLinkDelegate {
    func metalDisplayLink(_ link: CAMetalDisplayLink, needsUpdate update: CAMetalDisplayLink.Update) {
        renderer.draw(into: view.metalLayer, at: update.targetTimestamp, refresh: 1 / Double(displayHz), fps: Double(targetFps), drawable: update.drawable)
    }
}
let metalTicker = MetalTicker()
let metalLink = Float(ProcessInfo.processInfo.environment["FG_METALLINK"] ?? "").flatMap { [1, 2].contains($0) ? $0 : nil }.map { latency in
    let link = CAMetalDisplayLink(metalLayer: view.metalLayer)
    link.delegate = metalTicker; link.preferredFrameLatency = latency
    Renderer.metalLink = true
    return link
}
let renderThread = Thread {
    if let metalLink { metalLink.add(to: .current, forMode: .default) } else { displayLink.add(to: .current, forMode: .default) }
    RunLoop.current.run()
}
renderThread.name = "fg60.render"
renderThread.qualityOfService = .userInteractive
renderThread.start()
func followDisplay() {
    displayHz = max((window.screen ?? NSScreen.main!).maximumFramesPerSecond, 60); stats.refreshMs = 1000.0 / Double(displayHz)
    displayLink.preferredFrameRateRange = CAFrameRateRange(minimum: Float(displayHz), maximum: Float(displayHz), preferred: Float(displayHz))
    metalLink?.preferredFrameRateRange = displayLink.preferredFrameRateRange
    renderer.resetQueue(view.metalLayer, fullscreen: window.styleMask == [.borderless])  // isFullscreen is declared below
}
followDisplay()

// Performance display, top left: off, compact (3 lines) or full (H cycles).
enum OverlayLevel: String { case aus, kompakt, ausfuehrlich }
var overlayLevel: OverlayLevel = noHud ? .aus : .ausfuehrlich
var hudVisible: Bool {  // the game switches it like this
    get { overlayLevel != .aus }
    set { overlayLevel = newValue ? .ausfuehrlich : .aus }
}
var hudNumbers = "waiting for the first frames…", hudNote = ""
/// A short confirmation in the picture (2 s, also with the display off): "Preset: Flüssig", "Volume 60 %".
var hudToast = ""
func showToast(_ text: String, seconds: Double = 2) {
    hudToast = text; updateHud()
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { if hudToast == text { hudToast = ""; updateHud() } }
}
func updateHud() {
    let lag = Int((renderer.lag * 1000).rounded())
    // A rate is only shown evenly on a display whose refresh rate is a multiple of it: 90 fps on 180 Hz,
    // 120 fps on 120 Hz. Otherwise frames last unequal times (90 on 120 Hz: 8/8/17 ms).
    let title = !renderer.generate ? "FRAME GEN OFF  source as is"
        : renderer.standard ? "STANDARD  30 > 60 fps   native 1440p   (Apple interpolation, only between real frames)"
        : "FRAME GEN ON   30 > \(targetFps) fps   native 1440p" + (displayHz % targetFps != 0 ? "  (uneven on \(displayHz) Hz)" : "")
            + "\nLAG  \(lag) ms  " + (lag >= 66 ? "(between real frames)" : "(part predicted ahead)")
    let notes = [hudNote, hudToast].filter { !$0.isEmpty }.joined(separator: "\n")
    // Glas theme: the glass card (HudCard.swift), compact or detailed (with the Takt strip), and the toasts.
    if controlUI?.themeID.hasPrefix("v10") == true {
        renderer.setOverlay(bitmap: drawGlasHud(overlayLevel == .aus ? nil : glasHud(detailed: overlayLevel == .ausfuehrlich),
                                                toast: overlayLevel == .aus ? hudToast : notes, scale: window.backingScaleFactor))
        return
    }
    let text: String?
    switch overlayLevel {
    case .ausfuehrlich:
        text = title + "\n" + hudNumbers + (notes.isEmpty ? "" : "\n" + notes)
            + "\n1 2 3 preset   [ ] fps   ← → lag   M mode   V original   H display   F fullscreen   R record   J timing (\(!Renderer.jit.isNaN || Renderer.couple ? "new" : "old"))"
            + (deviceSource?.volume != nil ? "   ↑ ↓ 0 volume" : "")
    case .kompakt: text = compactHud() + (notes.isEmpty ? "" : "\n" + notes)
    case .aus: text = hudToast.isEmpty ? nil : hudToast
    }
    renderer.setOverlay(text, color: renderer.generate ? .green : .orange, scale: window.backingScaleFactor)
}

// MARK: Fullscreen (F) and frame generation (V)

var isFullscreen = false
var windowedFrame = window.frame

/// Glas display, detailed: its Takt strip glides, so the card is redrawn 30 times a second (CoreGraphics, ~1 ms of CPU).
let hudGraphTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30, repeats: true) { _ in
    if overlayLevel == .ausfuehrlich, outputRunning, controlUI?.themeID.hasPrefix("v10") == true { updateHud() }
}
/// Pictures fg60 made itself since the start (the detailed Glas display's counter).
var generatedTotal = 0.0

/// Fullscreen: the pointer hides after 3 s without moving over the picture and comes back with the next move.
var pointerHidden = false
let pointerTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
    let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: .mouseMoved)
    guard isFullscreen, idle >= 3, window.frame.contains(NSEvent.mouseLocation) else { pointerHidden = false; return }
    if !pointerHidden { pointerHidden = true; NSCursor.setHiddenUntilMouseMoves(true) }
}

func setOpaque(_ opaque: Bool) {
    window.isOpaque = opaque && !outputInPreview  // in the preview the rounded corners show the theme behind
    window.backgroundColor = window.isOpaque ? .black : .clear
    view.metalLayer.isOpaque = opaque
}

/// Fullscreen covers the display fg60's window is on, menu bar and Dock included, and keeps the
/// focus, so F, V and H go on working. It is not a macOS fullscreen space: switching spaces would
/// take the captured window off screen. (Handing the focus to the captured app instead was tried:
/// PS Remote Play then swallowed every key and pulled its own window to the front.)
func setFullscreen(_ on: Bool) {
    guard on != isFullscreen else { return }
    isFullscreen = on
    renderer.resetQueue(view.metalLayer, fullscreen: isFullscreen)
    if let controlUI { controlUI.morph(on) }  // from the preview to the whole display and back
    else if on {
        windowedFrame = window.frame
        let screen = window.screen ?? NSScreen.main!
        window.styleMask = [.borderless]
        window.level = .mainMenu + 1
        window.hasShadow = false  // with a shadow macOS composites the window instead of going straight to the display
        window.setFrame(screen.frame, display: true)
    } else {
        window.styleMask = windowedStyle
        window.level = .normal
        window.hasShadow = true
        window.setFrame(windowedFrame, display: true)
    }
    // Opaque is what lets macOS hand the picture straight to the display in fullscreen ("Direct" in the
    // Metal HUD), and that is what makes frame pacing exact. Windowed over a captured window fg60 stays
    // see-through, because some apps stop drawing a window that is completely covered.
    setOpaque(on || windowSource == nil)
    // In fullscreen over the captured window itself: try opaque, and watch whether frames keep coming.
    if on, let source = windowSource, source.isOn(window.screen) {
        let before = pipeline.received
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: false) { _ in
            let mid = pipeline.received
            Timer.scheduledTimer(withTimeInterval: 1.0, repeats: false) { _ in
                guard isFullscreen else { return }
                let covered = pipeline.received - mid
                if covered < 15 {
                    setOpaque(false)
                    hudNote = "source stops when covered: see-through fullscreen (less even). Put it on another display."
                    print("Captured window stopped updating under an opaque fullscreen (\(covered) frames in 1 s, \(mid - before) in the 0.5 s before): staying see-through")
                    updateHud()
                } else {
                    print("Captured window keeps updating under an opaque fullscreen (\(covered) frames in 1 s)")
                }
            }
        }
    }
    if on || controlUI == nil {
        app.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    print("Fullscreen \(on ? "on" : "off")")
}

/// Output rate. Every rate costs about the same, so the only limit is the display.
func setFps(_ fps: Int) {
    followDisplay()
    guard fps <= displayHz else {
        hudNote = "\(fps) fps needs a faster display; this one does \(displayHz) Hz"
        updateHud()
        print(hudNote)
        return
    }
    hudNote = ""
    targetFps = fps
    stats.targetFrameMs = 1000.0 / Double(fps); stats.refreshMs = 1000.0 / Double(displayHz)
    updateHud()
    print("Output \(fps) fps")
}
func toggleFrameGeneration() {
    renderer.generate.toggle()
    updateHud()
    print("Frame generation \(renderer.generate ? "on" : "off")")
}
var fpsBeforeStandard = 90
func setStandard(_ on: Bool) {
    guard on != renderer.standard else { return }
    if on { fpsBeforeStandard = targetFps }
    renderer.standard = on
    setFps(on ? 60 : fpsBeforeStandard)
    print("Mode: \(on ? "standard" : "fast")")
}
/// J: the output timing of T14 on or off (draw 1 ms before the refresh the display link names, and output frames that
/// follow the source frames' phase in whole refreshes: FG_JIT=-1 FG_COUPLE=1), to compare live.
var newTiming: Bool { !Renderer.jit.isNaN || Renderer.couple }
func toggleTiming() {
    let on = !newTiming
    Renderer.jit = on ? -0.001 : .nan; Renderer.couple = on
    updateHud()
    print("Output timing: \(on ? "new (drawn 1 ms before the refresh, phase in whole refreshes)" : "old")")
}
func stepLag() {
    let now = renderer.lag * 1000
    renderer.lag = (lagSteps.first { $0 > now + 0.5 } ?? lagSteps[0]) / 1000
    updateHud()
    print("Lag \(Int(renderer.lag * 1000)) ms")
}
// Dragged to another display: follow its refresh rate.
NotificationCenter.default.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: nil) { _ in
    followDisplay()
    if targetFps > displayHz { setFps(displayHz >= 120 ? 120 : 60) }
    updateHud()
}

// Keys of the output window (KONZEPT §7), as plain key events while it has the focus. They used to be Carbon hot keys
// while fg60 was in front; with the control window in front those would take the keys from its theme, which handles
// its own keys and sends the same commands (ControlWindow.swift).
NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { event in
    if !noUI, event.window !== window { return event }
    return outputKey(event) ? nil : event
}
// Ctrl+Option keys from anywhere (Carbon hot keys need no Accessibility permission and work while another app is in front).
var hotKeyEvents = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                    EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
    var id = EventHotKeyID()
    GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                      MemoryLayout<EventHotKeyID>.size, nil, &id)
    globalKey(id.id, down: GetEventKind(event) == UInt32(kEventHotKeyPressed))
    return noErr
}, 2, &hotKeyEvents, nil, nil)

func registerHotKey(_ key: Int, modifiers: Int, id: UInt32) -> EventHotKeyRef? {
    var ref: EventHotKeyRef?
    let status = RegisterEventHotKey(UInt32(key), UInt32(modifiers), EventHotKeyID(signature: 0x66673630, id: id),
                                     GetApplicationEventTarget(), 0, &ref)
    if status != noErr { print("Could not register hot key \(id) (error \(status)); another app may own it.") }
    return ref
}
_ = registerHotKey(kVK_ANSI_Q, modifiers: controlKey | optionKey, id: 1)
for (key, id) in globalKeys { _ = registerHotKey(key, modifiers: controlKey | optionKey, id: id) }

// The same two switches for scripts: kill -USR1 / -USR2.
signal(SIGUSR1, SIG_IGN); signal(SIGUSR2, SIG_IGN)
let fullscreenSignal = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
fullscreenSignal.setEventHandler { setFullscreen(!isFullscreen) }
fullscreenSignal.resume()
let frameGenSignal = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
frameGenSignal.setEventHandler { toggleFrameGeneration() }
frameGenSignal.resume()

// MARK: Source

// Sources are kept alive by these globals.
var windowSource: WindowSource?, deviceSource: DeviceSource?, demoSource: DemoSource?
/// Frames reach the pipeline only while their source's gate is open: switching sources closes it, so a frame still
/// on its way from the old source never mixes with the new one.
final class SourceGate: @unchecked Sendable { var open = true }
var sourceGate = SourceGate()
func newGate() -> SourceGate { sourceGate.open = false; sourceGate = SourceGate(); return sourceGate }

func startWindow(_ text: String) async throws {
    let gate = newGate()
    let source = WindowSource { if gate.open { pipeline.ingest($0) } }
    pipeline.lossless = false
    let name = try await source.start(matching: text, titleBar: titleBar)
    windowSource = source
    print("Capturing window: \(name)")
}
/// `uniqueID`: exactly that device (the control window), else the first whose name contains `text`.
func startDevice(_ text: String, uniqueID: String? = nil) async throws {
    let gate = newGate()
    let source = DeviceSource { frame, arrival in if gate.open { pipeline.ingest(frame, arrival: arrival) } }
    pipeline.lossless = true
    let name = try await source.start(matching: text, uniqueID: uniqueID)
    deviceSource = source
    print("Capturing device: \(name)")
}
func startDemo() {
    let gate = newGate()
    pipeline.lossless = false
    demoSource = DemoSource { if gate.open { pipeline.ingest($0) } }
    demoSource!.start()
    print("Demo scene, 30 fps doubled into 60 Hz")
}
/// The frames of a `--record` recording, each after the same pause as when it was recorded.
/// Several recordings (space separated) play one after the other; `--loop` starts over until `--seconds`.
/// Another source chosen in the control window closes the gate: the replay ends there and fg60 stays.
func startReplay(_ target: String) {
    let gate = newGate()
    pipeline.lossless = replayLossless
    let files = target.split(separator: " ").map { p -> FileHandle in
        guard let f = FileHandle(forReadingAtPath: String(p)) else { die("Cannot read \(p)") }
        return f
    }
    let thread = Thread {
        repeat { for file in files where gate.open {
            Thread.sleep(forTimeInterval: 1.0 / 30)  // one frame's pause between clips, as at 30 fps
            var start: (recorded: Double, now: Double)?
            for i in replayFrom..<Recording.count(file) where gate.open {
                // A plain thread never drains autoreleased objects (the frame's 5.5 MB read, Metal objects of the chain): without
                // the pool the replay grew by ~170 MB/s, macOS swapped 8 GB in two minutes, input fell to 12 fps and the process was killed.
                autoreleasepool {
                    let (arrival, frame) = Recording.read(i, from: file)
                    let s = start ?? (arrival, CACurrentMediaTime()); start = s
                    let wait = s.now + arrival - s.recorded - CACurrentMediaTime()
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                    if gate.open { pipeline.ingest(frame) }
                    // --dups: the same frame again every 1/60 s until the next one is due, as a 60 Hz capture card delivers
                    // a 30 fps game (exact copies: tests the repeat path and `markStill`, not the card's noise).
                    if replayDups, i + 1 < Recording.count(file) {
                        let next = s.now + Recording.arrival(i + 1, from: file) - s.recorded
                        var at = s.now + arrival - s.recorded + 1.0 / 60  // on the 60 Hz grid of this frame's arrival
                        while next - at > 0.008, gate.open {
                            Thread.sleep(forTimeInterval: max(0, at - CACurrentMediaTime()))
                            pipeline.ingest(frame); at += 1.0 / 60
                        }
                    }
                }
            }
        } } while loopReplay && gate.open
        guard gate.open else { print("Replay: stopped (another source)"); return }
        print("Replay: done")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { exit(0) }
    }
    thread.qualityOfService = .userInteractive  // as the capture queue: a default one delivered frames late
    thread.start()
    print("Replaying \(target)\(loopReplay ? ", looped" : "")")
}

/// App launch without arguments: a console player's window first, then a capture card.
func startAnySource() async throws -> Bool {
    let apps = try await WindowSource.windows().compactMap { $0.owningApplication?.applicationName }
    for player in ["Remote Play", "chiaki"] where apps.contains(where: { $0.localizedCaseInsensitiveContains(player) }) {
        try await startWindow(player); return true
    }
    if let card = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices.first {
        try await startDevice(card.localizedName); return true
    }
    return false
}

@MainActor func startSource() async {
    do {
        switch command {
        case "window": try await startWindow(target)
        case "device": try await startDevice(target)
        case "demo": startDemo()
        case "game": startGame()
        case "replay": startReplay(target)
        default:
            if let ui = controlUI {  // the control window shows "no source" and looks again every 2 s
                if await ui.sources.startRemembered() { break }
                if !(try await startAnySource()) { ui.sources.noneFound() }
                break
            }
            while !(try await startAnySource()) {
                let alert = NSAlert()
                alert.messageText = "Nothing to capture yet"
                alert.informativeText = "Start PS Remote Play (or chiaki) and connect to your console, or plug in a capture card."
                alert.addButton(withTitle: "Try Again"); alert.addButton(withTitle: "Show Demo"); alert.addButton(withTitle: "Quit")
                switch alert.runModal() {
                case .alertFirstButtonReturn: continue
                case .alertSecondButtonReturn: startDemo()
                default: exit(0)
                }
                if demoSource != nil { break }
            }
        }
    } catch let error as Fail {
        if let ui = controlUI { ui.sources.failed(error.localizedDescription) } else { die(error.localizedDescription) }
    } catch {
        if let ui = controlUI { ui.sources.failed("Screen recording isn’t allowed (\(error.localizedDescription))"); return }
        // Anything else from a window capture is macOS refusing screen recording.
        if command == "app" {
            let alert = NSAlert()
            alert.messageText = "\(brand) needs permission to record the screen"
            alert.informativeText = "Turn on \(brand) under System Settings > Privacy & Security > Screen & System Audio Recording, then open fg60 again.\n\n(\(error.localizedDescription))"
            alert.addButton(withTitle: "Open Settings"); alert.addButton(withTitle: "Quit")
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
            }
            exit(1)
        }
        die(error.localizedDescription)
    }
    if windowSource == nil { setOpaque(true) }  // nothing underneath to keep alive: opaque from the start
    controlUI?.sources.adoptStarted()
    if startFullscreen || (controlUI != nil && wantFullscreen) { setFullscreen(true) }
}

// The control window (ControlWindow.swift): menus, status item, settings of the last run (app launch only), the
// output display; it shows itself once its theme has loaded.
let controlUI = noUI ? nil : ControlUI()
if controlUI == nil { window.makeKeyAndOrderFront(nil) }  // else it appears in the preview once the theme says where
app.activate(ignoringOtherApps: true)
followDisplay()
print("fg60 \(stand): achte auf \(standNote)")
print("Showing on \(window.screen?.localizedName ?? "?") (\(displayHz) Hz)")
// 90 fps where it divides the refresh rate (180 Hz), otherwise what the display does, up to 120.
setFps(askedFps ?? (displayHz % 90 == 0 ? 90 : min(displayHz, 120)))
if startStandard { setStandard(true) }
controlUI?.restore()
Task { await startSource() }

Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
    let report = stats.report(seconds: 1)
    print((showDiffs ? "\n" : "") + report.line)
    hudNumbers = report.hud
    metrics.add(report.numbers)
    if renderer.generate, outputRunning { generatedTotal += max(0, report.numbers.out - report.numbers.game) }
    updateHud()
}
/// The newest source frame as it is (no performance display) as a PNG; the picture is made here, the file written
/// off the main thread. (`--snapshot`, and Shift+S / the control window's screenshot.)
func saveSnapshot(to path: String, done: ((Bool) -> Void)? = nil) {
    guard let frame = pipeline.latest else { print("Snapshot: no frame captured yet"); done?(false); return }
    let bytes = renderer.image(a: frame, b: frame, motion: nil, t: -1).pixels
    DispatchQueue.global(qos: .utility).async {
        let ok = writePNG(bytes, to: path)
        print(ok ? "Snapshot saved to \(path)" : "Snapshot: could not write \(path)")
        DispatchQueue.main.async { done?(ok) }
    }
}
if let snapshotPath {
    Timer.scheduledTimer(withTimeInterval: 2, repeats: false) { _ in saveSnapshot(to: snapshotPath) }
}
if let path = recordOutput {
    do { renderer.recorder = try OutputRecorder(path: path) } catch { die("Cannot record the output: \(error.localizedDescription)") }
    atexit { renderer.recorder?.finish() }
}
if let seconds { Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { _ in exit(0) } }
app.run()
