// Frame scheduling: when each generated picture and each original goes on screen. Pure: it reads no clock and no
// global settings, so a recorded session (--trace) can be replayed offline (--simulate) and tested (--selftest).
// docs/scheduler.md describes the decisions and the trace format.
import Foundation

struct SchedulerConfig {
    var offsetMs = 0.0         // >0: fixed hold from capture PTS to the generated picture; 0 = adaptive
    var followArrival = true   // hold = this frame's own delivery delay + processing time
    var marginMs = -1.0        // headroom above the observed ready time; <0 = automatic
    var leadMs = -1.0          // hand a frame to the display layer this long before its refresh; <0 = automatic
    var holdBandMs = -1.0      // slack beyond one refresh tolerated before the hold comes down; <0 = automatic
    var steady = true
    var vsync = true
    var readyPercentile = 0.98 // the offset follows this percentile of recent ready times

    init() {}
    init(_ o: Options) {
        offsetMs = o.offsetMs; followArrival = o.followArrival; marginMs = o.marginMs; leadMs = o.leadMs
        holdBandMs = o.holdBandMs; steady = o.steady; vsync = o.vsync
    }
    var follow: Bool { followArrival && offsetMs <= 0 }
}

/// One source picture as the scheduler sees it. Times are host-clock seconds.
struct FrameIn {
    var pts: Double      // capture timestamp
    var sched: Double    // when the pipeline scheduled it (after delivery)
    var gapMs: Double    // pts minus the previous picture's pts; -1 for the first
    var big: Bool        // 4K or BGRA frames reach the display layer later: more margin and lead
}

/// The display's refresh grid: the next refresh and the refresh period, seconds. Period 0 = unknown.
struct Vsync { var target: Double; var period: Double }

struct FramePlan: Equatable {
    var mid: Double            // presentation time of the generated picture
    var orig: Double           // presentation time of this original
    var holdMs: Double         // capture PTS -> refresh that shows the original
    var effOffsetMs: Double    // capture PTS -> generated picture, before the refresh grid
    var audioDelayMs: Double   // the sound keeps to the upper step of the hold
    var lead: Double           // seconds before the refresh: mid + lead and orig + lead are refresh times
    var onGrid: Bool
    var consecutive: Bool      // the previous picture is the neighbour: a generated picture goes between
}

struct Scheduler {
    let config: SchedulerConfig
    private var readyHistory: [Double] = []   // rolling ready time, ms (from schedule in follow mode, else from capture PTS)
    private var liveOffsetMs = 0.0
    private var offsetBootstrapped = false
    private var gapHistory: [Double] = []     // recent source frame intervals, ms
    private(set) var nominalHalfMs = 1000.0 / 60.0 // half a source interval, smoothed
    private(set) var effOffsetMs = 0.0        // hold used for the latest frame, from capture PTS
    private var prevMidSlot = 0.0
    private var audioHoldHistory: [Double] = []   // last ~20 s of picture holds
    private var warmup = 0

    init(config: SchedulerConfig) { self.config = config }

    /// The first frames after a start or mode switch are slow: their ready times are not learnt.
    var warmedUp: Bool { warmup > 10 }
    /// Recent source intervals look like a 60 fps source.
    var looksLike60: Bool { gapHistory.count >= 20 && nominalHalfMs < 11 }

    /// Start or mode switch. The smoothed source interval and the last offset are kept.
    mutating func reset() {
        readyHistory.removeAll(); gapHistory.removeAll(); offsetBootstrapped = false; audioHoldHistory.removeAll()
        liveOffsetMs = 0; prevMidSlot = 0; warmup = 0
    }

    /// Source cadence: only bridge frames that are really consecutive. Returns whether this one is.
    @discardableResult
    mutating func observeGap(_ gapMs: Double) -> Bool {
        let consecutive = gapMs > 5 && gapMs < 60
        if consecutive {
            gapHistory.append(gapMs)
            if gapHistory.count > 60 { gapHistory.removeFirst(gapHistory.count - 60) }
            nominalHalfMs = min(20, max(7, percentile(gapHistory, 0.5) / 2))   // smoothed, so jitter cannot reorder frames
        }
        return consecutive
    }

