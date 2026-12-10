import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A game-like scene whose true picture is known at every moment, for `fg60 sim`: a photo far away,
/// trees with ragged edges in front of it, pillars close by (each layer moving at its own speed, so
/// things cover and uncover each other), a figure that sways and swings an arm (motion that turns back),
/// a camera that stands, turns fast one way, then the other, then drifts, and a static HUD.
final class SimScene {
    private let pw: Int, ph: Int
    // Raw memory, never freed (one scene per run): arrays here cost an atomic retain per pixel and thread.
    private var planes: [UnsafeMutablePointer<UInt8>] = []  // the photo: Y, Cb, Cr, full resolution each
    private let mw = 4096
    private let mask: UnsafeMutablePointer<UInt8>           // tree cover, mw x frameH, repeats every mw pixels
    private let detail: UnsafeMutablePointer<UInt8>         // fine texture (games have lots), 1024 x 1024, repeats
    private var cam: [Float] = []       // camera position per millisecond, in pixels of the tree layer
    private let pool = makePool(width: frameW, height: frameH)

    init?(photo path: String = "/System/Library/Desktop Pictures/Sonoma.heic") {
        guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let img = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceThumbnailMaxPixelSize: 3072, kCGImageSourceCreateThumbnailFromImageAlways: true] as CFDictionary)
        else { return nil }
        pw = img.width; ph = img.height
        var rgba = [UInt8](repeating: 0, count: pw * ph * 4)
        let ctx = CGContext(data: &rgba, width: pw, height: ph, bitsPerComponent: 8, bytesPerRow: pw * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: pw, height: ph))
        var y = [UInt8](repeating: 0, count: pw * ph), cb = y, cr = y
        for i in 0..<(pw * ph) {  // BT.709, video range
            let r = Double(rgba[4 * i]), g = Double(rgba[4 * i + 1]), b = Double(rgba[4 * i + 2])
            y[i] = UInt8(16 + (0.2126 * r + 0.7152 * g + 0.0722 * b) * 219 / 255)
            cb[i] = UInt8(128 + (-0.1146 * r - 0.3854 * g + 0.5 * b) * 224 / 255)
            cr[i] = UInt8(128 + (0.5 * r - 0.4542 * g - 0.0458 * b) * 224 / 255)
        }
        planes = [y, cb, cr].map { a in let p = UnsafeMutablePointer<UInt8>.allocate(capacity: a.count); p.initialize(from: a, count: a.count); return p }
        // Tree cover: value noise over several scales, thresholded, thinning out towards the ground.
        func hash(_ x: Int, _ y: Int, _ seed: Int) -> Float {
            var h = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263 &+ seed &* 1442695041)
            h = (h ^ (h >> 13)) &* 1274126177
            return Float((h ^ (h >> 16)) & 0xFFFF) / 65535
        }
        let mw = self.mw
        func noise(_ x: Int, _ y: Int, _ cell: Int, _ seed: Int) -> Float {
            let period = mw / cell, cx = x / cell, cy = y / cell
            let fx = Float(x % cell) / Float(cell), fy = Float(y % cell) / Float(cell)
            let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
            let a = hash(cx % period, cy, seed), b = hash((cx + 1) % period, cy, seed)
            let c = hash(cx % period, cy + 1, seed), d = hash((cx + 1) % period, cy + 1, seed)
            return (a + (b - a) * sx) * (1 - sy) + (c + (d - c) * sx) * sy
        }
        var m = [UInt8](repeating: 0, count: mw * frameH)
        m.withUnsafeMutableBufferPointer { m in
            DispatchQueue.concurrentPerform(iterations: frameH) { y in
                for x in 0..<mw {
                    let v = 0.5 * noise(x, y, 256, 1) + 0.25 * noise(x, y, 64, 2) + 0.15 * noise(x, y, 16, 3) + 0.1 * noise(x, y, 4, 4)
                    let a = (v - 0.5 - 0.25 * Float(y) / Float(frameH)) / 0.02 + 0.5
                    m[y * mw + x] = UInt8(max(0, min(1, a)) * 255)
                }
            }
        }
        mask = .allocate(capacity: m.count); mask.initialize(from: m, count: m.count)
        detail = .allocate(capacity: 1024 * 1024)
        for y in 0..<1024 { for x in 0..<1024 {
            let v = 0.4 * hash(x / 2, y / 2, 7) + 0.35 * hash(x / 5, y / 5, 8) + 0.25 * hash(x / 11, y / 11, 9)
            detail[y * 1024 + x] = UInt8(v * 255)
        } }
        // Camera speed in px/s at moments in seconds, eased in between: stand, turn fast right, turn left, stand, drift.
        let keys: [(Double, Double)] = [(0, 0), (1.2, 0), (2.0, 1600), (3.2, 1600), (4.0, -1000), (5.2, -1000), (5.8, 0), (6.6, 0), (7.2, 400), (20, 400)]
        var x = 0.0
        for ms in 0..<20_000 {
            let t = Double(ms) / 1000
            let i = keys.lastIndex { $0.0 <= t }!, (t0, v0) = keys[i], (t1, v1) = keys[min(i + 1, keys.count - 1)]
            let f = t1 > t0 ? (1 - cos(.pi * (t - t0) / (t1 - t0))) / 2 : 0
            cam.append(Float(x)); x += (v0 + (v1 - v0) * f) / 1000
        }
    }

    /// The picture at `time` seconds (0-19).
    func frame(time: Double) -> CVPixelBuffer {
        let ms = time * 1000, i = min(Int(ms), cam.count - 2), f = Float(ms - Double(i))
        let cx = cam[i] + (cam[i + 1] - cam[i]) * f
        let s = State(cam: cx, camY: Float(20 * sin(2 * .pi * 0.3 * time)),
                      fx: Float(1150 + 300 * sin(2 * .pi * 0.2 * time) + 25 * sin(2 * .pi * 2.5 * time)),
                      fy: Float(850 + 10 * sin(2 * .pi * 5 * time)), arm: Float(0.6 * sin(2 * .pi * 1.3 * time)))
        let pb = newBuffer(pool)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), yr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self), cr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
        DispatchQueue.concurrentPerform(iterations: frameH) { y in
            for x in 0..<frameW { yp[y * yr + x] = UInt8(max(0, min(255, shade(Float(x), Float(y), s, 0)))) }
            if y % 2 == 0 {
                for x in 0..<(frameW / 2) {
                    let px = Float(2 * x) + 0.5, py = Float(y) + 0.5
                    cp[(y / 2) * cr + 2 * x] = UInt8(max(0, min(255, shade(px, py, s, 1))))
                    cp[(y / 2) * cr + 2 * x + 1] = UInt8(max(0, min(255, shade(px, py, s, 2))))
                }
            }
        }
        return pb
    }

    private struct State { let cam, camY, fx, fy, arm: Float }

    /// One plane's value at screen position (x, y): the layers from far to near.
    @inline(__always) private func shade(_ x: Float, _ y: Float, _ s: State, _ plane: Int) -> Float {
        do {
            let p = planes[plane]
            let neutral: Float = plane == 0 ? 0 : 128
            // Far: the photo's upper part, a third of the camera's speed.
            var v = photo(p, x + 0.35 * s.cam + 100, y + 200 + 0.35 * s.camY) + texture(x + 0.35 * s.cam, y + 0.35 * s.camY, plane, 30)
            // Trees: the photo's lower part, darkened, ragged edges.
            let a = maskAt(x + s.cam, y + s.camY)
            if a > 0 {
                let tree = (photo(p, x + s.cam + 700, y + 1500 + s.camY) - neutral) * (plane == 0 ? 0.55 : 1) + neutral + texture(x + s.cam + 333, y + s.camY + 333, plane, 45)
                v += (tree - v) * a
            }
            // Pillars, near: 1.7 times the camera's speed, 150 px wide every 1100.
            let u = x + 1.7 * s.cam, d = u - 1100 * (u / 1100).rounded(.down)
            let pillar = max(0, min(1, min(d, 150 - d) + 0.5))
            if pillar > 0 {
                let shading = plane == 0 ? 70 + 50 * sin(d / 150 * .pi) : 128
                let grain = texture(d + 600, y + 1.7 * s.camY + 600, plane, 40)
                v += (shading + grain - v) * pillar
            }
            // The figure: body, head and a swinging arm, textured, dark.
            let ex = (x - s.fx) / 100, ey = (y - s.fy) / 250
            let hx = x - s.fx, hy = y - (s.fy - 310)
            let ax = x - (s.fx + 80), ay = y - (s.fy - 180), ux = sin(s.arm), uy = cos(s.arm)
            let along = max(0, min(260, ax * ux + ay * uy)), armDist = hypot(ax - along * ux, ay - along * uy)
            let figure = max(max(0, min(1, (1 - (ex * ex + ey * ey).squareRoot()) * 100 + 0.5)),
                             max(0, min(1, 70 - hypot(hx, hy) + 0.5)), max(0, min(1, 22 - armDist + 0.5)))
            if figure > 0 {
                let skin = (photo(p, x - s.fx + 2600, y - s.fy + 2600) - neutral) * (plane == 0 ? 0.45 : 0.6) + neutral + texture(x - s.fx + 200, y - s.fy + 200, plane, 35)
                v += (skin - v) * figure
            }
            // Static HUD: a box of text bottom left, fine stripes top left.
            if x >= 60, x < 520, y >= 1160, y < 1380 {
                let row = Int(y - 1180) / 28, inRow = Int(y - 1180) % 28, ch = Int(x - 80) / 12
                let on = y >= 1180 && row < 6 && inRow < 16 && x >= 80 && x < 500 && (ch * 7 + row * 13) % 5 != 0 && Int(x - 80) % 12 < 9 && (inRow + Int(x)) % 3 != 0
                v = plane == 0 ? (on ? 230 : 40) : 128
            }
            if y >= 40, y < 120, x >= 40, x < 340 { v = plane == 0 ? (Int(x) / 4 % 2 == 0 ? 235 : 16) : 128 }
            return v
        }
    }

    @inline(__always) private func photo(_ p: UnsafePointer<UInt8>, _ x: Float, _ y: Float) -> Float {
        let fx = x.rounded(.down), fy = y.rounded(.down), ax = x - fx, ay = y - fy
        func mirror(_ v: Int, _ n: Int) -> Int { let m = ((v % (2 * n)) + 2 * n) % (2 * n); return m < n ? m : 2 * n - 1 - m }
        let x0 = mirror(Int(fx), pw), x1 = mirror(Int(fx) + 1, pw), y0 = mirror(Int(fy), ph), y1 = mirror(Int(fy) + 1, ph)
        let a = Float(p[y0 * pw + x0]), b = Float(p[y0 * pw + x1]), c = Float(p[y1 * pw + x0]), d = Float(p[y1 * pw + x1])
        return (a + (b - a) * ax) * (1 - ay) + (c + (d - c) * ax) * ay
    }

    /// Fine texture moving with a layer: luma only, `amount` from darkest to brightest.
    @inline(__always) private func texture(_ x: Float, _ y: Float, _ plane: Int, _ amount: Float) -> Float {
        guard plane == 0 else { return 0 }
        let fx = x.rounded(.down), fy = y.rounded(.down), ax = x - fx, ay = y - fy
        let x0 = Int(fx) & 1023, x1 = (x0 + 1) & 1023, y0 = Int(fy) & 1023, y1 = (y0 + 1) & 1023
        let a = Float(detail[y0 * 1024 + x0]), b = Float(detail[y0 * 1024 + x1]), c = Float(detail[y1 * 1024 + x0]), d = Float(detail[y1 * 1024 + x1])
        return (((a + (b - a) * ax) * (1 - ay) + (c + (d - c) * ax) * ay) / 255 - 0.5) * amount
    }

    @inline(__always) private func maskAt(_ x: Float, _ y: Float) -> Float {
        let fx = x.rounded(.down), fy = y.rounded(.down), ax = x - fx, ay = y - fy
        let x0 = ((Int(fx) % mw) + mw) % mw, x1 = (x0 + 1) % mw, y0 = max(0, min(frameH - 1, Int(fy))), y1 = max(0, min(frameH - 1, Int(fy) + 1))
        let m = mask
        let a = Float(m[y0 * mw + x0]), b = Float(m[y0 * mw + x1]), c = Float(m[y1 * mw + x0]), d = Float(m[y1 * mw + x1])
        return ((a + (b - a) * ax) * (1 - ay) + (c + (d - c) * ax) * ay) / 255
    }
}

