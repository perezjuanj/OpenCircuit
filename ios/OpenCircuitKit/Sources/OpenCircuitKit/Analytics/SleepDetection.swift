// Sleep/active period detection — ported from openwhoop-algos/src/activity.rs.
// Classifies a timeline of stillness readings into Sleep/Active periods, then
// `findSleep` extracts the main sleep block. Device-agnostic.
//
// Two front-ends feed the same core pipeline:
//   • detectFromGravity — a 3-axis gravity vector (openwhoop's original input).
//   • detectFromMotion  — RingConn's 0x4c [10:15] per-30 s motion counts (🟢,
//     PROTOCOL.md §5.3). On the 2026-06-13 night this recovers the in-bed window
//     00:33→09:34 vs the app's ~00:32→09:30 (time-in-bed). This is the real wiring.
// Finer Awake/Light/Deep/REM staging needs an HR-based model (see BulkSleep) and
// is not part of openwhoop's stillness detection.

import Foundation

/// One reading on the activity timeline. `gravity == nil` means no gravity data,
/// which the algorithm treats as movement (active), matching openwhoop.
public struct GravitySample: Sendable, Equatable {
    public let time: Date
    public let gravity: SIMD3<Float>?
    public init(time: Date, gravity: SIMD3<Float>?) {
        self.time = time
        self.gravity = gravity
    }
}

/// One reading on the motion timeline: a per-30 s movement magnitude (the 0x4c
/// [10:15] motion count). Unworn/no-measurement samples carry `.greatestFiniteMagnitude`.
public struct MotionSample: Sendable, Equatable {
    public let time: Date
    public let movement: Float
    public init(time: Date, movement: Float) {
        self.time = time
        self.movement = movement
    }
}

/// One skin-temperature reading on the wear-detection timeline (#41). Skin temp rides
/// the 0x10/0x87 descriptor (PROTOCOL.md §5.4), not the 0x4c sleep records, so callers
/// thread the night's persisted temperature samples in alongside the motion timeline.
public struct TemperatureSample: Sendable, Equatable {
    public let time: Date
    public let celsius: Double
    public init(time: Date, celsius: Double) {
        self.time = time
        self.celsius = celsius
    }
}

/// One heart-rate reading on the HR-gate timeline. HR rides the 0x4c epoch head (byte[4], 🟢
/// ALL-DAY HR; PROTOCOL.md §5.3), so callers build this from the SAME records that feed the
/// motion timeline — no extra channel is needed. Used to reject an awake-but-still block from sleep.
public struct HeartRateSample: Sendable, Equatable {
    public let time: Date
    public let bpm: Int
    public init(time: Date, bpm: Int) {
        self.time = time
        self.bpm = bpm
    }
}

public enum Activity: Equatable, Sendable { case sleep, active }

/// A `.sleep` block one of `detectFromMotion`'s removing post-filters judged (#482, decision 120d):
/// which gate, the block's bounds, how many sleep-vitals epochs it held, and whether it was KEPT
/// (the HR gate would have flipped it but the dense-sleep-vitals exemption saved it). Diagnostics
/// only; carries no HR value.
public struct SleepVeto: Equatable, Sendable {
    public enum Gate: String, Sendable { case hr, wear }
    public let gate: Gate
    public let start: Date
    public let end: Date
    public let vitals: Int
    public let kept: Bool

    public init(gate: Gate, start: Date, end: Date, vitals: Int, kept: Bool) {
        self.gate = gate
        self.start = start
        self.end = end
        self.vitals = vitals
        self.kept = kept
    }
}

public struct ActivityPeriod: Equatable, Sendable {
    public let activity: Activity
    public let start: Date
    public let end: Date

    public init(activity: Activity, start: Date, end: Date) {
        self.activity = activity
        self.start = start
        self.end = end
    }

    public var duration: TimeInterval { end.timeIntervalSince(start) }
    public var isActive: Bool { activity == .active }

    // Thresholds (from openwhoop, "notebook analysis").
    static let activityChangeThreshold: TimeInterval = 15 * 60
    static let minSleepDuration: TimeInterval = 60 * 60
    public static let maxSleepPause: TimeInterval = 60 * 60
    static let gravityStillThreshold: Float = 0.01     // g
    static let gravityWindowMinutes = 15
    static let gravityStillFraction: Float = 0.70
    public static let gravityMaxGap: TimeInterval = 20 * 60
    /// Motion-count stillness threshold for the 0x4c [10:15] channel (🟢 grounded:
    /// recovers the captured night's in-bed window). Baseline `01` = still.
    static let motionStillThreshold: Float = 2

