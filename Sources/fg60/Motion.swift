import CoreVideo
import Foundation
import VideoToolbox

let frameW = 2560, frameH = 1440  // the pipeline's working size: source frames are never scaled down
let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange  // '420v'

func makePool(width: Int, height: Int) -> CVPixelBufferPool {
    let attrs: [String: Any] = [
        kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
        kCVPixelBufferWidthKey as String: width,
        kCVPixelBufferHeightKey as String: height,
        kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
        kCVPixelBufferMetalCompatibilityKey as String: true,
    ]
    var pool: CVPixelBufferPool?
    CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
    return pool!
}

func newBuffer(_ pool: CVPixelBufferPool) -> CVPixelBuffer {
    var pb: CVPixelBuffer?
    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pb)
    return pb!
}

/// Motion between two frames on a grid of 16x16 pixel blocks: for each block of the newer frame,
/// the offset in pixels to where its content was in the older one, and how far that is to be trusted
/// (0...1). Four values per block: x, y, trust, unused.
struct MotionField {
    let width: Int, height: Int
    var vectors: [Float16]
    var reverse: [Float16] = []  // the other way: for each block of the older frame, the offset to its content in the newer one (x, y)
    var doubt = false            // too much of the moving picture unknown (`maxUnknown`): nothing is moved for this pair
}

/// Block motion from VideoToolbox's motion estimation.
///
/// This replaced Apple's frame interpolation model as the engine. That model produces finished
/// frames and its cost grows with the frame size and with every extra in-between position: thirds
/// of a 1440p frame took 84 ms, with 33 ms available. Motion is estimated once per source frame
/// (measured on an M3 Pro: 3-4 ms for 2560x1440, exact to 2 pixels, tested up to 96 pixels of
/// movement), and the renderer then makes a frame for any moment between or beyond the two
/// source frames at full size in a fraction of a millisecond.
final class MotionEstimator {
    private let session: __VTMotionEstimationSession, reverse: __VTMotionEstimationSession
    private let checked: Bool

    /// `checked` false: VideoToolbox's vectors as they are, nothing checked or filtered (`fg60 inspect`).
    init(checked: Bool = true) throws {
        self.checked = checked
        func make(multiPass: Bool) throws -> __VTMotionEstimationSession {
            var out: __VTMotionEstimationSession?
            // Multi-pass search: measured 100 % consistent vectors on a uniform pan against 74 % single-pass, for 0.8 ms more.
            let options = [kVTMotionEstimationSessionCreationOption_UseMultiPassSearch: multiPass] as CFDictionary
            guard __VTMotionEstimationSessionCreate(nil, options, UInt32(frameW), UInt32(frameH), &out) == noErr, let out else {
                throw NSError(domain: "fg60", code: 1, userInfo: [NSLocalizedDescriptionKey: "Motion estimation is not available on this Mac."])
            }
            return out
        }
        session = try make(multiPass: true); reverse = try make(multiPass: false)  // only checks: single pass is enough, and leaves the hardware sooner
        if checked { _ = appleFlow }  // its model loads now, not on the first frame
    }

    deinit { __VTMotionEstimationSessionInvalidate(session); __VTMotionEstimationSessionInvalidate(reverse) }

    /// Apple's optical flow on a 1280x720 copy instead of the block search (FG_FLOW=0: the block search). On the car's
    /// zigzag logo the block search matched a whole tooth off (period aliasing: 5 px off in 1 picture in 20, the logo
    /// torn); the flow stays within 0.16 px there (`fg60 track`, 19 in 20 pictures). 2560x1440 gave wrong vectors, 1024x576
    /// lost the logo. 960x540 instead of 1280x720: 12.5 instead of 18 ms, field ready 23 instead of 34 ms after arrival, logo
    /// the same, whole picture torn 16.8 instead of 15.7 %. ponytail: env knob while testing
    static let flowWidth = Int(ProcessInfo.processInfo.environment["FG_FLOW"] ?? "") ?? 960
    private lazy var appleFlow: AppleFlow? = Self.flowWidth > 0 ? try? AppleFlow(quality: ProcessInfo.processInfo.environment["FG_FLOWQ"] == "1", width: Self.flowWidth, height: Self.flowWidth * frameH / frameW) : nil
    private static let flowTrust = ProcessInfo.processInfo.environment["FG_FLOWTRUST"] != "0"
    static let edgeTrust = ProcessInfo.processInfo.environment["FG_EDGET"] == "1"  // ponytail: env knob while testing (agent rand)

