import CoreVideo
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// `fg60 artifacts <recording>`: counts what is wrong in generated frames, on real game frames
/// recorded with `--record`, where the true picture is known because it is the next recorded frame.
///
/// Pictures are compared in 16x16 pixel blocks. Two blocks show the same thing when they differ by
/// less than 8 of 255 on average. Every generated block is one of:
/// - **right**: the true picture, at most 2 pixels off,
/// - **near**: the true picture, up to 12 pixels off (a whole thing slightly misplaced),
/// - **plain**: neither, but the same (up to 12 pixels off) as a real frame (the newest one; between
///   two frames either of them): nothing gained, nothing broken. A cross-fade of the two is not plain:
///   where things move it is a double image,
/// - **artifact**: none of these. The picture was changed into something that is neither true nor
///   real: melted, shredded, smeared or far off. This is the number to bring to zero.
///
/// **gain** is the share of blocks that are right or near where no plain picture is: what
/// generating is for. Holding everything still has no artifacts and no gain.
///
/// A 30 fps recording has no true pictures between its frames, so:
/// - prediction is tested a whole interval ahead (frames 0, 1 -> 2), the far end of what the fast
///   mode shows at 17 ms lag,
/// - everything else is tested on every second frame (0, 2 -> 1, 3), which is twice the movement
///   of the real thing: harder than live, the same for every method compared.
func artifactTest(recording path: String, dump: String?, limit: Int, each: Bool, at: ClosedRange<Int>? = nil, crop: [Int]? = nil) -> Bool {
    guard let file = FileHandle(forReadingAtPath: path) else { print("cannot read \(path)"); return false }
    let stats = Stats()
    guard let renderer = try? Renderer(stats: stats), let estimator = try? MotionEstimator() else { print("could not start Metal or motion estimation"); return false }
    let interpolator = try? Interpolator()
    let total = Recording.count(file)
    var arrivals: [Double] = []
    for i in 0..<total {
        file.seek(toFileOffset: UInt64(i * Recording.frameBytes))
        arrivals.append(file.readData(ofLength: 8).withUnsafeBytes { $0.loadUnaligned(as: Double.self) })
    }
    // Five frames in a row, each a frame interval after the one before.
    let usable = (0..<max(0, total - 4)).filter { i in (i..<(i + 4)).allSatisfy { (0.025...0.042).contains(arrivals[$0 + 1] - arrivals[$0]) } }
    var starts = at.map { Array($0).filter(usable.contains) } ?? (usable.count <= limit ? usable : (0..<limit).map { usable[$0 * usable.count / limit] })
    // augen: FG_LIST=a,b,c (starts, each moved to the next usable one), FG_STEP=n (every n-th frame of --at)
    let usableSet = Set(usable)
    if let step = Int(ProcessInfo.processInfo.environment["FG_STEP"] ?? ""), let at, step > 1 {
        starts = stride(from: at.lowerBound, through: at.upperBound, by: step).compactMap { s in (s..<min(s + step, at.upperBound + 1)).first(where: usableSet.contains) }
    }
    if let list = ProcessInfo.processInfo.environment["FG_LIST"] {
        starts = list.split(separator: ",").compactMap { Int($0) }.compactMap { s in (s..<(s + 8)).first(where: usableSet.contains) }
    }
    print("\(total) frames, \(usable.count) places with five evenly spaced frames, testing \(starts.count)")
    guard !starts.isEmpty else { return false }

    let bw = frameW / 16, bh = frameH / 16
    func plain(_ frame: CVPixelBuffer) -> [UInt8] { renderer.image(a: frame, b: frame, motion: nil, t: -1).pixels }

    let blocks = Double((bw - 2) * (bh - 2))
    // FG_RAND=<px>: also the border band (ponytail: measurement, agent rand)
    let randBand = Int(ProcessInfo.processInfo.environment["FG_RAND"] ?? "") ?? 0
    var randTallies: [String: [Double]] = [:]
    struct Tally { var speck = 0.0, pixels = 0.0, noisy = 0.0, counted = 0.0, right = 0.0, near = 0.0, artifact = 0.0, gain = 0.0, lost = 0.0, torn = 0.0, textured = 0.0, worst = -1.0, worstStart = 0, frames = 0.0, any = 0.0 }
    var tallies: [String: Tally] = [:], order: [String] = []
    var worstPictures: [String: (made: [UInt8], truth: [UInt8], kind: [UInt8])] = [:]
    /// `plain`: the pictures that could have been shown without generating anything.
    func score(_ name: String, made: [UInt8], plain: [[UInt8]], truth: [UInt8], start: Int) {
        let (kind, gained) = classify(made: made, truth: truth, plain: plain)
        if tallies[name] == nil { tallies[name] = Tally(); order.append(name) }
        var tally = tallies[name]!
        let artifacts = Double(kind.filter { $0 == 3 }.count), right = Double(kind.filter { $0 == 0 }.count), near = Double(kind.filter { $0 == 1 }.count)
        let gain = Double(gained.filter { $0 }.count)
        tally.right += right; tally.near += near; tally.artifact += artifacts; tally.gain += gain
        let d = detail(made: made, truth: truth, region: crop); tally.lost += Double(d.lost); tally.torn += Double(d.torn); tally.textured += Double(d.textured)
        tally.noisy += Double(d.noisy); tally.counted += Double(d.blocks)
        let sp = speckle(made: made, truth: truth, region: crop); tally.speck += Double(sp.speck); tally.pixels += Double(sp.pixels)
        if let crop, let dump { writeCrop([truth, made, offMask(made: made, truth: truth)], crop, to: dump + "/\(start)_" + name.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: ":", with: "").replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "/", with: "of") + ".png") }
        if artifacts > tally.worst { tally.worst = artifacts; tally.worstStart = start; worstPictures[name] = (made, truth, kind) }
        tally.frames += 1; if artifacts > 0 { tally.any += 1 }
        tallies[name] = tally
        if randBand > 0 {  // FG_RAND: the border band per side (see `bandError`) and lost/torn/noisy in the four strips
            var r = randTallies[name] ?? [Double](repeating: 0, count: 47)
            let e = bandError(made: made, truth: truth, band: randBand)
            for k in 0..<5 { r[3 * k] += e[k].sum; r[3 * k + 1] += Double(e[k].bad); r[3 * k + 2] += Double(e[k].n) }
            let strips = [[0, 0, randBand, frameH], [frameW - randBand, 0, randBand, frameH], [0, 0, frameW, randBand], [0, frameH - randBand, frameW, randBand]]
            for (k, c) in strips.enumerated() { let d = detail(made: made, truth: truth, region: c)
                r[15 + 5 * k] += Double(d.lost); r[16 + 5 * k] += Double(d.torn); r[17 + 5 * k] += Double(d.textured); r[18 + 5 * k] += Double(d.noisy); r[19 + 5 * k] += Double(d.blocks) }
            for k in 5..<9 { r[35 + 3 * (k - 5)] += e[k].sum; r[36 + 3 * (k - 5)] += Double(e[k].bad); r[37 + 3 * (k - 5)] += Double(e[k].n) }
            randTallies[name] = r
            if each { print(String(format: "  %4d  %@  rand mae L %.2f R %.2f T %.2f B %.2f inner %.2f", start, name.padding(toLength: 22, withPad: " ", startingAt: 0),
                                   e[0].sum / Double(max(e[0].n, 1)), e[1].sum / Double(max(e[1].n, 1)), e[2].sum / Double(max(e[2].n, 1)), e[3].sum / Double(max(e[3].n, 1)), e[4].sum / Double(max(e[4].n, 1)))
                             + String(format: "  whole lost %.2f torn %.2f", 100 * Double(d.lost) / Double(max(d.textured, 1)), 100 * Double(d.torn) / Double(max(d.textured, 1)))) }
        }
        if each { print(String(format: "  %4d  %@  artifact %6.2f  right %6.2f  near %6.2f  gain %6.2f", start, name.padding(toLength: 22, withPad: " ", startingAt: 0),
                               artifacts / blocks * 100, right / blocks * 100, near / blocks * 100, gain / blocks * 100)) }
    }

    // FG_ONLY: rows to compute, '|' separated parts of their names (ponytail: speeds up tuning runs)
    let only = ProcessInfo.processInfo.environment["FG_ONLY"]?.split(separator: "|").map(String.init)
    func want(_ name: String) -> Bool { only.map { $0.contains { name.contains($0) } } ?? true }
    var moved = 0.0
    // Differences between frames i and j of the file (kept: the history of `kind` reads the same pairs again and again).
    var spaced: [Int: Double] = [:]
    func spacedDifference(_ i: Int, _ j: Int) -> Double {
        if let d = spaced[i * 8 + (j - i)] { return d }
        let d = lumaDifference(Recording.read(i, from: file).frame, Recording.read(j, from: file).frame); spaced[i * 8 + (j - i)] = d; return d
    }
    renderer.hudAuto = false
    let hudWarm = Int(ProcessInfo.processInfo.environment["FG_HUDWARM"] ?? "") ?? 6
    var warmed: (Int, Int)?
    for start in starts { autoreleasepool {  // augen: every start's frames, pictures and fields freed (14 GB without)
        let f = (0...4).map { Recording.read(start + $0, from: file).frame }, p = f.map(plain)
        moved += lumaDifference(f[0], f[1])
        if each { print(String(format: "  %4d  change %.1f, over two frames %.1f", start, lumaDifference(f[0], f[1]), lumaDifference(f[0], f[2]))) }
        // As live: a pair is moved, a cut or a fade (`PairStats.kind`, with the history of the 8 pairs before). Live sees
        // single steps only: a pair 2 or 3 frames apart is a cut if one of its steps is (its own difference against the
        // doubled motion of 2-step pairs would hide a cut that live finds), else a fade if one of its steps is.
        var kinds: [Int: (Int, Float)] = [:]
        func step(_ a: Int) -> Int {  // the kind live gives the pair (a, a + 1)
            if let k = kinds[a * 16 + a + 1 + 1000] { return k.0 }
            let ps = PairStats(f[a], f[a + 1])
            var hist: [Double] = []
            for j in 0..<8 where start + a - (j + 1) >= 0 { hist.append(spacedDifference(start + a - (j + 1), start + a - j)) }
            hist.sort()
            let r = ps.kind(recent: hist.isEmpty ? 0 : hist[hist.count / 2]); kinds[a * 16 + a + 1 + 1000] = (r, 0)
            if each, r != 0 { print(String(format: "  %4d  pair %d-%d kind %d: difference %.1f histogram %.3f fitted %.2f still %.2f brightness %+.1f recent %.1f", start, a, a + 1, r, ps.difference, ps.histogram, ps.fitted, ps.still, ps.brightness, hist.isEmpty ? 0 : hist[hist.count / 2])) }
            return r
        }
        func kind(_ a: Int, _ b: Int) -> (kind: Int, still: Float) {
            if let k = kinds[a * 16 + b] { return k }
            let steps = (a..<b).map(step)
            let r = (steps.contains(1) ? 1 : steps.contains(2) ? 2 : 0, Float(PairStats(f[a], f[b]).still)); kinds[a * 16 + b] = r
            return r
        }
        func motion(_ a: Int, _ b: Int) -> MotionField? {
            guard kind(a, b).kind == 0, let m = estimator.estimate(prev: f[a], cur: f[b], before: start + a >= b - a ? Recording.read(start + a - (b - a), from: file).frame : nil) else { return nil }
            if m.doubt, PairStats.doubtKind != 0 { kinds[a * 16 + b] = (PairStats.doubtKind, kinds[a * 16 + b]!.1); return nil }
            return m
        }
        // The pair before, as live: for 2x and 3x spacing the same spacing back from frame 0 (nil at the start of the file).
        func before(_ a: Int, _ b: Int) -> (a: CVPixelBuffer, motion: MotionField)? {
            guard b - a > 1, start >= b - a else { return nil }
            let older = Recording.read(start - (b - a), from: file).frame
            return lumaDifference(older, f[a]) < cutThreshold ? estimator.estimate(prev: older, cur: f[a]).map { (older, $0) } : nil
        }
        // The HUD mask is kept over source frames live: warmed up here over the HUDWARM pairs before, at the tested spacing
        // (never with the true frame in between), then the tested pair itself.
        func warm(_ a: Int, _ b: Int, _ m: MotionField) {
            guard Renderer.hud, warmed.map({ $0 != (start, b - a) }) ?? true else { return }
            warmed = (start, b - a); renderer.hudReset()
            for k in stride(from: hudWarm, through: 1, by: -1) where start + a - k * (b - a) >= 0 {
                autoreleasepool {
                    let x = Recording.read(start + a - k * (b - a), from: file).frame, y = Recording.read(start + a - (k - 1) * (b - a), from: file).frame
                    if lumaDifference(x, y) < cutThreshold, let mk = estimator.estimate(prev: x, cur: y) { renderer.hudFeed(a: x, b: y, motion: mk) }
                }
            }
            renderer.hudFeed(a: f[a], b: f[b], motion: m)
        }
        func fast(_ a: Int, _ b: Int, _ m: MotionField?, _ t: Double) -> [UInt8] {
            let k = kind(a, b)
            if m == nil && k.kind == 0 { return p[b] }
            if let m { warm(a, b, m) }
            return renderer.image(a: f[a], b: f[b], motion: m, t: t, before: m == nil ? nil : before(a, b), kind: k.kind, still: k.still).pixels
        }
        if each { print(String(format: "  %4d  kind 0-1 %d, 0-2 %d, still 0-2 %.2f", start, kind(0, 1).kind, kind(0, 2).kind, kind(0, 2).still)) }
        // Real spacing: frames 0, 1 known, 2 is the truth a whole interval ahead.
        let m01 = motion(0, 1)
        if let crop, let m01, ProcessInfo.processInfo.environment["FG_VEC"] != nil {  // ponytail: debug print of the field in the crop
            let cw = frameW / m01.width, ch = frameH / m01.height
            for by in (crop[1] / ch)..<((crop[1] + crop[3]) / ch) {
                print(String(format: "%4d ", by * ch) + (crop[0] / cw..<(crop[0] + crop[2]) / cw).map { bx in let i = by * m01.width + bx
                    return String(format: "%4.0f,%-4.0f%@", Float(m01.vectors[4 * i]), Float(m01.vectors[4 * i + 1]), m01.vectors[4 * i + 2] > 0 ? " " : "?") }.joined(separator: ""))
            }
        }
        if let crop, let m01, ProcessInfo.processInfo.environment["FG_VEC"]?.hasPrefix("dense") == true {  // ponytail: debug print of the finished field
            let two = ProcessInfo.processInfo.environment["FG_VECPAIR"] == "02"
            let d = two ? renderer.debugField(motion(0, 2)!, a: f[0], b: f[2]) : renderer.debugField(m01, a: f[0], b: f[1]), sx = frameW / d.w, sy = frameH / d.h
            let step = Int(ProcessInfo.processInfo.environment["FG_VECSTEP"] ?? "4") ?? 4
            for y in stride(from: crop[1], to: crop[1] + crop[3], by: step) {
                print(String(format: "%4d ", y) + stride(from: crop[0], to: crop[0] + crop[2], by: step).map { x in let i = (y / sy) * d.w + x / sx
                    return String(format: "%3.0f,%-3.0f", Float(d.v[4 * i]) * 2, Float(d.v[4 * i + 1]) * 2) }.joined(separator: " "))
            }
        }
        if want("fast, 1.0 ahead") { score("fast, 1.0 ahead", made: fast(0, 1, m01, 2), plain: [p[1]], truth: p[2], start: start) }
        if let crop, let dump, ProcessInfo.processInfo.environment["FG_LIVEDUMP"] != nil {  // ponytail: the moments shown live, no truth for them
            writeCrop([p[1]] + (ProcessInfo.processInfo.environment["FG_LIVEDUMP"] == "mid" ? [0.5, 1.333] : [1.333, 1.667]).map { fast(0, 1, m01, $0) } + [p[2]], crop, to: dump + "/\(start)_live.png")
        }
        // Double spacing: frames 0, 2 known; 1 is the truth halfway, 3 half an interval ahead.
        let m = motion(0, 2), between = [p[0], p[2]]
        if want("2x: fast, halfway") { score("2x: fast, halfway", made: fast(0, 2, m, 0.5), plain: between, truth: p[1], start: start) }
        if m != nil, want("2x: standard, halfway"), let strips = interpolator?.midpoint(prev: f[0], cur: f[2]) {
            if want("2x: standard, halfway") { score("2x: standard, halfway", made: renderer.image(strips: strips, prev: f[0], cur: f[2]), plain: between, truth: p[1], start: start) }
        }
        // augen: per-block maps for region analysis (FG_MAPS=dir): 2x against the truth, and the live picture
        // (one step, t = 0.5) checked like `fg60 inspect` (every block found in one piece in one of the two frames).
        if let maps = ProcessInfo.processInfo.environment["FG_MAPS"] { autoreleasepool {
            try? FileManager.default.createDirectory(atPath: maps, withIntermediateDirectories: true)
            var out = Data()
            func put<T>(_ a: [T]) { a.withUnsafeBufferPointer { out.append(Data(buffer: $0)) } }
            let made2 = fast(0, 2, m, 0.5)
            let lt = luma(p[1]), lm = luma(made2), l0 = luma(p[0]), l2 = luma(p[2])
            let offM = augenOff(lm, lt), off0 = augenOff(l0, lt), off2 = augenOff(l2, lt)
            let madM = augenMad(lm, lt), mad0 = augenMad(l0, lt), mad2 = augenMad(l2, lt)
            let k2 = classify(made: made2, truth: p[1], plain: between).kind
            let head: [Int32] = [1, Int32(frameW / 16), Int32(frameH / 16), Int32(m?.width ?? 0), Int32(m?.height ?? 0), Int32(m01?.width ?? 0), Int32(m01?.height ?? 0), Int32(kind(0, 2).kind), Int32(kind(0, 1).kind)]
            put(head)
            put(k2); put(offM); put(off0); put(off2); put(madM); put(mad0); put(mad2)
            put(m?.vectors ?? []); put(m01?.vectors ?? [])
            // live: the picture between frames 0 and 1, and frame 1 itself against 0 and 2 (what the check finds where nothing is wrong)
            let mid = fast(0, 1, m01, 0.5)
            let lb0 = lumaBuffer(p[0]), lb1 = lumaBuffer(p[1]), lb2 = lumaBuffer(p[2]), lmid = lumaBuffer(mid), lm2 = lumaBuffer(made2)
            func flags(_ pic: CVPixelBuffer, _ x: CVPixelBuffer, _ y: CVPixelBuffer) -> [UInt8] {
                guard let judge = augenJudge, let fx = judge.estimate(prev: x, cur: pic), let fy = judge.estimate(prev: y, cur: pic) else { return [] }
                let bx = judge.residuals(fx, prev: x, cur: pic), by = judge.residuals(fy, prev: y, cur: pic)
                let sx = judge.residuals(fx, prev: x, cur: pic, shift: 8), sy = judge.residuals(fy, prev: y, cur: pic, shift: 8)
                return (0..<bx.count).map { i in UInt8((bx[i] >= 12 && by[i] >= 12 ? 1 : 0) | (sx[i] >= 12 && sy[i] >= 12 ? 2 : 0)) }
            }
            let fl = flags(lmid, lb0, lb1), fr = flags(lb1, lb0, lb2), f2 = flags(lm2, lb0, lb2)
            put([Int32(fl.count), Int32(fr.count), Int32(f2.count)]); put(fl); put(fr); put(f2)
            let lmd = luma(mid); put(augenMad(lmd, l0)); put(augenMad(lmd, luma(p[1])))
            try? out.write(to: URL(fileURLWithPath: maps + "/\(start).bin"))
            if ProcessInfo.processInfo.environment["FG_MAPSIMG"] != nil {
                // half size: truth | 2x made | live mid, for looking
                augenHalf([p[1], made2, mid, p[0]], to: maps + "/\(start).jpg")
            }
        } }
        if want("2x: fast, 0.5 ahead") { score("2x: fast, 0.5 ahead", made: fast(0, 2, m, 1.5), plain: [p[2]], truth: p[3], start: start) }
        if want("2x: hold, 0.5 ahead") { score("2x: hold, 0.5 ahead", made: p[2], plain: [p[2]], truth: p[3], start: start) }  // reference: no prediction
        // Triple spacing, the moments shown live at 90 fps and lag 40 (2/3 between, the real frame, 1/3 ahead), with three times the motion.
        let m3 = motion(0, 3)
        if want("3x: fast, 1/3 between") { score("3x: fast, 1/3 between", made: fast(0, 3, m3, 1.0 / 3), plain: [p[0], p[3]], truth: p[1], start: start) }
        if want("3x: fast, 2/3 between") { score("3x: fast, 2/3 between", made: fast(0, 3, m3, 2.0 / 3), plain: [p[0], p[3]], truth: p[2], start: start) }
        if want("3x: fast, 1/3 ahead") { score("3x: fast, 1/3 ahead", made: fast(0, 3, m3, 4.0 / 3), plain: [p[3]], truth: p[4], start: start) }
    } }
    print(String(format: "change between frames: %.1f (same scale as --dedup)", moved / Double(starts.count)))
    print("in % of the picture, mean over the frames tested")
    for name in order {
        let t = tallies[name]!
        func pct(_ v: Double) -> String { String(format: "%6.3f", 100 * v / t.frames / blocks) }
        print(name.padding(toLength: 24, withPad: " ", startingAt: 0) + "artifact \(pct(t.artifact))   right \(pct(t.right))   near \(pct(t.near))   gain \(pct(t.gain))"
              + String(format: "   detail lost %5.2f %%  torn %5.2f %%  noisy %5.2f %%  speck %6.3f %%", 100 * t.lost / max(t.textured, 1), 100 * t.torn / max(t.textured, 1), 100 * t.noisy / max(t.counted, 1), 100 * t.speck / max(t.pixels, 1))
              + String(format: "   worst frame %.2f %% artifact (at %d)   frames with any %.0f %%", 100 * t.worst / blocks, t.worstStart, 100 * t.any / t.frames))
    }

    for name in order where randTallies[name] != nil {
        let r = randTallies[name]!
        func side(_ k: Int) -> String { String(format: "mae %5.2f bad %5.2f %%", r[3 * k] / max(r[3 * k + 2], 1), 100 * r[3 * k + 1] / max(r[3 * k + 2], 1)) }
        var band = (sum: 0.0, bad: 0.0, n: 0.0), det = [0.0, 0.0, 0.0, 0.0, 0.0]
        for k in 0..<4 { band.sum += r[3 * k]; band.bad += r[3 * k + 1]; band.n += r[3 * k + 2]; for j in 0..<5 { det[j] += r[15 + 5 * k + j] } }
        print("rand \(randBand) " + name.padding(toLength: 22, withPad: " ", startingAt: 0)
              + String(format: "band mae %5.2f bad %5.2f %%  lost %5.2f torn %5.2f noisy %5.2f %%", band.sum / max(band.n, 1), 100 * band.bad / max(band.n, 1),
                       100 * det[0] / max(det[2], 1), 100 * det[1] / max(det[2], 1), 100 * det[3] / max(det[4], 1))
              + "  | L " + side(0) + "  R " + side(1) + "  T " + side(2) + "  B " + side(3) + "  | inner " + side(4))
        var prof = "randprof " + name.padding(toLength: 22, withPad: " ", startingAt: 0)
        let bins = ["0-8", "8-24", "24-48", "48-96"]
        for k in 0..<4 {
            let n: Double = max(r[37 + 3 * k], 1), mae: Double = r[35 + 3 * k] / n, bad: Double = 100 * r[36 + 3 * k] / n
            prof += String(format: "%@ mae %5.2f bad %5.2f %%  ", bins[k], mae, bad)
        }
        print(prof)
    }

    // The worst frame of each method: generated | true | generated with its blocks marked, cut out where most artifacts are.
    if let dump {
        try? FileManager.default.createDirectory(atPath: dump, withIntermediateDirectories: true)
        let cw = 800, ch = 448
        for (name, p) in worstPictures {
            var best = (count: -1, x: 0, y: 0)
            for y in stride(from: 0, through: frameH - ch, by: 32) { for x in stride(from: 0, through: frameW - cw, by: 32) {
                var n = 0
                for by in (y / 16)..<((y + ch) / 16) { for bx in (x / 16)..<((x + cw) / 16) where p.kind[by * bw + bx] == 3 { n += 1 } }
                if n > best.count { best = (n, x, y) }
            } }
            var out = [UInt8](repeating: 255, count: 3 * cw * ch * 4)
            for y in 0..<ch { for x in 0..<cw {
                let s = ((best.y + y) * frameW + best.x + x) * 4, block = ((best.y + y) / 16) * bw + (best.x + x) / 16
                // Marked: artifacts red, plain blocks a little blue, near ones a little green.
                let k = p.kind[block], tint = k == 3 ? 0.5 : k == 0 ? 0.0 : 0.2, red = k == 3 ? 2 : k == 1 ? 1 : 0
                for c in 0..<3 {
                    out[(y * 3 * cw + x) * 4 + c] = p.made[s + c]
                    out[(y * 3 * cw + cw + x) * 4 + c] = p.truth[s + c]
                    out[(y * 3 * cw + 2 * cw + x) * 4 + c] = UInt8(Double(p.made[s + c]) * (1 - tint) + (c == red ? 255 : 0) * tint)
                }
            } }
            let context = CGContext(data: &out, width: 3 * cw, height: ch, bitsPerComponent: 8, bytesPerRow: 3 * cw * 4, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
            let file = dump + "/" + name.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: ":", with: "").replacingOccurrences(of: ",", with: "").replacingOccurrences(of: "/", with: "of") + ".png"
            let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: file) as CFURL, UTType.png.identifier as CFString, 1, nil)!
            CGImageDestinationAddImage(dest, context.makeImage()!, nil)
            CGImageDestinationFinalize(dest)
        }
        print("worst frames (generated | true | marked) in \(dump)")
    }
    return true
}