    /// Minimum skin temperature for the ring to count as WORN.
    ///
    /// 🟢 GROUND-TRUTHED 2026-09-24 against the labelled charger A/B captures
    /// (`captures/charger66b_20260619`), using descriptor `[2] == 0x04` — the confirmed on-charger
    /// byte (PROTOCOL.md §5.4) — as the label. Both distributions, in °C:
    ///
    ///     WORN    ([2] = 0x02/0x03, n = 856)   p05 28.4  p25 32.1  median 33.5  p75 34.2  max 35.8
    ///     CHARGER ([2] = 0x04,      n = 70)    p05 26.0  p25 26.3  median 27.4  p75 31.1  max 33.7
    ///
    /// (One computation over both 0.1 °C channels `[6:8]`/`[8:10]`, `0x02` and `0x03` merged as worn.)
    ///
    /// ⚠️ THIS CORRECTS THE TWO CLAIMS THIS COMMENT USED TO MAKE.
    ///
    ///  1. "Off-wrist falls toward room ambient (~20–24 °C), so 28 is a conservative midpoint" is
    ///     WRONG. Off-finger does not reach ambient — the ring holds body heat and decays slowly,
    ///     so its p75 is 31.1 °C and its max is 33.7 °C, deep inside the worn band. 28 °C is not a
    ///     midpoint between two separated populations; it sits at the WORN p05. A Gen 3 tester's
    ///     export shows the consequence directly: his off-finger run reads a flat 28.00–28.30 °C —
    ///     and its floor is exactly 28.00, with nothing at all beneath it, because THIS GATE
    ///     censored everything below it.
    ///  2. "Used ONLY to exclude cold still blocks from sleep (#41) … a miss costs at worst an
    ///     unfiltered charger block" is STALE. The same constant also gates what reaches the
    ///     NIGHTLY temperature path and Apple Health (`RingSession.persist`, "#41's guarantee"),
    ///     so a miss can also put an off-finger reading into a nightly skin-temperature mean and
    ///     into HealthKit. The blast radius is larger than this line claimed.
    ///
    /// THE VALUE STAYS 28.0 ANYWAY, and that is a measured decision, not inertia. The two
    /// distributions OVERLAP — a just-donned ring warming up and a just-removed ring cooling down
    /// both traverse the same band — so no instantaneous threshold separates them. Raising it to
    /// 30 °C discards 12.7 % of LABELLED-WORN readings while still admitting 31.4 % of charger ones;
    /// 31 °C discards 13.9 % and still admits 27.1 %. Both are strictly worse on both counts, and the
    /// worn readings they would throw away include genuinely cold fingers.
    ///
    /// ⚠️ SO THE CONTAMINATION THIS CONSTANT CANNOT CATCH IS ONLY HALF-HANDLED. The NIGHTLY-MEAN half
    /// is handled downstream by `SkinTempBaseline.minNightlyCoverage`, which withholds a night whose
    /// samples are too clustered to represent it (see its 39-night measurement). The HEALTHKIT half is
    /// NOT handled anywhere: this constant is the only gate on the per-sample write path, so an
    /// off-finger reading in the 28–31 °C band still reaches Apple Health as `.bodyTemperature`. That
    /// gap is open and wants its own ticket — do not read the downstream gate as closing it.
    public static let wornMinTemperatureC: Double = 28.0

    /// HR gate (awake-but-still detection). A still `.sleep` block whose MEDIAN heart rate exceeds
    /// the night's resting floor by more than `awakeHRMarginBPM` is reclassified `.active`. The
    /// motion detector is blind to a still-but-AWAKE period — sitting out late, a long sedentary
    /// evening — because the hand isn't moving, and the wear gate can't catch it (the ring is worn).
    /// HR can: a real sleep block settles near the night's own resting floor, while an awake-still
    /// block runs well above it. 🟢 grounded on the 2026-06-23 night, where the app staged a
    /// 22:22–23:34 "sleep" block whose HR was 97–120 bpm (~35 bpm over the night's ~71 bpm floor)
    /// while the user was out. Conservative margin so genuine light/REM elevations are never
    /// rejected; like the wear gate, the HR gate only REMOVES sleep, never adds it.
    public static let awakeHRMarginBPM = 25
    /// Low percentile of the night's worn HR used as the resting-floor estimate — self-calibrating
    /// per person, and robust to a mostly-awake night because it picks the low tail.
    static let sleepHRFloorPercentile: Double = 0.10
    /// Minimum HR readings (globally, and inside a block) before the gate will act, so a single
    /// stray reading can neither set a bogus floor nor flip a block.
    static let minHRSamplesForGate = 3
    /// How many times an HR level must recur before `sleepHRFloor` counts it (#482, decision 120b).
    /// The floor takes a low percentile of DISTINCT levels (see `heartRateGate`), which gives one
    /// stray reading the same weight as a level the body held for an hour: a few 35–45 bpm artefacts
    /// (`LiveHR.validBPM` admits 30) pulled the floor down and made the gate flip a real night. Three
    /// readings is three 150 s epochs (7.5 min) at that exact level, which every level a sleeper holds
    /// reaches over a night and a lone artefact does not. Only levels AT OR BELOW the distinct-level
    /// floor are ever dropped, and the result is clamped to it (#482, decision 120i(1)): dropping
    /// rare HIGH levels (a workout ramp visits each level once) would shrink the level count and move
    /// the percentile index DOWN into the sleeping levels, lowering the floor and making the gate flip
    /// more. So the floor is never below the distinct-level estimate, for any input.
    static let hrFloorMinLevelRepeats = 3

    /// HR-gate exemption on dense sleep vitals (#482, decision 120a): the gate does not veto a night
    /// the ring itself measured as sleep. A `.sleep` block is left as detected when at least
    /// `hrGateVitalsCoverage` of its consecutive `hrGateVitalsWindow`-long windows each hold at least
    /// `hrGateVitalsMinPerWindow` sleep-vitals epochs (the strict `BulkSleep.sleepVitalTimeline`, the
    /// evidence `sleepVitalsRescue` also trusts). These are deliberately NOT `rescueWindow` /
    /// `rescueMinHRVInWindow`: a shared knob would couple two behaviours a later fit would move together.
    ///
    /// The cadence numbers (PROTOCOL.md §5.3, "The SpO2 DUTY CYCLE", 🟢 5650 records / 4 rings): while
    /// the ring runs its sleep program it takes a reading every 300 s on 150 s epochs, so sleep-vitals
    /// and activity epochs alternate 1:1 and a 30-min window holds 6 sleep-vitals epochs. Requiring 3
    /// of them per window, over 75 % of windows, tolerates about 40 % of the HRV-bearing epochs
    /// dropping out at random, not half: with 60 % retained a window holds 3 or more of its 6 with
    /// probability 0.82, with 50 % only 0.66, below the 75 % coverage (decision 120i(2); a night
    /// keeping 70 % is pinned exempt by test). The 75 % also lets a night with a short gap in the
    /// cadence (a stir, a lost reading) keep its exemption.
    ///
    /// The rule counts HRV-bearing epochs (`hrvRMSSD`), not the SpO2 template the duty cycle is
    /// measured on. Whether an awake-still evening carries HRV-bearing epochs is UNMEASURED. The gate's
    /// grounding case (the 97–120 bpm evening block, `awakeHRMarginBPM`) is still flipped because it
    /// had no HRV cadence; an awake-still evening that does carry one would now be kept. ⚠️ Known limit: a ring with continuous SpO2 enabled holds the cadence for
    /// 12 h (PROTOCOL.md, ring `u4`), so on it an awake-still evening is no longer vetoed by HR.
    static let hrGateVitalsWindow: TimeInterval = 30 * 60
    /// Sleep-vitals epochs a window needs to count as dense (see `hrGateVitalsWindow`).
    static let hrGateVitalsMinPerWindow = 3
    /// Share of a block's windows that must be dense (see `hrGateVitalsWindow`).
    static let hrGateVitalsCoverage: Double = 0.75