    /// Apple's flow for one pair, in px of the full frame: backward (b to a, our convention) and forward, 2 values a cell.
    private struct Flow { let w: Int, h: Int, bwd: [Float], fwd: [Float]; let cur: CVPixelBuffer, print: UInt64 }
    private func rawFlow(_ flow: AppleFlow, prev: CVPixelBuffer, cur: CVPixelBuffer) -> Flow? {
        autoreleasepool {  // its Core Image and VideoToolbox objects: 7 MB a frame otherwise, never freed off the main thread
            guard let (fwd, bwd) = flow.flow(prev: prev, cur: cur) else { return nil }
            let w = CVPixelBufferGetWidth(bwd), h = CVPixelBufferGetHeight(bwd), scale = Float(frameW) / Float(w)
            func read(_ pb: CVPixelBuffer) -> [Float] {
                CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
                let row = CVPixelBufferGetBytesPerRow(pb), base = CVPixelBufferGetBaseAddress(pb)!
                var out = [Float](repeating: 0, count: w * h * 2)
                for y in 0..<h { let p = (base + y * row).assumingMemoryBound(to: Float16.self); for i in 0..<(2 * w) { out[y * 2 * w + i] = Float(p[i]) * scale } }
                return out
            }
            return Flow(w: w, h: h, bwd: read(bwd), fwd: read(fwd), cur: cur, print: fingerprint(cur))
        }
    }
    /// Apple's flow as a field (backward = our field, forward = `reverse`), checked like the block search's.
    private func field(_ f: Flow, prev: CVPixelBuffer, cur: CVPixelBuffer, bwd: [Float]? = nil, fwd: [Float]? = nil) -> MotionField {
        let b = bwd ?? f.bwd, w = f.w, h = f.h
        var field = MotionField(width: w, height: h, vectors: [Float16](repeating: 1, count: w * h * 4))
        for i in 0..<(w * h) { field.vectors[4 * i] = Float16(b[2 * i]); field.vectors[4 * i + 1] = Float16(b[2 * i + 1]) }
        let r = (fwd ?? f.fwd).map { Float16($0) }
        if Self.flowTrust { trust(&field, back: r, prev: prev, cur: cur, slack: bwd == nil ? 0 : 4) }
        field.reverse = r
        return field
    }
    /// The pair before's flow carried one frame on (constant motion): content at a place p of the new frame came from
    /// p + v in the frame before, and v is what the pair before measured for that content there (fixed point, 3 rounds).
    private func carried(_ f: Flow) -> (bwd: [Float], fwd: [Float]) {
        let w = f.w, h = f.h, cell = Float(frameW) / Float(w)
        func at(_ a: [Float], _ x: Float, _ y: Float) -> (Float, Float) {
            let i = min(max(Int((y / cell).rounded(.down)), 0), h - 1) * w + min(max(Int((x / cell).rounded(.down)), 0), w - 1)
            return (a[2 * i], a[2 * i + 1])
        }
        var bwd = [Float](repeating: 0, count: w * h * 2), fwd = bwd
        for cy in 0..<h { for cx in 0..<w {
            let px = (Float(cx) + 0.5) * cell, py = (Float(cy) + 0.5) * cell
            var v = at(f.bwd, px, py)
            for _ in 0..<2 { v = at(f.bwd, px + v.0, py + v.1) }
            let i = cy * w + cx
            bwd[2 * i] = v.0; bwd[2 * i + 1] = v.1
            // A place of the older frame moves on as its content did in the pair before (where it came from there).
            let back = at(f.bwd, px, py), on = at(f.fwd, px + back.0, py + back.1)
            fwd[2 * i] = on.0; fwd[2 * i + 1] = on.1
        }}
        return (bwd, fwd)
    }

    /// FG_TPRIOR=1: the field for a new frame starts from the pair before's flow carried on, so the chain can run at once;
    /// Apple's flow for the new pair runs meanwhile on its own queue, for the next frame. ponytail: env knob while testing
    static let temporal = ProcessInfo.processInfo.environment["FG_TPRIOR"] == "1"
    private let flowQueue = DispatchQueue(label: "fg60.flow", qos: .userInteractive)
    private var lastFlow: Flow?  // touched on flowQueue only

    /// `before`: the frame before `prev` at the same spacing, for tools that do not estimate pairs in order.
    func estimate(prev: CVPixelBuffer, cur: CVPixelBuffer, before: CVPixelBuffer?) -> MotionField? {
        guard checked, let appleFlow else { return estimate(prev: prev, cur: cur) }
        guard Self.temporal else { return flowQueue.sync { rawFlow(appleFlow, prev: prev, cur: cur) }.map { field($0, prev: prev, cur: cur) } }
        var prior: Flow?
        flowQueue.sync {  // waits for the pair before's flow if it is still running
            if let l = lastFlow, l.cur === prev || l.print == fingerprint(prev) { prior = l }
            else if let before { prior = rawFlow(appleFlow, prev: before, cur: prev) }
        }
        flowQueue.async { [self] in lastFlow = rawFlow(appleFlow, prev: prev, cur: cur) }
        guard let prior else { return flowQueue.sync { lastFlow }.map { field($0, prev: prev, cur: cur) } }  // first pair: its own flow
        let c = carried(prior)
        return field(prior, prev: prev, cur: cur, bwd: c.bwd, fwd: c.fwd)
    }

