import AVFoundation
import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// `fg60 inspect <output.mov> <source.rec>`: finds artifacts in what fg60 really showed, without knowing
/// the true picture. Recorded with `--record-output` and `--record` in the same run (live, or `fg60 replay`).
///
/// fg60 makes every picture from pixels of its two source frames, moved. So every block of a generated
/// picture must be found somewhere in one of the two, in one piece. Checked twice: on the 16 px grid of
/// the motion estimation ("broken": melted or torn inside a block), and on the grid moved by half a block
/// ("seams": two neighbouring pieces moved apart or into each other, a hard edge where none belongs, a
/// silhouette cut into squares, background dragged along with what passes in front of it).
///
/// **Judder** is the kind no single picture shows, measured on each picture from the motion to the one
/// before and the one after it: a block that moves and then comes back to where it was ("turn back": a
/// prediction that overshot, pulled back by the next real frame), or that moves on at less than half or
/// more than twice the speed of the step before ("uneven": standing, then jumping).
///
/// The same checks on the real frames (each against the frames before and after it) give what they find
/// where nothing is wrong: things turning, changing light, legs swinging. Only what fg60's output shows
/// beyond that counts.
func inspect(output path: String, source: String, dump: String?, each: Bool, show: ClosedRange<Int>? = nil) -> Bool {
    guard let file = FileHandle(forReadingAtPath: source), let logText = try? String(contentsOfFile: path + ".txt", encoding: .utf8) else {
        print("needs \(path), \(path).txt and \(source)"); return false
    }
    guard let estimator = try? MotionEstimator(checked: false) else { print("motion estimation not available"); return false }
    let frames = Recording.count(file)
    // Source frames by arrival time.
    var index: [Int64: Int] = [:], arrivals: [Double] = []
    for i in 0..<frames {
        file.seek(toFileOffset: UInt64(i * Recording.frameBytes))
        let arrival = file.readData(ofLength: 8).withUnsafeBytes { $0.loadUnaligned(as: Double.self) }
        index[Int64((arrival * 1e6).rounded())] = i; arrivals.append(arrival)
    }
    func frame(_ i: Int) -> (Int, CVPixelBuffer)? { i >= 0 && i < frames ? (i, Recording.read(i, from: file).frame) : nil }
    func frame(at arrival: Double) -> (Int, CVPixelBuffer)? { index[Int64((arrival * 1e6).rounded())].flatMap { frame($0) } }
    struct Entry { let time, t, prev, cur: Double; let early: Bool }
    let entries = logText.split(separator: "\n").compactMap { line -> Entry? in
        let f = line.split(separator: " ").map { Double($0) ?? .nan }
        return f.count == 5 ? Entry(time: f[0], t: f[1], prev: f[2], cur: f[3], early: f[4] == 1) : nil
    }
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else { print("cannot read \(path)"); return false }
    let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
        kCVPixelBufferPixelFormatTypeKey as String: pixelFormat, kCVPixelBufferWidthKey as String: frameW, kCVPixelBufferHeightKey as String: frameH,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey as String: true])
    reader.add(output); reader.startReading()

    let level: Float = 12  // mean difference (0-255) per block above which it is not the same picture
    struct Look { let broken, seams: [Bool]; let field: MotionField }
    /// Per block of `picture`: whether it is not found in `source` in one piece, and where the motion estimation points.
    func look(_ picture: CVPixelBuffer, in source: CVPixelBuffer) -> Look? {
        guard let field = estimator.estimate(prev: source, cur: picture) else { return nil }
        return Look(broken: estimator.residuals(field, prev: source, cur: picture).map { $0 >= level },
                    seams: estimator.residuals(field, prev: source, cur: picture, shift: 8).map { $0 >= level }, field: field)
    }
    /// Blocks found in neither of two looks, as % of the picture.
    func missing(_ x: Look, _ y: Look) -> (broken: Double, seams: Double, flags: [Bool], seamFlags: [Bool]) {
        let b = zip(x.broken, y.broken).map { $0 && $1 }, s = zip(x.seams, y.seams).map { $0 && $1 }
        return (pct(b), pct(s), b, s)
    }
    func pct(_ a: [Bool]) -> Double { 100 * Double(a.filter { $0 }.count) / Double(a.count) }

    var generated: [(broken: Double, seams: Double)] = [], real: [(broken: Double, seams: Double)] = [], early: [Double] = []
    var outBack = Turns(), realBack = Turns()
    var worst: (share: Double, frame: Int, picture: CVPixelBuffer, flags: [Bool], seams: [Bool])?
    var realDone = Set<Int>()
    var last: (picture: CVPixelBuffer, time: Double, back: MotionField?, seconds: Double)?
    var k = -1
    /// One output picture; false: stop.
    func step(_ sample: CMSampleBuffer) -> Bool {
        guard let picture = sample.imageBuffer else { return true }
        k += 1
        guard k < entries.count else { return false }
        let e = entries[k]
        // Judder: the picture before this one, between the one before it and this one.
        var back: MotionField?
        if let l = last {
            if let lb = l.back, let fwd = estimator.estimate(prev: picture, cur: l.picture) {
                outBack.add(judder(back: lb, forward: fwd, before: l.seconds, after: e.time - l.time), seconds: e.time - l.time)
            }
            back = estimator.estimate(prev: l.picture, cur: picture)
        }
        last = (picture, e.time, back, e.time - (last?.time ?? e.time))
        guard e.t >= 0, e.t.isFinite, let (ib, b) = frame(at: e.cur), let (ia, a) = frame(at: e.prev) ?? frame(ib - 1) else { return true }
        if let show, show.contains(k), let dump {
            try? FileManager.default.createDirectory(atPath: dump, withIntermediateDirectories: true)
            let none = [Bool](repeating: false, count: (frameW / 16) * (frameH / 16))
            writeMarked(picture, flags: none, seams: none, sources: [a, b], to: dump + String(format: "/%04d_t%.2f%@.png", k, e.t, e.early ? "_prevmotion" : ""))
        }
        if let show, k > show.upperBound { return false }
        // Control: the real frame b against the frames before and after it, once per source frame.
        if ia == ib - 1, !realDone.contains(ib), let (_, next) = frame(ib + 1) {
            realDone.insert(ib)
            if let fa = look(b, in: a), let fc = look(b, in: next) {
                let m = missing(fa, fc); real.append((m.broken, m.seams))
                // The game's frames come at a steady rate; their arrival does not: the mean of both intervals for both.
                let span = (arrivals[ib + 1] - arrivals[ia]) / 2
                realBack.add(judder(back: fa.field, forward: fc.field, before: span, after: span), seconds: span)
            }
        }
        guard let fa = look(picture, in: a), let fb = look(picture, in: b) else { return true }
        let m = missing(fa, fb)
        generated.append((m.broken, m.seams))
        if e.early { early.append(m.broken + m.seams) }
        if each { print(String(format: "  %4d  t %5.2f%@  broken %5.2f %%  seams %5.2f %%", k, e.t, e.early ? " (previous motion)" : "", m.broken, m.seams)) }
        if m.broken + m.seams > (worst?.share ?? -1) { worst = (m.broken + m.seams, k, picture, m.flags, m.seamFlags) }
        return true
    }
    // Each picture in its own autorelease pool: without, every source frame read (5.5 MB) and every decoded
    // picture stayed in memory until the end, and a few runs at once filled 18 GB.
    while let sample = output.copyNextSampleBuffer(), autoreleasepool(invoking: { step(sample) }) {}
    func mean(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "%.2f", v.reduce(0, +) / Double(v.count)) }
    func p95(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "%.2f", v.sorted()[v.count * 95 / 100]) }
    print("\(k + 1) output pictures, \(generated.count) generated, \(real.count) real frames as control")
    print("% of the picture not found in either source frame, mean (95th percentile):")
    print("  broken  generated \(mean(generated.map(\.broken))) (\(p95(generated.map(\.broken))))   real frames \(mean(real.map(\.broken))) (\(p95(real.map(\.broken))))")
    print("  seams   generated \(mean(generated.map(\.seams))) (\(p95(generated.map(\.seams))))   real frames \(mean(real.map(\.seams))) (\(p95(real.map(\.seams))))")
    if !early.isEmpty { print("  generated with the previous pair's motion (\(early.count) pictures): broken + seams \(mean(early))") }
    print("judder per moving block and second (and % of moving blocks per picture):")
    print("  output       \(outBack)")
    print("  real frames  \(realBack)")
    if let dump, let worst {
        try? FileManager.default.createDirectory(atPath: dump, withIntermediateDirectories: true)
        let e = entries[worst.frame]
        let b = frame(at: e.cur), a = frame(at: e.prev) ?? b.flatMap { frame($0.0 - 1) }
        writeMarked(worst.picture, flags: worst.flags, seams: worst.seams, sources: [a?.1, b?.1].compactMap { $0 }, to: dump + "/worst_\(worst.frame).png")
        print(String(format: "worst picture %d (%.2f %%, t %.2f) in %@", worst.frame, worst.share, e.t, dump))
    }
    return true
}