    /// Sleep-vitals rescue (the SYMMETRIC counterpart to the HR gate). The motion detector is blind
    /// to a still-but-AWAKE period (→ HR gate). It is EQUALLY blind the other way: a MOVING-but-ASLEEP
    /// stretch — a restless pre-wake morning of posture shifts and limb movement — reads as motion and
    /// is classified `.active`, truncating the night at the first stir even though the sleeper is still
    /// down. The `motionAboveLocalFloor` normaliser makes this worse: a night that is dead-still for
    /// hours then moves more before waking has a very low floor, so the morning plateau is measured as
    /// large motion. HR/HRV catch what motion can't — during that stretch the ring keeps emitting
    /// sleep-vitals epochs (HRV present, PROTOCOL §5.3) at a heart rate still near the night's resting
    /// floor, whereas true wake shows the sleep-vitals stream thin out AND HR climb. 🟢 grounded on the
    /// 2026-07-04 night (Gen 2): the ring recorded continuous sleep-vitals 06:49→08:30 (HR ~53, HRV on
    /// ~half the epochs) that motion mis-scored as 1h40m of "active", cutting a real 7h32m night to
    /// 5h44m. So we EXTEND the detected night's tail forward one epoch at a time while the trailing
    /// window still looks like sleep-vitals sleep, and stop at the first sustained wake. Like the wear
    /// and HR gates this is conservative and one-directional — it only ever grows the night's TAIL from
    /// where motion already found sleep; it never seeds a new block, never touches the pre-onset
    /// evening, and is gated by HR so it cannot rescue a genuine (elevated-HR) wake.
    ///
    /// Trailing window over which the tail-extension tests "still sleeping": short enough to stop
    /// promptly at true wake, long enough to bridge the ~2.5-min activity/sleep-vitals epoch interleave.
    static let rescueWindow: TimeInterval = 15 * 60
    /// Minimum sleep-vitals (HRV-bearing) epochs required inside the trailing window for the tail to
    /// keep extending. Below this the ring is no longer measuring sleep vitals at cadence → treat as
    /// awake and stop. Two epochs ≈ the sleep-vitals cadence across a 15-min window.
    static let rescueMinHRVInWindow = 2
    /// Nominal epoch cadence used to step the tail extension. Kept local so this detector stays
    /// device-agnostic (openwhoop port); the RingConn 0x4c step is 150 s (BulkRecord.epochSeconds).
    static let rescueEpochStep: TimeInterval = 150

    private struct Temp {
        var activity: Activity
        var start: Date
        var end: Date
        /// This run begins immediately after a DATA HOLE (`detect` broke here on `maxGap`, not on a
        /// class change). Nothing was recorded between the previous run's end and this run's start,
        /// so no merge may carry a boundary across it — see `filterMerge` (#193).
        var afterHole: Bool = false
    }

    /// First Sleep period longer than `minSleepDuration`, removed from `events`.
    public static func findSleep(_ events: inout [ActivityPeriod]) -> ActivityPeriod? {
        while !events.isEmpty {
            let event = events.removeFirst()
            if event.activity == .sleep && event.duration > minSleepDuration { return event }
        }
        return nil
    }

    /// The main overnight sleep block as the CLUSTERED span of sleep periods: chain consecutive
    /// `.sleep` periods whose intervening gap is shorter than `maxPause` (a brief awakening or a
    /// posture shift, not a true wake), then return the longest cluster's `[firstStart, lastEnd]`
    /// when it spans at least `minSleepDuration`. Brief awakenings inside the span stay as `.active`
    /// periods so the caller still surfaces them as awake sub-segments. Without this, a night broken
    /// by a >15-min stir (Gen 2) or a posture-driven motion-floor step (Gen 3, where each step reads
    /// briefly "active" until the rolling floor catches up) collapses to just its longest fragment,
    /// badly under-counting the night. `maxSleepPause` was defined for exactly this but unused until
    /// now. A clean single-block night (every existing single-night test) returns that block verbatim.
    public static func mainSleepBlock(_ periods: [ActivityPeriod],
                                      maxPause: TimeInterval = maxSleepPause) -> ActivityPeriod? {
        guard let best = sleepClusters(periods, maxPause: maxPause).max(by: { $0.duration < $1.duration }),
              best.duration > minSleepDuration else { return nil }
        return best
    }