/// Luma (0-255) of a BGRA picture.
private let lumaPool = makePool(width: frameW, height: frameH)

/// Fine detail (leaves, logos, text, bricks): per 16x16 block where the truth has texture, the picture's
/// high-pass (luma minus its 3x3 mean) against the truth's, best of no shift and one pixel each way.
/// Correlating less than 0.5: smudged, shredded or doubled. The block test above misses this: it allows
/// 12 px and judges the mean difference, which fine texture barely moves.
/// Torn: even at the best of those shifts, 4 or more pixels off by more than 64 of 255 in luma: a piece
/// missing, doubled or out of place, where softening alone stays far below that.
func detail(made: [UInt8], truth: [UInt8], region: [Int]? = nil) -> (lost: Int, torn: Int, textured: Int, noisy: Int, blocks: Int) {
    func highpass(_ l: [UInt8]) -> [Float] {
        var h = [Float](repeating: 0, count: l.count)
        h.withUnsafeMutableBufferPointer { h in l.withUnsafeBufferPointer { l in
            DispatchQueue.concurrentPerform(iterations: frameH - 2) { y0 in
                let y = y0 + 1
                for x in 1..<(frameW - 1) {
                    var sum = 0
                    for j in -1...1 { let r = (y + j) * frameW + x; sum += Int(l[r - 1]) + Int(l[r]) + Int(l[r + 1]) }
                    h[y * frameW + x] = Float(l[y * frameW + x]) - Float(sum) / 9
                }
            }
        } }
        return h
    }
    let env = ProcessInfo.processInfo.environment, B = Int(env["FG_DB"] ?? "") ?? 8, limit = Float(env["FG_CORR"] ?? "") ?? 0.7  // ponytail: knobs while calibrating
    let lm = luma(made), lt = luma(truth)
    let hm = highpass(lm), ht = highpass(lt), bw = frameW / B, bh = frameH / B
    var torn = [Bool](repeating: false, count: bw * bh)
    var lost = [Bool](repeating: false, count: bw * bh), textured = [Bool](repeating: false, count: bw * bh)
    // Noisy: fine detail in the made picture that the truth does not explain, at the best one-pixel shift (high-pass of
    // `made` minus its projection onto the truth's high-pass). Blur does not count, sharp wrong detail does: the thin
    // rim of noise around moving things. A block is noisy above 5 of 255 rms of such detail.
    var noisy = [Bool](repeating: false, count: bw * bh), counted = [Bool](repeating: false, count: bw * bh)
    noisy.withUnsafeMutableBufferPointer { noisy in counted.withUnsafeMutableBufferPointer { counted in
    torn.withUnsafeMutableBufferPointer { torn in lost.withUnsafeMutableBufferPointer { lost in textured.withUnsafeMutableBufferPointer { textured in
        DispatchQueue.concurrentPerform(iterations: bh - 2) { by0 in
            let by = by0 + 1
            for bx in 1..<(bw - 1) {
                if let r = region, !(bx * B >= r[0] && bx * B + B <= r[0] + r[2] && by * B >= r[1] && by * B + B <= r[1] + r[3]) { continue }
                var tt: Float = 0
                for y in (by * B)..<(by * B + B) { for x in (bx * B)..<(bx * B + B) { tt += ht[y * frameW + x] * ht[y * frameW + x] } }
                counted[by * bw + bx] = true
                var spurious = Float.infinity
                for (dx, dy) in [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)] {
                    var mt: Float = 0, mm: Float = 0
                    for y in (by * B)..<(by * B + B) { for x in (bx * B)..<(bx * B + B) {
                        let m = hm[(y + dy) * frameW + x + dx]; mt += m * ht[y * frameW + x]; mm += m * m
                    } }
                    spurious = min(spurious, mm - (tt > 0 ? max(mt, 0) * max(mt, 0) / tt : 0))
                }
                noisy[by * bw + bx] = spurious / Float(B * B) > 25
                guard tt / Float(B * B) > 36 else { continue }  // rms high-pass above 6 of 255
                textured[by * bw + bx] = true
                var best: Float = -1, fewest = Int.max
                for (dx, dy) in [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)] {
                    var off = 0
                    for y in (by * B)..<(by * B + B) { for x in (bx * B)..<(bx * B + B) where abs(Int(lm[(y + dy) * frameW + x + dx]) - Int(lt[y * frameW + x])) > 64 { off += 1 } }
                    fewest = min(fewest, off)
                    var mt: Float = 0, mm: Float = 0
                    for y in (by * B)..<(by * B + B) { for x in (bx * B)..<(bx * B + B) {
                        let m = hm[(y + dy) * frameW + x + dx]; mt += m * ht[y * frameW + x]; mm += m * m
                    } }
                    best = max(best, mt / max(sqrt(mm * tt), 1e-6))
                }
                lost[by * bw + bx] = best < limit
                torn[by * bw + bx] = fewest >= 4
            }
        }
    } } } } }
    return (lost.filter { $0 }.count, torn.filter { $0 }.count, textured.filter { $0 }.count, noisy.filter { $0 }.count, counted.filter { $0 }.count)
}