/// Judder counted over many pictures: the share of moving blocks per picture, times pictures per
/// second, so 90 output pictures and 30 real frames a second compare.
private struct Turns: CustomStringConvertible {
    var moving = 0, reversed = 0, uneven = 0, steps = 0, seconds = 0.0
    mutating func add(_ r: (moving: Int, reversed: Int, uneven: Int), seconds s: Double) {
        guard r.moving > 0 else { return }
        moving += r.moving; reversed += r.reversed; uneven += r.uneven; steps += 1; seconds += s
    }
    var description: String {
        guard moving > 0 else { return "-" }
        let perPicture = { (n: Int) in Double(n) / Double(self.moving) }, rate = Double(steps) / seconds
        return String(format: "turn back %.2f (%.1f %%), uneven %.2f (%.1f %%), %.0f pictures a second",
                      perPicture(reversed) * rate, 100 * perPicture(reversed), perPicture(uneven) * rate, 100 * perPicture(uneven), rate)
    }
}

/// Per block of a picture, `back`: where it was in the picture before, `before` seconds earlier; `forward`:
/// where it is in the one after. Moving: faster than 150 px/s on either step. Turning back: on both, and
/// the next step points back where it came from. Uneven: one step over 300 px/s and more than twice as
/// fast as the other (a stand, a jump; below 300 px/s a pixel of noise in the motion estimation does that).
private func judder(back: MotionField, forward: MotionField, before: Double, after: Double) -> (moving: Int, reversed: Int, uneven: Int) {
    let minBack = Float(max(1.5, 150 * before)), minForward = Float(max(1.5, 150 * after))
    var moving = 0, reversed = 0, uneven = 0
    for i in 0..<back.width * back.height {
        let bx = Float(back.vectors[4 * i]), by = Float(back.vectors[4 * i + 1])
        let fx = Float(forward.vectors[4 * i]), fy = Float(forward.vectors[4 * i + 1])
        let b = hypot(bx, by), f = hypot(fx, fy)
        guard b > minBack || f > minForward else { continue }
        moving += 1
        let sb = b / Float(before), sf = f / Float(after)
        if b > minBack, f > minForward, bx * fx + by * fy > 0.5 * b * f { reversed += 1 }  // came from there, goes back there
        else if max(sb, sf) > 300, max(sb, sf) > 2 * min(sb, sf) { uneven += 1 }
    }
    return (moving, reversed, uneven)
}

