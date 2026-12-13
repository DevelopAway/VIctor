import CoreVideo
import Foundation
import AppKit
import Metal
import QuartzCore

/// The numbers behind `Stats.report`'s text, for the control window (nil: nothing measured in that second).
struct StatsNumbers {
    var game = 0.0, out = 0.0, capture = 0.0
    var punkt: Double?, used: Double?, real: Double?, motion: Double?, lead: Double?, age: Double?
    /// Medians of `Stats.stage` samples by name (ms).
    var stages: [String: Double] = [:]
}

final class Stats {
    private let lock = NSLock()
    private var counts: [String: Int] = [:]
    private var motionMs: [Double] = [], ageMs: [Double] = [], leadMs: [Double] = [], realMs: [Double] = [], usedMs: [Double] = []
    private var shownTimes: [Double] = [], lastShown = 0.0  // when the display reported showing each frame
    private(set) var dupMax = 0.0, uniqueMin = Double.infinity
    var targetFrameMs = 16.7  // set with the mode
    /// The display's refresh (ms), set with the display. 120 fps on 180 Hz can only alternate 1 and 2 refreshes (5.6 / 11.1 ms):
    /// both count as on time there, never 8.3 ms itself. 0: unknown, the target alone counts.
    var refreshMs = 0.0
    func onTime(_ gap: Double, target: Double) -> Bool {
        guard refreshMs > 0 else { return abs(gap - target) < 1.5 }
        let k = target / refreshMs
        return [k.rounded(.down), k.rounded(.up)].contains { abs(gap - max($0, 1) * refreshMs) < 1.5 }
    }
    /// Capture card: the largest block change of a frame taken as a repeat, and frames only the block rule took as new.
    private var dupBlockMax = 0.0, dupHitsMax = 0.0
    func blocks(_ change: Double, hits: Double, duplicate: Bool, rescued: Bool) {
        lock.lock(); if duplicate { dupBlockMax = max(dupBlockMax, change); dupHitsMax = max(dupHitsMax, hits) }; if rescued { counts["blockNew", default: 0] += 1 }; lock.unlock()
    }
    private var stageMs: [String: [Double]] = [:]
    /// Display times again, for the control window's frame-time graph: drained by `drainFrames`, not by `report`.
    var keepFrames = false
    private var framesShown: [Double] = [], framesLast = 0.0
    private var stallTimes: [Double] = [], jumpTimes: [Double] = []  // S27: stalls and jumps of the last 60 s
    private var hudShown: [Double] = []  // display times of the last seconds, for the Glas display's Takt strip (not drained)
    /// Display times (s, sorted) of the last pictures shown, newest last.
    func recentShown() -> [Double] { lock.lock(); defer { lock.unlock() }; return hudShown.sorted() }

    /// The picture had to stop because the next frame was not there yet (`card`) or its motion not ready: a visible stall.
    func stall(card: Bool) {
        let now = CACurrentMediaTime()
        lock.lock(); counts[card ? "stallCard" : "stallField", default: 0] += 1; stallTimes.append(now); stallTimes.removeAll { now - $0 > 60 }; lock.unlock()
    }
    /// Stalls and jumps of the last minute (the Glas display's „Hänger/min“).
    var lastMinute: Int {
        let now = CACurrentMediaTime()
        lock.lock(); defer { lock.unlock() }
        return stallTimes.filter { now - $0 < 60 }.count + jumpTimes.filter { now - $0 < 60 }.count
    }
    /// The moment shown moved by more than 2 ms more or less than the display time between two pictures: the content jumped.
    func jump() {
        let now = CACurrentMediaTime()
        lock.lock(); counts["jump", default: 0] += 1; jumpTimes.append(now); jumpTimes.removeAll { now - $0 > 60 }; lock.unlock()
    }

    /// A per-stage time (ms) for the control window (GPU ms of a command buffer, the flow's input conversion, ...).
    func stage(_ key: String, _ ms: Double) { lock.lock(); stageMs[key, default: []].append(ms); lock.unlock() }
    /// Gaps (ms) between pictures shown on the display since the last call, in order.
    func drainFrames() -> [Double] {
        lock.lock(); defer { lock.unlock() }
        var gaps: [Double] = []
        for t in framesShown.sorted() { if framesLast > 0, t > framesLast { gaps.append((t - framesLast) * 1000) }; framesLast = max(framesLast, t) }
        framesShown = []
        return gaps
    }

    func add(_ key: String, _ n: Int = 1) { lock.lock(); counts[key, default: 0] += n; lock.unlock() }
    func motion(_ ms: Double) { lock.lock(); motionMs.append(ms); lock.unlock() }
    func age(_ ms: Double) { lock.lock(); ageMs.append(ms); lock.unlock() }
    func lead(_ ms: Double) { lock.lock(); leadMs.append(ms); lock.unlock() }
    /// From a real frame arriving to the display showing that frame's moment (or a later one).
    func real(_ ms: Double) { lock.lock(); realMs.append(ms); lock.unlock() }
    /// From a real frame arriving to the first picture on the display that was made with it. This is
    /// what input lag hangs on: a reaction of the game is only in the real frame, never in a prediction.
    func used(_ ms: Double) { lock.lock(); usedMs.append(ms); lock.unlock() }
    /// Only frames whose picture differs from the one before are timed: the same picture is presented
    /// again on purpose to hold it for more than one refresh.
    func shown(at time: Double) {
        guard time > 0 else { return }
        lock.lock(); shownTimes.append(time); if keepFrames, framesShown.count < 4000 { framesShown.append(time) }
        hudShown.append(time); if hudShown.count > 1500 { hudShown.removeFirst(500) }; lock.unlock()  // callbacks can arrive out of order: sorted when reported
    }
    func difference(_ d: Double, duplicate: Bool) {
        lock.lock(); if duplicate { dupMax = max(dupMax, d) } else { uniqueMin = min(uniqueMin, d) }; lock.unlock()
    }

    /// Log line, on-screen text and the same as numbers for the last `seconds`, then resets.
    func report(seconds: Double) -> (line: String, hud: String, numbers: StatsNumbers) {
        lock.lock(); defer { counts = [:]; motionMs = []; ageMs = []; leadMs = []; realMs = []; usedMs = []; shownTimes = []; stageMs = [:]; dupMax = 0; uniqueMin = .infinity; dupBlockMax = 0; dupHitsMax = 0; lock.unlock() }
        func rate(_ k: String) -> Double { Double(counts[k] ?? 0) / seconds }
        func median(_ v: [Double]) -> String { v.isEmpty ? "-" : String(format: "%.1f", v.sorted()[v.count / 2]) }
        /// How unevenly the picture trails the display: half the 5th-to-95th percentile range. This is what motion judder is.
        func spread(_ v: [Double]) -> String { let s = v.sorted(); return s.count < 20 ? "-" : String(format: "%.1f", (s[s.count - 1 - s.count / 20] - s[s.count / 20]) / 2) }
        let uniq = uniqueMin.isFinite ? String(format: "%.2f", uniqueMin) : "-"
        // A game at 60 fps (a menu) is shown as it comes, one picture per game frame: on time is then every 16.7 ms.
        let target = rate("unique") >= 38 ? max(targetFrameMs, 1000.0 / 60) : targetFrameMs
        func onTime(_ gap: Double) -> Bool { self.onTime(gap, target: target) }
        var gaps: [Double] = []
        for t in shownTimes.sorted() { if lastShown > 0, t > lastShown { gaps.append((t - lastShown) * 1000) }; lastShown = max(lastShown, t) }
        gaps.sort()
        // Even pacing = shortest and longest close together. 5th to 95th percentile, so one hiccup does not hide the rest.
        let pacing = gaps.count < 4 ? "-" : String(format: "%.1f-%.1f ms", gaps[gaps.count / 20], gaps[gaps.count - 1 - gaps.count / 20])
        // Share of frames that stayed on screen exactly as long as the mode calls for.
        let steady = gaps.isEmpty ? "-" : "\(100 * gaps.filter(onTime).count / gaps.count)%"
        let line = String(format: "in %.1f fps | unique %.1f | out %.1f | motion \(median(motionMs)) ms | shown moment \(median(ageMs)) ms behind (±\(spread(ageMs))) | new frame in the picture after \(median(usedMs)) ms, its moment on screen after \(median(realMs)) ms | drawn \(median(leadMs)) ms ahead | ", rate("in"), rate("unique"), rate("out"))
            + "frame time \(pacing), \(steady) on time | diff: dupMax \(String(format: "%.2f", dupMax)) uniqueMin \(uniq)"
            + " | blocks: dupMax \(String(format: "%.2f", dupBlockMax)) hits \(String(format: "%.3f", dupHitsMax)) new \(counts["blockNew"] ?? 0)"
            + " | stalls card \(counts["stallCard"] ?? 0) field \(counts["stallField"] ?? 0) still \(counts["still"] ?? 0) jumps \(counts["jump"] ?? 0)"
        let hud = String(format: "\(stand)  ACHTE AUF: \(standNote.replacingOccurrences(of: "%", with: "%%"))\nGAME  %2.0f fps\nOUT   %2.0f fps\nMOTION  \(median(motionMs)) ms\nSHOWN MOMENT  \(median(ageMs)) ms behind the display\nNEW FRAME IN THE PICTURE  \(median(usedMs)) ms after it arrived\nFRAME TIME \(pacing)  \(steady.replacingOccurrences(of: "%", with: "%%")) on time\nCAPTURE  %2.0f fps",
                         rate("unique"), rate("out"), rate("in"))
            + "\nSTALLS  \(stallTimes.filter { CACurrentMediaTime() - $0 < 60 }.count)  JUMPS  \(jumpTimes.filter { CACurrentMediaTime() - $0 < 60 }.count)  in the last minute"
        func number(_ v: [Double]) -> Double? { v.isEmpty ? nil : v.sorted()[v.count / 2] }
        var numbers = StatsNumbers(game: rate("unique"), out: rate("out"), capture: rate("in"))
        numbers.punkt = gaps.isEmpty ? nil : 100 * Double(gaps.filter(onTime).count) / Double(gaps.count)
        (numbers.used, numbers.real, numbers.motion, numbers.lead, numbers.age) = (number(usedMs), number(realMs), number(motionMs), number(leadMs), number(ageMs))
        for (k, v) in stageMs { numbers.stages[k] = number(v) }
        return (line, hud, numbers)
    }
}

/// A source frame with the moment it stands for (a clock smoothed over arrival times) and when it arrived.
struct SourceFrame {
    let buffer: CVPixelBuffer
    let time: Double, arrival: Double
    /// How this frame follows the one before (`PairStats.kind`): 0 moved along the motion, 1 a cut (the nearer real frame
    /// as it is, no blend), 2 a fade or a pair whose motion is in doubt (a plain cross-fade, nothing moved).
    var kind = 0
    /// `PairStats.still` of the pair: a picture standing still, where UI content that swaps is switched, not moved (`SWAP`).
    var still: Float = 0
}

/// Draws the picture for any moment: a source frame as it is, or a frame between or beyond the two
/// newest source frames, made by moving their pixels along the motion field at full size.
final class Renderer: NSObject {
    let device = MTLCreateSystemDefaultDevice()!
    private let commands: MTLCommandQueue, fieldCommands: MTLCommandQueue
    private let splatPipeline: MTLComputePipelineState, splatResolvePipeline: MTLComputePipelineState, splatKeys: MTLBuffer
    private let hudEvidencePipeline: MTLComputePipelineState, hudGatePipeline: MTLComputePipelineState, hudDilatePipeline: MTLComputePipelineState, hudFillPipeline: MTLComputePipelineState
    private let hudMoveTilesPipeline: MTLComputePipelineState, hudMoveMaskPipeline: MTLComputePipelineState, hudCrossPipeline: MTLComputePipelineState
    private let hudRowPipeline: MTLComputePipelineState, hudColPipeline: MTLComputePipelineState
    private var hudScore: [MTLTexture] = [], hudMask: MTLTexture!, hudNone: MTLTexture!
    /// Per 16x16 px block: the largest g of the mask (`hudOcc`), and how many blocks away the nearest one with mask is (`hudDist`).
    private var hudOcc: MTLTexture!, hudRow: MTLTexture!, hudDist: MTLTexture!
    /// The blocks with mask (`hudList`, x | y << 16) and their count as the fill's indirect threadgroups (`hudArgs`: n, 1, 1).
    private var hudList: MTLBuffer!, hudArgs: MTLBuffer!
    private var hudPair: (ObjectIdentifier, ObjectIdentifier)?
    /// Off: the caller feeds the HUD mask itself (`hudFeed`, `fg60 artifacts` warms it up over the frames before).
    var hudAuto = true
    private let pipeline: MTLRenderPipelineState, stripPipeline: MTLRenderPipelineState, copyPipeline: MTLRenderPipelineState, refinePipeline: MTLComputePipelineState, choosePipeline: MTLComputePipelineState, tidyPipeline: MTLComputePipelineState, wmedianPipeline: MTLComputePipelineState, edgefixPipeline: MTLComputePipelineState, smoothPipeline: MTLComputePipelineState, priorPipeline: MTLComputePipelineState, gatherPipeline: MTLComputePipelineState
    private var cache: CVMetalTextureCache!
    private let stats: Stats

    var fill = false
    var protectStatic = ProcessInfo.processInfo.environment["FG_PROTECT"] != "0"  // ponytail: env knob for `fg60 artifacts`
    var generate = true        // off: always show the newest source frame
    /// How far past the newest frame (in intervals) to predict: up to the moment the next frame's own
    /// motion is drawn, `reach` after that frame's time. Shorter, and every interval ends standing still
    /// for a refresh or two: a stutter 30 times a second.
    static func ahead(span: Double, lag: Double, reach: Double) -> Double {
        min(maxAhead, max(0, (span - lag + reach) / span + 0.05))  // ponytail: 0.05 for jitter
    }
    /// FG_OUTLOG=<file>: one line per new picture on the display (presented time, t, previous and newest frame's arrival), for timing analysis.
    static let outLog: FileHandle? = ProcessInfo.processInfo.environment["FG_OUTLOG"].flatMap { FileManager.default.createFile(atPath: $0, contents: nil); return FileHandle(forWritingAtPath: $0) }
    static let outQueue = DispatchQueue(label: "fg60.outlog")
    static let maxAhead = Double(ProcessInfo.processInfo.environment["FG_MAXAHEAD"] ?? "") ?? 1.5  // ponytail: env knob while tuning
    var lag = 0.017            // seconds the shown moment trails the display; see `draw`
    /// Standard mode: real frames and Apple's generated midpoints, shown in order (see `Interpolator`).
    var standard = false { didSet { lock.lock(); pictures = []; showing = nil; lock.unlock() } }
    struct Picture { let strips: [CVPixelBuffer]; let prev: CVPixelBuffer?; let cur: SourceFrame }  // no strips: the frame `cur` itself
    private var pictures: [Picture] = [], showing: Picture?

    private let lock = NSLock()
    private var prev: SourceFrame?, cur: SourceFrame?
    private var motion: MTLTexture?  // nil: no usable motion between prev and cur
    /// The pair before (its `cur` is `prev`): moments older than `prev` are drawn from it instead of standing on `prev`.
    private var older: (prev: SourceFrame, cur: SourceFrame, motion: MTLTexture)?
    static let noOlder = ProcessInfo.processInfo.environment["FG_OLDER"] == "0"  // ponytail: A/B knob for the older pair
    private var previewing = false  // `motion` is the previous pair's, until the new pair's own is ready
    var recorder: OutputRecorder?
    /// Marks (Marks.swift): the next new output picture, full size without the performance display, as BGRA bytes; called on
    /// a Metal completion thread. nil: not wanted (any more).
    private var grab: (([UInt8]) -> Void)?
    func grabNextPicture(_ done: (([UInt8]) -> Void)?) { lock.lock(); grab = done; lock.unlock() }
    private var stillSince: Double?  // set when the source stopped delivering new frames
    private var overlay: MTLTexture?  // the performance display as a picture, nil = hidden
    private var shownAt = 0.0         // when the last picture was expected on the display
    private var behind = 0.0          // extra lag taken because the prediction did not reach far enough
    private var stalled = false       // S27: in a stall (counted once per stall)
    private var lastMoment = (display: 0.0, content: 0.0)  // S27: the last fresh picture's display time and moment, for `Stats.jump`
    private var phase = 0.0           // extra lag (either way, at most half an output frame) that lands one picture per interval on a real frame
    // FG_ELASTIC: extra lag taken while the next frame is late (s), when the last output frame started, the newest arrival
    // (also before its field is ready), the usual gap between frames and the usual time from arrival to field ready.
    private var stretch = 0.0, lastFreshAt = 0.0, arrivedAt = 0.0, gapUsual = 1.0 / 30, readyUsual = 0.02
    private var reach = 0.03          // measured: a frame's time until its own motion is first drawn (motion estimation + drawing ahead)
    private var slot = 0.0, due = 0.0 // refreshes counted, and the count at which the next output frame starts
    private var lastRequested = 0.0, waited = false  // the last display-link call, and whether it sat waiting for a drawable
    private var lostCalls = 0.0, lastAsked = 0.0  // share of recent display-link calls that never came
    private var settleUntil = 0.0, twos = 0
    private(set) var shifts = 0       // FG_COUPLE: output frames made a refresh shorter or longer so far
    private var waiting: [SourceFrame] = []  // real frames whose moment has not been on screen yet
    private var lastField: MotionField?
    private var presentDelay = 0.0    // running average: when frames really appear, minus the refresh the display link named
    private var held: (moment: Double, prev: SourceFrame?, cur: SourceFrame?, motion: MTLTexture?, stillSince: Double?, early: Bool, older: (prev: SourceFrame, cur: SourceFrame, motion: MTLTexture)?)?
    private var lastDrawn: (ObjectIdentifier, Double)?

    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;

    struct VOut { float4 pos [[position]]; float2 uv; };

    vertex VOut vs(uint vid [[vertex_id]]) {
        float2 p = float2((vid << 1) & 2, vid & 2);
        VOut o; o.pos = float4(p * 2 - 1, 0, 1); o.uv = float2(p.x, 1 - p.y);
        return o;
    }

    // A picture drawn before, again on a refresh that holds it (90 fps on 180 Hz): a copy instead of the whole shader.
    fragment float4 fsCopy(VOut i [[stage_in]], texture2d<float> src [[texture(0)]]) {
        constexpr sampler nn(filter::nearest, address::clamp_to_edge);
        return src.sample(nn, i.uv);
    }