    /// Blocks for the estimation. Nil on failure.
    func estimate(prev: CVPixelBuffer, cur: CVPixelBuffer) -> MotionField? {
        if checked, appleFlow != nil { return estimate(prev: prev, cur: cur, before: nil) }
        if !checked {
            guard let v = vectors(session, from: prev, to: cur, median: false) else { return nil }
            var field = MotionField(width: v.w, height: v.h, vectors: [Float16](repeating: 1, count: v.w * v.h * 4))
            for i in 0..<(v.w * v.h) { field.vectors[4 * i] = v.v[2 * i]; field.vectors[4 * i + 1] = v.v[2 * i + 1] }
            return field
        }
        // The same search the other way round, at the same time: where the two do not lead back to
        // each other, the vector is not to be trusted.
        var back: (w: Int, h: Int, v: [Float16])?
        let group = DispatchGroup()
        DispatchQueue.global(qos: .userInteractive).async(group: group) { back = self.vectors(self.reverse, from: cur, to: prev) }
        let forward = vectors(session, from: prev, to: cur)
        group.wait()
        guard let forward, let back else { return nil }
        var field = MotionField(width: forward.w, height: forward.h, vectors: [Float16](repeating: 0, count: forward.w * forward.h * 4))
        for i in 0..<(forward.w * forward.h) { field.vectors[4 * i] = forward.v[2 * i]; field.vectors[4 * i + 1] = forward.v[2 * i + 1] }
        trust(&field, back: back.v, prev: prev, cur: cur)
        field.reverse = back.v
        return field
    }

