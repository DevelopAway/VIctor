import CoreMedia
import CoreVideo
import Foundation
import VideoToolbox

/// Standard mode: the frame halfway between two source frames from Apple's low-latency interpolation
/// model. Cleaner than moving pixels along block motion (no warped edges, nothing predicted), but only
/// the midpoint fits into a frame interval at 1440p (measured on an M3 Pro: 19 ms; thirds 84 ms), so
/// it is 60 fps, and a real frame is on screen about 60 ms after it arrived.
///
/// macOS 26 caps the model at 921,600 pixels per call and wants heights in multiples of 16, so the
/// frame is cut into six overlapping full-width strips that run in parallel; the renderer cross-fades
/// them over the overlap.
// ponytail: strips because of the size cap; fewer, larger strips once macOS takes a whole frame.
final class Interpolator {
    static let stripH = 320, offsets = [0, 224, 448, 672, 896, 1120]  // even, so chroma rows line up
    static let overlap = stripH - (offsets[1] - offsets[0])

    private let sessions: [VTFrameProcessor]
    private let pool = makePool(width: frameW, height: Interpolator.stripH)
    private var cached: (frame: CVPixelBuffer, strips: [CVPixelBuffer])?  // the last frame cut up, reused as "previous"
    private var pts: Int64 = 0

    init() throws {
        sessions = try Interpolator.offsets.map { _ in
            guard let cfg = VTLowLatencyFrameInterpolationConfiguration(frameWidth: frameW, frameHeight: Interpolator.stripH, numberOfInterpolatedFrames: 1)
            else { throw Fail("Apple's frame interpolation is not available on this Mac.") }
            let p = VTFrameProcessor()
            try p.startSession(configuration: cfg)  // loads the model, takes a few seconds the first time
            return p
        }
    }
    deinit { sessions.forEach { $0.endSession() } }

    private func strips(of frame: CVPixelBuffer) -> [CVPixelBuffer] {
        if let cached, cached.frame === frame { return cached.strips }
        CVPixelBufferLockBaseAddress(frame, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(frame, .readOnly) }
        let strips = Interpolator.offsets.map { offset -> CVPixelBuffer in
            let dst = newBuffer(pool)
            CVPixelBufferLockBaseAddress(dst, [])
            for plane in 0..<2 {
                let s = CVPixelBufferGetBaseAddressOfPlane(frame, plane)!, d = CVPixelBufferGetBaseAddressOfPlane(dst, plane)!
                let sRow = CVPixelBufferGetBytesPerRowOfPlane(frame, plane), dRow = CVPixelBufferGetBytesPerRowOfPlane(dst, plane)
                let rows = Interpolator.stripH >> plane, first = offset >> plane
                for r in 0..<rows { memcpy(d + r * dRow, s + (first + r) * sRow, frameW) }  // both planes are `frameW` bytes wide
            }
            CVPixelBufferUnlockBaseAddress(dst, [])
            return dst
        }
        cached = (frame, strips)
        return strips
    }

    /// The strips of the frame halfway between `prev` and `cur`, nil on failure. Blocks while the model runs.
    func midpoint(prev: CVPixelBuffer, cur: CVPixelBuffer) -> [CVPixelBuffer]? {
        let a = strips(of: prev), b = strips(of: cur)
        pts += 100
        let dests = sessions.map { _ in newBuffer(pool) }
        let group = DispatchGroup(), lock = NSLock()
        var ok = true
        for i in sessions.indices {
            guard let source = VTFrameProcessorFrame(buffer: b[i], presentationTimeStamp: CMTime(value: pts, timescale: 3000)),
                  let previous = VTFrameProcessorFrame(buffer: a[i], presentationTimeStamp: CMTime(value: pts - 100, timescale: 3000)),
                  let dest = VTFrameProcessorFrame(buffer: dests[i], presentationTimeStamp: CMTime(value: pts - 50, timescale: 3000)),
                  let params = VTLowLatencyFrameInterpolationParameters(sourceFrame: source, previousFrame: previous, interpolationPhase: [0.5], destinationFrames: [dest])
            else { return nil }
            group.enter()
            sessions[i].process(parameters: params) { _, error in
                if error != nil { lock.lock(); ok = false; lock.unlock() }
                group.leave()
            }
        }
        group.wait()
        return ok ? dests : nil
    }
}