    /// Every clustered span of sleep periods, chronologically: the chaining `mainSleepBlock` does,
    /// without picking one or applying a length floor. Lets a caller holding more than one night
    /// (the ring's nap pass over the 30 h archive, decision 69) see each night, not just the longest.
    public static func sleepClusters(_ periods: [ActivityPeriod],
                                     maxPause: TimeInterval = maxSleepPause) -> [ActivityPeriod] {
        let sleeps = periods.filter { $0.activity == .sleep }.sorted { $0.start < $1.start }
        var clusters: [(start: Date, end: Date)] = []
        for s in sleeps {
            if let last = clusters.last, s.start.timeIntervalSince(last.end) < maxPause {
                clusters[clusters.count - 1].end = max(last.end, s.end)
            } else {
                clusters.append((s.start, s.end))
            }
        }
        return clusters.map { ActivityPeriod(activity: .sleep, start: $0.start, end: $0.end) }
    }

    /// Detect Sleep/Active periods from a gravity-vector timeline.
    public static func detectFromGravity(_ history: [GravitySample]) -> [ActivityPeriod] {
        guard history.count >= 2 else { return [] }
        // Magnitude of change between consecutive gravity vectors (first = 0).
        // Missing gravity -> treat as max movement (active).
        var deltas: [Float] = [0]
        deltas.reserveCapacity(history.count)
        for i in 1 ..< history.count {
            if let a = history[i - 1].gravity, let b = history[i].gravity {
                let d = a - b
                deltas.append((d.x * d.x + d.y * d.y + d.z * d.z).squareRoot())
            } else {
                deltas.append(.greatestFiniteMagnitude)
            }
        }
        return detect(times: history.map(\.time), deltas: deltas,
                      stillThreshold: gravityStillThreshold)
    }

    /// Detect Sleep/Active periods from RingConn's per-30 s motion counts (the
    /// 0x4c [10:15] channel; PROTOCOL.md §5.3). `movement` is the motion count
    /// directly — it already IS a movement magnitude, so it feeds the same core
    /// as the gravity deltas. Unworn/no-measurement samples should be passed as a
    /// large value (active) by the caller.
    ///
    /// The motion channel has a device-dependent IDLE FLOOR: a still Gen-2 ring reads ~`1`,
    /// but a still Gen-3 ring (FR05.008, "RingConn Gen3-C384") reads a constant ~`15–16` even
    /// in deep sleep (🟢, confirmed on an overnight Gen-3 capture, 2026-06-23). An ABSOLUTE
    /// `motionStillThreshold` calibrated to Gen 2's `1` therefore classified EVERY Gen-3 epoch
    /// as movement → no sleep block detected → blank Sleep/HRV/Respiratory cards. So measure
    /// stillness RELATIVE to the night's OWN floor: subtract `motionBaseline` (a low percentile
    /// of the worn samples) so whatever the device idles at maps to ~0, then apply the same
    /// threshold. A constant-floor timeline (every existing test, an idle ring) maps to all-zero
    /// → still, exactly as before — so this is a no-op for Gen 2 while fixing Gen 3.
    public static func detectFromMotion(_ history: [MotionSample]) -> [ActivityPeriod] {
        guard history.count >= 2 else { return [] }
        // The rolling floor and `detect` both assume a time-ordered timeline; sort defensively so an
        // unsorted caller (e.g. the nap path feeds the concatenated 0x00+0x03 channels) is correct.
        let history = history.sorted { $0.time < $1.time }
        let relative = motionAboveLocalFloor(history)
        return detect(times: history.map(\.time), deltas: relative,
                      stillThreshold: motionStillThreshold,
                      maxGap: gravityMaxGap - motionGapSubSampleCorrection,
                      fenceMergesAtHoles: motionGapSubSampleCorrection > 0)
    }

    /// How far past an epoch's START its LAST motion sub-sample sits (#193).
    ///
    /// `BulkSleep.motionTimeline` expands each 150 s `0x4c` epoch into five samples at
    /// `start + k*30 s`, k = 0…4 (🟢 `BulkSleep.swift:347-352`). So the distance between the last
    /// sample of one epoch and the first of the next is `hole - 120 s`, where `hole` is the real
    /// distance between the two RECORDS. `detect`'s gap-break compares SAMPLE times, so without this
    /// correction it under-measures every data hole by exactly 120 s and bridges holes it should
    /// break on.
    ///
    /// 🟢 MEASURED, 2026-08-09 (AD/Gen2, diagnostics bundle 08-09@14-06). The ring sat in its
    /// charging case 22:19:38 → 22:35:12 — witnessed by 59 `0x10`/`0x87` descriptors reading the
    /// decoded charger byte `[2] == 0x04` (PROTOCOL.md §5.4 🟢), battery 58 % → 81 %, 3936 → 4385 mV,
    /// skin temp 23.8–25.1 °C, case byte docked. The resulting hole between records is
    /// 22:14:57 → 22:36:18 = **1281 s**, which `BulkSleep.contiguousFragments` (record-to-record)
    /// correctly splits on, but which `detect` saw as 1161 s — 39 s under `gravityMaxGap` — so it
    /// did NOT break, and `BulkSleep.mainSleep` returned a block opening at **22:10:27**: 25 min
    /// before the staged envelope and *spanning the charging session*, including the two `.idle`
    /// epochs at 22:12:27 and 22:14:57. With the correction the block opens at 22:36:18, matching
    /// the staged envelope.
    ///
    /// This also makes `contiguousFragments`' documented contract ("the threshold matches
    /// SleepDetection's gap-break so a fragment never contains a gap the detector would itself split
    /// on") TRUE — it was off by exactly this 120 s, in the direction that let the detector bridge a
    /// hole the fragmenter had already split.
    ///
    /// KILL SWITCH — this ONE constant gates the whole #193 pass: at `0` the gap budget is
    /// `gravityMaxGap` verbatim AND `detect` never flags a run `afterHole`, so `filterMerge` reverts
    /// to openwhoop's branch order. **0 = disabled = byte-identical to pre-#193**, verified across
    /// the 18-night corpus (staged output identical on 18/18 at BOTH settings; at 120 four nights'
    /// detection diagnostics move and none of their staged values do).
    ///
    /// The correction only ever SHORTENS the sample-space budget, so it can only ever break runs the
    /// old code bridged — it can never bridge a hole the old code broke on.
    public static let motionGapSubSampleCorrection: TimeInterval = 120

