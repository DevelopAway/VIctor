import AVFoundation
import CoreVideo
import Foundation

/// `fg60 track <recording> --at a-b --box x,y,w,h [--dump dir]`: follows one small sharp thing (a logo) through
/// the pictures each mode would show live, and measures how far it leaves its path.
///
/// Per pair of real frames k-1, k: a template is cut from k-1 at the box, found again (to a tenth of a pixel)
/// in k and in every picture shown between them. Between two real frames the thing moves almost evenly, so a
/// picture at moment t should show it at t of the way: the distance from there is how far it jumped. The
/// per-picture scores in `artifacts` forgive a pixel of shift, and a picture on its own can look clean while
/// the thing wobbles back and forth from picture to picture: this is what that looks like in numbers.
/// - fast: pictures at 1/3 and 2/3 (pure interpolation, lag of about 80 ms and more)
/// - fast ahead: the same moments predicted from the pair before (t = 4/3, 5/3; most pictures at lag 50)
/// - standard: Apple's midpoint
func trackTest(recording path: String, range: ClosedRange<Int>, box: [Int], dump: String?) -> Bool {
    guard let file = FileHandle(forReadingAtPath: path) else { print("cannot read \(path)"); return false }
    let stats = Stats()
    guard let renderer = try? Renderer(stats: stats), let estimator = try? MotionEstimator() else { print("could not start Metal or motion estimation"); return false }
    let interpolator = try? Interpolator()
    let (bw, bh) = (box[2], box[3])

    struct Tally { var off: [Double] = [], rms: [Double] = [] }
    var tallies: [String: Tally] = [:], order: [String] = []
    func add(_ name: String, off: Double, rms: Double) {
        if tallies[name] == nil { tallies[name] = Tally(); order.append(name) }
        tallies[name]!.off.append(off); tallies[name]!.rms.append(rms)
    }
    var pos = (Double(box[0]), Double(box[1])), velocity = (0.0, 0.0)  // the box in the newest real frame, sub-pixel; its last step
    var older: CVPixelBuffer?, prev = Recording.read(range.lowerBound, from: file).frame
    var strips: [String: [[UInt8]]] = [:]
    let shown = 6  // pairs in the dump
    for k in (range.lowerBound + 1)...range.upperBound {
        let cur = Recording.read(k, from: file).frame
        let at = (Int(pos.0.rounded()), Int(pos.1.rounded()))
        let lp = luma(renderer.image(a: prev, b: prev, motion: nil, t: -1).pixels)
        let template = zcut(lp, at, bw, bh)
        let real = renderer.image(a: cur, b: cur, motion: nil, t: -1).pixels
        let end = zfind(template, at: at, guess: velocity, radius: 24, bw: bw, bh: bh, in: luma(real))
        guard end.ncc > 0.7 else { print("lost it at frame \(k) (correlation \(String(format: "%.2f", end.ncc)))"); break }
        velocity = (end.dx + Double(at.0) - pos.0, end.dy + Double(at.1) - pos.1)
        // The thing as it should look at moment t: frame k-1's box, and the picture read there moved by t of the step (bilinear).
        func wrong(_ l: [UInt8], _ ox: Double, _ oy: Double) -> Double {
            var e = 0.0
            for y in 0..<bh { for x in 0..<bw {
                let fx = Double(at.0 + x) + ox, fy = Double(at.1 + y) + oy, x0 = Int(fx.rounded(.down)), y0 = Int(fy.rounded(.down)), ax = fx - Double(x0), ay = fy - Double(y0)
                func v(_ i: Int, _ j: Int) -> Double { Double(l[(y0 + j) * frameW + x0 + i]) }
                let got = (1 - ay) * ((1 - ax) * v(0, 0) + ax * v(1, 0)) + ay * ((1 - ax) * v(0, 1) + ax * v(1, 1))
                let d = got - Double(lp[(at.1 + y) * frameW + at.0 + x]); e += d * d
            } }
            return sqrt(e / Double(bw * bh))
        }
        func score(_ name: String, _ t: Double, _ picture: [UInt8]) {
            let l = luma(picture)
            let f = zfind(template, at: at, guess: (t * end.dx, t * end.dy), radius: 5, bw: bw, bh: bh, in: l)  // less than half the logo's 12 px period
            add(name, off: hypot(f.dx - t * end.dx, f.dy - t * end.dy), rms: wrong(l, t * end.dx, t * end.dy))
            if ProcessInfo.processInfo.environment["FG_EACH"] != nil { print(String(format: "  %d %@ t %.2f step %.1f,%.1f off %.2f wrong %.1f", k, name, t, end.dx, end.dy, hypot(f.dx - t * end.dx, f.dy - t * end.dy), wrong(l, t * end.dx, t * end.dy))) }
            if dump != nil, k - range.lowerBound <= shown { strips[name, default: []].append(picture) }
        }
        let m = lumaDifference(prev, cur) < cutThreshold ? estimator.estimate(prev: prev, cur: cur, before: older) : nil
        if let m {
            for t in [1.0 / 3, 2.0 / 3] { score("fast", t, renderer.image(a: prev, b: cur, motion: m, t: t).pixels) }
            let quick = ProcessInfo.processInfo.environment["FG_NOSTD"] != nil  // ponytail: tuning runs, fast rows only
            if !quick, let older, lumaDifference(older, prev) < cutThreshold, let mo = estimator.estimate(prev: older, cur: prev) {
                for t in [1.0 / 3, 2.0 / 3] { score("fast ahead", t, renderer.image(a: older, b: prev, motion: mo, t: 1 + t).pixels) }
            }
            if !quick, let mid = interpolator?.midpoint(prev: prev, cur: cur) { score("standard", 0.5, renderer.image(strips: mid, prev: prev, cur: cur)) }
        }
        if dump != nil, k - range.lowerBound <= shown { for name in ["fast", "fast ahead", "standard"] { strips[name, default: []].append(real) } }
        add("real (control)", off: 0, rms: wrong(luma(real), end.dx, end.dy))
        pos = (Double(at.0) + end.dx, Double(at.1) + end.dy)
        older = prev; prev = cur
    }
    print("\(range.count - 1) pairs. off: px from its path (mean, p95, max). wrong: rms luma difference to the thing as it should be there (mean, p95, max)")
    for name in order {
        let o = tallies[name]!.off.sorted(), r = tallies[name]!.rms.sorted()
        guard !o.isEmpty else { continue }
        print(name.padding(toLength: 16, withPad: " ", startingAt: 0) + String(format: "off %5.2f %5.2f %5.2f   wrong %5.1f %5.1f %5.1f   (%d pictures)",
              o.reduce(0, +) / Double(o.count), o[min(o.count - 1, o.count * 95 / 100)], o.last!, r.reduce(0, +) / Double(r.count), r[min(r.count - 1, r.count * 95 / 100)], r.last!, o.count))
    }
    if let dump {
        try? FileManager.default.createDirectory(atPath: dump, withIntermediateDirectories: true)
        let pad = 24, crop = [max(0, box[0] - pad), max(0, box[1] - pad), bw + 2 * pad, bh + 2 * pad]
        for (name, pictures) in strips { writeCrop(pictures, crop, to: dump + "/track_" + name.replacingOccurrences(of: " ", with: "_") + ".png") }
    }
    return true
}