/// Speckle: isolated pixels, off their own 3x3 median by more than 20 of 255 in luma, where the truth has no
/// such outlier anywhere in that 3x3 (so a one-pixel shift of real fine detail does not count). The salt and
/// pepper of hard per-pixel choices along moving edges, which `torn` (64 of 255, 4 px a block) does not see.
func speckle(made: [UInt8], truth: [UInt8], region: [Int]? = nil) -> (speck: Int, pixels: Int) {
    let r = region ?? [0, 0, frameW, frameH], x0 = max(r[0], 2), x1 = min(r[0] + r[2], frameW - 2), y0 = max(r[1], 2), y1 = min(r[1] + r[3], frameH - 2)
    guard x1 > x0, y1 > y0 else { return (0, 0) }
    // |pixel - median of its 3x3|, for rows y0-1 ..< y1+1
    func deviation(_ bgra: [UInt8]) -> [UInt8] {
        let l = luma(bgra)
        var out = [UInt8](repeating: 0, count: frameW * frameH)
        l.withUnsafeBufferPointer { l in out.withUnsafeMutableBufferPointer { out in
            DispatchQueue.concurrentPerform(iterations: y1 - y0 + 2) { j in
                let y = y0 - 1 + j
                var v = [Int](repeating: 0, count: 9)
                for x in (x0 - 1)..<(x1 + 1) {
                    var k = 0
                    for b in -1...1 { for a in -1...1 { v[k] = Int(l[(y + b) * frameW + x + a]); k += 1 } }
                    v.sort(); out[y * frameW + x] = UInt8(min(255, abs(Int(l[y * frameW + x]) - v[4])))
                }
            }
        } }
        return out
    }
    let dm = deviation(made), dt = deviation(truth)
    var rows = [Int](repeating: 0, count: y1 - y0)
    dm.withUnsafeBufferPointer { dm in dt.withUnsafeBufferPointer { dt in rows.withUnsafeMutableBufferPointer { rows in
        DispatchQueue.concurrentPerform(iterations: y1 - y0) { j in
            let y = y0 + j; var n = 0
            for x in x0..<x1 where dm[y * frameW + x] > 20 {
                var clean = true
                for b in -1...1 { for a in -1...1 where dt[(y + b) * frameW + x + a] > 10 { clean = false } }
                if clean { n += 1 }
            }
            rows[j] = n
        }
    } } }
    return (rows.reduce(0, +), (x1 - x0) * (y1 - y0))
}