    mutating func plan(_ f: FrameIn, vsync: Vsync) -> FramePlan {
        let consecutive = observeGap(f.gapMs)

        // How long to hold frames: follow the slowest recent frames; rise at once, come down slowly.
        let follow = config.follow
        if config.offsetMs > 0 { liveOffsetMs = config.offsetMs }
        else if readyHistory.count >= 20 {
            // Big (4K / BGRA) frames reaching the display layer only ~2 ms before their time often miss that refresh
            // (measured on the glass: bursts of shared refreshes whenever the hold sat on its lower step). 6 ms was clean.
            let want = percentile(readyHistory, config.readyPercentile) + (config.marginMs >= 0 ? config.marginMs : (f.big ? 8.0 : 2.0))
            if !offsetBootstrapped { liveOffsetMs = want; offsetBootstrapped = true }
            else if want > liveOffsetMs { liveOffsetMs = want }
            else if liveOffsetMs - want > 2 { liveOffsetMs -= max(0.05, (liveOffsetMs - want) * 0.01) }   // far above: come down in seconds, not minutes
        } else if liveOffsetMs == 0 { liveOffsetMs = follow ? 40 : 60 }
        // Follow mode: the capture card's delivery delay drifts in a slow sawtooth (its 60.000 fps clock against the
        // console's 59.94). Each frame's own delay is already known here, so only the processing time is estimated.
        effOffsetMs = follow ? min(100, max(0, (f.sched - f.pts) * 1000)) + liveOffsetMs : liveOffsetMs   // clamp: the first frames can carry wild timestamps
        var mid = f.pts + effOffsetMs / 1000.0        // generated frame
        var orig = mid + nominalHalfMs / 1000.0        // this original, half a source interval later
        var hold = effOffsetMs + nominalHalfMs
        var lead = 0.0
        let vt = vsync.target, vp = vsync.period
        let onGrid = config.vsync && vp > 0.004
        if onGrid {
            // Put each frame on a definite screen refresh. Timestamp jitter of a millisecond or two can
            // then no longer flip a frame between two neighbouring refreshes.
            let p = f.pts
            // Measured on the glass (ScreenCaptureKit frame status): 4K or BGRA frames handed over 3 ms before a refresh
            // often miss it and two frames then share one refresh (looks like flicker, or like no interpolation at all).
            // A sweep (1...15 ms, three 4K modes) found only 5 ms clean: 0 shared refreshes in 51 s per mode, while 3 ms
            // and 7-15 ms all showed bursts. Small NV12 frames are fine with 3 ms.
            lead = (config.leadMs >= 0 ? config.leadMs : (f.big ? 5.0 : 3.0)) / 1000.0
            let desired = p + effOffsetMs / 1000.0 + lead                      // earliest refresh this frame can make
            var slot = vt + ((desired - vt) / vp).rounded(.up) * vp
            if consecutive && prevMidSlot > 0 {
                let steps = max(1, (f.gapMs / 1000.0 / vp).rounded())
                var expected = prevMidSlot + steps * vp
                expected = vt + ((expected - vt) / vp).rounded() * vp          // back onto the current grid
                // Keep the established phase while it is still reachable and not needlessly late.
                // The hold steps by one refresh as the card's delivery delay drifts. Right at a step the per-frame jitter
                // used to flip it back and forth for seconds; every flip puts two frames on one refresh or leaves one
                // empty (seen on the glass as bursts of flicker). Hence a dead band: go up only when really unreachable
                // (no tolerance: letting the headroom shrink by 3 ms brought the bursts back at the top of every delivery cycle), come down only with a clear 5 ms beyond one refresh to spare.
                // 2026-11-19: with a 12 ms band the hold still came down once per delivery cycle (the card's sawtooth plus the
                // one-capture-frame jump when the picked half changes add up to more than a refresh of slack): 65 level
                // changes in 15 minutes of play, seen as flicker in bursts. Steady now tolerates a whole extra refresh of
                // slack, so the established rhythm on the glass is kept through the cycle (--hold-band <ms> to override).
                // 2026-11-19 later the same day: the wider band (--hold-band 23) did stop the level changes but the flicker of the
                // fast tier stayed, and the careful tier sat at 101 ms instead of ~80. Default is back to 12 ms.
                let band = config.holdBandMs >= 0 ? config.holdBandMs / 1000.0 : (config.steady ? 0.012 : 0.005)
                if expected >= desired && expected <= desired + vp + band { slot = expected }
            }
            prevMidSlot = slot
            let halfSlots = max(1, (nominalHalfMs / 1000.0 / vp).rounded())
            mid = slot - lead
            orig = slot + halfSlots * vp - lead
            hold = (slot + halfSlots * vp - p) * 1000.0
        }
        // The picture's hold steps up and down with the card's delivery sawtooth (every ~8 s). Each change of the
        // sound's delay is an audible skip, so the sound keeps to the upper step: at most one refresh behind the picture.
        audioHoldHistory.append(hold)
        if audioHoldHistory.count > 600 { audioHoldHistory.removeFirst(audioHoldHistory.count - 600) }
        return FramePlan(mid: mid, orig: orig, holdMs: hold, effOffsetMs: effOffsetMs, audioDelayMs: percentile(audioHoldHistory, 0.95),
                         lead: lead, onGrid: onGrid, consecutive: consecutive)
    }