/// picture | sources... | picture with flagged blocks in red (seam blocks: half a block further), half size, as PNG.
private func writeMarked(_ picture: CVPixelBuffer, flags: [Bool], seams: [Bool], sources: [CVPixelBuffer], to path: String) {
    let all = [picture] + sources + [picture]
    let w = frameW / 2, h = frameH / 2, bw = frameW / 16, bh = frameH / 16
    var out = [UInt8](repeating: 0, count: all.count * w * h * 4)
    for (n, pb) in all.enumerated() {
        CVPixelBufferLockBaseAddress(pb, .readOnly)
        let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), yr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
        for y in 0..<h { for x in 0..<w {
            let v = yp[(2 * y) * yr + 2 * x], o = (y * all.count * w + n * w + x) * 4
            let sx = (2 * x - 8) / 16, sy = (2 * y - 8) / 16
            let seam = 2 * x >= 8 && 2 * y >= 8 && sx < bw && sy < bh && seams[sy * bw + sx]
            let flagged = n == all.count - 1 && (flags[(2 * y / 16) * bw + 2 * x / 16] || seam)
            out[o] = flagged ? UInt8(Int(v) / 2 + 127) : v; out[o + 1] = flagged ? v / 2 : v; out[o + 2] = flagged ? v / 2 : v; out[o + 3] = 255
        } }
        CVPixelBufferUnlockBaseAddress(pb, .readOnly)
    }
    let context = CGContext(data: &out, width: all.count * w, height: h, bitsPerComponent: 8, bytesPerRow: all.count * w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, context.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
}