    // Catmull-Rom from 9 bilinear samples: moved by part of a pixel, bilinear sampling alone softens fine detail.
    static float sharp(texture2d<float> tex, sampler s, float2 uv) {
        float2 size = float2(tex.get_width(), tex.get_height()), pos = uv * size, p1 = floor(pos - 0.5) + 0.5, f = pos - p1;
        float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f)), w1 = 1.0 + f * f * (-2.5 + 1.5 * f);
        float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f)), w3 = f * f * (-0.5 + 0.5 * f), w12 = w1 + w2;
        float2 a = (p1 - 1) / size, m = (p1 + w2 / w12) / size, b = (p1 + 2) / size;
        float r = 0;
        r += (tex.sample(s, float2(a.x, a.y)).r * w0.x + tex.sample(s, float2(m.x, a.y)).r * w12.x + tex.sample(s, float2(b.x, a.y)).r * w3.x) * w0.y;
        r += (tex.sample(s, float2(a.x, m.y)).r * w0.x + tex.sample(s, float2(m.x, m.y)).r * w12.x + tex.sample(s, float2(b.x, m.y)).r * w3.x) * w12.y;
        r += (tex.sample(s, float2(a.x, b.y)).r * w0.x + tex.sample(s, float2(m.x, b.y)).r * w12.x + tex.sample(s, float2(b.x, b.y)).r * w3.x) * w3.y;
        return r;
    }

    // The low band: luma averaged over about 4x4 px (four bilinear taps r px off), chroma as it is.
    static float3 low(texture2d<float> y, texture2d<float> c, sampler s, float2 uv, float2 texel) {
        float r = LOWR;
        float Y = 0.25 * (y.sample(s, uv + float2(-r, -r) * texel).r + y.sample(s, uv + float2(r, -r) * texel).r
                        + y.sample(s, uv + float2(-r, r) * texel).r + y.sample(s, uv + float2(r, r) * texel).r);
        Y = (Y - 16.0 / 255.0) * (255.0 / 219.0);
        float2 C = (c.sample(s, uv).rg - 0.5) * (255.0 / 224.0);
        return float3(Y + 1.5748 * C.y, Y - 0.1873 * C.x - 0.4681 * C.y, Y + 1.8556 * C.x);
    }

    // How well a and b agree when both are moved along v to the moment t (luma, a cross of five samples 2 px apart).
    static float bilateral(texture2d<float> ay, texture2d<float> by, sampler s, float2 p, float2 v, float t, float2 texel) {
        float2 o[5] = { float2(0), float2(-2, 0), float2(2, 0), float2(0, -2), float2(0, 2) };
        float c = 0;
        for (int k = 0; k < 5; k++) c += abs(ay.sample(s, p - t * v + o[k] * texel).r - by.sample(s, p + (1.0 - t) * v + o[k] * texel).r);
        return c / 5.0;
    }

    // OCCB's field neighbour k (0-7): b's field OCCBR px left/right/up/down of q, then twice as far.
    static float2 occbNeighbour(texture2d<float> mv, float2 q, int k, float2 texel) {
        constexpr sampler nn(filter::nearest, address::clamp_to_edge);
        float r = k < 4 ? OCCBR : 2.0 * OCCBR;
        int j = k & 3;
        float2 o = float2(j == 0 ? -r : j == 1 ? r : 0.0, j == 2 ? -r : j == 3 ? r : 0.0);
        return -mv.sample(nn, q + o * texel).rg * texel;
    }

    // The low band with a chosen radius (four bilinear taps r px off), as `low`.
    static float3 lowr(texture2d<float> y, texture2d<float> c, sampler s, float2 uv, float2 texel, float r) {
        float Y = 0.25 * (y.sample(s, uv + float2(-r, -r) * texel).r + y.sample(s, uv + float2(r, -r) * texel).r
                        + y.sample(s, uv + float2(-r, r) * texel).r + y.sample(s, uv + float2(r, r) * texel).r);
        Y = (Y - 16.0 / 255.0) * (255.0 / 219.0);
        float2 C = (c.sample(s, uv).rg - 0.5) * (255.0 / 224.0);
        return float3(Y + 1.5748 * C.y, Y - 0.1873 * C.x - 0.4681 * C.y, Y + 1.8556 * C.x);
    }

    // The colour whose luma is the median of three (no channel mixing).
    static float3 med3(float3 a, float3 b, float3 c) {
        const float3 Yw = float3(0.2126, 0.7152, 0.0722);
        float ya = dot(a, Yw), yb = dot(b, Yw), yc = dot(c, Yw);
        return (ya - yb) * (yc - ya) >= 0 ? a : ((yb - ya) * (yc - yb) >= 0 ? b : c);
    }
    // 1 where a residual e (px) is within tolerance, 0 beyond twice it, smooth between.
    static float okSoft(float e, float tol) { return 1.0 - smoothstep(tol, 2.0 * tol, e); }
    // EDGE: how much a sample moved to uv can be believed: 1 inside the frame, down to 0 at EDGER px outside. Outside, the
    // sampler repeats the outermost row or column (clamp_to_edge): blended in, content running into or out of the picture
    // drew streaks of the edge pixels, t |v| or (1 - t) |v| wide.
    static float inFrame(float2 uv, float2 texel) {
        float2 o = max(max(-uv, uv - 1.0), 0.0) / texel;
        return 1.0 - smoothstep(0.0, EDGER, EDGEIX ? o.x : max(o.x, o.y));
    }
    // The blend weight of b for a pair of samples moved along v (t where both lie inside; the frame whose sample lies outside
    // weighs less, down to nothing; both outside: t).
    static float edgeMix(float2 p, float2 v, float t, float2 texel) {
        if (!EDGE) return t;
        float wA = (1.0 - t) * inFrame(p - t * v, texel), wB = t * inFrame(p + (1.0 - t) * v, texel);
        return wA + wB > 1e-4 ? wB / (wA + wB) : t;
    }
    // Luma mean and spread of the 3x3 around uv.
    static float2 stats3(texture2d<float> y, sampler s, float2 uv, float2 texel) {
        float m = 0, q = 0;
        for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) { float v = (y.sample(s, uv + float2(i, j) * texel).r - 16.0 / 255.0) * (255.0 / 219.0); m += v; q += v * v; }
        m /= 9.0; return float2(m, sqrt(max(q / 9.0 - m * m, 0.0)));
    }

    // BT.709 video range to RGB.
    static float3 rgb(texture2d<float> y, texture2d<float> c, sampler s, float2 uv) {
        float Y = (LUMA - 16.0 / 255.0) * (255.0 / 219.0);
        float2 C = (c.sample(s, uv).rg - 0.5) * (255.0 / 224.0);
        return float3(Y + 1.5748 * C.y, Y - 0.1873 * C.x - 0.4681 * C.y, Y + 1.8556 * C.x);
    }

    struct U { float t, protect; float2 texel; float2 overlay; float mode, still; };  // mode: SourceFrame.kind  // texel: one source pixel in uv; overlay: its size in pixels, 0 = none

    // The motion of the content at q (a place in b). The field has one vector per 16 px block, exact
    // to 2 px. Where two things move differently the border runs through blocks, and blending
    // neighbouring vectors bends edges. So each pixel takes whichever of the four surrounding block
    // vectors leads back to the best match in a (slight preference for the nearest block where they
    // match equally), or no motion at all if that fits best: where almost nothing moves, a vector that
    // is off by a pixel is worse than none. A match is judged on a small cross of five samples, 3 px
    // apart: one sample alone picked vectors that happened to match single pixels on fine detail
    // (measured: more torn edges on recorded game frames). Also trying one pixel to each side of the
    // chosen vector was measured: +0.1 dB for a tenth more GPU time, dropped.
    static float2 motionAt(float2 q, texture2d<float> ay, texture2d<float> by, texture2d<float> mv, sampler s, float2 texel) {
        constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
        // Dense field (DENSE, known when the shader is built): chosen once per source pair (`choose`). As a constant the
        // block path below is left out of the picture shader and its arrays take no registers there.
        if (DENSE || mv.get_width() > 1000) return FIELDLIN ? mv.sample(s, q).rg : mv.sample(nearest, q).rg;
        float2 size = float2(mv.get_width(), mv.get_height());
        float2 g = q * size - 0.5, base = floor(g), f = g - base;
        // All four the same and clearly moving (most of a moving picture): nothing to choose.
        float2 m00 = mv.sample(nearest, (base + 0.5) / size).rg, m10 = mv.sample(nearest, (base + float2(1.5, 0.5)) / size).rg;
        float2 m01 = mv.sample(nearest, (base + float2(0.5, 1.5)) / size).rg, m11 = mv.sample(nearest, (base + 1.5) / size).rg;
        float spread = max(max(distance(m00, m10), distance(m00, m01)), distance(m00, m11));
        if (spread < 1.0) return mv.sample(s, q).rg;  // smooth motion: blended, so straight lines stay straight
        float2 cross[5] = { float2(0), float2(-3, 0), float2(3, 0), float2(0, -3), float2(0, 3) };
        float here[5];
        for (int k = 0; k < 5; k++) here[k] = by.sample(s, q + cross[k] * texel).r;
        float2 chosen = float2(0);
        float best = 1e9;
        for (int c = 0; c < 5; c++) {
            float2 m = float2(0);
            float weight = 0;
            if (c > 0) {
                int i = (c - 1) & 1, j = (c - 1) >> 1;
                m = mv.sample(nearest, (base + float2(i, j) + 0.5) / size).rg;
                weight = (i == 0 ? 1.0 - f.x : f.x) * (j == 0 ? 1.0 - f.y : f.y);
            }
            float cost = 0;
            for (int k = 0; k < 5; k++) cost += abs(ay.sample(s, q + (cross[k] + m) * texel).r - here[k]);
            float score = cost / 5.0 - (c == 0 ? 0.005 : 0.02 * weight);
            if (score < best) { best = score; chosen = m; }
        }
        return chosen;
    }

    // HUD with its own motion (T25, see `hudMoveTiles` below).
    // Zones (x, y, w, h, multiples of 16): crosshair around the centre, compass letter row. Tile rows: zone 1 from 0, zone 2 below.
    constant float4 HMZ[2] = { float4(1100, 540, 368, 368), float4(880, 64, 800, 64) };
    constant int HMROW[2] = { 0, 23 };
    constant int2 HMR[2] = { int2(12, 12), int2(16, 2) };  // search range in 2 px steps: +-24 px both ways; letters +-32 across, +-4 up/down
    static int hmZone(float2 x) {
        for (int k = HMVZ1 ? 0 : 1; k < 2; k++) if (x.x >= HMZ[k].x && x.y >= HMZ[k].y && x.x < HMZ[k].x + HMZ[k].z && x.y < HMZ[k].y + HMZ[k].w) return k + 1;
        return 0;
    }
    // The tile's own motion (px, b -> a) at pixel x of zone z (1, 2), the tile clamped into the zone.
    static float4 hmTile(texture2d<float> tiles, int z, float2 x) {
        int2 n = int2(HMZ[z - 1].zw) / 16;
        int2 c = clamp(int2(floor((x - HMZ[z - 1].xy) / 16.0)), int2(0), n - 1);
        return tiles.read(uint2(c + int2(0, HMROW[z - 1])));
    }
    // `hudMoveMask` at pixel x (b, a, b strictly, a strictly), 0 outside the zones.
    static float4 hmAt(texture2d<float> hq, float2 x) {
        if (hmZone(x) == 0) return float4(0);
        constexpr sampler hs(filter::linear, address::clamp_to_edge);
        return hq.sample(hs, (x - float2(HMAX, HMAY)) / (2.0 * float2(hq.get_width(), hq.get_height())));
    }
    // The same, the most of it within 2 px (cross): its 4x4 tests miss a part's ends, where the window also holds background.
    static float4 hmNear(texture2d<float> hq, float2 x) {
        float4 h = hmAt(hq, x);
        for (int k = 0; k < 4; k++) h = max(h, hmAt(hq, x + float2(k == 0 ? -2.0 : k == 1 ? 2.0 : 0.0, k == 2 ? -2.0 : k == 3 ? 2.0 : 0.0)));
        return h;
    }
    // GTA 6 pistol crosshair (T25 model, `hudCross`): two bars left/right of x 1280 at y 717-722 (white rows 719-720,
    // dark outline), one below at x 1277-1282, y 725-741; spread s moves them s px left / right / down, cx sideways.
    // Is x on one of them (state k = float4(s, cx, contrast, 0)), and where is that place at spread 0 (the bar's own frame)?
    static bool hcOn(float2 x, float4 k) {
        if (k.z < HCC) return false;
        float2 q = x - float2(k.y, 0);
        return (q.y >= 716.0 && q.y < 724.0 && ((q.x >= 1257.0 - k.x && q.x < 1275.0 - k.x) || (q.x >= 1284.0 + k.x && q.x < 1303.0 + k.x)))
            || (q.x >= 1276.0 && q.x < 1284.0 && q.y >= 724.0 + k.x && q.y < 743.0 + k.x);
    }
    // x on a bar of state k, the same place of that bar in state j (px)
    static float2 hcMap(float2 x, float4 k, float4 j) {
        float2 q = x - float2(k.y, 0);
        float ds = j.x - k.x;
        float2 o = q.y < 724.0 ? (q.x < 1280.0 ? float2(-ds, 0) : float2(ds, 0)) : float2(0, ds);
        return q + o + float2(j.y, 0);
    }
    // a = older frame (t = 0), b = newer frame (t = 1), mv: for a place in b, the offset in pixels to
    // where that content was in a. t < 0: no motion, show b.
    fragment float4 fs(VOut i [[stage_in]], texture2d<float> ay [[texture(0)]], texture2d<float> ac [[texture(1)]],
                       texture2d<float> by [[texture(2)]], texture2d<float> bc [[texture(3)]],
                       texture2d<float> mv [[texture(4)]], texture2d<float> hud [[texture(5)]], texture2d<float> mvA [[texture(6)]],
                       texture2d<float> sp [[texture(7)]], texture2d<float> fw [[texture(8)]], texture2d<float> hm [[texture(9)]],
                       texture2d<float> hd [[texture(10)]],
                       texture2d<float> hv [[texture(11)]], texture2d<float> hq [[texture(12)]], texture2d<float> hc [[texture(13)]], constant U &u [[buffer(0)]],
                       const device uint *hargs [[buffer(1)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float2 p = i.uv;
        bool occDone = false;
        float e0g = -1.0;  // OCCB's `bilateral` along d, when it computed one (BND's gate reuses it)
        float3 fb = rgb(by, bc, s, p);
        float3 g = fb;
        if (u.mode == 2.0) {
            // A fade, or a pair whose motion is in doubt: the two frames cross-faded where they are, nothing moved
            // (moved along a field that fits neither, every edge of both pictures was bent).
            g = mix(rgb(ay, ac, s, p), fb, saturate(u.t));
        } else if (u.t >= 0) {
        // d: how far the content seen at p travels from a to b, in uv. The field is stored at b's
        // positions, so it is looked up where this content ends up, refined twice.
        constexpr sampler seedS(filter::nearest, address::clamp_to_edge);
        float2 d = -(SEEDNN ? mv.sample(seedS, p) : mv.sample(s, p)).rg * u.texel;
        if (u.t <= 1.0) {
            float t = u.t;
            float2 q;
            float4 splatted = sp.get_width() == mv.get_width() ? sp.sample(seedS, p) : float4(0);
            if (splatted.a > 0.5) {
                // The field carried forward to this moment (`splat`): the content that is here now, the nearer thing
                // where two meet. Looking b's field up where the content ends up (below) fell onto the background behind
                // thin things (poles: erased, a round hole where the lookup settled on the background's vector).
                d = -splatted.rg * u.texel; q = p + (1.0 - t) * d;
            } else {
            d = -(SEEDNN ? mv.sample(seedS, p + (1.0 - t) * d) : mv.sample(s, p + (1.0 - t) * d)).rg * u.texel;
            q = p + (1.0 - t) * d;
            d = -motionAt(q, ay, by, mv, s, u.texel) * u.texel;
            // Once more from where that vector leads (measured: fewer broken blocks; a third round oscillates).
            q = p + (1.0 - t) * d;
            d = -motionAt(q, ay, by, mv, s, u.texel) * u.texel;
            }
            // Where the motion is known: both frames moved there, blended. (Taking the frame nearer in time
            // where the two moved frames disagree was measured worse on recorded game frames.) Where it is not:
            // the nearer real frame alone, moved all the same. A cross-fade of the two would be a double image
            // wherever things move; the nearer frame as it is stood still and then jumped (`fg60 sim`: 6.5
            // instead of 4.8 jumps a second at lag 33, a few more broken blocks the other way).
            float3 fromA = rgb(ay, ac, s, p - t * d), fromB = rgb(by, bc, s, p + (1.0 - t) * d);
            float tb = edgeMix(p, d, t, u.texel);  // t, unless a sample lies outside the frame (EDGE)
            // Two bands: the coarse picture blended from both frames, fine detail from the newer one alone. Blending
            // both frames' detail doubles every edge that the motion misses by a pixel (a logo's thin strokes) and
            // softens it against the real frames shown in between: it shimmers 30 times a second. (Apple's frame rate
            // conversion warps a detail layer apart from its network's output for the same reason.)
            float3 moved = TWOBAND ? fromB + (1.0 - t) * (low(ay, ac, s, p - t * d, u.texel) - low(by, bc, s, p + (1.0 - t) * d, u.texel)) : mix(fromA, fromB, MIXW);
            if (NEARDET) {
                // ponytail: experiment, fine detail from the nearer frame alone, the coarse picture blended: blending both
                // frames' detail softens it wherever the two are a pixel apart, most at 1/3 and 2/3 where one frame is near.
                float3 la = low(ay, ac, s, p - t * d, u.texel), lb = low(by, bc, s, p + (1.0 - t) * d, u.texel);
                moved = t < 0.5 ? fromA + t * (lb - la) : fromB + (1.0 - t) * (la - lb);
            }
            float3 near = NEAR;
            float3 gap = abs(fromA - fromB);
            float agree = AGREE;
            float trustB = mv.sample(s, q).b;
            g = mix(near, moved, trustB * agree);
            if (MH) {
                // Several motions meet: the pictures that the four nearest field samples predict, blended by how
                // well a and b agree under each (and by distance), instead of one hard pick (OBMC, multihypothesis).
                constexpr sampler nn3(filter::nearest, address::clamp_to_edge);
                float2 size = float2(mv.get_width(), mv.get_height()), gq = (p + (1.0 - t) * d) * size - 0.5, base = floor(gq), fq = gq - base;
                float2 v[4]; float wsum = 0; float3 acc = float3(0); float spread = 0;
                for (int k = 0; k < 4; k++) { v[k] = -mv.sample(nn3, (base + float2(k & 1, k >> 1) + 0.5) / size).rg * u.texel; }
                for (int k = 1; k < 4; k++) spread = max(spread, length((v[k] - v[0]) / u.texel));
                if (spread > MHSPREAD) {
                    for (int k = 0; k < 4; k++) {
                        float wb = ((k & 1) ? fq.x : 1.0 - fq.x) * ((k >> 1) ? fq.y : 1.0 - fq.y) + 0.05;
                        float c = bilateral(ay, by, s, p, v[k], t, u.texel) / MHSIG;
                        float w = wb * exp(-c * c);
                        acc += w * mix(rgb(ay, ac, s, p - t * v[k]), rgb(by, bc, s, p + (1.0 - t) * v[k]), t); wsum += w;
                    }
                    g = mix(g, acc / max(wsum, 1e-6), smoothstep(0.0, 1e-4, wsum) * MHAMT);
                }
            }
            // ponytail: experiment, where the two frames disagree along the motion, a softer picture instead of sharp wrong detail
            g = mix(g, SAFECOL, smoothstep(SAFELO, SAFEHI, dot(gap, float3(1.0 / 3.0))));
            // The older frame's field (same size as `mv`): offsets from a to b. Content covered between the two
            // frames is in a only, and the field above (stored at b's places) has no vector for it: the picture
            // took whatever covered it, a line of wrong pixels along every edge where something passes in front.
            if (mvA.get_width() == mv.get_width()) {
                constexpr sampler nn(filter::nearest, address::clamp_to_edge);
                float2 px = 1.0 / u.texel;
                float2 vB = -mv.sample(nn, p + (1.0 - t) * d).rg * u.texel;  // does b's field at the place it leads to say the same?
                bool validB = length((vB - d) * px) < 1.5 + 0.1 * length(d * px);
                float2 f = AS * mvA.sample(nn, p).rg * u.texel;
                f = AS * mvA.sample(nn, p - t * f).rg * u.texel;
                f = AS * mvA.sample(nn, p - t * f).rg * u.texel;
                float4 atA = mvA.sample(nn, p - t * f);
                bool validA = length((AS * atA.rg * u.texel - f) * px) < 1.5 + 0.1 * length(f * px);
                float trustA = atA.b;
                bool picked = false;
                if (PICK) {
                    // Near a border between two motions the field is only as sharp as its 2 px cells and their
                    // medians: a strip of pixels a few px wide takes the other side's vector and lands far off. There,
                    // the vectors around compete, pixel by pixel, on how well a and b agree under each.
                    float2 cand[9] = { d, f, -mv.sample(nn, p + float2(-PR, 0) * u.texel).rg * u.texel, -mv.sample(nn, p + float2(PR, 0) * u.texel).rg * u.texel,
                                       -mv.sample(nn, p + float2(0, -PR) * u.texel).rg * u.texel, -mv.sample(nn, p + float2(0, PR) * u.texel).rg * u.texel,
                                       AS * mvA.sample(nn, p - t * f + float2(-PR, 0) * u.texel).rg * u.texel, AS * mvA.sample(nn, p - t * f + float2(PR, 0) * u.texel).rg * u.texel,
                                       AS * mvA.sample(nn, p - t * f + float2(0, PR) * u.texel).rg * u.texel };
                    float spread = 0;
                    for (int k = 1; k < 9; k++) spread = max(spread, length((cand[k] - d) * px));
                    if (SOFT && spread > SOFTS) {
                        // ponytail: experiment, soften the border strip instead of choosing
                        float2 v = f;
                        float3 gf = TWOBAND ? rgb(by, bc, s, p + (1.0 - t) * v) + (1.0 - t) * (low(ay, ac, s, p - t * v, u.texel) - low(by, bc, s, p + (1.0 - t) * v, u.texel)) : mix(rgb(ay, ac, s, p - t * v), rgb(by, bc, s, p + (1.0 - t) * v), t);
                        g = validA ? mix(g, gf, 0.5) : g; picked = true;
                    } else if (!SOFT && spread > 2.0) {
                        float best = bilateral(ay, by, s, p, d, t, u.texel) - PBIAS; int bi = 0;
                        for (int k = 1; k < 9; k++) { float c = bilateral(ay, by, s, p, cand[k], t, u.texel); if (c < best) { best = c; bi = k; } }
                        if (bi > 0 && best < PMAX) {
                            picked = true;
                            float2 v = cand[bi];
                            float3 fa = rgb(ay, ac, s, p - t * v), fbb = rgb(by, bc, s, p + (1.0 - t) * v);
                            g = TWOBAND ? fbb + (1.0 - t) * (low(ay, ac, s, p - t * v, u.texel) - low(by, bc, s, p + (1.0 - t) * v, u.texel)) : mix(fa, fbb, t);
                        }
                    }
                }
                // Each frame's field checked against the other: content both frames show is blended, content one of
                // them lost behind something in front is taken from the other alone.
                float2 vAd = AS * mvA.sample(nn, p - t * d).rg * u.texel, vBf = -mv.sample(nn, p + (1.0 - t) * f).rg * u.texel;
                bool aSeesD = length((vAd - d) * px) < 1.5 + 0.1 * length(d * px), bSeesF = length((vBf - f) * px) < 1.5 + 0.1 * length(f * px);
                if (picked) {}
                else if (OCCSOFT) {
                    // ponytail: experiment, the OCC chain below with continuous weights (MVTools / Super SloMo form)
                    float tauD = 1.5 + 0.1 * length(d * px), tauF = 1.5 + 0.1 * length(f * px);
                    float wB = okSoft(length((vB - d) * px), tauD), wA = okSoft(length((AS * atA.rg * u.texel - f) * px), tauF);
                    float sAd = okSoft(length((vAd - d) * px), tauD), sBf = okSoft(length((vBf - f) * px), tauF);
                    if (M2M) { wB = 0.1 + 0.8 * wB; wA = 0.1 + 0.8 * wA; sAd = 0.1 + 0.8 * sAd; sBf = 0.1 + 0.8 * sBf; }
                    float3 gD = g;  // NEAR = the blend: A losing it changes nothing today
                    float3 fa = rgb(ay, ac, s, p - t * f), fbb = rgb(by, bc, s, p + (1.0 - t) * f);
                    float3 gF = mix(fa, mix(fa, fbb, t), sBf);
                    g = mix(mix(g, gF, wA), gD, wB);
                }
                else if (OCC) {
                    if (validB && aSeesD) {}
                    else if (validB) g = NEAR;
                    else if (validA && bSeesF) {
                        float3 fa = rgb(ay, ac, s, p - t * f), fbb = rgb(by, bc, s, p + (1.0 - t) * f);
                        g = TWOBAND ? fbb + (1.0 - t) * (low(ay, ac, s, p - t * f, u.texel) - low(by, bc, s, p + (1.0 - t) * f, u.texel)) : mix(fa, fbb, t);
                    }
                    else if (validA) g = rgb(ay, ac, s, p - t * f);
                    if (OCCDBG) g = DBGCOL;
                    if (false) g = validB && aSeesD ? mix(g, float3(0.5), 0.5) : validB ? float3(1, 0, 0) : validA && bSeesF ? float3(0, 1, 0) : validA ? float3(0, 0, 1) : float3(1, 1, 0);
                } else if (REPLACE) {
                    if (validA && trustA > 0.5) g = mix(rgb(ay, ac, s, p - t * f), rgb(by, bc, s, p + (1.0 - t) * f), t);
                    else if (validA && !validB) g = rgb(ay, ac, s, p - t * f);
                } else if (BILAT && validA && length((f - d) * px) > 1.0
                           && bilateral(ay, by, s, p, f, t, u.texel) + BILATM < bilateral(ay, by, s, p, d, t, u.texel)) {
                    // Both fields lead somewhere consistent but disagree: near an edge where one thing passes in
                    // front of another, b's field also says "background" for the strip the front thing covers by b.
                    // The vector under which both frames show the same wins.
                    float3 fa = rgb(ay, ac, s, p - t * f), fbb = rgb(by, bc, s, p + (1.0 - t) * f);
                    g = TWOBAND ? fbb + (1.0 - t) * (low(ay, ac, s, p - t * f, u.texel) - low(by, bc, s, p + (1.0 - t) * f, u.texel)) : mix(fa, fbb, t);
                }
            }
            if (OCCB && fw.get_width() > 1 && fw.get_width() < 1000) {
                // Content that one of the two frames does not show, behind something in front of it there (a static
                // player or car over a moving background: the background uncovered behind it, and covered ahead of
                // it). b's field says what b shows, Apple's forward flow (a to b, coarse) what a shows. A vector is
                // checked from both sides: both see the content -> blended; b only (uncovered) -> b alone; a only
                // (covered) -> a alone. Blending regardless took the thing in front into the background as a ghost,
                // and a vector of no motion next to it cross-faded the background: a noisy shadow around it.
                constexpr sampler nn(filter::nearest, address::clamp_to_edge);
                float2 px = 1.0 / u.texel;
                float2 qb0 = p + (1.0 - t) * d;
                bool sB0 = length((-mv.sample(nn, qb0).rg * u.texel - d) * px) < 1.5 + 0.1 * length(d * px);
                bool sA0 = length(fw.sample(s, p - t * d).rg - d * px) < OCCBTA0 + OCCBTA * length(d * px);
                // Both frames agree along d (a and b look the same where it leads): nothing to correct. Single-frame
                // pictures where they agreed only added noise (GTA trees, road: the coarse forward flow misjudged fine detail).
                float e0 = (sB0 && sA0) ? 0.0 : bilateral(ay, by, s, p, d, t, u.texel);
                if (!(sB0 && sA0)) e0g = e0;
                if (e0 >= OCCBE0) {
                    // Candidates: d, b's field here, a's forward flow followed to this moment, and b's field 8 places around
                    // (OCCBR and twice that, left/right/up/down). Made one at a time, the winners kept as vectors: an array
                    // of the 11 cost registers for the whole picture shader (measured: picture 1.09 -> 1.04 ms, same output).
                    float2 c1 = -mv.sample(nn, p).rg * u.texel;
                    float2 c = fw.sample(s, p).rg * u.texel;
                    c = fw.sample(s, p - t * c).rg * u.texel;
                    float2 c2 = fw.sample(s, p - t * c).rg * u.texel;
                    // Only where motions meet (the field around differs): inside one motion the coarse forward flow is
                    // not exact enough, and pixels that went to one frame alone flickered as noise (GTA, road and trees).
                    // OCCBS 0 (default): always, the spread is not needed.
                    float spread = 0;
                    if (OCCBS > 0.0) for (int k = 0; k < 8; k++) spread = max(spread, length((occbNeighbour(mv, qb0, k, u.texel) - d) * px));
                    float bestBoth = 1e9, bestB = 1e9, bestA = 1e9, wB = 1, wA = 1; bool hBoth = false, hB = false, hA = false;
                    float2 vBoth = 0, vB = 0, vA = 0;
                    for (int k = 0; k < (spread >= OCCBS ? 11 : 0); k++) {
                        float2 v = k == 0 ? d : k == 1 ? c1 : k == 2 ? c2 : occbNeighbour(mv, qb0, k - 3, u.texel);
                        float lv = length(v * px);
                        float2 mb = -mv.sample(nn, p + (1.0 - t) * v).rg * u.texel * px, fa = fw.sample(s, p - t * v).rg;  // px
                        float errB = length(mb - v * px), tolB = 1.5 + 0.1 * lv;
                        float errA = length(fa - v * px), tolA = OCCBTA0 + OCCBTA * lv;
                        bool sB = errB < tolB, sA = errA < tolA;
                        // How clearly the other frame shows something else there: a real occlusion misses by the motion
                        // between the two layers, the coarse forward flow on fast texture (GTA road, near pillar) just misses.
                        float wOther = OCCBW2 > 1.0 ? smoothstep(1.0, OCCBW2, sA ? errB / tolB : errA / tolA) : 1.0;
                        // ponytail: only a slow thing in front (a car or player the camera follows, a HUD element): where the
                        // thing in front moves fast too (near pillar, road under the camera) the field is too unsure to pick one
                        // frame. Halos around fast movers stay; a real depth order would lift this.
                        if (OCCSPD > 0.0) wOther *= 1.0 - smoothstep(OCCSPD, 2.0 * OCCSPD, length(sA ? mb : fa));
                        if (sB && sA) { if (OCCBE > 0.0) { float e = bilateral(ay, by, s, p, v, t, u.texel); if (e < bestBoth) { bestBoth = e; vBoth = v; hBoth = true; } } }  // only needed here; folded away when off
                        else if (sB && (OCCBFAST ? -lv : lv) < bestB) { bestB = OCCBFAST ? -lv : lv; vB = v; hB = true; wB = wOther; }  // uncovered: the background, OCCBFAST: the faster one
                        else if (sA && -lv < bestA) { bestA = -lv; vA = v; hA = true; wA = wOther; }  // covered: the faster one (the background); the one a confirms best instead: no change
                    }
                    float w1 = smoothstep(OCCBE0, OCCBE1, e0);
                    if (hBoth && bestBoth < OCCBE) {
                        g = mix(rgb(ay, ac, s, p - t * vBoth), rgb(by, bc, s, p + (1.0 - t) * vBoth), edgeMix(p, vBoth, t, u.texel)); d = vBoth; occDone = true;
                    } else if (hB && (!hA || t >= 0.5)) {
                        // One frame alone: fully where the two frames clearly disagree (a ghost of something solid), only
                        // a little where they nearly agree (fine texture slightly off: single-frame picks there drew streaks
                        // in the road under GTA's car).
                        w1 *= wB; if (EDGE) w1 *= inFrame(p + (1.0 - t) * vB, u.texel);
                        g = mix(g, rgb(by, bc, s, p + (1.0 - t) * vB), w1); d = vB; occDone = true;
                    } else if (hA && OCCBA) {
                        w1 *= wA; if (EDGE) w1 *= inFrame(p - t * vA, u.texel);
                        g = mix(g, rgb(ay, ac, s, p - t * vA), w1); d = vA; occDone = true;
                    }
                    if (OCCDBG) g = hBoth && bestBoth < OCCBE ? mix(g, float3(0.5), 0.5) : hB ? mix(g, float3(0, 1, 0), w1) : hA ? mix(g, float3(0, 0, 1), w1) : g;
                }
            }
            if (RETIME && mvA.get_width() == mv.get_width()) {
                // ponytail: experiment, TV MEMC retimer: vector median of five, soft visibility, robust median fallback
                constexpr sampler nn(filter::nearest, address::clamp_to_edge);
                float2 px = 1.0 / u.texel;
                float2 f = AS * mvA.sample(nn, p).rg * u.texel;
                f = AS * mvA.sample(nn, p - t * f).rg * u.texel;
                f = AS * mvA.sample(nn, p - t * f).rg * u.texel;
                float2 c[5] = { d, f, AS * mvA.sample(nn, p - t * d).rg * u.texel, -mv.sample(nn, p + (1.0 - t) * d).rg * u.texel, -mv.sample(nn, p + (1.0 - t) * f).rg * u.texel };
                int bi = 0; float bs = 1e9;
                for (int i = 0; i < 5; i++) { float s5 = 0; for (int j = 0; j < 5; j++) { float2 e = (c[i] - c[j]) * px; s5 += abs(e.x) + abs(e.y); } if (s5 < bs) { bs = s5; bi = i; } }
                float2 r = c[bi];
                float tol = 1.5 + 0.1 * length(r * px);
                float sA = okSoft(length((AS * mvA.sample(nn, p - t * r).rg * u.texel - r) * px), tol);
                float sB = okSoft(length((-mv.sample(nn, p + (1.0 - t) * r).rg * u.texel - r) * px), tol);
                float wA = (1.0 - t) * sA, wB = t * sB, W = wA + wB;
                float3 a3 = rgb(ay, ac, s, p - t * r), b3 = rgb(by, bc, s, p + (1.0 - t) * r);
                float3 normal = mix(a3, b3, t), occl = (wA * a3 + wB * b3) / max(W, 1e-4), robust = RTROB;
                g = mix(mix(robust, occl, smoothstep(RTLO, RTHI, W)), normal, sA * sB);
                d = r;
            }
            if (MED3W != 0.0) g = mix(g, med3(fromA, fromB, MED3C), MED3W);
            if (VCLIP) {
                // ponytail: experiment, TAA-style clip of the output luma into the two source neighbourhoods
                float2 sa = stats3(ay, s, p - t * d, u.texel), sb = stats3(by, s, p + (1.0 - t) * d, u.texel);
                float lo = min(sa.x - VCG * sa.y, sb.x - VCG * sb.y), hi = max(sa.x + VCG * sa.y, sb.x + VCG * sb.y);
                float Y = dot(g, float3(0.2126, 0.7152, 0.0722));
                g += clamp(Y, lo, hi) - Y;
            }
            // BNDGAP: only where the two frames disagree along the vector; where they agree it is right and stays sharp.
            // Disagreement over a cross of five samples 2 px apart (`bilateral`, OCCB's when it has one), not the one
            // pixel: an edge passing next to it counts too (1/3: GTA noisy 4.15 -> 4.08, game crop 7.21 -> 7.13, with
            // BNDD 12 and BNDR 0.5). BNDFIRST: the gate before the 8 field samples (its taps sit next to fromA/fromB,
            // cache hits: picture 1.15 -> 1.05-1.09 ms against field samples first).
            // BNDR: radius 0.5 at 1/3 and 2/3, 0.4 at the halfway point (2x): there both warps are equally far, the wider
            // low-pass smeared the doubled edge into more torn/lost blocks (game 2x 19.09 / 32.79 -> 19.08 / 32.77).
            // BNDHI 1.5 (was 1.0): the band reaches full strength only at a wider spread; at 1.0 it also softened the
            // logo on the moving car (logo B wrong p90 30.8 -> 31.0), at 1.5 back to 30.8 with every other row within 0.01.
            float qgate = 0.0;
            if (BNDQUAD) {
                // The gate shared by the 2x2 quad: each pixel one sample pair BNDQD px out diagonally (away from the quad) plus
                // its own centre, averaged over the quad: 8 pairs over ~6x6 px for 2 taps each instead of `bilateral`'s 10
                // (picture -0.05 ms; 1/3 GTA 4.07 / 20.05 / 32.92, game crop 7.15 / 28.06 / 36.67).
                float2 o = (fmod(floor(i.pos.xy), 2.0) * 2.0 - 1.0) * BNDQD * u.texel;
                float c0 = abs(dot(fromA - fromB, float3(0.2126, 0.7152, 0.0722))) * (219.0 / 255.0);
                float c1 = abs(ay.sample(s, p - t * d + o).r - by.sample(s, p + (1.0 - t) * d + o).r);
                qgate = quad_sum(c0 + c1) / 8.0;
            }
            float bgate = BND && !occDone && BNDFIRST && BNDGAPHI > 0.0 ? smoothstep(BNDGAP, BNDGAPHI, BNDGAPV) : 1.0;
            if (BND && !occDone && bgate > 0.0) {
                // ponytail: experiment, soften where motions meet (spread of the field around where the content lands in b)
                constexpr sampler nn2(filter::nearest, address::clamp_to_edge);
                float2 px2 = 1.0 / u.texel, qb = p + (1.0 - t) * d, vc = mv.sample(nn2, qb).rg;
                float spread = 0;
                for (int k = 0; k < 8; k++) {
                    float2 o = float2(cos(0.785398 * k), sin(0.785398 * k)) * BNDD;
                    spread = max(spread, length(mv.sample(nn2, qb + o * u.texel).rg - vc));  // field units (2 px)
                }
                float bw = smoothstep(BNDLO, BNDHI, spread);
                if (BNDFIRST) bw *= bgate; else if (bw > 0.0 && BNDGAPHI > 0.0) bw *= smoothstep(BNDGAP, BNDGAPHI, BNDGAPV);
                if (bw > 0.0) g = mix(g, BNDCOL, bw);  // the soft picture's 10 samples only where needed
            }
        } else {
            // Beyond the newest frame: keep moving its pixels the way they were going, the vector chosen twice
            // as between frames. Every block, also where its motion is in doubt: one held there stands for the
            // rest of the interval and then jumps, a stutter 30 times a second (measured with `fg60 sim`: twice
            // the jumps, on GTA footage 66 instead of 36 % uneven steps, for a few broken blocks fewer).
            float e = u.t - 1.0;
            d = -mv.sample(s, p - e * d).rg * u.texel;
            d = -motionAt(p - e * d, ay, by, mv, s, u.texel) * u.texel;
            d = -motionAt(p - e * d, ay, by, mv, s, u.texel) * u.texel;
            // Nothing predicted when the whole pair's motion is in doubt (alpha, see MotionEstimator.trust).
            float3 ex = rgb(by, bc, s, p - e * d);
            if (EXSOFT) {
                // ponytail: experiment, fixed point with soft consistency: content of b that really lands here, blended;
                // where none does (uncovered behind something moving away), the older frame along the other vector
                constexpr sampler nx(filter::nearest, address::clamp_to_edge);
                float2 px = 1.0 / u.texel;
                float2 c0 = -mv.sample(nx, p).rg * u.texel, c1 = -mv.sample(nx, p - e * c0).rg * u.texel;
                float2 c2 = -mv.sample(nx, p - e * c1).rg * u.texel, c3 = -mv.sample(nx, p - e * c2).rg * u.texel;
                float w0 = okSoft(length((c1 - c0) * px), 1.5 + 0.1 * length(c0 * px));
                float w1 = okSoft(length((c2 - c1) * px), 1.5 + 0.1 * length(c1 * px));
                float w2 = okSoft(length((c3 - c2) * px), 1.5 + 0.1 * length(c2 * px));
                float W = w0 + w1 + w2;
                float3 hit = (w0 * rgb(by, bc, s, p - e * c0) + w1 * rgb(by, bc, s, p - e * c1) + w2 * rgb(by, bc, s, p - e * c2)) / max(W, 1e-4);
                // uncovered: the vector that is not this place's own in b (the background's), looked up in a
                float2 bg = length((c1 - c0) * px) > 1.0 ? c1 : c2;
                float3 hole = EXHOLE;
                ex = mix(hole, hit, smoothstep(EXLO, EXHI, W));
            }
            g = mix(fb, ex, mv.sample(s, p).a);
        }
        // SWAP: a picture standing still (`still`: most of its edges and text did not change; the weapon wheel, menus) where
        // UI content swaps (the highlight jumps to another slot, the name in the middle changes). No motion leads from one
        // to the other; moved along whatever the field says there, the two drew a veil of both, bent ("hologram"). Where
        // the two frames differ standing still and the motion does not explain it: the nearer real frame as it is.
        if (SWAP && u.still > SWST) {
            float tt = min(u.t, 1.0);
            float e0 = bilateral(ay, by, s, p, float2(0), tt, u.texel);
            if (e0 > SWLO) {  // the second cross only where the two frames differ standing still
                float em = bilateral(ay, by, s, p, d, tt, u.texel);
                float w = smoothstep(SWLO, SWHI, e0) * smoothstep(SWR0, SWR1, em / e0) * smoothstep(SWST, SWST + 0.1, u.still);
                if (w > 0.0) g = mix(g, u.t < 0.5 ? rgb(ay, ac, s, p) : fb, w);
            }
        }
        // Static protect: keeps HUD, text and minimap still and sharp while the picture behind them moves.
        // Block motion follows whatever fills most of a 16 px block, so thin static things get dragged along
        // with the background. A pixel is held as it is when "it did not move" fits (same in both frames) and
        // "it moved with the block" does not (the older frame, looked up along the motion, shows something else).
        // Only testing "same in both frames" also caught slowly changing moving areas and cost 2 dB between
        // frames and 7 dB in predicted ones.
        if (u.protect > 0) {
            float3 still = abs(rgb(ay, ac, s, p) - fb);
            float fitsStill = 1.0 - smoothstep(0.015, 0.04, max(still.r, max(still.g, still.b)));
            float fitsMoved = 1.0;  // the moved test's samples only where the pixel stood still (most of a moving picture did not)
            if (fitsStill > 0.0) {
                float3 moved = abs(rgb(ay, ac, s, p + mv.sample(s, p).rg * u.texel) - fb);
                fitsMoved = 1.0 - smoothstep(0.015, 0.04, max(moved.r, max(moved.g, moved.b)));
            }
            if (PROTN > 0.0 && fitsStill * (1.0 - fitsMoved) > 0.0) {  // the 8 samples only where the pixel would be held
                // ponytail: experiment, held only where the pixels around are still too: HUD and text are still over an
                // area, while on moving fine detail (branches, poles) single pixels match by chance and stood as dots.
                for (int k = 0; k < 4; k++) {
                    float2 o = float2(k == 0 ? -PROTN : k == 1 ? PROTN : 0.0, k == 2 ? -PROTN : k == 3 ? PROTN : 0.0) * u.texel;
                    float3 sn = abs(rgb(ay, ac, s, p + o) - rgb(by, bc, s, p + o));
                    fitsStill = min(fitsStill, 1.0 - smoothstep(0.015, 0.04, max(sn.r, max(sn.g, sn.b))));
                }
            }
            g = mix(g, fb, fitsStill * (1.0 - fitsMoved));
        }
        if (HUD && hm.get_width() > 1) {
            // HUD mask (`hudEvidence`, kept over source frames): screen places that stood (nearly) still while the
            // picture around them moved (crosshair, minimap, compass, bars, text), 2 px wider for their soft edges.
            // On it: both frames unmoved, cross-faded (the HUD stays where it is in both real frames). Next to it: a
            // moved sample that lands on (or crosses) the HUD would drag a copy of it along the background's motion, so
            // that frame's sample is dropped and the other frame's taken; where both land on it, the place unmoved.
            // Five taps of an r8 texture per pixel; the colour samples only near the HUD.
            constexpr sampler hs(filter::linear, address::clamp_to_edge);
            // T23: every tap below lies within reach (the farthest of them along d, px, largest of x and y) of p and reads
            // mask texels at most 1 px further; `hd`: how many 16 px blocks away the nearest block with mask is. Farther
            // than that: all taps 0, nothing changes (exact), 1 read instead of 5.
            float2 pp = p / u.texel, dp = abs(d) / u.texel;
            float reach = max(dp.x, dp.y) * (u.t <= 1.0 ? max(u.t, 1.0 - u.t) : u.t - 1.0);
            float far = hd.read(uint2(clamp(pp / 16.0, float2(0), float2(hd.get_width() - 1, hd.get_height() - 1)))).r;
            if (!(reach + 3.0 < (far - 1.0) * 16.0)) {
            float m0 = hm.sample(hs, p).r;
            if (u.t <= 1.0) {
                float t = u.t;
                float mA = max(hm.sample(hs, p - t * d).g, hm.sample(hs, p - 0.5 * t * d).g);
                float mB = max(hm.sample(hs, p + (1.0 - t) * d).g, hm.sample(hs, p + 0.5 * (1.0 - t) * d).g);
                float c = max(mA, mB) * (1.0 - m0);
                if (c > 0.01 || m0 > 0.01) {
                    float3 hudCol = HUDCOL;  // default: both real frames unmoved, cross-faded; FG_HUDCOL=fb: the newer one alone
                    if (c > 0.01) {
                        float wA = (1.0 - t) * (1.0 - mA) + 1e-4, wB = t * (1.0 - mB) + 1e-4;
                        if (EDGE) { wA *= inFrame(p - t * d, u.texel); wB *= inFrame(p + (1.0 - t) * d, u.texel); wA += 1e-4; }
                        float3 clean = (wA * rgb(ay, ac, s, p - t * d) + wB * rgb(by, bc, s, p + (1.0 - t) * d)) / (wA + wB);
                        g = mix(g, mix(clean, hudCol, mA * mB), c);
                    }
                    g = mix(g, hudCol, m0);
                }
            } else {
                float e = u.t - 1.0;
                float mB = max(hm.sample(hs, p - e * d).g, hm.sample(hs, p - 0.5 * e * d).g);
                g = mix(g, fb, max(m0, mB));
            }
            if (HUDDBG) g = mix(g, float3(1, 0, 1), 0.5 * m0);
            }
        }
        if (HUDMV && hq.get_width() > 1 && u.t <= 1.0) {
            // HUD parts that move by themselves (T25, `hudMoveTiles`, `hudMoveMask`; crosshair and compass letters only).
            // First the background without them: a moved sample that lands on such a part is dropped (the other frame's
            // taken), and where a frame has one at this very place the static mask's unmoved blend is undone. Then the
            // part itself, once, where it is at t: both frames along its own motion (the 4 nearest tiles' offsets),
            // where both samples belong to it and agree.
            float2 xp = p / u.texel;
            int z = hmZone(xp);
            float4 kA = hc.get_width() > 1 ? hc.read(uint2(0, 0)) : float4(0), kB = hc.get_width() > 1 ? hc.read(uint2(1, 0)) : float4(0);
            bool model = HCM && (kA.z >= HCC || kB.z >= HCC) && xp.x >= 1200.0 && xp.x < 1360.0 && xp.y >= 700.0 && xp.y < 800.0;
            if (model) {
                // The crosshair found in a and/or b (GTA 6 model): drawn once at the spread in between (both found) or as
                // the nearer frame has it (one found: drawn or put away); behind it the background without either
                // frame's bars (a moved sample landing on one is dropped, the static mask's unmoved blend undone).
                float t = u.t;
                // snapping back (closing faster than HCJ px a pair, it also fades then): no state in between, the nearer frame's
                bool both = kA.z >= HCC && kB.z >= HCC && kB.x >= kA.x - HCJ;
                float4 kT = both ? float4(round(mix(kA.x, kB.x, t)), round(mix(kA.y, kB.y, t)), 1e3, 0) : (t < 0.5 ? kA : kB);
                float2 pa = (p - t * d) / u.texel, pb = (p + (1.0 - t) * d) / u.texel;
                bool onAd = hcOn(pa, kA), onBd = hcOn(pb, kB);
                if (onAd || onBd || hcOn(xp, kA) || hcOn(xp, kB)) {
                    float wa = (1.0 - t) * (onAd ? 0.0 : 1.0), wb = t * (onBd ? 0.0 : 1.0);
                    if (wa + wb > 0.0) g = (wa * rgb(ay, ac, s, p - t * d) + wb * rgb(by, bc, s, p + (1.0 - t) * d)) / (wa + wb);
                }
                if (hcOn(xp, kT)) {
                    float3 ca = rgb(ay, ac, s, hcMap(xp, kT, kA) * u.texel), cb = rgb(by, bc, s, hcMap(xp, kT, kB) * u.texel);
                    g = both ? mix(ca, cb, t) : (t < 0.5 ? ca : cb);
                }
                if (HMVDBG) g = mix(g, float3(1, 0.5, 0), hcOn(xp, kT) ? 0.5 : 0.0);
            }
            if (z > 0 && !model) {
                float t = u.t;
                float2 here = hmNear(hq, xp).ba;
                float hAd = hmNear(hq, (p - t * d) / u.texel).y, hBd = hmNear(hq, (p + (1.0 - t) * d) / u.texel).x;
                float inv = max(max(here.x, here.y), max(hAd, hBd));
                if (inv > 0.01) {
                    float wa = (1.0 - t) * (1.0 - hAd) + 1e-4, wb = t * (1.0 - hBd) + 1e-4;
                    float3 bg = (wa * rgb(ay, ac, s, p - t * d) + wb * rgb(by, bc, s, p + (1.0 - t) * d)) / (wa + wb);
                    g = mix(g, bg, inv);
                }
                float best = 0; float2 bw = 0;
                for (int c = 0; c < 8; c++) {
                    float4 tr = hmTile(hv, z, xp + float2((c & 2) ? 8.0 : -8.0, (c & 4) ? 8.0 : -8.0));
                    float2 uu = (c & 1) ? tr.ba : tr.rg;  // b -> a, px
                    if (length(uu) < 1.0) continue;
                    float2 w = -uu * u.texel;  // a -> b, uv
                    float sc = hmNear(hq, (p + (1.0 - t) * w) / u.texel).x * hmNear(hq, (p - t * w) / u.texel).y;
                    if (sc <= best) continue;
                    sc *= 1.0 - smoothstep(HMVP0, HMVP1, 255.0 * abs(ay.sample(s, p - t * w).r - by.sample(s, p + (1.0 - t) * w).r));
                    if (sc > best) { best = sc; bw = w; }
                }
                float m0 = HUD && hm.get_width() > 1 ? hm.sample(s, p).r : 0.0;
                if (HMVW1 > 0.0 && m0 > 0.0) {
                    // On the static mask, a HUD part that changed in place and no motion of its own explains it (the crosshair
                    // snapping back and fading at once): the nearer real frame there instead of both cross-faded.
                    float e = 255.0 * abs(ay.sample(s, p).r - by.sample(s, p).r);
                    float w = m0 * smoothstep(HMVW0, HMVW1, e) * (1.0 - smoothstep(0.1, 0.5, best));
                    if (w > 0.0) g = mix(g, t < 0.5 ? rgb(ay, ac, s, p) : fb, w);
                }
                if (HMVSWAP) {
                    // ponytail: experiment (fallback c), the nearer real frame as it is wherever a moving part is involved
                    float4 h0 = hmAt(hq, xp);
                    g = mix(g, t < 0.5 ? rgb(ay, ac, s, p) : fb, max(max(max(h0.x, h0.y), max(hAd, hBd)), best));
                } else if (best > 0.01) g = mix(g, mix(rgb(ay, ac, s, p - t * bw), rgb(by, bc, s, p + (1.0 - t) * bw), t), best);
                if (HMVDBG) g = mix(mix(g, float3(0, 0.4, 1), 0.5 * inv), float3(0, 1, 0), 0.6 * best);
            }
        }
        }
        if (HUDAP && u.t <= 1.0 && hargs[6] != 0u) {
            // T25: the weapon wheel fades in (hudDilate's gate): its whole area both frames unmoved, cross-faded, with a
            // smooth edge (HUDAPM 0: rectangle 750,240,1060,920, 1: ellipse in it; HUDAPT px wide), no per-block seams.
            float2 xp = p / u.texel;
            float w = HUDAPM == 0 ? smoothstep(0.0, HUDAPT, min(min(xp.x - 750.0, 1810.0 - xp.x), min(xp.y - 240.0, 1160.0 - xp.y)))
                                  : 1.0 - smoothstep(1.0 - HUDAPT / 460.0, 1.0, length((xp - float2(1280, 700)) / float2(530, 460)));
            if (w > 0.0) g = mix(g, mix(rgb(ay, ac, s, p), fb, u.t), w);
        }
        // Performance display, top left, in output pixels.
        float2 o = i.pos.xy - float2(24, 24);
        if (u.overlay.x > 0 && o.x >= 0 && o.y >= 0 && o.x < u.overlay.x && o.y < u.overlay.y) {
            float4 text = hud.read(uint2(o));
            g = g * (1.0 - text.a) + text.rgb;  // premultiplied (the old text panel: the same as mix)
        }
        return float4(g, 1);
    }

    // Finer motion, once per source frame: VideoToolbox gives one vector per 16 px block, in whole and
    // mostly coarse steps (on a slowly drifting car: 0, 4 px, 0 side by side). Chosen per pixel, such
    // vectors tear straight lines (logos, window frames). Each 8 px cell here takes the best of its own
    // and the eight neighbouring block vectors and no motion, judged over 16x16 px, walks to a better
    // whole pixel nearby and then to the sub-pixel position from the costs either side.
    // EDGES: a block that reaches outside a (or b) only over its samples inside both; fewer than a quarter inside: unknown,
    // EDGESU (a fair match: such a vector beats only candidates that fit worse). Judged against the repeated edge column
    // (clamp_to_edge), content come in over the edge lost its real motion to whatever matched the streak.
    static float sadEdge(texture2d<float> ay, texture2d<float> by, float2 c, float2 v) {
        constexpr sampler px(filter::linear, address::clamp_to_edge, coord::pixel);
        float2 fa = float2(ay.get_width(), ay.get_height());
        float sum = 0, n = 0;
        for (int y = -8; y < 8; y += SADY) for (int x = -8; x < 8; x += 2) {
            float2 q = c + float2(x + (SADY > 1 ? (y & 2) / 2 : 0), y) + 0.5;
            if (EDGESX ? (q.x + v.x < 0.0 || q.x + v.x > fa.x || q.x < 0.0 || q.x > fa.x) : (any(q + v < 0.0) || any(q + v > fa) || any(q < 0.0) || any(q > fa))) continue;
            sum += abs(ay.sample(px, q + v).r - by.sample(px, q).r); n += 1;
        }
        return n >= 32.0 / SADY ? sum / n : EDGESU;
    }
    static float sad(texture2d<float> ay, texture2d<float> by, float2 c, float2 v) {
        constexpr sampler px(filter::linear, address::clamp_to_edge, coord::pixel);
        if (EDGES) {
            float2 fa = float2(ay.get_width(), ay.get_height()), lo = min(c, c + v) - 8.0, hi = max(c, c + v) + 9.0;
            if (EDGESX ? (lo.x < 0.0 || hi.x > fa.x) : (any(lo < 0.0) || any(hi > fa))) return sadEdge(ay, by, c, v);
        }
        float sum = 0;
        for (int y = -8; y < 8; y += SADY) for (int x = -8; x < 8; x += 2) {
            float2 q = c + float2(x + (SADY > 1 ? (y & 2) / 2 : 0), y) + 0.5;  // SADY 2: rows staggered, still every column
            sum += abs(ay.sample(px, q + v).r - by.sample(px, q).r);
        }
        return sum / (128.0 / SADY);
    }
    // Down the cost to a better whole pixel, at most `steps` times; leaves the costs either side for the sub-pixel fit.
    static float2 step4(int e) { float s = (e & 1) ? 1.0 : -1.0; return e < 2 ? float2(s, 0) : float2(0, s); }  // 0 l, 1 r, 2 u, 3 d
    static float walk(texture2d<float> ay, texture2d<float> by, float2 c, thread float2 &v, int steps, thread float &l, thread float &r, thread float &u, thread float &d) {
        float best = sad(ay, by, c, v);
        float4 k = float4(sad(ay, by, c, v + float2(-1, 0)), sad(ay, by, c, v + float2(1, 0)), sad(ay, by, c, v + float2(0, -1)), sad(ay, by, c, v + float2(0, 1)));
        for (int step = 0; step < steps; step++) {
            float m = min(min(k.x, k.y), min(k.z, k.w));
            if (m >= best) break;
            int j = m == k.x ? 0 : m == k.y ? 1 : m == k.z ? 2 : 3;
            // One step on, the place it came from is a neighbour whose cost is known: three new costs, not four
            // (each lane its own three directions, so no lane waits for another's branch).
            int back = j ^ 1;
            v += step4(j);
            int e1 = (back + 1) & 3, e2 = (back + 2) & 3, e3 = (back + 3) & 3;
            float s1 = sad(ay, by, c, v + step4(e1)), s2 = sad(ay, by, c, v + step4(e2)), s3 = sad(ay, by, c, v + step4(e3));
            float4 nk;
            for (int e = 0; e < 4; e++) nk[e] = e == back ? best : e == e1 ? s1 : e == e2 ? s2 : s3;
            k = nk; best = m;
        }
        l = k.x; r = k.y; u = k.z; d = k.w;
        return best;
    }
    kernel void refine(texture2d<float> ay [[texture(0)]], texture2d<float> by [[texture(1)]], texture2d<float> coarse [[texture(2)]],
                       texture2d<float, access::write> out [[texture(3)]], texture2d<float, access::write> sure [[texture(4)]],
                       texture2d<float> prior [[texture(5)]], constant float4 &knobs [[buffer(0)]],
                       uint2 gid [[thread_position_in_grid]]) {
        float bias = knobs.x, lambda = knobs.y;
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        float2 cell = float2(by.get_width(), by.get_height()) / float2(out.get_width(), out.get_height());
        float2 c = (float2(gid) + 0.5) * cell;
        int2 last = int2(coarse.get_width(), coarse.get_height()) - 1;
        int2 home = int2(c / (float2(by.get_width(), by.get_height()) / float2(coarse.get_width(), coarse.get_height())));
        float4 own = coarse.read(uint2(clamp(home, int2(0), last)));
        // Repeating patterns (a logo of four equal rings, railings, windows) match one period off as well as
        // right; the block search found such vectors (24 px on a car moving 5). Every candidate pays for how far
        // it is from the motion around it (`prior`), which is also a candidate itself.
        float2 pv = prior.read(uint2(clamp(home, int2(0), last))).rg;
        // REFUNK: a block whose flow failed the check and found no fitting neighbour comes as exactly no motion (Motion.trust,
        // `stays`): a placeholder, not a measurement. As the own vector it pulled every candidate towards no motion (bias x
        // length). Next to a thin bar whose block failed (railing bars 8-12 px, 35-42 px motion) the 16 px windows on the flat
        // wall beside it fit any vector, kept no motion, and between the frames the bar tore into half-transparent copies.
        // There the motion around (`prior`) starts instead, no candidate pays for leaving it, and no motion pays what it paid
        // before against that motion (bias x its length): it still wins where it fits clearly better (a still thing in front).
        float zpen = 0.0;
        if (REFUNK && own.b < 0.5 && own.r == 0.0 && own.g == 0.0) { own.rg = pv; zpen = bias * length(pv); bias = 0.0; }
        float2 v = own.rg;
        float best = sad(ay, by, c, v) + lambda * length(v - pv) + MU * length(v);
        float pc = sad(ay, by, c, pv) + MU * length(pv);
        if (pc < best) { best = pc; v = pv; }
        half2 tried[25];  // the coarse field is half already: same values, half the registers
        int n = 0;
        // REFFAR: also the vectors 1 and 2 x REFFAR cells away in eight directions. Next to a car or player the camera
        // follows, Apple's flow carries their motion 30-60 px into the road around them (one vector per 10.7 px, smooth
        // across the edge): that background is drawn standing still, cut off where the moving road starts (the halo).
        // The right vector is only found further out.
        const int nFar = REFFAR > 0 ? 16 : 0;
        for (int q = 0; q < (2 * REFN + 1) * (2 * REFN + 1) + nFar; q++) {
            int nn = (2 * REFN + 1) * (2 * REFN + 1);
            int2 o;
            if (q < nn) o = int2(q % (2 * REFN + 1) - REFN, q / (2 * REFN + 1) - REFN);
            else { int k = q - nn, r = (k < 8 ? 1 : 2) * REFFAR, j = k & 7; o = r * int2(j == 0 || j == 4 || j == 5 ? 1 : j == 1 || j == 6 || j == 7 ? -1 : 0, j == 2 || j == 4 || j == 6 ? 1 : j == 3 || j == 5 || j == 7 ? -1 : 0); }
            int i = o.x, j = o.y;
            if (REFNX && q < nn && i != 0 && j != 0 && best < REFNXMIN) continue;  // REFNX: the near ones only left/right/up/down and zero unless the block still fits badly (REFNXMIN 0.02: diagonals only there; chain 4.55 -> 4.44 ms, 2x torn back to S10)
            if (n >= 25 || (q >= nn && best < FARMIN)) break;  // far ones only where nothing near matched well
            float2 m = (i == 0 && j == 0) ? float2(0) : coarse.read(uint2(clamp(home + int2(i, j), int2(0), last))).rg;
            bool seen = distance(m, own.rg) < 0.25;  // neighbours mostly agree: each vector judged once
            for (int k = 0; k < n; k++) seen = seen || distance(m, float2(tried[k])) < 0.25;
            if (seen) continue;
            tried[n++] = half2(m);
            float cost = sad(ay, by, c, m) + (q < nn ? bias * length(m - own.rg) : 0.0) + lambda * length(m - pv) + MU * length(m) + (m.x == 0.0 && m.y == 0.0 ? zpen : 0.0);  // far ones: own vector may be the wrong one
            if (cost < best) { best = cost; v = m; }
        }
        float l = 0, r = 0, u = 0, d = 0;
        best = walk(ay, by, c, v, WALK, l, r, u, d);  // from here on plain matching
        if (MU > 0) {
            // A repeating pattern matches whole periods off as well as right, and in between the two frames such a vector
            // tears it apart. Also from no motion, and the smaller vector wins unless the larger one matches clearly better.
            float2 v0 = float2(0); float l0, r0, u0, d0;
            float b0 = walk(ay, by, c, v0, 6, l0, r0, u0, d0);
            if (b0 + MU * length(v0) < best + MU * length(v)) { v = v0; best = b0; l = l0; r = r0; u = u0; d = d0; }
        }
        // FS (class 2: a thin bar nearer than the wall behind it moves faster, on the stairs 12-19 px more): no cell carries
        // its vector (Apple's block on the bar failed, the cells around carry the wall's), so the bar is drawn with the wall's
        // motion and breaks. Where the block still fits badly after the walk (FSMIN) and moves (FSV px), also try the motion
        // scaled along itself, 1.2-2.2x (parallax keeps the direction), each walked FSW px. Each pays FSB per px away from
        // the walked vector: only a clearly better fit wins (fit alone overfits; FSB 0.002 / 0.004 / 0.006: gta 2x noisy
        // 2.86 / 2.84 / 2.83, S15 2.84). FSMIN 0.03 -> 0.05: same pictures, field chain +0.50 -> +0.23 ms; FSW 1 loses the bar.
        // knobs.z: the pair's mean luma changed by FSL or more (a fade, `Renderer.fsl`): no search (there every candidate fits
        // badly and a scaled one won by chance: rng 7551-7560 lost 19.45 -> 20.06). Gating by the trust of the blocks
        // around instead, or by a relative gain, either kept that loss or lost the bar on the stairs (agents/gelaender).
        if (FS && knobs.z < 0.5 && best > FSMIN && length(v) > FSV) {
            float2 vb = v; float cb = best;
            for (int k = 0; k < 6; k++) {
                float2 v1 = round(vb * (1.2 + 0.2 * float(k))); float l1, r1, u1, d1;
                float b1 = walk(ay, by, c, v1, FSW, l1, r1, u1, d1);
                if (b1 + FSB * length(v1 - vb) < cb) { cb = b1 + FSB * length(v1 - vb); v = v1; best = b1; l = l1; r = r1; u = u1; d = d1; }
            }
        }
        // Equiangular fit (a sum of absolute differences is V-shaped around its minimum, not a parabola).
        float2 sub = float2((l - r) / (2.0 * max(max(l, r) - best, 1e-4)), (u - d) / (2.0 * max(max(u, d) - best, 1e-4)));
        v += clamp(sub, -0.5, 0.5);
        out.write(float4(v, own.b, own.a), gid);
        // How sharp the best match is: near 0 on flat colour. (Relative to the contrast around, Hu & Mordohai 2012, was measured:
        // halo ring 10.9 -> 10.4-10.8 but the game crop noisier and more torn, 5.6 -> 5.7-6.1 %, 20.2 -> 20.5-22.6 %.)
        sure.write(float4(max(0.25 * (l + r + u + d) - best, 0.0)), gid);
    }
    // The motion around each block: vector median of the 7x7 blocks around it (112 px, wider than most repeating patterns).
    kernel void prior(texture2d<float> coarse [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                      uint2 cell [[threadgroup_position_in_grid]], uint lane [[thread_index_in_simdgroup]]) {
        // One SIMD-group per block, each lane sums for one or two of the 49 (one thread for all 49 took 1.41 instead of 0.29 ms;
        // same sums in the same order, ties to the lowest index: the same result).
        threadgroup float2 tv[49]; threadgroup float tw[49];
        int2 last = int2(coarse.get_width(), coarse.get_height()) - 1;
        for (uint k = lane; k < 49; k += 32) { float4 b = coarse.read(uint2(clamp(int2(cell) + int2(int(k) % 7 - 3, int(k) / 7 - 3), int2(0), last))); tv[k] = b.rg; tw[k] = b.b + 0.01; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float best = 1e9; int bi = 24;
        for (uint i = lane; i < 49; i += 32) {
            float sum = 0;
            for (int k = 0; k < 49; k++) sum += tw[k] * (abs(tv[i].x - tv[k].x) + abs(tv[i].y - tv[k].y));
            if (sum < best) { best = sum; bi = int(i); }
        }
        float m = simd_min(best); int idx = simd_min(best == m && m < 1e9 ? bi : 1000);
        if (lane == 0) out.write(float4(tv[idx < 49 ? idx : 24], 0, 0), cell);
    }
    // Second round: per block, the vector of its sharpest cell (blue: how sharp), for a prior from our own field.
    kernel void gather(texture2d<float> cells [[texture(0)]], texture2d<float> sure [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                       uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        uint2 r = uint2(cells.get_width() / out.get_width(), cells.get_height() / out.get_height());
        float best = -1; float2 v = 0;
        for (uint j = 0; j < r.y; j++) for (uint i = 0; i < r.x; i++) {
            uint2 q = gid * r + uint2(i, j);
            float s = sure.read(q).r;
            if (s > best) { best = s; v = cells.read(q).rg; }
        }
        out.write(float4(v, 50.0 * best, 0), gid);
    }
    // Where a cell's match is not sharp (flat paint, sky) its vector is a guess, and pictures ahead look it up
    // all the same: the car's logo then moved with the paint's guess and tore. Each cell takes the weighted
    // median of the 5x5 cells around it, weighted by how sharp their matches are, so flat areas follow the
    // textured things around them; a sharp cell keeps its own (counted four times).
    kernel void smooth(texture2d<float> in [[texture(0)]], texture2d<float> sure [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                       texture2d<float> ay [[texture(3)]], texture2d<float> by [[texture(4)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        int2 last = int2(in.get_width(), in.get_height()) - 1;
        float2 v[25]; float w[25];
        for (int k = 0; k < 25; k++) {
            uint2 q = uint2(clamp(int2(gid) + int2(k % 5 - 2, k / 5 - 2), int2(0), last));
            v[k] = in.read(q).rg; w[k] = sure.read(q).r + 1e-4;
        }
        w[12] *= 4.0;
        float best = 1e9; float2 m = v[12];
        for (int i = 0; i < 25; i++) {
            float sum = 0;
            for (int k = 0; k < 25; k++) sum += w[k] * (abs(v[i].x - v[k].x) + abs(v[i].y - v[k].y));
            if (sum < best) { best = sum; m = v[i]; }
        }
        if (SMOOTHFIT > 0.0 && distance(m, v[12]) > 0.5) {
            // A cell next to something sharp and still (a black edge, a static player) got that thing's no-motion from the
            // median while its own vector matched clearly better: the background around a static object stood still, a
            // band 8-16 px wide drawn as a cross-fade (the noisy shadow). Keep the own vector where it fits clearly better.
            float2 c = (float2(gid) + 0.5) * float2(by.get_width(), by.get_height()) / float2(out.get_width(), out.get_height());
            if (sad(ay, by, c, v[12]) + SMOOTHFIT < sad(ay, by, c, m)) m = v[12];
        }
        if (SMOOTHFAST > 0.0 && length(v[12]) > length(m) + 1.0) {
            // ponytail: experiment, ties go to the faster vector: next to a car or player the camera follows, flat road
            // matches standing still as well as moving, and the median took the still thing's vector (the frozen patch).
            float2 c = (float2(gid) + 0.5) * float2(by.get_width(), by.get_height()) / float2(out.get_width(), out.get_height());
            if (sad(ay, by, c, v[12]) < sad(ay, by, c, m) + SMOOTHFAST) m = v[12];
        }
        out.write(float4(m, in.read(gid).ba), gid);
    }

    // Per pixel (or 2x2), once per source pair: whichever of the four surrounding cell vectors, their blend
    // or no motion fits best over 3x3 samples 2 px apart. The drawing then only looks it up: all pictures of
    // a pair agree, and `tidy` can remove single pixels that chose differently from all around them.
    // The dense field carried forward to the moment t: each texel of b's field goes to where its content is at t; where
    // several land on one place the one that fits best (b against a along its vector) wins, ties to the faster (nearer:
    // parallax). Key: 5 bits misfit, 7 bits slowness, 20 bits source texel; atomic min.
    kernel void splat(texture2d<float> fine [[texture(0)]], texture2d<float> ay [[texture(1)]], texture2d<float> by [[texture(2)]],
                      device atomic_uint *keys [[buffer(0)]], constant float &t [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
        uint W = fine.get_width(), H = fine.get_height();
        if (gid.x >= W || gid.y >= H) return;
        constexpr sampler px(filter::linear, address::clamp_to_edge, coord::pixel);
        float4 f = fine.read(gid);
        float2 cell = float2(by.get_width(), by.get_height()) / float2(W, H);
        float2 q = (float2(gid) + 0.5) * cell, v = f.rg, at = q + (1.0 - t) * v;
        float c = 0;
        for (int k = 0; k < 5; k++) { float2 o = float2(k == 1 ? -2 : k == 2 ? 2 : 0, k == 3 ? -2 : k == 4 ? 2 : 0); c += abs(by.sample(px, q + o).r - ay.sample(px, q + o + v).r); }
        c /= 5.0;
        uint cq = f.b < 0.5 ? 31u : min(uint(c * SPLATC), 31u), mq = 127u - min(uint(length(v) * 2.0), 127u);
        uint key = (cq << 27) | (mq << 20) | (gid.y * W + gid.x);
        float2 g = at / cell - (SPLATN > 1 ? 0.5 : 0.0);
        int2 b0 = int2(floor(g));
        for (int k = 0; k < SPLATN; k++) {
            int2 o = b0 + int2(k & 1, k >> 1);
            if (o.x >= 0 && o.y >= 0 && o.x < int(W) && o.y < int(H)) atomic_fetch_min_explicit(&keys[o.y * W + o.x], key, memory_order_relaxed);
        }
    }
    kernel void splatResolve(device const uint *keys [[buffer(0)]], texture2d<float> fine [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                             uint2 gid [[thread_position_in_grid]]) {
        uint W = fine.get_width();
        if (gid.x >= W || gid.y >= fine.get_height()) return;
        uint k = keys[gid.y * W + gid.x];
        if (k == 0xFFFFFFFFu) { out.write(float4(0), gid); return; }
        uint i = k & 0xFFFFFu;
        float4 f = fine.read(uint2(i % W, i / W));
        out.write(float4(f.rg, f.b, 1.0), gid);
    }

    kernel void choose(texture2d<float> ay [[texture(0)]], texture2d<float> by [[texture(1)]], texture2d<float> fine [[texture(2)]],
                       texture2d<float, access::write> out [[texture(3)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        constexpr sampler px(filter::linear, address::clamp_to_edge, coord::pixel);
        constexpr sampler uv(filter::linear, address::clamp_to_edge);
        constexpr sampler nearest(filter::nearest, address::clamp_to_edge);
        float2 frame = float2(by.get_width(), by.get_height()), size = float2(fine.get_width(), fine.get_height());
        float2 c = (float2(gid) + 0.5) * frame / float2(out.get_width(), out.get_height());
        float2 g = c / frame * size - 0.5, base = floor(g), f = g - base;
        float4 blend = fine.sample(uv, c / frame);
        float2 cand[6] = { blend.rg, float2(0),
            fine.sample(nearest, (base + 0.5) / size).rg, fine.sample(nearest, (base + float2(1.5, 0.5)) / size).rg,
            fine.sample(nearest, (base + float2(0.5, 1.5)) / size).rg, fine.sample(nearest, (base + 1.5) / size).rg };
        float w[6] = { 1, 0, (1 - f.x) * (1 - f.y), f.x * (1 - f.y), (1 - f.x) * f.y, f.x * f.y };
        float here[9];
        float spacing = SPACING;
        for (int k = 0; k < 9; k++) here[k] = by.sample(px, c + float2(k % 3 - 1, k / 3 - 1) * spacing).r;
        float best = 1e9, fit = 1; float2 chosen = blend.rg;
        for (int i = 0; i < 6; i++) {
            float cost = 0;
            if (EDGES && (EDGESX ? (c.x + cand[i].x - spacing < 0.0 || c.x + cand[i].x + spacing > frame.x) : (any(c + cand[i] - spacing < 0.0) || any(c + cand[i] + spacing > frame)))) {
                // EDGES: samples outside a do not count (see `sadEdge`); fewer than 3 inside: unknown, EDGESU
                float n = 0;
                for (int k = 0; k < 9; k++) { float2 q = c + float2(k % 3 - 1, k / 3 - 1) * spacing + cand[i];
                    if (EDGESX ? (q.x < 0.0 || q.x > frame.x) : (any(q < 0.0) || any(q > frame))) continue;
                    cost += abs(ay.sample(px, q).r - here[k]); n += 1; }
                cost = n >= 3.0 ? cost * 9.0 / n : 9.0 * EDGESU;
            } else
            for (int k = 0; k < 9; k++) cost += abs(ay.sample(px, c + float2(k % 3 - 1, k / 3 - 1) * spacing + cand[i]).r - here[k]);
            float score = cost / 9.0 - (i == 1 ? 0.005 : 0.02 * w[i]) + MUC * length(cand[i]);
            if (score < best) { best = score; chosen = cand[i]; fit = cost / 9.0; }
        }
        if (CHOOSEW) {
            // ponytail: experiment, the ring of 12 cells around the four: a thin thing (a pole, 8-12 px) whose own
            // cell took the background's vector may still have its vector one cell further out. No nearness bonus.
            for (int i = 0; i < 12; i++) {
                int2 o = i < 4 ? int2(i - 1, -1) : i < 8 ? int2(i - 5, 2) : i < 10 ? int2(-1, i - 8) : int2(2, i - 10);
                float2 v = fine.sample(nearest, (base + float2(o) + 0.5) / size).rg;
                float cost = 0;
                for (int k = 0; k < 9; k++) cost += abs(ay.sample(px, c + float2(k % 3 - 1, k / 3 - 1) * spacing + v).r - here[k]);
                float score = cost / 9.0 + CHOOSEWB + MUC * length(v);
                if (score < best) { best = score; chosen = v; fit = cost / 9.0; }
            }
        }
        // Blue: how well the content found in a matches, per pixel. Badly: it is not in a (uncovered between the
        // two frames, or come in over the frame's edge), and pictures between the frames take it from b alone.
        float2 inA = c + chosen;
        bool outside = any(inA < 0.0) || any(inA > frame);
        float trust = outside ? 0.0 : TRUST;
        out.write(float4(chosen, trust, fine.sample(nearest, c / frame).a), gid);
    }
    // 3x3 vector median: the neighbour's vector closest to all nine.
    kernel void tidy(texture2d<float> in [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], constant int &round [[buffer(0)]],
                     uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        int2 last = int2(in.get_width(), in.get_height()) - 1;
        float2 v[9];
        for (int k = 0; k < 9; k++) v[k] = in.read(uint2(clamp(int2(gid) + int2(k % 3 - 1, k / 3 - 1), int2(0), last))).rg;
        float best = 1e9; float2 m = v[4];
        // TIDYALT: only 5 candidates, the cross (+) in even rounds and the diagonals (x) in odd ones, each still
        // judged against all nine (as wmedian's WMALT; 45 instead of 81 distances).
        const int plus5[5] = { 4, 1, 3, 5, 7 }, xs5[5] = { 4, 0, 2, 6, 8 };
        if (TIDYALT && (round & 1)) {
            for (int c = 0; c < 5; c++) {
                int i = xs5[c]; float sum = 0;
                for (int k = 0; k < 9; k++) sum += abs(v[i].x - v[k].x) + abs(v[i].y - v[k].y);
                if (sum < best) { best = sum; m = v[i]; }
            }
        } else if (TIDYALT) {
            for (int c = 0; c < 5; c++) {
                int i = plus5[c]; float sum = 0;
                for (int k = 0; k < 9; k++) sum += abs(v[i].x - v[k].x) + abs(v[i].y - v[k].y);
                if (sum < best) { best = sum; m = v[i]; }
            }
        } else
        for (int i = 0; i < 9; i++) {
            float sum = 0;
            for (int k = 0; k < 9; k++) sum += abs(v[i].x - v[k].x) + abs(v[i].y - v[k].y);
            if (sum < best) { best = sum; m = v[i]; }
        }
        out.write(float4(m, in.read(gid).ba), gid);
    }

    // Weighted vector median guided by the newer frame (Sun, Roth, Black 2010 "Secrets of optical flow"): each
    // place takes the vector that is closest to those of neighbours that look like it. A border between two
    // motions snaps to the edge in the picture instead of sitting where the matching windows put it.
    kernel void wmedian(texture2d<float> in [[texture(0)]], texture2d<float> guide [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                        constant int &round [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        int2 last = int2(in.get_width(), in.get_height()) - 1;
        float2 size = float2(in.get_width(), in.get_height());
        // WMSIG of 1 or more: luma (0-1) never differs enough to matter, a plain median (no guide, fewer registers).
        bool guided = WMSIG < 1.0;
        float here = guided ? guide.sample(s, (float2(gid) + 0.5) / size).r : 0.0;
        half2 v[25]; half w[25];
        // WMN 13: the diamond of radius 2 instead of the full 5x5 (13 of 25 neighbours, a quarter of the pairs to compare).
        const int2 diamond[13] = { int2(0, 0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1), int2(-1, -1), int2(1, -1),
                                   int2(-1, 1), int2(1, 1), int2(-2, 0), int2(2, 0), int2(0, -2), int2(0, 2) };
        const int n = WMN;
        for (int k = 0; k < n; k++) {
            int2 o = n == 13 ? diamond[k] : int2(k % 5 - 2, k / 5 - 2);
            int2 q = clamp(int2(gid) + o * WMSTEP, int2(0), last);
            v[k] = half2(in.read(uint2(q)).rg);
            float dl = guided ? guide.sample(s, (float2(q) + 0.5) / size).r - here : 0.0;
            w[k] = half(exp(-dl * dl / (2.0 * WMSIG * WMSIG)));
        }
        float best = 1e9; int m = n == 13 ? 0 : 12;
        if (WMEPS > 0.0) {
            // All neighbours within WMEPS px of the centre (most of a picture): the median is the centre to within that.
            float spread = 0;
            for (int k = 0; k < n; k++) spread = max(spread, float(max(abs(v[k].x - v[m].x), abs(v[k].y - v[m].y))));
            if (spread < WMEPS) { out.write(in.read(gid), gid); return; }
        }
        // WMC 9: only the inner 3x3 as candidates, each still judged against all n (a median rarely sits at the rim).
        const int inner[9] = { 6, 7, 8, 11, 12, 13, 16, 17, 18 };
        // WMC 5: only the cross (centre and its four direct neighbours) as candidates.
        const int plus5[5] = { 12, 7, 11, 13, 17 };
        // WMALT: with WMC 5 every second round the diagonal cross instead (over the rounds all of the inner 3x3).
        // S14: 4 rounds of 5 candidates (+, x, +, x) instead of 3 of 9: chain 4.43 -> 4.11 ms, less noise everywhere
        // (GTA 1/3 4.08 -> 3.99). 5 candidates without alternating: GTA noisier (4.20); a pair table: 7 ms (spills).
        const int xs5[5] = { 12, 6, 8, 16, 18 };
        if (n == 25 && WMC == 5 && WMALT && (round & 1)) {
            for (int c = 0; c < 5; c++) {
                int i = xs5[c];
                float sum = 0;
                for (int k = 0; k < n; k++) sum += float(w[k] * (abs(v[i].x - v[k].x) + abs(v[i].y - v[k].y)));
                if (sum < best) { best = sum; m = i; }
            }
        } else
        for (int c = 0; c < (n == 25 && WMC == 9 ? 9 : n == 25 && WMC == 5 ? 5 : n); c++) {
            int i = n == 25 && WMC == 9 ? inner[c] : n == 25 && WMC == 5 ? plus5[c] : c;
            float sum = 0;
            for (int k = 0; k < n; k++) sum += float(w[k] * (abs(v[i].x - v[k].x) + abs(v[i].y - v[k].y)));
            if (sum < best) { best = sum; m = i; }
        }
        int2 qm = clamp(int2(gid) + (n == 13 ? diamond[m] : int2(m % 5 - 2, m / 5 - 2)) * WMSTEP, int2(0), last);
        out.write(in.read(uint2(qm)), gid);
    }

    // EDGEV: content that came into the picture over its edge between the two frames is not in a: its vectors were judged
    // against a's repeated outermost column (clamp_to_edge) and are noise (zero, or a neighbour's that happened to fit the
    // streak). Such a place takes the vector of the nearest place further in whose content a does show (Samsung US 8,050,325:
    // the nearest reliable block's vector copied out to the edge). Its own vector stays where a shows its content there and it
    // matched (trust): HUD at the edge, something moving otherwise.
    kernel void edgefix(texture2d<float> in [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        float4 own = in.read(gid), res = own;
        float2 size = float2(in.get_width(), in.get_height()), cell = float2(EDGEFW, EDGEFH) / size, frame = float2(EDGEFW, EDGEFH);
        float2 c = (float2(gid) + 0.5) * cell;
        const float steps[10] = { 16, 32, 64, 96, 128, 192, 256, 384, 512, 768 };
        for (int ax = 0; ax < 2; ax++) {
            float pos = c[ax], len = frame[ax];
            bool low = pos < 0.5 * len;
            if ((low ? pos : len - pos) > EDGEW) continue;
            float dir = low ? 1.0 : -1.0;
            float2 vref = 0; bool found = false;
            for (int k = 0; k < 10 && !found; k++) {
                float2 q = c; q[ax] += dir * steps[k];
                if (q[ax] < 0.0 || q[ax] >= len) break;
                float4 r = in.read(uint2(q / cell));
                float2 tq = q + r.rg;
                if (all(tq >= EDGEM) && all(tq <= frame - EDGEM) && r.b >= EDGERT) { vref = r.rg; found = true; }
            }
            if (!found) continue;
            float mine = c[ax] + vref[ax];
            if (mine >= 0.0 && mine <= len) continue;  // a shows it, moved as the place further in: the field's own vector stands
            float2 to = c + own.rg;
            bool ownOk = all(to >= EDGEM) && all(to <= frame - EDGEM) && own.b > EDGEOT;
            if (!ownOk) res.rg = vref;
        }
        out.write(res, gid);
    }

    // T25 weapon wheel fade-in (W1 1216: the wheel's boxes faint in a, whole in b, over a blurred picture that keeps
    // moving; the picture dragged b's boxes along the field = the "veil"). Two counts for hudDilate's gate, on every
    // HUDAPG-th texel of the HUD grid (one thread each, 1/16 of hudEvidence's; T25c: its own small pass, in hudEvidence
    // the tested texels held their whole SIMD groups for 50 gathers, +0.14 ms): sharp 2x2 blocks of b outside the wheel's
    // area (the game blurs the picture while the wheel is open), and places in the area where b is sharp and a nowhere
    // nearly as sharp within 8 px (appearing), or the other way round (vanishing: motion moves structure, both alike).
    kernel void hudGate(texture2d<float> ay [[texture(0)]], texture2d<float> by [[texture(2)]], device atomic_uint *args [[buffer(0)]],
                        uint2 tid [[thread_position_in_grid]]) {
        constexpr sampler uvn(filter::nearest, address::clamp_to_edge);
        float2 frame = float2(by.get_width(), by.get_height());
        uint2 gid = tid * HUDAPG;
        if (gid.x >= by.get_width() / 2 || gid.y >= by.get_height() / 2) return;
        float2 c = float2(gid) * 2.0 + 1.0;  // as hudEvidence: the centre of the 2x2 block, in px
        float4 yb4 = by.gather(uvn, c / frame);
        bool inRad = c.x >= 750.0 && c.y >= 240.0 && c.x < 1810.0 && c.y < 1160.0;  // analyse/live1/SZENEN.md
        uint sharp = !inRad && (max(max(yb4.x, yb4.y), max(yb4.z, yb4.w)) - min(min(yb4.x, yb4.y), min(yb4.z, yb4.w))) * 255.0 >= HUDAPS;
        uint n = simd_sum(sharp);
        if (simd_is_first() && n > 0) atomic_fetch_add_explicit(&args[3], n, memory_order_relaxed);
        if (inRad) {
            float wb = 0, wa = 0;
            for (int j = -2; j <= 2; j++)
                for (int i = -2; i <= 2; i++) {
                    float2 q = (c + float2(i, j) * 4.0) / frame;
                    float4 gb = by.gather(uvn, q), ga = ay.gather(uvn, q);
                    wb = max(wb, max(max(gb.x, gb.y), max(gb.z, gb.w)) - min(min(gb.x, gb.y), min(gb.z, gb.w)));
                    wa = max(wa, max(max(ga.x, ga.y), max(ga.z, ga.w)) - min(min(ga.x, ga.y), min(ga.z, ga.w)));
                }
            if (wb * 255.0 >= HUDAPS && wa <= HUDAPF * wb) atomic_fetch_add_explicit(&args[4], 1, memory_order_relaxed);
            else if (wa * 255.0 >= HUDAPS && wb <= HUDAPF * wa) atomic_fetch_add_explicit(&args[7], 1, memory_order_relaxed);
        }
    }

    // HUD evidence, once per source pair, one thread per 2x2 px (the dense field's grid): a score per place that grows
    // where the place stayed (nearly) the same (GTA 6's HUD is slightly see-through and the crosshair drifts a pixel a
    // frame with recoil: almost nothing of it is bit-identical, measured) while the motion around
    // says it should have changed (a, looked up along that motion, shows something else), shrinks where it changed, and
    // drops where its content clearly moved along the motion. The motion is the largest of the field here and 16 px
    // left/right/up/down: under a crosshair the field itself is often the HUD's own zero.
    kernel void hudEvidence(texture2d<float> ay [[texture(0)]], texture2d<float> ac [[texture(1)]], texture2d<float> by [[texture(2)]],
                            texture2d<float> bc [[texture(3)]], texture2d<float> mv [[texture(4)]], texture2d<float> inS [[texture(5)]],
                            texture2d<float, access::write> outS [[texture(6)]], device atomic_uint *args [[buffer(0)]],
                            uint2 gid [[thread_position_in_grid]]) {
        if (gid.x == 0 && gid.y == 0) atomic_store_explicit(&args[0], 0, memory_order_relaxed);  // hudDilate's list starts empty
        if (gid.x >= outS.get_width() || gid.y >= outS.get_height()) return;
        constexpr sampler px(filter::linear, address::clamp_to_edge, coord::pixel);
        constexpr sampler uvn(filter::nearest, address::clamp_to_edge);
        float2 frame = float2(by.get_width(), by.get_height());
        float2 c = float2(gid) * 2.0 + 1.0;  // centre of the 2x2 block, in px
        bool zone = true; int zbits = 0x7F;
        if (HUDZONES) {
            const float4 z[8] = { float4(1100, 540, 360, 360), float4(36, 1006, 432, 412), float4(880, 0, 800, 112), float4(20, 10, 360, 140),
                                  float4(2200, 10, 350, 260), float4(760, 1200, 1040, 150), float4(1900, 1280, 640, 140), float4(0, 0, 0, 0) };
            zone = false; zbits = 0;
            for (int k = 0; k < 7; k++) if (c.x >= z[k].x && c.y >= z[k].y && c.x < z[k].x + z[k].z && c.y < z[k].y + z[k].w) { zone = true; zbits |= 1 << k; }
        }
        // T23: the 2x2 px of a and b with one gather each (at their shared corner) instead of 8 reads; the same values.
        // gather order: x (0,1), y (1,1), z (1,0), w (0,0); yb4[k] is b at gid * 2 + (k & 1, k >> 1).
        float4 yb4 = by.gather(uvn, c / frame), d4 = abs(ay.gather(uvn, c / frame) - yb4);
        yb4 = yb4.wzxy;
        float still = max(max(d4.x, d4.y), max(d4.z, d4.w));
        float2 dc = abs(ac.read(gid).rg - bc.read(gid).rg);
        still = max(still, max(dc.x, dc.y)) * 255.0;
        float sc = inS.read(gid).r;
        // T23: no score and changed (most of a moving picture): it stays 0 whatever the motion says (only a place that
        // stood can gain, and outside the zones nothing makes a changed place stand), so the motion is not looked up.
        if (sc == 0.0 && still > HUDSTILL && !(HUDNEAR && zone)) { outS.write(float4(0), gid); return; }
        float2 v = 0;
        for (int k = 0; k < 5; k++) {
            float2 o = float2(k == 1 ? -HUDR : k == 2 ? HUDR : 0.0, k == 3 ? -HUDR : k == 4 ? HUDR : 0.0);
            float2 w = mv.sample(uvn, (c + o) / frame).rg;
            if (dot(w, w) > dot(v, v)) v = w;
        }
        // T24: subtitles and the call card are wide, high-contrast and still: Apple's flow and the field lock onto them and
        // say "no motion" over a region hundreds of px around them (anruf-dreh 5480: 0 over x 1160-1550, y 1150-1340 while
        // the picture behind moves 150 px; Apple's check had dropped the blocks there), so no probe 16 px away saw motion
        // and only the last letters next to the moving field got a mask; the rest was dragged along as copies where the
        // field turns. There (HUDGLOB 1: in the zones of HUDGLOBZ, bits of z[]: 0x60 subtitles and call card; 2: everywhere),
        // with no motion around: whether the picture around changed in place (8 probes 16 / 32 px away, a against b) while
        // this place stayed. All zones (0x7F) also held the world next to a passing pole on Remote Play footage (val pole
        // 1/3 detail lost 41.85 -> 42.31 %; 0x60: 41.85); a contrast gate instead made it worse (42.51).
        // F16d: the compass rules (bit 0x04 here and in HUDSEEZ) only on the bar's rows (y HUDBAR0-HUDBAR1, line and arrow):
        // the mission icons and letters below move with the camera's turn, and the rules held them (range 10696: blocky
        // icons in a picture that jumps).
        int zb = (c.y >= HUDBAR0 && c.y < HUDBAR1) ? zbits : (zbits & ~0x04);
        bool around = HUDGLOB > 0 && dot(v, v) < 4.0 && (HUDGLOB == 2 || (zb & HUDGLOBZ) != 0);
        float moved = 0;
        for (int k = 0; k < 4; k++) { uint2 q = gid * 2 + uint2(k & 1, k >> 1); moved += abs(ay.sample(px, float2(q) + 0.5 + v).r - yb4[k]); }
        moved *= 255.0 / 4.0;
        bool moving = length(v) >= 2.0;
        // HUDZONES (GTA 6 profile, T21): the nearly-still test only inside the HUD's fixed places (crosshair around the
        // centre, minimap, compass, bars, stars/ammo, subtitles, call card; analyse/live1/SZENEN.md); elsewhere only
        // the exact one. Everywhere (FG_HUDZONES=false) it also held parts of the world on lossy Remote Play footage
        // (gta 2x detail lost 23.62 -> 24.01 %, pole 2x 29.43 -> 29.98 %).
        if (HUDNEAR && zone && moving && still > HUDSTILL && moved > HUDMOVED && length(v) >= 4.0) {
            // Nearly still: a crosshair drifts a pixel a frame (recoil, aim) over a background moving 10-100. The best of
            // 13 small whole-pixel shifts (up to 2 px) over 4x4 px (every second one), only where neither stillness nor
            // the motion around fits (most of a moving picture fits its motion and never gets here).
            const int2 sh[13] = { int2(0, 0), int2(1, 0), int2(-1, 0), int2(0, 1), int2(0, -1), int2(2, 0), int2(-2, 0), int2(0, 2), int2(0, -2),
                                  int2(1, 1), int2(-1, 1), int2(1, -1), int2(-1, -1) };
            int2 last = int2(by.get_width(), by.get_height()) - 1;
            float yb[8]; int2 qs[8];
            for (int k = 0; k < 8; k++) { int j = k >> 1; qs[k] = clamp(int2(gid) * 2 + int2((k & 1) * 2 + (j & 1) - 1, j - 1), int2(0), last); yb[k] = by.read(uint2(qs[k])).r; }
            // Only on clear structure (a HUD mark against what is behind it: crosshair dot 150 of 255), and the small
            // shift must fit far better than the motion: on smooth or noisy places (lossy Remote Play footage) a small
            // shift matched by chance and the world was held (gta 2x: detail lost 23.6 -> 30.9 % without this gate).
            float lo = yb[0], hi = yb[0];
            for (int k = 1; k < 8; k++) { lo = min(lo, yb[k]); hi = max(hi, yb[k]); }
            float contrast = (hi - lo) * 255.0;
            // T23: the contrast first, and the shifts only until one fits: the best fits whenever one does (the same
            // answer as the smallest of all 13), so most places stop at the first shift or never look.
            if (contrast >= HUDCON)
                for (int s = 0; s < 13; s++) {
                    float e = 0;
                    for (int k = 0; k < 8; k++) e += abs(ay.read(uint2(clamp(qs[k] + sh[s], int2(0), last))).r - yb[k]);
                    e *= 255.0 / 8.0;
                    if (e <= min(HUDNEARE, HUDNEARC * contrast) && moved > max(HUDMOVED, HUDRATIO * e)) { still = 0.0; break; }
                }
        }
        if (around) {
            int2 last = int2(by.get_width(), by.get_height()) - 1;
            float changed = 0;
            for (int k = 0; k < 8; k++) {
                float r = k < 4 ? HUDR : 2.0 * HUDR; int j = k & 3;
                int2 q = clamp(int2(c) + int2(j == 0 ? -r : j == 1 ? r : 0.0, j == 2 ? -r : j == 3 ? r : 0.0), int2(0), last);
                changed = max(changed, abs(ay.read(uint2(q)).r - by.read(uint2(q)).r));
            }
            moving = true; moved = changed * 255.0;
        }
        // F16: the compass line is see-through: dark hair passing behind it changes the line by about a third of what
        // it changes the picture around (live2 541->543: line 11-13 of 255, around 34-42), far over HUDSTILL, so it never
        // counted as still and the hair dragged line, arrow and letters along (kompass-neigen 543/544); the field is zero
        // there (locked onto the line), so only the `around` test sees the change (HUDGLOBZ with the compass bit). In the zones of
        // HUDSEEZ (bits of z[], 0x04 compass): still enough when the change in place is a small part of what the motion
        // says should have changed.
        // F16b: only on clear structure (the line against what is behind it, as HUDCON for the nearly-still test): on a
        // smooth place a cut or fade changes the textured surroundings far more than the place itself, and the rule held
        // the old content there (ranges 260-310 and 8137-8146 worse without this; 10696-10699 comes from the compass
        // `around` test (HUDGLOBZ 0x64) and is still worse: open).
        if (HUDSEE > 0.0 && (zb & HUDSEEZ) != 0 && moving && moved > HUDSEEM && still <= HUDSEE * moved) {
            float lo = 1.0, hi = 0.0;
            for (int k = 0; k < 4; k++) {
                float4 gb = by.gather(uvn, (c + float2(k & 1 ? 1.0 : -1.0, k & 2 ? 1.0 : -1.0)) / frame);
                lo = min(lo, min(min(gb.x, gb.y), min(gb.z, gb.w))); hi = max(hi, max(max(gb.x, gb.y), max(gb.z, gb.w)));
            }
            if ((hi - lo) * 255.0 >= HUDSEEC) still = 0.0;
        }
        if (moving && still <= HUDSTILL && moved > HUDMOVED) sc = min(1.0, sc + HUDUP);
        else if (moving && !around && still > 8.0 && moved < 5.0) sc = max(0.0, sc - 0.5);
        else if (still > 8.0) sc *= HUDCHG;
        else sc *= HUDKEEP;
        outS.write(float4(sc), gid);
    }
    // The mask the picture uses: the score, on from HUDLO to HUDHI, widened by one block (2 px) for soft edges.
    // r: one block wider (drawn unmoved there); g: two blocks wider (a moved sample landing there is dropped: the
    // dark rim around the crosshair dot is often not in r, and its copies stayed as faint rings).
    // T23: one threadgroup per 8x8 texels (16x16 px): the score of 12x12 texels read once into threadgroup memory, the
    // 3x3 / 5x5 maxima separable (rows, then columns) instead of 25 texture reads per texel; plus the block's largest g
    // (`occ`), from which the fill and the picture know where the mask is not.
    kernel void hudDilate(texture2d<float> inS [[texture(0)]], texture2d<float, access::write> out [[texture(1)]],
                          texture2d<float, access::write> occ [[texture(2)]], device atomic_uint *args [[buffer(0)]],
                          device uint *list [[buffer(1)]], uint2 gid [[thread_position_in_grid]],
                          uint2 lid [[thread_position_in_threadgroup]], uint2 tg [[threadgroup_position_in_grid]],
                          uint li [[thread_index_in_threadgroup]], uint si [[simdgroup_index_in_threadgroup]], uint sl [[thread_index_in_simdgroup]]) {
        threadgroup half tile[12][12], h1[12][8], h2[12][8];
        threadgroup float part[2];
        int2 last = int2(inS.get_width(), inS.get_height()) - 1, base = int2(tg) * 8 - 2;
        if (HUDAP && all(tg == 0) && li == 0) {
            // T25: the wheel fades in when the picture outside it is blurred (few sharp blocks) and many places appear in
            // this pair, few in the last (an open wheel's selection jump is not a fade): the picture cross-fades the
            // wheel's area unmoved (args[6], read by fs).
            uint sharpOut = atomic_load_explicit(&args[3], memory_order_relaxed), now = atomic_load_explicit(&args[4], memory_order_relaxed);
            uint before = atomic_load_explicit(&args[5], memory_order_relaxed), gone = atomic_load_explicit(&args[7], memory_order_relaxed);
            atomic_store_explicit(&args[6], sharpOut < uint(HUDAPB) && now >= uint(HUDAPN) && now > 4 * before && float(now) >= HUDAPV * float(gone) ? 1u : 0u, memory_order_relaxed);
            // T25b: the next pair's counts from 0, this pair's appearing kept as "before" (here, not in a blit encoder:
            // only this thread reads them, and the next pair's evidence runs after this dispatch).
            atomic_store_explicit(&args[5], now, memory_order_relaxed);
            atomic_store_explicit(&args[3], 0u, memory_order_relaxed); atomic_store_explicit(&args[4], 0u, memory_order_relaxed);
            atomic_store_explicit(&args[7], 0u, memory_order_relaxed);
        }
        for (uint k = li; k < 144; k += 64) tile[k / 12][k % 12] = half(inS.read(uint2(clamp(base + int2(k % 12, k / 12), int2(0), last))).r);
        threadgroup_barrier(mem_flags::mem_threadgroup);
        for (uint k = li; k < 96; k += 64) {
            uint r = k / 8, c = k % 8;
            half m1 = max(tile[r][c + 1], max(tile[r][c + 2], tile[r][c + 3]));
            h1[r][c] = m1; h2[r][c] = max(m1, max(tile[r][c], tile[r][c + 4]));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float m = max(h1[lid.y + 1][lid.x], max(h1[lid.y + 2][lid.x], h1[lid.y + 3][lid.x]));
        float m2 = max(max(h2[lid.y][lid.x], h2[lid.y + 1][lid.x]), max(max(h2[lid.y + 2][lid.x], h2[lid.y + 3][lid.x]), h2[lid.y + 4][lid.x]));
        float r = smoothstep(HUDLO, HUDHI, m), g = smoothstep(HUDLO, HUDHI, HUDWIDE ? m2 : m);
        bool inside = gid.x < out.get_width() && gid.y < out.get_height();
        if (inside) out.write(float4(r, g, 0, 0), gid);
        float gm = simd_max(inside ? g : 0.0);
        if (sl == 0) part[si] = gm;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (li == 0) {
            float o = max(part[0], part[1]);
            occ.write(float4(o), tg);
            // The blocks the fill has to look at (a few of 14400): appended, args[0] is the fill's threadgroup count.
            // 0.44: a little below its own test (0.45 on the stored half), it tests again.
            if (o >= 0.44) list[atomic_fetch_add_explicit(&args[0], 1, memory_order_relaxed)] = tg.x | (tg.y << 16);
        }
    }
    // How far the mask is: per block, the distance (in blocks, largest of x and y) to the nearest block with g > 0, along
    // the row first, then over the column (exact, separable), looked for up to HUDFAR blocks away: farther says
    // HUDFAR + 1 (the picture then skips the mask only for motion up to (HUDFAR * 16 - 3) px, still exact).
    kernel void hudDistRow(texture2d<float> occ [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        float best = HUDFAR + 1.0;
        int x0 = max(int(gid.x) - HUDFAR, 0), x1 = min(int(gid.x) + HUDFAR, int(occ.get_width()) - 1);
        for (int x = x0; x <= x1; x++) if (occ.read(uint2(x, gid.y)).r > 0.0) best = min(best, abs(float(x) - float(gid.x)));
        out.write(float4(best), gid);
    }
    kernel void hudDistCol(texture2d<float> row [[texture(0)]], texture2d<float, access::write> out [[texture(1)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        float best = HUDFAR + 1.0;
        int y0 = max(int(gid.y) - HUDFAR, 0), y1 = min(int(gid.y) + HUDFAR, int(row.get_height()) - 1);
        for (int y = y0; y <= y1; y++) best = min(best, max(abs(float(y) - float(gid.y)), row.read(uint2(gid.x, y)).r));
        out.write(float4(best), gid);
    }

    // Motion under the HUD from the background around it: the HUD's own (near) zero there made the soft band between
    // motions (BND) blur a rim around the crosshair, and lookups landing on it stood the background still. Per field
    // texel on the mask: the L1-medoid of the first unmasked texels in 8 directions (2, 4, 8, 12 texels out).
    // T23: in place, one threadgroup per mask block listed by hudDilate (indirect), blocks without mask (`occ`) leave at
    // once. Written are only texels on the mask (r >= 0.5), read only texels off it (r < 0.1) and the own one: no copy
    // needed, the same result.
    kernel void hudFill(texture2d<float, access::read_write> f [[texture(0)]], texture2d<float> mask [[texture(1)]], texture2d<float> occ [[texture(2)]],
                        const device uint *list [[buffer(0)]], uint2 lid [[thread_position_in_threadgroup]], uint2 tgi [[threadgroup_position_in_grid]]) {
        uint2 tg = uint2(list[tgi.x] & 0xFFFF, list[tgi.x] >> 16), gid = tg * 8 + lid;
        if (occ.read(tg).r < 0.45) return;  // r <= g: no texel of this block on the mask
        if (gid.x >= f.get_width() || gid.y >= f.get_height() || mask.read(gid).r < 0.5) return;
        int2 last = int2(f.get_width(), f.get_height()) - 1;
        float2 v[8]; int n = 0;
        const float rs[4] = { 2, 4, 8, 12 };
        for (int k = 0; k < 8; k++) {
            float2 dir = float2(cos(0.785398 * k), sin(0.785398 * k));
            for (int r = 0; r < 4; r++) {
                int2 q = clamp(int2(gid) + int2(round(dir * rs[r])), int2(0), last);
                if (mask.read(uint2(q)).r < 0.1) { v[n++] = f.read(uint2(q)).rg; break; }
            }
        }
        if (n == 0) return;
        float best = 1e9; float2 m = v[0];
        for (int i = 0; i < n; i++) {
            float sum = 0;
            for (int k = 0; k < n; k++) sum += abs(v[i].x - v[k].x) + abs(v[i].y - v[k].y);
            if (sum < best) { best = sum; m = v[i]; }
        }
        f.write(float4(m, f.read(gid).ba), gid);
    }

    // HUD with its own motion (T25, GTA 6 profile): the crosshair spreads and contracts while shooting, the compass
    // letters slide while the camera turns. Neither stands still (no static mask) nor moves with the picture behind it:
    // the static mask drew both states cross-faded on the spot, the field dragged them along the background (doubled,
    // pale). Here: the HUD parts' own motion per 16 px tile, which pixels of each frame belong to them, and the picture
    // draws them once, moved to where they are at t, and the background behind them without them.
    // One threadgroup (256) per tile, a 24x24 px window around it: all offsets within the range in 2 px steps on the
    // brightest and darkest pixel of each 2x2 (a 2 px thin bar keeps its full contrast; on 2x2 means it faded into the
    // road and the road's motion won), the best one and the best one more than 2 px away from it (one of the two is
    // mostly the background, the other the HUD part over it), each then +-1 px at full resolution. Out: both offsets (px, b -> a).
    kernel void hudMoveTiles(texture2d<float> ay [[texture(0)]], texture2d<float> by [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                             uint tg [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]],
                             uint lane [[thread_index_in_simdgroup]], uint sg [[simdgroup_index_in_threadgroup]]) {
        threadgroup half2 bb[144]; threadgroup half2 ab[1296]; threadgroup float cost[625];
        threadgroup float rc[8]; threadgroup int ri[8]; threadgroup float rs[8][18];
        if (!HMVZ1 && tg < 529) return;  // crosshair zone off (the model covers the pistol crosshair)
        int z = tg < 529 ? 0 : 1, k = z == 0 ? int(tg) : int(tg) - 529;
        int nx = int(HMZ[z].z) / 16;
        int2 tile = int2(k % nx, k / nx);
        int2 w0 = int2(HMZ[z].xy) + tile * 16 - 4;  // window origin, px
        int2 R = HMR[z];
        int aw = 12 + 2 * R.x, ah = 12 + 2 * R.y;
        int2 last = int2(by.get_width(), by.get_height()) - 1;
        for (uint i = tid; i < 144; i += 256) {
            int2 x = w0 + 2 * int2(i % 12, i / 12);
            float v0 = by.read(uint2(clamp(x, int2(0), last))).r, v1 = by.read(uint2(clamp(x + int2(1, 0), int2(0), last))).r;
            float v2 = by.read(uint2(clamp(x + int2(0, 1), int2(0), last))).r, v3 = by.read(uint2(clamp(x + int2(1, 1), int2(0), last))).r;
            bb[i] = half2(max(max(v0, v1), max(v2, v3)), min(min(v0, v1), min(v2, v3)));
        }
        for (int i = int(tid); i < aw * ah; i += 256) {
            int2 x = w0 - 2 * R + 2 * int2(i % aw, i / aw);
            float v0 = ay.read(uint2(clamp(x, int2(0), last))).r, v1 = ay.read(uint2(clamp(x + int2(1, 0), int2(0), last))).r;
            float v2 = ay.read(uint2(clamp(x + int2(0, 1), int2(0), last))).r, v3 = ay.read(uint2(clamp(x + int2(1, 1), int2(0), last))).r;
            ab[i] = half2(max(max(v0, v1), max(v2, v3)), min(min(v0, v1), min(v2, v3)));
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        int cw = 2 * R.x + 1, nc = cw * (2 * R.y + 1);
        float best = 1e9; int bi = 0;
        for (int c = int(tid); c < nc; c += 256) {
            int cx = c % cw, cy = c / cw;  // offset + R
            half sum = 0;
            for (int j = 0; j < 12; j++) for (int i = 0; i < 12; i++) { half2 e = abs(bb[j * 12 + i] - ab[(j + cy) * aw + i + cx]); sum += e.x + e.y; }
            float f = float(sum) + 1e-3 * float(abs(cx - R.x) + abs(cy - R.y));  // ties: the smaller offset
            cost[c] = f;
            if (f < best) { best = f; bi = c; }
        }
        float m = simd_min(best); int idx = simd_min(best == m ? bi : 100000);
        if (lane == 0) { rc[sg] = m; ri[sg] = idx; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float m1 = rc[0]; int i1 = ri[0];
        for (int s = 1; s < 8; s++) if (rc[s] < m1 || (rc[s] == m1 && ri[s] < i1)) { m1 = rc[s]; i1 = ri[s]; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        // the best one more than one step (2 px) away from it
        best = 1e9; bi = 0;
        for (int c = int(tid); c < nc; c += 256) {
            if (abs(c % cw - i1 % cw) <= 1 && abs(c / cw - i1 / cw) <= 1) continue;
            if (cost[c] < best) { best = cost[c]; bi = c; }
        }
        m = simd_min(best); idx = simd_min(best == m ? bi : 100000);
        if (lane == 0) { rc[sg] = m; ri[sg] = idx; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        float m2 = rc[0]; int i2 = ri[0];
        for (int s = 1; s < 8; s++) if (rc[s] < m2 || (rc[s] == m2 && ri[s] < i2)) { m2 = rc[s]; i2 = ri[s]; }
        int2 u1 = 2 * (int2(i1 % cw, i1 / cw) - R), u2 = 2 * (int2(i2 % cw, i2 / cw) - R);
        // +-1 px around each at full resolution over the 24x24 window
        float part[18] = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 };
        for (uint i = tid; i < 576; i += 256) {
            int2 x = w0 + int2(i % 24, i / 24);
            float vb = by.read(uint2(clamp(x, int2(0), last))).r;
            for (int d = 0; d < 9; d++) {
                int2 o = int2(d % 3 - 1, d / 3 - 1);
                part[d] += abs(vb - ay.read(uint2(clamp(x + u1 + o, int2(0), last))).r);
                part[9 + d] += abs(vb - ay.read(uint2(clamp(x + u2 + o, int2(0), last))).r);
            }
        }
        for (int d = 0; d < 18; d++) { float s = simd_sum(part[d]); if (lane == 0) rs[sg][d] = s; }
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0) {
            float tot[18];
            for (int d = 0; d < 18; d++) { tot[d] = 0; for (int s = 0; s < 8; s++) tot[d] += rs[s][d]; }
            int b1 = 4, b2 = 13;
            for (int d = 0; d < 9; d++) { if (tot[d] < tot[b1]) b1 = d; if (tot[9 + d] < tot[b2]) b2 = 9 + d; }
            out.write(float4(float2(u1 + int2(b1 % 3 - 1, b1 / 3 - 1)), float2(u2 + int2((b2 - 9) % 3 - 1, (b2 - 9) / 3 - 1))), uint2(tile + int2(0, HMROW[z])));
        }
    }
    // Per 2x2 px in the zones (atlas from HMAX, HMAY): does b's content here belong to a HUD part that moves by itself
    // (b), does a's (a)? Yes where it matches the other frame along one of the offsets of its tile and the 4 tiles next
    // to it (4x4 px), clearly better than along the background's motion (the field, filled under the HUD), and there is
    // contrast. Out: b, a, and both strictly (also clearly better than unmoved).
    kernel void hudMoveMask(texture2d<float> ay [[texture(0)]], texture2d<float> by [[texture(1)]], texture2d<float> mv [[texture(2)]],
                            texture2d<float> tiles [[texture(3)]], texture2d<float, access::write> out [[texture(4)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= out.get_width() || gid.y >= out.get_height()) return;
        float2 q0 = float2(HMAX, HMAY) + float2(gid) * 2.0;
        int z = hmZone(q0 + 1.0);
        if (z == 0) { out.write(float4(0), gid); return; }
        constexpr sampler lin(filter::linear, address::clamp_to_edge, coord::pixel);
        constexpr sampler nn(filter::nearest, address::clamp_to_edge);
        int2 last = int2(by.get_width(), by.get_height()) - 1;
        float vb[16], va[16];
        float loB = 1, hiB = 0, loA = 1, hiA = 0, e0 = 0;
        for (int k = 0; k < 16; k++) {
            int2 x = clamp(int2(q0) + int2(k % 4 - 1, k / 4 - 1), int2(0), last);
            vb[k] = by.read(uint2(x)).r; va[k] = ay.read(uint2(x)).r;
            loB = min(loB, vb[k]); hiB = max(hiB, vb[k]); loA = min(loA, va[k]); hiA = max(hiA, va[k]);
            e0 += abs(vb[k] - va[k]);
        }
        if (max(hiB - loB, hiA - loA) * 255.0 <= HMVC0) { out.write(float4(0), gid); return; }  // no structure in either frame
        float2 v = mv.sample(nn, (q0 + 1.0) / float2(by.get_width(), by.get_height())).rg;  // background, b -> a, px
        float eBgB = 0, eBgA = 0;
        for (int k = 0; k < 16; k++) {
            float2 x = q0 + float2(k % 4 - 1, k / 4 - 1) + 0.5;
            eBgB += abs(vb[k] - ay.sample(lin, x + v).r); eBgA += abs(va[k] - by.sample(lin, x - v).r);
        }
        eBgB *= 255.0 / 16.0; eBgA *= 255.0 / 16.0; e0 *= 255.0 / 16.0;
        float hB = 0, hA = 0, sB2 = 0, sA2 = 0;
        const int2 nb[5] = { int2(0), int2(-1, 0), int2(1, 0), int2(0, -1), int2(0, 1) };
        float2 seen[10]; int ns = 0;
        for (int c = 0; c < 10; c++) {
            float4 tr = hmTile(tiles, z, q0 + 1.0 + float2(nb[c >> 1]) * 16.0);
            float2 u = (c & 1) ? tr.ba : tr.rg;
            if (length(u) < 1.0 || length(u - v) < 2.0) continue;  // not moving, or the background's
            bool dup = false;
            for (int j = 0; j < ns; j++) dup = dup || all(seen[j] == u);
            if (dup) continue;
            seen[ns++] = u;
            float eB = 0, eA = 0;
            for (int k = 0; k < 16; k++) {
                int2 x = clamp(int2(q0) + int2(k % 4 - 1, k / 4 - 1), int2(0), last);
                eB += abs(vb[k] - ay.read(uint2(clamp(x + int2(u), int2(0), last))).r);
                eA += abs(va[k] - by.read(uint2(clamp(x - int2(u), int2(0), last))).r);
            }
            eB *= 255.0 / 16.0; eA *= 255.0 / 16.0;
            float sB = (1.0 - smoothstep(HMVE0, HMVE1, eB)) * smoothstep(HMVR0, HMVR1, eBgB / max(eB, 2.0)) * smoothstep(HMVC0, HMVC1, (hiB - loB) * 255.0);
            float sA = (1.0 - smoothstep(HMVE0, HMVE1, eA)) * smoothstep(HMVR0, HMVR1, eBgA / max(eA, 2.0)) * smoothstep(HMVC0, HMVC1, (hiA - loA) * 255.0);
            hB = max(hB, sB); hA = max(hA, sA);
            // strict: and not just as well unmoved (a bar's middle sliding along itself, a static line along a horizontal offset)
            sB2 = max(sB2, sB * smoothstep(HMVS0, HMVS1, e0 / max(eB, 2.0))); sA2 = max(sA2, sA * smoothstep(HMVS0, HMVS1, e0 / max(eA, 2.0)));
        }
        out.write(float4(hB, hA, sB2, sA2), gid);
    }

    // GTA 6 pistol crosshair in a (threadgroup 0) and b (1): per spread s 0..45 and sideways cx -2..2 the contrast
    // (white rows minus the outline below, 0-255) of its weakest bar, the best one. Out: float4(s, cx, contrast, 0).
    static float hcContrast(texture2d<float> y, int sp, int cx) {
        float L = 0, R = 0, V = 0;
        for (int x = 0; x < 13; x++) {
            L += y.read(uint2(1260 - sp + cx + x, 719)).r + y.read(uint2(1260 - sp + cx + x, 720)).r - y.read(uint2(1260 - sp + cx + x, 721)).r - y.read(uint2(1260 - sp + cx + x, 722)).r;
            R += y.read(uint2(1288 + sp + cx + x, 719)).r + y.read(uint2(1288 + sp + cx + x, 720)).r - y.read(uint2(1288 + sp + cx + x, 721)).r - y.read(uint2(1288 + sp + cx + x, 722)).r;
        }
        for (int j = 0; j < 14; j++)
            V += y.read(uint2(1279 + cx, 726 + sp + j)).r + y.read(uint2(1280 + cx, 726 + sp + j)).r - y.read(uint2(1281 + cx, 726 + sp + j)).r - y.read(uint2(1282 + cx, 726 + sp + j)).r;
        return 255.0 * min(min(L, R) / 26.0, V / 28.0);
    }
    kernel void hudCross(texture2d<float> ay [[texture(0)]], texture2d<float> by [[texture(1)]], texture2d<float, access::write> out [[texture(2)]],
                         uint tg [[threadgroup_position_in_grid]], uint tid [[thread_index_in_threadgroup]]) {
        threadgroup float cs[256];
        int sp = int(tid) / 5, cx = int(tid) % 5 - 2;
        cs[tid] = tid < 230 ? (tg == 0 ? hcContrast(ay, sp, cx) : hcContrast(by, sp, cx)) : -1e9;
        threadgroup_barrier(mem_flags::mem_threadgroup);
        if (tid == 0) {
            int bi = 0;
            for (int i = 1; i < 230; i++) if (cs[i] > cs[bi]) bi = i;
            out.write(float4(float(bi / 5), float(bi % 5 - 2), cs[bi], 0), uint2(tg, 0));
        }
    }

    struct US { float strips, protect, stripH, frameH, overlap, unused; float2 overlay; float offsets[8]; };

    // Standard mode: t[2k], t[2k+1] are strip k of a generated frame, cross-faded where strips overlap;
    // t[12..13] and t[14..15] the source frames before and after it.
    fragment float4 fsStrips(VOut i [[stage_in]], array<texture2d<float>, 16> t [[texture(0)]], texture2d<float> hud [[texture(16)]], constant US &u [[buffer(0)]]) {
        constexpr sampler s(filter::linear, address::clamp_to_edge);
        float row = i.uv.y * u.frameH;
        float3 sum = 0; float weights = 0;
        for (int k = 0; k < int(u.strips); k++) {
            float top = u.offsets[k];
            float w = clamp(min(row - top + 1.0, top + u.stripH - row), 0.0, u.overlap);
            if (w > 0) { sum += w * rgb(t[2 * k], t[2 * k + 1], s, float2(i.uv.x, (row - top) / u.stripH)); weights += w; }
        }
        float3 g = sum / weights;
        // Static protect: a pixel that is the same in both source frames is the same in between (HUD, text, minimap).
        if (u.protect > 0) {
            float3 fa = rgb(t[12], t[13], s, i.uv), d = abs(fa - rgb(t[14], t[15], s, i.uv));
            g = mix(g, fa, 1.0 - smoothstep(0.015, 0.04, max(d.r, max(d.g, d.b))));
        }
        float2 o = i.pos.xy - float2(24, 24);
        if (u.overlay.x > 0 && o.x >= 0 && o.y >= 0 && o.x < u.overlay.x && o.y < u.overlay.y) {
            float4 text = hud.read(uint2(o));
            g = g * (1.0 - text.a) + text.rgb;  // premultiplied (the old text panel: the same as mix)
        }
        return float4(g, 1);
    }
    """

    init(stats: Stats) throws {
        self.stats = stats
        commands = device.makeCommandQueue()!; fieldCommands = device.makeCommandQueue()!
        let env = ProcessInfo.processInfo.environment  // ponytail: shader variants while tuning
        let source = "#define TRUST \(env["FG_TRUST"] ?? "(1.0 - smoothstep(0.03, 0.08, fit)) * fine.sample(nearest, c / frame).b")\n#define SPACING \(env["FG_SPACING"] ?? "2.0")\n#define AGREE \(env["FG_AGREE"] ?? "1.0")\n#define REPLACE \(env["FG_REPLACE"] ?? "!validB")\n#define OCC \(env["FG_OCC"] ?? "true")\n#define BILAT \(env["FG_BILAT"] ?? "false")\n#define PICK \(env["FG_PICK"] ?? "false")\n#define SOFT \(env["FG_SOFT"] ?? "false")\n#define SOFTS \(env["FG_SOFTS"] ?? "2.0")\n#define PR \(env["FG_PR"] ?? "4.0")\n#define PBIAS \(env["FG_PBIAS"] ?? "0.01")\n#define PMAX \(env["FG_PMAX"] ?? "0.06")\n#define AS \(Renderer.prevA ? "-1.0" : "1.0")\n#define SAFECOL \(env["FG_SAFECOL"] ?? "g")\n#define SAFELO \(env["FG_SAFELO"] ?? "0.1")\n#define SAFEHI \(env["FG_SAFEHI"] ?? "0.3")\n#define WMSTEP \(env["FG_WMSTEP"] ?? "2")\n#define WMSIG \(env["FG_WMSIG"] ?? "10")\n#define BND \(env["FG_BND"] ?? "true")\n#define BNDD \(env["FG_BNDD"] ?? "12.0")\n#define BNDLO \(env["FG_BNDLO"] ?? "0.3")\n#define BNDHI \(env["FG_BNDHI"] ?? "1.5")\n#define BNDR \(env["FG_BNDR"] ?? "mix(0.4, 0.5, saturate(abs(t - 0.5) * 6.0))")\n#define BNDCOL \(env["FG_BNDCOL"] ?? "mix(lowr(ay, ac, s, p - t * d, u.texel, BNDR), lowr(by, bc, s, p + (1.0 - t) * d, u.texel, BNDR), tb)")\n#define FIELDLIN \(env["FG_FIELDLIN"] ?? "true")\n#define MH \(env["FG_MH"] ?? "false")\n#define MHSIG \(env["FG_MHSIG"] ?? "0.03")\n#define MHSPREAD \(env["FG_MHSPREAD"] ?? "1.0")\n#define MHAMT \(env["FG_MHAMT"] ?? "1.0")\n#define OCCDBG \(env["FG_OCCDBG"] ?? "false")\n#define DBGCOL \(env["FG_DBGCOL"] ?? "float3(0)")\n#define BILATM \(env["FG_BILATM"] ?? "0.01")\n#define TWOBAND \(env["FG_TWOBAND"] ?? "false")\n#define LOWR \(env["FG_LOWR"] ?? "1.0")\n#define LUMA \(env["FG_LUMA"] ?? "y.sample(s, uv).r")\n#define NEAR \(env["FG_NEAR"] ?? "mix(fromA, fromB, tb)")\n#define RETIME \(env["FG_RETIME"] ?? "false")\n#define RTLO \(env["FG_RTLO"] ?? "0.05")\n#define RTHI \(env["FG_RTHI"] ?? "0.3")\n#define RTROB \(env["FG_RTROB"] ?? "med3(a3, b3, 0.5 * (rgb(ay, ac, s, p) + fb))")\n#define OCCSOFT \(env["FG_OCCSOFT"] ?? "false")\n#define M2M \(env["FG_M2M"] ?? "false")\n#define MED3W \(env["FG_MED3W"] ?? "0.0")\n#define MED3C \(env["FG_MED3C"] ?? "0.5 * (rgb(ay, ac, s, p) + fb)")\n#define VCLIP \(env["FG_VCLIP"] ?? "false")\n#define VCG \(env["FG_VCG"] ?? "1.0")\n#define SEEDNN \(env["FG_SEEDNN"] ?? "false")\n#define MIXW \(env["FG_MIXW"] ?? "tb")\n#define EXSOFT \(env["FG_EXSOFT"] ?? "false")\n#define MU \(env["FG_MU"] ?? "0.0")\n#define MUC \(env["FG_MUC"] ?? "0.0")\n#define PROTN \(env["FG_PROTN"] ?? "3.0")\n#define SPLATN \(env["FG_SPLATN"] ?? "1")\n#define SPLATC \(env["FG_SPLATC"] ?? "128.0")\n#define CHOOSEW \(env["FG_CHOOSEW"] ?? "false")\n#define OCCB \(env["FG_OCCB"] ?? "true")\n#define OCCBR \(env["FG_OCCBR"] ?? "16.0")\n#define OCCBTA \(env["FG_OCCBTA"] ?? "0.25")\n#define OCCBTA0 \(env["FG_OCCBTA0"] ?? "3.0")\n#define OCCBE \(env["FG_OCCBE"] ?? "0.08")\n#define OCCBFAST \(env["FG_OCCBFAST"] ?? "false")\n#define OCCBS \(env["FG_OCCBS"] ?? "0.0")\n#define OCCBE0 \(env["FG_OCCBE0"] ?? "0.03")\n#define OCCBE1 \(env["FG_OCCBE1"] ?? "0.25")\n#define OCCBW2 \(env["FG_OCCBW2"] ?? "4.0")\n#define OCCSPD \(env["FG_OCCSPD"] ?? "8.0")\n#define OCCBA \(env["FG_OCCBA"] ?? "true")\n#define SMOOTHFIT \(env["FG_SMOOTHFIT"] ?? "0.0")\n#define WALK \(env["FG_WALK"] ?? "4")\n#define WMN \(env["FG_WMN"] ?? "25")\n#define SADY \(env["FG_SADY"] ?? "2")\n#define REFN \(env["FG_REFN"] ?? "1")\n#define REFFAR \(env["FG_REFFAR"] ?? "4")\n#define FARMIN \(env["FG_FARMIN"] ?? "0.02")\n#define WMEPS \(env["FG_WMEPS"] ?? "0.0")\n#define WMC \(env["FG_WMC"] ?? "5")\n#define WMALT \(env["FG_WMALT"] ?? "true")\n#define TIDYALT \(env["FG_TIDYALT"] ?? "false")\n#define NEARDET \(env["FG_NEARDET"] ?? "false")\n#define BNDGAP \(env["FG_BNDGAP"] ?? "0.02")\n#define BNDGAPHI \(env["FG_BNDGAPHI"] ?? "(3.0 * BNDGAP)")\n#define BNDFIRST \(env["FG_BNDFIRST"] ?? "true")\n#define REFNX \(env["FG_REFNX"] ?? "true")\n#define REFNXMIN \(env["FG_REFNXMIN"] ?? "0.02")\n#define DENSE \(Renderer.dense > 0 ? "true" : "false")\n#define BNDQUAD \(env["FG_BNDQUAD"] ?? "true")\n#define BNDQD \(env["FG_BNDQD"] ?? "2.0")\n#define BNDGAPV \(env["FG_BNDGAPV"] ?? "(BNDQUAD ? qgate : e0g >= 0.0 ? e0g : bilateral(ay, by, s, p, d, t, u.texel))")\n#define SMOOTHFAST \(env["FG_SMOOTHFAST"] ?? "0.0")\n#define CHOOSEWB \(env["FG_CHOOSEWB"] ?? "0.0")\n#define EXLO \(env["FG_EXLO"] ?? "0.0")\n#define EXHI \(env["FG_EXHI"] ?? "0.5")\n#define EXHOLE \(env["FG_EXHOLE"] ?? "rgb(ay, ac, s, p - (1.0 + e) * bg)")\n#define SWAP \(env["FG_SWAP"] ?? "true")\n#define SWST \(env["FG_SWST"] ?? "0.6")\n#define SWLO \(env["FG_SWLO"] ?? "0.03")\n#define SWHI \(env["FG_SWHI"] ?? "0.08")\n#define SWR0 \(env["FG_SWR0"] ?? "0.25")\n#define SWR1 \(env["FG_SWR1"] ?? "0.5")\n#define HUD \(Renderer.hud ? "true" : "false")\n#define HUDR \(env["FG_HUDR"] ?? "16.0")\n#define HUDSTILL \(env["FG_HUDSTILL"] ?? "2.5")\n#define HUDMOVED \(env["FG_HUDMOVED"] ?? "10.0")\n#define HUDUP \(env["FG_HUDUP"] ?? "0.3")\n#define HUDCHG \(env["FG_HUDCHG"] ?? "0.9")\n#define HUDKEEP \(env["FG_HUDKEEP"] ?? "0.985")\n#define HUDLO \(env["FG_HUDLO"] ?? "0.5")\n#define HUDHI \(env["FG_HUDHI"] ?? "0.8")\n#define HUDNEAR \(env["FG_HUDNEAR"] ?? "true")\n#define HUDNEARE \(env["FG_HUDNEARE"] ?? "16.0")\n#define HUDDBG \(env["FG_HUDDBG"] ?? "false")\n#define HUDCON \(env["FG_HUDCON"] ?? "40.0")\n#define HUDNEARC \(env["FG_HUDNEARC"] ?? "0.12")\n#define HUDRATIO \(env["FG_HUDRATIO"] ?? "4.0")\n#define HUDZONES \(env["FG_HUDZONES"] ?? "true")\n#define HUDGLOB \(env["FG_HUDGLOB"] ?? "1")\n#define HUDGLOBZ \(env["FG_HUDGLOBZ"] ?? "0x64")\n#define HUDSEE \(env["FG_HUDSEE"] ?? "0.4")\n#define HUDSEEM \(env["FG_HUDSEEM"] ?? "24.0")\n#define HUDSEEZ \(env["FG_HUDSEEZ"] ?? "0x04")\n#define HUDSEEC \(env["FG_HUDSEEC"] ?? "80.0")\n#define HUDBAR0 \(env["FG_HUDBAR0"] ?? "36.0")\n#define HUDBAR1 \(env["FG_HUDBAR1"] ?? "58.0")\n#define HUDAP \(env["FG_HUDAP"] ?? "true")\n#define HUDAPS \(env["FG_HUDAPS"] ?? "24.0")\n#define HUDAPF \(env["FG_HUDAPF"] ?? "0.35")\n#define HUDAPB \(env["FG_HUDAPB"] ?? "812")\n#define HUDAPN \(env["FG_HUDAPN"] ?? "900")\n#define HUDAPG \(env["FG_HUDAPG"] ?? "4u")\n#define HUDAPV \(env["FG_HUDAPV"] ?? "4.0")\n#define HUDAPM \(env["FG_HUDAPM"] ?? "0")\n#define HUDAPT \(env["FG_HUDAPT"] ?? "64.0")\n#define HUDWIDE \(env["FG_HUDWIDE"] ?? "true")\n#define HUDFAR \(env["FG_HUDFAR"] ?? "12")\n#define HUDCOL \(env["FG_HUDCOL"] ?? "mix(rgb(ay, ac, s, p), fb, t)")\n#define REFUNK \(env["FG_REFUNK"] ?? "false")\n#define EDGE \(env["FG_EDGE"] ?? "false")\n#define EDGER \(env["FG_EDGER"] ?? "4.0")\n#define EDGEFW \(frameW).0\n#define EDGEFH \(frameH).0\n#define EDGEW \(env["FG_EDGEW"] ?? "400.0")\n#define EDGEM \(env["FG_EDGEM"] ?? "8.0")\n#define EDGERT \(env["FG_EDGERT"] ?? "0.0")\n#define EDGEOT \(env["FG_EDGEOT"] ?? "0.5")\n#define EDGES \(env["FG_EDGES"] ?? "false")\n#define EDGESU \(env["FG_EDGESU"] ?? "0.02")\n#define EDGESX \(env["FG_EDGESX"] ?? "false")\n#define EDGEIX \(env["FG_EDGEIX"] ?? "false")\n#define FS \(env["FG_FS"] ?? "true")\n#define FSMIN \(env["FG_FSMIN"] ?? "0.05")\n#define FSB \(env["FG_FSB"] ?? "0.006")\n#define FSV \(env["FG_FSV"] ?? "6.0")\n#define FSW \(env["FG_FSW"] ?? "2")\n" + Renderer.shader
        let library = try device.makeLibrary(source: Renderer.hudMoveDefines + source, options: nil)
        let d = MTLRenderPipelineDescriptor()
        d.vertexFunction = library.makeFunction(name: "vs")
        d.fragmentFunction = library.makeFunction(name: "fs")
        d.colorAttachments[0].pixelFormat = .bgra8Unorm
        pipeline = try device.makeRenderPipelineState(descriptor: d)
        d.fragmentFunction = library.makeFunction(name: "fsStrips")
        stripPipeline = try device.makeRenderPipelineState(descriptor: d)
        d.fragmentFunction = library.makeFunction(name: "fsCopy")
        copyPipeline = try device.makeRenderPipelineState(descriptor: d)
        refinePipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "refine")!)
        choosePipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "choose")!)
        splatPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "splat")!)
        splatResolvePipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "splatResolve")!)
        splatKeys = device.makeBuffer(length: frameW * frameH, options: .storageModePrivate)!  // one uint per 2x2 px
        tidyPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "tidy")!)
        wmedianPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "wmedian")!)
        edgefixPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "edgefix")!)
        smoothPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "smooth")!)
        priorPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "prior")!)
        gatherPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "gather")!)
        hudEvidencePipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudEvidence")!)
        hudGatePipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudGate")!)
        hudDilatePipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudDilate")!)
        hudFillPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudFill")!)
        hudMoveTilesPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudMoveTiles")!)
        hudMoveMaskPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudMoveMask")!)
        hudCrossPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudCross")!)
        hudRowPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudDistRow")!)
        hudColPipeline = try device.makeComputePipelineState(function: library.makeFunction(name: "hudDistCol")!)
        let hd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r16Float, width: frameW / 2, height: frameH / 2, mipmapped: false)
        hd.usage = [.shaderRead, .shaderWrite, .renderTarget]; hd.storageMode = .private
        hudScore = [device.makeTexture(descriptor: hd)!, device.makeTexture(descriptor: hd)!]
        hd.pixelFormat = .rg8Unorm
        hudMask = device.makeTexture(descriptor: hd)!
        hd.pixelFormat = .r16Float; hd.width = (frameW / 2 + 7) / 8; hd.height = (frameH / 2 + 7) / 8
        hudOcc = device.makeTexture(descriptor: hd)!; hudRow = device.makeTexture(descriptor: hd)!; hudDist = device.makeTexture(descriptor: hd)!
        hudList = device.makeBuffer(length: hd.width * hd.height * 4, options: .storageModePrivate)!
        hudArgs = device.makeBuffer(bytes: [UInt32(0), 1, 1, 0, 0, 0, 0, 0], length: 32, options: .storageModeShared)!  // + T25 counts, gate
        hd.pixelFormat = .rg8Unorm; hd.width = 1; hd.height = 1
        hudNone = device.makeTexture(descriptor: hd)!
        CVMetalTextureCacheCreate(nil, nil, device, nil, &cache)
        super.init()
        hudReset()  // private textures start undefined: the distance must never say "far" for a mask it did not see
    }

    private(set) var lastRefineMs = 0.0
    static let cell = Int(ProcessInfo.processInfo.environment["FG_CELL"] ?? "") ?? 8  // ponytail: env knob while tuning
    static let dense = Int(ProcessInfo.processInfo.environment["FG_DENSE"] ?? "") ?? 2  // ponytail: env knob while tuning; 0 = off
    static let tidyRounds = Int(ProcessInfo.processInfo.environment["FG_TIDY"] ?? "") ?? 2  // ponytail: env knob while tuning
    /// Second round only for the block search: on Apple's flow it cost 5 ms and changed nothing (logo, whole picture).
    static let pass2 = ProcessInfo.processInfo.environment["FG_PASS2"].map { $0 != "0" } ?? (MotionEstimator.flowWidth == 0)  // ponytail: env knob while tuning
    static let lambda2 = Float(ProcessInfo.processInfo.environment["FG_LAMBDA2"] ?? "") ?? 0.005
    static let lambda = Float(ProcessInfo.processInfo.environment["FG_LAMBDA"] ?? "") ?? 0
    static let bias = Float(ProcessInfo.processInfo.environment["FG_BIAS"] ?? "") ?? 0.002
    /// FS on (FG_FS) and FG_FSL: above this change of mean luma between the two frames (0-255) a pair gets no FS search.
    static let fs = (ProcessInfo.processInfo.environment["FG_FS"] ?? "true") == "true"
    static let fsl = Float(ProcessInfo.processInfo.environment["FG_FSL"] ?? "") ?? 2.0

    /// The block field made finer against the two frames it came from (see `refine` in the shader).
    private func refined(_ field: MotionField, a: CVPixelBuffer, b: CVPixelBuffer, into cb: MTLCommandBuffer) -> MTLTexture {
        let coarse = texture(field)
        guard Renderer.cell < 16 else { return coarse }
        var keep: [CVMetalTexture] = []
        let ta = planes(a, keep: &keep)[0], tb = planes(b, keep: &keep)[0]
        cb.addCompletedHandler { _ in _ = keep; _ = (a, b) }
        // FS only where the brightness stayed (a fade: every candidate fits badly and a scaled one won by chance; rng 7551-7560
        // lost 19.45 -> 20.06). Mean luma of b - a, every 16th pixel, only when FS is on.
        let fsOff: Float = Renderer.fs && Renderer.fsl > 0 && abs(brightnessChange(a, b)) >= Renderer.fsl ? 1 : 0
        let fieldB = chain(coarse: coarse, ta: ta, tb: tb, fsOff: fsOff, into: cb)
        if Renderer.occb, field.reverse.count == field.width * field.height * 2 {
            // Apple's forward flow as it is (a to b, px), for the drawing's check of what a shows (OCCB in the shader).
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: field.width, height: field.height, mipmapped: false)
            let fwd = device.makeTexture(descriptor: td)!
            field.reverse.withUnsafeBytes { fwd.replace(region: MTLRegionMake2D(0, 0, field.width, field.height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: field.width * 4) }
            objc_setAssociatedObject(fieldB, &Renderer.forwardKey, fwd, .OBJC_ASSOCIATION_RETAIN)
        }
        // The same from the older frame's side: content that gets covered between the two frames is only there.
        if Renderer.both, !field.reverse.isEmpty {
            var back = field
            for i in 0..<(field.width * field.height) { back.vectors[4 * i] = field.reverse[2 * i]; back.vectors[4 * i + 1] = field.reverse[2 * i + 1]; back.vectors[4 * i + 2] = 1 }
            let fieldA = chain(coarse: texture(back), ta: tb, tb: ta, fsOff: fsOff, into: cb)
            objc_setAssociatedObject(fieldB, &Renderer.olderKey, fieldA, .OBJC_ASSOCIATION_RETAIN)
        }
        // Once per source pair (offscreen the same pair is drawn several times).
        let pair = (ObjectIdentifier(a), ObjectIdentifier(b))
        if hudProfiling {}
        else if hudAuto, hudPair.map({ $0 != pair }) ?? true { hudPair = pair; encodeHud(a: a, b: b, field: fieldB, into: cb) }
        else { encodeHud(a: a, b: b, field: fieldB, update: false, into: cb) }
        encodeHudMove(a: a, b: b, field: fieldB, into: cb)
        return fieldB
    }
    static var olderKey = 0, forwardKey = 0
    static let hud = ProcessInfo.processInfo.environment["FG_HUD"] != "0"  // ponytail: env knob while testing
    static let hudFill = ProcessInfo.processInfo.environment["FG_HUDFILL"] != "0"  // ponytail: env knob while testing

    /// The HUD mask brought up to date with one more source pair (`hudEvidence`, `hudDilate` in the shader).
    /// `update` false: only the field filled under the mask as it is (the same pair drawn again offscreen).
    private func encodeHud(a: CVPixelBuffer, b: CVPixelBuffer, field: MTLTexture, update: Bool = true, into cb0: MTLCommandBuffer, stage: ((String) -> MTLCommandBuffer)? = nil) {
        guard Renderer.hud else { return }
        let group = MTLSize(width: 8, height: 8, depth: 1)
        let blocks = MTLSize(width: hudOcc.width, height: hudOcc.height, depth: 1)
        if update {
            var cb = stage?("evidence") ?? cb0
            var keep: [CVMetalTexture] = []
            let ta = planes(a, keep: &keep), tb = planes(b, keep: &keep)
            cb.addCompletedHandler { _ in _ = keep; _ = (a, b) }
            var enc = cb.makeComputeCommandEncoder()!
            enc.setComputePipelineState(hudEvidencePipeline)
            enc.setTextures(ta + tb + [field, hudScore[0], hudScore[1]], range: 0..<7)
            enc.setBuffer(hudArgs, offset: 0, index: 0)
            enc.dispatchThreads(MTLSize(width: hudMask.width, height: hudMask.height, depth: 1), threadsPerThreadgroup: group)
            if Renderer.hudApOn {  // T25c: the wheel gate's counts, one thread per HUDAPG-th texel (hudGate)
                let g = Renderer.hudApGrid
                enc.setComputePipelineState(hudGatePipeline)
                enc.dispatchThreads(MTLSize(width: (hudMask.width + g - 1) / g, height: (hudMask.height + g - 1) / g, depth: 1), threadsPerThreadgroup: group)
            }
            if let stage { enc.endEncoding(); cb = stage("dilate"); enc = cb.makeComputeCommandEncoder()! }
            enc.setComputePipelineState(hudDilatePipeline)
            enc.setTextures([hudScore[1], hudMask, hudOcc], range: 0..<3)
            enc.setBuffers([hudArgs, hudList], offsets: [0, 0], range: 0..<2)
            enc.dispatchThreadgroups(blocks, threadsPerThreadgroup: group)
            if let stage { enc.endEncoding(); cb = stage("dist"); enc = cb.makeComputeCommandEncoder()! }
            enc.setComputePipelineState(hudRowPipeline)
            enc.setTextures([hudOcc, hudRow], range: 0..<2)
            enc.dispatchThreads(blocks, threadsPerThreadgroup: group)
            enc.setComputePipelineState(hudColPipeline)
            enc.setTextures([hudRow, hudDist], range: 0..<2)
            enc.dispatchThreads(blocks, threadsPerThreadgroup: group)
            enc.endEncoding()
            hudScore.swapAt(0, 1)
        }
        if Renderer.hudFill, field.width == hudMask.width, field.height == hudMask.height {
            // The field filled under the mask, in place (see `hudFill`).
            let cb = stage?("fill") ?? cb0
            let fe = cb.makeComputeCommandEncoder()!
            fe.setComputePipelineState(hudFillPipeline)
            fe.setTextures([field, hudMask, hudOcc], range: 0..<3)
            fe.setBuffer(hudList, offset: 0, index: 0)
            fe.dispatchThreadgroups(indirectBuffer: hudArgs, indirectBufferOffset: 0, threadsPerThreadgroup: group)
            fe.endEncoding()
        }
    }
    /// ponytail: dev, `fg60 bench` with FG_HUDPROF=1: the field chain and each HUD stage in its own command buffer, GPU ms.
    private var hudProfiling = false
    var hudProf: [String: [Double]] = [:]
    func profileHud(a: CVPixelBuffer, b: CVPixelBuffer, motion: MotionField) {
        hudProfiling = true
        var cb = commands.makeCommandBuffer()!, name = "chain"
        let field = refined(motion, a: a, b: b, into: cb)
        hudProfiling = false
        func finish() { cb.commit(); cb.waitUntilCompleted(); hudProf[name, default: []].append((cb.gpuEndTime - cb.gpuStartTime) * 1000) }
        encodeHud(a: a, b: b, field: field, into: cb, stage: { n in finish(); name = n; cb = self.commands.makeCommandBuffer()!; return cb })
        finish()
    }
    // HUD with its own motion (T25, `hudMoveTiles`/`hudMoveMask` in the shader). FG_HUDMV=0: off; FG_HMVDBG=true: tinted
    // (blue: background without the moving part, green: the part drawn moved); thresholds FG_HMV* (see the defines).
    static let hudApOn = ProcessInfo.processInfo.environment["FG_HUDAP"] != "false"  // T25c, mirrors HUDAP in the shader
    static let hudApGrid = Int((ProcessInfo.processInfo.environment["FG_HUDAPG"] ?? "4").trimmingCharacters(in: CharacterSet(charactersIn: "u"))) ?? 4  // mirrors HUDAPG
    static let hudApLog = ProcessInfo.processInfo.environment["FG_HUDAPLOG"] != nil  // ponytail: T25 gate counts per fed pair (fg60 artifacts)
    static let hudMove = ProcessInfo.processInfo.environment["FG_HUDMV"] != "0"  // ponytail: env knob while testing
    static var moveKey = 0
    static let hudMoveDefines: String = {
        let env = ProcessInfo.processInfo.environment
        func d(_ name: String, _ value: String) -> String { "#define \(name) \(env["FG_" + name] ?? value)\n" }
        return "#define HUDMV \(hudMove ? "true" : "false")\n#define HMAX 880.0\n#define HMAY 64.0\n" + d("HMVDBG", "false")
            + d("HMVE0", "8.0") + d("HMVE1", "20.0") + d("HMVR0", "1.5") + d("HMVR1", "3.0")
            + d("HMVC0", "24.0") + d("HMVC1", "48.0") + d("HMVP0", "12.0") + d("HMVP1", "32.0") + d("HMVS0", "1.5") + d("HMVS1", "3.0") + d("HMVSWAP", "false") + d("HMVW0", "40.0") + d("HMVW1", "80.0")
            + d("HMVZ1", "false") + d("HCM", "true") + d("HCC", "50.0") + d("HCJ", "6.0")
    }()
    /// Per source pair: the zones' tiles (own motion of their HUD parts) and per 2x2 px which pixels of a and b belong to
    /// such a part; hung on the field for the picture.
    private func encodeHudMove(a: CVPixelBuffer, b: CVPixelBuffer, field: MTLTexture, into cb: MTLCommandBuffer) {
        guard Renderer.hudMove, field.width > 1000 else { return }
        var keep: [CVMetalTexture] = []
        let ta = planes(a, keep: &keep)[0], tb = planes(b, keep: &keep)[0]
        cb.addCompletedHandler { _ in _ = keep; _ = (a, b) }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 50, height: 27, mipmapped: false)
        td.usage = [.shaderRead, .shaderWrite]; td.storageMode = .private
        let tiles = device.makeTexture(descriptor: td)!
        td.width = 400; td.height = 422  // 2x2 px from (880, 64) to (1680, 908)
        let atlas = device.makeTexture(descriptor: td)!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(hudMoveTilesPipeline)
        enc.setTextures([ta, tb, tiles], range: 0..<3)
        enc.dispatchThreadgroups(MTLSize(width: 529 + 200, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        enc.setComputePipelineState(hudMoveMaskPipeline)
        enc.setTextures([ta, tb, field, tiles, atlas], range: 0..<5)
        enc.dispatchThreads(MTLSize(width: atlas.width, height: atlas.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        td.width = 2; td.height = 1; td.pixelFormat = .rgba32Float
        let cross = device.makeTexture(descriptor: td)!
        enc.setComputePipelineState(hudCrossPipeline)
        enc.setTextures([ta, tb, cross], range: 0..<3)
        enc.dispatchThreadgroups(MTLSize(width: 2, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 256, height: 1, depth: 1))
        enc.endEncoding()
        objc_setAssociatedObject(field, &Renderer.moveKey, [tiles, atlas, cross] as NSArray, .OBJC_ASSOCIATION_RETAIN)
        if ProcessInfo.processInfo.environment["FG_HCPRINT"] != nil {  // ponytail: debug, the crosshair found in a and b
            let buf = device.makeBuffer(length: 32, options: .storageModeShared)!
            let blit = cb.makeBlitCommandEncoder()!
            blit.copy(from: cross, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: 2, height: 1, depth: 1),
                      to: buf, destinationOffset: 0, destinationBytesPerRow: 32, destinationBytesPerImage: 32)
            blit.endEncoding()
            cb.addCompletedHandler { _ in
                let v = UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: Float.self), count: 8)
                print(String(format: "hudCross a: s %.0f cx %+.0f c %.0f   b: s %.0f cx %+.0f c %.0f", v[0], v[1], v[2], v[4], v[5], v[6]))
            }
        }
        if ProcessInfo.processInfo.environment["FG_HMVPRINT"] != nil {  // ponytail: debug, the tiles that moved
            let buf = device.makeBuffer(length: 50 * 27 * 8, options: .storageModeShared)!
            let blit = cb.makeBlitCommandEncoder()!
            blit.copy(from: tiles, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: 50, height: 27, depth: 1),
                      to: buf, destinationOffset: 0, destinationBytesPerRow: 50 * 8, destinationBytesPerImage: 50 * 27 * 8)
            blit.endEncoding()
            cb.addCompletedHandler { _ in
                let v = UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: Float16.self), count: 50 * 27 * 4)
                var lines: [String] = []
                for y in 0..<27 { for x in 0..<(y < 23 ? 23 : 50) {
                    let i = (y * 50 + x) * 4
                    let px = y < 23 ? (1100 + 16 * x, 540 + 16 * y) : (880 + 16 * x, 64 + 16 * (y - 23))
                    lines.append(String(format: "(%d,%d) %+.0f,%+.0f %+.0f,%+.0f", px.0, px.1, Float(v[i]), Float(v[i + 1]), Float(v[i + 2]), Float(v[i + 3])))
                } }
                print("hudMove tiles: " + lines.joined(separator: " | "))
            }
        }
    }
    /// Forget the HUD mask (`fg60 artifacts`: before warming it up for the next place).
    func hudReset() {
        guard Renderer.hud else { return }
        let cb = commands.makeCommandBuffer()!
        for t in hudScore + [hudMask!, hudOcc!, hudRow!, hudDist!] {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = t; pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store; pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
            cb.makeRenderCommandEncoder(descriptor: pass)!.endEncoding()
        }
        let blit = cb.makeBlitCommandEncoder()!
        blit.fill(buffer: hudArgs, range: 0..<4, value: 0)
        blit.fill(buffer: hudArgs, range: 12..<32, value: 0)  // T25 counts and gate
        blit.endEncoding()
        cb.commit(); cb.waitUntilCompleted()
    }
    /// One source pair into the HUD mask, as live (`fg60 artifacts` with `hudAuto` off).
    func hudFeed(a: CVPixelBuffer, b: CVPixelBuffer, motion: MotionField) {
        guard Renderer.hud else { return }
        let cb = commands.makeCommandBuffer()!
        let saved = hudAuto; hudAuto = false
        let field = refined(motion, a: a, b: b, into: cb)
        hudAuto = saved
        encodeHud(a: a, b: b, field: field, into: cb)
        cb.commit(); cb.waitUntilCompleted()
        if Renderer.hudApLog { let v = hudArgs.contents().bindMemory(to: UInt32.self, capacity: 8); print("  hudap appear \(v[5]) gate \(v[6])") }
    }
    static let occb = (ProcessInfo.processInfo.environment["FG_OCCB"] ?? "true") == "true"  // ponytail: env knob while testing
    static let edgeV = ProcessInfo.processInfo.environment["FG_EDGEV"] == "1"  // ponytail: env knob while testing (agent rand)
    static let wmedRounds = Int(ProcessInfo.processInfo.environment["FG_WMED"] ?? "") ?? 4  // ponytail: env knob while tuning
    static let both = ProcessInfo.processInfo.environment["FG_BOTH"] == "1"
    static let splat = ProcessInfo.processInfo.environment["FG_SPLAT"] == "1"  // ponytail: env knob while testing  // ponytail: env knob while tuning
    /// The older frame's field taken from the pair before (its offsets point back in time, so the shader flips them):
    /// free, and valid where the newer frame covers something, which is where it is needed.
    static let prevA = !both && ProcessInfo.processInfo.environment["FG_PREVA"] == "1"
    private var lastRefined: (field: MTLTexture, b: CVPixelBuffer)?
    private var lastPicture: MTLTexture?  // the fast mode's picture drawn last, copied again on refreshes that hold it
    /// Hangs `older` on `field` for the drawing, as the older frame's field (one link only, no chain of old fields).
    private func attach(older: MTLTexture, to field: MTLTexture) {
        objc_setAssociatedObject(older, &Renderer.olderKey, nil, .OBJC_ASSOCIATION_RETAIN)
        objc_setAssociatedObject(field, &Renderer.olderKey, older, .OBJC_ASSOCIATION_RETAIN)
    }

    /// For each place in `tb`: the offset to where its content is in `ta`, per 2x2 px (see the kernels in the shader).
    private func chain(coarse: MTLTexture, ta: MTLTexture, tb: MTLTexture, fsOff: Float = 0, into cb: MTLCommandBuffer) -> MTLTexture {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: frameW / Renderer.cell, height: frameH / Renderer.cell, mipmapped: false)
        td.usage = [.shaderRead, .shaderWrite]; td.storageMode = .private
        let raw = device.makeTexture(descriptor: td)!, out = device.makeTexture(descriptor: td)!
        td.pixelFormat = .r16Float
        let sure = device.makeTexture(descriptor: td)!
        td.pixelFormat = .rgba16Float
        let pd = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rg16Float, width: coarse.width, height: coarse.height, mipmapped: false)
        pd.usage = [.shaderRead, .shaderWrite]; pd.storageMode = .private
        let around = device.makeTexture(descriptor: pd)!
        let enc = cb.makeComputeCommandEncoder()!
        enc.setComputePipelineState(priorPipeline)
        enc.setTextures([coarse, around], range: 0..<2)
        enc.dispatchThreadgroups(MTLSize(width: coarse.width, height: coarse.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
        enc.setComputePipelineState(refinePipeline)
        enc.setTextures([ta, tb, coarse, raw, sure, around], range: 0..<6)
        var knobs = SIMD4<Float>(Renderer.bias, Renderer.lambda, fsOff, 0)
        enc.setBytes(&knobs, length: 16, index: 0)
        let cells = MTLSize(width: out.width, height: out.height, depth: 1)
        enc.dispatchThreads(cells, threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        if Renderer.pass2 {
            // Second round: the prior from our own sharp cells instead of the block search (wrong on flat paint, aliased on patterns).
            pd.pixelFormat = .rgba16Float
            let best = device.makeTexture(descriptor: pd)!
            enc.setComputePipelineState(gatherPipeline)
            enc.setTextures([raw, sure, best], range: 0..<3)
            enc.dispatchThreads(MTLSize(width: coarse.width, height: coarse.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            enc.setComputePipelineState(priorPipeline)
            enc.setTextures([best, around], range: 0..<2)
            enc.dispatchThreadgroups(MTLSize(width: coarse.width, height: coarse.height, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 1, depth: 1))
            enc.setComputePipelineState(refinePipeline)
            enc.setTextures([ta, tb, coarse, raw, sure, around], range: 0..<6)
            var k2 = SIMD4<Float>(Renderer.bias, Renderer.lambda2, fsOff, 0)
            enc.setBytes(&k2, length: 16, index: 0)
            enc.dispatchThreads(cells, threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
        }
        var fine = raw
        if ProcessInfo.processInfo.environment["FG_SMOOTH"] != "0" {  // ponytail: env knob while tuning
            enc.setComputePipelineState(smoothPipeline)
            enc.setTextures([raw, sure, out, ta, tb], range: 0..<5)
            enc.dispatchThreads(cells, threadsPerThreadgroup: MTLSize(width: 8, height: 8, depth: 1))
            fine = out
        }
        guard Renderer.dense > 0 else { enc.endEncoding(); return fine }
        td.width = frameW / Renderer.dense; td.height = frameH / Renderer.dense
        let chosen = device.makeTexture(descriptor: td)!, tidy = device.makeTexture(descriptor: td)!
        let size = MTLSize(width: td.width, height: td.height, depth: 1), group = MTLSize(width: 8, height: 8, depth: 1)
        enc.setComputePipelineState(choosePipeline)
        enc.setTextures([ta, tb, fine, chosen], range: 0..<4)
        enc.dispatchThreads(size, threadsPerThreadgroup: group)
        enc.setComputePipelineState(tidyPipeline)
        var from = chosen, to = tidy
        for r in 0..<Renderer.tidyRounds {
            var round = Int32(r); enc.setBytes(&round, length: 4, index: 0)
            enc.setTextures([from, to], range: 0..<2)
            enc.dispatchThreads(size, threadsPerThreadgroup: group)
            swap(&from, &to)
        }
        if Renderer.wmedRounds > 0 {
            enc.setComputePipelineState(wmedianPipeline)
            for r in 0..<Renderer.wmedRounds {
                var round = Int32(r); enc.setBytes(&round, length: 4, index: 0)
                enc.setTextures([from, tb, to], range: 0..<3)
                enc.dispatchThreads(size, threadsPerThreadgroup: group)
                swap(&from, &to)
            }
        }
        if Renderer.edgeV {  // EDGEV: places come in over the frame's edge take the vector of the nearest place further in
            enc.setComputePipelineState(edgefixPipeline)
            enc.setTextures([from, to], range: 0..<2)
            enc.dispatchThreads(size, threadsPerThreadgroup: group)
            swap(&from, &to)
        }
        enc.endEncoding()
        return from
    }
    private func refined(_ field: MotionField, a: CVPixelBuffer, b: CVPixelBuffer) -> MTLTexture {
        // Its own queue, waited for here on the capture thread: on the drawing queue every refresh drawn after it
        // waited for it too (measured: 50-64 instead of 90 pictures a second with both fields).
        let cb = fieldCommands.makeCommandBuffer()!
        let t = refined(field, a: a, b: b, into: cb)
        cb.commit(); cb.waitUntilCompleted()
        lastGpuMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000
        return t
    }

    /// Debug: the finished field for a pair, read back (rgba16 per texel).
    func debugField(_ field: MotionField, a: CVPixelBuffer, b: CVPixelBuffer) -> (w: Int, h: Int, v: [Float16]) {
        let cb = commands.makeCommandBuffer()!
        var t = refined(field, a: a, b: b, into: cb)
        if ProcessInfo.processInfo.environment["FG_VEC"] == "denseA", let older = objc_getAssociatedObject(t, &Renderer.olderKey) as? MTLTexture { t = older }
        let buf = device.makeBuffer(length: t.width * t.height * 8, options: .storageModeShared)!
        let blit = cb.makeBlitCommandEncoder()!
        blit.copy(from: t, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: t.width, height: t.height, depth: 1),
                  to: buf, destinationOffset: 0, destinationBytesPerRow: t.width * 8, destinationBytesPerImage: t.width * t.height * 8)
        blit.endEncoding(); cb.commit(); cb.waitUntilCompleted()
        return (t.width, t.height, Array(UnsafeBufferPointer(start: buf.contents().assumingMemoryBound(to: Float16.self), count: t.width * t.height * 4)))
    }

    private func texture(_ field: MotionField) -> MTLTexture {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: field.width, height: field.height, mipmapped: false)
        let t = device.makeTexture(descriptor: td)!
        field.vectors.withUnsafeBytes {
            t.replace(region: MTLRegionMake2D(0, 0, field.width, field.height), mipmapLevel: 0, withBytes: $0.baseAddress!, bytesPerRow: field.width * 8)
        }
        return t
    }

    /// Called from the capture thread with each new source frame. `motion` nil: nothing to move along
    /// (first frame, scene cut, 60 fps source, picture standing still).
    private var chainMs = [Double](), gpuMs = [Double](), lastGpuMs = 0.0
    var lastChainGpuMs: Double { lastGpuMs }
    /// FG_READYLOG=<file>: one line per new source frame (arrival, its moment, gap, flow and field ready after arrival), see `Pipeline.ingest`.
    static let readyLog: FileHandle? = ProcessInfo.processInfo.environment["FG_READYLOG"].flatMap { FileManager.default.createFile(atPath: $0, contents: nil); return FileHandle(forWritingAtPath: $0) }
    /// FG_DRAWLOG=<file>: one line per display-link draw (when called, drawable got, the refresh asked for, planned and expected
    /// on screen, really on screen, moment, t, changed, drawables, behind, phase, reach), for the output path's timing.
    static let drawLog: FileHandle? = ProcessInfo.processInfo.environment["FG_DRAWLOG"].flatMap { FileManager.default.createFile(atPath: $0, contents: nil); return FileHandle(forWritingAtPath: $0) }
    func publish(prev: SourceFrame?, cur: SourceFrame, motion field: MotionField?) {
        let t0 = CACurrentMediaTime()
        let t = field.map { refined($0, a: prev?.buffer ?? cur.buffer, b: cur.buffer) }
        if ProcessInfo.processInfo.environment["FG_TIMING"] != nil {  // ponytail: debug, field chain time and arrival-to-ready
            chainMs.append((CACurrentMediaTime() - t0) * 1000); gpuMs.append(lastGpuMs)
            if chainMs.count == 60 { let s = chainMs.sorted(), g = gpuMs.sorted(); print(String(format: "chain ms median %.1f p90 %.1f (gpu %.1f)  ready after arrival %.1f", s[30], s[54], g[30], (CACurrentMediaTime() - cur.arrival) * 1000)); chainMs = []; gpuMs = [] }
        }
        if Renderer.prevA, let t, let last = lastRefined, last.b === prev?.buffer { attach(older: last.field, to: t) }
        lastRefined = t.map { ($0, cur.buffer) }
        lock.lock()
        if self.cur?.buffer !== cur.buffer {  // not when the same frame comes again with its own motion
            waiting.append(cur)
            if let p = self.prev, let c = self.cur, let m = self.motion, t != nil, c.buffer === prev?.buffer { older = (p, c, m) } else { older = nil }
        }
        self.prev = prev; self.cur = cur; motion = t; stillSince = nil; previewing = false
        if field != nil { readyUsual += 0.05 * (min(CACurrentMediaTime() - cur.arrival, 0.06) - readyUsual) }
        arrivedAt = max(arrivedAt, cur.arrival)
        lastField = cur.kind != 0 ? nil : field ?? lastField  // after a cut or fade the old motion says nothing about the next pair (`preview`)
        lock.unlock()
    }

    /// Standard mode, from the capture thread: the generated frame before `cur` (if there is one), then `cur`.
    func enqueue(mid: [CVPixelBuffer]?, prev: SourceFrame?, cur: SourceFrame) {
        lock.lock()
        if let mid, let prev { pictures.append(Picture(strips: mid, prev: prev.buffer, cur: cur)) }
        pictures.append(Picture(strips: [], prev: nil, cur: cur))
        // ponytail: after a stall the stream catches up in a burst; skip a frame pair so the delay stays bounded
        if pictures.count > 4 { pictures.removeFirst(2) }
        self.prev = nil; self.cur = cur; motion = nil; stillSince = nil; older = nil  // what the fast mode starts from when switching back
        lock.unlock()
    }

    /// A new frame, shown at once with the motion of the frame before it; its own motion follows with
    /// `publish` a few milliseconds later. Only worth it when the display runs close behind the newest
    /// frame: then the new frame is barely moved at first, and old motion is as good as new.
    func preview(prev: SourceFrame, cur: SourceFrame) {
        lock.lock()
        if cur.arrival > arrivedAt { gapUsual += 0.05 * (min(max(cur.time - prev.time, 1.0 / 61), 0.036) - gapUsual); arrivedAt = cur.arrival }
        let field = lastField, close = lag < 0.02; lock.unlock()
        guard close, let field else { return }
        let t = texture(field)
        lock.lock(); self.prev = prev; self.cur = cur; motion = t; stillSince = nil; previewing = true; waiting.append(cur); lock.unlock()
    }

    /// The performance display: text drawn into a texture that the shader lays over the picture.
    func setOverlay(_ text: String?, color: NSColor, scale: CGFloat) {
        guard let text else { lock.lock(); overlay = nil; lock.unlock(); return }
        let string = NSAttributedString(string: text, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 15 * scale, weight: .semibold), .foregroundColor: color])
        let pad = 6 * scale, size = string.size()
        let w = Int(ceil(size.width + 2 * pad)), h = Int(ceil(size.height + 2 * pad))
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
        ctx.setFillColor(NSColor.black.withAlphaComponent(0.6).cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        string.draw(at: CGPoint(x: pad, y: pad))
        NSGraphicsContext.restoreGraphicsState()
        setOverlay(bitmap: (pixels, w, h))
    }
    /// A premultiplied BGRA bitmap, top row first (`drawGlasHud`), or nil for none.
    func setOverlay(bitmap: (pixels: [UInt8], w: Int, h: Int)?) {
        guard let (pixels, w, h) = bitmap else { lock.lock(); overlay = nil; lock.unlock(); return }
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: w, height: h, mipmapped: false)
        let texture = device.makeTexture(descriptor: td)!
        texture.replace(region: MTLRegionMake2D(0, 0, w, h), mipmapLevel: 0, withBytes: pixels, bytesPerRow: w * 4)
        lock.lock(); overlay = texture; lock.unlock()
    }

    /// Called from the capture thread when a new frame was due and none came: the picture stands still.
    func markStill(at time: Double) {
        lock.lock(); if stillSince == nil { stillSince = time; stats.add("still") }; lock.unlock()
    }

    private func planes(_ pb: CVPixelBuffer, keep: inout [CVMetalTexture]) -> [MTLTexture] {
        (0..<2).map { plane in
            var out: CVMetalTexture?
            CVMetalTextureCacheCreateTextureFromImage(
                nil, cache, pb, nil, plane == 0 ? .r8Unorm : .rg8Unorm,
                CVPixelBufferGetWidthOfPlane(pb, plane), CVPixelBufferGetHeightOfPlane(pb, plane), plane, &out)
            keep.append(out!)
            return CVMetalTextureGetTexture(out!)!
        }
    }

    /// t in 0...1: between `a` and `b`; above 1: beyond `b`; negative: `b` as it is.
    /// `kind`, `still`: of the pair (SourceFrame).
    private func encode(a: CVPixelBuffer, b: CVPixelBuffer, motion: MTLTexture?, t: Double, overlay: MTLTexture? = nil, kind: Int = 0, still: Float = 0,
                        pass: MTLRenderPassDescriptor, viewport: MTLViewport, into cb: MTLCommandBuffer) {
        // On a real frame's moment (the phase lock puts one picture per interval there): that frame as it is. The
        // whole shader there cost as much as a picture in between and softened its edges where motions meet (BND).
        if motion != nil || kind != 0, t == 0 || t == 1 {
            let frame = t == 0 ? a : b
            return encode(a: frame, b: frame, motion: nil, t: -1, overlay: overlay, pass: pass, viewport: viewport, into: cb)
        }
        // A cut: the real frame nearer in time as it is, the cut where it happened. A fade beyond the newer frame: that frame.
        if (kind == 1 && t >= 0) || (kind == 2 && t > 1) {
            let frame = kind == 1 && t < 0.5 ? a : b
            return encode(a: frame, b: frame, motion: nil, t: -1, overlay: overlay, pass: pass, viewport: viewport, into: cb)
        }
        var keep: [CVMetalTexture] = []
        let tb = planes(b, keep: &keep), ta = a === b ? tb : planes(a, keep: &keep)
        var uniforms: [Float] = [motion == nil && kind != 2 ? -1 : Float(t), protectStatic ? 1 : 0, 1 / Float(frameW), 1 / Float(frameH),
                                 Float(overlay?.width ?? 0), Float(overlay?.height ?? 0), t >= 0 ? Float(kind) : 0, still]
        var splatted: MTLTexture?
        if Renderer.splat, let motion, motion.width > 1000, t > 0, t < 1, motion.width * motion.height * 4 <= splatKeys.length {
            let blit = cb.makeBlitCommandEncoder()!
            blit.fill(buffer: splatKeys, range: 0..<(motion.width * motion.height * 4), value: 0xFF)
            blit.endEncoding()
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: motion.width, height: motion.height, mipmapped: false)
            td.usage = [.shaderRead, .shaderWrite]; td.storageMode = .private
            let out = device.makeTexture(descriptor: td)!
            let c = cb.makeComputeCommandEncoder()!
            var tt = Float(t)
            let size = MTLSize(width: motion.width, height: motion.height, depth: 1), group = MTLSize(width: 8, height: 8, depth: 1)
            c.setComputePipelineState(splatPipeline)
            c.setTextures([motion, ta[0], tb[0]], range: 0..<3)
            c.setBuffer(splatKeys, offset: 0, index: 0); c.setBytes(&tt, length: 4, index: 1)
            c.dispatchThreads(size, threadsPerThreadgroup: group)
            c.setComputePipelineState(splatResolvePipeline)
            c.setBuffer(splatKeys, offset: 0, index: 0); c.setTextures([motion, out], range: 0..<2)
            c.dispatchThreads(size, threadsPerThreadgroup: group)
            c.endEncoding()
            splatted = out
        }
        let enc = cb.makeRenderCommandEncoder(descriptor: pass)!
        enc.setRenderPipelineState(pipeline)
        enc.setViewport(viewport)
        let older = motion.flatMap { objc_getAssociatedObject($0, &Renderer.olderKey) as? MTLTexture }
        let forward = motion.flatMap { objc_getAssociatedObject($0, &Renderer.forwardKey) as? MTLTexture }
        enc.setFragmentTextures(ta + tb + [motion ?? tb[1], overlay ?? tb[0], older ?? tb[0], splatted ?? tb[0], forward ?? tb[0], Renderer.hud ? hudMask : hudNone, Renderer.hud ? hudDist : hudNone], range: 0..<11)
        let moving = motion.flatMap { objc_getAssociatedObject($0, &Renderer.moveKey) as? [MTLTexture] }
        enc.setFragmentTextures(moving ?? [hudNone, hudNone, hudNone], range: 11..<14)
        enc.setFragmentBytes(&uniforms, length: uniforms.count * MemoryLayout<Float>.size, index: 0)
        enc.setFragmentBuffer(hudArgs, offset: 0, index: 1)  // T25 gate (args[6])
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.addCompletedHandler { _ in _ = keep; _ = (a, b) }  // keep buffers alive until the GPU is done
    }

    /// A generated midpoint in standard mode: its strips, cross-faded where they overlap.
    private func encode(_ picture: Picture, overlay: MTLTexture?, pass: MTLRenderPassDescriptor, viewport: MTLViewport, into cb: MTLCommandBuffer) {
        var keep: [CVMetalTexture] = []
        let textures = picture.strips.flatMap { planes($0, keep: &keep) } + planes(picture.prev!, keep: &keep) + planes(picture.cur.buffer, keep: &keep)
        var uniforms: [Float] = [Float(picture.strips.count), protectStatic ? 1 : 0, Float(Interpolator.stripH), Float(frameH), Float(Interpolator.overlap), 0,
                                 Float(overlay?.width ?? 0), Float(overlay?.height ?? 0)] + Interpolator.offsets.map { Float($0) } + [0, 0]
        let enc = cb.makeRenderCommandEncoder(descriptor: pass)!
        enc.setRenderPipelineState(stripPipeline)
        enc.setViewport(viewport)
        enc.setFragmentTextures(textures + [overlay ?? textures[0]], range: 0..<17)
        enc.setFragmentBytes(&uniforms, length: uniforms.count * MemoryLayout<Float>.size, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        cb.addCompletedHandler { _ in _ = keep; _ = picture }  // keep buffers alive until the GPU is done
    }

    /// The picture once more at full size, without the performance display, for `--record-output`.
    private func record(_ info: @autoclosure () -> String, into cb: MTLCommandBuffer, draw: (MTLRenderPassDescriptor, MTLViewport) -> Void) {
        lock.lock(); let grab = self.grab; self.grab = nil; lock.unlock()
        if let grab {  // the picture once more into a texture the CPU can read, in the same command buffer
            let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: frameW, height: frameH, mipmapped: false)
            td.usage = [.renderTarget]; td.storageMode = .shared
            let target = device.makeTexture(descriptor: td)!
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            draw(pass, MTLViewport(originX: 0, originY: 0, width: Double(frameW), height: Double(frameH), znear: 0, zfar: 1))
            cb.addCompletedHandler { _ in
                var bytes = [UInt8](repeating: 0, count: frameW * frameH * 4)
                target.getBytes(&bytes, bytesPerRow: frameW * 4, from: MTLRegionMake2D(0, 0, frameW, frameH), mipmapLevel: 0)
                grab(bytes)
            }
        }
        guard let recorder, let frame = recorder.buffer() else { return }
        var out: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, frame, nil, .bgra8Unorm, frameW, frameH, 0, &out)
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = CVMetalTextureGetTexture(out!)
        pass.colorAttachments[0].loadAction = .dontCare
        pass.colorAttachments[0].storeAction = .store
        draw(pass, MTLViewport(originX: 0, originY: 0, width: Double(frameW), height: Double(frameH), znear: 0, zfar: 1))
        let info = info(), time = shownAt
        cb.addCompletedHandler { _ in _ = out; recorder.append(frame, time: time, info: info) }
    }

    private func viewport(for size: CGSize) -> MTLViewport {
        let sx = size.width / Double(frameW), sy = size.height / Double(frameH)
        let scale = fill ? max(sx, sy) : min(sx, sy)  // fill: no bars, edges cut off instead
        let w = Double(frameW) * scale, h = Double(frameH) * scale
        return MTLViewport(originX: (size.width - w) / 2, originY: (size.height - h) / 2, width: w, height: h, znear: 0, zfar: 1)
    }

    // MARK: Display

    /// Called once per output frame, on the render thread, with the time that frame will appear.
    /// Nothing is queued: the picture is made for the moment it will be on screen, so every frame shows
    /// the right instant even if the one before came late, and any output rate costs the same.
    ///
    /// The moment shown is that time minus `lag`. With a large `lag` it always lies between two frames
    /// that have arrived (interpolation: smoothest, most delay). With less, part of the time it lies past
    /// the newest frame and is predicted from the last motion (extrapolation: less delay, can overshoot
    /// when motion changes).
    ///
    /// A frame is presented on every display refresh, also when the output rate is lower: then the same
    /// moment is drawn for several refreshes in a row (two at 90 fps on 180 Hz). Measured on a 180 Hz
    /// display in fullscreen: presenting every refresh, 100 % of frames last exactly one refresh;
    /// presenting only every second one, 50-90 % landed on the intended refresh.
    /// Display or fullscreen changed: how many drawables are right is found out again.
    /// Fullscreen: always three. Live (S15 log, 354 s fullscreen, lag 66) the switch to two came at the start and stayed
    /// ~200 s: 54 fps out, 76 % on time, shown moment 73.6 ms, new frame on screen after 81.4 ms; with three 60 fps, 100 %,
    /// 70.2 and 70.6 ms. Two only help a composited window (see draw).
    func resetQueue(_ layer: CAMetalLayer, fullscreen: Bool = false) {
        settleUntil = CACurrentMediaTime() + 1; twos = fullscreen ? 2 : 0
        if !Renderer.metalLink { layer.maximumDrawableCount = Renderer.drawables ?? 3 }  // CAMetalDisplayLink throws on it
    }

    // Output-path knobs (T14, agent latenz). ponytail: env knobs while testing live
    /// FG_DRAWABLES=2|3: that many drawables, always (no switching between three and two).
    static let drawables = Int(ProcessInfo.processInfo.environment["FG_DRAWABLES"] ?? "").flatMap { (2...3).contains($0) ? $0 : nil }
    /// FG_FRESH=1: read the newest frames after the drawable is there, not before waiting for it (up to a refresh newer).
    static var fresh: Bool { freshAsked || !jit.isNaN }
    private static let freshAsked = ProcessInfo.processInfo.environment["FG_FRESH"] == "1"
    /// FG_JIT=<ms>: draw that long after the refresh the display link names (negative: before it), not at once: the picture is
    /// made from frames that many ms newer and is on screen at the same refresh as before. NaN: off. Key J (with `couple`).
    static var jit = (Double(ProcessInfo.processInfo.environment["FG_JIT"] ?? "") ?? .nan) / 1000
    /// FG_COUPLE=1: the output frames follow the source frames' phase in whole refreshes (an output frame one refresh shorter
    /// or longer), so the phase lock moves the shown moment by at most about half a refresh instead of half an output frame.
    static var couple = ProcessInfo.processInfo.environment["FG_COUPLE"] == "1"
    /// FG_ELASTIC=1: when the next source frame is late (a 50 ms gap, or a field that takes long), the shown moment runs
    /// slower (down to FG_ELASTICSLOW of real time, default 0.5) instead of being predicted past the newest frame, and
    /// catches up at 115 % once the new pair is there (research scene_cut_pacing §2.4, latency_topclass). Off: unchanged.
    static let elastic = ProcessInfo.processInfo.environment["FG_ELASTIC"] == "1"
    /// FG_PHASESLEW=<percent>: how fast the phase lock may move the moment, in % of an output frame per picture (S27, default 1;
    /// 100 = as before S27).
    static let phaseSlew = (Double(ProcessInfo.processInfo.environment["FG_PHASESLEW"] ?? "") ?? 1) / 100
    static let elasticSlow = min(max(Double(ProcessInfo.processInfo.environment["FG_ELASTICSLOW"] ?? "") ?? 0.5, 0), 1)
    /// FG_METALLINK is on (main.swift): the link owns the drawables, maximumDrawableCount must not be set.
    static var metalLink = false
    /// The control window is open: each drawing command buffer reports its GPU time (`Stats.stage` "pic" for a new picture,
    /// "hold" for a copy of the last one, "std" in the standard mode) from its completed handler. No waiting anywhere.
    static var measureGpu = false
    private static let ticks: Double = { var t = mach_timebase_info_data_t(); mach_timebase_info(&t); return Double(t.denom) / Double(t.numer) * 1e9 }()
    /// Sleeps until `time` (CACurrentMediaTime seconds), to well under a millisecond.
    private static func wait(until time: Double) {
        let left = time - CACurrentMediaTime()
        guard left > 0, left < 0.05 else { return }
        mach_wait_until(mach_absolute_time() + UInt64(left * ticks))
    }

    func draw(into layer: CAMetalLayer, at requested: Double, refresh: Double, fps: Double, drawable given: CAMetalDrawable? = nil) {
        let jit = Renderer.jit
        if !jit.isNaN, given == nil { Renderer.wait(until: requested + jit) }  // FG_METALLINK hands over a drawable with a deadline: no waiting
        lock.lock(); var (prev, newest, motion, stillSince, early, older) = (self.prev, self.cur, self.motion, self.stillSince, self.previewing, self.older); var overlay = self.overlay; lock.unlock()
        let asked = CACurrentMediaTime()
        guard newest != nil, let drawable = given ?? layer.nextDrawable(), let cb = commands.makeCommandBuffer() else { return }
        if Renderer.fresh {  // waiting for the drawable can take a refresh: what arrived meanwhile goes into this picture
            lock.lock(); (prev, newest, motion, stillSince, early, older) = (self.prev, self.cur, self.motion, self.stillSince, self.previewing, self.older); overlay = self.overlay; lock.unlock()
        }
        // Three drawables is what a display fed directly needs (with two, every draw on the 180 Hz display
        // waits a whole refresh and every other display-link call is lost; on the built-in 120 Hz display
        // two flip between perfect and losing calls). Composited on 180 Hz, three means pictures queue up
        // for 3-4 refreshes: there two are as steady and are drawn 11-16 instead of 21 ms ahead. So: three,
        // two while pictures take more than 2.5 refreshes to show, and three again if calls go missing.
        lock.lock(); let queued = presentDelay / refresh; lock.unlock()
        if asked < settleUntil { lostCalls = 0 }  // going fullscreen or to another display stalls a few draws
        else {
            lostCalls += 0.02 * ((asked - lastAsked > 1.5 * refresh ? 1 : 0) - lostCalls)
            if Renderer.drawables != nil || Renderer.metalLink {
            } else if layer.maximumDrawableCount == 3, queued > 2.5, twos < 2 {  // ponytail: gives up after two tries
                layer.maximumDrawableCount = 2; twos += 1; lostCalls = 0
                print("Two drawables: pictures were waiting \(String(format: "%.1f", queued)) refreshes")
            } else if layer.maximumDrawableCount == 2, lostCalls > 0.3 {
                layer.maximumDrawableCount = 3; settleUntil = asked + 1
                print("Three drawables: with two the display lost refreshes")
            }
        }
        lastAsked = asked
        // Waiting for a free drawable can take until the requested refresh has passed (seen at 120 fps on a
        // 120 Hz display); the frame then appears one refresh later, so make the picture for that one.
        var targetTime = requested
        let now = CACurrentMediaTime()
        while targetTime < now + 0.001 { targetTime += refresh }
        // The display shows a frame later than the refresh the display link names (measured: one refresh
        // later, on both a 180 Hz and a 120 Hz display). The delay is measured as it runs and the picture
        // is made for the refresh it will really be on.
        let planned = targetTime
        lock.lock(); let delay = presentDelay; lock.unlock()
        targetTime += min(max((delay / refresh).rounded(), 0), 4) * refresh
        // The moment to draw: the start of the output frame this refresh belongs to.
        // A new output frame starts when the count of refreshes reaches `due`, counted from where the
        // current one started rather than on a fixed grid, so a lost refresh costs the least:
        // - a display-link call that never came (and we were not waiting for a drawable): that refresh
        //   kept the old picture, so it counts, and the repeat it would have shown is skipped. Nothing to see.
        // - the compositor skipped a refresh: everything queued lands one later and we wait for a free
        //   drawable meanwhile. Our missing call was not a refresh lost on screen, so it does not count:
        //   one long frame, where a fixed grid would cut the next frame short as well.
        let calls = lastRequested > 0 ? max(1, ((requested - lastRequested) / refresh).rounded()) : 1
        let waitedBefore = waited
        slot += waited ? 1 : calls
        lastRequested = requested; waited = now - asked > 0.5 * refresh
        // When this picture will be on the display: counted on from the last one, pulled gently towards
        // what the clock says. The clock alone is a refresh off now and then (a draw that waited for its
        // drawable past the refresh it was called for), and two pictures made for the same refresh would be one and the same.
        let counted = shownAt + (waitedBefore ? 1 : calls) * refresh
        shownAt = abs(targetTime - counted) > 2.5 * refresh ? targetTime : counted + 0.1 * (targetTime - counted)
        stats.lead((shownAt - now) * 1000)
        var momentTime = shownAt
        if let held, slot < due - 0.1 { momentTime = held.moment }
        else { due = (slot - due < 0.9 ? due : slot) + 1 / (fps * refresh) }
        // Still inside the same output frame: draw exactly what was drawn for it before, even if a new
        // source frame has arrived meanwhile. A held picture must not change halfway.
        let fresh = held?.moment != momentTime
        if let held, held.moment == momentTime { (prev, newest, motion, stillSince, early, older) = (held.prev, held.cur, held.motion, held.stillSince, held.early, held.older) }
        held = (momentTime, prev, newest, motion, stillSince, early, older)
        // Standard mode: the pictures in the order they came, one per output frame. Nothing is aimed at
        // a moment and nothing is predicted; a late frame leaves the last picture standing one frame longer.
        lock.lock()
        let next = standard && (fresh || showing == nil) && !pictures.isEmpty
        if next { showing = pictures.removeFirst() }
        let picture = standard ? showing : nil
        lock.unlock()
        if let picture {
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = drawable.texture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            let view = viewport(for: CGSize(width: drawable.texture.width, height: drawable.texture.height))
            if picture.strips.isEmpty || !generate {
                encode(a: picture.cur.buffer, b: picture.cur.buffer, motion: nil, t: -1, overlay: overlay, pass: pass, viewport: view, into: cb)
            } else {
                encode(picture, overlay: overlay, pass: pass, viewport: view, into: cb)
            }
            if next {
                stats.add("out")
                // The previous frame's arrival is not kept here; `fg60 inspect` takes the frame recorded before.
                let real = picture.strips.isEmpty || !generate
                record(String(format: "%.4f 0 %.6f 0", real ? -1 : 0.5, picture.cur.arrival), into: cb) { pass, view in
                    if real { encode(a: picture.cur.buffer, b: picture.cur.buffer, motion: nil, t: -1, pass: pass, viewport: view, into: cb) }
                    else { encode(picture, overlay: nil, pass: pass, viewport: view, into: cb) }
                }
                drawable.addPresentedHandler { [stats, unowned self] shown in
                    stats.shown(at: shown.presentedTime)
                    guard shown.presentedTime > 0 else { return }
                    self.lock.lock(); self.presentDelay += 0.1 * (shown.presentedTime - planned - self.presentDelay); self.lock.unlock()
                    guard picture.strips.isEmpty else { return }
                    let ms = (shown.presentedTime - picture.cur.arrival) * 1000  // a real frame: from arriving to being on the display
                    stats.used(ms); stats.real(ms); stats.age(ms)
                }
            }
            if Renderer.measureGpu { cb.addCompletedHandler { [stats] cb in stats.stage("std", (cb.gpuEndTime - cb.gpuStartTime) * 1000) } }
            cb.present(drawable)
            cb.commit()
            return
        }
        var cur = newest!
        var t = -1.0
        var fromOlder: (prev: SourceFrame, cur: SourceFrame)?
        var mv: MTLTexture?
        if generate, let prev, motion != nil || cur.kind != 0, cur.time > prev.time {
            let span = cur.time - prev.time
            if Renderer.elastic, fresh {
                // How late the frame after `cur` arrives (not here yet past its due time: at least that late), minus the
                // headroom the lag has over a usual interval (lag + phase - (gap + ready + drawn ahead - one output frame)):
                // the moment slows towards that much extra lag and gives it back at 115 % afterwards. Only late arrivals
                // (the 50 ms gaps), not fields that take a little longer than usual: with those it stretched 38 % of all
                // pictures by up to 40 ms in the replay (e_ela76, first version).
                lock.lock(); let arrived = arrivedAt, gap = gapUsual, ready = readyUsual; lock.unlock()
                let due = cur.arrival + gap
                let late = stillSince != nil ? 0 : max((arrived > cur.arrival ? arrived : now) - due - 0.003, 0)  // 3 ms: usual arrival jitter
                let headroom = max(0, lag + phase - (gap + ready + (momentTime - asked) - 1 / fps))
                let target = min(max(late - headroom, 0), 0.04), dt = min(max(momentTime - lastFreshAt, 0), 0.05)
                stretch = target > stretch ? min(target, stretch + (1 - Renderer.elasticSlow) * dt) : max(target, stretch - 0.15 * dt)
                lastFreshAt = momentTime
            }
            // Predict no further than to the moment the next frame should be on screen (it needs about half
            // an interval after arriving: motion estimation, the next output frame, the display); if it is late, wait there.
            // (Not while the moment still lies before the newest pair: that frame's motion is not drawn yet.)
            let beforeNewest = !Renderer.noOlder && older != nil && momentTime - lag - stretch - behind - phase < prev.time - 0.04 * span
            if fresh, !early, !beforeNewest, lastDrawn?.0 != ObjectIdentifier(cur.buffer) { reach += 0.1 * (min(momentTime - cur.time, 0.1) - reach) }
            var ahead = Renderer.ahead(span: span, lag: lag, reach: reach)
            // The source stopped (pause, menu, camera at rest): motion ended with the newest frame, so glide
            // back onto it over 60 ms instead of standing ahead of it and snapping back.
            if let stillSince { ahead *= max(0, 1 - (momentTime - stillSince) / 0.06) }
            // When a new frame takes longer to reach the picture than the prediction reaches (pictures queue
            // up when macOS composites), every interval would end standing at the limit for a refresh or two:
            // a stutter 30 times a second. Fall behind by what is missing instead, and creep back slowly.
            if fresh, stillSince == nil {
                let over = (momentTime - lag - stretch - behind - phase - prev.time) / span - (1 + ahead)
                // Never more than what keeps the moment past the previous frame: after a stall in the stream it
                // grew to the length of the stall, and the picture stood on real frames for seconds.
                behind = over > 0 ? min(behind + over * span, max(0, span - lag)) : behind * 0.99
                if over * span > 0.002, !stalled {  // S27: counted for the log and the display (STALLS)
                    stalled = true; lock.lock(); let card = arrivedAt <= cur.arrival; lock.unlock(); stats.stall(card: card)
                } else if over <= 0 { stalled = false }
                // Phase lock: the picture nearest the newest (or previous) frame's moment is steered onto it, so one
                // picture per interval is a real frame as it is, with all its detail. Generated ones flicker against it
                // less than against each other (standard mode shows a real frame every other picture).
                // (without the elastic stretch: that is a passing offset, the grid the real frames land on stays)
                let raw = (momentTime - lag - behind - phase - prev.time) / span, step = 1 / (fps * span), err = raw - raw.rounded()
                // S27: at most FG_PHASESLEW % (default 1) of an output frame per picture. Live (S26 log) the phase sat at its
                // limits (shown moment 74.7 / 91.4 ms at lag 83, 60 fps): it followed the drift between console and display
                // clock to ±half an output frame, then crossed to the other side in ~0.2 s, and the picture jumped a whole
                // output frame (both of Sydney's B marks 1-2 s after one). Slowed down, the crossing takes ~1.7 s at 1 % speed.
                let slew = Renderer.phaseSlew / fps
                if raw.rounded() <= 1, abs(err) < step / 2 { phase = min(max(phase + min(max(0.3 * err * span, -slew), slew), -0.5 / fps), 0.5 / fps) }
                // FG_COUPLE: past 0.9 refresh, this output frame ends a refresh sooner (later) and the phase gives that refresh
                // back: the same moments, each on screen a refresh sooner (later). Only where an output frame lasts 2+ refreshes.
                // 0.9, not 0.6: at 0.6 the phase landed 0.2 refresh from the other side and jitter shifted it back and forth
                // (replay 120 Hz: 19 of 32 shifts reversed the one before, each one output frame a refresh shorter or longer).
                if Renderer.couple, fps * refresh < 0.75 {
                    if phase > 0.9 * refresh { due -= 1; phase -= refresh; shifts += 1 }
                    else if phase < -0.9 * refresh { due += 1; phase += refresh; shifts += 1 }
                }
            }
            if fresh, stillSince == nil {  // S27: content moved unlike the display time (phase, stall, lag change): counted
                let m = momentTime - lag - stretch - behind - phase
                if lastMoment.display > 0, momentTime - lastMoment.display < 0.1, abs((m - lastMoment.content) - (momentTime - lastMoment.display)) > 0.002 { stats.jump() }
                lastMoment = (momentTime, m)
            }
            t = min(max((momentTime - lag - stretch - behind - phase - prev.time) / span, 0), 1 + ahead)
            mv = motion
            // The moment lies before the newest pair (its motion came sooner than the lag needs, or the lag is set higher):
            // drawn from the pair before instead of standing on `prev`. Without it a lag above ~gap + motion + drawn ahead
            // (about 67 ms at 60 fps) stood on real frames, and at 66 it did for whole stretches (replay: t = 0 for 4 intervals).
            if !Renderer.noOlder, let o = older, o.cur.buffer === prev.buffer, o.cur.time > o.prev.time,
               momentTime - lag - stretch - behind - phase < prev.time - 0.04 * span {
                t = min(max((momentTime - lag - stretch - behind - phase - o.prev.time) / (o.cur.time - o.prev.time), 0), 1)
                fromOlder = (o.prev, o.cur); mv = o.motion
            }
            if abs(t - t.rounded()) < 0.04, t.rounded() <= 1 { t = t.rounded() }  // close enough: the real frame
        }
        if let fromOlder { prev = fromOlder.prev; cur = fromOlder.cur }
        // "out" counts pictures that differ from the one before; a held or standing picture is presented again but not counted.
        let changed = lastDrawn?.0 != ObjectIdentifier(cur.buffer) || lastDrawn?.1 != t
        // Drawn once into `lastPicture`, then copied to the drawable on this and every refresh that holds it (0.15 instead of
        // 1.1 ms; the overlay text then changes with the pictures, not every refresh).
        let dw = drawable.texture.width, dh = drawable.texture.height
        let painted = changed || lastPicture?.width != dw || lastPicture?.height != dh
        if painted {
            if lastPicture?.width != dw || lastPicture?.height != dh {
                let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: drawable.texture.pixelFormat, width: dw, height: dh, mipmapped: false)
                td.usage = [.renderTarget, .shaderRead]; td.storageMode = .private
                lastPicture = device.makeTexture(descriptor: td)
            }
            let pass = MTLRenderPassDescriptor()
            pass.colorAttachments[0].texture = lastPicture
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            pass.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
            encode(a: prev?.buffer ?? cur.buffer, b: cur.buffer, motion: mv, t: t, overlay: overlay, kind: cur.kind, still: cur.still, pass: pass, viewport: viewport(for: CGSize(width: dw, height: dh)), into: cb)
        }
        let copy = MTLRenderPassDescriptor()
        copy.colorAttachments[0].texture = drawable.texture
        copy.colorAttachments[0].loadAction = .dontCare
        copy.colorAttachments[0].storeAction = .store
        let enc = cb.makeRenderCommandEncoder(descriptor: copy)!
        enc.setRenderPipelineState(copyPipeline)
        enc.setFragmentTexture(lastPicture, index: 0)
        enc.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
        enc.endEncoding()
        if changed {
            stats.add("out")
            record(String(format: "%.4f %.6f %.6f %d", mv == nil && cur.kind == 0 ? -1 : t, prev?.arrival ?? 0, cur.arrival, early ? 1 : 0), into: cb) {
                encode(a: prev?.buffer ?? cur.buffer, b: cur.buffer, motion: mv, t: t, kind: cur.kind, still: cur.still, pass: $0, viewport: $1, into: cb)
            }
            // Real frames whose moment this picture reaches or passes: they are on screen now.
            let moment = t < 0 ? cur.time : prev!.time + t * (cur.time - prev!.time)
            lock.lock()
            let reached = waiting.filter { $0.time <= moment + 0.0005 }.map(\.arrival)
            waiting.removeAll { $0.time <= moment + 0.0005 }
            lock.unlock()
            let firstUse = lastDrawn?.0 != ObjectIdentifier(cur.buffer) ? cur.arrival : nil
            let age0 = t < 0 ? cur.arrival : moment, mvT = mv == nil ? -1 : t, prevArrival = prev?.arrival ?? 0
            drawable.addPresentedHandler { [stats, unowned self] shown in
                stats.shown(at: shown.presentedTime)
                guard shown.presentedTime > 0 else { return }
                self.lock.lock(); self.presentDelay += 0.1 * (shown.presentedTime - planned - self.presentDelay); self.lock.unlock()
                reached.forEach { stats.real((shown.presentedTime - $0) * 1000) }
                if let firstUse { stats.used((shown.presentedTime - firstUse) * 1000) }
                // How far the shown moment trails the display when it really appears: the lag setting, unless
                // frames were missing or the picture landed on another refresh than it was made for.
                stats.age((shown.presentedTime - age0) * 1000)
                if let log = Renderer.outLog { let line = String(format: "%.6f %.4f %.6f %.6f\n", shown.presentedTime, mvT, prevArrival, cur.arrival)
                    Renderer.outQueue.async { log.write(line.data(using: .utf8)!) } }
            }
        }
        if let log = Renderer.drawLog {
            let head = String(format: "%.6f %.6f %.6f %.6f %.6f %.6f %.6f %.4f %d %d %.5f %.5f %.5f", asked, now, requested, planned, targetTime, shownAt, momentTime - lag - stretch - behind - phase,
                              t, changed ? 1 : 0, layer.maximumDrawableCount, behind, phase, reach)
            let gpu = GpuEnd()
            cb.addCompletedHandler { gpu.time = $0.gpuEndTime }
            drawable.addPresentedHandler { shown in
                let line = head + String(format: " %.6f %.6f\n", gpu.time, shown.presentedTime)
                Renderer.outQueue.async { log.write(line.data(using: .utf8)!) }
            }
        }
        if Renderer.measureGpu { cb.addCompletedHandler { [stats] cb in stats.stage(painted ? "pic" : "hold", (cb.gpuEndTime - cb.gpuStartTime) * 1000) } }
        cb.present(drawable)
        cb.commit()
        lastDrawn = (ObjectIdentifier(cur.buffer), t)
    }
    private final class GpuEnd { var time = 0.0 }

    // MARK: Offscreen (self-test)

    /// Renders one frame at full size and returns its BGRA bytes and the GPU time it took in ms.
    /// `before`: the pair before (its older frame and field), for `prevA`.
    func image(a: CVPixelBuffer, b: CVPixelBuffer, motion: MotionField?, t: Double, before: (a: CVPixelBuffer, motion: MotionField)? = nil, kind: Int = 0, still: Float = 0) -> (pixels: [UInt8], gpuMs: Double) {
        // Its own command buffer, finished first: once per source frame, not part of a refresh's time.
        let mv = motion.map { field in let cb = commands.makeCommandBuffer()!; let t = refined(field, a: a, b: b, into: cb)
            cb.commit(); cb.waitUntilCompleted(); lastRefineMs = (cb.gpuEndTime - cb.gpuStartTime) * 1000; return t }
        if Renderer.prevA, let mv, let before {
            let cb = commands.makeCommandBuffer()!; let older = refined(before.motion, a: before.a, b: a, into: cb)
            cb.commit(); cb.waitUntilCompleted(); attach(older: older, to: mv)
        }
        return offscreen { pass, viewport, cb in encode(a: a, b: b, motion: mv, t: t, kind: kind, still: still, pass: pass, viewport: viewport, into: cb) }
    }
    /// The same for a midpoint of the standard mode.
    func image(strips: [CVPixelBuffer], prev: CVPixelBuffer, cur: CVPixelBuffer) -> [UInt8] {
        let picture = Picture(strips: strips, prev: prev, cur: SourceFrame(buffer: cur, time: 0, arrival: 0))
        return offscreen { pass, viewport, cb in encode(picture, overlay: nil, pass: pass, viewport: viewport, into: cb) }.pixels
    }
    private func offscreen(_ draw: (MTLRenderPassDescriptor, MTLViewport, MTLCommandBuffer) -> Void) -> (pixels: [UInt8], gpuMs: Double) {
        let td = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .bgra8Unorm, width: frameW, height: frameH, mipmapped: false)
        td.usage = [.renderTarget, .shaderRead]; td.storageMode = .shared
        let target = device.makeTexture(descriptor: td)!
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = target
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        let cb = commands.makeCommandBuffer()!
        draw(pass, MTLViewport(originX: 0, originY: 0, width: Double(frameW), height: Double(frameH), znear: 0, zfar: 1), cb)
        cb.commit(); cb.waitUntilCompleted()
        var bytes = [UInt8](repeating: 0, count: frameW * frameH * 4)
        target.getBytes(&bytes, bytesPerRow: frameW * 4, from: MTLRegionMake2D(0, 0, frameW, frameH), mipmapLevel: 0)
        return (bytes, (cb.gpuEndTime - cb.gpuStartTime) * 1000)
    }
}

