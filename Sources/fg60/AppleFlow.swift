import CoreMedia
import QuartzCore
import CoreVideo
import Foundation
import VideoToolbox
import Metal

/// Apple's optical flow (VideoToolbox, macOS 15.4+): per pixel, forward (a to b) and backward (b to a) motion from
/// the same kind of model the standard mode's interpolation uses. A replacement for the block motion plus our
/// refinement, warped by the fast mode's shader to any moment.
final class AppleFlow {
    private let session = VTFrameProcessor()
    private let config: VTOpticalFlowConfiguration
    private var pool: CVPixelBufferPool?, sourcePool: CVPixelBufferPool?
    /// The model's input made by our own kernel: 2560x1440 4:2:0 to 960x540 RGBA half, BT.709, bilinear (Core Image took
    /// 1.3 instead of 0.6 ms and CPU for the same; the picture measured the same).
    private let device = MTLCreateSystemDefaultDevice()!
    private lazy var queue = device.makeCommandQueue()!
    private lazy var cache: CVMetalTextureCache = { var c: CVMetalTextureCache?; CVMetalTextureCacheCreate(nil, nil, device, nil, &c); return c! }()
    private lazy var downscale: MTLComputePipelineState = {
        let src = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void down(texture2d<float> y [[texture(0)]], texture2d<float> c [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                         uint2 gid [[thread_position_in_grid]]) {
            if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
            constexpr sampler s(filter::linear, address::clamp_to_edge);
            float2 uv = (float2(gid) + 0.5) / float2(out.get_width(), out.get_height());
            float Y = (y.sample(s, uv).r - 16.0 / 255.0) * (255.0 / 219.0);
            float2 C = (c.sample(s, uv).rg - 0.5) * (255.0 / 224.0);
            out.write(float4(saturate(float3(Y + 1.5748 * C.y, Y - 0.1873 * C.x - 0.4681 * C.y, Y + 1.8556 * C.x)), 1), gid);
        }
        """
        let lib = try! device.makeLibrary(source: src, options: nil)
        return try! device.makeComputePipelineState(function: lib.makeFunction(name: "down")!)
    }()
    private func texture(_ pb: CVPixelBuffer, plane: Int, _ format: MTLPixelFormat, keep: inout [CVMetalTexture]) -> MTLTexture {
        var t: CVMetalTexture?
        let planar = CVPixelBufferIsPlanar(pb)
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, nil, format, planar ? CVPixelBufferGetWidthOfPlane(pb, plane) : CVPixelBufferGetWidth(pb),
                                                  planar ? CVPixelBufferGetHeightOfPlane(pb, plane) : CVPixelBufferGetHeight(pb), plane, &t)
        keep.append(t!)
        return CVMetalTextureGetTexture(t!)!
    }
    private var pts: Int64 = 0
    private var last: CVPixelBuffer?
    let width: Int, height: Int

    init(quality: Bool = false, width: Int = frameW, height: Int = frameH) throws {
        guard VTOpticalFlowConfiguration.isSupported,
              let cfg = VTOpticalFlowConfiguration(frameWidth: width, frameHeight: height, qualityPrioritization: quality ? .quality : .normal, revision: VTOpticalFlowConfiguration.defaultRevision)
        else { throw Fail("Apple's optical flow is not available on this Mac.") }
        config = cfg; self.width = width; self.height = height
        try session.startSession(configuration: cfg)
        var p: CVPixelBufferPool?, q: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, nil, cfg.destinationPixelBufferAttributes as CFDictionary, &p)
        var src = cfg.sourcePixelBufferAttributes; src[kCVPixelBufferWidthKey as String] = width; src[kCVPixelBufferHeightKey as String] = height
        CVPixelBufferPoolCreate(nil, nil, src as CFDictionary, &q)
        pool = p; sourcePool = q
    }
    deinit { session.endSession() }

    var describe: String { "flow buffers: \(config.destinationPixelBufferAttributes), sources: \(config.sourcePixelBufferAttributes)" }

    static var record = false
    private var converted: (CVPixelBuffer, CVPixelBuffer)?
    /// The frame in the format and size the model takes (cached for the frame seen last).
    private func input(_ frame: CVPixelBuffer) -> CVPixelBuffer? {
        if let converted, converted.0 === frame { return converted.1 }
        guard let sourcePool else { return nil }
        var out: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, sourcePool, &out)
        guard let out else { return nil }
        var keep: [CVMetalTexture] = []
        let ty = texture(frame, plane: 0, .r8Unorm, keep: &keep), tc = texture(frame, plane: 1, .rg8Unorm, keep: &keep), to = texture(out, plane: 0, .rgba16Float, keep: &keep)
        let cb = queue.makeCommandBuffer()!, enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(downscale)
        enc.setTextures([ty, tc, to], range: 0..<3)
        enc.dispatchThreads(MTLSize(width: width, height: height, depth: 1), threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
        enc.endEncoding(); cb.commit(); cb.waitUntilCompleted()  // the model reads it on its own queue
        withExtendedLifetime(keep) {}
        converted = (frame, out)
        return out
    }

    static var timing: [(convert: Double, model: Double)] = []  // `fg60 bench` only
    /// The last pair's input conversion and model wait in ms, and when the model finished (FG_READYLOG).
    static var last = (convert: 0.0, model: 0.0, done: 0.0)
    /// (forward: a to b, backward: b to a), nil on failure. Blocks while the model runs.
    func flow(prev: CVPixelBuffer, cur: CVPixelBuffer) -> (forward: CVPixelBuffer, backward: CVPixelBuffer)? {
        let t0 = CACurrentMediaTime()
        guard let pool, let ia = input(prev) else { return nil }
        guard let ib = input(cur) else { return nil }
        let t1 = CACurrentMediaTime()
        defer { let t2 = CACurrentMediaTime(); Self.last = ((t1 - t0) * 1000, (t2 - t1) * 1000, t2); if Self.record { Self.timing.append(((t1 - t0) * 1000, (t2 - t1) * 1000)) } }
        var f: CVPixelBuffer?, b: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &f); CVPixelBufferPoolCreatePixelBuffer(nil, pool, &b)
        guard let f, let b, let out = VTFrameProcessorOpticalFlow(forwardFlow: f, backwardFlow: b) else { return nil }
        let sequential = last === prev
        pts += 100
        guard let source = VTFrameProcessorFrame(buffer: ia, presentationTimeStamp: CMTime(value: pts - 100, timescale: 3000)),
              let next = VTFrameProcessorFrame(buffer: ib, presentationTimeStamp: CMTime(value: pts, timescale: 3000)),
              let params = VTOpticalFlowParameters(sourceFrame: source, nextFrame: next, submissionMode: sequential ? .sequential : .random, destinationOpticalFlow: out)
        else { return nil }
        let done = DispatchSemaphore(value: 0)
        var ok = true
        session.process(parameters: params) { _, error in
            if let error { print("optical flow: \(error)"); ok = false }
            done.signal()
        }
        done.wait()
        last = cur
        return ok ? (f, b) : nil
    }
}

/// `fg60 flowprobe <recording>`: Apple's optical flow on two pairs where the car's logo moves a known amount: format, time, values.
func flowProbe(recording path: String, at i: Int, point: (Int, Int)) -> Bool {
    guard let file = FileHandle(forReadingAtPath: path) else { print("cannot read \(path)"); return false }
    // (pair start, a point on the logo in the newer frame, the logo's true step a to b in px)
    let cases = [(14, (1315, 1128), (3.0, 2.0)), (21, (1368, 1146), (20.0, 2.0)), (i, point, (0.0, 0.0))]
    for (w, h) in [(2560, 1440), (1280, 720), (960, 540)] { for quality in [false, true] {
        guard let flow = try? AppleFlow(quality: quality, width: w, height: h) else { print("no optical flow at \(w)x\(h)"); continue }
        if w == 2560, !quality { print(flow.describe) }
        for (k, pt, truth) in cases {
            let a = Recording.read(k, from: file).frame, b = Recording.read(k + 1, from: file).frame
            var result: (forward: CVPixelBuffer, backward: CVPixelBuffer)?
            var times: [Double] = []
            for _ in 0..<5 { let t0 = CACurrentMediaTime(); result = flow.flow(prev: a, cur: b); times.append((CACurrentMediaTime() - t0) * 1000) }
            guard let result else { print("flow failed"); return false }
            var line = String(format: "%dx%d quality %@ pair %d: %@ ms, flow %dx%d; true step %.0f,%.0f px.", w, h, quality ? "on " : "off", k, times.suffix(3).map { String(format: "%.1f", $0) }.joined(separator: " "),
                              CVPixelBufferGetWidth(result.forward), CVPixelBufferGetHeight(result.forward), truth.0, truth.1)
            for (name, pb) in [("fwd", result.forward), ("bwd", result.backward)] {
                CVPixelBufferLockBaseAddress(pb, .readOnly)
                let fw = CVPixelBufferGetWidth(pb), fh = CVPixelBufferGetHeight(pb), row = CVPixelBufferGetBytesPerRow(pb), base = CVPixelBufferGetBaseAddress(pb)!
                line += " \(name):"
                for (dx, dy) in [(0, 0), (-16, 0), (16, 0)] {
                    let x = (pt.0 + dx) * fw / frameW, y = (pt.1 + dy) * fh / frameH
                    let p = (base + y * row).assumingMemoryBound(to: Float16.self) + 2 * x
                    line += String(format: " (%.2f,%.2f)", Float(p[0]), Float(p[1]))
                }
                CVPixelBufferUnlockBaseAddress(pb, .readOnly)
            }
            print(line)
        }
    } }
    return true
}

extension String {
    init(fourCC: OSType) { self = String(bytes: [24, 16, 8, 0].map { UInt8((fourCC >> $0) & 0xff) }, encoding: .ascii) ?? "\(fourCC)" }
}
