import AppKit
import CoreVideo
import GameController
import QuartzCore

// `fg60 game`: a small game locked to 30 fps, played with a controller, whose frames go through the pipeline
// like a capture card's, to feel the input lag of each mode.
//
// Capture card delay (console > HDMI > Elgato > USB > Mac), `--capture-ms`, default 35:
// - Elgato states about 30 ms for the Game Capture 4K S (quoted in Notebookcheck's 4K S review and B&H's listing).
// - Streamer Magazine measured about 43 ms (4K S) and 60 ms (4K X) from the console's passthrough screen to the
//   OBS preview on Windows, OBS drawing the preview and that monitor included:
//   https://alive-project.com/en/streamer-magazine/article/19722/
// No measured figure for macOS (UVC/AVFoundation) was found. It is the same in every mode, so it shifts the
// total, never the comparison. The game's own delay (a real one samples input 1-3 frames before scan-out) is left out.

var game: Game?

private let W = 4096, H = 3072  // the game world, wrapping both ways; multiples of the largest noise cell
private let gameModes = ["fast, lag 66 ms (almost only between real frames)", "fast, lag 83 ms (only between real frames)",
                         "fast, lag 50 ms (partly predicted)", "standard (Apple, 60 fps)", "frame generation off (30 fps as it comes)"]
private let gameLags = [0.066, 0.083, 0.050, 0, 0.008]  // ponytail: "off" runs at lag 8 so `preview` puts each frame on screen as it arrives, not after its motion

func startGame() {
    GCController.shouldMonitorBackgroundEvents = true  // input keeps coming if another app takes the focus
    for (name, what) in [(Notification.Name.GCControllerDidConnect, "connected"), (.GCControllerDidDisconnect, "gone")] {
        NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { n in
            print("Controller \(what): \((n.object as? GCController)?.vendorName ?? "?")")
        }
    }
    let g = Game(capture: (option("--capture-ms") ?? 35) / 1000, auto: flag("--auto"))
    game = g
    g.mode = min(max(Int(option("--mode") ?? 1), 1), gameModes.count) - 1
    setGameMode(g.mode, blind: false)
    g.start()
    print("Game: 30 fps, sent as HDMI 60 Hz (each frame twice), capture card delay \(Int(g.capture * 1000)) ms"
          + (GCController.controllers().isEmpty ? "; no controller yet" : ""))
}

/// Main thread. Switches fg60 the way its keys do.
func setGameMode(_ m: Int, blind: Bool) {
    renderer.generate = m != 4
    setStandard(m == 3)
    if m != 3 { renderer.lag = gameLags[m]; setFps(90) }
    game?.blind = blind
    hudVisible = !blind
    gameNote()
    print("Game mode \(m + 1): \(gameModes[m])" + (blind ? " (blind)" : ""))
}

func gameNote() {
    guard let game else { return }
    hudNote = "GAME  \(game.blind ? "blind: lag 66, 83 or 50?" : "mode \(game.mode + 1): " + gameModes[game.mode])   score \(game.score)   capture card \(Int(game.capture * 1000)) ms"
        + "\nd-pad up/right/left/down = mode 1-4   Circle = 5   L1 R1 = previous/next   Triangle = blind 66/83/50   Square = show   Cross = flash"
    updateHud()
}

final class Game {
    let capture: Double
    private let auto: Bool
    var mode = 0, score = 0, blind = false  // main thread
    private var luma: [UInt8], chroma: [UInt8]
    private let pool = makePool(width: frameW, height: frameH)
    private var x = 0.0, y = 0.0  // the player, always mid-screen: the world moves under the stick
    private var targets: [(x: Double, y: Double)] = []
    private var flash = false, was = [Bool](repeating: false, count: 9)
    private lazy var myMode = mode
    private var queue: [(due: Double, frame: CVPixelBuffer)] = []
    private let lock = NSLock(), ready = DispatchSemaphore(value: 0)