/// White where `made` is off by more than 64 of 255 in luma even at the best one-pixel shift (what `torn` counts).
func offMask(made: [UInt8], truth: [UInt8]) -> [UInt8] {
    let lm = luma(made), lt = luma(truth)
    var out = [UInt8](repeating: 0, count: frameW * frameH * 4)
    for y in 1..<(frameH - 1) { for x in 1..<(frameW - 1) {
        let t = Int(lt[y * frameW + x])
        let off = [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)].map { abs(Int(lm[(y + $0.1) * frameW + x + $0.0]) - t) }.min()! > 64
        if off { for c in 0..<3 { out[(y * frameW + x) * 4 + c] = 255 } }
        out[(y * frameW + x) * 4 + 3] = 255
    } }
    return out
}

/// The same region of several pictures side by side, full size, as PNG.
func writeCrop(_ pictures: [[UInt8]], _ c: [Int], to path: String) {
    let (x0, y0, w, h) = (c[0], c[1], c[2], c[3]), n = pictures.count
    var out = [UInt8](repeating: 0, count: n * w * h * 4)
    for (k, p) in pictures.enumerated() { for y in 0..<h { for x in 0..<w {
        let s = ((y0 + y) * frameW + x0 + x) * 4, o = (y * n * w + k * w + x) * 4
        out[o] = p[s]; out[o + 1] = p[s + 1]; out[o + 2] = p[s + 2]; out[o + 3] = 255
    } } }
    let context = CGContext(data: &out, width: n * w, height: h, bitsPerComponent: 8, bytesPerRow: n * w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, context.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
}

/// A picture's luma as a source frame (grey), for motion estimation between output pictures.
func lumaBuffer(_ bgra: [UInt8]) -> CVPixelBuffer {
    let pb = newBuffer(lumaPool), l = luma(bgra)
    CVPixelBufferLockBaseAddress(pb, [])
    let yp = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), yr = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
    let cp = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self), cr = CVPixelBufferGetBytesPerRowOfPlane(pb, 1)
    l.withUnsafeBufferPointer { src in for y in 0..<frameH { memcpy(yp + y * yr, src.baseAddress! + y * frameW, frameW) } }
    for y in 0..<(frameH / 2) { memset(cp + y * cr, 128, frameW) }
    CVPixelBufferUnlockBaseAddress(pb, [])
    return pb
}

