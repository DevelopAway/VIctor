import AVFoundation
import CoreVideo
import Foundation
import QuartzCore

/// The one check, on a scene where the true picture at any moment is known:
/// - frames made between two source frames must be clearly closer to the truth than a plain cross-fade,
/// - frames predicted past the newest source frame must be closer to the truth than just holding that frame,
/// - motion estimation and rendering must be fast enough to run for every source frame and every display refresh.
///
/// The scene's static, finely striped HUD (rows 40-120) is reported on its own.
///
/// With a picture file the scene pans across that picture instead of its generated texture.
/// With a video file the same quality checks run on real footage instead: `footage` should be shot
/// at a high frame rate (240 fps), so that the frames between and after two "game frames" taken
/// `spread` * 12 frames apart exist and are the truth to compare with. A larger spread means more
/// movement between game frames.
func selfTest(footage: String? = nil, spread: Int = 2) -> Bool {
    let stats = Stats()
    let renderer: Renderer, estimator: MotionEstimator
    do { renderer = try Renderer(stats: stats); estimator = try MotionEstimator() }
    catch { print("FAIL  could not start Metal or motion estimation: \(error)"); return false }
    let isVideo = footage.map { ["mov", "mp4", "m4v"].contains(($0 as NSString).pathExtension.lowercased()) } ?? false
    let scene = DemoScene(image: isVideo ? nil : footage), step = DemoScene.step
    if let footage, !isVideo { print("info  panning across \(footage.split(separator: "/").last ?? "") with the test scene's movers and HUD") }
    // Where the pictures come from: the synthetic scene, or every second frame of the footage per time unit.
    var clip: [Int: CVPixelBuffer] = [:]
    let starts: [Int]
    if let footage, isVideo {
        let asset = AVURLAsset(url: URL(fileURLWithPath: footage))
        guard let track = asset.tracks(withMediaType: .video).first, let reader = try? AVAssetReader(asset: asset) else {
            print("FAIL  cannot read \(footage)"); return false
        }
        // Four places spread over the clip.
        let total = Int(asset.duration.seconds * Double(track.nominalFrameRate)) / spread - 2 * step - 1
        starts = (0..<4).map { step + $0 * (total - step) / 4 }
        let wanted = Set(starts.flatMap { s in [-12, 0, 3, 4, 6, 8, 9, 12, 14, 16, 18, 24].map { (s + $0) * spread } })
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: pixelFormat, kCVPixelBufferWidthKey as String: frameW, kCVPixelBufferHeightKey as String: frameH,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any], kCVPixelBufferMetalCompatibilityKey as String: true])
        reader.add(output); reader.startReading()
        var index = 0
        while index <= wanted.max()!, let sample = output.copyNextSampleBuffer() {
            if wanted.contains(index), let pb = sample.imageBuffer { clip[index] = pb }
            index += 1
        }
        guard clip.count == wanted.count else { print("FAIL  footage too short: needs \(wanted.max()! + 1) frames"); return false }
        print("info  footage: \(footage.split(separator: "/").last ?? ""), \(track.nominalFrameRate) fps, game frames taken \(spread * step) frames apart")
    } else {
        starts = Array(stride(from: 10 * step, to: 90 * step, by: 20 * step))
    }
    func frameAt(_ time: Int) -> CVPixelBuffer { isVideo ? clip[time * spread]! : scene.frame(time: time) }

    func psnr(_ a: [UInt8], _ b: [UInt8], rows: Range<Int>) -> Double {
        var sum = 0.0, n = 0
        for i in (rows.lowerBound * frameW * 4)..<(rows.upperBound * frameW * 4) where i % 4 != 3 {
            let d = Double(a[i]) - Double(b[i]); sum += d * d; n += 1
        }
        return sum == 0 ? 99 : 10 * log10(255 * 255 / (sum / Double(n)))
    }
    let hud = 0..<120, picture = 120..<frameH
    func plain(_ frame: CVPixelBuffer) -> [UInt8] { renderer.image(a: frame, b: frame, motion: nil, t: -1).pixels }

    var pass = true
    func check(_ ok: Bool, _ text: String) { print((ok ? "ok    " : "FAIL  ") + text); if !ok { pass = false } }

    // Positions in twelfths of a source interval: quarters, thirds and the midpoint between two frames,
    // then a sixth, a third, a half and a whole interval past the newer one.
    let between = [3, 4, 6, 8, 9], beyond = [14, 16, 18, 24]
    var made = [Int: Double](), baseline = [Int: Double](), hudMade = 0.0, hudBase = 0.0, gpu: [Double] = [], refine: [Double] = [], samples = 0.0
    var moved = 0.0
    let interpolator = try? Interpolator()  // standard mode
    var standardMade = 0.0, standardMs: [Double] = []
    for start in starts {
        let a = frameAt(start), b = frameAt(start + step)
        moved += lumaDifference(a, b)
        guard let motion = estimator.estimate(prev: a, cur: b) else { print("FAIL  motion estimation returned an error"); return false }
        let ia = plain(a), ib = plain(b)
        let began = CACurrentMediaTime()
        if let strips = interpolator?.midpoint(prev: a, cur: b) {
            standardMs.append((CACurrentMediaTime() - began) * 1000)
            standardMade += psnr(renderer.image(strips: strips, prev: a, cur: b), plain(frameAt(start + 6)), rows: picture)
        }
        for offset in between + beyond {
            let want = plain(frameAt(start + offset))
            let got = renderer.image(a: a, b: b, motion: motion, t: Double(offset) / Double(step))
            gpu.append(got.gpuMs)
            refine.append(renderer.lastRefineMs)
            let weight = min(offset, step) * 256 / step  // cross-fade between the frames; past the newer one: hold it
            let base = zip(ia, ib).map { UInt8((Int($0) * (256 - weight) + Int($1) * weight) / 256) }
            made[offset, default: 0] += psnr(got.pixels, want, rows: picture)
            baseline[offset, default: 0] += psnr(base, want, rows: picture)
            if offset == 6 { hudMade += psnr(got.pixels, want, rows: hud); hudBase += psnr(base, want, rows: hud) }
        }
        samples += 1
    }
    func mean(_ values: [Int: Double], _ keys: [Int]) -> Double { keys.map { values[$0]! }.reduce(0, +) / Double(keys.count) / samples }
    let near = [14, 16, 18]
    check(mean(made, between) >= mean(baseline, between) + 3,
          String(format: "between frames (quarters, thirds, half): %.1f dB vs. true frames, plain cross-fade %.1f dB (need +3 dB)", mean(made, between), mean(baseline, between)))
    check(mean(made, near) >= mean(baseline, near) + 3,
          String(format: "predicted up to half an interval ahead: %.1f dB vs. true frames, holding the newest frame %.1f dB (need +3 dB)", mean(made, near), mean(baseline, near)))
    print(String(format: "info  predicted a whole interval ahead: %.1f dB, holding the newest frame %.1f dB", mean(made, [24]), mean(baseline, [24])))
    if standardMs.count == Int(samples) {
        standardMs.sort()  // the first call also loads the model: the median leaves it out
        check(standardMade / samples >= mean(baseline, [6]) + 3 && standardMs[standardMs.count / 2] < 30,
              String(format: "standard mode, the frame halfway: %.1f dB vs. true frames, plain cross-fade %.1f dB (need +3 dB), %.0f ms per source frame (need < 30)",
                     standardMade / samples, mean(baseline, [6]), standardMs[standardMs.count / 2]))
    } else { print("info  standard mode not checked: Apple's interpolation model did not run") }
    if !isVideo {
        print(String(format: "info  static HUD band at the midpoint: %.1f dB, plain cross-fade %.1f dB (static protect \(renderer.protectStatic ? "on" : "off"))", hudMade / samples, hudBase / samples))
    } else {
        print(String(format: "info  change between game frames: %.1f (same scale as --dedup; PS Remote Play gameplay measured 5-13)", moved / samples))
    }

    // Speed at the real cadence: one estimation every 33 ms.
    var times: [Double] = []
    var prev = scene.frame(time: 0)
    for i in 1...40 {
        let cur = scene.frame(time: i * step)
        let t = CACurrentMediaTime()
        _ = estimator.estimate(prev: prev, cur: cur)
        let elapsed = CACurrentMediaTime() - t
        times.append(elapsed * 1000)
        prev = cur
        usleep(UInt32(max(0, 33_333 - elapsed * 1_000_000)))
    }
    times = Array(times.dropFirst(5)).sorted(); gpu.sort()
    // A new frame is on screen at once with the previous motion; this only decides when its own takes over.
    check(times[times.count / 2] < 15, String(format: "motion for one 1440p source frame, both ways and checked: %.1f ms median, %.1f ms worst (once per source frame; need < 15 ms)", times[times.count / 2], times.last!))
    refine.sort(); print(String(format: "info  finer motion, once per source frame: %.2f ms median on the GPU", refine[refine.count / 2]))
    check(gpu[gpu.count / 2] < 4, String(format: "one generated 1440p frame on the GPU: %.2f ms median, %.2f ms worst (once per display refresh, 5.6 ms at 180 Hz; need < 4 ms)", gpu[gpu.count / 2], gpu.last!))

    let same = lumaDifference(scene.frame(time: 40 * step), scene.frame(time: 40 * step))
    let apart = lumaDifference(scene.frame(time: 40 * step), scene.frame(time: 41 * step))
    check(same < 0.4 && apart > 0.4, String(format: "repeat detection: identical frames %.2f, moving frames %.2f (threshold 0.4)", same, apart))
    return pass
}