    /// Target span of the rolling idle-floor window for DETECTION (finding the in-bed block).
    /// Long enough that a brief movement burst never lifts its own local floor and that the block
    /// boundaries stay stable; drift between plateaus is handled by `maxSleepPause` bridging.
    static let motionFloorWindowSeconds: TimeInterval = 30 * 60
    /// Shorter floor window for per-epoch STAGING (awake-vs-asleep WITHIN the block). The block is
    /// already established, so here we want the floor to follow a posture-driven step QUICKLY —
    /// otherwise the ~15-min lag of the longer window reads each Gen-3 motion-floor step as a false
    /// awakening (validated against ground truth: a tester's night measured 55 min "awake" at the
    /// 30-min window vs ~20 min — matching the RingConn-app/Fitbit ~0 — at this shorter one).
    static let motionFloorWindowSecondsStaging: TimeInterval = 15 * 60
    /// Low percentile used as the "idle" estimate inside the window.
    static let motionFloorPercentile: Double = 0.10

    /// Movement magnitude measured ABOVE a LOCAL, rolling idle floor.
    ///
    /// The 0x4c motion channel idles at a device-dependent — and even time-varying — level: a
    /// still Gen-2 ring reads ~`1`, a still Gen-3 ring reads ~`15`, and a Gen-3 ring's idle reading
    /// DRIFTS across the night as sleeping posture changes (16→24→39 on the 2026-06-23 FR05.008
    /// capture). An absolute threshold can't serve all three, and a single per-night baseline still
    /// splits a drifting night into false "active" stretches. So at each sample we subtract a low
    /// percentile of the motion within a ~30-min window around it: a flat plateau at ANY level maps
    /// to ~0 (still), while a genuine burst — short relative to the window — rises above its local
    /// floor and stays active. A constant-floor timeline (Gen 2's flat `1`, every existing test, an
    /// idle ring) maps to all-zero exactly as the old absolute threshold did → no-op for Gen 2.
    static func motionAboveLocalFloor(_ history: [MotionSample]) -> [Float] {
        let mags = history.map(\.movement)
        let floor = rollingLowPercentile(mags, times: history.map(\.time),
                                         windowSeconds: motionFloorWindowSeconds,
                                         percentile: motionFloorPercentile)
        return zip(mags, floor).map { max(0, $0 - $1) }
    }

    /// Per-index low percentile over a centered time window. Unworn `.greatestFiniteMagnitude`
    /// sentinels are excluded from the percentile (they'd peg it high). A window with NO worn samples
    /// returns a `0` floor, so an unworn sentinel de-floors to itself (`max(0, GFM - 0)` = GFM →
    /// active) rather than collapsing to "still". O(n·w); n is one night of 30-s samples, so trivial.
    static func rollingLowPercentile(_ values: [Float], times: [Date],
                                     windowSeconds: TimeInterval, percentile: Double) -> [Float] {
        let n = values.count
        guard n > 0, times.count == n else { return values }
        let half = windowSeconds / 2
        var out = [Float](repeating: 0, count: n)
        // Window bounds advance monotonically with i (times are sorted), so this is ~O(n) amortized.
        var lo = 0, hi = 0
        for i in 0 ..< n {
            while lo < n && times[lo] < times[i].addingTimeInterval(-half) { lo += 1 }
            if hi < lo { hi = lo }
            while hi < n && times[hi] <= times[i].addingTimeInterval(half) { hi += 1 }
            let worn = values[lo ..< hi].filter { $0 < .greatestFiniteMagnitude }.sorted()
            out[i] = worn.isEmpty ? 0
                : worn[Int((Double(worn.count - 1) * percentile).rounded())]
        }
        return out
    }

    /// Sleep/Active detection (motion) with two post-filters that only ever REMOVE sleep, never add it:
    ///   • WEAR GATE (#41): a `.sleep` block whose median skin temperature reads off-wrist / on the
    ///     charger is reclassified `.active`, so a perfectly still ring on the nightstand can't
    ///     masquerade as a night. A block with no temperature coverage is left as detected — absence
    ///     of data is not evidence of being unworn.
    ///   • HR GATE: a still block whose median HR runs well above the night's resting floor (an
    ///     awake-but-still period — sitting out late, a long sedentary evening) is reclassified
    ///     `.active`. The ring is WORN here, so the wear gate can't catch it; HR is the discriminator.
    ///     A block the ring itself measured as sleep (dense `sleepVitalTimes`, `hrGateVitalsWindow`)
    ///     is exempt (#482).
    /// `temperatureSamples` / `heartRateSamples` may be unordered and sparse; only readings inside a
    /// block are considered, and an empty set makes that gate a no-op.
    public static func detectFromMotion(_ history: [MotionSample],
                                        temperatureSamples: [TemperatureSample],
                                        heartRateSamples: [HeartRateSample] = [],
                                        sleepVitalTimes: [Date] = [],
                                        wornMinC: Double = wornMinTemperatureC,
                                        awakeHRMargin: Int = awakeHRMarginBPM) -> [ActivityPeriod] {
        detectFromMotionReportingVetoes(history, temperatureSamples: temperatureSamples,
                                        heartRateSamples: heartRateSamples, sleepVitalTimes: sleepVitalTimes,
                                        wornMinC: wornMinC, awakeHRMargin: awakeHRMargin).periods
    }