/// Where a generated picture's blocks are against the truth: mean distance (px) and share more than 2 px off
/// (what shows as a jump when the next picture is right again).
func misplacement(made: [UInt8], truth: [UInt8], judge: MotionEstimator) -> (off: Double, far: Double)? {
    guard let f = judge.estimate(prev: lumaBuffer(truth), cur: lumaBuffer(made)) else { return nil }
    let n = f.width * f.height
    var off = 0.0, far = 0
    for i in 0..<n { let d = Double(hypot(Float(f.vectors[4 * i]), Float(f.vectors[4 * i + 1]))); off += d; if d > 2 { far += 1 } }
    return (off / Double(n), Double(far) / Double(n))
}

func luma(_ bgra: [UInt8]) -> [UInt8] {
    var out = [UInt8](repeating: 0, count: frameW * frameH)
    bgra.withUnsafeBufferPointer { p in
        for i in 0..<(frameW * frameH) {
            let b = Int(p[4 * i]), g = Int(p[4 * i + 1]), r = Int(p[4 * i + 2])
            out[i] = UInt8((29 * b + 150 * g + 77 * r) >> 8)
        }
    }
    return out
}

/// Whether block (bx, by) of luma picture `g` shows the same as `t` with `t` up to `reach` pixels off:
/// less than 8 of 255 apart on average.
private func same(_ g: UnsafeBufferPointer<UInt8>, _ t: UnsafeBufferPointer<UInt8>, _ bx: Int, _ by: Int, reach: Int) -> Bool {
    let level = 8 * 64  // per block: 64 samples (every second pixel and row)
    for dy in stride(from: -reach, through: reach, by: reach > 2 ? 2 : 1) { for dx in stride(from: -reach, through: reach, by: reach > 2 ? 2 : 1) {
        var sum = 0
        for y in stride(from: 0, to: 16, by: 2) {
            let gi = (by * 16 + y) * frameW + bx * 16, ti = gi + dy * frameW + dx
            for x in stride(from: 0, to: 16, by: 2) { sum += abs(Int(g[gi + x]) - Int(t[ti + x])) }
            if sum > level { break }
        }
        if sum <= level { return true }
    } }
    return false
}