    /// For each block of `to`, the offset to where its content is in `from`, median-filtered.
    private func vectors(_ session: __VTMotionEstimationSession, from prev: CVPixelBuffer, to cur: CVPixelBuffer, median: Bool = true) -> (w: Int, h: Int, v: [Float16])? {
        var result: CVPixelBuffer?
        let done = DispatchSemaphore(value: 0)
        let status = __VTMotionEstimationSessionEstimateMotionVectors(session, prev, cur, [], nil) { _, _, _, vectors in
            result = vectors
            done.signal()
        }
        guard status == noErr else { return nil }
        done.wait()
        guard let buffer = result, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_TwoComponent16Half else { return nil }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer), rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!
        var raw = [Float16](repeating: 0, count: w * h * 2)
        raw.withUnsafeMutableBytes { dst in
            for y in 0..<h { memcpy(dst.baseAddress! + y * w * 4, base + y * rowBytes, w * 4) }
        }
        guard median else { return (w, h, raw) }
        // 3x3 median per component: a block that matched something unrelated (flat or repeating texture)
        // would otherwise punch a hole into the picture.
        var out = raw
        raw.withUnsafeBufferPointer { src in
            out.withUnsafeMutableBufferPointer { dst in
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    var v = (Float16(0), Float16(0), Float16(0), Float16(0), Float16(0), Float16(0), Float16(0), Float16(0), Float16(0))
                    let y0 = max(y - 1, 0) * w, y1 = y * w, y2 = min(y + 1, h - 1) * w
                    for x in 0..<w {
                        let x0 = max(x - 1, 0), x2 = min(x + 1, w - 1)
                        for c in 0..<2 {
                            v = (src[(y0 + x0) * 2 + c], src[(y0 + x) * 2 + c], src[(y0 + x2) * 2 + c],
                                 src[(y1 + x0) * 2 + c], src[(y1 + x) * 2 + c], src[(y1 + x2) * 2 + c],
                                 src[(y2 + x0) * 2 + c], src[(y2 + x) * 2 + c], src[(y2 + x2) * 2 + c])
                            // Median of nine by sorting each row of three, then taking the middle of
                            // (largest of the lows, median of the mids, smallest of the highs).
                            func sort3(_ a: Float16, _ b: Float16, _ c: Float16) -> (Float16, Float16, Float16) {
                                let lo = min(a, min(b, c)), hi = max(a, max(b, c))
                                return (lo, a + b + c - lo - hi, hi)
                            }
                            let r0 = sort3(v.0, v.1, v.2), r1 = sort3(v.3, v.4, v.5), r2 = sort3(v.6, v.7, v.8)
                            let low = max(r0.0, max(r1.0, r2.0)), high = min(r0.2, min(r1.2, r2.2))
                            let mid = sort3(r0.1, r1.1, r2.1).1
                            dst[(y1 + x) * 2 + c] = sort3(low, mid, high).1
                        }
                    }
                }
            }
        }
        return (w, h, out)
    }

    /// Makes the field safe to move pixels along. A vector that is wrong and used anyway melts or
    /// shreds the picture (measured on recorded game frames against the true next frame, `fg60 artifacts`).
    /// - A vector is trusted when the block looks like the place it points to and the search the other
    ///   way round (`back`) leads back to it.
    /// - A block without one tries the vectors of its trusted neighbours and no motion, and takes the
    ///   one that fits, if any does.
    /// - What is left is unknown (uncovered, new, or moving too fast to follow): there the renderer
    ///   shows the nearer real frame instead of a moved one. The third value of each block says whether
    ///   to move it between the two frames (1) or not (0). Moving such a block less instead bent
    ///   everything around it; a cross-fade of the two frames there is a double image.
    /// - Beyond the newer frame (fourth value) every block is predicted, unless nothing is moved at all.
    ///   Leaving blocks alone there stuttered: such a block stands, then jumps to the next frame. So did
    ///   leaving the whole picture alone where most of it moved otherwise a frame earlier (GTA footage:
    ///   1 interval in 10, more uneven steps than the overshoot it saved).
    /// `slack`: the vectors are only a start (the pair before's, carried on) that the GPU refines by a few px: a block
    /// counts as fitting if it fits that far around its vector.
    private func trust(_ field: inout MotionField, back: [Float16], prev: CVPixelBuffer, cur: CVPixelBuffer, slack: Int = 0) {
        CVPixelBufferLockBaseAddress(prev, .readOnly); CVPixelBufferLockBaseAddress(cur, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(prev, .readOnly); CVPixelBufferUnlockBaseAddress(cur, .readOnly) }
        let a = CVPixelBufferGetBaseAddressOfPlane(prev, 0)!.assumingMemoryBound(to: UInt8.self), rowA = CVPixelBufferGetBytesPerRowOfPlane(prev, 0)
        let b = CVPixelBufferGetBaseAddressOfPlane(cur, 0)!.assumingMemoryBound(to: UInt8.self), rowB = CVPixelBufferGetBytesPerRowOfPlane(cur, 0)
        // Cells of Apple's flow are 10.67 px (2560 / 240): integer sizes put the checked block up to 157 px off its cell at the
        // right and bottom, and the last 160 / 90 px were never checked.
        let w = field.width, h = field.height, cx = Double(frameW) / Double(w), cy = Double(frameH) / Double(h), count = w * h
        let sparse = 4  // every 4th pixel and row: 16 samples a block
        let edge = Self.edgeTrust
        /// Mean difference between block (x, y) of the newer frame and the older frame at that offset.
        func residual(_ x: Int, _ y: Int, _ vx: Float, _ vy: Float) -> Float {
            guard slack > 0 else { return residual(x, y, vx, vy, 0, 0) }
            var best = Float.infinity
            for oy in stride(from: -slack, through: slack, by: 2) { for ox in stride(from: -slack, through: slack, by: 2) { best = min(best, residual(x, y, vx, vy, ox, oy)) } }
            return best
        }
        func residual(_ x: Int, _ y: Int, _ vx: Float, _ vy: Float, _ ox: Int, _ oy: Int, inside: Bool = false) -> Float {
            let mx = Int(vx.rounded()) + ox, my = Int(vy.rounded()) + oy
            var sum = 0, n = 0
            let x0 = Int(Double(x) * cx), x1 = min(Int(Double(x + 1) * cx), frameW), y0 = Int(Double(y) * cy), y1 = min(Int(Double(y + 1) * cy), frameH)
            for yb in stride(from: y0 + sparse / 2, to: y1, by: sparse) {
                if inside, yb + my < 0 || yb + my >= frameH { continue }  // EDGET: outside a nothing to compare with
                let ya = min(max(yb + my, 0), frameH - 1)
                for xb in stride(from: x0 + sparse / 2, to: x1, by: sparse) {
                    if inside, xb + mx < 0 || xb + mx >= frameW { continue }
                    let xa = min(max(xb + mx, 0), frameW - 1)
                    sum += abs(Int(a[ya * rowA + xa]) - Int(b[yb * rowB + xb])); n += 1
                }
            }
            if inside, n < 4 { return .infinity }
            return Float(sum) / Float(max(n, 1)) / residualScale
        }
        var vx = (0..<count).map { Float(field.vectors[4 * $0]) }, vy = (0..<count).map { Float(field.vectors[4 * $0 + 1]) }
        var trusted = [Bool](repeating: false, count: count)
        // EDGET: 0 inside; else the side of the frame the block's content came in over (1 left, 2 right, 3 top, 4 bottom): its
        // centre, moved by its vector, lies outside the older frame. Nothing there to check it against (the search the other way
        // round reads a clamped cell, the residual the repeated edge column), so it failed the checks and stood still (0): it takes
        // the vector of the nearest trusted block further in (Samsung US 8,050,325). A block partly outside is judged on its
        // samples inside. Whether the pair is moved at all (the share of unknown blocks) stays as it was.
        var outside = [UInt8](repeating: 0, count: count)
        let ux = vx, uy = vy
        trusted.withUnsafeMutableBufferPointer { trusted in outside.withUnsafeMutableBufferPointer { outside in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                let vx = ux, vy = uy
                for x in 0..<w {
                    let i = y * w + x
                    if edge {
                        let ax = (Double(x) + 0.5) * cx + Double(vx[i]), ay = (Double(y) + 0.5) * cy + Double(vy[i])
                        let side: UInt8 = ax < 0 ? 1 : ax >= Double(frameW) ? 2 : ay < 0 ? 3 : ay >= Double(frameH) ? 4 : 0
                        outside[i] = side
                    }
                    // The block this content came from, in the older frame.
                    let from = min(max(y + Int((vy[i] / Float(cy)).rounded()), 0), h - 1) * w + min(max(x + Int((vx[i] / Float(cx)).rounded()), 0), w - 1)
                    let returned = hypot(vx[i] + Float(back[2 * from]), vy[i] + Float(back[2 * from + 1]))
                    trusted[i] = returned < maxReturn && residual(x, y, vx[i], vy[i]) < maxResidual
                }
            }
        } }
        for _ in 0..<2 {  // two rings of neighbours
            let had = trusted, hx = vx, hy = vy
            vx.withUnsafeMutableBufferPointer { vx in vy.withUnsafeMutableBufferPointer { vy in trusted.withUnsafeMutableBufferPointer { trusted in
                DispatchQueue.concurrentPerform(iterations: h) { y in
                    for x in 0..<w where !had[y * w + x] {
                        var best = (maxResidual, Float(0), Float(0)), found = false
                        let still = residual(x, y, 0, 0)
                        if still < best.0 { best = (still, 0, 0); found = true }
                        for j in max(y - 1, 0)...min(y + 1, h - 1) { for i in max(x - 1, 0)...min(x + 1, w - 1) where had[j * w + i] {
                            let r = residual(x, y, hx[j * w + i], hy[j * w + i])
                            if r < best.0 { best = (r, hx[j * w + i], hy[j * w + i]); found = true }
                        } }
                        if found { vx[y * w + x] = best.1; vy[y * w + x] = best.2; trusted[y * w + x] = true }
                    }
                }
            } } }
        }
        var stays = trusted.map { !$0 }, fx = vx, fy = vy
        var moving = 0, lost = 0
        for i in 0..<count where hypot(fx[i], fy[i]) > 2 || stays[i] { moving += 1; if stays[i] { lost += 1 } }
        if edge {
            // Only for the vectors and their neighbours (`between`): the counts above, whether the pair is moved at all, stay.
            let had = stays
            for i in 0..<count where had[i] {
                let x = i % w, y = i / w
                if outside[i] > 0 {
                    let side = outside[i], (dx, dy) = side == 1 ? (1, 0) : side == 2 ? (-1, 0) : side == 3 ? (0, 1) : (0, -1)
                    var k = 1
                    while true {
                        let xx = x + k * dx, yy = y + k * dy
                        guard xx >= 0, xx < w, yy >= 0, yy < h else { break }
                        let j = yy * w + xx
                        if outside[j] == 0, !had[j] { fx[i] = fx[j]; fy[i] = fy[j]; stays[i] = false; break }
                        k += 1
                    }
                } else {
                    // Partly outside: judged on the samples inside (the search the other way round leads inside, it counts).
                    let bx0 = Double(x) * cx + Double(ux[i]), bx1 = Double(x + 1) * cx + Double(ux[i]), by0 = Double(y) * cy + Double(uy[i]), by1 = Double(y + 1) * cy + Double(uy[i])
                    guard bx0 < 0 || by0 < 0 || bx1 > Double(frameW) || by1 > Double(frameH) else { continue }
                    let from = min(max(y + Int((uy[i] / Float(cy)).rounded()), 0), h - 1) * w + min(max(x + Int((ux[i] / Float(cx)).rounded()), 0), w - 1)
                    if hypot(ux[i] + Float(back[2 * from]), uy[i] + Float(back[2 * from + 1])) < maxReturn, residual(x, y, ux[i], uy[i], 0, 0, inside: true) < maxResidual {
                        fx[i] = ux[i]; fy[i] = uy[i]; stays[i] = false
                    }
                }
            }
        }
        // A block is moved only if its neighbours are known too: a pixel takes its vector from any of the
        // four blocks around it, and the renderer blends the third and fourth values across block borders.
        // (Measured: half the broken blocks of checking the block alone, for a third less generated picture.)
        field.vectors.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let i = y * w + x
                    var between = true
                    for j in max(y - 1, 0)...min(y + 1, h - 1) { for k in max(x - 1, 0)...min(x + 1, w - 1) { between = between && !stays[j * w + k] } }
                    out[4 * i] = Float16(stays[i] ? 0 : fx[i]); out[4 * i + 1] = Float16(stays[i] ? 0 : fy[i])
                    out[4 * i + 2] = between ? 1 : 0; out[4 * i + 3] = 1  // predicted: per pair only, below
                }
            }
        }
        // Too much of the moving picture unknown: nothing is moved for this pair of frames.
        if moving > count / 50, Float(lost) / Float(moving) > maxUnknown { for i in 0..<count { field.vectors[4 * i + 2] = 0; field.vectors[4 * i + 3] = 0 }; field.doubt = true }
    }
}