    /// `detectFromMotion`, also returning every block the wear and HR gates judged (decision 120d's
    /// breadcrumb). The periods are exactly `detectFromMotion`'s.
    static func detectFromMotionReportingVetoes(_ history: [MotionSample],
                                                temperatureSamples: [TemperatureSample],
                                                heartRateSamples: [HeartRateSample] = [],
                                                sleepVitalTimes: [Date] = [],
                                                wornMinC: Double = wornMinTemperatureC,
                                                awakeHRMargin: Int = awakeHRMarginBPM)
        -> (periods: [ActivityPeriod], vetoes: [SleepVeto]) {
        let base = detectFromMotion(history)
        let vitals = sleepVitalTimes.sorted()
        let wear = wearGate(base, temperatureSamples, wornMinC: wornMinC, sleepVitalTimes: vitals)
        let hr = heartRateGate(wear.periods, heartRateSamples, marginBPM: awakeHRMargin, sleepVitalTimes: vitals)
        let periods = sleepVitalsRescue(hr.periods, heartRateSamples, sleepVitalTimes, marginBPM: awakeHRMargin)
        return (periods, wear.vetoes + hr.vetoes)
    }

    /// The night's resting-floor HR estimate: `sleepHRFloorPercentile` over the DISTINCT HR levels
    /// seen tonight (deduped so a long high-HR stretch can't drag the floor up by sheer count — see
    /// `heartRateGate`). A level at or below that distinct-level floor counts only if it is SUSTAINED
    /// (seen at least `hrFloorMinLevelRepeats` times), so a few stray low readings can't drag the
    /// floor down (#482, decision 120b); levels above it all count; and the result is never below the
    /// distinct-level floor (decision 120i(1)). `nil` when there aren't enough readings to judge.
    static func sleepHRFloor(_ hr: [HeartRateSample]) -> Int? {
        guard hr.count >= minHRSamplesForGate else { return nil }
        var counts: [Int: Int] = [:]
        for s in hr { counts[s.bpm, default: 0] += 1 }
        func p10(_ levels: [Int]) -> Int {
            levels[Int((Double(levels.count - 1) * sleepHRFloorPercentile).rounded())]
        }
        let distinct = counts.keys.sorted()
        guard !distinct.isEmpty else { return nil }
        let distinctFloor = p10(distinct)
        let kept = distinct.filter { $0 > distinctFloor || counts[$0, default: 0] >= hrFloorMinLevelRepeats }
        let sustainedFloor = kept.isEmpty ? distinctFloor : p10(kept)
        return max(distinctFloor, sustainedFloor)
    }

    /// Whether the ring measured `[start, end]` as sleep (#482, decision 120a): at least
    /// `hrGateVitalsCoverage` of the span's consecutive `hrGateVitalsWindow`-long windows hold at
    /// least `hrGateVitalsMinPerWindow` of `sleepVitalTimes` each. A span shorter than one window is
    /// judged as one window; the last window runs to `end`. No sleep-vitals times → `false`.
    static func sleepVitalsAreDense(from start: Date, to end: Date, _ sleepVitalTimes: [Date]) -> Bool {
        guard !sleepVitalTimes.isEmpty, end > start else { return false }
        let windows = max(1, Int(end.timeIntervalSince(start) / hrGateVitalsWindow))
        var dense = 0
        for k in 0 ..< windows {
            let lo = start.addingTimeInterval(Double(k) * hrGateVitalsWindow)
            let last = k == windows - 1
            let hi = last ? end : lo.addingTimeInterval(hrGateVitalsWindow)
            let count = sleepVitalTimes.filter { $0 >= lo && (last ? $0 <= hi : $0 < hi) }.count
            if count >= hrGateVitalsMinPerWindow { dense += 1 }
        }
        return Double(dense) >= hrGateVitalsCoverage * Double(windows)
    }

    /// Reclassify a `.sleep` block whose median skin temperature reads unworn (< `wornMinC`) as
    /// `.active` (#41). A block with no temperature coverage is left as detected. Every flip is
    /// reported (decision 120d); the wear gate has no exemption, so none is kept.
    private static func wearGate(_ periods: [ActivityPeriod], _ temperatureSamples: [TemperatureSample],
                                 wornMinC: Double, sleepVitalTimes: [Date])
        -> (periods: [ActivityPeriod], vetoes: [SleepVeto]) {
        guard !temperatureSamples.isEmpty else { return (periods, []) }
        var vetoes: [SleepVeto] = []
        let out = periods.map { p in
            guard p.activity == .sleep else { return p }
            let inside = temperatureSamples
                .filter { $0.time >= p.start && $0.time <= p.end }
                .map(\.celsius)
                .sorted()
            guard !inside.isEmpty else { return p }   // no coverage → trust the motion verdict
            let median = inside[inside.count / 2]
            guard median < wornMinC else { return p }
            vetoes.append(SleepVeto(gate: .wear, start: p.start, end: p.end,
                                    vitals: sleepVitalTimes.filter { $0 >= p.start && $0 <= p.end }.count,
                                    kept: false))
            return ActivityPeriod(activity: .active, start: p.start, end: p.end)
        }
        return (out, vetoes)
    }