/// Each 16x16 block of BGRA picture `made` against the truth: 0 right, 1 near, 2 plain, 3 artifact (see
/// `artifactTest`), and whether it is right or near where none of the `plain` pictures is (gain).
/// The border ring is not judged (plain).
func classify(made: [UInt8], truth: [UInt8], plain: [[UInt8]]) -> (kind: [UInt8], gained: [Bool]) {
    let bw = frameW / 16, bh = frameH / 16
    let g = luma(made), t = luma(truth), ps = plain.map(luma)
    var kind = [UInt8](repeating: 2, count: bw * bh), gained = [Bool](repeating: false, count: bw * bh)
    g.withUnsafeBufferPointer { g in t.withUnsafeBufferPointer { t in kind.withUnsafeMutableBufferPointer { kind in gained.withUnsafeMutableBufferPointer { gained in
        DispatchQueue.concurrentPerform(iterations: bh - 2) { row in
            let by = row + 1
            for bx in 1..<(bw - 1) {
                let reach = same(g, t, bx, by, reach: 2) ? 2 : same(g, t, bx, by, reach: 12) ? 12 : 0
                if reach > 0 {
                    kind[by * bw + bx] = reach == 2 ? 0 : 1
                    gained[by * bw + bx] = !ps.contains { p in p.withUnsafeBufferPointer { same($0, t, bx, by, reach: reach) } }
                } else {
                    kind[by * bw + bx] = ps.contains { p in p.withUnsafeBufferPointer { same(g, $0, bx, by, reach: 2) || same(g, $0, bx, by, reach: 12) } } ? 2 : 3
                }
            }
        }
    } } } }
    return (kind, gained)
}