// Measured on two recorded Remote Play sessions (`fg60 artifacts`, README): each lower value cost more
// generated picture than it saved broken blocks, each higher one let more broken blocks through.
private let maxResidual: Float = 20     // mean difference (0-255) between a block and where its vector points
/// The threshold as it acted before the cell fix (4 samples were divided by 6). Measured against the true mean (1): GTA torn
/// 13.81 vs 13.92 %, at 1/3 20.01 vs 20.31 %.
private let residualScale: Float = 1.5
private let maxReturn: Float = 8        // px the search the other way round may miss the block by
private let maxUnknown: Float = 0.4     // share of the moving picture that may be unknown, else nothing is moved

extension MotionEstimator {
    /// Per block of `cur`: the mean luma difference (0-255) to `prev` at its vector, the best within 2 px
    /// around it (the vectors are exact to 2 px), on every second pixel and row.
    /// `shift` 8: the same for blocks moved by half a block, which straddle the edges between the field's
    /// blocks; each is tried with the vectors of the four blocks it overlaps. A block that fits none of them
    /// is two pieces that do not belong together in `prev` (a seam). The last row and column stay 0.
    func residuals(_ field: MotionField, prev: CVPixelBuffer, cur: CVPixelBuffer, shift: Int = 0) -> [Float] {
        CVPixelBufferLockBaseAddress(prev, .readOnly); CVPixelBufferLockBaseAddress(cur, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(prev, .readOnly); CVPixelBufferUnlockBaseAddress(cur, .readOnly) }
        let a = CVPixelBufferGetBaseAddressOfPlane(prev, 0)!.assumingMemoryBound(to: UInt8.self), rowA = CVPixelBufferGetBytesPerRowOfPlane(prev, 0)
        let b = CVPixelBufferGetBaseAddressOfPlane(cur, 0)!.assumingMemoryBound(to: UInt8.self), rowB = CVPixelBufferGetBytesPerRowOfPlane(cur, 0)
        let w = field.width, h = field.height, bx = frameW / w, by = frameH / h
        var out = [Float](repeating: 0, count: w * h)
        out.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: h) { y in
                for x in 0..<w {
                    let i = y * w + x
                    guard shift == 0 || (x + 1 < w && y + 1 < h) else { continue }
                    var best = Int.max
                    var tried = Set<Int>()
                    for c in shift == 0 ? [i] : [i, i + 1, i + w, i + w + 1] {
                        let mx = Int(Float(field.vectors[4 * c]).rounded()), my = Int(Float(field.vectors[4 * c + 1]).rounded())
                        guard tried.insert(mx * 65536 + my).inserted else { continue }
                        for dy in -2...2 { for dx in -2...2 {
                            var sum = 0
                            for j in stride(from: 0, to: by, by: 2) {
                                let yb = y * by + j + shift, ya = min(max(yb + my + dy, 0), frameH - 1)
                                for k in stride(from: 0, to: bx, by: 2) {
                                    let xb = x * bx + k + shift, xa = min(max(xb + mx + dx, 0), frameW - 1)
                                    sum += abs(Int(a[ya * rowA + xa]) - Int(b[yb * rowB + xb]))
                                }
                                if sum >= best { break }
                            }
                            best = min(best, sum)
                        } }
                    }
                    out[i] = Float(best) / Float(bx * by / 4)
                }
            }
        }
        return out
    }
}