    /// The generated picture for `f` became ready at `ready` (host seconds).
    mutating func observeReady(_ ready: Double, for f: FrameIn) {
        warmup += 1
        guard warmedUp else { return }
        readyHistory.append((ready - (config.follow ? f.sched : f.pts)) * 1000)
        if readyHistory.count > 180 { readyHistory.removeFirst(readyHistory.count - 180) }
    }
}

// MARK: - Trace: one CSV row per source picture

struct TraceRow {
    enum Kind: String { case frame, pass, reset }
    var kind: Kind
    var frame = FrameIn(pts: 0, sched: 0, gapMs: -1, big: false)
    var arrival = 0.0
    var ready: Double? = nil
    var vsync = Vsync(target: 0, period: 0)
    var mode = ""
    var plan: FramePlan? = nil

    static let columns = "kind,pts,arrival,sched,ready,gap_ms,vs_target,vs_period,big,mode,mid,orig,hold_ms,eff_offset_ms,audio_delay_ms,lead_ms"

    /// Doubles print in their shortest exact form, so a replay reads back the very same values.
    var csv: String {
        func d(_ v: Double?) -> String { v.map { "\($0)" } ?? "" }
        if kind == .reset { return "reset" + String(repeating: ",", count: 15) + "\n" }
        let f = frame, p = plan
        return [kind.rawValue, d(f.pts), d(arrival), d(f.sched), d(ready), d(f.gapMs), d(vsync.target), d(vsync.period), f.big ? "1" : "0", mode,
                d(p?.mid), d(p?.orig), d(p?.holdMs), d(p?.effOffsetMs), d(p?.audioDelayMs), d(p.map { $0.lead * 1000 })].joined(separator: ",") + "\n"
    }

    init(kind: Kind) { self.kind = kind }

    init?(csv line: Substring) {
        let c = line.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard c.count >= 16, let k = Kind(rawValue: c[0]) else { return nil }
        kind = k
        if k == .reset { return }
        func d(_ i: Int) -> Double? { Double(c[i]) }
        guard let pts = d(1), let sched = d(3), let gap = d(5) else { return nil }
        frame = FrameIn(pts: pts, sched: sched, gapMs: gap, big: c[8] == "1")
        arrival = d(2) ?? 0; ready = d(4)
        vsync = Vsync(target: d(6) ?? 0, period: d(7) ?? 0)
        mode = c[9]
        if let mid = d(10), let orig = d(11), let hold = d(12), let eff = d(13), let au = d(14), let lead = d(15) {
            plan = FramePlan(mid: mid, orig: orig, holdMs: hold, effOffsetMs: eff, audioDelayMs: au, lead: lead / 1000,
                             onGrid: false, consecutive: false)
        }
    }
}

extension SchedulerConfig {
    var traceHeader: String {
        func b(_ v: Bool) -> String { v ? "1" : "0" }
        return "# config follow_arrival=\(b(followArrival)) offset_ms=\(offsetMs) margin_ms=\(marginMs) lead_ms=\(leadMs) hold_band_ms=\(holdBandMs) steady=\(b(steady)) vsync=\(b(vsync)) ready_pct=\(readyPercentile * 100)\n"
    }
    mutating func apply(header line: Substring) {
        for kv in line.split(separator: " ") {
            let p = kv.split(separator: "=", maxSplits: 1)
            guard p.count == 2, let v = Double(p[1]) else { continue }
            switch p[0] {
            case "follow_arrival": followArrival = v != 0
            case "offset_ms": offsetMs = v
            case "margin_ms": marginMs = v
            case "lead_ms": leadMs = v
            case "hold_band_ms": holdBandMs = v
            case "steady": steady = v != 0
            case "vsync": vsync = v != 0
            case "ready_pct": readyPercentile = v / 100
            default: break
            }
        }
    }
}