/// `fg60 sim`: both modes on `SimScene`, every output picture against the truth.
///
/// The fast mode's pictures are timed as live: frames every 33.3 ms, each one's motion ready `motionMs`
/// later, every picture drawn `aheadMs` before it is on the display (both as measured live), the moment
/// shown chosen by the renderer's own rule for the lag, and a new frame shown with the previous motion
/// until its own is ready. The standard mode shows midpoints and real frames, evenly at 60 fps.
/// "hold" is no frame generation: the newest frame, at the fast mode's delay.
///
/// Per picture: the blocks of `fg60 artifacts` against the truth at the moment it shows (artifact,
/// right, near, gain), and its PSNR. Then where things are against an evenly running clock (the truth at
/// display time minus the mean delay): how far blocks are off ("off", px) and how often a block's
/// offset changes by more than 2 px from one picture to the next ("jumps": stutter, judder, overshoot
/// pulled back, a tear that comes and goes), per block and second.
func simulate(seconds: Double, lags: [Double], standard: Bool, hold: Bool, dump: String?) -> Bool {
    let began = Date()
    guard let scene = SimScene() else { print("cannot load the photo for the scene"); return false }
    let stats = Stats()
    guard let renderer = try? Renderer(stats: stats), let estimator = try? MotionEstimator(), let judge = try? MotionEstimator(checked: false)
    else { print("could not start Metal or motion estimation"); return false }
    let interpolator = standard ? try? Interpolator() : nil
    let start = 0.9, end = start + seconds, span = 1.0 / 30, motionMs = 10.0, aheadMs = 11.0
    let first = Int(start * 30) - 3, last = Int(end * 30) + 2

    // Source frames and the motion of each pair, in order (as live).
    var frames: [Int: CVPixelBuffer] = [:], fields: [Int: MotionField] = [:]
    for k in first...last {
        autoreleasepool {
            frames[k] = scene.frame(time: Double(k) * span)
            if let a = frames[k - 1], let f = estimator.estimate(prev: a, cur: frames[k]!) { fields[k] = f }
        }
    }
    print(String(format: "scene: %d frames ready in %.0f s", frames.count, Date().timeIntervalSince(began)))
    func plain(_ pb: CVPixelBuffer) -> [UInt8] { renderer.image(a: pb, b: pb, motion: nil, t: -1).pixels }
    func psnr(_ a: [UInt8], _ b: [UInt8]) -> Double {
        var sum = 0.0
        for i in stride(from: 0, to: a.count, by: 4) { for c in 0..<3 { let d = Double(a[i + c]) - Double(b[i + c]); sum += d * d } }
        return 10 * log10(255 * 255 / max(sum / Double(a.count / 4 * 3), 1e-9))
    }

    /// One output picture: shown at display time `T`, showing the moment `c`, made by `make`; `plains`: the real frames it could have been.
    struct Shot { let T, c: Double; let make: () -> [UInt8]; let plains: [Int] }
    struct Result { var artifact = 0.0, right = 0.0, near = 0.0, gain = 0.0, psnr = 0.0, off = 0.0, jumps = 0.0, n = 0, steps = 0, delay = 0.0, seconds = 0.0, worst = -1.0 }
    let bw = frameW / 16, bh = frameH / 16, judged = Double((bw - 2) * (bh - 2))
    var rows: [(String, Result)] = []

    func run(_ name: String, _ shots: [Shot]) {
        let delay = shots.map { $0.T - $0.c }.reduce(0, +) / Double(shots.count)
        var r = Result(), lastVectors: [Float]?
        r.delay = delay * 1000; r.seconds = shots.last!.T - shots.first!.T
        for shot in shots {
            autoreleasepool {
                let made = shot.make(), truth = plain(scene.frame(time: shot.c))
                let (kind, gained) = classify(made: made, truth: truth, plain: shot.plains.map { plain(frames[$0]!) })
                let artifacts = Double(kind.filter { $0 == 3 }.count)
                r.artifact += artifacts; r.right += Double(kind.filter { $0 == 0 }.count); r.near += Double(kind.filter { $0 == 1 }.count)
                r.gain += Double(gained.filter { $0 }.count); r.psnr += psnr(made, truth); r.n += 1
                // Against the evenly running clock.
                let even = plain(scene.frame(time: shot.T - delay))
                if let f = judge.estimate(prev: lumaBuffer(even), cur: lumaBuffer(made)) {
                    let n = bw * bh
                    var vectors = [Float](repeating: 0, count: 2 * n), off: Float = 0, jumps = 0
                    for i in 0..<n {
                        let x = Float(f.vectors[4 * i]), y = Float(f.vectors[4 * i + 1])
                        vectors[2 * i] = x; vectors[2 * i + 1] = y; off += hypot(x, y)
                        if let lastVectors, hypot(x - lastVectors[2 * i], y - lastVectors[2 * i + 1]) > 2 { jumps += 1 }
                    }
                    r.off += Double(off) / Double(n)
                    if lastVectors != nil { r.jumps += Double(jumps) / Double(n); r.steps += 1 }
                    lastVectors = vectors
                }
                if let dump, artifacts > r.worst {
                    r.worst = artifacts
                    writeSim(made: made, truth: truth, kind: kind, to: dump + "/" + name.replacingOccurrences(of: " ", with: "_") + ".png")
                }
            }
        }
        rows.append((name, r))
        // How evenly the moments shown advance: steps that differ from the display's by more than 3 ms.
        let steps = zip(shots.dropFirst(), shots).map { ($0.c - $1.c) - ($0.T - $1.T) }
        print(String(format: "  timing: %d of %d steps off by more than 3 ms (worst %.1f ms)", steps.filter { abs($0) > 0.003 }.count, steps.count, 1000 * (steps.map(abs).max() ?? 0)))
        let n = Double(r.n)
        print(String(format: "%-16@ delay %5.1f ms  artifact %5.2f  right %5.1f  near %5.1f  gain %5.1f  %%   PSNR %5.2f dB   off %5.2f px   jumps %5.2f /s   (%d pictures)",
                     name as NSString, r.delay, 100 * r.artifact / n / judged, 100 * r.right / n / judged, 100 * r.near / n / judged, 100 * r.gain / n / judged,
                     r.psnr / n, r.off / n, r.jumps / r.seconds, r.n))
    }
    if let dump { try? FileManager.default.createDirectory(atPath: dump, withIntermediateDirectories: true) }

    // Fast mode at 90 fps: the renderer's rule for the moment shown (Renderer.draw), with frames on time.
    for lag in lags {
        var shots: [Shot] = [], behind = 0.0
        let l = lag / 1000
        for T in stride(from: start + 0.1, to: end, by: 1.0 / 90) {
            let drawn = T - aheadMs / 1000, n = Int((drawn * 30).rounded(.down))
            let own = Double(n) * span + motionMs / 1000 <= drawn
            // A new frame waits for its own motion, or is shown at once with the previous one when the lag is short.
            let (b, fieldOf) = own ? (n, n) : (l < 0.02 ? (n, n - 1) : (n - 1, n - 1))
            let prevTime = Double(b - 1) * span
            let ahead = Renderer.ahead(span: span, lag: l, reach: (motionMs + aheadMs) / 1000 + 1.0 / 180)  // drawn on the next output frame
            let over = (T - l - behind - prevTime) / span - (1 + ahead)
            behind = over > 0 ? min(behind + over * span, max(0, span - l)) : behind * 0.99
            let t = min(max((T - l - behind - prevTime) / span, 0), 1 + ahead)
            let field = fields[fieldOf]!, a = frames[b - 1]!, bb = frames[b]!
            shots.append(Shot(T: T, c: prevTime + t * span, make: { renderer.image(a: a, b: bb, motion: field, t: t).pixels }, plains: t <= 1 ? [b - 1, b] : [b]))
        }
        run("fast lag \(Int(lag))", shots)
    }
    // No generation: the newest frame, at 90 fps, as soon as the fast mode could show it.
    if hold {
        let shots = stride(from: start + 0.1, to: end, by: 1.0 / 90).map { T -> Shot in
            let n = Int(((T - (aheadMs + motionMs) / 1000) * 30).rounded(.down))
            return Shot(T: T, c: Double(n) * span, make: { plain(frames[n]!) }, plains: [n])
        }
        run("hold (30 fps)", shots)
    }
    // Standard mode: midpoint, real frame, midpoint ... evenly at 60 fps.
    if let interpolator {
        var shots: [Shot] = []
        for j in Int(((start + 0.1) * 60).rounded(.up))..<Int((end * 60).rounded(.down)) {
            let c = Double(j) / 60, k = (j + 1) / 2
            if j % 2 == 0 { shots.append(Shot(T: c + 0.065, c: c, make: { plain(frames[j / 2]!) }, plains: [j / 2])); continue }
            shots.append(Shot(T: c + 0.065, c: c, make: {
                guard let strips = interpolator.midpoint(prev: frames[k - 1]!, cur: frames[k]!) else { return plain(frames[k]!) }
                return renderer.image(strips: strips, prev: frames[k - 1]!, cur: frames[k]!)
            }, plains: [k - 1, k]))
        }
        run("standard", shots)
    }
    print(String(format: "%.0f s", Date().timeIntervalSince(began)))
    return true
}

/// generated | true | generated with artifact blocks red, half size.
private func writeSim(made: [UInt8], truth: [UInt8], kind: [UInt8], to path: String) {
    let w = frameW / 2, h = frameH / 2, bw = frameW / 16
    var out = [UInt8](repeating: 0, count: 3 * w * h * 4)
    for y in 0..<h { for x in 0..<w {
        let s = ((2 * y) * frameW + 2 * x) * 4, red = kind[(2 * y / 16) * bw + 2 * x / 16] == 3
        for c in 0..<3 {
            out[(y * 3 * w + x) * 4 + c] = made[s + c]
            out[(y * 3 * w + w + x) * 4 + c] = truth[s + c]
            out[(y * 3 * w + 2 * w + x) * 4 + c] = red ? UInt8(Int(made[s + c]) / 2 + (c == 2 ? 127 : 0)) : made[s + c]
        }
    } }
    let context = CGContext(data: &out, width: 3 * w, height: h, bitsPerComponent: 8, bytesPerRow: 3 * w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, context.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
}