    init(capture: Double, auto: Bool) {
        self.capture = capture; self.auto = auto
        luma = [UInt8](repeating: 0, count: W * H)
        chroma = [UInt8](repeating: 128, count: W * H / 2)
        func hash(_ x: Int, _ y: Int, _ seed: Int) -> Double {
            var h = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263 &+ seed &* 1442695041)
            h = (h ^ (h >> 13)) &* 1274126177
            return Double((h ^ (h >> 16)) & 0xFFFF) / 65535.0
        }
        func noise(_ x: Int, _ y: Int, cell: Int, seed: Int) -> Double {  // value noise, periodic in x and y
            let cx = x / cell, cy = y / cell, px = W / cell, py = H / cell
            let fx = Double(x % cell) / Double(cell), fy = Double(y % cell) / Double(cell)
            let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
            let a = hash(cx % px, cy % py, seed), b = hash((cx + 1) % px, cy % py, seed)
            let c = hash(cx % px, (cy + 1) % py, seed), d = hash((cx + 1) % px, (cy + 1) % py, seed)
            return (a + (b - a) * sx) * (1 - sy) + (c + (d - c) * sx) * sy
        }
        luma.withUnsafeMutableBufferPointer { l in
            DispatchQueue.concurrentPerform(iterations: H) { y in
                for x in 0..<W {
                    let v = 0.45 * noise(x, y, cell: 256, seed: 1) + 0.3 * noise(x, y, cell: 64, seed: 2)
                        + 0.17 * noise(x, y, cell: 16, seed: 3) + 0.08 * noise(x, y, cell: 4, seed: 4)
                    l[y * W + x] = UInt8(16 + 219 * v)
                }
            }
        }
        chroma.withUnsafeMutableBufferPointer { c in
            DispatchQueue.concurrentPerform(iterations: H / 2) { y in
                for x in 0..<W / 2 {
                    c[y * W + 2 * x] = UInt8(128 + 70 * (noise(2 * x, 2 * y, cell: 256, seed: 5) - 0.5))
                    c[y * W + 2 * x + 1] = UInt8(128 + 70 * (noise(2 * x, 2 * y, cell: 256, seed: 6) - 0.5))
                }
            }
        }
        // Hard-edged blocks, big and small, so there are real edges to follow.
        for i in 0..<400 {
            let x0 = Int(hash(i, 0, 7) * Double(W)), y0 = Int(hash(i, 1, 7) * Double(H))
            let w = 16 + Int(hash(i, 2, 7) * hash(i, 5, 7) * 260), h = 16 + Int(hash(i, 3, 7) * hash(i, 6, 7) * 320)
            let v = UInt8(30 + hash(i, 4, 7) * 190)
            for y in y0..<y0 + h { for x in x0..<x0 + w { luma[(y % H) * W + x % W] = v } }
        }
        for _ in 0..<3 { targets.append(spawn()) }
    }

    func start() {
        let delivery = Thread { [unowned self] in  // the capture card: each frame reaches fg60 `capture` after it was sent
            while true {
                ready.wait()
                lock.lock()
                var (due, frame) = queue.removeFirst()
                // As AVFoundation does (alwaysDiscardsLateVideoFrames): a frame that comes while fg60 is still busy
                // with the one before is dropped for the newer one, so a slow moment never builds up a queue.
                while let newer = queue.first, newer.due <= CACurrentMediaTime() { (due, frame) = queue.removeFirst(); ready.wait() }
                lock.unlock()
                let wait = due - CACurrentMediaTime()
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                autoreleasepool { pipeline.ingest(frame) }  // a plain thread never drains its autoreleased objects (see startReplay)
            }
        }
        let console = Thread { [unowned self] in  // HDMI 60 Hz; the game makes a new frame every second refresh
            var next = CACurrentMediaTime(), tick = 0, frame: CVPixelBuffer?
            while true {
                if tick % 2 == 0 { autoreleasepool { step(time: next); frame = render() } }
                lock.lock(); queue.append((next + capture, frame!)); lock.unlock()
                ready.signal()
                tick += 1; next += 1.0 / 60
                let wait = next - CACurrentMediaTime()
                if wait > 0 { Thread.sleep(forTimeInterval: wait) } else if wait < -0.1 { next = CACurrentMediaTime() }
            }
        }
        for (t, name) in [(delivery, "fg60.game.capture"), (console, "fg60.game")] {
            t.name = name; t.qualityOfService = .userInteractive; t.start()
        }
    }

    private func spawn() -> (x: Double, y: Double) {
        let a = Double.random(in: 0..<2 * .pi), r = Double.random(in: 500...1100)
        return (wrap(x + r * cos(a), Double(W)), wrap(y + r * sin(a), Double(H)))
    }
    private func wrap(_ v: Double, _ p: Double) -> Double { let m = v.truncatingRemainder(dividingBy: p); return m < 0 ? m + p : m }
    /// Shortest way from b to a on the wrapping world.
    private func delta(_ a: Double, _ b: Double, _ p: Double) -> Double { let d = wrap(a - b, p); return d > p / 2 ? d - p : d }

    /// One game frame: read the controller, move, touch targets. `time` is this frame's tick.
    private func step(time: Double) {
        var sx = 0.0, sy = 0.0, pressed = [Bool](repeating: false, count: 9)
        if let pad = (GCController.current ?? GCController.controllers().first)?.extendedGamepad {
            sx = Double(pad.leftThumbstick.xAxis.value); sy = Double(pad.leftThumbstick.yAxis.value)
            flash = pad.buttonA.isPressed  // Cross
            pressed = [pad.dpad.up.isPressed, pad.dpad.right.isPressed, pad.dpad.left.isPressed, pad.dpad.down.isPressed, pad.buttonB.isPressed,
                       pad.leftShoulder.isPressed, pad.rightShoulder.isPressed, pad.buttonY.isPressed, pad.buttonX.isPressed]  // B = Circle
        }
        if auto { sx = cos(time * 0.9); sy = sin(time * 1.3) }  // for testing without hands: a figure eight
        let m = (sx * sx + sy * sy).squareRoot()
        if m < 0.12 { sx = 0; sy = 0 }
        let speed = 1400.0 / 30  // px per frame at full tilt
        x = wrap(x + sx * speed, Double(W)); y = wrap(y - sy * speed, Double(H))
        for i in targets.indices where abs(delta(targets[i].x, x, Double(W))) < 110 && abs(delta(targets[i].y, y, Double(H))) < 110 {
            targets[i] = spawn()
            DispatchQueue.main.async { game?.score += 1; gameNote() }
        }
        for i in pressed.indices where pressed[i] && !was[i] {
            switch i {
            case 0...4: myMode = i
            case 5: myMode = (myMode + 4) % 5
            case 6: myMode = (myMode + 1) % 5
            case 7: myMode = Int.random(in: 0...2)
            default: DispatchQueue.main.async { if let g = game { g.blind = false; hudVisible = true; gameNote() } }; continue
            }
            let m = myMode, blind = i == 7
            DispatchQueue.main.async { game?.mode = m; setGameMode(m, blind: blind) }
        }
        was = pressed
    }

    private func render() -> CVPixelBuffer {
        let pb = newBuffer(pool)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        let left = Int(wrap(x - Double(frameW / 2), Double(W))), top = Int(wrap(y - Double(frameH / 2), Double(H)))
        let first = min(frameW, W - left)
        luma.withUnsafeBufferPointer { src in
            for r in 0..<frameH {
                let row = src.baseAddress! + ((top + r) % H) * W
                memcpy(yp + r * yRow, row + left, first)
                if first < frameW { memcpy(yp + r * yRow + first, row, frameW - first) }
            }
        }
        let cLeft = left & ~1, cFirst = min(frameW, W - cLeft)  // chroma is stored in Cb/Cr pairs
        chroma.withUnsafeBufferPointer { src in
            for r in 0..<frameH / 2 {
                let row = src.baseAddress! + ((top / 2 + r) % (H / 2)) * W
                memcpy(cp + r * cRow, row + cLeft, cFirst)
                if cFirst < frameW { memcpy(cp + r * cRow + cFirst, row, frameW - cFirst) }
            }
        }
        func rect(_ cx: Int, _ cy: Int, _ half: Int, _ l: UInt8, _ cb: UInt8, _ cr: UInt8) {  // centred square, clipped
            let x0 = max(0, cx - half), x1 = min(frameW, cx + half), y0 = max(0, cy - half), y1 = min(frameH, cy + half)
            guard x0 < x1, y0 < y1 else { return }
            for r in y0..<y1 { memset(yp + r * yRow + x0, Int32(l), x1 - x0) }
            for r in y0 / 2..<(y1 + 1) / 2 { for c in x0 / 2..<(x1 + 1) / 2 { cp[r * cRow + 2 * c] = cb; cp[r * cRow + 2 * c + 1] = cr } }
        }
        for t in targets {
            let sx = frameW / 2 + Int(delta(t.x, x, Double(W))), sy = frameH / 2 + Int(delta(t.y, y, Double(H)))
            rect(sx, sy, 60, 82, 90, 240)   // red
            rect(sx, sy, 24, 235, 128, 128)
        }
        rect(frameW / 2, frameH / 2, 58, 16, 128, 128)  // the player: dark rim, bright green
        rect(frameW / 2, frameH / 2, 50, 190, 40, 50)
        if flash { rect(frameW - 400, frameH - 400, 320, 235, 128, 128) }  // Cross: a big white patch, bottom right
        return pb
    }
}