/// `fg60 tracklive <output.mov> <source.rec> --from i --box x,y,w,h`: the same as `track`, on what fg60 really
/// showed (recorded with `--record-output` and `--record` in one run): the thing followed through the real frames
/// from frame i on, and every output picture checked against where it should be at the moment it shows
/// (between two real frames: that far between their positions, also for pictures predicted ahead).
func trackLive(output path: String, source: String, from: Int, box: [Int], dump dumpDir: String? = nil) -> Bool {
    if let dumpDir { try? FileManager.default.createDirectory(atPath: dumpDir, withIntermediateDirectories: true) }
    guard let file = FileHandle(forReadingAtPath: source), let logText = try? String(contentsOfFile: path + ".txt", encoding: .utf8) else {
        print("needs \(path), \(path).txt and \(source)"); return false
    }
    let frames = Recording.count(file)
    var index: [Int64: Int] = [:]
    for i in 0..<frames {
        file.seek(toFileOffset: UInt64(i * Recording.frameBytes))
        index[Int64((file.readData(ofLength: 8).withUnsafeBytes { $0.loadUnaligned(as: Double.self) } * 1e6).rounded())] = i
    }
    func luma(_ b: CVPixelBuffer) -> [UInt8] {
        CVPixelBufferLockBaseAddress(b, .readOnly); defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let row = CVPixelBufferGetBytesPerRowOfPlane(b, 0), base = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
        var out = [UInt8](repeating: 0, count: frameW * frameH)
        for y in 0..<frameH { for x in 0..<frameW { out[y * frameW + x] = base[y * row + x] } }
        return out
    }
    let (bw, bh) = (box[2], box[3])
    let cut = { (l: [UInt8], at: (Int, Int)) in zcut(l, at, bw, bh) }
    let find = { (t: [Float], at: (Int, Int), guess: (Double, Double), radius: Int, l: [UInt8]) in zfind(t, at: at, guess: guess, radius: radius, bw: bw, bh: bh, in: l) }
    // The thing through the real frames, forward and back from `from`; per frame its template, cut where it is.
    var pos: [Int: (Double, Double)] = [from: (Double(box[0]), Double(box[1]))], templates: [Int: ([Float], (Int, Int))] = [:]
    let l0 = luma(Recording.read(from, from: file).frame)
    templates[from] = (cut(l0, (box[0], box[1])), (box[0], box[1]))
    var span = (from, from)
    for dir in [1, -1] {
        var k = from + dir, v = (0.0, 0.0)
        while k >= 0, k < frames {
            let (tp, at) = templates[k - dir]!
            let l = luma(Recording.read(k, from: file).frame)
            let f = find(tp, at, v, 24, l)
            guard f.ncc > 0.7 else { print("lost it at frame \(k) (correlation \(String(format: "%.2f", f.ncc)))"); break }
            let p = (Double(at.0) + f.dx, Double(at.1) + f.dy), ai = (Int(p.0.rounded()), Int(p.1.rounded()))
            guard ai.0 > 0, ai.1 > 0, ai.0 + bw < frameW, ai.1 + bh < frameH else { break }
            v = (p.0 - pos[k - dir]!.0, p.1 - pos[k - dir]!.1)
            pos[k] = p; templates[k] = (cut(l, ai), ai)
            span = (min(span.0, k), max(span.1, k)); k += dir
        }
    }
    print("followed through real frames \(span.0)-\(span.1); box at " + stride(from: span.0, through: span.1, by: 10).map { "\($0): \(Int(pos[$0]!.0)),\(Int(pos[$0]!.1))" }.joined(separator: "  "))
    // Every output picture whose moment falls inside that stretch.
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { print("cannot read \(path)"); return false }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: pixelFormat, kCVPixelBufferWidthKey as String: frameW, kCVPixelBufferHeightKey as String: frameH,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey as String: true])
    reader.add(output); reader.startReading()
    var found: [(kind: String, dx: Double, dy: Double, seq: Int)] = []
    var seq = 0
    for line in logText.split(separator: "\n") {
        guard let sample = output.copyNextSampleBuffer(), let buffer = CMSampleBufferGetImageBuffer(sample) else { break }
        seq += 1
        let f = line.split(separator: " ").map { Double($0) ?? .nan }
        guard f.count == 5 else { continue }
        let t = f[1].isNaN ? -1 : f[1]
        // Standard mode logs (t, 0, cur arrival, 0): real frame t = -1, midpoint 0.5 before cur.
        guard let ic = index[Int64((f[3] * 1e6).rounded())] else { continue }
        let ip = f[2] > 0 ? index[Int64((f[2] * 1e6).rounded())] ?? ic - 1 : ic - 1
        let m = t < 0 ? Double(ic) : Double(ip) + t * Double(ic - ip)
        let i0 = Int(m.rounded(.down)), fr = m - Double(i0)
        guard let p0 = pos[i0], let p1 = fr > 0.001 ? pos[i0 + 1] : p0, let (tp, at) = templates[i0] else { continue }
        // The template sits at `at` in frame i0 (cut on whole pixels): at the moment m it should have moved by what the thing moved since i0.
        let want = (fr * (p1.0 - p0.0), fr * (p1.1 - p0.1))
        let l = luma(buffer)
        let got = find(tp, at, want, 14, l)
        let kind = t < 0 || abs(t - t.rounded()) < 0.001 ? "real" : t > 1 ? "ahead" : "between"
        found.append((kind, got.dx - want.0, got.dy - want.1, seq))
        if let dumpDir, hypot(got.dx - want.0, got.dy - want.1) > 1.5 {
            let pad = 40, c = [max(0, at.0 - pad), max(0, at.1 - pad), bw + 2 * pad, bh + 2 * pad]
            func gray(_ l: [UInt8]) -> [UInt8] { var o = [UInt8](repeating: 255, count: frameW * frameH * 4); for i in stride(from: 0, to: frameW * frameH, by: 1) where (i % frameW) >= c[0] && (i % frameW) < c[0] + c[2] && i / frameW >= c[1] && i / frameW < c[1] + c[3] { o[4 * i] = l[i]; o[4 * i + 1] = l[i]; o[4 * i + 2] = l[i] }; return o }
            let a = luma(Recording.read(i0, from: file).frame), b = i0 + 1 < frames ? luma(Recording.read(i0 + 1, from: file).frame) : a
            writeCrop([gray(a), gray(l), gray(b)], c, to: dumpDir + String(format: "/off_%04d_%@_t%.2f_%.1fpx.png", seq, kind, t, hypot(got.dx - want.0, got.dy - want.1)))
        }
    }
    // The recording itself is a fraction of a pixel off the source (resampled on the way): what real frames show, taken off everything.
    let reals = found.filter { $0.kind == "real" }, bias = reals.isEmpty ? (0.0, 0.0) : (reals.map(\.dx).reduce(0, +) / Double(reals.count), reals.map(\.dy).reduce(0, +) / Double(reals.count))
    print(String(format: "recording offset (taken off): %.2f, %.2f px", bias.0, bias.1))
    var offs: [String: [Double]] = [:], jumps: [Double] = []
    for (k, e) in found.enumerated() {
        let off = hypot(e.dx - bias.0, e.dy - bias.1)
        offs[e.kind, default: []].append(off); offs["all", default: []].append(off)
        if k > 0, found[k - 1].seq == e.seq - 1 { jumps.append(hypot(e.dx - found[k - 1].dx, e.dy - found[k - 1].dy)) }
    }
    print("how far the thing is from its path, in px (mean, 95th percentile, max)")
    for kind in ["all", "between", "ahead", "real"] {
        guard let o = offs[kind]?.sorted(), !o.isEmpty else { continue }
        print(kind.padding(toLength: 9, withPad: " ", startingAt: 0) + String(format: "off %5.2f  p95 %5.2f  max %5.2f   (%d pictures)", o.reduce(0, +) / Double(o.count), o[o.count * 95 / 100], o.last!, o.count))
    }
    let j = jumps.sorted()
    if !j.isEmpty { print(String(format: "change from picture to picture: mean %.2f  p95 %.2f  max %.2f px", j.reduce(0, +) / Double(j.count), j[j.count * 95 / 100], j.last!)) }
    return true
}

