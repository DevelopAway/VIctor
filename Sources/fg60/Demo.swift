import CoreGraphics
import CoreVideo
import ImageIO
import Foundation

/// Synthetic game-like scene: panning textured background, two moving objects, a static HUD.
/// Used by `fg60 demo` (no console needed) and by the self-test (the true in-between frame is known).
final class DemoScene {
    private let bgW = 4096
    private var luma: [UInt8]    // bgW x frameH
    private var chroma: [UInt8]  // bgW x frameH/2, interleaved Cb Cr
    private let pool = makePool(width: frameW, height: frameH)

    /// `image`: a picture file to pan across instead of the generated texture (for testing with real game images).
    init(image path: String? = nil) {
        luma = [UInt8](repeating: 0, count: bgW * frameH)
        chroma = [UInt8](repeating: 128, count: bgW * frameH / 2)
        if let path, let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
           let picture = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            // The picture fills one half; the other half is its mirror image, so the pan can wrap without a seam.
            let half = bgW / 2
            var rgba = [UInt8](repeating: 0, count: half * frameH * 4)
            let ctx = CGContext(data: &rgba, width: half, height: frameH, bitsPerComponent: 8, bytesPerRow: half * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
            ctx.interpolationQuality = .high
            ctx.draw(picture, in: CGRect(x: 0, y: 0, width: half, height: frameH))
            for y in 0..<frameH {
                for x in 0..<bgW {
                    let sx = x < half ? x : bgW - 1 - x
                    let r = Double(rgba[(y * half + sx) * 4]), g = Double(rgba[(y * half + sx) * 4 + 1]), b = Double(rgba[(y * half + sx) * 4 + 2])
                    luma[y * bgW + x] = UInt8(16 + (0.2126 * r + 0.7152 * g + 0.0722 * b) * 219 / 255)  // BT.709, video range
                    if y % 2 == 0, x % 2 == 0 {
                        chroma[(y / 2) * bgW + x] = UInt8(128 + (-0.1146 * r - 0.3854 * g + 0.5 * b) * 224 / 255)
                        chroma[(y / 2) * bgW + x + 1] = UInt8(128 + (0.5 * r - 0.4542 * g - 0.0458 * b) * 224 / 255)
                    }
                }
            }
            return
        }
        func hash(_ x: Int, _ y: Int, _ seed: Int) -> Double {
            var h = UInt32(truncatingIfNeeded: x &* 374761393 &+ y &* 668265263 &+ seed &* 1442695041)
            h = (h ^ (h >> 13)) &* 1274126177
            return Double((h ^ (h >> 16)) & 0xFFFF) / 65535.0
        }
        // Value noise, periodic in x so the pan can wrap.
        func noise(_ x: Int, _ y: Int, cell: Int, seed: Int) -> Double {
            let cx = x / cell, cy = y / cell, period = bgW / cell
            let fx = Double(x % cell) / Double(cell), fy = Double(y % cell) / Double(cell)
            let sx = fx * fx * (3 - 2 * fx), sy = fy * fy * (3 - 2 * fy)
            let a = hash(cx % period, cy, seed), b = hash((cx + 1) % period, cy, seed)
            let c = hash(cx % period, cy + 1, seed), d = hash((cx + 1) % period, cy + 1, seed)
            return (a + (b - a) * sx) * (1 - sy) + (c + (d - c) * sx) * sy
        }
        for y in 0..<frameH {
            for x in 0..<bgW {
                let v = 0.45 * noise(x, y, cell: 256, seed: 1) + 0.3 * noise(x, y, cell: 64, seed: 2)
                    + 0.17 * noise(x, y, cell: 16, seed: 3) + 0.08 * noise(x, y, cell: 4, seed: 4)
                luma[y * bgW + x] = UInt8(16 + 219 * v)
            }
        }
        for y in 0..<frameH / 2 {
            for x in 0..<bgW / 2 {
                chroma[y * bgW + 2 * x] = UInt8(128 + 60 * (noise(2 * x, 2 * y, cell: 256, seed: 5) - 0.5))
                chroma[y * bgW + 2 * x + 1] = UInt8(128 + 60 * (noise(2 * x, 2 * y, cell: 256, seed: 6) - 0.5))
            }
        }
        // Hard-edged blocks ("buildings") so there are real edges to track.
        for i in 0..<70 {
            let x0 = Int(hash(i, 0, 7) * Double(bgW - 200)), y0 = Int(hash(i, 1, 7) * 900)
            let w = 40 + Int(hash(i, 2, 7) * 160), h = 60 + Int(hash(i, 3, 7) * 240)
            let v = UInt8(30 + hash(i, 4, 7) * 190)
            for y in y0..<min(frameH, y0 + h) { for x in x0..<x0 + w { luma[y * bgW + x] = v } }
        }
    }

    /// Scene at `time`, counted in 1/360 s: a 30 fps game sends every 12th, and the thirds and quarters
    /// in between (what the 90 and 120 fps modes generate) fall on whole pixels.
    static let step = 12
    func frame(time: Int) -> CVPixelBuffer {
        let pb = newBuffer(pool)
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self)
        let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)

        let pan = time % bgW  // 12 px between 30 fps frames
        let chromaPan = pan & ~1  // chroma is stored in Cb/Cr pairs
        let first = min(frameW, bgW - pan)
        luma.withUnsafeBufferPointer { src in
            for r in 0..<frameH {
                memcpy(y + r * yRow, src.baseAddress! + r * bgW + pan, first)
                if first < frameW { memcpy(y + r * yRow + first, src.baseAddress! + r * bgW, frameW - first) }
            }
        }
        chroma.withUnsafeBufferPointer { src in
            for r in 0..<frameH / 2 {
                let firstC = min(frameW, bgW - chromaPan)
                memcpy(c + r * cRow, src.baseAddress! + r * bgW + chromaPan, firstC)
                if firstC < frameW { memcpy(c + r * cRow + firstC, src.baseAddress! + r * bgW, frameW - firstC) }
            }
        }

        func rect(_ x0: Int, _ y0: Int, _ w: Int, _ h: Int, _ l: UInt8, _ cb: UInt8, _ cr: UInt8) {
            for r in max(0, y0)..<min(frameH, y0 + h) {
                for x in max(0, x0)..<min(frameW, x0 + w) { y[r * yRow + x] = l }
            }
            for r in max(0, y0 / 2)..<min(frameH / 2, (y0 + h) / 2) {
                for x in max(0, x0 / 2)..<min(frameW / 2, (x0 + w) / 2) { c[r * cRow + 2 * x] = cb; c[r * cRow + 2 * x + 1] = cr }
            }
        }
        func bounce(_ v: Int, _ lo: Int, _ hi: Int) -> Int { let p = hi - lo, m = v % (2 * p); return lo + (m < p ? m : 2 * p - m) }
        rect(900, bounce(time, 150, 700), 120, 120, 235, 90, 200)           // moves up and down across both strip seams
        rect(bounce(time * 2, 0, frameW - 160), 800, 160, 80, 40, 200, 90)  // moves against the pan
        // Static HUD with fine stripes: must stay still and sharp.
        for r in 40..<120 { for x in 40..<340 { y[r * yRow + x] = (x / 4) % 2 == 0 ? 235 : 16 } }
        return pb
    }
}