/// Mean absolute luma difference (0...255) on a sparse grid. 0 means identical frames.
func lumaDifference(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Double {
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
    let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let rowA = CVPixelBufferGetBytesPerRowOfPlane(a, 0), rowB = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    var sum = 0, n = 0
    for y in stride(from: 4, to: frameH, by: 8) {
        for x in stride(from: 4, to: frameW, by: 8) {
            sum += abs(Int(pa[y * rowA + x]) - Int(pb[y * rowB + x])); n += 1
        }
    }
    return Double(sum) / Double(n)
}

/// Mean luma of b minus mean luma of a (0-255), every 16th pixel: a fade changes it, motion hardly (FS gate, Renderer.fsl).
func brightnessChange(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Float {
    CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
    let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
    let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
    let rowA = CVPixelBufferGetBytesPerRowOfPlane(a, 0), rowB = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
    let w = min(CVPixelBufferGetWidthOfPlane(a, 0), CVPixelBufferGetWidthOfPlane(b, 0)), h = min(CVPixelBufferGetHeightOfPlane(a, 0), CVPixelBufferGetHeightOfPlane(b, 0))
    var s = 0, n = 0
    for y in stride(from: 8, to: h, by: 16) { for x in stride(from: 8, to: w, by: 16) { s += Int(pb[y * rowB + x]) - Int(pa[y * rowA + x]); n += 1 } }
    return Float(s) / Float(max(n, 1))
}

/// What kind of change lies between two frames, from cheap numbers on lumaDifference's grid (every 8th pixel,
/// 57 600 samples, one pass: ~0.1 ms). See `PairStats.kind`.
struct PairStats {
    var difference = 0.0  // mean |a - b| (0-255), as lumaDifference
    var histogram = 0.0   // L1 distance of the two 32-bin luma histograms (0...2): another picture, not the same one moved
    var fitted = 0.0      // RMS of b after the best gain and offset from a, over the RMS of a - b (0...1): small in a fade to/from black
    var still = 0.0       // share of textured samples (edges, text) that did not change at all (<= 2): a picture standing still
    var brightness = 0.0  // mean luma of b minus mean luma of a
    var blockMax = 0.0    // largest mean |a - b| of a 64 x 64 px block (0-255): a small part of the picture that changed
    var blockHits = 0.0   // largest share of a block's samples that changed by 3 or more (0...1): the card's noise is 1-2

    init() {}

    /// 0 move along the motion, 1 a cut (the nearer real frame as it is), 2 a fade (a plain cross-fade). `recent`: the
    /// median difference of the last pairs before. Measured on the live recording (26 771 pairs, agents/schnitt/REPORT.md):
    /// every hard cut changes the histogram (>= 0.26) and at least 3.5x as much as the pairs before; in 10 937 pairs of fights
    /// and driving no pair with histogram >= 0.25 and difference >= 20 changed more than 2.9x (explosion 7831: 2.8x, 0.33).
    /// A fade changes brightness, and gain and offset explain most of it (`fitted` < 0.5; motion pairs 0.6-1).
    func kind(recent: Double) -> Int {
        if difference >= cutThreshold { return 1 }
        guard PairStats.enabled else { return 0 }
        let ratio = difference / max(recent, 1e-6)
        if histogram >= PairStats.cutHist, difference >= PairStats.cutMin, ratio >= PairStats.cutRatio, ratio * histogram >= PairStats.cutScore { return 1 }
        if histogram >= PairStats.fadeHist, fitted < PairStats.fadeFit, abs(brightness) >= 2 { return 2 }
        return 0
    }
    // ponytail: env knobs while tuning
    static let env = ProcessInfo.processInfo.environment
    // One declaration each: `static let a = x ?? 0.25, b = y ?? 20` gave b = 0.25 (measured, Swift 6 release build).
    static let cutHist = Double(env["FG_CUTHIST"] ?? "") ?? 0.25
    static let cutMin = Double(env["FG_CUTMIN"] ?? "") ?? 20
    static let cutRatio = Double(env["FG_CUTRATIO"] ?? "") ?? 3
    static let cutScore = Double(env["FG_CUTSCORE"] ?? "") ?? 1.1  // ratio x histogram: cuts >= 1.26, explosion 7831 0.93, fights/driving <= 0.86
    static let fadeHist = Double(env["FG_FADEHIST"] ?? "") ?? 0.15
    static let fadeFit = Double(env["FG_FADEFIT"] ?? "") ?? 0.5
    /// FG_KIND=0: the old rule only (difference >= --cut), for comparisons.
    static let enabled = env["FG_KIND"] != "0"
    /// FG_DOUBT: what a pair whose motion is in doubt becomes (0 as before: moved along d and blended; 1 the nearer real frame;
    /// 2 a plain cross-fade). Weapon wheel opening (blur ramp), 2x artifact %: S14 6.89 / 8.87, cross-fade 7.34 / 9.73,
    /// nearer frame 4.11 / 6.11; fights and driving had no such pair (7825-7850, 10200-10230, 260-310 equal for 0/1/2).
    static let doubtKind = Int(env["FG_DOUBT"] ?? "") ?? 1
    /// FG_BLOCKNEW=<levels>: from a capture card, a frame is also new when one 64 x 64 px block changed by that much on
    /// average, however little the whole picture did (menus: a highlight, a cursor; ffmpeg mpdecimate decides by 8 x 8
    /// blocks the same way). The card's noise on a repeat is ~0.1 per pixel (S33 live log). 0: off, the mean alone decides.
    static let blockNew = Double(env["FG_BLOCKNEW"] ?? "") ?? (UserDefaults.standard.object(forKey: "blockNew") as? Double) ?? 2
    /// FG_BLOCKHITS=<share>: also new when that share of one block's samples changed by 3 levels or more. A menu's slow
    /// background moves every block by ~2 on average (S34 live log: repeats kept at 1.91-1.98, stuttering at 1-5 frames a
    /// second); the card's noise (1-2 levels) never reaches 3. 0: off. Both also from `defaults write <app> blockNew|blockHits`.
    /// S35 live log: 1406 repeats in play never had a single sample changed by 3; menu frames had up to 6 of 64. So 2 of 64.
    static let blockHitsNew = Double(env["FG_BLOCKHITS"] ?? "") ?? (UserDefaults.standard.object(forKey: "blockHits") as? Double) ?? 0.03
    /// FG_SOFTMEAN / FG_SOFTBLOCK: a slow 60 fps menu changes each frame by mean 0.12-0.28 and block 0.45-0.9 (S35 live log,
    /// 636 frames); a repeat of the card by mean 0.06-0.11, block 0.2-0.45. Both together: 629 of 636 menu frames new, 2 of
    /// 1406 repeats in play wrongly new. Not right after a frame that changed a lot (`soft` false: the 30 fps cadence of play
    /// says this one is its repeat), which leaves those 2 out. 0: off.
    static let softMean = Double(env["FG_SOFTMEAN"] ?? "") ?? (UserDefaults.standard.object(forKey: "softMean") as? Double) ?? 0.13
    static let softBlock = Double(env["FG_SOFTBLOCK"] ?? "") ?? (UserDefaults.standard.object(forKey: "softBlock") as? Double) ?? 0.45
    /// `defaults write <app> blockLog -bool YES`: one line per capture-card frame (mean, block, hits, new or repeat), for tuning.
    static let blockLog = UserDefaults.standard.bool(forKey: "blockLog")

    init(_ a: CVPixelBuffer, _ b: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(a, .readOnly); CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly); CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let pa = CVPixelBufferGetBaseAddressOfPlane(a, 0)!.assumingMemoryBound(to: UInt8.self)
        let pb = CVPixelBufferGetBaseAddressOfPlane(b, 0)!.assumingMemoryBound(to: UInt8.self)
        let rowA = CVPixelBufferGetBytesPerRowOfPlane(a, 0), rowB = CVPixelBufferGetBytesPerRowOfPlane(b, 0)
        var ha = [Int](repeating: 0, count: 32), hb = ha
        var sd = 0, sa = 0, sb = 0, saa = 0, sbb = 0, sab = 0, n = 0, textured = 0, unchanged = 0
        let bw = (frameW + 63) / 64
        var bs = [Int](repeating: 0, count: bw * ((frameH + 63) / 64)), bn = bs, bh = bs  // per 64 x 64 px block: sum of |a - b|, samples, changed by >= 3
        ha.withUnsafeMutableBufferPointer { ha in hb.withUnsafeMutableBufferPointer { hb in bs.withUnsafeMutableBufferPointer { bs in bn.withUnsafeMutableBufferPointer { bn in bh.withUnsafeMutableBufferPointer { bh in
            for y in stride(from: 4, to: frameH - 8, by: 8) {
                let ra = pa + y * rowA, rb = pb + y * rowB, brow = (y >> 6) * bw
                for x in stride(from: 4, to: frameW - 8, by: 8) {
                    let va = Int(ra[x]), vb = Int(rb[x]), d = abs(va - vb)
                    sd += d; sa += va; sb += vb; saa += va * va; sbb += vb * vb; sab += va * vb; n += 1
                    bs[brow + (x >> 6)] += d; bn[brow + (x >> 6)] += 1; if d >= 3 { bh[brow + (x >> 6)] += 1 }
                    ha[va >> 3] += 1; hb[vb >> 3] += 1
                    // Texture in a: the next sample right and below differ (8 px apart, as in the Python study).
                    if abs(Int(ra[x + 8]) - va) + abs(Int(ra[x + 8 * rowA]) - va) > 12 { textured += 1; if d <= 2 { unchanged += 1 } }
                }
            }
        } } } } }
        // Edge blocks with only a few samples left out: one changed sample would count as a whole block.
        for i in bs.indices where bn[i] >= 16 {
            blockMax = max(blockMax, Double(bs[i]) / Double(bn[i])); blockHits = max(blockHits, Double(bh[i]) / Double(bn[i]))
        }
        let N = Double(n), ma = Double(sa) / N, mb = Double(sb) / N
        let va = Double(saa) / N - ma * ma, vb = Double(sbb) / N - mb * mb, cov = Double(sab) / N - ma * mb
        let rmsDiff = (Double(saa + sbb - 2 * sab) / N).squareRoot()
        difference = Double(sd) / N
        histogram = zip(ha, hb).reduce(0.0) { $0 + abs(Double($1.0 - $1.1)) } / N
        fitted = (max(vb - cov * cov / max(va, 1e-6), 0)).squareRoot() / max(rmsDiff, 1e-6)
        still = textured > n / 100 ? Double(unchanged) / Double(textured) : 1
        brightness = mb - ma
    }
}


/// A cheap identity for a frame's content (1024 luma samples), to find the same frame read twice.
func fingerprint(_ pb: CVPixelBuffer) -> UInt64 {
    CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
    let p = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), row = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    var h: UInt64 = 1469598103934665603
    for i in 0..<1024 { h = (h ^ UInt64(p[(i * 37 % frameH) * row + (i * 101 % frameW)])) &* 1099511628211 }
    return h
}
