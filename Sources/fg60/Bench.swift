import CoreVideo
import Foundation
import QuartzCore

/// `fg60 bench <recording>`: the fast mode's cost per source pair on recorded frames, offscreen and repeatable:
/// motion (Apple's flow and its check, wall time as live), the field chain on the GPU, and one output picture on the GPU
/// (three per pair at 90 fps). Medians and 90th percentiles over the pairs.
func bench(recording path: String, pairs: Int, from: Int = 0) -> Bool {
    guard let file = FileHandle(forReadingAtPath: path) else { print("cannot read \(path)"); return false }
    let stats = Stats()
    let renderer: Renderer; do { renderer = try Renderer(stats: stats) } catch { print("could not start Metal: \(error)"); return false }
    guard let estimator = try? MotionEstimator() else { print("could not start motion estimation"); return false }
    let n = min(pairs, Recording.count(file) - 1 - from)
    var motion = [Double](), chain = [Double](), picture = [Double]()
    AppleFlow.record = true
    var prev = Recording.read(from, from: file).frame
    var chainAt: [(Int, Double)] = []
    for i in 1...n {
        let cur = Recording.read(from + i, from: file).frame
        let t0 = CACurrentMediaTime()
        let field = estimator.estimate(prev: prev, cur: cur)
        let t1 = CACurrentMediaTime()
        if i > 3 { motion.append((t1 - t0) * 1000) }  // the first pairs warm the model up
        for t in ProcessInfo.processInfo.environment["FG_FLOWONLY"] == nil && ProcessInfo.processInfo.environment["FG_HUDPROF"] == nil ? [1.0 / 3, 2.0 / 3] : [] {  // ponytail: FG_FLOWONLY, motion alone (GPU vs ANE check)
            let r = renderer.image(a: prev, b: cur, motion: field, t: t)
            if i > 3 { picture.append(r.gpuMs); if t < 0.5 { chain.append(renderer.lastRefineMs); chainAt.append((from + i, renderer.lastRefineMs)) } }
        }
        if ProcessInfo.processInfo.environment["FG_HUDPROF"] != nil, let field { renderer.profileHud(a: prev, b: cur, motion: field) }  // ponytail: dev
        prev = cur
    }
    for (k, v) in renderer.hudProf.sorted(by: { $0.key < $1.key }) { let s = v.dropFirst(3).sorted(); print(String(format: "hudprof %@ median %.3f p90 %.3f ms", k, s[s.count / 2], s[s.count * 9 / 10])) }
    func line(_ name: String, _ v: [Double]) -> String {
        let s = v.sorted(); return String(format: "%@ median %.2f p90 %.2f ms", name, s[s.count / 2], s[s.count * 9 / 10])
    }
    let flows = AppleFlow.timing.dropFirst(3)
    if !flows.isEmpty { print(line("  flow input conversion", flows.map(\.convert)) + "  |  " + line("flow model", flows.map(\.model))) }
    if chain.isEmpty { print(line("motion (flow + check)", motion)); return true }
    if ProcessInfo.processInfo.environment["FG_BENCHEACH"] != nil { for (k, c) in chainAt { print(String(format: "pair %d chain %.2f", k, c)) } }
    print(line("motion (flow + check)", motion) + "  |  " + line("field chain gpu", chain) + "  |  " + line("picture gpu", picture))
    return true
}