    /// Reclassify an awake-but-still `.sleep` block (median HR ≫ the night's resting floor) as
    /// `.active`. The floor is `sleepHRFloorPercentile` of ALL worn HR in the timeline (byte[4] from
    /// every 0x4c epoch, 🟢). A block with fewer than `minHRSamplesForGate` readings inside it is
    /// left as detected — too little HR to judge — mirroring the wear gate's "absence ≠ awake". No
    /// HR at all → no-op (motion-only result unchanged), so this never regresses a night the ring
    /// reported with sparse/zero HR. A block over which the ring kept its sleep-vitals cadence
    /// (`sleepVitalsAreDense`) is left as detected and reported as kept (#482, decision 120a); with
    /// no `sleepVitalTimes` the exemption never applies (the floor, `sleepHRFloor`, is the same for all).
    private static func heartRateGate(_ periods: [ActivityPeriod], _ hr: [HeartRateSample],
                                      marginBPM: Int, sleepVitalTimes: [Date])
        -> (periods: [ActivityPeriod], vetoes: [SleepVeto]) {
        // Resting-floor estimate over the DISTINCT HR levels seen tonight, NOT the raw samples: a long
        // awake-still stretch contributes many high readings that would drag a count-weighted percentile
        // up and so hide itself. Deduping to levels gives the night's few low readings equal weight, so
        // the floor tracks the body's lowest sustained level even when highs dominate by count. (On the
        // 2026-06-23 night this yields ~74 bpm vs ~102 for a raw p10 — the difference between catching
        // the 108 bpm evening block and missing it.) Block medians below stay count-weighted: "typical
        // HR in this block" is the right question there, "lowest level reached tonight" the right one here.
        guard let floor = sleepHRFloor(hr) else { return (periods, []) }
        let threshold = floor + marginBPM
        var vetoes: [SleepVeto] = []
        let out = periods.map { p in
            guard p.activity == .sleep else { return p }
            let inside = hr.filter { $0.time >= p.start && $0.time <= p.end }.map(\.bpm).sorted()
            guard inside.count >= minHRSamplesForGate else { return p }
            let median = inside[inside.count / 2]
            guard median > threshold else { return p }
            let kept = sleepVitalsAreDense(from: p.start, to: p.end, sleepVitalTimes)
            vetoes.append(SleepVeto(gate: .hr, start: p.start, end: p.end,
                                    vitals: sleepVitalTimes.filter { $0 >= p.start && $0 <= p.end }.count,
                                    kept: kept))
            return kept ? p : ActivityPeriod(activity: .active, start: p.start, end: p.end)
        }
        return (out, vetoes)
    }

    /// Extend the detected night's TAIL forward through a moving-but-asleep morning (see `rescueWindow`
    /// doc). Grows the main sleep block's end epoch-by-epoch across the `.active` period that abuts it,
    /// for as long as the trailing `rescueWindow` still looks like sleep-vitals sleep — HR at/near the
    /// night's resting floor AND the ring still emitting ≥ `rescueMinHRVInWindow` sleep-vitals epochs —
    /// then stops at the first sustained wake. One-directional and HR-gated: it only ever converts
    /// `.active`→`.sleep` starting from where motion already found the night, so it can neither seed a
    /// spurious block nor rescue a genuine elevated-HR wake. No HR or no sleep-vitals coverage → no-op.
    private static func sleepVitalsRescue(_ periods: [ActivityPeriod], _ hr: [HeartRateSample],
                                          _ sleepVitalTimes: [Date], marginBPM: Int) -> [ActivityPeriod] {
        guard !sleepVitalTimes.isEmpty, let floor = sleepHRFloor(hr),
              let block = mainSleepBlock(periods) else { return periods }
        let threshold = floor + marginBPM
        let hrv = sleepVitalTimes.sorted()

        // The active period that begins (within one epoch step) at the main block's end — the morning
        // stretch right after detected sleep. Nothing else is eligible: not the pre-onset evening, not a
        // disconnected daytime block.
        let step = rescueEpochStep
        guard let tail = periods.first(where: {
            $0.activity == .active && $0.end > block.end
                && abs($0.start.timeIntervalSince(block.end)) <= step * 2
        }) else { return periods }

        // Walk the tail one epoch at a time; keep extending while the trailing window is sleep-like.
        func windowIsSleeplike(endingAt t: Date) -> Bool {
            let lo = t.addingTimeInterval(-rescueWindow)
            let hrInWin = hr.filter { $0.time > lo && $0.time <= t }.map(\.bpm).sorted()
            guard hrInWin.count >= minHRSamplesForGate else { return false }
            let median = hrInWin[hrInWin.count / 2]
            let hrvInWin = hrv.filter { $0 > lo && $0 <= t }.count
            return median <= threshold && hrvInWin >= rescueMinHRVInWindow
        }
        var wakeEnd = block.end
        var t = block.end.addingTimeInterval(step)
        while t <= tail.end {
            if windowIsSleeplike(endingAt: t) { wakeEnd = t; t = t.addingTimeInterval(step) }
            else { break }
        }
        guard wakeEnd > block.end else { return periods }

        // Rewrite the tail: [tail.start, wakeEnd] becomes sleep; any remainder stays active.
        var out: [ActivityPeriod] = []
        for p in periods {
            if p == tail {
                out.append(ActivityPeriod(activity: .sleep, start: p.start, end: wakeEnd))
                if p.end > wakeEnd {
                    out.append(ActivityPeriod(activity: .active, start: wakeEnd, end: p.end))
                }
            } else {
                out.append(p)
            }
        }
        return out
    }