/// `--trace <file.csv>`: rows are formatted and written on a background queue, never on the frame queue.
final class TraceWriter {
    private static var shared: TraceWriter?
    private let queue = DispatchQueue(label: "trace.writer", qos: .utility)
    private let handle: FileHandle
    private var buffer = Data()

    static func open(_ path: String, config: SchedulerConfig) -> TraceWriter? {
        FileManager.default.createFile(atPath: path, contents: nil)
        guard let h = FileHandle(forWritingAtPath: path) else { return nil }
        let w = TraceWriter(h)
        w.buffer.append(contentsOf: ("# macap scheduler trace v1\n" + config.traceHeader + TraceRow.columns + "\n").utf8)
        shared = w
        atexit { TraceWriter.shared?.close() }
        return w
    }
    private init(_ h: FileHandle) { handle = h }

    func add(_ row: TraceRow) {
        queue.async {
            self.buffer.append(contentsOf: row.csv.utf8)
            if self.buffer.count >= 1 << 16 { self.handle.write(self.buffer); self.buffer.removeAll(keepingCapacity: true) }
        }
    }
    func close() {
        queue.sync { handle.write(buffer); buffer.removeAll(); try? handle.synchronize() }
    }
}

// MARK: - Offline replay

struct SimResult {
    var plans: [FramePlan] = []
    var holds: [Double] = []
    var frames = 0, lateMids = 0, droppedMids = 0
    var doubles = 0          // refreshes that got two pictures
    var empties = 0          // refreshes left empty inside a 60 fps sequence
    var levelChanges = 0     // the hold moved by a refresh or more between neighbouring pictures
    var seconds = 0.0
    var compared = 0, mismatches = 0
    var firstMismatch: String?
    var digest: UInt64 = 0xcbf29ce484222325   // FNV-1a over every planned mid, orig and hold

    var levelChangesPerMinute: Double { seconds > 0 ? Double(levelChanges) / (seconds / 60) : 0 }
}

enum Simulation {
    /// Replays `rows` through a fresh scheduler. Statistics count frames from `settle` seconds after the first one.
    /// Picture model: each picture lands on its planned refresh; a generated picture that is ready after its time
    /// lands on the first refresh it can still make, and one more than 8 ms late is dropped (as the pipeline does).
    static func run(_ rows: [TraceRow], _ cfg: SchedulerConfig, settle: Double = 0) -> SimResult {
        var s = Scheduler(config: cfg)
        var r = SimResult()
        struct Pic { var slot: Double; var seq: Int; var period: Double; var halfSlots: Double }
        var pics: [Pic] = []
        var seq = 0
        var prevHold: (seq: Int, ms: Double)?
        var start: Double?, last = 0.0
        func mix(_ v: Double) { var b = v.bitPattern; for _ in 0..<8 { r.digest = (r.digest ^ (b & 0xff)) &* 0x100000001b3; b >>= 8 } }
        for row in rows {
            switch row.kind {
            case .reset: s.reset(); seq += 1; continue
            case .pass: s.observeGap(row.frame.gapMs); seq += 1; continue
            case .frame: break
            }
            let f = row.frame
            let p = s.plan(f, vsync: row.vsync)
            if let ready = row.ready { s.observeReady(ready, for: f) }
            if !p.consecutive { seq += 1 }
            r.plans.append(p)
            mix(p.mid); mix(p.orig); mix(p.holdMs)
            if let rec = row.plan {
                r.compared += 1
                let same = rec.mid == p.mid && rec.orig == p.orig && rec.holdMs == p.holdMs && rec.effOffsetMs == p.effOffsetMs && rec.audioDelayMs == p.audioDelayMs
                if !same {
                    r.mismatches += 1
                    if r.firstMismatch == nil {
                        r.firstMismatch = "pts \(f.pts): recorded mid \(rec.mid) orig \(rec.orig) hold \(rec.holdMs), replayed mid \(p.mid) orig \(p.orig) hold \(p.holdMs)"
                    }
                }
            }
            if start == nil { start = f.pts }
            guard f.pts >= start! + settle else { continue }
            last = f.pts
            r.frames += 1
            r.holds.append(p.holdMs)
            let vp = row.vsync.period
            if let prev = prevHold, prev.seq == seq, abs(p.holdMs - prev.ms) > (p.onGrid ? vp * 500 : 8) { r.levelChanges += 1 }
            prevHold = (seq, p.holdMs)
            var midShown = false, late = 0.0
            if let ready = row.ready {
                late = ready - p.mid
                if late > 0 { r.lateMids += 1 }
                if late > 0.008 { r.droppedMids += 1 } else { midShown = true }
            }
            guard p.onGrid else { continue }
            let half = max(1, ((p.orig - p.mid) / vp).rounded())
            if midShown {
                let slot = p.mid + p.lead + (late > 0 ? (late / vp).rounded(.up) * vp : 0)
                pics.append(Pic(slot: slot, seq: seq, period: vp, halfSlots: half))
            }
            pics.append(Pic(slot: p.orig + p.lead, seq: seq, period: vp, halfSlots: half))
        }
        if let start { r.seconds = last - (start + settle) }
        pics.sort { $0.slot < $1.slot }
        for (a, b) in zip(pics, pics.dropFirst()) where a.seq == b.seq {
            let d = ((b.slot - a.slot) / b.period).rounded()
            if d == 0 { r.doubles += 1 }
            else { r.empties += max(0, Int((d / b.halfSlots).rounded()) - 1) }
        }
        return r
    }