/// A box of luma cut out at `at`, made zero mean and unit spread (light changing over the thing does not move it).
func zcut(_ l: [UInt8], _ at: (Int, Int), _ bw: Int, _ bh: Int) -> [Float] {
    var t = [Float](repeating: 0, count: bw * bh)
    for y in 0..<bh { for x in 0..<bw { t[y * bw + x] = Float(l[(at.1 + y) * frameW + at.0 + x]) } }
    let n = Float(bw * bh), m = t.reduce(0, +) / n, sd = sqrt(max(t.reduce(0) { $0 + ($1 - m) * ($1 - m) } / n, 1e-6))
    return t.map { ($0 - m) / sd }
}
/// Where `template` (from `zcut` at integer `at`) correlates best in `l`, searched `radius` around `at + guess`:
/// offset from `at`, sub-pixel (parabola through the neighbours), and the correlation.
func zfind(_ template: [Float], at: (Int, Int), guess: (Double, Double), radius: Int, bw: Int, bh: Int, in l: [UInt8]) -> (dx: Double, dy: Double, ncc: Double) {
    let gx = Int(guess.0.rounded()), gy = Int(guess.1.rounded()), side = 2 * radius + 1, n = Float(bw * bh)
    var cost = [Double](repeating: .infinity, count: side * side)
    cost.withUnsafeMutableBufferPointer { cost in l.withUnsafeBufferPointer { l in template.withUnsafeBufferPointer { tp in
        DispatchQueue.concurrentPerform(iterations: side) { j in
            for i in 0..<side {
                let x0 = at.0 + gx + i - radius, y0 = at.1 + gy + j - radius
                guard x0 >= 0, y0 >= 0, x0 + bw < frameW, y0 + bh < frameH else { continue }
                var s: Float = 0, q: Float = 0, c: Float = 0
                for y in 0..<bh { let r = (y0 + y) * frameW + x0; for x in 0..<bw { let v = Float(l[r + x]); s += v; q += v * v; c += v * tp[y * bw + x] } }
                let sd = sqrt(max(q / n - (s / n) * (s / n), 1e-6))
                cost[j * side + i] = 1 - Double(c / n / sd)  // the template has zero mean, so the window's mean drops out
            }
        }
    } } }
    var best = 0
    for k in 0..<cost.count where cost[k] < cost[best] { best = k }
    func sub(_ m: Double, _ c: Double, _ p: Double) -> Double { let den = m - 2 * c + p; return den > 0 ? max(-0.5, min(0.5, 0.5 * (m - p) / den)) : 0 }
    let i = best % side, j = best / side, c = cost[best]
    let sx = i > 0 && i < side - 1 ? sub(cost[best - 1], c, cost[best + 1]) : 0
    let sy = j > 0 && j < side - 1 ? sub(cost[best - side], c, cost[best + side]) : 0
    return (Double(gx + i - radius) + sx, Double(gy + j - radius) + sy, 1 - c)
}
