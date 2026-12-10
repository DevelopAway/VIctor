import AppKit
import CoreVideo

/// Background glow of the Glas theme (like YouTube's ambient mode): the newest source frame as a 64x36 picture, sampled
/// straight from the NV12 planes, blurred and coloured on the CPU (well under a millisecond), as the contents of a layer
/// behind the control window's web view. FG_GLOW_HZ new pictures a second (default 30, 0 = off: the theme's own 1/s tint).
/// No fades: Core Animation only redraws when a new picture arrives, so the window is not recomposited at the display's rate.
final class Glow {
    static let hz = Double(ProcessInfo.processInfo.environment["FG_GLOW_HZ"] ?? "") ?? 30
    static let w = 64, h = 36
    let view = NSView()
    private let layer = CALayer()
    private let queue = DispatchQueue(label: "fg60.glow", qos: .utility)
    private var timer: Timer?, busy = false, lastCount = -1
    private var prev: [Float] = []  // on `queue`: last picture, for a little temporal smoothing

    init(background: NSColor) {
        layer.contentsGravity = .resizeAspectFill
        layer.magnificationFilter = .linear
        layer.backgroundColor = background.cgColor
        layer.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        view.layer = layer; view.wantsLayer = true  // layer-hosting: AppKit keeps the layer at the view's size
    }

    /// Main thread: a new picture whenever the source has one, at most `hz` a second, while `active()`.
    func start(active: @escaping () -> Bool) {
        guard Glow.hz > 0, timer == nil else { return }
        let t = Timer(timeInterval: 1 / Glow.hz, repeats: true) { [weak self] _ in
            guard let self, !busy, active(), let (buffer, count) = pipeline.latestFrame, count != lastCount else { return }
            busy = true; lastCount = count
            queue.async {
                let image = self.make(buffer)
                DispatchQueue.main.async { self.busy = false; if let image { self.layer.contents = image } }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 64x36 from 4x4 samples per cell (BT.709 video range), Gaussian blur, saturation 1.5 and brightness 0.8 as the theme
    /// had them in CSS; half the previous picture mixed in against flicker. Nil for anything but 8-bit NV12.
    private func make(_ f: CVPixelBuffer) -> CGImage? {
        guard CVPixelBufferGetPlaneCount(f) == 2 else { return nil }
        CVPixelBufferLockBaseAddress(f, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(f, .readOnly) }
        guard let yp = CVPixelBufferGetBaseAddressOfPlane(f, 0)?.assumingMemoryBound(to: UInt8.self),
              let cp = CVPixelBufferGetBaseAddressOfPlane(f, 1)?.assumingMemoryBound(to: UInt8.self) else { return nil }
        let yr = CVPixelBufferGetBytesPerRowOfPlane(f, 0), cr = CVPixelBufferGetBytesPerRowOfPlane(f, 1)
        let cw = CVPixelBufferGetWidthOfPlane(f, 1), ch = CVPixelBufferGetHeightOfPlane(f, 1)
        let W = Glow.w, H = Glow.h, n = 4, k = 1 / Float(n * n)
        var a = [Float](repeating: 0, count: W * H * 3)
        for gy in 0..<H {
            for gx in 0..<W {
                var Y: Float = 0, U: Float = 0, V: Float = 0
                for sy in 0..<n {
                    let cy = min(ch - 1, ((gy * n + sy) * 2 + 1) * ch / (H * n * 2))
                    for sx in 0..<n {
                        let cx = min(cw - 1, ((gx * n + sx) * 2 + 1) * cw / (W * n * 2))
                        let c = cy * cr + cx * 2
                        U += Float(cp[c]); V += Float(cp[c + 1]); Y += Float(yp[cy * 2 * yr + cx * 2])
                    }
                }
                let y = (Y * k - 16) * 1.164, u = U * k - 128, v = V * k - 128, o = (gy * W + gx) * 3
                a[o] = y + 1.793 * v; a[o + 1] = y - 0.213 * u - 0.533 * v; a[o + 2] = y + 2.112 * u
            }
        }
        // Gaussian, sigma 2.3 cells (the CSS blur(48px) over a ~1360 px window), edges clamped
        let sig: Float = 2.3, r = 7
        let ker = (-r...r).map { exp(-Float($0 * $0) / (2 * sig * sig)) }, ks = ker.reduce(0, +)
        var b = a
        for y in 0..<H { for x in 0..<W { for ch in 0..<3 {
            var s: Float = 0
            for i in -r...r { s += a[(y * W + min(max(x + i, 0), W - 1)) * 3 + ch] * ker[i + r] }
            b[(y * W + x) * 3 + ch] = s / ks
        } } }
        for y in 0..<H { for x in 0..<W { for ch in 0..<3 {
            var s: Float = 0
            for i in -r...r { s += b[(min(max(y + i, 0), H - 1) * W + x) * 3 + ch] * ker[i + r] }
            a[(y * W + x) * 3 + ch] = s / ks
        } } }
        if prev.count == a.count { for i in a.indices { a[i] = 0.5 * a[i] + 0.5 * prev[i] } }
        prev = a
        let sa: Float = 1.5, br: Float = 0.8
        var out = [UInt8](repeating: 255, count: W * H * 4)
        for p in 0..<(W * H) {
            let R = a[p * 3], G = a[p * 3 + 1], B = a[p * 3 + 2]
            let r2 = (0.213 + 0.787 * sa) * R + (0.715 - 0.715 * sa) * G + (0.072 - 0.072 * sa) * B
            let g2 = (0.213 - 0.213 * sa) * R + (0.715 + 0.285 * sa) * G + (0.072 - 0.072 * sa) * B
            let b2 = (0.213 - 0.213 * sa) * R + (0.715 - 0.715 * sa) * G + (0.072 + 0.928 * sa) * B
            out[p * 4] = UInt8(min(max(br * r2, 0), 255)); out[p * 4 + 1] = UInt8(min(max(br * g2, 0), 255)); out[p * 4 + 2] = UInt8(min(max(br * b2, 0), 255))
        }
        return out.withUnsafeMutableBytes { raw in
            CGContext(data: raw.baseAddress, width: W, height: H, bitsPerComponent: 8, bytesPerRow: W * 4,
                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage()
        }
    }
}