    static func report(_ r: SimResult) -> String {
        String(format: "frames %d over %.1f s | hold p50 %.1f p95 %.1f ms | mids late %d (dropped %d) | refreshes with two pictures %d | refreshes left empty %d | hold level changes %.1f/min (%d)",
               r.frames, r.seconds, percentile(r.holds, 0.5), percentile(r.holds, 0.95), r.lateMids, r.droppedMids, r.doubles, r.empties, r.levelChangesPerMinute, r.levelChanges)
    }
}

/// `--simulate <trace.csv> [--hold-band ms] [--margin ms] [--lead ms] [--offset-pct p]`
func runSimulate(_ args: [String]) -> Int32 {
    guard let at = args.firstIndex(of: "--simulate"), at + 1 < args.count,
          let text = try? String(contentsOfFile: args[at + 1], encoding: .utf8) else {
        fputs("usage: --simulate <trace.csv> [--hold-band ms] [--margin ms] [--lead ms] [--offset-pct p]\n", stderr); return 2
    }
    var cfg = SchedulerConfig()
    var rows: [TraceRow] = []
    for line in text.split(separator: "\n") {
        if line.hasPrefix("# config ") { cfg.apply(header: line.dropFirst(9)) }
        else if let row = TraceRow(csv: line) { rows.append(row) }
    }
    var changed: [String] = []
    func value(_ names: String...) -> Double? {
        for n in names { if let i = args.firstIndex(of: n), i + 1 < args.count, let v = Double(args[i + 1]) { changed.append("\(n) \(args[i + 1])"); return v } }
        return nil
    }
    if let v = value("--hold-band") { cfg.holdBandMs = v }
    if let v = value("--margin") { cfg.marginMs = v }
    if let v = value("--lead", "--lead-ms") { cfg.leadMs = v }
    if let v = value("--offset-pct") { cfg.readyPercentile = v / 100 }
    let r = Simulation.run(rows, cfg)
    print((changed.isEmpty ? "recorded settings" : changed.joined(separator: " ")) + ": " + Simulation.report(r))
    guard changed.isEmpty else { return 0 }
    if r.compared == 0 { print("trace has no recorded plan to compare"); return 0 }
    if r.mismatches == 0 { print("replay reproduces the recorded mid/orig/hold exactly: \(r.compared) of \(r.compared) frames"); return 0 }
    print("replay differs from the recording in \(r.mismatches) of \(r.compared) frames; first: \(r.firstMismatch ?? "")")
    return 1
}

// MARK: - Self-test on synthetic sessions