    /// Shared core: classify a stillness-magnitude timeline into Sleep/Active runs.
    /// `deltas[i]` < `stillThreshold` => still at sample i. Faithful to activity.rs.
    /// `maxGap` is the SAMPLE-space budget for a data hole. The gravity front-end's samples are 1:1
    /// with readings so it passes `gravityMaxGap` verbatim; the motion front-end's samples are a 5×
    /// sub-sample expansion of a 150 s epoch and so passes a budget reduced by
    /// `motionGapSubSampleCorrection` (see there).
    /// `fenceMergesAtHoles` marks each run that begins on the far side of a data hole so
    /// `filterMerge` refuses to carry a boundary across it (#193). Off for the gravity front-end,
    /// whose merge semantics are openwhoop's and are not in scope here.
    private static func detect(times: [Date], deltas: [Float],
                               stillThreshold: Float,
                               maxGap: TimeInterval = gravityMaxGap,
                               fenceMergesAtHoles: Bool = false) -> [ActivityPeriod] {
        guard times.count == deltas.count, times.count >= 2 else { return [] }

        // Median sample interval (seconds), bounded like openwhoop.
        var diffs: [Int] = []
        for i in 1 ..< times.count {
            let d = Int(times[i].timeIntervalSince(times[i - 1]))
            if d > 0 && d < 300 { diffs.append(d) }
        }
        diffs.sort()
        let avgIntervalSecs = max(1, diffs.isEmpty ? 60 : diffs[diffs.count / 2])
        let windowSize = max((gravityWindowMinutes * 60) / avgIntervalSecs, 3)

        // Rolling stillness classification (centered window).
        let n = deltas.count
        var isSleep = [Bool](repeating: false, count: n)
        let half = windowSize / 2
        for i in 0 ..< n {
            let start = i >= half ? i - half : 0
            let end = min(i + half + 1, n)
            let window = deltas[start ..< end]
            let still = window.filter { $0 < stillThreshold }.count
            isSleep[i] = Float(still) / Float(window.count) >= gravityStillFraction
        }

        // Segment into runs; break on class change or a data gap > maxGap. A run broken by a GAP is
        // followed by a run that starts on the far side of unobserved time — flagged so `filterMerge`
        // can refuse to carry a boundary across it (#193).
        var temps: [Temp] = []
        var runStart = 0
        var runFollowsHole = false
        for i in 1 ... n {
            let endOfData = (i == n)
            let classChange = !endOfData && isSleep[i] != isSleep[runStart]
            let gapBreak = !endOfData &&
                times[i].timeIntervalSince(times[i - 1]) > maxGap
            if endOfData || classChange || gapBreak {
                temps.append(Temp(activity: isSleep[runStart] ? .sleep : .active,
                                  start: times[runStart], end: times[i - 1],
                                  afterHole: runFollowsHole))
                if !endOfData { runStart = i; runFollowsHole = fenceMergesAtHoles && gapBreak }
            }
        }

        return filterMerge(temps).map {
            ActivityPeriod(activity: $0.activity, start: $0.start, end: $0.end)
        }
    }

    /// Merge sub-`activityChangeThreshold` segments into neighbors (openwhoop logic), with one
    /// added rule: **no merge may carry a boundary across a data hole** (#193).
    ///
    /// openwhoop's timeline has no holes — it is a continuous accelerometer stream — so its merge
    /// is free to hand a short run's START to the run after it. On a RingConn `0x4c` archive that is
    /// not safe: `detect` breaks a run at a hole precisely BECAUSE nothing was recorded there, and
    /// the forward merge then hands the start straight back across it, re-manufacturing the bridge.
    ///
    /// 🟢 MEASURED on 2026-08-09 (AD/Gen2). The ring was in its charging case 22:19:38 → 22:35:12
    /// (59 descriptors with the decoded charger byte `[2] == 0x04`, battery 58 → 81 %, skin temp
    /// 23.8–25.1 °C), leaving a 1281 s hole 22:14:57 → 22:36:18. With `motionGapSubSampleCorrection`
    /// the detector now breaks there, but the 6.5-minute still stub before the hole (22:10:27 →
    /// 22:16:57, two of whose epochs are `.idle`) was under 15 min, so the forward merge donated its
    /// start to the run on the far side and `BulkSleep.mainSleep` still opened the night at
    /// **22:10:27** — 26 min before the ring was back on a wrist. Refusing the across-hole merge
    /// folds that stub into the preceding ACTIVE run instead and the block opens at 22:36:18.
    ///
    /// A short run fenced by holes on BOTH sides has nothing it may legally merge into and is
    /// dropped — the same outcome the original already produced for a lone short run with no
    /// neighbours.
    ///
    /// BYTE-IDENTICAL WHEN NO HOLE EXISTS: `afterHole` is false on every run of a gap-free timeline
    /// (every existing test, every contiguous fragment), so both guards vanish and the branch order
    /// below is openwhoop's, unchanged.
    private static func filterMerge(_ input: [Temp]) -> [Temp] {
        guard !input.isEmpty else { return [] }
        var activities = input
        var merged: [Temp] = []
        var i = 0
        while i < activities.count {
            let current = activities[i]
            if current.end.timeIntervalSince(current.start) < activityChangeThreshold {
                let nextExists = i + 1 < activities.count
                // A hole sits between `current` and its NEXT run / between `current` and its PREVIOUS
                // run respectively. Either one fences the corresponding merge.
                let acrossNextHole = nextExists && activities[i + 1].afterHole
                let acrossPrevHole = current.afterHole
                if i > 0, nextExists, !acrossNextHole, !acrossPrevHole,
                   activities[i - 1].activity == activities[i + 1].activity, !merged.isEmpty {
                    let prev = merged.removeLast()
                    merged.append(Temp(activity: prev.activity, start: prev.start,
                                       end: activities[i + 1].end, afterHole: prev.afterHole))
                    i += 1 // skip the next; it's merged
                } else if nextExists, !acrossNextHole {
                    // The rewritten run now STARTS where `current` did, so it inherits `current`'s
                    // hole flag. Keeping the old flag loses the fence one step later: a subsequent
                    // prev+next merge would then weld `merged.last` (pre-hole) to it. 🟢 measured —
                    // that leak produced a single 0→5301 s period across a 1281 s hole.
                    activities[i + 1] = Temp(activity: activities[i + 1].activity,
                                             start: current.start, end: activities[i + 1].end,
                                             afterHole: current.afterHole || activities[i + 1].afterHole)
                } else if !merged.isEmpty, !acrossPrevHole {
                    let prev = merged.removeLast()
                    merged.append(Temp(activity: prev.activity, start: prev.start, end: current.end,
                                       afterHole: prev.afterHole))
                }
            } else {
                merged.append(current)
            }
            i += 1
        }
        return merged
    }
}