// augen: helpers for FG_MAPS
let augenJudge = try? MotionEstimator(checked: false)
/// Per 16x16 block: pixels more than 64 of 255 off at the best one-pixel shift (as `offMask`).
func augenOff(_ lm: [UInt8], _ lt: [UInt8]) -> [UInt16] {
    let bw = frameW / 16, bh = frameH / 16
    var out = [UInt16](repeating: 0, count: bw * bh)
    lm.withUnsafeBufferPointer { lm in lt.withUnsafeBufferPointer { lt in out.withUnsafeMutableBufferPointer { out in
        DispatchQueue.concurrentPerform(iterations: bh) { by in
            for bx in 0..<bw {
                var n = 0
                for y in max(by * 16, 1)..<min(by * 16 + 16, frameH - 1) { for x in max(bx * 16, 1)..<min(bx * 16 + 16, frameW - 1) {
                    let t = Int(lt[y * frameW + x]), i = y * frameW + x
                    if abs(Int(lm[i]) - t) > 64 && abs(Int(lm[i + 1]) - t) > 64 && abs(Int(lm[i - 1]) - t) > 64 && abs(Int(lm[i + frameW]) - t) > 64 && abs(Int(lm[i - frameW]) - t) > 64 { n += 1 }
                } }
                out[by * bw + bx] = UInt16(n)
            }
        }
    } } }
    return out
}
/// Per 16x16 block: mean absolute luma difference, capped at 255.
func augenMad(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
    let bw = frameW / 16, bh = frameH / 16
    var out = [UInt8](repeating: 0, count: bw * bh)
    a.withUnsafeBufferPointer { a in b.withUnsafeBufferPointer { b in out.withUnsafeMutableBufferPointer { out in
        DispatchQueue.concurrentPerform(iterations: bh) { by in
            for bx in 0..<bw {
                var s = 0
                for y in (by * 16)..<(by * 16 + 16) { for x in (bx * 16)..<(bx * 16 + 16) { s += abs(Int(a[y * frameW + x]) - Int(b[y * frameW + x])) } }
                out[by * bw + bx] = UInt8(min(255, s / 256))
            }
        }
    } } }
    return out
}
/// Several BGRA pictures at half size side by side (2 x 2), as PNG.
func augenHalf(_ pictures: [[UInt8]], to path: String) {
    let w = frameW / 2, h = frameH / 2, cols = 2, rows = (pictures.count + 1) / 2
    var out = [UInt8](repeating: 0, count: cols * w * rows * h * 4)
    for (k, p) in pictures.enumerated() {
        let ox = (k % cols) * w, oy = (k / cols) * h
        for y in 0..<h { for x in 0..<w {
            let s = (2 * y * frameW + 2 * x) * 4, o = ((oy + y) * cols * w + ox + x) * 4
            out[o] = p[s]; out[o + 1] = p[s + 1]; out[o + 2] = p[s + 2]; out[o + 3] = 255
        } }
    }
    let context = CGContext(data: &out, width: cols * w, height: rows * h, bitsPerComponent: 8, bytesPerRow: cols * w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, context.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
    CGImageDestinationFinalize(dest)
}

/// FG_RAND (ponytail: measurement, agent rand): the picture's border band, `band` px from each edge, against the truth. Per 8x8 block the
/// mean |luma| difference at the best of five 1-px shifts, the outermost blocks too (`detail` and `classify` skip them); bad: above 12
/// of 255. Sides 0 left, 1 right, 2 top, 3 bottom (corner blocks in both), 4 the rest of the picture.
func bandError(made: [UInt8], truth: [UInt8], band: Int) -> [(sum: Double, bad: Int, n: Int)] {
    let lm = luma(made), lt = luma(truth), B = 8, bw = frameW / B, bh = frameH / B
    var err = [Float](repeating: 0, count: bw * bh)
    err.withUnsafeMutableBufferPointer { err in lm.withUnsafeBufferPointer { m in lt.withUnsafeBufferPointer { t in
        DispatchQueue.concurrentPerform(iterations: bh) { by in
            for bx in 0..<bw {
                var best = Int.max
                for (dx, dy) in [(0, 0), (1, 0), (-1, 0), (0, 1), (0, -1)] {
                    var s = 0
                    for y in (by * B)..<(by * B + B) {
                        let yy = min(max(y + dy, 0), frameH - 1)
                        for x in (bx * B)..<(bx * B + B) { let xx = min(max(x + dx, 0), frameW - 1); s += abs(Int(m[yy * frameW + xx]) - Int(t[y * frameW + x])) }
                    }
                    best = min(best, s)
                }
                err[by * bw + bx] = Float(best) / Float(B * B)
            }
        }
    } } }
    var out = [(sum: Double, bad: Int, n: Int)](repeating: (0, 0, 0), count: 9)
    for by in 0..<bh { for bx in 0..<bw {
        let e = err[by * bw + bx], x0 = bx * B, y0 = by * B
        let sides = [x0 < band, x0 + B > frameW - band, y0 < band, y0 + B > frameH - band]
        for k in 0..<4 where sides[k] { out[k].sum += Double(e); out[k].n += 1; if e > 12 { out[k].bad += 1 } }
        if !sides.contains(true) { out[4].sum += Double(e); out[4].n += 1; if e > 12 { out[4].bad += 1 } }
        // 5-8: by distance to the nearest edge, 0-8, 8-24, 24-48, 48-96 px (where the clamped streaks are: the outermost px)
        let dist = min(min(x0, frameW - x0 - B), min(y0, frameH - y0 - B)), k = dist < 8 ? 5 : dist < 24 ? 6 : dist < 48 ? 7 : dist < 96 ? 8 : -1
        if k > 0 { out[k].sum += Double(e); out[k].n += 1; if e > 12 { out[k].bad += 1 } }
    } }
    return out
}