enum SchedulerSelfTest {
    /// A 30 fps source on the host clock. The same seed every time, so the result is fixed. `delivery` maps seconds since start to the card's delivery delay (s);
    /// `jitter` adds up to that much (s) either way to each picture's delivery.
    static func trace(screenHz: Double, seconds: Double = 60, delivery: (Double) -> Double = { _ in 0.015 }, jitter deliveryJitter: Double = 0,
                      slowFrame: Int? = nil, gapAt: Int? = nil) -> [TraceRow] {
        var rows: [TraceRow] = []
        var rng: UInt64 = 0x2545F4914F6CDD1D
        func jitter() -> Double { rng = rng &* 6364136223846793005 &+ 1442695040888963407; return Double(rng >> 11) / Double(1 << 53) * 0.003 - 0.0015 }
        let t0 = 1000.0, phase = 0.0047, period = 1 / screenHz
        var shift = 0.0, prev: Double?
        for i in 0..<Int(seconds * 30) {
            if i == gapAt { shift += 0.050 - 1.0 / 30 }
            let pts = t0 + Double(i) / 30 + shift
            let arrival = pts + delivery(pts - t0) + jitter() / 0.0015 * deliveryJitter
            let sched = arrival + 0.0003
            let gap = prev.map { (pts - $0) * 1000 } ?? -1
            var row = TraceRow(kind: .frame)
            row.frame = FrameIn(pts: pts, sched: sched, gapMs: gap, big: false)
            row.arrival = arrival
            let proc = 0.012 + jitter(), slow = i == slowFrame ? 0.045 : proc
            if prev != nil { row.ready = sched + slow }
            row.vsync = Vsync(target: t0 + phase + ((sched - t0 - phase) / period).rounded(.up) * period, period: period)
            row.mode = "test"
            rows.append(row)
            prev = pts
        }
        return rows
    }

    /// The card's 60.000 Hz clock against the console's 59.94: the delivery delay climbs one capture frame every ~16.7 s.
    static func sawtooth(_ t: Double) -> Double { 0.006 + (1.0 / 60) * (t * 0.06 - (t * 0.06).rounded(.down)) }

    /// Fixed results of the current rule for each synthetic session. `doubles`, `empties`, `levelChanges`, `late` and
    /// `dropped` are SimResult counts; `digest` covers every planned time, so any change in a plan shows up here.
    struct Expect {
        var name: String; var rows: [TraceRow]; var hold: ClosedRange<Double>
        var doubles = 0, empties = 0, levelChanges = 0, late = 0, dropped = 0
        var digest: UInt64
    }

    // Hold bounds follow from the rule: delivery + ready p98 (~13.5 ms) + 2 ms margin + 3 ms lead, rounded up to a
    // refresh (at most one more, plus the 12 ms band, to keep the phase), then half a source interval to the original.
    static let cases: [Expect] = [
        Expect(name: "steady 30 fps on 60 Hz", rows: trace(screenHz: 60), hold: 50...68, digest: 0xa22fd7bbde951871),
        Expect(name: "steady 30 fps on 120 Hz", rows: trace(screenHz: 120), hold: 50...68, digest: 0x3f24fa2be5091358),
        // The known flicker: the hold steps with the card's sawtooth and every step shares or skips a refresh.
        Expect(name: "sawtooth delivery 6-23 ms", rows: trace(screenHz: 60, delivery: sawtooth, jitter: 0.001), hold: 40...87,
               doubles: 3, empties: 3, levelChanges: 6, digest: 0xcad41c05d58d0846),
        // One slow picture is dropped and leaves its refresh empty, but must not raise the hold: same plan as steady.
        Expect(name: "one 45 ms picture", rows: trace(screenHz: 60, slowFrame: 900), hold: 50...68,
               empties: 1, late: 1, dropped: 1, digest: 0xa22fd7bbde951871),
        // The missing source picture leaves one refresh empty; the rhythm continues on the same hold.
        Expect(name: "one 50 ms gap", rows: trace(screenHz: 60, gapAt: 900), hold: 50...68, empties: 1, digest: 0x1f22749c5b757c31),
    ]

    /// nil when every case holds; otherwise what failed.
    static func run() -> String? {
        let settle = 3.0   // the first seconds learn the processing time: the hold starts high and settles
        for c in cases {
            let r = Simulation.run(c.rows, SchedulerConfig(), settle: settle)
            let lo = r.holds.min() ?? -1, hi = r.holds.max() ?? -1
            let tag = "\(c.name): " + Simulation.report(r)
            if !c.hold.contains(lo) || !c.hold.contains(hi) {
                return tag + String(format: " — hold %.1f...%.1f ms outside %.0f...%.0f", lo, hi, c.hold.lowerBound, c.hold.upperBound)
            }
            let got = [r.doubles, r.empties, r.levelChanges, r.lateMids, r.droppedMids], want = [c.doubles, c.empties, c.levelChanges, c.late, c.dropped]
            if got != want { return tag + " — expected two-picture/empty refreshes, level changes, late, dropped \(want), got \(got)" }
            if r.digest != c.digest { return tag + " — plan changed: digest " + String(r.digest, radix: 16) + ", expected " + String(c.digest, radix: 16) }
        }
        return nil
    }
}
