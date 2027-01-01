import Foundation
import CoreBluetooth
import Observation
import OpenCircuitKit
import os
import UIKit
import UserNotifications

/// Unified-logging channel for the BLE/sync path. Stream live from a connected device with:
///   log stream --device --predicate 'subsystem == "com.standardsoftwaresolutions.opencircuit"'
/// (Logger reaches the unified log; plain `print` on iOS does not.)
let ringLog = Logger(subsystem: "com.standardsoftwaresolutions.opencircuit", category: "ring")

// An active link to a connected ring: discovers the notify/write characteristics
// by UUID, enables notifications, sends commands, and decodes responses through
// OpenCircuitKit's confirmed codec. Spec-supported behavior implemented:
//   • live-HR poll (0x95 → 0x15, LiveHR.decode 🟡)
//   • history sync: drain 0x4c activity/sleep pages → BulkSleep → HR/HRV/SpO2
//     samples (PROTOCOL.md §5.3, 🟢 fields). 0x47 PPG pages are ACKed immediately and archived
//     best-effort. The legacy decode is diagnostic-only and never feeds HealthKit (PROTOCOL.md §5.2).
//   • Layer-A epoch page routing (0x47/0x4c/0x50) also feeds EpochSyncSession in
//     parallel, gated behind `epochDecodingEnabled` (intentionally false — 0x47 is
//     diagnostic-only, so no epoch stream is routed into samples; see PPGTrend.swift).

@Observable
@MainActor
final class RingSession: NSObject {
    private let observability = ObservabilityStore()

    enum LiveMode { case hr, spo2 }

    private(set) var liveHR: Int?
    private(set) var liveSpO2: Int?       // 🟡 from long 0x15 frame byte[14]
    /// Wall-clock when `liveHR` / `liveSpO2` were last actually LOCKED (a fresh decoded reading) —
    /// NOT when the last frame arrived. The idle keepalive bumps `lastFrameAt` to ≈now on every
    /// descriptor frame, so stamping a persisted reading with `lastFrameAt` re-dated a lingering
    /// (stale) HR/SpO₂ to ~now. Stamp with the true capture time instead (see `stopLiveMonitoring`).
    ///
    /// Exposed `private(set)` so a workout poll can tell a genuinely fresh in-motion lock from a
    /// held latch — `liveHR` is never cleared while monitoring, so without the capture time a
    /// consumer re-records the last still value forever (the "stuck at 98" workout bug). (#45)
    private(set) var liveHRAt: Date?
    private var liveSpO2At: Date?
    /// Recent live-HR samples (oldest→newest, capped). Lets the UI show whether the
    /// reading is converging vs. stuck — these sensors report a windowed average that
    /// climbs over ~20–60 s of stillness, so a single number is misleading.
    private(set) var liveHRTrend: [Int] = []
    /// Raw byte[2] of the most recent SHORT HR frame while still below the lock
    /// threshold (sensor warming up / poor contact). Lets the UI prove frames are
    /// arriving and climbing, vs. no HR frames at all.
    private(set) var liveHRWarmup: Int?
    private(set) var steps: Int?          // ring onboard step count (0x10/0x87 [4:6], §5.4)
    private(set) var liveTemperature: Double?   // live skin temp °C for UI (0x10/0x87 [6:8]/[8:10], §5.4)
    private(set) var batteryPercent: Int?       // ring battery % (0x10/0x87 [1], §5.4 🟢)
    private(set) var liveMode: LiveMode = .hr
    /// Wall-clock time of the most recent frame actually received from the ring (#36). Lets the
    /// UI detect a silently-dropped link (values stop updating before CoreBluetooth fires
    /// `didDisconnect`) and stamps the persisted last live reading with when it was REALLY
    /// measured — not `Date()`, which would push a minutes-old reading into HealthKit "now".
    private(set) var lastFrameAt: Date?
    /// `lastFrameAt`'s resolution (see the notification handler).
    private static let frameStampResolution: TimeInterval = 1
    /// When `ReminderDefaults.lastRingDataAt` was last written from a data frame.
    @ObservationIgnored private var lastRingDataPersistedAt: Date?
    private(set) var monitoring = false
    /// True while a WORKOUT owns the live-HR link. Set via `beginWorkoutHR()`. Suppresses the
    /// periodic auto-measure (see `idleForAutoMeasure`) so a concurrent measure can't call
    /// `stopLiveMonitoring()` on the workout's cycle mid-session — the silent "records zero HR for
    /// the rest of the workout" contention bug. The workout always runs its OWN fresh cycle.
    private(set) var workoutHolding = false
    /// When the current live-monitoring cycle began (set in `startLiveMonitoring`). Lets the
    /// stop-time persist keep ONLY readings actually measured during this cycle, so a value
    /// lingering from an earlier cycle isn't re-persisted (and re-dated) at stop.
    private var monitoringStartedAt: Date?
    /// How many live monitoring cycles this session has started: lets "live heart rate on open" tell its own
    /// stream from one the person started right after stopping it (decision 81g, N2).
    private(set) var liveMonitoringStarts = 0
    /// True during the open→drain phase before the live stream starts. The ring won't
    /// emit live frames until its history backlog is fully drained, so we surface this
    /// so the UI shows "preparing" instead of a dead reading.
    private(set) var livePreparing = false
    private(set) var lastFrame: String?
    private(set) var decodedEpochRecords = 0
    private(set) var storedMetricSamples = 0
    /// Diagnostic-only decode of the most recent `0x47` PPG/optical-trend page
    /// (PROTOCOL.md §5.2). Bit-width (10-bit BE) and cadence (900s) are settled offline, but
    /// channel identity and absolute units are NOT — so this is surfaced for inspection (e.g.
    /// the Debug card) only, never written to HealthKit or fed into any analytic.
    private(set) var lastPPGTrendSummary: String?
    /// Decode-sanity anomalies from the most recent drain (firmware-drift risk, #firmware-pin) —
    /// PATTERNS across a whole drain that a single-field clamp can't see, distinct from "this
    /// sync got little/no data" (sparse/contended syncs are expected and silent). Computed in
    /// `commitDrainedRecords()`; surfaced via `ObservabilityStore`/`ActivityLogView`.
    private(set) var lastSyncAnomalies: Set<DecodeAnomaly> = []
    private(set) var ready = false
    /// True once the notify subscription is CONFIRMED (`didUpdateNotificationStateFor` success) —
    /// distinct from `ready`, which only means the notify/write characteristics were DISCOVERED.
    /// An unsubscribed notify char silently drops every inbound frame.
    private(set) var notifySubscribed = false
    /// True when the link is up + subscribed but the ring delivers only `0x81` status replies and
    /// NO data frames (`0x10`/`0x82`/`0x15`/`0x47`/`0x4c`/`0x11`) — it accepts writes but answers
    /// nothing, so Measure/Sync would just time out. Cleared the instant a data frame arrives.
    /// This is NOT an "un-activated ring" signature: #106 confirmed a ring that had never been
    /// signed into the official app streams on our SM3 auth alone, and the same tester saw this
    /// flag set transiently and clear itself. We INFER a silent link (don't claim to KNOW why),
    /// per the `reconnectStalled` precedent.
    private(set) var notStreaming = false
    /// True when the ring is silent but has an activity session of its own open (§5.5.1: it sends
    /// less until that ends), after the probe went unanswered. A neutral state, NOT `notStreaming`:
    /// it blocks nothing and shows an info line instead of the warning (#442, decision 111b).
    private(set) var ringActivityQuiet = false
    /// Whether any non-`0x81` (data/activity) frame has arrived since connect. Drives `notStreaming`
    /// — the cold status reads always elicit `0x81`, so "frames arrived" alone can't tell us the
    /// data path is alive; a DATA frame can.
    private var gotDataFrame = false
    /// The first-frame watch (#442, decisions 111a-111g). One per session, so its one `0xD0` probe and
    /// its breadcrumbs are per connection: a reconnect is a fresh session.
    @ObservationIgnored private lazy var streamWatchdog = makeStreamWatchdog()
    /// Wall-clock of the last `0x11` heartbeat (optional liveness signal).
    private(set) var lastHeartbeatAt: Date?
    /// True while the periodic auto-measure (not a user tap) is driving a live read, so the
    /// UI can show a subtle "auto-updating" cue instead of reading as a user measurement.
    private(set) var autoMeasuring = false

    // MARK: Wear gate / not-worn proxy (#56, #41)
    //
    // `appearsNotWorn` is the temperature/no-lock PROXY for off-wrist (still 🟡 — no confirmed
    // skin-contact byte): periodic auto-measures that never lock (🟢) plus, when available, a cold
    // raw skin-temp reading (🟡, AutoMeasureGate). For the CHARGER case specifically the decoded
    // `charging` byte (#61, `[2]==0x04` 🟢) is now the definitive signal and is consulted directly
    // by `skipAutoMeasureProbe`. This gates only the AUTOMATIC HR/SpO₂ refresh (which on the
    // charger just times out and drains battery, #56) and a small UI hint; manual Measure / Sync
    // are never blocked by it. Reset per connection (a new RingSession each connect).
    private(set) var appearsNotWorn = false
    /// Consecutive periodic auto-measure cycles that never locked a reading — the 🟢 not-worn
    /// signal. Reset to 0 on a lock (or cleared by a warm skin-temp reading).
    private var consecutiveAutoMeasureNoLock = 0
    /// Most recent RAW skin temp (°C) from the 0x10/0x87 descriptor, updated on EVERY temp frame
    /// regardless of the night-window / worn persistence gates below — the 🟡 wear proxy. nil
    /// until the first valid reading.
    private var lastRawSkinTempC: Double?
    /// In-memory log of the night's RAW skin-temp readings (worn AND cold), independent of the
    /// worn-only persistence gate — the ONLY source of the cold readings the sleep wear-gate
    /// (#41) needs to reclassify a charging block out of sleep (the store keeps worn temps only).
    /// Bounded rolling buffer; consumed by `wearTemperatureSamples()`.
    private var nightTemperatureLog: [TemperatureSample] = []
    private static let nightTemperatureLogCap = 2000
    /// Cap on the not-worn auto-measure backoff: a ring left on the charger is re-probed at most
    /// this rarely, but never abandoned — a lock (or warm temp) resumes the base cadence (#56).
    private static let autoMeasureMaxBackoff: TimeInterval = 2 * 3600
    /// Cheap re-check cadence while SKIPPING the probe on a confirmed-cold (not-worn) ring: short,
    /// since it costs no live-enter, so re-wear (temp warming) resumes measurement promptly (#56).
    private static let autoMeasureColdRecheck: TimeInterval = 180

    // MARK: User measure UX (#55)

    /// True while the user has manually tapped "Measure" for a live HR or SpO₂ reading
    /// (as opposed to the periodic `autoMeasuring`). Lets the poll loop enforce a per-mode
    /// timeout and the UI distinguish Preparing → Measuring → failure states.
    private(set) var userMeasuring = false
    /// Set when a user-initiated measure times out without locking a reading. Cleared the
    /// next time the user taps Measure so a retry dismisses the error naturally. Not cleared
    /// on stop or disconnect — the banner persists until the user acts on it.
    private(set) var userMeasureFailed = false
    /// Actionable guidance copy surfaced when `userMeasureFailed` is true.
    private(set) var userMeasureFailedMessage: String? = nil
    /// Absolute deadline for the in-flight user measure's poll loop, or nil on the auto path
    /// (which is bounded by `autoMeasureOnce`). Held on the session — NOT as a Task-local — so a
    /// re-tap (`rearmUserMeasure`) can EXTEND it; otherwise a late re-arm inherits the original
    /// budget and times out almost immediately (#65). Per-mode budget via `userMeasureBudget`.
    private var userMeasureDeadline: Date?

    // MARK: Battery freshness (#57)
    //
    // Battery % is updated ONLY on 0x10/0x87 descriptor frames (DeviceStatus.battery), which
    // are solicited by the keepalive every 60–300 s. Using the global `lastFrameAt` (refreshed
    // on every frame, including 2-s live-HR polls) would let the battery show as "live" for up
    // to 6 minutes (idleStaleAfter) even though the reading is tens of minutes old during a long
    // monitoring session. A dedicated per-read timestamp + a tighter 120 s window catches a
    // silently stale reading after roughly 2 night-keepalive intervals.

    /// Wall-clock of the most recent 0x10/0x87 frame that carried a valid battery % (#57).
    /// Separate from `lastFrameAt` (updated on every frame) — battery freshness is independent
    /// of live-HR polling.
    private(set) var batteryFetchedAt: Date?

    /// True when the last battery reading is old enough to display as stale — i.e. no
    /// 0x10/0x87 descriptor arrived recently (#57). Tighter than `liveReadingsStale`
    /// (idleStaleAfter 360 s), which covers all readings. Shows "as of Xm ago" in the
    /// connection-header battery after `batteryStaleAfter` seconds of silence.
    var batteryStale: Bool {
        guard batteryPercent != nil else { return false }   // nothing to call stale yet
        guard let at = batteryFetchedAt else { return false }
        return Date().timeIntervalSince(at) > Self.batteryStaleAfter
    }
    /// ~2× the tightest keepalive interval (night: 60 s). Battery shows "as of Nm ago" when
    /// no descriptor has arrived in this window. Daytime keepalive (180–300 s) means the battery
    /// will accurately report as stale between keepalive firings — that IS correct, the reading
    /// IS a few minutes old.
    private static let batteryStaleAfter: TimeInterval = 120

    // MARK: Charging state (#61 — DECODED) + inference fallback (#60)
    //
    // The charging byte IS on the wire (resolved 2026-06-19, PROTOCOL.md §5.4): descriptor
    // `[2] == 0x04` ⟺ on the charger 🟢, confirmed by a labelled A/B (battery 66→74 % over a
    // 6-min charge; 100 % of charging frames read 0x04, `[17]==0x46` as a second witness). So
    // `charging` is the real, per-frame, instant signal. The rising-battery `inferredCharging`
    // proxy (#60) is kept only as a FALLBACK for the reconnect-backoff window when no live frame
    // exists (session == nil) — it's persisted before teardown so the card can still hint.

    /// 🟢 Confirmed on-charger state from the most recent 0x10/0x87 descriptor (`DeviceStatus.isOnCharger`,
    /// `[2]==0x04`). Per-frame and instant — flips on charger contact before temp/battery move.
    /// Reset per connection. Prefer this over `inferredCharging` whenever connected.
    private(set) var charging = false

    /// 🟢 Ring battery voltage in mV from the descriptor `[14:16]` (`DeviceStatus.batteryVoltageMillivolts`,
    /// #89), or nil until a valid frame. ~4000 mV worn, climbs toward ~4400 mV on the charger.
    private(set) var batteryVoltageMV: Int?

    /// 🟢 Charging-case battery from the descriptor `[17]` (`DeviceStatus.caseBattery`, #89): case %
    /// + whether the case itself is charging. nil when the ring isn't docked in the case (0xff).
    private(set) var caseBattery: DeviceStatus.CaseBattery?

    /// Rolling battery % readings (oldest→newest, capped) for the charging-inference fallback (#60).
    private var batteryTrend: [Int] = []
    private static let batteryTrendCapacity = 4

    /// True when the last few battery readings are strictly rising — the pre-#61 fallback used
    /// only when no live frame is in hand (use `charging` while connected). Labelled "inferred".
    var inferredCharging: Bool { ChargingInference.inferred(from: batteryTrend) }

    /// UserDefaults key for the last-persisted charging inference (#60). Written before session
    /// teardown so ContentView can read it during the reconnect-backoff window (session == nil).
    private static let inferredChargingKey = "battery.inferredCharging"

    /// True when frames have stopped for long enough that the live readings (HR/SpO₂/battery/
    /// steps/temp) should read as STALE rather than current (#36). A silently-dropped link keeps
    /// its last values until CoreBluetooth eventually fires `didDisconnect`; this lets the UI
    /// show "Xm ago" instead of a minutes-old value masquerading as live. Thresholds are mode-
    /// aware: while monitoring, frames stream ~every 2 s, so a 30 s gap means the stream stalled;
    /// while idle the only frames are the slow keepalive descriptor (up to ~5 min apart in
    /// battery saver), so allow a much longer gap before crying stale.
    var liveReadingsStale: Bool {
        guard let at = lastFrameAt else { return false }   // no frame yet — nothing to call stale
        let gap = Date().timeIntervalSince(at)
        return gap > (monitoring ? Self.liveStaleAfter : Self.idleStaleAfter)
    }
    private nonisolated static let liveStaleAfter: TimeInterval = 30
    private static let idleStaleAfter: TimeInterval = 360

    private var monitorTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var autoMeasureTask: Task<Void, Never>?
    /// One-shot post-sync device-status refresh. The history drain (`0x4c`/`0x47`) does NOT
    /// guarantee an immediate `0x10`/`0x87` descriptor, so steps / battery / charger / case-state
    /// can stay stale until the next keepalive tick. This bounded follow-up fetch makes the
    /// non-overnight metrics refresh immediately after a sync instead of "eventually".
    private var postSyncStatusTask: Task<Void, Never>?
    /// A status refresh was requested while the link was busy. Fulfilled on the next idle window
    /// so steps/battery still recover even when a live read starts immediately after a sync.
    private var pendingDeviceStatusRefresh = false
    /// Runs `RingStreamWatchdogDriver` after the notify subscription is confirmed: if no DATA frame
    /// has arrived within `firstFrameTimeout`, probes once, then (still silent) flips `notStreaming`
    /// or, with the ring's own activity session open, `ringActivityQuiet`, and decides again when
    /// that session crosses its cap (it can then flip `notStreaming`). #54, #442.
    private var streamWatchdogTask: Task<Void, Never>?
    /// Re-applies the user's persisted automatic-workout preference once per authenticated
    /// connection. The ring-side setting is not queryable, so a remembered local `true` must not
    /// be treated as proof that firmware is still armed after a reboot/reconnect.
    private var automaticWorkoutReassertTask: Task<Void, Never>?
    private var automaticWorkoutDetectionAppliedThisConnection = false
    /// Per-connection latch for `clearStrandedSportModeIfNeeded` — a stranded ring is cleared once
    /// per link, never repeatedly, and never after a workout has claimed the connection.
    private var strandedSportClearedThisConnection = false
    private var strandedSportClearTask: Task<Void, Never>?
    /// Seconds after a confirmed subscription to wait for the ring's first DATA frame. The keepalive
    /// starts writing status/fetch immediately on `ready`, so a healthy ring answers well within
    /// this; only a ring that is off-wrist, held by another app, or otherwise silent passes it.
    private static let firstFrameTimeout: TimeInterval = RingStreamWatchdog.timeout

    /// Cached nightly sleep window — skin-temp capture is gated to this span (see the
    /// descriptor handler). Daytime readings are too noisy/unpredictable (activity,
    /// ambient swings, intermittent skin contact) to trend, so we only persist overnight.
    private var nightWindow: DateInterval?
    private var nightWindowRefreshedAt: Date?
    /// True when `nightWindow` came from an EXPLICIT user schedule (iOS Sleep / manual) rather than
    /// the learned/generous skin-temp window. The drain-suppression gate (`isInSleepWindow`) trusts
    /// an explicit schedule as-is but tightens the generous temp window (see `isInSleepWindow`).
    private var nightWindowIsExplicit = false
    /// `nightWindow` (skin-temp) ends at wake + `SleepWindow.habitualInterval`'s 1.5 h `wakeMargin`.
    /// The DRAIN gate trims that back off so overnight-quiet ends at the user's LEARNED wake, not
    /// 1.5 h later — otherwise the morning history sync never auto-fires (device log 07-11: still
    /// "inside sleep window" at 09:10 while the user was up and walking, so the night — sleep AND the
    /// OSA 0x48 — was never drained). Fully adaptive, no wall-clock cap: the gate tracks the user's
    /// real hours. If the learned wake itself reads late, that's an over-count in sleep STAGING (the
    /// source) to fix there, not to mask here with a fixed clock. See `isInSleepWindow`.
    /// (#280 added a wall-clock floor for automatic DRAINS, `drainClockQuiet`, and #292 extended it to
    /// every other automatic request that walks the history pointer (`pointerQuiet`'s per-emitter decisions): the
    /// learned hours are built from recorded nights, and one mis-staged night poisons them. This
    /// window and `isInSleepWindow` itself remain clock-free; its other readers (skin-temp capture,
    /// the sport-enter fetch) keep their behavior.)
    private static let drainWakeMarginTrim = SleepWindowGate.drainWakeMarginTrim   // 5400, matches habitualInterval wakeMargin
    /// Wake-ACCELERATOR latch for the drain gate: stamped with the time we saw a genuine MORNING walking
    /// bout (a real same-day step increment past this night's learned wake) so overnight-quiet can end at
    /// the user's actual wake instead of the fixed ceiling below. Nil until then; reset on any new night.
    /// WHY the gate needs changing at all: the learned wake is a MEDIAN; on a LIE-IN it lands mid-sleep,
    /// so ending quiet at the learned wake reopened auto-drains while the ring was still recording — the
    /// cursor≈now open then walked the ring's single resume pointer past the still-unwritten tail,
    /// truncating the night (🟢 2026-07-12: archive ended 05:55, real wake 09:06, 3h11m never drained).
    /// ⚠️ SCOPE: this latch only advances on a `0x10/0x87` descriptor, because the step field lives
    /// there. The path we KNOW produces one is a FOREGROUND/manual `Command.fetch` (setLiveMode /
    /// manual measure / a non-sleep-window status fetch), so the latch is the wake accelerator for the
    /// app-open / manual-sync morning (the common case: the user checks the app on waking) and the
    /// CEILING below is the fallback that ends quiet with no latch at all. We deliberately do NOT
    /// fetch in-window to feed it — an in-window `0x07` is the exact resume-pointer walker this whole
    /// gate exists to avoid.
    ///
    /// ⚠️ CORRECTION (2026-08-27). This note used to go further and assert that on a fully SUSPENDED
    /// overnight "NO step descriptor arrives and this latch stays nil", reasoning from the (now
    /// withdrawn) claim that `0xD0` statusQuery elicits no descriptor. 🟢 A 2026-08-26 tester night
    /// banked 378 in-window temperature readings, and skin temp rides the SAME `0x10/0x87` descriptor
    /// as the step field (`[6:10]` vs `[4:6]`) — so descriptors plainly DO reach us inside the window
    /// and the latch cannot be assumed unreachable there. 🔴 By what path is unresolved (see
    /// `evaluatePeriodicDrain`). This does not loosen the gate: the latch's own guard already requires
    /// the reading to land at or after `earliestWake` (`w.end - drainWakeMarginTrim`), so an in-window
    /// descriptor in the deep night still cannot open quiet — but do not reason from "the latch is
    /// impossible overnight" when auditing that.
    private var morningWakeConfirmedAt: Date?
    /// The window (start) the latch was resolved against, so a stale latch from a PRIOR night can't leak
    /// into a later night's gate (the read is also bounded by `confirmed >= w.start`).
    private var morningWakeConfirmedForNightStart: Date?
    /// Minimum same-day step increment in ONE descriptor that counts as "up and walking" (a real bout,
    /// not a stray/bathroom blip). A wake-signal floor, not a physical baseline; a normal morning clears
    /// it in seconds while a single post-midnight step can't latch the gate open mid-sleep.
    private static let morningWakeStepThreshold = 20
    /// Fail-safe ceiling: never hold overnight-quiet more than this past the learned wake, so a passive /
    /// disconnected / up-but-still morning still gets its one morning drain. This is the OPERATIVE opener
    /// on a suspended night (see the latch scope note above). Bounded so the worst case only DELAYS the
    /// drain to here — strictly later than the pre-fix gate (which opened AT the learned wake), so never
    /// worse than today. Not a detection threshold; a safety cap on how long quiet may hold.
    private static let maxQuietPastLearnedWake = SleepWindowGate.maxQuietPastLearnedWake   // 6 h
    /// The CLOCK floor (`OvernightQuiet`, #280 decision 60, #292 decision 102) and its lie-in walk:
    /// when a real walking bout (the same step-delta test as `morningWakeConfirmedAt`) was last seen
    /// between 07:00 and 11:00. Kept apart from `morningWakeConfirmedAt` on purpose: that latch never
    /// stamps under an explicit schedule, stamps once per night and only past the LEARNED wake (so on a
    /// poisoned learner a pre-dawn bathroom bout uses it up), and lives in this session only. The walk
    /// is clock-scoped, read only as "at or after 07:00 today", and persisted, so a reconnect (a new
    /// session) keeps it. `RingPointerQuiet` also answers `PointerWalkGate` for every automatic
    /// pointer walker and records the `sleep-window:` / `pointer-quiet:` breadcrumbs.
    @ObservationIgnored let pointerQuiet = RingPointerQuiet()

    private static let drainEmptyNoPagesCap = 12   // seconds: cut a zero-page, no-end-signal channel here instead of the drainTickCap backstop — safely above first-page latency

    /// Sleep-vitals samples (HR/HRV/SpO2) decoded from the last history sync,
    /// finalized when the ring reports end-of-history (0x50). Feed to HealthKitWriter.
    private(set) var historySamples: [QuantitySample] = []
    /// Potential workouts reconstructed from channel-0x02 `0x4d` store-and-forward records (#179).
    /// Surfacing/confirmation and durable persistence are deliberately separate from the decoder.
    private(set) var automaticWorkoutCandidates: [AutomaticWorkoutDetector.Candidate] = []
    private var historicalSportSamples: [HistoricalSportFrame.Sample] = []
    /// The ring's buffered 10-s sport records (`0x4d`), read by a running MANUAL workout to fill the
    /// HR it could not stream live while the phone was out of range (`WorkoutBufferedSportFill`).
    var bufferedSportSamples: [HistoricalSportFrame.Sample] { historicalSportSamples }
    /// Start of the manual workout currently recording, if any. While set, the ring's buffered
    /// records from that window are the workout's own data — never an "automatically detected"
    /// workout (tester report 2026-09-27: his pickleball session popped up as a detected walk).
    private var activeManualWorkoutStart: Date?
    /// User-controlled ring-side automatic recognition state. Persisted per ring because the command
    /// changes firmware state and survives a BLE reconnect; we cannot query it yet from a status frame.
    private(set) var automaticWorkoutDetectionEnabled = false
    private var automaticWorkoutDetectionKey: String {
        "workout.automaticDetection.enabled.v1.\(peripheral.identifier.uuidString)"
    }
    private var automaticWorkoutSamplesKey: String {
        "workout.automaticDetection.samples.v1.\(peripheral.identifier.uuidString)"
    }
    /// Cursor spans of candidates the user already saved or dismissed. Spans, not first cursors:
    /// the v1 head-cursor key resurrected a dismissed bout every time the 48 h retention prune (or
    /// out-of-order page arrival) moved its head — one stuck 19.7 h bout survived 4 dismissals and
    /// notified 10× (device-proven 2026-08-17). Overlap with a resolved span means "same bout".
    private var resolvedAutomaticWorkoutSpans: [CursorSpan] = []
    private var resolvedAutomaticWorkoutSpansKey: String {
        "workout.automaticDetection.resolved.v2.\(peripheral.identifier.uuidString)"
    }
    private var legacyResolvedAutomaticWorkoutCursorsKey: String {
        "workout.automaticDetection.resolved.v1.\(peripheral.identifier.uuidString)"
    }
    /// Spans whose one-time notification attempt was delivered or declined. Separate from
    /// resolution: an unreviewed workout stays in the inbox, but reconnects must not nag.
    private var notifiedAutomaticWorkoutSpans: [CursorSpan] = []
    private var pendingAutomaticWorkoutNotificationSpans: [CursorSpan] = []
    private var notifiedAutomaticWorkoutSpansKey: String {
        "workout.automaticDetection.notified.v2.\(peripheral.identifier.uuidString)"
    }
    private var legacyNotifiedAutomaticWorkoutCursorsKey: String {
        "workout.automaticDetection.notified.v1.\(peripheral.identifier.uuidString)"
    }
    /// The background read of the sport channel (`startWorkoutPassIfOwed`), what it saw, and its assertion.
    @ObservationIgnored private var workoutPassTask: Task<Void, Never>?
    @ObservationIgnored private var workoutPassTrace: HistoryChannelTrace?
    @ObservationIgnored private var workoutPassAssertion: UIBackgroundTaskIdentifier = .invalid
    /// What a stopped pass left the ring sending, until it ends.
    @ObservationIgnored private var straySportStream: StraySportStream?
    /// Pages received by the channel currently being drained. Unlike `bulkRecords.count`, this also
    /// advances for `0x47` optical pages and channel-0x02 `0x4d` sport pages.
    private var activeDrainPageCount = 0
    /// 0x4c pages this SESSION acked whose XOR trailer did not validate, so `BulkSleep.records`
    /// yielded nothing decodable. The ack advances the ring's single shared resume pointer, so each
    /// one is permanently unrecoverable history — and until now it left no trace at all: the 0x4d
    /// path logs `invalid page (acked, not decoded)`, the 0x4c path logged only `records=<unchanged>`,
    /// which is indistinguishable from a valid page that legitimately carried no records. Cumulative
    /// for the life of the session (NOT per drain) so a page corrupted between drains — during a
    /// `livePreparing` enter-drain or an unattributed page — is still reported by the next drain that
    /// finishes; per-drain deltas are recoverable by differencing successive `history-drain` events.
    private var corruptPage4CCount = 0
    /// COARSE sleep segments from the motion channel (inBed/asleepCore/awake, no HR onset
    /// trim). The fallback for HealthKit/store when no HR-staged block exists. Its non-emptiness
    /// also doubles as the wear gate (#41) — empty on a charging/off-wrist night.
    private(set) var sleepSegments: [SleepSegment] = []
    /// HR-aware Light/Deep/REM/Awake staging (the descent-onset trim lives here). The PREFERRED
    /// source for both the dashboard and Apple Health (#15); see `healthSleepSegments`.
    private(set) var stagedSegments: [SleepSegment] = []
    /// Raw sample coverage for the live chart. Never part of the staged segments sent to Health.
    private(set) var stagedEpochCoverage: SleepEpochCoverage?

    /// Which 150 s samples the archive holds across a staged night's window (#450). Judged on the whole
    /// drained ARCHIVE, not the night's own records: an epoch the night scoper left out (off-wrist,
    /// charging) was still received, so it is not a missing sample. nil = nothing staged.
    static func epochCoverage(of staged: [SleepSegment], archive: [BulkRecord]) -> SleepEpochCoverage? {
        guard let start = staged.map(\.start).min(), let end = staged.map(\.end).max(), end > start else {
            return nil
        }
        return SleepEpochCoverage(records: archive, in: start ..< end)
    }
    /// What the LAST attempt to store `stagedSegments` actually did (#204). nil until a drain has
    /// tried. Read by the Sleep card so the wearer is told when the night on screen is live staging
    /// that no stored row backs — the state in which it vanishes on relaunch and never reaches
    /// Apple Health. It is deliberately a REPORT of the store's own verdict, not a re-derivation:
    /// the card cannot tell "not written" from "not written YET" by looking at the query.
    private(set) var lastSleepPersistOutcome: SleepPersistOutcome?
    /// The segments to mirror to Apple Health and persist: the HR-aware `stagedSegments` when a
    /// real overnight block was staged, else the coarse `sleepSegments`. Returns empty when the
    /// coarse wear gate is empty (charging/off-wrist), so nothing is written for a non-worn night.
    /// The SINGLE definition of the staged-vs-coarse policy — the foreground flush and the
    /// background BGTask both read it, so they can never drift apart (they previously did: the
    /// BGTask wrote the un-trimmed coarse segments while the foreground wrote staged).
    var healthSleepSegments: [SleepSegment] {
        !stagedSegments.isEmpty && !sleepSegments.isEmpty ? stagedSegments : sleepSegments
    }
    /// True while a history sync is in progress.
    private(set) var syncing = false
    /// User-facing result of the last sync (e.g. "204 epochs"), or an error note.
    private(set) var syncStatus: String?
    /// Per-channel epochs drained by the last `syncHistory()` — e.g. "sleep 42 · all-day 8" — so the
    /// Debug card can show that channel `0x03` (all-day) actually returned data (#99 verification).
    private(set) var lastDrainSummary: String?
    private var drainCountsByLabel: [String: Int] = [:]
    /// What kicked the drain now in flight, when it was a BACKGROUND BLE-event wake (#119) —
    /// e.g. "0x11-wake". nil for foreground/keepalive/manual/BGTask drains. Read (and cleared)
    /// by `performHistoryDrain` to decide whether the drain must deliver its own results.
    private var pendingDrainTrigger: String?
    /// Decision 110c: the foreground boundary read's loop (`startActivityBoundaryReads`).
    @ObservationIgnored private var activityBoundaryTask: Task<Void, Never>?
    /// Decision 110h(a): the channel this drain last sent an open for, set where `drainChannel` writes
    /// it (not re-derived from the plan). The activity retry asks only after an all-day open.
    @ObservationIgnored private var drainLastOpenedChannel: UInt8?
    /// Background-task assertion held across a backgrounded drain (#119): 0x4c pages renew the
    /// BLE wake on their own, but the channel opens, the 3 s quiet tail, and finalize + Health
    /// flush have no BLE traffic — without this, iOS can suspend us mid-commit.
    private var drainAssertion: UIBackgroundTaskIdentifier = .invalid
    /// Held across `deliverBackgroundResults` (Health flush + alerts), separately from the drain's.
    private var deliverAssertion: UIBackgroundTaskIdentifier = .invalid
    private var drainTraces: [HistoryChannelTrace] = []
    /// Sleep-vitals records THIS drain pulled on a non-sleep channel — a night handed to the all-day
    /// channel (Gen 3 FR05.011, 2026-09-28). Feeds `HistoryCommitGate`'s grow-only restage.
    private var nightRecordsOnOtherChannels = 0
    /// This pass's channel traces, read-only. `performHistoryDrain` clears them at the head and
    /// `finalizeSync` flips `syncing` at the tail, so an observer watching `syncing` go false sees
    /// exactly this drain's traces (#188).
    var lastDrainTraces: [HistoryChannelTrace] { drainTraces }

    /// The two persisted facts `RecorderStall.verdict` needs for THIS ring — see
    /// `noteDrainForStallEvidence`. Exposed here rather than letting the UI rebuild an
    /// `EpochArchiveStore`, so the per-ring namespacing stays in one place and `peripheral` stays
    /// private.
    var recorderStallEvidence: (headAt: Date?, unmovedDrains: Int) {
        (epochArchiveStore.archiveHeadAt, epochArchiveStore.unmovedCompletedDrains)
    }
    /// Records the last drain ADOPTED from the unattributed buffer. Deliberately excluded from
    /// `HistoryChannelTrace.recordsAdded` (which must stay an honest measure of what a drain pulled
    /// off the wire), so the activity log reads it separately (#188). Distinct from the live
    /// `adoptedRecordCount` credit, which `commitDrainedRecords` CONSUMES — this one survives for
    /// reporting, since the log row is written after the commit.
    private(set) var lastAdoptedRecordCount = 0
    @ObservationIgnored private var activeDrainTrace: HistoryChannelTrace?
    private var historySyncTrigger = "foreground"

    /// One-shot resume hint (#reconnect): `RingScanner.teardownSession(capturingResumeHint:)` reads
    /// `interruptedDrainChannel` off the OLD session before tearing it down and — if the teardown was
    /// genuine session churn, and the hint still matches this ring and is inside its TTL — hands it to
    /// this replacement session. The next `performHistoryDrain` passes it to `HistoryDrainPlan.steps`,
    /// which moves that channel to the front of the plan ONLY in the plain foreground case, then
    /// clears this win or lose so it never becomes a standing reorder. `nil` on an ordinary reconnect
    /// that didn't interrupt anything, and on every teardown that wasn't churn.
    ///
    /// ⚠️ Do NOT apply this to a plan yourself. `HistoryDrainPlan.steps` owns the gate: the background
    /// all-day-first order (`39f3e43`) and the morning catch-up's sleep-first order are device-observed
    /// decisions, and applying the hint on top of either inverts them inside a ~30 s BGTask window.
    var resumeChannelHint: HistoryDrainPlan.Step?

    /// Discovery failed, so this session can never become `ready`; the scanner drops the link and retries.
    @ObservationIgnored var onLinkUnusable: (() -> Void)?
    /// The one retry of a failed notify subscription has been used.
    @ObservationIgnored private var subscribeRetried = false
    /// This connection answered a challenge without the ring's MAC, i.e. almost certainly wrongly.
    @ObservationIgnored private var answeredWithoutMAC = false
    /// What the handshake got as far as, for `recordSilentLink`.
    @ObservationIgnored private var challengesSeen = 0
    @ObservationIgnored private var authReplySeen = false
    @ObservationIgnored private var lastWriteError: String?
    var peripheralID: UUID { peripheral.identifier }

    /// A challenge lost before the subscription, or answered wrongly, was never asked for again, and an
    /// unauthenticated ring ignores the watchdog's `0xD0`: the link stayed silent until it dropped. If
    /// nothing has arrived halfway to that probe, ask for a fresh challenge. `status0` never walks the
    /// history pointer.
    private func reauthenticateIfSilent() async {
        try? await Task.sleep(for: .seconds(Self.firstFrameTimeout / 2))
        guard peripheral.delegate === self, notifySubscribed, !gotDataFrame,
              syncTask == nil, !monitoring, !livePreparing else { return }
        ringLog.notice("auth: still no data frame — asking for a fresh challenge")
        write(Command.status0)
    }

    /// This ring's firmware speaks the encrypted protocol (FR05.014, #458), which OpenCircuit can't read.
    private(set) var encryptedProtocol = false

    // FR05.014 (#458) post-auth SESSION state. The `81 01` AUTH-OK opens a ChaCha20 session:
    // linkKey = BLAKE2s((rand4 ⊕ MAC[5]) ‖ MAC); frames are `header4 ‖ ct`, nonce = linkKey[4:12] ‖ header4.
    @ObservationIgnored private var lastEncryptedChallenge: [UInt8]?
    @ObservationIgnored private var sessionCipher: RingSessionCipher?
    @ObservationIgnored private var txSessionCounter: UInt32 = 0
    @ObservationIgnored private var rxSessionCounter: UInt32 = 0

    /// A ring that never answered the legacy hello is asked the encrypted protocol's, only to tell the
    /// two silences apart. A ring that ever sent a legacy challenge never receives it.
    private func askForEncryptedProtocol() {
        guard challengesSeen == 0, !gotDataFrame else { return }
        write(Command.encryptedHello)
    }

    /// FR05.014 AUTH-OK → open the ChaCha20 session, then kick the normal streaming flow (#458).
    /// linkKey = BLAKE2s((rand4 ⊕ MAC[5]) ‖ MAC) (the full auth digest); from here `write()` and the
    /// RX path encrypt/decrypt transparently, so status0/fetch drive the ring like any other gen.
    private func openEncryptedSession() {
        guard let chal = self.lastEncryptedChallenge, chal.count >= 6, let mac = self.ringMAC else {
            ringLog.notice("FR05.014 session: missing challenge/MAC, cannot open")   // machine
            return
        }
        let rand4 = Array(chal[2..<6])   // challenge = 81 00 <rand4> 01 <xor>
        let cipher = RingSessionCipher(rand4: rand4, mac6: Array(mac.prefix(6)))
        self.sessionCipher = cipher
        self.txSessionCounter = 0
        self.rxSessionCounter = 0
        // The official app's FIRST encrypted frame (ctr0) is the sync OPEN — no status0/fetch before
        // it (#458, captured). Send exactly that; write() rewrites it to the FR05 open format and
        // seals it at ctr0. The ring replies on RX ctr0, then we pull pages.
        ringLog.notice("FR05.014 session open — sending OPEN as first frame (ctr0)")   // machine
        self.write(Command.syncUpToNow())
    }

    /// Where a silent link stopped, for the diagnostics export: no challenge (subscription), no or wrong
    /// MAC (auth), a refused write (bond), or all fine and still silent. Never the MAC itself.
    private func recordSilentLink() {
        let match = ringMAC.flatMap { RingAuth.macMatchesName($0, peripheral.name) }.map { "\($0)" } ?? "unknown"
        // i18n: machine (diagnostics line)
        let detail = "silent challenges=\(challengesSeen) authReply=\(authReplySeen) mac=\(ringMAC != nil) macMatchesName=\(match) writeError=\(lastWriteError ?? "none")"
        observability.recordMetricEvent(source: RingScanner.linkBreadcrumbSource, detail: detail)
        ringLog.notice("\(detail, privacy: .public)")
    }

    /// The channel actively mid-wait (open sent, no `0x82`/pages yet, or streaming but unfinished)
    /// right now — read by `RingScanner.teardownSession()` BEFORE it cancels `syncTask`, so this
    /// reflects the true in-flight channel rather than whatever `drainChannel`'s cancellation branch
    /// races to record. `nil` when no drain is running or the drain hasn't opened a channel yet.
    var interruptedDrainChannel: HistoryDrainPlan.Step? {
        guard syncTask != nil, let trace = activeDrainTrace else { return nil }
        return HistoryDrainPlan.Step(channel: trace.channel, label: trace.label)
    }

    // Drain-hot internal state below is `@ObservationIgnored`: no view reads it, and through the
    // observation registrar every per-page append went through its get/set pair, copying the array.
    @ObservationIgnored private var bulkRecords: [BulkRecord] = []
    private var bulkFinalized = false    // captured pages already committed (sleep/vitals) — stop-time safety net skips re-commit
    private var didRestageFromArchive = false   // once-per-session: surface retained-but-unstaged archive epochs (#119)
    private var dailyStepsTotal = 0      // cached display total for the last sample day (mirrors StoredDaily)
    private var syncTask: Task<Void, Never>?
    private var syncDone = false        // 0x50 end-of-history seen
    @ObservationIgnored private var syncQuietTicks = 0      // seconds since the last page arrived
    @ObservationIgnored private var drainSawPage = false    // a page advanced the live-enter drain since last check
    private var drainDone = false       // 0x50 end-of-history seen during live-enter drain

    // MARK: Unattributed history pages (#188) — "if we ACK it, we KEEP it"
    //
    // The `0x4c` handler ACKs every page unconditionally (that ack is what keeps the ring
    // streaming) but used to BANK a page only while `syncing || livePreparing`. Because
    // `Command.pageAck4C` advances the ring's single resume pointer, a page acked outside that
    // gate was consumed from the ring AND thrown away — silent, permanent loss.
    //
    // 🟢 MEASURED on two independent testers, both on 2026-08-04, on different hardware,
    // firmware and timezones:
    //   • Gen 2 / FR02.018 (ET): the ring streamed 208 contiguous records (00:15→08:53, 8.6 h) as
    //     35 pages between 08:56:16 and 08:57:02, remaining-counter 202→0 unbroken. 174 records
    //     were acked with no drain open and dropped; the night was reported as 1 h 25 m.
    //   • Gen 2 Air / FR04.009 (Paris): 189 records (08-03 22:38→08-04 06:28, 7.8 h) streamed at
    //     06:31:22; the app's first drain opened at 06:32:06.6 and banked 3. No summary at all.
    // Both captures show the same shape: a `0x82` sync-open ACK that produced NO evidence bundle,
    // then a ~10 s / 7-page `0x47` PPG preamble, then the history dump landing on a closed gate,
    // then the real drain attaching mid-stream (`firstOpcode == 0x4c`).
    //
    // Retention is therefore NOT conditional any more. Pages that arrive with no drain open land
    // here, are banked to the EpochArchive on a short quiet debounce (durability), and are ADOPTED
    // by the next drain so the sample path and the sleep commit see them too.
    /// The retention decision itself lives in `OpenCircuitKit.UnattributedPageBuffer` so the
    /// "if we ACK it, we KEEP it" invariant is unit-testable off-device.
    private var unattributedBuffer = UnattributedPageBuffer()
    private var unattributedFlushTask: Task<Void, Never>?
    /// Banked orphans not yet folded into a drain's `bulkRecords`.
    private var pendingAdoption: [BulkRecord] = []
    /// How many of the current `bulkRecords` came from `pendingAdoption` rather than this drain's
    /// own wire traffic. Keeps `HistoryChannelTrace.recordsAdded` an honest measure of what THIS
    /// attempt pulled, while still letting an adopted-only night commit.
    private var adoptedRecordCount = 0
    /// When the current orphan buffer started filling — bounds the total hold, not just the quiet gap.
    private var unattributedFirstRetainedAt: Date?
    /// Longest an acked-but-unbanked page may sit in volatile memory before a forced bank.
    private static let unattributedMaxHold: TimeInterval = 10
    /// Same leak bound the buffer uses, applied to the post-bank adoption queue.
    private static let unattributedRecordCap = UnattributedPageBuffer.defaultCap
    /// Quiet window after the last orphaned page before banking. Longer than the ring's ~1 s
    /// inter-page cadence so one burst banks once, short enough to survive an imminent teardown.
    private static let unattributedFlushQuiet: Duration = .seconds(3)

    // MARK: Backlog asks (decision 103)
    //
    // A bare `07 00 00` that `SleepBacklogDriver` sends while the ring trickles a lagging night out.
    // The frame handler counts what answers it; a pull (no drain open) banks through the orphan path
    // above and collects what it banked here.
    @ObservationIgnored private var backlogAskPages = 0
    @ObservationIgnored private var backlogAskSawEnd = false
    @ObservationIgnored private var backlogPulling = false
    @ObservationIgnored private var backlogPullBanked: [BulkRecord] = []
    /// The running drain is the workout-start prime (`performHistoryDrain(allDayOnly:)`).
    @ObservationIgnored private var drainIsAllDayOnly = false
    /// An ask that brought no page is over after this many seconds (or on a `0x50`).
    private static let backlogAskNoPageCap = 6
    /// Backstop for an ask whose answer keeps streaming; what arrives later counts for the next ask.
    private static let backlogAskCeiling = 45

    // MARK: In-drain page durability (#188 follow-up)
    //
    // The orphan buffer above closed the "acked with NO drain open" hole. The pages acked WITH a
    // drain open had no equivalent: they accumulate in the volatile `bulkRecords` and are durable
    // only once `commitDrainedRecords` runs. For a whole-night catch-up that is ~45 s of ACKED,
    // un-re-requestable data held in memory — see `OpenCircuitKit.DrainBankCadence` for the
    // measured 2026-08-07 loss (119 contiguous records, a clean `0x50`, nothing persisted).
    private var inDrainBankTask: Task<Void, Never>?
    /// When the oldest not-yet-banked in-drain page arrived. Bounds the TOTAL hold, not just the
    /// quiet gap — a continuous handoff re-arms the debounce on every page.
    private var inDrainFirstUnbankedAt: Date?
    /// Counters folded into THIS drain's `bulkRecords` from the banked-but-unpersisted ledger rather
    /// than pulled off the wire. Lets same-day consumers (`persistNaps`) and the user-facing sync
    /// status scope themselves to what the drain actually fetched. (#188 follow-up)
    private var rehydratedCounters: Set<UInt32> = []

    // ⚠️ TICKS, NOT SECONDS. `drainChannel`'s loop sleeps 1 s per tick, but the class is `@MainActor`
    // and the tester's own bundles measure the loop running 1.2–1.9× nominal (a deterministic 12-tick
    // cut took 15.4–24.9 s wall). So a tick is ≥1 s and these bound ITERATIONS; the wall-clock is
    // whatever the main actor grants. Reason in ticks, and never size a wall-clock budget off them.

    /// Nominal per-channel drain budget, in ticks. Unchanged from the fixed cap it replaced — it
    /// still governs a channel that has gone QUIET.
    private static let drainTickCap = 45

    /// Absolute ceiling for a channel that keeps STREAMING past `drainTickCap`. Bounds a
    /// never-quiet ring; it is not a budget for healthy data.
    ///
    /// 🟢 Basis (2026-08-07, Gen 2 Air): the whole-night catch-up delivered 20 pages / 119 records in
    /// 43 s of page flow, its `0x50` landing ~55 s after the open — i.e. it cleared the old FIXED
    /// 45-tick cap only on tick inflation, by about a second. A longer night simply loses: 10 h of
    /// 150 s epochs is ~240 records ≈ 88 s of handoff, which would have exited `.hardTimeout` →
    /// `.partial` → `allowsSleepCommit == false` → the night banked but never staged. At the measured
    /// ~2.2 s/page × 6 records, 180 ticks admits ~490 records (~20 h of epochs) — ~4× the measured
    /// handoff — while still bounding a pathological stream.
    ///
    /// ⚠️ WHOLE-DRAIN worst case: `performHistoryDrain` runs up to 3 channels in sequence, so a
    /// foreground sync can in principle hold `syncing` for 3 × this. Only a channel that keeps
    /// streaming can get there, and callers with their own latency budget must bound their WAIT
    /// rather than this loop — see `runGuardedHistoryDrain(maxWait:)`.
    private static let drainTickCeiling = 180

    // MARK: OSA dense-PPG burst (#91)
    /// Raw `0x48` frames collected during the current store-and-forward burst. `0x48` is a
    /// free-running stream (no per-frame ack) that the ring dumps unprompted during the morning
    /// sync AFTER the `0x50` end-of-history — so we collect regardless of the `syncing` flag
    /// (gating on it would drop a burst that lands once the drain loop has exited) and finalize via
    /// a debounce timer once frames stop arriving.
    @ObservationIgnored private var osaFrames: [[UInt8]] = []
    private var osaDebounceTask: Task<Void, Never>?
    private var osaDecoding = false      // a burst decode is in flight — serializes finalize
    private var osaHitCap = false        // logged-once guard for the frame cap
    /// Cap on RAW WIRE frames (pre-dedup). ⚠️ a night is NOT ~1900 frames — that's the *deduped*
    /// unique-counter count; the wire burst is retransmit-heavy: the real captures hold 7200 / 6014 /
    /// 13141 frames (the 13141 = one night + a re-dumped prior night). Dedup happens later in
    /// `OSAWaveform.channels`. So this is sized well above the observed max as a pure leak bound;
    /// undersizing it silently truncates the night and corrupts the min/ODI metrics (#91 review).
    private static let osaFrameCap = 20_000
    private static let osaBurstQuiet: Duration = .seconds(5)  // finalize this long after the last frame
    /// Latest decoded OSA SpO₂ night summary (nil until an assessment burst is drained). `averageSpO2`
    /// is validated (±1 %); `timeBelow90Seconds`/`odi` are ESTIMATES — label EXPERIMENTAL wherever shown.
    private(set) var latestOSASummary: OSASpO2.NightSummary?

    /// WHICH burst produced `latestOSASummary`. Nothing recorded a burst's IDENTITY before
    /// 2026-08-27, and without it last night's burst and a re-dumped previous night are
    /// indistinguishable in a report — the summary carries no date and no cursor, so a triager
    /// could only invert `odi` to guess a duration. `sessionCursor` is the `0x48` per-night key
    /// (`frame[6..9]`, PROTOCOL.md via `OSAWaveform.sessionCursor`), which is what actually dates
    /// one burst against another.
    struct OSABurstProvenance: Equatable {
        let decodedAt: Date
        /// Raw frames buffered off the wire. NOT a night's length: the store-and-forward burst is
        /// retransmit-heavy (real captures hold 7200 / 6014 / 13141), which is why `nightFrames` —
        /// the dominant-cursor subset that actually decodes — is carried separately.
        let wireFrames: Int
        let nightFrames: Int
        let sessionCursor: UInt32?
        /// nil when the burst produced no usable SpO₂ series — the case most worth dating.
        let durationHours: Double?
    }
    private(set) var latestOSABurst: OSABurstProvenance?
    /// Local hint that we've armed an overnight OSA assessment this session (the ring can't be queried
    /// for it, so this resets on relaunch/reconnect — it drives the toggle, not ground truth).
    private(set) var osaAssessmentArmed = false

    // MARK: Calibration PPG capture

    /// Guided calibration uses a dedicated raw PPG push-stream (`0x13`) rather than the ordinary
    /// history drain. Keep it separate from `monitoring`/`syncing` so the rest of the app can gate
    /// on it explicitly without pretending it is a normal live-HR read.
    private(set) var calibrationCapturing = false
    private var calibrationKeepaliveTask: Task<Void, Never>?
    private var calibrationWatchdogTask: Task<Void, Never>?
    private var calibrationStopTask: Task<Void, Never>?
    private var calibrationFrameSink: ((PPGRawFrame) -> Void)?
    private var calibrationContinuation: CheckedContinuation<Int, Error>?
    private var calibrationSampleCount = 0
    private var calibrationLastFrameAt = Date.distantPast
    private var calibrationMissCount = 0
    /// #138: how many times the stall watchdog has re-entered PPG mode WITHOUT a frame arriving
    /// since. Reset to 0 whenever a real frame lands (`handleCalibrationPPGFrame`). If it crosses
    /// `calibrationMaxReenters` the link is up but permanently silent → fail the capture instead of
    /// looping `enterCalibrationPPGMode()` forever.
    private var calibrationReenterCount = 0
    /// Ceiling of consecutive stall re-entries with no recovered frames before we declare the
    /// capture dead. Each re-entry follows 5 misses × 1.5 s ≈ 7.5 s of silence, so this is
    /// ~30 s of continuous, unrecovered silence — unreachable by a healthy capture (which streams
    /// continuously and resets the counter on every frame).
    private static let calibrationMaxReenters = 4
    /// #138: minimum average sample rate a genuine capture sustains, used only as a stop-time
    /// backstop against a link that limped to the duration mark with a trickle of frames. The
    /// watchdog's liveness contract already requires a 25-sample frame at least every ~1.4 s
    /// (≈18 samples/s) or it acts; this floor is ~20 % of that (a 5× margin) so a real capture can
    /// never trip it — only one that streamed for a tiny fraction of the window.
    private static let calibrationMinSamplesPerSecond: Double = 3.5

    // MARK: Activity-channel probe (debug / RE — issue #93)
    //
    // The per-day step/activity history record (历史活动响应, PROTOCOL.md §5.3.1) has never been
    // captured: every sync we've ever decoded used sync-open byte[6] ∈ {0x00, 0x03} (sleep,
    // all-day), and both return the MEASUREMENT record, not the ACTIVITY one. The official app is
    // gone now, so OpenCircuit is the only client that can take this capture. This probe sweeps
    // untried byte[6] values and records EVERY raw frame (any opcode) regardless of whether we can
    // decode it — the actual decoding happens offline (`desktop/decode_activity.py`) so a wrong
    // first guess at the record layout doesn't require a new on-device capture.

    /// True while a forensic capture is running — either the activity-channel probe or the
    /// one-time historic pull below. Every write + inbound frame is appended to `rawCaptureLog`
    /// verbatim, independent of the normal decode path, so the capture can be shared and decoded
    /// offline without disturbing the primary workflow.
    private var captureRawFrames = false
    /// Raw frames captured by the most recent forensic session, one per line. Notification lines are
    /// formatted to match the desktop tool's `decode-log` text dump (`Notification 0x0804 <hex>`),
    /// and writes use the sibling `Write 0x0802 <hex>` form so the whole exchange can be replayed
    /// or analyzed offline as a single artifact.
    private(set) var rawCaptureLog: [String] = []
    private var probeTask: Task<Void, Never>?
    /// True while `probeActivityChannels` is running, and which channel it's currently on — surfaced
    /// so the Debug card can show progress instead of looking hung for the ~8s-per-channel sweep.
    private(set) var probing = false
    private(set) var probeStatus: String?
    /// True while the dedicated one-time historic pull is running. Kept separate from `syncing`
    /// because the pull is a user-facing capture mode layered on top of the normal history drain.
    private(set) var capturingHistoricPull = false
    /// User-facing status for the one-time historic pull — start/progress/finish summary surfaced in
    /// the sync card so the user knows when the raw capture is ready to export.
    private(set) var historicPullStatus: String?
    /// True while the full forensic sweep is running: known history drain first, then unknown
    /// channel probes for offline RE on the Mac. Separate from `capturingHistoricPull` because this
    /// is explicitly broader and slower than the known-channel pull.
    private(set) var capturingForensicSweep = false
    /// User-facing status for the full forensic sweep.
    private(set) var forensicSweepStatus: String?

    /// Sweep untried sync-open `byte[6]` channel selectors looking for the undecoded activity/step
    /// history stream (历史活动响应, PROTOCOL.md §5.3.1). For each candidate: open a history sync on
    /// that channel (cursor ≈ now, same "drain up to now" trigger as the known sleep/all-day channels
    /// — PROTOCOL.md §3), fetch, and capture every raw frame until the channel goes quiet. Channels are
    /// independent (their own resume cursor — §5.6.1), so probing an untried one can't disturb the
    /// 0x00/0x03 history this session also drains. `0x02` leads the default order — §5.3.1 names it the
    /// single best-guess selector (enum-idx 2 in the decompiled `DataSyncType`, the same gap as the
    /// all-day HR/SpO2 probe that #99 resolved at `0x03`); the rest are the other untried values the
    /// official app never sends (0x00/0x03 are the only two ever observed in any capture). After this
    /// capture, decode it with the predicted layout in `decode_activity.py` /
    /// `ActivityRecordPredicted.decode(_:)` to confirm or rule it out.
    func probeActivityChannels(_ candidates: [UInt8] = [0x02, 0x01, 0x04, 0x05, 0x08]) {
        guard probeTask == nil else { return }
        captureRawFrames = true
        rawCaptureLog.removeAll()
        probing = true
        probeStatus = String(localized: "Starting…")
        probeTask = Task { [weak self] in
            for channel in candidates {
                guard let self, !Task.isCancelled else { break }
                self.probeStatus = String(localized: "Probing channel 0x\(String(format: "%02X", channel))…")
                self.rawCaptureLog.append("# --- probe: channel 0x\(String(format: "%02X", channel)) at \(Date()) ---")
                self.write(Command.status0)
                try? await Task.sleep(for: .milliseconds(200))
                self.write(Command.syncUpToNow(channel: channel))
                try? await Task.sleep(for: .milliseconds(200))
                self.write(Command.fetch)
                // Drain until quiet (no new frame for ~1s) or an 8s backstop per channel — a real
                // stream answers within a second or two; an unsupported/empty channel just sits idle.
                var lastCount = self.rawCaptureLog.count
                var quiet = 0
                for _ in 0..<40 {
                    try? await Task.sleep(for: .milliseconds(200))
                    guard !Task.isCancelled else { break }
                    if self.rawCaptureLog.count == lastCount {
                        quiet += 1
                        if quiet >= 5 { break }
                    } else {
                        quiet = 0
                        lastCount = self.rawCaptureLog.count
                    }
                }
            }
            guard let self else { return }
            self.rawCaptureLog.append("# --- probe complete: \(self.rawCaptureLog.count) lines ---")
            self.probeStatus = "Done — \(self.rawCaptureLog.count) lines captured"
            self.probing = false
            self.captureRawFrames = false
            self.probeTask = nil
        }
    }

    /// One-time forensic history capture for "what is on the ring right now?" investigations.
    /// Reuses the SAME two-channel drain as `syncHistory(manual:)` so it does not change the primary
    /// decode path, but additionally records every write + notification into `rawCaptureLog` for
    /// offline mapping. This is intentionally explicit and user-driven — not tied to keepalive,
    /// auto-measure, or pull-to-refresh — so the normal workflow remains unchanged.
    func captureHistoricPull() {
        guard syncTask == nil, probeTask == nil, !capturingHistoricPull else { return }
        stopLiveMonitoring(scheduleStatusRefresh: false)
        historySyncTrigger = "historic-pull"
        captureRawFrames = true
        rawCaptureLog.removeAll()
        capturingHistoricPull = true
        historicPullStatus = String(localized: "Starting one-time historic pull…")
        rawCaptureLog.append("# --- one-time historic pull started at \(Date()) ---")
        rawCaptureLog.append("# drains known history channels: 0x00 sleep + 0x03 all-day")
        rawCaptureLog.append("# use this capture to map what the ring emitted before another client drains it")
        syncTask = Task { [weak self] in
            guard let self else { return }
            await self.performHistoryDrain()
            self.rawCaptureLog.append("# --- one-time historic pull finished at \(Date()) ---")
            self.rawCaptureLog.append("# summary: \(self.lastDrainSummary ?? "no drain summary")")
            self.historicPullStatus = String(localized: "Done — \(self.lastDrainSummary ?? "capture complete")")
            self.capturingHistoricPull = false
            self.captureRawFrames = false
        }
    }

    /// Full forensic sweep for iPhone -> Mac workflows: first drain the KNOWN history channels
    /// (`0x00` sleep + `0x03` all-day) with the normal history path, then probe a shortlist of
    /// UNKNOWN channel selectors into the SAME raw log so the Mac can decode both the proven and
    /// exploratory traffic from one exported artifact.
    func captureForensicSweep(_ candidates: [UInt8] = [0x02, 0x01, 0x04, 0x05, 0x08]) {
        guard syncTask == nil, probeTask == nil, !capturingHistoricPull, !capturingForensicSweep else { return }
        stopLiveMonitoring(scheduleStatusRefresh: false)
        historySyncTrigger = "forensic-sweep"
        captureRawFrames = true
        rawCaptureLog.removeAll()
        capturingForensicSweep = true
        forensicSweepStatus = String(localized: "Starting forensic sweep…")
        rawCaptureLog.append("# --- forensic sweep started at \(Date()) ---")
        rawCaptureLog.append("# phase 1: drain known channels 0x00 sleep + 0x03 all-day")
        rawCaptureLog.append("# phase 2: probe unknown channel selectors for hidden history streams")
        syncTask = Task { [weak self] in
            guard let self else { return }
            await self.performHistoryDrain()
            self.rawCaptureLog.append("# --- known-channel drain complete: \(self.lastDrainSummary ?? "no drain summary") ---")
            self.forensicSweepStatus = String(localized: "Known channels drained; probing unknown channels…")
            for channel in candidates {
                guard !Task.isCancelled else { break }
                await self.captureProbeChannel(channel: channel)
            }
            self.rawCaptureLog.append("# --- forensic sweep finished at \(Date()) ---")
            self.forensicSweepStatus = String(localized: "Done — known channels + \(String(candidates.count)) unknown-channel probes captured")
            self.capturingForensicSweep = false
            self.captureRawFrames = false
        }
    }

    private let peripheral: CBPeripheral
    private var notifyChar: CBCharacteristic?
    private var writeChar: CBCharacteristic?
    /// Throttle for the half-open-link recovery (`rediscoverIfNeeded`).
    private var lastDiscoveryKick: Date?
    private var localStore: LocalStore?
    @ObservationIgnored private var syncSession = EpochSyncSession()
    /// Intentionally false: 0x47 is a diagnostic-only perfusion trend (not pulse-resolution),
    /// so the Layer-A epoch stream is never routed into stored samples (see PPGTrend.swift, PROTOCOL.md §5.2).
    private let epochDecodingEnabled = false
    /// Rolling archive of recent raw epochs (incl. the motion channel staging needs) + the last-drain
    /// timestamp, persisted across sessions. Lets `finalizeSync` re-stage the night from the UNION of
    /// all drained slices (stitching) and lets the periodic-drain cadence survive reconnects.
    /// Namespaced by the ring's identifier (#multi-ring) so two rings' epoch archives can't collide on
    /// the UInt32 epoch counter (which would corrupt overnight stitching).
    let epochArchiveStore: EpochArchiveStore
    private let pairedHistoryStore: PairedHistoryStore
    /// This ring's clock estimator and correction (decision 109), persisted by `epochArchiveStore`.
    /// Read and moved only by `arriveRingFrame`.
    @ObservationIgnored private var ringClock = RingClockOffset()
    /// Held records whose samples were already persisted when the correction moved (109h): the next
    /// commit stages them but does not persist them again.
    @ObservationIgnored private var persistedBeforeShift = PersistedBeforeShift()
    /// Whether CoreBluetooth currently holds the link. Read by the WEAR reminder, which must not
    /// tell the user to "put your ring back on" while the ring is demonstrably connected — a quiet
    /// notify pipe on a live link is our problem, not a ring the user took off.
    var isLinkConnected: Bool { peripheral.state == .connected }
    /// This ring's per-install CoreBluetooth id (NOT the MAC). For the `WearableSession` conformance in
    /// `RingSession+Wearable.swift`, which can't see the file-private `peripheral`.
    var peripheralIdentifier: String { peripheral.identifier.uuidString }

    /// `writeChar` can outlive an actual usable link during reconnect churn, so connection state
    /// is part of the write gate too.
    private var canWriteCommands: Bool {
        isLinkConnected && writeChar != nil
    }

    private let dataServiceUUID = CBUUID(string: OpenCircuitKit.Transport.dataServiceUUID)
    private let notifyUUID = CBUUID(string: OpenCircuitKit.Transport.notifyCharUUID)
    private let writeUUID = CBUUID(string: OpenCircuitKit.Transport.writeCharUUID)
    /// Device-Information System ID (0x2a23) — carries the ring's 6-byte MAC (§1). iOS hides the MAC
    /// from CoreBluetooth, but the per-connection auth (#54) needs it, so we read it from here.
    private let systemIDUUID = CBUUID(string: "2A23")
    /// DIS Firmware Revision String (0x2A26) — human-readable FW version (e.g. "FR02.018"). (#79)
    private let firmwareRevUUID = CBUUID(string: "2A26")
    /// DIS Manufacturer Name String (0x2A29). (#79)
    private let manufacturerUUID = CBUUID(string: "2A29")
    /// DIS Hardware Revision String (0x2A27). (#79)
    private let hardwareRevUUID = CBUUID(string: "2A27")
    /// The ring's 6-byte BLE MAC, recovered from the System ID characteristic. Drives the auth
    /// challenge-response (`RingAuth`); nil until read (then we fall back to the legacy fixed auth).
    private var ringMAC: [UInt8]?
    /// DIS fields collected from the ring (firmware version, generation, manufacturer, etc.) (#79).
    /// Populated incrementally as each DIS characteristic is read; `DeviceInfoView` observes this.
    private(set) var firmwareInfo = FirmwareInfo()
    /// Mirrors the ring's identity out to UserDefaults so an EXPORT taken while disconnected can still
    /// name the device — `firmwareInfo` lives only as long as the connection. MAC never included.
    private let ringMetadataStore = RingMetadataStore()
    /// Rolling battery % samples for the TTE estimate (#86), **persisted per-ring** across
    /// reconnects/relaunches so the discharge slope isn't wiped each session — that wipe was why
    /// "time to empty" almost never appeared. Loaded in `init`, rewritten on every reading via the
    /// pure `BatteryTTE.record` (which noise-filters using the decoded charging byte, #61).
    private var batteryHistory: [BatteryTTE.Sample] = []
    private static let batteryHistoryCap = 60
    /// Read accessor for the TTE sample window (#86).
    var batteryTTESamples: [BatteryTTE.Sample] { batteryHistory }
    /// Per-ring UserDefaults key for the persisted TTE history (scoped like the epoch archive).
    private var batteryHistoryKey: String { "battery.tteHistory.v1.\(peripheral.identifier.uuidString)" }

    /// Rolling RISING samples while the ring is on the charger — the time-to-FULL counterpart of
    /// `batteryHistory` (#61). Persisted per-ring too (short-lived; clears on unplug). Fed via the
    /// pure `BatteryTTE.recordCharge`; consumed by `BatteryTTE.timeToFull`.
    private var batteryChargeHistory: [BatteryTTE.Sample] = []
    /// Read accessor for the time-to-full charge window (#61).
    var batteryChargeSamples: [BatteryTTE.Sample] { batteryChargeHistory }
    private var batteryChargeHistoryKey: String { "battery.chargeHistory.v1.\(peripheral.identifier.uuidString)" }

    // MARK: Diagnostics — raw-frame capture + epoch-archive export (tester triage, #111)
    //
    // The capture toggle (default OFF) records the ring's raw 0x47/0x4c/0x50/0x82/0x10 frames so a
    // tester on a new ring generation can hand us the bytes to decode. Separately `archivedEpochs`
    // exposes the persisted, decoded 0x4c history so the diagnostics export can show WHICH epochs were
    // drained — and the gaps where they weren't (the sleep-loss signal). Both feed `DiagnosticsReport`.

    /// UserDefaults toggle gating raw-frame capture (default OFF). Bound from DeviceInfoView.
    static let diagnosticsCaptureKey = "diagnostics.captureHistoryFrames"
    private var historyCapture = HistoryFrameCapture()
    private var historyCaptureKey: String { "diagnostics.historyCapture.v1.\(peripheral.identifier.uuidString)" }
    private var diagnosticsCaptureEnabled: Bool { UserDefaults.standard.bool(forKey: Self.diagnosticsCaptureKey) }

    /// Frames captured so far (drives the DeviceInfoView row).
    var diagnosticsFrameCount: Int { historyCapture.count }
    /// The decoded 0x4c epoch archive this ring has accumulated — the basis for the gap report.
    var archivedEpochs: [BulkRecord] { epochArchiveStore.load() }
    /// Raw-frame capture report (firmware header + per-frame hex). `redactMAC` masks all but the last
    /// octet for sharing (the MAC matters only for auth RE, not sleep triage).
    func frameCaptureReport(redactMAC: Bool) -> String {
        var fw = firmwareInfo
        if redactMAC, let m = fw.mac, m.count >= 2 { fw.mac = "··:··:··:··:··:" + String(m.suffix(2)) }
        return historyCapture.report(firmware: fw)
    }
    /// Clear the capture buffer + its persisted copy.
    func clearDiagnosticsCapture() {
        historyCapture.clear()
        diagnosticsCaptureDirty = false
        UserDefaults.standard.removeObject(forKey: historyCaptureKey)
    }
    /// Record one raw frame when capture is on and the opcode is one we triage. Persists per-ring so a
    /// BACKGROUND overnight drain survives relaunch. Cheap no-op (UserDefaults bool read) when disabled.
    ///
    /// The buffer (up to 1500 frames) is persisted at most every `diagnosticsPersistInterval` and when
    /// a sync finalizes: re-encoding the whole capture into UserDefaults on EVERY history page made a
    /// drain quadratic on the main thread for anyone with capture on.
    private func recordDiagnosticFrameIfEnabled(_ bytes: [UInt8]) {
        guard diagnosticsCaptureEnabled, historyCapture.recordIfRelevant(bytes) else { return }
        diagnosticsCaptureDirty = true
        let now = Date()
        if let last = diagnosticsPersistedAt, now.timeIntervalSince(last) < Self.diagnosticsPersistInterval { return }
        persistDiagnosticsCaptureIfDirty(now: now)
    }

    private func persistDiagnosticsCaptureIfDirty(now: Date = Date()) {
        guard diagnosticsCaptureDirty else { return }
        diagnosticsCaptureDirty = false
        diagnosticsPersistedAt = now
        if let data = try? JSONEncoder().encode(historyCapture) {
            UserDefaults.standard.set(data, forKey: historyCaptureKey)
        }
    }
    @ObservationIgnored private var diagnosticsCaptureDirty = false
    @ObservationIgnored private var diagnosticsPersistedAt: Date?
    private static let diagnosticsPersistInterval: TimeInterval = 10

    init(peripheral: CBPeripheral, localStore: LocalStore? = nil) {
        self.peripheral = peripheral
        self.localStore = localStore
        // Scope the per-ring epoch archive to this ring's identifier (#multi-ring).
        self.epochArchiveStore = EpochArchiveStore(namespace: peripheral.identifier.uuidString)
        self.pairedHistoryStore = PairedHistoryStore(namespace: peripheral.identifier.uuidString)
        self.ringClock = epochArchiveStore.loadRingClock()
        super.init()
        // Restore this ring's persisted battery history so the TTE estimate is available
        // immediately on reconnect instead of rebuilding a discharge slope from scratch (#86).
        if let data = UserDefaults.standard.data(forKey: batteryHistoryKey),
           let saved = try? JSONDecoder().decode([BatteryTTE.Sample].self, from: data) {
            self.batteryHistory = saved
        }
        if let data = UserDefaults.standard.data(forKey: batteryChargeHistoryKey),
           let saved = try? JSONDecoder().decode([BatteryTTE.Sample].self, from: data) {
            self.batteryChargeHistory = saved
        }
        // Restore this ring's persisted frame capture (#111) so a buffer built across a background
        // overnight drain survives relaunch and is exportable in the morning.
        if let data = UserDefaults.standard.data(forKey: historyCaptureKey),
           let saved = try? JSONDecoder().decode(HistoryFrameCapture.self, from: data) {
            self.historyCapture = saved
        }
        automaticWorkoutDetectionEnabled = UserDefaults.standard.bool(forKey: automaticWorkoutDetectionKey)
        resolvedAutomaticWorkoutSpans = loadAutomaticWorkoutSpans(
            key: resolvedAutomaticWorkoutSpansKey, legacyKey: legacyResolvedAutomaticWorkoutCursorsKey)
        notifiedAutomaticWorkoutSpans = loadAutomaticWorkoutSpans(
            key: notifiedAutomaticWorkoutSpansKey, legacyKey: legacyNotifiedAutomaticWorkoutCursorsKey)
        // A workout already recording (this session replaces one that dropped mid-workout) must be
        // known BEFORE the init-time rebuild below, or that rebuild builds and ANNOUNCES the
        // workout's own buffered records as a "detected walk" before `adoptReconnectedSession` can
        // call `noteManualWorkout` (review 2026-09-28 — the exact reconnect the tester hit).
        if UserDefaults.standard.bool(forKey: WorkoutSessionManager.workoutInProgressKey),
           let snapshot = WorkoutSessionSnapshot.decoded(
               from: UserDefaults.standard.data(forKey: WorkoutSessionManager.sessionSnapshotKey)) {
            activeManualWorkoutStart = snapshot.startDate
        }
        if let data = UserDefaults.standard.data(forKey: automaticWorkoutSamplesKey),
           let saved = try? JSONDecoder().decode([HistoricalSportFrame.Sample].self, from: data) {
            mergeHistoricalSportSamples(saved)
        }
        peripheral.delegate = self
        // Seed the model name from the peripheral's advertised name; may be overridden later
        // by a dedicated DIS Model Number characteristic if the ring exposes one. (#79)
        firmwareInfo.modelName = peripheral.name ?? ""
        cacheRingMetadata()   // model + identifier now; firmware/generation land with the DIS read
        // Re-discovery guard (#42): on a restored / already-connected peripheral the services are
        // usually already cached, so re-scanning them on every relaunch is wasted work. When they're
        // cached, go straight to (re-)matching characteristics — that still re-fires
        // `didDiscoverCharacteristicsFor`, so `ready` lands. Only fall back to a full
        // `discoverServices` when we've never seen the data service.
        //
        // Crucially, re-match EVERY cached service, not just the data service: the DIS System ID
        // characteristic (→ MAC → SM3 auth) lives on a DIFFERENT service. Discovering only the data
        // service skipped it, so a reconnect (cached services, e.g. switching back to a ring) never
        // re-read the MAC and fell back to the legacy fixed auth — which only authenticates a ring
        // whose challenge is 0xb0, hence the flaky "not streaming" on switch-back (#multi-ring).
        if let services = peripheral.services, services.contains(where: { $0.uuid == dataServiceUUID }) {
            for service in services {
                peripheral.discoverCharacteristics(nil, for: service)
            }
        } else {
            peripheral.discoverServices(nil)
        }
    }

    /// Hard teardown (#42): cancel EVERY task this session owns so a session that's being
    /// replaced (a second `didConnect`/`willRestoreState`) or torn down on disconnect can't keep
    /// writing to the SHARED peripheral behind a newer session — which would race the delegate
    /// routing and leak the keepalive/auto-measure/sync loops. Callers persist the last live
    /// reading via `stopLiveMonitoring()` BEFORE this where that matters; `invalidate()` itself is
    /// a pure cancel + detach. Idempotent.
    func invalidate() {
        // #138: a ring drop mid raw-PPG calibration capture MUST fail the in-flight capture. Without
        // this the fixed-duration `calibrationStopTask` survives teardown and still fires
        // `success: true` on whatever partial/zero frames arrived, so the flow advances to upload a
        // bogus (or empty) capture. Route through the (previously dead) failure branch so the awaiting
        // `startPPGCalibrationCapture` throws "ring disconnected". Do this FIRST, before the task
        // cancels below, so any device-status refresh it schedules is torn down with the rest. Gated
        // on `calibrationCapturing`, so a NORMAL finish (which already cleared the flag and resumed
        // the continuation) is untouched — this only fires for a genuine mid-capture teardown.
        if calibrationCapturing {
            finishCalibrationPPGCapture(success: false)
        }
        // Persist the charging inference BEFORE cancelling tasks (#60): the session is about
        // to be nil-ed by the scanner; ContentView reads from UserDefaults during the
        // reconnect-backoff window so the hint stays live while reconnecting.
        UserDefaults.standard.set(inferredCharging, forKey: Self.inferredChargingKey)
        flushDrainedToArchive()   // a sync may be in flight — bank its pages before we cancel it (#119)
        // …and any orphaned pages the debounce hasn't banked yet (#188). Load-bearing: the session
        // SWAP (`RingScanner.teardownSession` → a fresh `RingSession` while the peripheral stays
        // connected) is exactly the window in which pages arrive with no drain open, so the buffer
        // must not die with the session that collected it.
        bankUnattributedRecords(restage: false)   // teardown — keep it cheap; next session re-stages
        monitorTask?.cancel(); monitorTask = nil
        keepaliveTask?.cancel(); keepaliveTask = nil
        activityBoundaryTask?.cancel(); activityBoundaryTask = nil
        vibrationBurstTask?.cancel(); vibrationBurstTask = nil; vibrationBurstToken = nil; endVibrationBurstAssertion()
        alarmWarmUpTask?.cancel(); alarmWarmUpTask = nil; endAlarmWarmUpAssertion()
        smartAlarmProbeTask?.cancel(); smartAlarmProbeTask = nil; endSmartAlarmProbeAssertion()
        autoMeasureTask?.cancel(); autoMeasureTask = nil
        postSyncStatusTask?.cancel(); postSyncStatusTask = nil
        streamWatchdogTask?.cancel(); streamWatchdogTask = nil
        automaticWorkoutReassertTask?.cancel(); automaticWorkoutReassertTask = nil
        strandedSportClearTask?.cancel(); strandedSportClearTask = nil
        syncTask?.cancel(); syncTask = nil
        // The in-drain bank debounce is cancelled AFTER `flushDrainedToArchive()` above has already
        // banked the same records, so nothing is dropped by cancelling it — this only stops a
        // pending timer from firing against a torn-down session. (#188 follow-up)
        inDrainBankTask?.cancel(); inDrainBankTask = nil
        inDrainFirstUnbankedAt = nil
        rssiPollTask?.cancel(); rssiPollTask = nil   // Find My Ring RSSI poll (#96)
        // #reconnect (review HIGH): tear down SPORT too. Without this the sport-enter task — its `06 03`
        // retry loop OR its stall-watchdog `while sportSessionActive` — survives teardown (it retains
        // this now-dead session via its `guard let self`) and, ~35 s later, writes SportStop / `06 03` /
        // live-HR onto the SAME CBPeripheral that a RECONNECTED session has since re-armed for native
        // sport (the write gate is `peripheral.state == .connected && writeChar != nil`, both live again
        // post-reconnect) → knocks the RESUMED `0x4e` stream off, defeating reconnect-resume. Pure
        // cancel+detach: no SportStop write (the peripheral is .disconnected at teardown, so it'd no-op).
        sportStartTask?.cancel(); sportStartTask = nil
        endDrainAssertion()   // a cancelled drain must not leak its assertion (#119)
        monitoring = false
        livePreparing = false
        syncing = false
        autoMeasuring = false
        userMeasuring = false
        sportSessionActive = false
        workoutHRActive = false
        sportUsingLivePollFallback = false
        userMeasureDeadline = nil
        // Stop CoreBluetooth callbacks routing to a torn-down session. Only clear the delegate if
        // it's still us — a newer session for the same peripheral reassigns it in its own `init`,
        // and we must not clobber that.
        if peripheral.delegate === self { peripheral.delegate = nil }
    }

    /// Begin live monitoring. The proven enter sequence (PROTOCOL.md §5.1 / livehr.py) is
    /// unchanged: open the sync session (cursor 0xFFFFFFFF for a quick read, cursor≈now for the
    /// overnight capture — see `syncOpen` below), let the ring's history backlog drain, THEN `d0`
    /// → mode (`06 01`/`06 02`) → fetch, then poll `95 00 00`. Idempotent.
    ///
    /// - `quickLiveRead`: the goal is a prompt live HR/SpO₂ (a user tap or the daytime auto/
    ///   background refresh), not the overnight sleep dump. The drain still runs and pages are
    ///   still captured, but we don't wait out a long backlog before entering live mode — the
    ///   old 15 s worst-case wait starved the HR poll of its budget so it never locked in the
    ///   background (#45). On a quiet ring the drain already exits on a beat of quiet, so this
    ///   mostly just caps the pathological never-quiet case. The full (quiet-bounded) drain —
    ///   used by the overnight background capture — still runs when this is false so sleep isn't
    ///   lost.
    /// - `clearStaleValue`: drop the last `liveHR` up front so an old reading can't masquerade
    ///   as live while a fresh user measurement warms up (#45 C). Off for auto/background so a
    ///   prior value stays on screen until the new one locks.
    func startLiveMonitoring(quickLiveRead: Bool = false, clearStaleValue: Bool = false) {
        guard monitorTask == nil else { return }
        // Live and history sync can't coexist (ring is one mode at a time). Cancel any
        // in-flight sync so the ring is free to enter live mode.
        syncTask?.cancel(); syncTask = nil
        syncing = false
        monitoring = true
        monitoringStartedAt = Date()
        liveMonitoringStarts += 1
        livePreparing = true
        if clearStaleValue {
            // Fresh user read — don't let a stale value look live (#45 C). Clear BOTH metrics: an
            // old liveSpO2 lock (never cleared while monitoring) would otherwise masquerade as live
            // before the ring enters SpO2 mode, skipping preparing/measuring, and count as a lock at
            // the deadline check so an off-finger read never surfaces the failure banner (#125).
            liveHR = nil; liveHRAt = nil
            liveSpO2 = nil; liveSpO2At = nil
        }
        liveHRTrend.removeAll()   // fresh convergence window
        liveHRWarmup = nil
        flushDrainedToArchive()   // an in-flight sync just cancelled above — bank its pages before the wipe (#119)
        bankUnattributedRecords() // …and any orphaned pages still buffered (#188)
        inDrainBankTask?.cancel(); inDrainBankTask = nil   // banked above; start a fresh hold window
        inDrainFirstUnbankedAt = nil
        bulkRecords.removeAll()   // any pages we drain below land here (don't lose them)
        adoptedRecordCount = 0    // this buffer is this path's own capture, nothing adopted (#188)
        bulkFinalized = false
        drainSawPage = false
        drainDone = false
        // Quick live reads no longer open a synthetic history session first. The device log showed
        // frequent reads repeatedly entering through `syncAll` (`02 .. ff ff ff ff ..`) before live
        // mode, entangling dense sampling with history/open-state churn. Overnight/background reads
        // still open at NOW so the real backlog drains (§3); quick reads jump straight into live
        // mode and only commit any pages that happen to arrive anyway.
        let syncOpen: [UInt8]? = quickLiveRead ? nil : Command.syncUpToNow()
        monitorTask = Task { [weak self] in
            // 1. Init + open the sync session at `syncOpen`.
            // `status0` elicits the `81 00` auth challenge; the didUpdateValue handler answers it
            // reactively with the SM3 auth (#54) before `syncOpen` opens the data session.
            let startup = [Command.status0] + (syncOpen.map { [$0] } ?? [])
            for cmd in startup {
                guard let self, !Task.isCancelled else { return }
                self.write(cmd)
                try? await Task.sleep(for: .milliseconds(250))
            }
            // 2. Drain the history backlog before live mode. Pages are acked in
            //    didUpdateValue; exit on the 0x50 end marker or a beat of quiet. A normal
            //    overnight dump streams sub-second apart and then stops, so the quiet exit
            //    fires right after the last page — the cap is only a backstop for a ring that
            //    never goes quiet. For a quick live read that backstop is short (don't let a
            //    pathological backlog eat the HR poll's budget, #45); the full-drain path keeps
            //    the longer cap so a big overnight backlog is fully captured.
            guard let s0 = self, !Task.isCancelled else { return }
            if syncOpen != nil { s0.write(Command.fetch) }
            // Drain backstop in 500 ms ticks. A quick read starts with a short ~3 s cap so a
            // silent ring can't starve the HR poll (#45); the overnight path uses the full ~15 s.
            // The shared quiet-exit (3 quiet ticks ≈ 1.5 s after the last page) ends a real drain.
            // BUT a quick read must NOT cut off an in-flight backlog: entering live mode while
            // 0x4c pages are still streaming (!drainDone, no quiet beat yet) leaves HR stuck at
            // the warm-up sentinel (8). So if the short cap is reached mid-stream, promote it to
            // the full cap and let the quiet-exit finish the drain — the short cap then only bites
            // a genuinely silent ring (the common no-backlog case still exits at ~1.5 s, unchanged).
            var cap = quickLiveRead ? 0 : 30   // quick reads skip the explicit history-open drain
            var quiet = 0
            var tick = 0
            while tick < cap {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, !Task.isCancelled else { return }
                if self.drainDone { break }
                if self.drainSawPage { self.drainSawPage = false; quiet = 0 }
                else { quiet += 1; if quiet >= 3 { break } }
                tick += 1
                // NOTE: a `if tick >= cap, quiet == 0, cap < 30 { cap = 30 }` "still streaming →
                // drain it fully" rescue used to sit here and was DEAD CODE — `cap` is only ever 0
                // or 30 (above), so `cap < 30` could never hold, and every caller of
                // `startMonitoring` takes or passes `quickLiveRead: true` (default at the
                // declaration), which makes `cap == 0` and skips this loop entirely. Removed rather
                // than "fixed": the mid-stream truncation hazard it was reaching for lives in
                // `drainChannel`'s tick loop, which is the loop a real backlog actually runs
                // through — see the extend-while-streaming rule there.
            }
            // Surface anything drained so overnight sleep/vitals aren't lost — the ring
            // discards delivered pages, so this is the only chance to keep them.
            if let self, !self.bulkRecords.isEmpty {
                self.commitDrainedRecords()   // archive merge + stitched re-stage + persist (shared path)
            }
            // 3. Leave bulk mode and enter the selected live mode.
            let modeCmd = s0.liveMode == .hr ? Command.liveHRMode : Command.liveSpO2Mode
            for cmd in [Command.statusQuery, modeCmd, Command.fetch] {
                guard let self, !Task.isCancelled else { return }
                self.write(cmd)
                try? await Task.sleep(for: .milliseconds(250))
            }
            self?.livePreparing = false
            // 4. Poll for live samples at the ring's OWN cadence (~2 s/sample, confirmed
            //    in btsnoop_hr.log). The HR windowed average needs undisturbed time to
            //    settle out of the warm-up sentinel (8); polling faster than the sample
            //    rate keeps resetting it so byte[2] never climbs. The official app waits
            //    then polls ~every 2 s, request/response. (SpO2's byte[14] survives fast
            //    polling, which is why only HR got stuck.) No `d0` here — it re-arms the
            //    mode switch and also kicks HR back to warm-up.
            // User-measure deadline: a hand-started read gets a per-mode budget (HR 90 s,
            // SpO₂ 45 s). On expiry without a lock, surface `userMeasureFailed` so the UI
            // shows actionable guidance rather than spinning forever. The auto-measure path
            // is already bounded by `autoMeasureOnce`'s own outer deadline — the poll loop
            // there can be unbounded (the task is cancelled externally when it fires). (#55)
            // Arm the user-measure budget HERE (after the drain) so the per-mode timeout is
            // measured from when polling actually starts. Held on the session so a re-tap can
            // extend it (#65); the auto path leaves it nil (bounded by `autoMeasureOnce`). (#55)
            self?.armUserMeasureDeadline()
            try? await Task.sleep(for: .seconds(2))   // let the ring settle before first poll
            while !Task.isCancelled {
                guard let self else { return }
                self.write(Command.poll)
                // User-measure budget (auto path: userMeasureDeadline is nil). Re-read each
                // iteration so a re-arm (rearmUserMeasure) extends it (#65).
                if let deadline = self.userMeasureDeadline, Date() >= deadline {
                    // SETTLED, matching what the UI shows and what stopLiveMonitoring persists.
                    // Reading `liveHR` here would call a 3-frame read "locked": no failure banner,
                    // nothing displayed (the row needs a settled window), nothing persisted — the
                    // user just watches "measuring…" revert to the old stored value with no reason
                    // given. On Gen 2 Air that is not hypothetical: its HR byte is out of band
                    // 0.4-6.7 % of the time against 0.0-0.5 % on Gen 2, so it is the ring most
                    // likely to under-fill the window. 90 s at a 2 s poll is ~45 frames for a
                    // 5-frame window, so a settled read that fails here genuinely had no reading.
                    let locked = self.liveMode == .hr
                        ? LiveHR.settled(self.liveHRTrend) != nil
                        : self.liveSpO2 != nil
                    if !locked {
                        // Timed out with NO lock — surface actionable guidance for the banner.
                        self.userMeasureFailed = true
                        self.userMeasureFailedMessage = String(localized: "Couldn't get a reading — make sure the ring is worn snugly and not on the charger, then hold still.")
                        let modeStr = self.liveMode == .hr ? "hr" : "spo2"   // i18n: machine (mode tag / reason, machine)
                        ringLog.notice("user measure: timeout, no lock (mode=\(modeStr, privacy: .public)) → userMeasureFailed (#55)")
                    }
                    // Full teardown on ANY deadline exit — locked OR not (#65). Previously this
                    // was conditional on `userMeasureFailed`, so a SUCCESSFUL measure that ran past
                    // its budget broke the loop while leaving monitoring/userMeasuring set and a
                    // COMPLETED monitorTask non-nil — freezing live HR, permanently blocking
                    // auto-measure (`idleForAutoMeasure` needs !monitoring) and a fresh
                    // startLiveMonitoring (`guard monitorTask == nil`), and never firing
                    // `.onChange(monitoring)`→flushHealth. stopLiveMonitoring() clears all of it
                    // and persists the last reading.
                    self.stopLiveMonitoring()
                    break
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func setLocalStore(_ localStore: LocalStore) {
        self.localStore = localStore
    }

    /// After the notify subscription is confirmed, hand the watch to `RingStreamWatchdogDriver`: wait
    /// `RingStreamWatchdog.timeout` for the ring's first DATA frame, send ONE `0xD0` probe (never
    /// walks the pointer, allowed under the overnight floor: decision 111a), wait once more, then
    /// `notStreaming`, or `ringActivityQuiet` while the ring's own activity session is open (111b),
    /// re-decided when that session crosses its cap (111g). The sequence and every decision live in
    /// the Kit driver; this supplies the link's state and the effects (#54, #442).
    private func startStreamWatchdog() {
        streamWatchdogTask?.cancel()
        let driver = streamWatchdog
        streamWatchdogTask = Task { await driver.run() }
    }

    /// The driver's view of this session. Closures hold `self` weakly: the session can go away while
    /// the task sleeps.
    private func makeStreamWatchdog() -> RingStreamWatchdogDriver {
        let clock = ContinuousClock()
        let origin = clock.now
        let ring = peripheral.identifier.uuidString
        return RingStreamWatchdogDriver(hooks: .init(
            sleep: { seconds in
                do { try await Task.sleep(for: .seconds(seconds)) } catch { return false }
                return !Task.isCancelled
            },
            now: {
                let parts = (clock.now - origin).components
                return TimeInterval(parts.seconds) + TimeInterval(parts.attoseconds) / 1e18
            },
            subscribed: { [weak self] in self?.notifySubscribed ?? false },
            dataFrameSeen: { [weak self] in self?.gotDataFrame ?? true },
            // The same one-writer guard as the other `d0` writers: another owner holds the link.
            linkBusy: { [weak self] in
                guard let self else { return true }
                return !(self.syncTask == nil && !self.syncing && !self.monitoring && !self.livePreparing
                         && !self.workoutHolding && !self.calibrationCapturing)
            },
            activityRemaining: {
                RingStreamWatchdog.activitySessionRemaining(ledger: RingActivityEventLedger.load(), ring: ring, now: Date())
            },
            sendProbe: { [weak self] in
                ringLog.notice("stream: no data frame in \(Self.firstFrameTimeout, privacy: .public)s — probing once with 0xD0 (#442)")
                self?.write(Command.statusQuery)   // D0 00 00 — does NOT walk the pointer (decision 111a)
            },
            setNotStreaming: { [weak self] in
                self?.ringActivityQuiet = false
                self?.notStreaming = true
                self?.recordSilentLink()
                self?.askForEncryptedProtocol()
                ringLog.notice("stream: subscribed but no data frame after the probe — link up, ring silent (#54)")
            },
            setActivityQuiet: { [weak self] in
                self?.ringActivityQuiet = true
                ringLog.notice("stream: ring silent with its own activity session open — not flagging until it ends or crosses its cap (#442)")
            },
            record: { [weak self] outcome in
                guard let self else { return }
                RingStreamWatchdogBreadcrumbs.record(outcome, into: self.observability)
            }))
    }

    /// Idle keepalive — what makes OpenCircuit a *primary* tracker rather than an
    /// on-demand reader. The 0x10/0x87 descriptor (steps `[4:6]`, skin temp `[6:10]`,
    /// battery `[1]`) is NOT unsolicited: in the official-app captures it arrives ~every
    /// 40 s in response to a `07 00 00` (fetch) heartbeat. Without this, steps only
    /// accumulate during a manual "Measure". With it, as long as we hold the link the ring
    /// keeps reporting, so the live step delta-accumulation tracks the full day (the only
    /// gap is time we're not connected — and with no official-app contention, that's it).
    /// Skips ticks during live monitoring / sync, which generate descriptor traffic of
    /// their own (and where an extra fetch can disturb the HR warm-up window).
    ///
    /// The cadence is ADAPTIVE (#31): a fixed 30 s poll around the clock measurably drained
    /// both batteries for a step counter that barely moves. Steps/battery drift slowly, and
    /// skin temp only matters overnight (already window-gated), so we poll slowly by day and
    /// tighten only inside the nightly window — `KeepaliveCadence` owns the policy.
    func startKeepalive() {
        guard keepaliveTask == nil else { return }
        startActivityBoundaryReads()
        keepaliveTask = Task { [weak self] in
            // Resolve the night window up front so the first temp frame is gated correctly
            // (otherwise the very first reading races the reactive refresh and could leak).
            await self?.refreshNightWindowIfNeeded()
            // Once per connected session: re-stage last night from the persisted archive, so epochs that
            // were banked by `flushDrainedToArchive` (an interrupted drain) but never staged into a
            // summary still surface — merge-protected, so it can only grow a fuller night (#119).
            if let self, !self.didRestageFromArchive {
                self.didRestageFromArchive = true
                self.restageFromArchive()
            }
            // Prime a status session so the ring answers fetch with the descriptor.
            for cmd in [Command.status0] {   // elicits the 81 00 challenge → reactive SM3 auth (#54)
                guard let self, !Task.isCancelled else { return }
                self.write(cmd)
                try? await Task.sleep(for: .milliseconds(250))
            }
            while !Task.isCancelled {
                guard let self else { return }
                // Re-resolve the night window (self-throttled to ≤ every 30 min) so the cadence
                // tightens/relaxes as the window rolls over, not just at connect.
                await self.refreshNightWindowIfNeeded()
                self.checkRingAlarm()
                if self.ready, !self.monitoring, !self.livePreparing, self.syncTask == nil, !self.calibrationCapturing {
                    self.maybeRequestDeviceStatusRefresh(reason: "idle keepalive")   // i18n: machine (mode tag / reason, machine)
                    // Connected+idle: either drain the ring's 0x4c history on a cadence
                    // (`evaluatePeriodicDrain` — shared with the background BLE-wake path,
                    // #119), or just keep the link warm.
                    // Held (sleep window or the overnight clock floor, #292): D0 00 00 → 0x50 keeps the
                    // link warm WITHOUT walking the history pointer. Otherwise 07 00 00 → a fresh
                    // 0x10/0x87 descriptor (steps/temp/battery).
                    if !self.evaluatePeriodicDrain(trigger: nil) {
                        self.write(self.pointerQuiet.keepaliveCommand(inSleepWindow: self.isInSleepWindow))
                    }
                }
                try? await Task.sleep(for: .seconds(self.keepaliveInterval))
            }
        }
    }

    /// Decision 110c (#441): the foreground boundary read's loop. Ring steps come only from the
    /// descriptor's `[4:6]` quarter-hour bucket (§5.4, #192), and while the ring's own activity session
    /// is open it stops its unsolicited pushes (§5.5.1), so a foreground app reads the bucket only on the
    /// keepalive (every 3 min by day, 5 in battery saver, skipped while a live read or a sync holds the
    /// link). The steps between the last read and the roll are lost. While a session is open this writes
    /// one `0xD0` (never walks the pointer) inside the last minute before each roll that has had no
    /// descriptor yet; `RingActivityDrain.boundaryReadDue` is the decision. A suspended app's `Task.sleep`
    /// is frozen, so nothing is added in the background: iOS does not wake an app while the ring is silent.
    private func startActivityBoundaryReads() {
        guard activityBoundaryTask == nil else { return }
        activityBoundaryTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let now = Date()
                let wake = RingActivityDrain.nextBoundaryCheck(after: now, correction: self.ringClock.correction)
                try? await Task.sleep(for: .seconds(max(1, wake.timeIntervalSince(now))))
                guard !Task.isCancelled else { return }
                self.boundaryReadIfDue()
            }
        }
    }

    private func boundaryReadIfDue() {
        let now = Date()
        let sessionOpen = RingActivityDrain.activity(RingActivityEventLedger.load(), ring: peripheral.identifier.uuidString,
                                                     now: now) == .open
            || lastDescriptorMode.map(RingActivityDrain.isBusyMode) ?? false
        let foreground = UIApplication.shared.applicationState == .active
        guard sessionOpen, foreground else { return }
        guard RingActivityDrain.boundaryReadDue(
            now: now,
            nextRoll: RingActivityDrain.nextQuarterRoll(after: now, correction: ringClock.correction),
            lastDescriptorAt: lastDescriptorModeAt,
            sessionOpen: sessionOpen,
            foreground: foreground,
            inSleepWindow: isInSleepWindow,
            linkIdle: linkState(syncing: syncing || syncTask != nil).idle) else { return }
        ringLog.notice("activity: session open, no descriptor in the last minute before the quarter-hour roll — boundary read (d0)")
        write(Command.statusQuery)
    }

    /// One shot of the periodic-drain policy — shared by the keepalive loop (whose `Task.sleep`
    /// cadence only runs while the process has runtime) and the background BLE-event wake path
    /// (`maybeDrainOnBackgroundWake`, #119). Returns true when a drain was started.
    ///
    /// Gated on `gotDataFrame` so we never poke a non-streaming ring (#54). The cadence clock is
    /// persisted (`EpochArchiveStore.lastDrainAt`), so a fresh session drains shortly after
    /// (re)connect (lastDrainAt nil ⇒ due) yet a flapping link can't re-drain more often than
    /// the interval.
    ///
    /// OVERNIGHT-QUIET (#111/#119): inside the sleep window we DO NOT drain at all. Each
    /// drain's cursor≈now open + per-channel `0x07` fetch contends the ring's single resume
    /// pointer; cadenced overnight drains were thought safe (only the old 60 s temp `fetch`
    /// heartbeat shredded the night), but Randy's 6/30 capture disproved it — draining every
    /// ~30 min, the ring still stopped handing off 0x4c sleep history at ~02:35 and lost the
    /// back ~3 h. So overnight we keep the link warm with `0xD0` statusQuery (status only —
    /// does NOT walk the pointer) and let the night accumulate UNTOUCHED on the ring (it
    /// buffers for days), then drain the whole night in ONE pass at WAKE: when `night` flips
    /// false, `lastDrainAt` is hours old ⇒ `isDue` ⇒ `shouldDrain` ⇒ one catch-up drain.
    /// TRADEOFF (honest): the phone banks NOTHING overnight, so a co-installed official RingConn
    /// app that syncs first in the morning can take the WHOLE night (shared resume pointer, §3).
    /// Accepted because the night's SLEEP data — the reported loss — is recovered.
    ///
    /// ⚠️ CORRECTION (2026-08-27). This used to list a first tradeoff: "overnight skin temp is
    /// ELIMINATED, not merely lower-res — statusQuery elicits no 0x10/0x87 descriptor", and from it
    /// concluded the #41 wear-gate reverts to motion-only overnight. 🟢 FALSE as written: a tester
    /// night on 2026-08-26 (FR04.009) banked 378 overnight temperature samples with this gate in
    /// force. 🔴 The MECHANISM is open — no capture says whether `0xD0` elicits the descriptor,
    /// whether the ring pushes it unsolicited, or whether those readings came from foreground /
    /// manual moments or from window edges where `isInSleepWindow` read false. State the observed
    /// outcome, not a mechanism, until someone captures one.
    @discardableResult
    private func evaluatePeriodicDrain(trigger: String?) -> Bool {
        // `!workoutHolding`: never open the history channel during an active workout (native sport
        // session OR live-HR-poll workout) — it contends with the busy ring (#90 regression fix).
        // A running workout pass doesn't hold back a due drain: `syncHistory` takes the ring from it.
        guard ready, !monitoring, !livePreparing, !workoutHolding, syncTask == nil || workoutPassOwnsLink else { return false }
        let saver = UserDefaults.standard.bool(forKey: Self.batterySaverEnabledKey)
        let night = isInSleepWindow
        let cadenceDue = gotDataFrame
            && HistoryDrainCadence.isDue(lastDrainAt: epochArchiveStore.lastDrainAt,
                                         now: Date(), isNight: night, batterySaver: saver)
        guard HistoryDrainCadence.shouldDrain(.automatic, inSleepWindow: night,
                                              clockQuiet: drainClockQuiet, isDue: cadenceDue)
        else { return false }
        ringLog.notice("sync: periodic history drain (\(night ? "night?!" : "daytime / wake catch-up", privacy: .public), trigger=\(trigger ?? "keepalive", privacy: .public))")
        pendingDrainTrigger = trigger
        syncHistory()
        // Never leave the trigger dangling: if syncHistory declined after all (its gates re-check
        // the same state, so today this can't diverge — this guards future gate changes), a LATER
        // unrelated drain must not inherit this wake's attribution.
        if syncTask == nil { pendingDrainTrigger = nil; return false }
        return true
    }

    /// Drain-on-wake (#119): while the app is suspended, an unsolicited BLE event (the ring's
    /// ~2.5 min `0x11` heartbeat) is often the ONLY runtime we get (~10 s per event), and the
    /// keepalive loop's `Task.sleep` is frozen — its cadence cannot fire on time. So the drain
    /// cadence is ALSO evaluated on the wake event itself; once a drain starts, its own 0x4c
    /// pages keep renewing the wake window until it completes, and `performHistoryDrain` holds
    /// a background-task assertion across the gaps. In the foreground this defers to the
    /// keepalive loop (same cadence, no double-drain — `syncHistory` is `syncTask`-guarded
    /// regardless).
    private func maybeDrainOnBackgroundWake(trigger: String) {
        guard UIApplication.shared.applicationState != .active else { return }
        // Refresh the night window BEFORE the gate check (self-throttled to ≤ every 30 min, so
        // usually instant). The keepalive loop always refreshes before evaluating; this path must
        // too — on the first wake after a long suspension the cached `nightWindow` can be hours
        // stale, and evaluating against yesterday's window could drain INSIDE tonight's (#111).
        Task { [weak self] in
            guard let self else { return }
            await self.refreshNightWindowIfNeeded()
            if !self.evaluatePeriodicDrain(trigger: trigger) { self.startWorkoutPassIfOwed(afterDrain: false) }
        }
    }

    /// UserDefaults key for the battery-saver toggle — stretches the idle keepalive cadence (#31).
    /// Default OFF (max fidelity); a stored `true` opts into the slower daytime/night cadences.
    static let batterySaverEnabledKey = "keepalive.batterySaver"

    /// Adaptive idle-keepalive interval (seconds): slow by day, tighter inside the nightly temp
    /// window or while a live read holds the link, stretched further in battery saver (#31).
    /// Policy lives in the pure, unit-tested `KeepaliveCadence`.
    private var keepaliveInterval: TimeInterval {
        KeepaliveCadence.interval(
            isNight: nightWindow?.contains(Date()) ?? false,
            activeMeasurement: monitoring || livePreparing,
            batterySaver: UserDefaults.standard.bool(forKey: Self.batterySaverEnabledKey)
        )
    }

    /// UserDefaults key for the periodic auto-measure toggle (default ON — the user opted in).
    static let autoMeasureEnabledKey = "autoMeasure.enabled"
    /// How often to auto-measure HR while connected+idle. SpO₂ runs every 3rd cycle (~3×).
    private static let autoMeasureInterval: TimeInterval = 600   // 10 min
    /// Delay before the FIRST auto-measure after connecting — short, so opening the app
    /// refreshes HR within ~a minute rather than waiting a full interval.
    private static let autoMeasureFirstDelay: TimeInterval = 45
    private static var autoMeasureEnabled: Bool {
        // Default true when unset (the user chose "periodic"); a stored false disables it.
        UserDefaults.standard.object(forKey: autoMeasureEnabledKey) as? Bool ?? true
    }

    /// Periodic auto-measure — what makes HR/SpO₂ refresh on their own, like the official app
    /// (the ring measures them ONLY on demand; the idle keepalive carries just temp/steps/
    /// battery). While connected and idle it briefly enters HR live mode, waits for a converged
    /// reading, persists it (which the app then mirrors to Health), and returns to idle; SpO₂
    /// every 3rd cycle. Skips entirely while the user is measuring or a sync is running, and
    /// respects the `autoMeasure.enabled` toggle. Battery cost is real — hence the toggle.
    func startAutoMeasure() {
        guard autoMeasureTask == nil else { return }
        autoMeasureTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.autoMeasureFirstDelay))
            while !Task.isCancelled {
                guard let self else { return }
                if Self.autoMeasureEnabled, self.idleForAutoMeasure, !self.skipAutoMeasureProbe {
                    // Refresh BOTH every cycle — HR locks in seconds when still; SpO₂ rides
                    // the same live path. (Was SpO₂ every 3rd cycle, but relaunches reset that
                    // counter so it rarely fired.) Each is bounded, so a moving hand just times
                    // out that read rather than blocking the loop. The HR result feeds the
                    // not-worn inference (#56); a user takeover (nil) is not counted.
                    if let hrLocked = await self.autoMeasureOnce(mode: .hr, timeout: 90) {   // HR can need ~60s of stillness
                        self.noteAutoMeasureCycle(locked: hrLocked)
                    }
                    // Skip SpO₂ if the HR miss above just flipped us to not-worn-with-cold-temp —
                    // no point spending another live-enter we expect to time out (#56).
                    if self.idleForAutoMeasure, !self.skipAutoMeasureProbe {
                        _ = await self.autoMeasureOnce(mode: .spo2, timeout: 45)
                    }
                    // Cadence backs off once the ring is inferred not-worn (#56); a lock above
                    // already reset it to the base interval.
                    try? await Task.sleep(for: .seconds(self.nextAutoMeasureInterval))
                } else {
                    // Disabled, busy with a user measure / sync, or inferred not-worn with a cold
                    // skin temp (#56) — re-check soon rather than deferring a full interval. A
                    // not-worn ring is re-checked cheaply (no live-enter) until its temp warms;
                    // a one-off open-sync shouldn't push the first HR out by 10 min.
                    try? await Task.sleep(for: .seconds(self.skipAutoMeasureProbe ? Self.autoMeasureColdRecheck : 30))
                }
            }
        }
    }

    /// True only when the link is up and nothing else is using it — never interrupt a user
    /// measurement, a sync, the live-enter drain, or a workout (which owns the link and must not be
    /// torn down by an auto-measure firing mid-session).
    private var idleForAutoMeasure: Bool {
        // Held overnight: an auto-measure enters live mode, which opens a sync and can advance the
        // ring's resume pointer (syncAll's pointer effect is the 🟡 backlog-shredder risk, PROTOCOL.md
        // §3) — exactly what we must avoid overnight so the night's backlog survives for one morning
        // sync. Overnight HR/SpO₂ come from the synced sleep epochs anyway, so nothing is lost. The hold
        // is the sleep window OR the clock floor (#292), so it is asked last: only when the link is idle.
        pointerQuiet.autoMeasureMayStart(link: linkState(syncing: syncTask != nil), inSleepWindow: isInSleepWindow)
    }

    /// Next sleep between auto-measure cycles: the base interval while worn, exponentially backed
    /// off once the ring is inferred not-worn (#56). Pure policy lives in `AutoMeasureGate`.
    private var nextAutoMeasureInterval: TimeInterval {
        AutoMeasureGate.interval(base: Self.autoMeasureInterval,
                                 cap: Self.autoMeasureMaxBackoff,
                                 consecutiveNoLock: consecutiveAutoMeasureNoLock,
                                 rawSkinTempC: lastRawSkinTempC)
    }

    /// Skip the live-enter probe entirely this cycle (#56): a probe would only time out and burn
    /// battery. Skips when EITHER the ring reports **confirmed on-charger** (`charging`, decoded
    /// `[2]==0x04` 🟢 — #61, definitive, no temp needed) OR the older proxy fires (inferred
    /// not-worn AND a COLD raw skin temp — positive evidence; a missing temp falls back to probing
    /// so a sensor gap can't silently stop measuring). Re-wear/undock is caught when `charging`
    /// clears or the temp warms (the keepalive keeps both fresh), resuming measurement promptly.
    private var skipAutoMeasureProbe: Bool {
        if charging { return true }
        return appearsNotWorn && (lastRawSkinTempC.map { $0 < ActivityPeriod.wornMinTemperatureC } ?? false)
    }

    /// Fold one finished auto-measure cycle into the not-worn inference (#56): a lock proves the
    /// ring is worn (reset the miss count); a miss accrues toward the backoff. Recomputes the
    /// published `appearsNotWorn`.
    private func noteAutoMeasureCycle(locked: Bool) {
        consecutiveAutoMeasureNoLock = locked ? 0 : consecutiveAutoMeasureNoLock + 1
        refreshWornState()
    }

    /// Recompute the published not-worn flag from the current proxies (#56). Called after each
    /// auto-measure cycle and whenever a fresh raw skin temp arrives. Guarded so `@Observable`
    /// doesn't republish on every (unchanged) temp frame.
    private func refreshWornState() {
        let notWorn = AutoMeasureGate.appearsNotWorn(
            consecutiveNoLock: consecutiveAutoMeasureNoLock,
            rawSkinTempC: lastRawSkinTempC)
        if notWorn != appearsNotWorn { appearsNotWorn = notWorn }
    }

    /// The night's skin-temp samples for the sleep wear-gate (#41): the in-memory log, the only
    /// place cold/charging readings survive (the store keeps worn temps only). Empty ⇒ detection
    /// falls back to motion alone (absence of data is not evidence of being unworn).
    private func wearTemperatureSamples() -> [TemperatureSample] {
        nightTemperatureLog
    }

    /// One bounded auto-measurement: enter `mode`'s live read, wait for a converged value (or
    /// time out), then stop — which persists the reading and lets ContentView mirror it to
    /// Health. If the user takes over mid-read (monitoring an unexpected mode), we leave their
    /// session alone rather than cancelling it.
    /// Returns whether the read LOCKED, or nil if the cycle was ABORTED by a user takeover — the
    /// caller must not count an abort toward the not-worn inference (#56).
    private func autoMeasureOnce(mode: LiveMode, timeout: TimeInterval) async -> Bool? {
        guard idleForAutoMeasure else { return nil }
        autoMeasuring = true
        startMonitoring(mode: mode, userInitiated: false)   // auto refresh: prompt enter, keep last value until it locks
        let deadline = Date().addingTimeInterval(timeout)
        var locked = false
        while !Task.isCancelled && Date() < deadline {
            // Bail if a user tap took ownership or switched the mode out from under us — don't fight
            // them. Same test-locked ownership model as `startMonitoring` (#125).
            if LiveMeasureOwnership.autoShouldStandDown(autoMeasuring: autoMeasuring,
                                                        monitoring: monitoring,
                                                        modeMatches: liveMode == mode,
                                                        calibrationCapturing: calibrationCapturing) {
                autoMeasuring = false
                return nil
            }
            if mode == .hr, liveHR != nil { locked = true; break }
            if mode == .spo2, liveSpO2 != nil { locked = true; break }
            try? await Task.sleep(for: .seconds(1))
        }
        // Only tear down if WE still own the live read (user didn't take over).
        if autoMeasuring, monitoring, liveMode == mode { stopLiveMonitoring() }
        autoMeasuring = false
        return locked
    }

    /// Resolve and cache the nightly sleep window used to gate skin-temp capture. Re-resolves
    /// at most every 30 min (the window only shifts day-to-day) unless `force` is set — the
    /// capture site forces a re-resolve on a window miss so it can re-check before dropping a
    /// sample (a stale/expired window at night-start or after midnight would otherwise silently
    /// drop up to 30 min of onset data). Prefers the real schedule via `SleepSchedule.current`
    /// (HealthKit, else manual).
    func refreshNightWindowIfNeeded(force: Bool = false) async {
        let stale = nightWindowRefreshedAt.map { Date().timeIntervalSince($0) > 30 * 60 } ?? true
        guard stale || force else { return }
        nightWindowIsExplicit = false
        if let w = await SleepSchedule.current(forNightEndingNear: Date()) {
            nightWindow = w                                   // explicit schedule (HealthKit / manual) wins
            nightWindowIsExplicit = true                      // real bed→wake — the drain gate trusts it as-is
        } else if let learned = learnedNightWindow(nightEndingNear: Date()) {
            // No explicit schedule (the default state): ADAPT the window to the user's REAL recent
            // sleep hours, learned from persisted nights. The fixed 22:30→06:30 default below
            // dropped ALL skin temp for anyone who sleeps later or shifts night to night (skin temp
            // is live-only — it rides the 0x10/0x87 descriptor, NOT the drainable history, so a
            // missed window can't be back-filled like HR/HRV/SpO₂). See SleepWindow.habitualInterval.
            nightWindow = learned
        } else if let interval = SleepWindow.interval(
            // No schedule AND too little history yet (< 3 nights). Fall back to a GENEROUS default
            // window (not the narrow 22:30→06:30): wide enough that a late/shifted sleeper isn't
            // clipped before the learned window kicks in. Cross-midnight aware (e.g. last night
            // 21:30 → today 10:00); a naive calendar-day slice would drop pre-midnight onset.
            bedMinutes: Self.tempFallbackBedMinutes,    // 1290 (21:30)
            wakeMinutes: Self.tempFallbackWakeMinutes,  // 600 (10:00)
            nightEndingNear: Date()
        ) {
            nightWindow = interval
        } else {
            // Pure fallback — should never happen with valid (non-degenerate) defaults.
            let dayStart = Calendar.current.startOfDay(for: Date())
            nightWindow = DateInterval(start: dayStart, end: dayStart.addingTimeInterval(6 * 3600))
        }
        // A locked phone can't read the Health sleep schedule, so a fallback window resolved while
        // locked is only trusted for 5 minutes, not the usual 30: the first look after unlock gets
        // the real schedule instead of a guessed drain gate.
        let lockedFallback = !nightWindowIsExplicit && !UIApplication.shared.isProtectedDataAvailable
        nightWindowRefreshedAt = lockedFallback ? Date().addingTimeInterval(-25 * 60) : Date()
        if let w = nightWindow {
            // Surface the resolved window + the effective DRAIN-gate end so a device-log pull can tell
            // whether a late morning drain is the temp-margin (fixed here) or an over-counted learned
            // wake (a staging problem). `hm` = local HH:mm.
            func hm(_ d: Date) -> String {
                let c = Calendar.current.dateComponents([.hour, .minute], from: d)
                return String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
            }
            let gateEnd = nightWindowIsExplicit ? w.end : w.end.addingTimeInterval(-Self.drainWakeMarginTrim)
            // Hygiene reset of the wake latch: clear ONLY when a genuinely NEW night is resolved (the
            // window start moved by more than ~12 h), never on minute-scale jitter of the learned window
            // — clearing a just-confirmed latch mid-morning would re-suppress the morning drain (F4). The
            // read side in `isInSleepWindow` additionally bounds the latch to `confirmed >= w.start`, so
            // even if this reset never runs (phone disconnected across the day), a prior night's latch can
            // never leak into a later night's gate (F2).
            if !nightWindowIsExplicit, let s = morningWakeConfirmedForNightStart,
               abs(w.start.timeIntervalSince(s)) > 12 * 3600 {
                morningWakeConfirmedAt = nil
                morningWakeConfirmedForNightStart = nil
            }
            // Ceiling is the OPERATIVE opener on a suspended night (the step latch needs a foreground/
            // manual fetch to advance). Log both so a device-log pull can tell which one ended quiet.
            let ceiling = nightWindowIsExplicit ? w.end : gateEnd.addingTimeInterval(Self.maxQuietPastLearnedWake)
            let latch = morningWakeConfirmedAt.map(hm) ?? "—"
            ringLog.notice("sleep-window: \(hm(w.start), privacy: .public)→\(hm(w.end), privacy: .public) explicit=\(self.nightWindowIsExplicit) → quiet-until earliest=\(hm(gateEnd), privacy: .public) ceiling=\(hm(ceiling), privacy: .public) wakeLatch=\(latch, privacy: .public)")
        }
    }

    /// Generous no-schedule / no-history fallback window for skin-temp capture: bed 21:30, wake
    /// 10:00. Wider than the manual-schedule default (22:30→06:30) so a late or shifted sleeper
    /// isn't clipped before enough nights accrue for `learnedNightWindow` to take over.
    static let tempFallbackBedMinutes = 21 * 60 + 30   // 1290
    static let tempFallbackWakeMinutes = 10 * 60        // 600

    /// The user's HABITUAL sleep window learned from recent persisted nights' actual onset/wake, so
    /// skin-temp capture tracks when they REALLY sleep instead of a fixed clock default. Returns nil
    /// when there's no store or fewer than 3 usable nights (the caller falls back to the generous
    /// default above). Pure window math lives in `SleepWindow.habitualInterval` (unit-tested).
    private func learnedNightWindow(nightEndingNear date: Date) -> DateInterval? {
        guard let store = localStore else { return nil }
        let summaries = (try? store.recentSleepSummaries(limit: 21)) ?? []
        let cutoff = date.addingTimeInterval(-21 * 86_400)
        let recent = summaries.filter { $0.night >= cutoff }
        let onsets = recent.compactMap { $0.sleepOnset > .distantPast ? $0.sleepOnset : nil }
        let wakes = recent.compactMap { $0.sleepWake > $0.sleepOnset ? $0.sleepWake : nil }
        return SleepWindow.habitualInterval(onsets: onsets, wakes: wakes, nightEndingNear: date)
    }

    /// Whether `now` falls inside the user's sleep window — the gate that suppresses AUTOMATIC
    /// history drains overnight (see `syncHistory(manual:)`, the keepalive loop, and
    /// `idleForAutoMeasure`). A history open is `02 .. cursor≈now ..`, which advances the ring's
    /// SINGLE resume pointer (PROTOCOL.md §3 "Contention"); draining every ~90 min through the night
    /// kept advancing that pointer past the night, so by morning the ring had no backlog to hand off
    /// (device log 06-22: ~12 sleep epochs the WHOLE night, every drain `sleepSegs=0` → the stale
    /// Sleep card). The official app never syncs overnight — it does ONE big morning sync of the whole
    /// night — and this matches it. Prefers the resolved `nightWindow`; falls back to the stored
    /// manual/default schedule so the gate still holds before the async window resolves (e.g. a cold
    /// background drain). MANUAL user syncs bypass this entirely (user intent wins).
    var isInSleepWindow: Bool {
        // An EXPLICIT user schedule (iOS Sleep / manual) is the real bed→wake — trusted as-is.
        // Otherwise `nightWindow` is the GENEROUS skin-temp window: wake + ~1.5 h margin, adapted
        // from LEARNED nights. `earliestWake` trims that margin back to the learned wake — the
        // EARLIEST overnight-quiet may end. But the learned wake is a MEDIAN: ending quiet there
        // fires the morning drain mid-sleep on a LIE-IN, and the cursor≈now open walks the ring's
        // resume pointer past the still-unwritten tail (🟢 2026-07-12 truncation). So past the
        // earliest wake we stay quiet until the OBSERVED morning wake (`morningWakeConfirmedAt`, a
        // fresh step delta), bounded by a fail-safe ceiling so an up-but-still / disconnected
        // morning still drains. Before the earliest wake it's unambiguously still night. The
        // `confirmed >= w.start` bound rejects a stale latch carried over from a prior night (which
        // would otherwise open the gate mid-recording on a later lie-in → the truncation we fix).
        // The arithmetic is `SleepWindowGate` (kit, unit-tested); every automatic pointer walker adds
        // the clock floor on top of it (`drainClockQuiet` #280, `pointerQuiet`'s per-emitter decisions #292). A
        // change of value is recorded as a `sleep-window:` breadcrumb with the branch that decided it.
        let now = Date()
        let resolution = SleepWindowGate.resolve(
            now: now,
            nightWindow: nightWindow,
            isExplicit: nightWindowIsExplicit,
            morningWakeConfirmedAt: morningWakeConfirmedAt,
            fallback: {
                let d = UserDefaults.standard
                SleepScheduleDefaults.register(d)
                return SleepWindow.interval(
                    bedMinutes: d.integer(forKey: SleepScheduleDefaults.bedMinutes),
                    wakeMinutes: d.integer(forKey: SleepScheduleDefaults.wakeMinutes),
                    nightEndingNear: now)
            })
        pointerQuiet.noteSleepWindow(resolution)
        return resolution.isInWindow
    }

    /// The wall-clock floor under the AUTOMATIC drain gate (#280, decision 60): 21:00–07:00 always,
    /// 07:00–11:00 until the lie-in walk. `isInSleepWindow` can read "awake" mid-sleep (nil
    /// `nightWindow` on a fresh background session, a learner poisoned by a mis-staged night), and an
    /// automatic drain then walks the ring's one resume pointer past the night. Not inside
    /// `isInSleepWindow` itself: the floor is added by each automatic pointer walker, drains here and
    /// the rest through `pointerQuiet`'s per-emitter decisions (#292), so `isInSleepWindow`'s other readers keep
    /// their behavior.
    private var drainClockQuiet: Bool { pointerQuiet.clockQuiet }

    /// Whether an AUTOMATIC request that can walk the ring's resume pointer (a bare `07 00 00` fetch,
    /// or a live-mode enter, which opens a sync and fetches) must hold now (#292, decision 102a):
    /// `isInSleepWindow || OvernightQuiet`, so a window that reads "awake" mid-sleep can't let one
    /// through. Automatic = not started by a tap on a control whose purpose is that measurement or
    /// sync. A Measure tap, manual Sync, a workout or breathing session never asks. The five 102a sites
    /// each ask their own whole decision on `pointerQuiet` (busy flags included, 102i-3); this is the
    /// plain yes/no for a caller that needs only that.
    func holdsAutomaticPointerWalk(_ emitter: PointerWalkGate.Emitter) -> Bool {
        pointerQuiet.holds(emitter, inSleepWindow: isInSleepWindow)
    }

    /// The link's state for `PointerWalkGate`'s per-emitter decisions. `syncing` is the flag the
    /// caller has always used (the published `syncing`, or `syncTask != nil`).
    private func linkState(syncing: Bool) -> PointerWalkGate.LinkState {
        PointerWalkGate.LinkState(ready: ready, syncing: syncing, monitoring: monitoring, livePreparing: livePreparing,
                                  workoutHolding: workoutHolding, calibrationCapturing: calibrationCapturing)
    }

    /// `RingScanner.captureForBackground`'s step once its drain was kicked (#292): keep waiting, exit
    /// (short window, or held by the window or the floor), or start the quick live read.
    func backgroundStepAfterDrain(allowLivePoll: Bool, startedLiveRead: Bool) -> PointerWalkGate.BackgroundStep {
        pointerQuiet.backgroundStep(syncing: syncing, allowLivePoll: allowLivePoll, startedLiveRead: startedLiveRead,
                                    inSleepWindow: isInSleepWindow)
    }

    /// Persist decoded samples to the local store (the vitals dashboard reads from it, so
    /// data is always visible offline). The SyncCursor dedupes, so repeated calls are safe.
    private func persist(_ samples: [QuantitySample]) {
        guard let localStore, !samples.isEmpty else { return }
        let preview = try? localStore.previewIngest(samples)
        let ingested: [QuantitySample]
        do {
            ingested = try localStore.ingest(samples)
        } catch {
            let detail = "store save failed input=\(samples.count) error=\(error.localizedDescription)"
            observability.recordMetricEvent(source: "persist", detail: detail)
            ringLog.error("persist FAILED: \(detail, privacy: .public)")
            return
        }
        storedMetricSamples += ingested.count
        // TEMP DIAGNOSTIC (HR-not-recording investigation): how many of the samples HANDED to
        // ingest actually came back as stored. Paired with `hr-diag` above — if `hrSamplesPreIngest`
        // was >0 but `hrIngested` here is 0, `ingest`'s cursor/plausibility gate is still rejecting
        // them post-fix. Remove once the root cause is confirmed.
        let hrIn = samples.filter { $0.kind == .heartRate }.count
        if hrIn > 0 {
            let hrOut = ingested.filter { $0.kind == .heartRate }.count
            ringLog.notice("hr-diag: persist call hrIn=\(hrIn) hrIngested=\(hrOut)")
        }
        if let preview {
            let metrics = Dictionary(grouping: samples, by: \.kind).keys.map(\.rawValue).sorted().joined(separator: ",")
            let detail = "metrics=[\(metrics)] input=\(preview.inputCount) plausible=\(preview.plausibleCount) fresh=\(preview.freshCount) stored=\(ingested.count) dup=\(preview.duplicateCount) invalidTime=\(preview.invalidTimestampCount) invalidHR=\(preview.invalidHeartRateCount)"
            observability.recordMetricEvent(source: "persist", detail: detail)
            ringLog.notice("persist-diag: \(detail, privacy: .public)")
        }
    }

    /// Persist the LIVE readings this cycle settled on, without moving the store-ingest watermark
    /// (#241, `LocalStore.insertLiveReadings`).
    ///
    /// Not `persist(_:)`: that goes through the forward-only ingest cursor, and a live reading is
    /// stamped at the moment it was measured — newer than anything still sitting in the ring's own
    /// buffer. Parking the watermark there made the NEXT history drain drop the whole backlog
    /// behind it, in silence. Ending a workout that fell back to the `0x95` live poll runs straight
    /// through here (`endSportSession`), so this is the same loss #241 reports, on the same path.
    /// Deduplication by `(kind, start)` keeps a re-persisted lock a no-op, which is all the cursor
    /// was doing for these readings.
    private func persistLiveReadings(_ samples: [QuantitySample]) {
        guard let localStore, !samples.isEmpty else { return }
        do {
            storedMetricSamples += try localStore.insertLiveReadings(samples).count
        } catch {
            let detail = "live store save failed input=\(samples.count) error=\(error.localizedDescription)"
            observability.recordMetricEvent(source: "persist", detail: detail)
            ringLog.error("persist-live FAILED: \(detail, privacy: .public)")
        }
    }

    /// Record a DAYTIME skin-temp reading for the Trends intraday chart only (`StoredDaytimeTemp`)
    /// — deliberately a SEPARATE table from the nightly `.temperature` path above, so this never
    /// touches the nightly cycle-tracking baseline or Apple Health (#41's guarantee is unchanged).
    private func persistDaytimeTemperature(_ celsius: Double, at time: Date) {
        guard let localStore else { return }
        try? localStore.recordDaytimeTemperature(celsius, at: time)
    }

    /// Staged sleep segments for a sync, but ONLY when the detected block is OVERNIGHT sleep.
    /// A normal daytime "Sync from ring" can drain worn, sedentary daytime epochs (a long meeting,
    /// a movie, an afternoon nap > 1 h); `BulkSleep.stagedSegments` would classify the first still
    /// block > 1 h as sleep, and since this feeds both the persistent Sleep card and the
    /// `StoredSleepSummary` rollup (upserted by start-of-day), a daytime block could be shown as
    /// "last night" and overwrite/supersede the real night — reintroducing the disappearing-sleep
    /// bug through the sync door. Gating to an overnight window (by overlap, never clipping, so the
    /// real night's totals are preserved) means a daytime block yields `[]`, and the card then
    /// falls back to the stored real night. (Adversarial review #1.)
    private func overnightStagedSegments(from records: [BulkRecord],
                                         archive: [BulkRecord]) -> [SleepSegment] {
        // The night-key migration has to precede `personalSleepBaseline`, which is a STORE READ:
        // it compares a `SleepNightKey`-derived day against stored `row.night` values to keep
        // tonight out of its own Deep-HR baseline. Run against an un-migrated table that filter
        // matches nothing, so tonight folds into its own baseline, the Deep/REM bands shift, and the
        // whole hypnogram — plus the sleepScore derived from it — is stored from a contaminated
        // reference. Gating only the WRITE (`saveSleepSummary`) is too late for that.
        localStore?.ensureNightKeyMigrated()
        // Calls `SleepStaging.classify` DIRECTLY rather than `BulkSleep.stagedSegments`, for one
        // reason: the wear gate (#41). Every other consumer of this night — the coarse
        // `BulkSleep.sleepSegments` and the night-scoping `BulkSleep.latestNightRecords` — is
        // handed `wearTemperatureSamples()`, but `stagedSegments` has no `temperatures:` parameter
        // to forward, so the STAGED hypnogram was the one path where an off-wrist/charging block
        // could still be staged as sleep (#194). With no hint and the default epoch the two
        // spellings are otherwise the same call. The samples are re-read here rather than passed
        // in so no future call site can forget them again. `classifyRingNight` takes them as a
        // REQUIRED argument, so deleting it is a compile error rather than a green suite (#199).
        let segs = SleepStaging.classifyRingNight(from: records,
                                                  wearTemperatures: wearTemperatureSamples(),
                                                  baseline: personalSleepBaseline(from: records))
        // A stitched night carries one `inBed` segment PER fragment (sorted by start), so gate on the
        // WHOLE-NIGHT envelope — earliest onset to latest wake — not just the first fragment. Testing
        // `first(where: .inBed)` would judge the night by its earliest fragment's midpoint and wrongly
        // reject (→ drop the whole night) an early-evening-onset night whose first fragment alone has a
        // daytime midpoint. (Adversarial review.)
        let inBeds = segs.filter { $0.stage == .inBed }
        guard let lo = inBeds.map(\.start).min(), let hi = inBeds.map(\.end).max() else { return segs }
        // Pass 1 — HEAD's rule, unchanged. If the envelope is plainly overnight we are done and the
        // correction is never consulted.
        if SleepWindow.isOvernightBlock(start: lo, end: hi) { return segs }
        // Pass 2 — TRUNCATED-NIGHT CORRECTION. A night can reach us as a TAIL only (a missed overnight
        // drain, a re-pair, the ring off the finger for the first half); its late observed midpoint
        // would otherwise lose the whole night.
        //
        // `BulkSleep.latestNightRecords` states the discipline as "only when the plain rule accepted
        // NOTHING", because there it is choosing between competing candidate nights and a corrected
        // one must never outrank a real one. HERE THERE ARE NO COMPETING CANDIDATES: this site is
        // handed ONE already-scoped night and computes ONE `inBed` envelope from it, so "the plain
        // rule accepted nothing" and "the plain rule rejected this envelope" are the same statement —
        // which is why the check is a `guard`-shaped early return rather than a second filter pass.
        // There is nothing for the correction to evict, reorder or clip; the only outcomes are the
        // `[]` this function already returns and the recovered night.
        //
        // Judged against `archive` — the FULL union, NOT `records`. `records` is the night-scoped
        // slice, whose own leading edge says nothing: it is 30 min before the onset for a normal night
        // by construction, so judging against it would misread every night. The union is where the
        // evidence lives — a hole big enough to have held the presumed onset is what proves it was
        // never recorded.
        let onsetIsUnobserved = BulkSleep.onsetIsUnobserved(DateInterval(start: lo, end: max(hi, lo)),
                                                            in: archive)
        return SleepWindow.isOvernightBlock(start: lo, end: hi,
                                            onsetIsUnobserved: onsetIsUnobserved) ? segs : []
    }

    /// The user's rolling deep-sleep HR baseline from recent stored nights (RingConn is believed to key
    /// its staging off multi-day personalized baselines — 🟡 probable, APK RE, see memory
    /// `ringconn-sleep-is-on-device`; we historically used single-night percentiles only). It anchors
    /// the Deep band so a globally-elevated night isn't mislabeled as having normal Deep (see
    /// `SleepStaging.PersonalBaseline`). Uses the recent stored nights (count-bounded, up to 7 — NOT a
    /// strict time window), nil until ≥3 PRIOR nights exist, so early nights stage exactly
    /// as the single-night classifier — and the median is robust to one outlier (fever) night.
    ///
    /// EXCLUDES the night being staged (its start-of-day, derived from the motion block) — exactly as
    /// the skin-temp rolling baseline above does. Without this, a re-sync of the SAME night would fold
    /// tonight's own (already-persisted) deep HR into its own baseline: staging would become
    /// non-idempotent across drains and the baseline would be contaminated by the very night it
    /// reclassifies. Excluding it makes a night's staging depend only on SETTLED prior nights, so it is
    /// deterministic and the Sleep card can't diverge from what was written to Health. (Code review.)
    private func personalSleepBaseline(from records: [BulkRecord]) -> SleepStaging.PersonalBaseline? {
        guard let localStore else { return nil }
        // Keyed the same way the row it must match is keyed (`SleepNightKey`) — start-of-day of the
        // block's START would miss the stored row for any pre-midnight bedtime and let tonight
        // contaminate its own baseline.
        let stagedDay = BulkSleep.mainSleep(from: records)
            .map { SleepNightKey.night(inBedStart: $0.start, inBedEnd: $0.end) }
        // Decision 29: the ring's own nights only (all of them with an empty ownership log).
        let recentDeepHR = LocalStore.ownershipLog().only(.ringConn, (try? localStore.recentSleepSummaries(limit: 8)) ?? [],
                                                         time: \.inBedStart)
            .filter { stagedDay == nil || Calendar.current.startOfDay(for: $0.night) != stagedDay! }
            .prefix(7)
            .map(\.hrDeep)
        return SleepStaging.PersonalBaseline.fromRecentDeepHR(Array(recentDeepHR))
    }

    /// Merge epoch records recovered from a PREVIOUSLY EXPORTED diagnostics file back into the
    /// archive, then re-stage (#188 repair). Returns how many epochs were genuinely new.
    ///
    /// Strictly additive and idempotent: `EpochArchive.merge` dedups by counter, and the follow-up
    /// re-stage goes through the merge-protected `saveSleepSummary`, which can only GROW a stored
    /// night. Importing the same file twice is a no-op.
    ///
    /// This exists because the raw-frame capture taps ABOVE the retention gate — so on any build
    /// where a page was acked-and-discarded, the export still holds bytes the archive never got, and
    /// the ring cannot re-send them (its resume pointer advanced on the ack). The exported file is
    /// the only remaining copy.
    @discardableResult
    func repairFromRecoveredRecords(_ records: [BulkRecord]) -> RepairOutcome {
        guard !records.isEmpty else { return RepairOutcome(added: 0, agedOut: 0, restagedNights: 0) }
        let before = epochArchiveStore.load()
        let beforeCounters = Set(before.map(\.counter))
        let union = epochArchiveStore.merge(records)
        let afterCounters = Set(union.map(\.counter))
        // Count by IDENTITY, not by size delta. `EpochArchive.merge` prunes anything older than 30 h
        // behind its newest record, so a size delta of 0 can mean "already had them" OR "they were
        // all too old to keep" — and the UI would tell a user whose only copy of a night just aged
        // out that nothing was missing (#188 review).
        let added = afterCounters.subtracting(beforeCounters).count
        let agedOut = records.filter { !afterCounters.contains($0.counter) }.count
        var restaged = 0
        if added > 0 {
            // Re-stage the night(s) the recovered records actually belong to. `restageFromArchive`
            // stages only `latestNightRecords`, so repairing an OLDER night would report success and
            // silently change nothing (#188 review).
            restaged = restageNights(covering: records, union: union)
        }
        let detail = "recovered=\(records.count) new=\(added) agedOut=\(agedOut) restaged=\(restaged) union=\(union.count)"
        observability.recordMetricEvent(source: "archive-repair", detail: detail)
        ringLog.notice("repair: \(detail, privacy: .public) (#188)")
        print("[OC] REPAIR \(detail)")
        return RepairOutcome(added: added, agedOut: agedOut, restagedNights: restaged)
    }

    struct RepairOutcome {
        let added: Int
        /// Recovered records the 30 h archive retention refused to keep — genuinely unrecoverable.
        let agedOut: Int
        let restagedNights: Int
    }

    /// Re-stage every distinct night the recovered records touch, not just the archive's latest.
    /// Returns how many stored nights were refreshed. Merge-protected throughout, so this can only
    /// ever GROW a night.
    private func restageNights(covering recovered: [BulkRecord], union: [BulkRecord]) -> Int {
        let temps = wearTemperatureSamples()
        let cal = Calendar.current
        // Bucket the recovered epochs by their OWN calendar day. These are only WINDOW ANCHORS for
        // the slice below — never night keys. Each slice is widened by a full night span and handed
        // to `latestNightRecords`, which re-derives the actual night, and the summary is then filed
        // under `SleepNightKey` by `persistSleepAndSteps`. So a night split across midnight is
        // recovered from either day's anchor and lands on one key either way.
        let touchedDays = Set(recovered.map { cal.startOfDay(for: $0.date()) })
        var restaged = 0
        for day in touchedDays.sorted() {
            // Scope the union to a night-sized window around this day, then stage it exactly as a
            // drain would.
            let lo = day.addingTimeInterval(-SleepEdit.defaultMaxNightSpan)
            let hi = day.addingTimeInterval(24 * 3600)
            let slice = union.filter { $0.date() >= lo && $0.date() <= hi }
            guard !slice.isEmpty else { continue }
            let nightRecords = BulkSleep.latestNightRecords(from: slice, temperatures: temps)
            guard !nightRecords.isEmpty else { continue }
            sleepSegments = BulkSleep.sleepSegments(from: nightRecords, temperatures: temps)
            stagedSegments = overnightStagedSegments(from: nightRecords, archive: slice)
            persistSleepAndSteps(nightRecords: nightRecords, archive: union)
            restaged += 1
        }
        if restaged == 0 { restageFromArchive() }   // fall back to the old behaviour
        return restaged
    }

    /// This ring's identity in the same shape a diagnostics export carries, so a repair import can
    /// refuse a file from a DIFFERENT ring (the archive is per-ring — `EpochArchiveStore(namespace:
    /// peripheral.identifier.uuidString)` — and a foreign merge would be silent and irreversible).
    var sourceRingIdentity: DiagnosticsFrameImport.SourceRing {
        func clean(_ v: String?) -> String? {
            guard let v, !v.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
            return v
        }
        let suffix = clean(firmwareInfo.mac)?.split(separator: ":").last.flatMap {
            $0.count == 2 && UInt8($0, radix: 16) != nil ? $0.uppercased() : nil
        }
        return .init(model: clean(firmwareInfo.modelName),
                     firmware: clean(firmwareInfo.version),
                     macSuffix: suffix)
    }

    /// Mirror this ring's identity into `RingMetadataStore` so an export taken while the ring is
    /// DISCONNECTED can still say which device produced the data. Called wherever `firmwareInfo` gains
    /// a field. Cheap (a few UserDefaults string writes) and the store keeps earlier reads for the same
    /// ring, so calling it on a partially-populated `firmwareInfo` never erases what we already knew.
    /// The MAC is deliberately not passed — see the privacy note on `RingMetadataStore`.
    private func cacheRingMetadata() {
        ringMetadataStore.record(from: firmwareInfo, identifier: peripheral.identifier.uuidString)
    }

    /// Span of archive epochs that plausibly belong to the night anchored on the recorded
    /// onset/wake. THE single source of this value — both the editor sheet (via `SleepCardView`)
    /// and `applySleepEdit`'s validation call it, so the picker's range and the server-side check
    /// can never disagree (#188 fallout).
    func sleepEditDataCoverage(recordedOnset: Date, recordedWake: Date) -> ClosedRange<Date>? {
        SleepEdit.dataCoverage(recordDates: epochArchiveStore.load().map { $0.date() },
                               recordedOnset: recordedOnset, recordedWake: recordedWake)
    }

    /// Apply a manual sleep-time edit (#176, RingConn parity) to a past night. Re-stages that night
    /// from the raw epoch archive and recomputes independent bedtime, sleep-onset, and wake anchors
    /// (`SleepEdit.recompute`: bedtime→onset is awake-in-bed, interior stages are preserved, only an
    /// extension of the asserted sleep window becomes asleep — all NON-DESTRUCTIVE to the ring's
    /// recording), persists the overlay via `LocalStore.applySleepEdit`, then mirrors the result to
    /// Apple Health. Returns the recomputed asleep minutes, or nil if it couldn't run.
    ///
    /// Editing is offered only for the persisted night currently shown by the Sleep card. Archive
    /// records are scoped to that night's edit bounds before staging — the ±3 h parity margin, WIDENED
    /// by the epochs we actually hold (`SleepEdit.dataCoverage`) so a truncated night stays
    /// correctable (#188). Validation always runs against the IMMUTABLE recorded anchors, so repeated
    /// edits cannot walk the limits outward.
    @discardableResult
    func applySleepEdit(night: Date, times: SleepEdit.Times,
                        uiCoverage: ClosedRange<Date>? = nil) async -> Int? {
        guard let store = localStore else { return nil }
        guard let row = try? store.sleepSummary(night: night) else { return nil }

        // Always validate against RING-DERIVED anchors, never the last edited values. This is
        // both a server-side guard (the UI cannot smuggle out-of-range Times) and what prevents
        // re-editing from walking the ±3 h limits farther outward on every Save. The anchors are
        // the WIDENED-recorded view (frozen recorded ∪ fuller keptManualEdit stagings): still
        // ring-derived — a user edit never feeds it — so the no-walking property holds, and it
        // matches the sheet's own anchors (`SleepCardView.makeEditTarget`).
        let clamp = row.sleepEditClampWindow
        let recordedOnset = clamp.sleepOnset > .distantPast
            ? clamp.sleepOnset : clamp.inBedStart
        let recordedWake = clamp.sleepWake > recordedOnset
            ? clamp.sleepWake : clamp.inBedEnd
        // Widen the bounds by the epochs we actually HOLD for this night (#188 fallout): a badly
        // truncated night is otherwise uncorrectable, because ±3 h around a wrong detection cannot
        // reach the real bedtime. Computed HERE from the same pure helper the picker uses, so the
        // UI can never offer a time this validator then rejects.
        // UNION the sheet's snapshot with a live recompute. The picker froze its coverage when the
        // sheet opened; the archive can move underneath it (a drain lands, or 30 h retention prunes)
        // before Save. Validating on the union means we honour exactly what the user was offered
        // AND anything the archive has gained since — never less (#188 review).
        let live = sleepEditDataCoverage(recordedOnset: recordedOnset, recordedWake: recordedWake)
        let coverage: ClosedRange<Date>? = switch (live, uiCoverage) {
        case let (l?, u?): min(l.lowerBound, u.lowerBound)...max(l.upperBound, u.upperBound)
        case let (l?, nil): l
        case let (nil, u?): u
        case (nil, nil): nil
        }
        // A night already edited stays fully selectable (matches the sheet's own bounds).
        let existingEdit: ClosedRange<Date>? = row.sleepEditCurrentWake > row.sleepEditCurrentInBedStart
            ? row.sleepEditCurrentInBedStart...row.sleepEditCurrentWake : nil
        guard SleepEdit.validate(times, recordedOnset: recordedOnset, recordedWake: recordedWake,
                                 minDuration: 30 * 60, dataCoverage: coverage,
                                 existingEdit: existingEdit) == nil else { return nil }

        // An unchanged Save is a no-op. In particular, it must not turn an unedited recorded row
        // into a manual one merely because the same dates were submitted programmatically.
        if SleepEdit.isSamePickerMinute(times.inBedStart, row.sleepEditCurrentInBedStart),
           SleepEdit.isSamePickerMinute(times.sleepOnset, row.sleepEditCurrentOnset),
           SleepEdit.isSamePickerMinute(times.sleepWake, row.sleepEditCurrentWake) {
            return row.asleepMin
        }

        // Scope the archive to THIS stored night before asking the staging model to pick a block.
        // The 30 h archive can contain two nights; calling `latestNightRecords` on the whole union
        // silently edits the newer one while persisting the result under the requested row's key.
        //
        // ⚠️ THE 2026-08-27 TRUNCATION CEILING WIDENS `editBounds.latest` BY UP TO 5 h ON A SHORT
        // NIGHT, AND THAT CANNOT WIDEN THIS SCOPE. Checked rather than assumed, because a wider scope
        // would touch the anchor-eviction hazard. The band the ceiling adds is
        // `(max(recordedWake + 6 h, coverage.upperBound), recordedOnset − 3 h + maxNightSpan]`, and
        // its whole length sits INSIDE the window `SleepEdit.dataCoverage` searches (which runs to
        // `recordedOnset + maxNightSpan`, three hours later still). `coverage.upperBound` is the last
        // record that search found, so a record inside the band would have to be both later than the
        // last record found and inside the window that found it. There is none — and if `coverage` is
        // nil the search found nothing in that window at all, so the band is empty for the same
        // reason. `scopedArchive` is therefore unchanged record-for-record: the ceiling only widens a
        // filter over empty ground. (One residual, pre-existing and unrelated to the ceiling: `live`
        // is computed from an earlier `epochArchiveStore.load()` than the filter below, so a drain
        // landing between the two is seen by the filter and not by the bounds. Identical on master.)
        let editBounds = SleepEdit.bounds(recordedOnset: recordedOnset, recordedWake: recordedWake,
                                          dataCoverage: coverage, existingEdit: existingEdit)
        let archiveMargin: TimeInterval = 30 * 60
        let scopedArchive = epochArchiveStore.load().filter { record in
            let date = record.date()
            return date >= editBounds.earliest.addingTimeInterval(-archiveMargin)
                && date <= editBounds.latest.addingTimeInterval(archiveMargin)
        }
        // `declinesStaleRemnant: false` (decision 120i(4)): the edit keeps the base it always got. The
        // scope is cut around ONE stored night, and the 120c backstop would hand `recompute` nothing.
        let nightRecords = BulkSleep.latestNightRecords(from: scopedArchive,
                                                        temperatures: wearTemperatureSamples(),
                                                        declinesStaleRemnant: false)
        let base = overnightStagedSegments(from: nightRecords, archive: scopedArchive)

        // WHICH MINUTES THE RING ACTUALLY RECORDED — the input `recompute` never had.
        //
        // Built from the WHOLE archive, not `scopedArchive` and not `nightRecords`. That is the most
        // generous reading available to us: every minute this marks unmeasured is unmeasured under
        // the app's own best case, so a caveat can never be an artifact of the scoping above. Pass
        // `nil` here to restore master byte-for-byte.
        //
        // ⚠️ THE ARCHIVE IS A ~30-HOUR ROLLING WINDOW, AND `recompute` KNOWS IT. It runs this through
        // `MeasuredCoverage.trusted(for:)`, which refuses to judge a window the archive holds no
        // record for at all and treats ground older than the oldest surviving record as UNKNOWN
        // rather than empty. Without that, editing a fully-recorded night two days later published
        // 0.0 asleep minutes to Apple Health in place of 403.0 — retention read as absence. Handing
        // the raw set to a coverage test is therefore not a neutral act; only the guarded read is.
        //
        // 🟢 What it buys, measured on the tester night this exists for (R2_2026-08-18): the same
        // 403-minute headline is still displayed — the user asserted it and an assertion wins for
        // display — but 241.4 of those minutes are now tagged `.asserted` over a 4 h hole holding
        // 2 of ~98 expected epochs, so they stay out of the stage minutes, out of efficiency and
        // out of the score.
        // ⚠️ NOT out of Apple Health — that clause was true until the 2026-08-24 reversal and is
        // the one place a reader is most likely to look. Those 241.4 minutes now DO reach Health,
        // written as sleep and tagged `HKMetadataKeyWasUserEntered` so the sample carries its own
        // provenance rather than being silently dropped (see `SleepHealthPublication`). The label
        // is what keeps the claim honest now; the withholding no longer is.
        let coverageOfRecord = MeasuredCoverage(records: epochArchiveStore.load())
        let segments = SleepEdit.recompute(baseSegments: base, times: times,
                                           coverage: coverageOfRecord)
        guard !segments.isEmpty else { return nil }
        let summary = SleepStaging.summary(segments)
        // The recomputed segments go in with the recomputed minutes so the stored timeline always
        // matches the stored totals for an edited night too.
        guard (try? store.applySleepEdit(night: night, times: times, summary: summary,
                                         hypnogram: segments)) == true else { return nil }

        if HealthKitWriter.isAvailable {
            // Mirror the EDITED night to Apple Health by delete-then-rewrite (see
            // `reconcileEditedNightSleep`): an extension adds the new sleep, and — the accuracy fix —
            // a TRIM deletes the sleep this app previously wrote outside the edited window, so Health
            // matches what the app shows instead of keeping the old, wider night.
            await HealthKitWriter().reconcileEditedNightSleep(
                local: store, night: night, times: times, editedSegments: segments)
        }
        return summary.minutes.asleep
    }

    /// Persist the latest night's sleep summary + today's step count so the dashboard
    /// shows them OFFLINE after disconnect. Both UPSERT by day (no duplicates) and bypass
    /// the cumulative-counter `ingest` path entirely — the SyncCursor is untouched.
    /// Persist the night's summary + extras. `nightRecords` is the stitched, night-scoped union the
    /// staging came from, so the per-stage HR / movement / stress / resting HR / Sleep Score are
    /// computed over the WHOLE night — not just the final drained slice (which on a multi-drain night
    /// would skew every derived metric). Naps are judged over the whole archive (`persistNaps`).
    private func persistSleepAndSteps(nightRecords: [BulkRecord], archive: [BulkRecord]) {
        let start = stagedSegments.map(\.start).min()
        let end = stagedSegments.map(\.end).max()
        stagedEpochCoverage = Self.epochCoverage(of: stagedSegments, archive: archive)
        guard let localStore else { return }
        // Migrate BEFORE the reads, not just before the write. `computeSleepExtras` and
        // `personalSleepBaseline` both compare a `SleepNightKey`-derived day against STORED row keys
        // to exclude tonight from its own baseline; on the one launch where the migration runs, doing
        // it inside `saveSleepSummary` would leave those reads comparing a new-scheme key against
        // old-scheme rows — folding tonight into its own skin-temp and deep-HR baselines while
        // excluding the genuine previous night. That night's score is stored, so it sticks.
        let nightKeyReady = localStore.ensureNightKeyMigrated()
        if !nightKeyReady {
            ringLog.error("sleep: night-key migration pending — deferring the night summary (naps still persist)")
        }
        // #204 — every path out of this function now names itself. Before, three of the four ways to
        // store nothing were silent (the `try?` below swallowed the migration throw outright), so the
        // only signal a tester's export carried was `sleepCommitted: true`, which meant "the stage
        // path ran" and was reported on drain after drain for a night that had NO stored row.
        var outcome: SleepPersistOutcome = nightKeyReady ? .noStagedSegments : .deferredNightKeyMigration
        // ⚠️ The deferral covers the NIGHT only. `persistNaps` below still runs; it judges the 30 h
        // archive (decision 69), so a nap is judged again on every later pass, like the night.
        if nightKeyReady, let start, let end {
            let summary = SleepStaging.summary(stagedSegments)
            // Real sleep-window clock times (segments carry the dates; Summary doesn't) — so a
            // night-temp window aligns to actual onset/wake, not midnight. The upsert key is
            // `SleepNightKey` — the start of the day the block ENDS on. It used to be `start`,
            // which aliased two consecutive nights onto one key whenever bedtime crossed midnight
            // in opposite directions (00:13 one night, 23:56 the next) and silently discarded the
            // second. See SleepNightKey for the byte-exact device case.
            // `start` is the in-bed window start — which the bedtime widen (SleepStaging) may have
            // moved earlier over a measured awake-in-bed lead-in. So the extras below (temp/stress
            // window, movement timeline, per-stage HR) intentionally span that recovered pre-onset
            // awake-in-bed stretch; it is credited to awake, not sleep (onset/wake are unchanged).
            // Actual sleep onset/wake (first…last asleep epoch) — narrower than the in-bed window by
            // the sleep latency, so the card can show "fell asleep at X" instead of conflating it with
            // bedtime. nil → unknown (no asleep block); persisted as distantPast and the card falls back.
            let sleep = SleepStaging.sleepWindow(stagedSegments)
            var extras = computeSleepExtras(summary: summary, start: start, end: end,
                                            store: localStore, records: nightRecords)
            // Persist the timeline the stage MINUTES were just rolled up from, in the same call — the
            // minutes alone can't be un-summed, so an export could otherwise say how much deep sleep
            // there was but never when. Travelling in `extras` is what keeps the two writes atomic.
            extras.hypnogram = stagedSegments
            extras.epochCoverage = stagedEpochCoverage
            let nightKey = SleepNightKey.night(inBedStart: start, inBedEnd: end)
            do {
                outcome = try localStore.saveSleepSummary(
                    summary, night: nightKey, inBedStart: start, inBedEnd: end,
                    sleepOnset: sleep?.onset ?? .distantPast,
                    sleepWake: sleep?.wake ?? .distantPast,
                    extras: extras)
            } catch {
                // NOT swallowed any more. A throw here is the branch that produced a wearer with no
                // persisted sleep history at all — nothing to mirror to Health, nothing to survive a
                // relaunch — while naps kept landing and the card kept showing a live-staged night.
                outcome = .failed
                ringLog.error("sleep: saveSleepSummary THREW — \(String(describing: error), privacy: .public)")
            }
        }
        lastSleepPersistOutcome = outcome
        let detail = "outcome=\(outcome.rawValue) staged=\(stagedSegments.count) wroteRow=\(outcome.wroteRow) nightIsStored=\(outcome.nightIsStored)"
        observability.recordMetricEvent(source: "sleep-persist", detail: detail)
        if outcome.isSilentLoss {
            ringLog.error("sleep: NO stored night for this staging — \(detail, privacy: .public) (#204)")
        } else {
            ringLog.notice("sleep-persist: \(detail, privacy: .public)")
        }
        // Naps are detected over the archive (independent of the overnight gate) so a daytime-only
        // sync still records them, never folded into the main night (#76, decision 69).
        persistNaps(store: localStore)
        // A PREVIOUSLY EDITED night may have been scored against a SHORTER archive than the one we
        // now hold — see below. Runs here because this is the one function every commit path and
        // every re-stage passes through, and it is the moment the archive is at its widest.
        rederiveEditedNightProvenance(store: localStore)
        // Steps are accumulated live in didUpdateValue (addDailySteps) — nothing to do here.
    }

    /// Re-score any manually-edited night whose provenance was decided when the archive was shorter
    /// than it is now, and queue the Apple Health rewrite.
    ///
    /// 🟢 THE CASE (2026-08-24, Gen 2 Air FR04.009): she saved a corrected wake at 06:50 while the
    /// newest archived record was 02:42:47, so everything after it was labelled `.asserted` — a
    /// PROVEN hole. Nine more records covering 02:48:53 → 03:11:23 arrived on the 04:53Z / 04:59Z /
    /// 05:08Z drains, so 1350 s of that "proven hole" was measurable data within the hour, and
    /// nothing in the app ever went back to look.
    ///
    /// Built from the WHOLE archive and passed RAW — not `MeasuredCoverage.trusted(for:)`. The guard
    /// exists to stop retention being read as ABSENCE; this pass reads PRESENCE only (records exist
    /// here now), and retention can delete records but cannot invent them. `upgraded` cannot express
    /// a shrink, so the 403-asleep-minutes-to-0.0 failure the guard was written for is unreachable
    /// through it.
    private func rederiveEditedNightProvenance(store: LocalStore) {
        let archive = epochArchiveStore.load()
        guard !archive.isEmpty else { return }
        guard let changed = try? store.rederiveEditedNightProvenance(
            coverage: MeasuredCoverage(records: archive)), !changed.isEmpty else { return }
        for change in changed {
            // The night KEY only (a start-of-day stamp), never a clock time — this line goes to the
            // system log, where the rest of the sleep breadcrumbs keep the same coarse granularity.
            ringLog.notice("""
                sleep-provenance: re-derived night \
                \(change.night.timeIntervalSince1970, privacy: .public) — \
                \(Int(change.upgradedAsleepSeconds.rounded()), privacy: .public) s of asserted sleep \
                now has records under it (Health rewrite queued)
                """)
        }
    }

    /// Compute the Wave-1 sleep analytics for the night being persisted (#69/#70/#71): nightly
    /// skin-temp mean + rolling-baseline offset, the 6-factor composite Sleep Score, overnight
    /// stress from sleep-window RMSSD, per-stage average HR, and the movement timeline. All from
    /// already-decoded data; values are estimates (labeled as such in the UI).
    private func computeSleepExtras(summary: SleepStaging.Summary, start: Date, end: Date,
                                    store: LocalStore, records: [BulkRecord]) -> LocalStore.SleepNightExtras {
        var extras = LocalStore.SleepNightExtras()
        let window = DateInterval(start: start, end: max(end, start))

        // Skin temp (#69): nightly mean from the persisted worn overnight readings.
        // Keeps the TIMESTAMPS rather than mapping straight to `.value`: the gate is about how much
        // of the night's circadian curve was actually sampled, and a bare `[Double]` cannot express
        // that (see `SkinTempBaseline.minNightlyCoverage`). Passing values alone silently degrades
        // the gate to a count, which measurement showed is nearly a no-op.
        let tempSamples = ((try? store.samples(kind: .temperature, from: start, to: end)) ?? [])
            .map { TemperatureSample(time: $0.start, celsius: $0.value) }
        // Take the VERDICT, not just the number: a coverage rejection must be able to clear a stale
        // stored mean, and a `Double?` cannot say whether nil means "didn't look" or "looked and
        // rejected" (see `SkinTempBaseline.NightlyVerdict` and `LocalStore.applyExtras`).
        var nightlyTemp: Double?
        switch SkinTempBaseline.nightlyVerdict(samples: tempSamples, in: window) {
        case let .published(mean):
            nightlyTemp = mean
            extras.skinTempC = mean
        case .notMeasured:
            nightlyTemp = nil
        case let .rejectedCoverage(cov):
            nightlyTemp = nil
            extras.skinTempWithheld = true
            // The IN-WINDOW count — the one the verdict was computed on. `tempSamples` is already
            // window-scoped by the fetch above so these agree today, but a log line whose only job is
            // to explain a withhold must name the number the decision actually used.
            let judged = tempSamples.filter { window.contains($0.time) }.count
            ringLog.notice("skin-temp: night \(start.timeIntervalSince1970, privacy: .public) withheld — \(judged, privacy: .public) readings covered \(Int((cov * 100).rounded()), privacy: .public)% of the window (floor \(Int((SkinTempBaseline.minNightlyCoverage * 100).rounded()), privacy: .public)%)")
        }

        // Rolling baseline from PRIOR nights (exclude tonight's day), for the composite temp factor.
        // Keyed with `SleepNightKey` because the comparison below is against STORED ROW KEYS —
        // start-of-day of the block's start would, for a pre-midnight bedtime, fail to exclude
        // tonight's own row (folding tonight into its own baseline) AND wrongly exclude the genuine
        // previous night. That double error makes the stored sleepScore differ between the first
        // drain and a re-stage, which is exactly the non-idempotence `personalSleepBaseline`'s doc
        // says this exclusion exists to prevent.
        let tonightDay = SleepNightKey.night(inBedStart: start, inBedEnd: end)
        // Decision 29: the ring's own nights only (all of them with an empty ownership log).
        let priorNights: [SkinTempBaseline.NightlyTemp] = LocalStore.ownershipLog()
            .only(.ringConn, (try? store.recentSleepSummaries(limit: 40)) ?? [], time: \.inBedStart)
            .filter { $0.skinTempC > 0 && Calendar.current.startOfDay(for: $0.night) != tonightDay }
            .map { SkinTempBaseline.NightlyTemp(night: $0.night, celsius: $0.skinTempC) }
        let baseline = SkinTempBaseline.baseline(priorNights: priorNights)
        let tempOffset = (nightlyTemp != nil && baseline != nil) ? nightlyTemp! - baseline! : nil

        // Per-stage HR + movement (#70).
        let hrByStage = SleepDetailMetrics.averageHRByStage(records: records, segments: stagedSegments)
        extras.hrByStage = hrByStage
        extras.movementLevels = SleepDetailMetrics.movementSummary(records: records, in: window).levels

        // Overnight stress (#71): median sleep-window RMSSD → band score.
        let rmssd = records.filter { window.contains($0.date()) }.compactMap { $0.hrvRMSSD }
        if let stress = SleepStress.overnightScore(rmssd: rmssd) { extras.stressScore = stress }

        // Resting/asleep HR for the composite HR factor (sleep mean → low-activity floor).
        let nightHR = records.compactMap { r -> HRSample? in
            guard let hr = r.heartRate else { return nil }
            let t = r.date()
            return HRSample(bpm: hr, start: t, end: t)
        }
        let restingHR = RestingHR.value(hr: nightHR, sleep: stagedSegments)

        // Composite 0–100 Sleep Score (#70), with the factors it was made of from the same call: the
        // resting HR above comes from raw records that are not kept, so this is the only moment the
        // breakdown behind the badge can be recorded exactly (`SleepScoreFactors`).
        let scored = SleepScoreFactors.scored(.init(
            totalAsleep: summary.totalAsleep, timeAwake: summary.awake, efficiency: summary.efficiency,
            deep: summary.deep, light: summary.light, rem: summary.rem,
            restingHR: restingHR, tempOffsetC: tempOffset), producer: .ring)
        extras.sleepScore = scored.score
        extras.scoreFactors = scored
        return extras
    }

    /// Detect daytime naps and persist them (#76), judged over the epoch archive (decision 69).
    private func persistNaps(store: LocalStore) {
        Self.persistNaps(archiveStore: epochArchiveStore, bulkRecords: bulkRecords,
                         rehydrated: rehydratedCounters, temperatures: wearTemperatureSamples(), store: store)
    }

    /// What the session's pass judges: the PERSISTED archive (the store `restageFromArchive` loads),
    /// and this drain's own pulled records (`bulkRecords` minus re-hydrated counters). Takes the
    /// archive store itself, not records, so the wrapper above cannot feed it the drain slice as the
    /// archive, and a test can drive the same wiring.
    static func persistNaps(archiveStore: EpochArchiveStore, bulkRecords: [BulkRecord], rehydrated: Set<UInt32>,
                            temperatures: [TemperatureSample], store: LocalStore) {
        persistNaps(archive: archiveStore.load(),
                    drained: bulkRecords.filter { !rehydrated.contains($0.counter) },
                    temperatures: temperatures, store: store)
    }

    /// The ring's nap pass (#76, decision 69), static so it is testable without a peripheral.
    ///
    /// Judged over the retained archive union, the same source `restageFromArchive` stages from, not
    /// one drain's slice: by day the ring drains about hourly and pages also arrive as orphan banks,
    /// so a nap reached the phone in pieces, each judged alone, and a piece under 15 min could never
    /// be a nap and was never looked at again (#307). `drained` is this pass's own slice, minus
    /// re-hydrated counters; it adds only what retention already dropped. Only OVERNIGHT sleep blocks
    /// exclude naps (`NapDetection.ringNaps`): the archive holds up to two nights, and on one
    /// daytime drain the longest still block is the nap itself. The wear gate (#41) drops
    /// off-wrist/charging stillness the same way the night does.
    static func persistNaps(archive: [BulkRecord], drained: [BulkRecord],
                            temperatures: [TemperatureSample], store: LocalStore) {
        let input = NapDetection.ringNapInput(archive: archive, drained: drained)
        let naps = NapDetection.ringNaps(from: input, temperatures: temperatures)
        for nap in naps {
            // Don't re-add a detected nap that overlaps a MANUAL nap (user-added/edited): the manual
            // one is authoritative and may sit at a different start key, so saveNap's same-start
            // preservation alone wouldn't catch it.
            let dayStart = Calendar.current.startOfDay(for: nap.start)
            let dayEnd = Calendar.current.date(byAdding: .day, value: 1, to: dayStart) ?? dayStart
            let manualOverlap = ((try? store.naps(from: dayStart, to: dayEnd)) ?? [])
                .contains { ($0.isManuallyEdited || $0.isManuallyAdded)
                    && nap.start < $0.effectiveEnd && nap.end > $0.effectiveStart }
            if manualOverlap { continue }
            try? store.saveNap(start: nap.start, end: nap.end,
                               asleepMin: Int((nap.asleep / 60).rounded()),
                               isLongNap: nap.isLongNap,
                               segments: nap.segments)
        }
    }

    // MARK: Step counter state (cross-session, #34)
    //
    // The ring's onboard step field (descriptor [4:6]) is the ring's CURRENT DAY total. To avoid
    // double-counting while connected we persist the last raw value AND the day it was seen in
    // UserDefaults, then fold repeated same-day reads into deltas. Crucially, once the day changes
    // the next raw value is already "today so far" and must be credited in full so an afternoon
    // reconnect still recovers the morning's steps. The per-day TOTAL lives in StoredDaily via
    // addDailySteps.

    // Per-ring (#multi-ring): namespaced by the ring's CoreBluetooth identifier so a second ring's
    // onboard counter is never diffed against the first ring's baseline (which would yield garbage
    // step deltas on a ring switch). `deviceKey` is the same id RingScanner remembers and migrates
    // the legacy un-namespaced state onto.
    private var deviceKey: String { peripheral.identifier.uuidString }
    private var lastRawStepsKey: String { "steps.lastRawValue.\(deviceKey)" }    // Int: last raw [4:6] counter
    private var lastRawStepsDayKey: String { "steps.lastRawDay.\(deviceKey)" }   // Date: start-of-day it was observed
    private var lastStepSampleAtKey: String { "steps.lastSampleAt.\(deviceKey)" } // Date: wall-clock of that reading

    /// The last raw reading we recorded, per ring: the raw counter (read as an object so a
    /// legitimate 0 is distinguishable from "unset"), the start-of-day it was observed on (for
    /// midnight-rollover detection), and its wall-clock time, which is the window START for the
    /// NEXT timestamped step delta (#steps-history) so a steady stream of same-day descriptor
    /// reads produces narrow, accurately-timed snapshots. All nil before the first reading.
    private var persistedStepBaseline: StepBaseline {
        let d = UserDefaults.standard
        return StepBaseline(raw: d.object(forKey: lastRawStepsKey) as? Int,
                            day: d.object(forKey: lastRawStepsDayKey) as? Date,
                            sampleAt: d.object(forKey: lastStepSampleAtKey) as? Date)
    }
    private func persistStepBaseline(_ b: StepBaseline) {
        UserDefaults.standard.set(b.raw, forKey: lastRawStepsKey)
        UserDefaults.standard.set(b.day, forKey: lastRawStepsDayKey)
        UserDefaults.standard.set(b.sampleAt, forKey: lastStepSampleAtKey)
    }

    /// Start (or switch) live monitoring in a single mode. Guarantees only one metric
    /// reads at a time: switching to a mode puts the ring in `06 01`/`06 02`, so frames
    /// for the other metric stop arriving.
    ///
    /// - `userInitiated`: a real Measure tap. When already live in the SAME mode it re-arms a
    ///   fresh poll (#45 B) — without this, tapping Measure on a stalled stream was a silent
    ///   no-op. The periodic auto-measure passes `false` so it never disturbs a converging read.
    /// - `quickLiveRead`: prompt live-read entry (the default for foreground/auto). The overnight
    ///   background capture passes `false` for the full sleep drain (see `startLiveMonitoring`).
    func startMonitoring(mode: LiveMode, userInitiated: Bool = true, quickLiveRead: Bool = true) {
        // Ownership decision lives in a pure, test-locked model (`LiveMeasureOwnership`) so the
        // "don't fight the current owner" contract can't silently regress (#125).
        let action = LiveMeasureOwnership.decide(monitoring: monitoring,
                                                 userInitiated: userInitiated,
                                                 userMeasuring: userMeasuring,
                                                 workoutHolding: workoutHolding,
                                                 sameMode: liveMode == mode)
        switch action {
        case .takeover:
            // Promote an auto/background live read into an explicit user measurement so the
            // progress/failure UX and deadline belong to the tap instead of the previous owner.
            autoMeasuring = false
            stopLiveMonitoring(scheduleStatusRefresh: false)
            liveMode = mode
            userMeasuring = true
            userMeasureFailed = false
            userMeasureFailedMessage = nil
            startLiveMonitoring(quickLiveRead: quickLiveRead, clearStaleValue: true)
        case .rearm:
            rearmUserMeasure()   // re-poll on demand; auto leaves it alone
        case .ignore:
            break                // auto refresh in the same mode — don't disturb a converging read
        case .switchMode(let armDeadline):
            // `armDeadline` is set iff the switch is user-initiated, so it doubles as the stale-clear
            // signal: a user switch drops the target mode's prior lock (#125), an auto switch keeps
            // its last value on screen until the new one re-locks.
            setLiveMode(mode, clearStaleValue: armDeadline)
            // `userMeasuring` is already true when the switch is user-initiated (a user tap only
            // reaches here having skipped the takeover branch, which falls through only when a user
            // measurement was already in flight). Just re-arm the deadline for the new mode (#125).
            if armDeadline { armUserMeasureDeadline() }
        case .start(let clearStale):
            liveMode = mode
            // User-initiated: arm the timeout UX state so the poll loop can self-terminate (#55).
            if userInitiated {
                userMeasuring = true
                userMeasureFailed = false
                userMeasureFailedMessage = nil
            }
            startLiveMonitoring(quickLiveRead: quickLiveRead, clearStaleValue: clearStale)
        }
    }

    /// Take exclusive ownership of the live-HR link for a workout, then start a fresh HR cycle the
    /// workout owns. Fixes the contention where a workout begun while the ring was already
    /// monitoring (a periodic auto-measure, or a lingering Measure) would RIDE that foreign cycle —
    /// which then tears itself down (`stopLiveMonitoring`) on lock/timeout, silently killing the
    /// workout's HR for the rest of the session. We:
    ///   1. set `workoutHolding` so `idleForAutoMeasure` is false → auto-measure won't start while
    ///      the workout runs (and can't grab the link between our stop+start below), and
    ///   2. clear `autoMeasuring` so a concurrent `autoMeasureOnce` awaiting its lock can't call
    ///      `stopLiveMonitoring()` on our cycle when it wakes (its teardown is gated on that flag),
    ///   3. drop any foreign cycle and start our OWN — `monitoringStartedAt` resets to now.
    /// `@MainActor` makes this run atomically relative to the auto-measure task's await points.
    func beginWorkoutHR() {
        workoutHolding = true
        autoMeasuring = false
        if monitoring { stopLiveMonitoring() }   // drop any auto/user-measure cycle we'd otherwise ride
        startMonitoring(mode: .hr, userInitiated: false, quickLiveRead: true)   // fresh, workout-owned cycle
    }

    /// Release the workout's hold and stop its live cycle. Auto-measure resumes on its own cadence.
    func endWorkoutHR() {
        workoutHolding = false
        stopLiveMonitoring()
    }

    // MARK: - Native sport / workout mode (#90)

    /// True while a native workout is running (SportStart..SportStop), during which the ring
    /// pushes `0x4e` HR+steps frames (~10 s) instead of answering the `0x95` live-HR poll.
    private(set) var sportSessionActive = false
    /// Ring-counted steps during the current/last native workout (Σ of `0x4e` byte[6], #90).
    private(set) var sportSteps = 0
    /// Ring cursors of every `0x4e` frame this session received in the current sport session — the
    /// live frames whose steps `sportSteps` already summed. A manual workout uses them to decide which
    /// buffered `0x4d` records it may still add (`WorkoutBufferedSportFill`, review 2026-09-28).
    private(set) var sportFrameCursors: Set<UInt32> = []
    /// True for the WHOLE workout (`beginSportSession`..`endSportSession`), whether HR is coming from
    /// the native `0x4e` sport stream OR the `0x15` live-poll fallback below. `collectHRSnapshot`
    /// gates on THIS (not `sportSessionActive`) so the workout keeps recording HR after a fallback.
    private(set) var workoutHRActive = false
    /// Set true once the ring streams its FIRST `0x4e` frame this session — stops the SportStart
    /// retry watchdog. Cleared at each `beginSportSession`.
    private var sportGotFirstFrame = false
    /// True once the ring proved it won't stream `0x4e` and we switched the workout to the `0x95`
    /// live-HR poll. `endSportSession` tears that poll down.
    private(set) var sportUsingLivePollFallback = false
    /// Timestamp of the most recent `0x4e` sport frame (any frame, even a warm-up one). The
    /// whole-session watchdog falls back to the live-HR poll if the stream STALLS after starting —
    /// the ring streaming one frame then going silent must not leave the workout HR-less (#90).
    private var lastSportFrameAt: Date?
    /// Set by the `0x86` handler when the ring REJECTS a `0x06`-family command (`86 <err> …`, err≠0).
    /// The enter loop resets it before each SportStart and bails to the fallback the instant a `86 fd`
    /// comes back — on-device the ring rejects SportStart outright (86 fd 7b, even 13 s after `06 00`),
    /// so waiting the full retry budget just delays real HR. `86 00 86` (accept) leaves it false.
    private var sportStartRejected = false
    /// Set by the `0x86` handler when the ring ACCEPTS a `0x06`-family command (`86 00 86`). Ground
    /// truth (yoga snoop 2026-07-09): the ring answers `06 03` with its accept/reject verdict in
    /// ~0.4 s, THEN an accepted start streams its first `0x4e` ~12–13 s later (fresh snoop: ~12.6 s
    /// after the `86 00` accept). So the enter loop watches
    /// this to tell "accepted, waiting for the stream" from "ignored (no `86` — the ring wasn't idle)"
    /// and stop burning the whole stream-watch window on a `06 03` that never landed (#174).
    private var sportStartAccepted = false
    /// The SportStart-with-retry watchdog task (re-sends SportStart until the ring starts streaming,
    /// then falls back to the live-HR poll if it never does).
    private var sportStartTask: Task<Void, Never>?
    /// Wall-clock when the current sport-enter reach-idle sequence began. `awaitIdleDescriptor` only
    /// trusts a descriptor mode reading stamped at/after this, so a STALE pre-live-HR "idle" can't be
    /// mistaken for the ring having returned to idle now (#174).
    private var reachIdleStartedAt = Date.distantPast

    // Sport-enter reach-idle bounds (#174). The old reach-idle reused the FULL history drain and was
    // SKIPPED entirely when a sync was already running; the fast path below reaches idle without a drain
    // when the ring is idle / auto-reverts, and awaits (never skips) an in-flight sync, so the common
    // case starts in ~10–15 s. A genuinely non-idle ring with a real backlog still falls back to the
    // full lossless drain (correct: it syncs the un-synced night) rather than risk losing epochs.
    /// Overall wall-clock budget for the reach-idle WAITS (in-flight-sync + fast-path descriptor probe)
    /// before we give up the fast path. The lossless recovery drain runs to its own natural end.
    private static let sportReachIdleBudget: TimeInterval = 18
    /// How long the sport-enter prime will WAIT for its all-day drain before starting the workout
    /// anyway. The drain itself is never shortened — it runs to its natural end and keeps `syncTask`,
    /// which routes the retry loop to the (lossless) live-poll fallback. Matched to
    /// `sportReachIdleBudget` because it is the same kind of budget: the most a workout start may
    /// spend waiting on the link before the user gets a heart rate. (#188 follow-up: `drainChannel`
    /// can now legitimately run several times longer than the old fixed cap.)
    private static let sportPrimeDrainBudget: TimeInterval = 18
    /// Fast-path descriptor-probe window when the ring was already idle (no live poll running): give
    /// the `0x10`/`0x87` mode byte a moment to confirm idle before `06 03`. Also the post-drain confirm.
    private static let sportFastPathIdle: TimeInterval = 5
    /// Fast-path window when we JUST stopped a live-HR poll (ring is in live-HR, unlikely to be idle):
    /// a brief probe still captures how fast — if at all — the ring auto-reverts to idle, then we go
    /// straight to the full drain-to-idle.
    private static let sportFastPathAfterLive: TimeInterval = 2
    /// After an ACCEPTED `06 03` (`86 00 86`), how long to wait for the ring's first `0x4e` stream
    /// frame (ground truth ~12–13 s — fresh snoop: first `0x4e` ~12.6 s after the `86 00` accept).
    /// Separate from the reach-idle budget — once accepted, the ring is idle and streaming is just a
    /// matter of time. 18 s clears the observed 12.6 s with margin and stays under the 35 s stall
    /// watchdog; 14 s left only ~1.4 s and could bail to the poll before the stream even started.
    private static let sportFirstFrameWait: TimeInterval = 18
    /// How many times to (re-)send `06 03` before giving up on native sport and falling back to the
    /// `0x95` live-HR poll. GROUND TRUTH (official-app Android snoop, `fresh_decoded.txt` L389–401):
    /// the app fires `06 03`, and when the ring does NOT accept it (no `86`, or a `86 fd` "not ready")
    /// it simply RE-SENDS the identical `06 03` ~5 s later — NO history drain, no mode dance — until
    /// the ring answers `86 00` and streams `0x4e`. The app got its accept on the SECOND send. Our old
    /// path ran a full ~24 s history drain between the two attempts, which is slow AND counter-
    /// productive (the drain is itself a sync, and a `06 03` fired right after a sync is rejected again
    /// — device-confirmed `86 fd` on BOTH attempts, 2026-07-11 15:14). So we re-send patiently instead.
    private static let sportStartMaxAttempts = 5
    /// Gap between app-faithful `06 03` re-sends. Ground truth ~5 s (the ring accepted the app's 2nd
    /// send 5.4 s after the 1st). Kept under `sportFirstFrameWait` so a late accept still catches its
    /// stream within the same enter sequence.
    private static let sportStartRetryGap: TimeInterval = 4

    /// The ring's work-mode as reported by the most recent `0x10`/`0x87` descriptor byte[2]:
    /// `0x02`/`0x03` idle, `0x04` on charger, `0x06` sport active (others, e.g. a live-read mode,
    /// unenumerated). Drives the sport-enter fast path — `06 03` is accepted only from idle (#174).
    private var lastDescriptorMode: UInt8?
    /// When `lastDescriptorMode` was last set — used to reject stale idle readings (#174).
    private var lastDescriptorModeAt = Date.distantPast

    /// `0x02`/`0x03` are the ring work-modes `06 03` SportStart is accepted from (yoga snoop
    /// 2026-07-09: descriptor mode `0x03` → `06 03` → `86 00 86`). `0x04` is on-charger, `0x06` sport.
    private static func isIdleMode(_ mode: UInt8) -> Bool { mode == 0x02 || mode == 0x03 }

    /// Outcome of one `06 03` SportStart attempt (#174). `rejected`/`ignored` are both RETRY-ABLE — the
    /// caller re-sends the identical `06 03` (the official app's recovery, `fresh_decoded.txt` L389–401);
    /// only `silentAccept` (accepted but never streamed) is terminal-for-this-link → poll fallback.
    private enum SportStartResult: Equatable {
        case streaming     // a 0x4e frame arrived — native sport HR is live
        case rejected      // `86 fd …` — the ring answered "not ready"; a patient re-send usually clears it
        case ignored       // no `86` verdict at all — the command was dropped (ring busy); re-send
        case silentAccept  // `86 00 86` but no 0x4e stream materialised within the wait
    }

    /// Enter the ring's native workout mode for `typeByte` (`WorkoutSportType.firmwareByte`). The
    /// ring then STREAMS `0x4e` HR+steps frames unsolicited — the `0x4e` handler acks each, routes
    /// HR into `liveHR`/`liveHRAt` (so the workout's existing HR pipeline + live UI pick it up), and
    /// sums steps into `sportSteps`. If the ring never streams `0x4e` (or the stream stalls), the
    /// watchdog falls back to the `0x95` live-HR poll (`fallBackToLivePoll`) so the workout still
    /// records HR; `workoutHRActive` (not `sportSessionActive`) is what keeps `collectHRSnapshot`
    /// recording across that switch.
    func beginSportSession(typeByte: UInt8) {
        // A workout now owns the ring: kill any pending stranded-sport clear before it can fire.
        // The task re-checks these flags each tick, but cancelling here closes the window between
        // its check and its write — the only way `clearStrandedSportModeIfNeeded` could ever cut a
        // real workout short.
        strandedSportClearTask?.cancel(); strandedSportClearTask = nil
        strandedSportClearedThisConnection = true
        sportSessionActive = true
        workoutHRActive = true   // records HR for the whole workout (0x4e stream OR live-poll fallback)
        // Take the shared "a workout owns the ring" hold so the SAME contention gates that already
        // honor a live-HR-poll workout (`beginWorkoutHR`) also defer during a NATIVE sport session.
        // Regression fix (#90): the sport-mode path set only `sportSessionActive`, which no gate
        // checked, so a mid-workout auto-measure / device-status refresh / periodic-or-foreground
        // history drain would open the busy ring's history channel → "no frames received" AND could
        // knock the ring's `0x4e` sport stream off, starving the workout's HR. Unlike `beginWorkoutHR`
        // this must NOT start a `0x95` live poll up front (the ring streams `0x4e` here); we set the
        // hold directly and only start the poll if the fallback below fires.
        workoutHolding = true
        sportSteps = 0
        sportFrameCursors = []
        liveHR = nil
        liveHRAt = nil
        sportGotFirstFrame = false
        sportUsingLivePollFallback = false
        lastSportFrameAt = nil
        sportStartRejected = false
        monitoringStartedAt = Date()   // gate: only in-session locks seed the workout (WorkoutHRGate)
        // Enter the ring's native sport mode the OFFICIAL APP's way. Two ground-truth captures inform
        // this: (1) the yoga snoop (2026-07-09) established `06 03 <type>` alone (never `06 00` before a
        // start) as the SportStart, and that a stray trailing `d0` aborted it → `86 fd`; (2) the fresh
        // workout snoop (`fresh_decoded.txt` L389–401) revealed the RECOVERY behavior: the app fires
        // `06 03`, and when the ring does NOT accept it (no `86`, or a `86 fd` "not ready"), it simply
        // RE-SENDS the identical `06 03` ~5 s later — NO history drain — until `86 00` + the `0x4e`
        // stream. It got its accept on the 2nd send. Our previous code ran a full ~24 s history drain
        // between attempts to "reach idle"; that was slow AND counter-productive — the drain is a sync,
        // and a `06 03` fired right after a sync is rejected again (device-confirmed `86 fd` on BOTH
        // attempts, 2026-07-11 15:14, from confirmed-idle descriptor mode). So we now reach idle ONCE
        // (best-effort) then patiently re-send `06 03` like the app. If it never lands, fall back to the
        // `0x95` live-HR poll so the workout still records (`workoutHRActive` stays true across the switch).
        let wasMonitoring = monitoring   // were we in the dashboard's live-HR mode? (sizes the fast-path probe)
        if monitoring { stopLiveMonitoring(scheduleStatusRefresh: false) }
        sportStartTask?.cancel()
        sportStartTask = Task { [weak self] in
            guard let self else { return }
            self.reachIdleStartedAt = Date()
            let deadline = self.reachIdleStartedAt.addingTimeInterval(RingSession.sportReachIdleBudget)
            // Reach idle ONCE (fast path): await any in-flight sync (it lands the ring in idle when it
            // finishes, so don't SKIP it — #174 #3) then let the descriptor confirm idle. This exits the
            // dashboard's live-HR mode. It is BEST-EFFORT: we send `06 03` even without a positive idle
            // confirm, because the ground-truth app fires `06 03` without waiting for idle (and the retry
            // loop below is what actually lands the start). The old code did a full ~24 s history drain
            // here on a non-idle read — removed: the app never drains to start sport, and a `06 03` right
            // after a drain-sync is rejected again (device-confirmed 86 fd twice, 2026-07-11).
            await self.awaitInFlightSyncForIdle(deadline: deadline)   // #174 #3 — don't skip a running sync
            guard self.sportSessionActive, !Task.isCancelled else { return }
            let probe = wasMonitoring ? RingSession.sportFastPathAfterLive : RingSession.sportFastPathIdle
            let idleConfirmed = await self.awaitIdleDescriptor(
                deadline: min(deadline, Date().addingTimeInterval(probe)), reason: "fast-path")
            if !idleConfirmed {
                ringLog.notice("sport: fast path didn't confirm idle — sending 06 03 anyway (app-faithful)")
            }
            // PRIME MEASUREMENT before SportStart. TRUE ROOT CAUSE (same-ring A/B snoop, app_workout2
            // 2026-07-12): the ring accepts `06 03` ONLY while it is ACTIVELY MEASURING, and the official
            // app puts it there by opening + FULLY DRAINING the all-day history right before `06 03` — its
            // `07`/`c7`/`cc` pull real `0x47` PPG + `0x4c` pages (ring streaming = measuring), reaching the
            // `4c 00 00` end, THEN `06 03 → 86 00`. Our COLD reach-idle (`07` → `0x10` status, never
            // `0x47`) leaves the ring non-measuring → `86 fd` (device-confirmed 5×, on BOTH type 0x06 and
            // 0x07, 2026-07-12). So run the FULL lossless history drain here — it MUST go through the sync
            // machinery (`syncing=true` banks each `0x4c`; a bare `cc` ack would ack-and-DISCARD an
            // un-synced night, the #119 loss class) — to stream the ring's history and land it measuring.
            // (I had removed this drain-before-`06 03` earlier this session on the WRONG inference "the app
            // never syncs"; the fresh snoop shows it does. runGuardedHistoryDrain self-guards ready/
            // syncTask==nil/not-sleep-window and no-ops overnight so it can't self-contend the night.)
            if self.syncTask == nil, !self.sportGotFirstFrame {
                ringLog.notice("sport: priming measurement via all-day history drain before SportStart")
                // allowInSleepWindow: a workout means the user is awake → the overnight night-protection
                // doesn't apply, and the official app itself primes+starts sport overnight (00:05 snoop).
                // allDayOnly: even overnight, touch ONLY the all-day channel (0x03) — never the sleep
                // pointer — so priming a workout can't fragment/truncate a sleep night (#119).
                // maxWait: bound the WAIT, never the drain (#188 follow-up). `drainChannel` may now
                // extend to `drainTickCeiling` while the ring is still streaming, and this await used
                // to block the whole workout start for however long that took — with live monitoring
                // already stopped (above) and `06 03` not yet sent, i.e. NO HR source for the entire
                // wait. Every other step on this path is budgeted; this one was not.
                //
                // Timing out is lossless: the drain keeps running and still owns `syncTask`, so the
                // SportStart retry loop below takes its `syncTask != nil` branch and hands off to
                // `fallBackToLivePoll` → `startLiveMonitoring`, which cancels the sync only AFTER
                // `flushDrainedToArchive()` banks its pages. And `allDayOnly` stages no sleep, so no
                // commit verdict is lost either. ⚠️ Do NOT "fix" this by shortening `drainChannel` —
                // a bounded mid-stream drain cut is the known data-loss bug.
                await self.runGuardedHistoryDrain(trigger: "sport-enter", allowInSleepWindow: true,
                                                  allDayOnly: true,
                                                  maxWait: RingSession.sportPrimeDrainBudget)
                guard self.sportSessionActive, !self.sportGotFirstFrame, !Task.isCancelled else { return }
            }
            // App-faithful SportStart retry (ground truth: `fresh_decoded.txt` L389–401). Re-send the
            // identical `06 03` up to `sportStartMaxAttempts`, ~`sportStartRetryGap` s apart, with NO
            // drain between tries — exactly how the official app recovers a `06 03` the ring doesn't
            // accept. See `sportStartMaxAttempts` for the full rationale.
            var streaming = false
            for attempt in 1...RingSession.sportStartMaxAttempts {
                guard self.sportSessionActive, !Task.isCancelled else { return }
                if self.sportGotFirstFrame { break }   // a 0x4e already arrived → install the watchdog below
                // One-writer rule (#174): never inject `06 03` into a link a sync still owns. If a foreign
                // sync (morning reconnect / periodic overnight backlog) outlasted the bounded
                // `awaitInFlightSyncForIdle` wait and still owns the link, hand off to the poll fallback:
                // `startLiveMonitoring` cancels the sync AFTER banking its captured pages (lossless), so
                // this neither truncates a night nor writes `06 03` into an active sync. (We do NOT try to
                // drain it here — `runGuardedHistoryDrain` no-ops while `syncTask != nil` anyway.)
                if self.syncTask != nil {
                    ringLog.notice("sport: a sync still owns the link — falling back to poll")
                    break
                }
                let result = await self.sendSportStartAndClassify(typeByte: typeByte)
                if result == .streaming { streaming = true; break }
                if result == .silentAccept {
                    // `86 00 86` but no `0x4e` — the ring took the command yet won't stream on this link.
                    // Retrying can't change that; fall straight to the poll fallback.
                    ringLog.notice("sport: SportStart accepted but no 0x4e stream — falling back to poll")
                    break
                }
                // `.rejected` (`86 fd` — not ready) or `.ignored` (no `86`): the app's fix is a patient,
                // identical re-send. Don't burn the last attempt's gap sleeping before the fallback.
                guard self.sportSessionActive, !Task.isCancelled else { return }
                if attempt < RingSession.sportStartMaxAttempts {
                    ringLog.notice("sport: SportStart \(String(describing: result)) on attempt \(attempt)/\(RingSession.sportStartMaxAttempts) — re-sending 06 03 in \(Int(RingSession.sportStartRetryGap))s (app-faithful, no drain)")
                    try? await Task.sleep(for: .seconds(RingSession.sportStartRetryGap))
                } else {
                    ringLog.notice("sport: SportStart \(String(describing: result)) on final attempt \(attempt)/\(RingSession.sportStartMaxAttempts) — falling back to poll")
                }
            }
            guard self.sportSessionActive, !Task.isCancelled else { return }
            // Inclusive (review finding): a `0x4e` that arrived OUTSIDE a `sendSportStartAndClassify`
            // call — during reach-idle, inside a retry gap, or on a rapid re-begin — sets
            // `sportGotFirstFrame` without setting the local `streaming`. Count it so the stall-watchdog
            // below still installs for a genuinely live stream instead of aborting HR-less.
            let streamingConfirmed = streaming || self.sportGotFirstFrame
            if !streamingConfirmed {
                // The ring won't stream sport HR on this link (proven iOS behavior — 86 fd reject, no-86
                // ignore, or accepted-but-silent, each logged above). Fall back to the `0x95` live-HR poll
                // so the workout still records best-effort HR (#45) instead of nothing.
                await self.fallBackToLivePoll()
                return
            }
            // Streaming. Guard against an INTERMITTENT stream (one frame then silence — a documented iOS
            // failure mode): if `0x4e` stalls for well past its ~10 s cadence, switch to the live poll so
            // the rest of the workout still records. Re-entry is one-way (the poll then owns the link).
            while self.sportSessionActive, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard self.sportSessionActive, !Task.isCancelled else { return }
                if let last = self.lastSportFrameAt, Date().timeIntervalSince(last) > 35 {
                    ringLog.notice("sport: 0x4e stalled >35 s → falling back to live-HR poll")
                    await self.fallBackToLivePoll()
                    return
                }
            }
        }
    }

    /// Give up on the native `0x4e` sport stream and drive the workout's HR from the `0x95` live poll
    /// instead — the pre-#90 source (inconsistent under motion, but non-zero beats zero). `workoutHRActive`
    /// stays true so `collectHRSnapshot` keeps recording across the switch. Single-mode ring: we must
    /// return to IDLE with `06 00` before the poll's `06 01` — the ring rejects a direct `06 03`→`06 01`
    /// switch (the same reason the enter path leaves live-HR via `06 00` first). Idempotent + end-safe.
    private func fallBackToLivePoll() async {
        guard workoutHRActive, !sportUsingLivePollFallback else { return }   // ended, or already fell back
        sportSessionActive = false        // stop arming the 0x4e path
        sportUsingLivePollFallback = true
        autoMeasuring = false             // don't let a concurrent auto-measure tear the cycle down
        write(Command.sportStop)          // 06 00 00 — sport → IDLE before the live-HR mode switch
        try? await Task.sleep(for: .seconds(1))   // settle in idle so `06 01` is accepted
        guard workoutHRActive, sportUsingLivePollFallback else { return }   // workout ended during the settle
        startMonitoring(mode: .hr, userInitiated: false, quickLiveRead: true)
    }

    /// End the native workout mode; returns the ring-counted step total. Sends `SportStop` (`06 00 00`).
    @discardableResult
    func endSportSession() -> Int {
        sportStartTask?.cancel(); sportStartTask = nil   // stop the retry/fallback watchdog
        sportSessionActive = false
        workoutHRActive = false
        workoutHolding = false   // release the contention hold taken in beginSportSession
        if sportUsingLivePollFallback {
            sportUsingLivePollFallback = false
            if monitoring { stopLiveMonitoring(scheduleStatusRefresh: false) }   // stop the fallback poll
        }
        write(Command.sportStop)
        // RE-ARM the automatic-workout recognizer after a manual workout (#179). The latch below is
        // per-CONNECTION, and until now nothing ever cleared it: once the connect-time reassert (or
        // the user's own toggle) had set it, `reassertAutomaticWorkoutDetectionIfNeeded` returned
        // immediately for the rest of the link, so `05 23 01 00` could never be sent again. A ring
        // that dropped the recognizer across a manual workout therefore stayed disarmed until the
        // next reconnect, with nothing in the app or a bundle saying so.
        //
        // We do NOT claim the ring forgets: its recognizer state is not queryable, and what `06 00 00`
        // does to the `05 23` flag has never been captured. This is the same "assert the state we want
        // whenever we know no workout is running" move that `clearStrandedSportModeIfNeeded` makes for
        // sport mode — cheap, idempotent, and it removes the app-side reason re-assertion was
        // impossible. `05 23` is a recognizer setting, NOT a history open and NOT `0x07`, so it walks
        // no resume pointer (N5); and reaching here at all means the APP held a live workout, i.e. the
        // user was awake — the same reasoning `runGuardedHistoryDrain(allowInSleepWindow:)` already
        // uses for the workout prime. The helper's own guards (ready / notifySubscribed / gotDataFrame
        // / no syncTask / not syncing / not monitoring / not livePreparing / not workoutHolding / not
        // calibrating) keep the write off a busy link, so this cannot land mid-drain.
        automaticWorkoutDetectionAppliedThisConnection = false
        reassertAutomaticWorkoutDetectionIfNeeded()
        return sportSteps
    }

    // MARK: Sport-enter reach-idle (#174)

    /// If a history sync is ALREADY draining the ring, it will return the ring to idle when it
    /// finishes — so don't SKIP (the old `runGuardedHistoryDrain` guard's failure mode: a concurrent
    /// dashboard/reconnect sync made the enter fall back to the poll without ever reaching idle). Wait
    /// for the in-flight sync to clear (`finalizeSync` nils `syncTask`), bounded by `deadline`.
    private func awaitInFlightSyncForIdle(deadline: Date) async {
        yieldWorkoutPass()   // the person is starting a workout: don't make them wait for a detected one
        guard syncTask != nil else { return }
        ringLog.notice("sport-enter: a sync is in flight — awaiting it to reach idle (#174)")
        while syncTask != nil, Date() < deadline {
            guard sportSessionActive, !sportGotFirstFrame, !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(300))
        }
    }

    /// Poll the device-status descriptor and wait until its work-mode byte reads IDLE (`0x02`/`0x03`)
    /// — the state the ring accepts `06 03` SportStart from (#174). Sends `07 00 00` (fetch) each tick
    /// to elicit a fresh `0x10`/`0x87` descriptor (which carries the mode byte even mid-sync — yoga
    /// snoop 2026-07-09). Returns true the instant a FRESH idle reading (stamped since this reach-idle
    /// began) is seen, false at the deadline. Cheap fast path: an already-idle ring confirms in ~1 tick
    /// with NO history drain, and this also captures how fast — if at all — the ring auto-reverts to
    /// idle after the live poll stops. In the sleep window we do NOT fetch (`07` walks the history
    /// pointer and truncates the night, #119) — we only watch passively, so it simply times out there.
    private func awaitIdleDescriptor(deadline: Date, reason: String) async -> Bool {
        while Date() < deadline {
            guard sportSessionActive, !sportGotFirstFrame, !Task.isCancelled else { return false }
            // A sync owns the link: we can neither FETCH (one-writer rule + `07` walks the history
            // pointer / competes with the #119-critical overnight drain) nor TRUST the mode byte (it
            // reads idle-ish 0x02/0x03 mid-sync — a sync is not a distinct mode — yet the ring rejects
            // `06 03` while draining). `awaitInFlightSyncForIdle` already awaited any sync we could wait
            // out, so if one still owns the link here, bail — the caller falls back to the poll (#174).
            if syncTask != nil { return false }
            if let mode = lastDescriptorMode, RingSession.isIdleMode(mode),
               lastDescriptorModeAt >= reachIdleStartedAt {
                ringLog.notice("sport-enter: descriptor confirms idle (mode=0x\(String(format: "%02x", mode))) via \(reason, privacy: .public)")
                return true
            }
            // Fetch elicits a fresh descriptor — but NOT in the sleep window (`07` walks the history
            // pointer and truncates the night, #119). `syncTask == nil` is guaranteed by the bail above.
            if !isInSleepWindow { write(Command.fetch) }   // 07 00 00 → fresh 0x10/0x87 (carries the mode byte)
            try? await Task.sleep(for: .milliseconds(700))
        }
        return false
    }

    /// Send `06 03 <type>` and classify the ring's response (#174). Ground truth (yoga snoop
    /// 2026-07-09): the ring answers `06 03` with `86 00 86` (accept) or `86 fd …` (reject) within
    /// ~0.4 s, then an accepted start streams its first `0x4e` ~12–13 s later (fresh snoop: ~12.6 s
    /// after the `86 00` accept). So watch a short window for
    /// the `86` verdict — a start that draws NO `86` was dropped from a non-idle state (`.ignored`),
    /// and we return at once instead of burning the whole stream-watch on a command that never landed.
    private func sendSportStartAndClassify(typeByte: UInt8) async -> SportStartResult {
        sportGotFirstFrame = false          // ignore any pre-start straggler
        lastSportFrameAt = nil
        sportStartRejected = false           // arm accept/reject detection for THIS SportStart
        sportStartAccepted = false
        // 06 03 <type> 04 00 — sent ALONE (no d0, no 06 00). Ground truth (fresh_decoded.txt,
        // Android snoop): the app writes `06 03` solo then WAITS for the `86` verdict; it NEVER
        // sends `d0` at sport-start. The trailing `d0 00 00` we used to fire ~96 µs later aborted
        // the start → `86 fd` even from confirmed idle (mode 0x03). Removing it is the 0-HR fix.
        write(Command.sportStart(typeByte))
        // Phase A — the `86` accept/reject verdict (~0.4 s in ground truth; cap ~3 s).
        for _ in 0..<6 {
            try? await Task.sleep(for: .milliseconds(500))
            guard sportSessionActive, !Task.isCancelled else { return .ignored }
            if sportGotFirstFrame { return .streaming }
            if sportStartRejected { return .rejected }
            if sportStartAccepted { break }
        }
        // No `86` verdict within the window → the `06 03` was dropped from a non-idle state. (A
        // 0x4e this early already returned `.streaming` above, so only the accept flag can be set here.)
        guard sportStartAccepted else { return .ignored }
        // Phase B — accepted: wait for the first unsolicited `0x4e` (~12.6 s in fresh snoop).
        let streamDeadline = Date().addingTimeInterval(RingSession.sportFirstFrameWait)
        while Date() < streamDeadline {
            try? await Task.sleep(for: .milliseconds(500))
            guard sportSessionActive, !Task.isCancelled else { return .ignored }
            if sportGotFirstFrame { return .streaming }
            if sportStartRejected { return .rejected }
        }
        return .silentAccept
    }

    /// Force the ring out of live-HR into idle for a workout start via a FULL, LOSSLESS history drain
    /// (#174). Opening a sync kicks the ring out of the dashboard's live-HR mode; letting it run to its
    /// natural end (both channels → `0x50`/quiet, with `drainChannel`'s own per-channel tick backstop)
    /// returns the ring to idle AND banks every page. We deliberately do NOT cut the drain short: a
    /// mid-stream cut would ack-and-DISCARD the streamed remainder — the `0x4c`/`0x47` handlers ack
    /// every page unconditionally, so the ring advances its resume pointer past pages that a stopped
    /// (`syncing == false`) drain no longer banks, truncating an un-synced night (the #119/#111 loss
    /// class). The reach-idle fast path (`awaitIdleDescriptor`) is what keeps the common case snappy;
    /// this full drain is the fallback only when the ring is genuinely non-idle with a real backlog (in
    /// which case draining IS the right thing — it syncs the night). Guarded so it never runs overnight
    /// (self-contention truncates the night) or collides with an in-flight sync. Returns false (no-op)
    /// when skipped.
    /// `allowInSleepWindow` (workout measurement-prime only): normally we NEVER drain overnight
    /// (self-contention truncates the night). But a user-initiated WORKOUT means the user is AWAKE, so
    /// the night-protection doesn't apply — and the ring must be measuring for `06 03` to be accepted
    /// (same-ring A/B snoop, 2026-07-12). Paired with `allDayOnly: true` so even overnight the prime
    /// touches ONLY the all-day channel (0x03), never the sleep pointer — so it can't fragment a night.
    @discardableResult
    /// - Parameter maxWait: bound the CALLER'S wait (not the drain) when the caller has its own
    ///   latency budget. On timeout the drain keeps running and keeps owning `syncTask`; the caller
    ///   must be able to cope with that. Nil = wait for the drain to finish, the original behaviour.
    private func runGuardedHistoryDrain(trigger: String,
                                        allowInSleepWindow: Bool = false,
                                        allDayOnly: Bool = false,
                                        maxWait: TimeInterval? = nil) async -> Bool {
        guard ready, syncTask == nil, !calibrationCapturing, allowInSleepWindow || !isInSleepWindow else {
            ringLog.notice("\(trigger, privacy: .public): drain SKIP (link busy or sleep-window)")
            return false
        }
        if monitoring { stopLiveMonitoring(scheduleStatusRefresh: false) }   // live polling would fight the drain
        ringLog.notice("\(trigger, privacy: .public): draining history\(allDayOnly ? " (all-day only)" : "") to reach clean idle")
        historySyncTrigger = trigger
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performHistoryDrain(allDayOnly: allDayOnly)
        }
        syncTask = task            // block any concurrent sync for the drain's duration
        if let maxWait {
            // Bounded wait: `awaitInFlightSyncForIdle` polls until `finalizeSync` nils `syncTask`.
            await awaitInFlightSyncForIdle(deadline: Date().addingTimeInterval(maxWait))
            if syncTask != nil {
                ringLog.notice("\(trigger, privacy: .public): prime drain still running after \(maxWait)s — proceeding without it")
            }
        } else {
            await task.value       // performHistoryDrain runs finalizeSync and clears syncing/syncTask
        }
        return true
    }

    // MARK: - Find My Ring (#96)
    //
    // Mirrors the official app's locator screen: enter the ring's proximity/search mode, poll the BLE
    // link RSSI (~1 Hz) so the UI can show an approximate distance, and blink the LED on/off on demand.
    // CoreBluetooth exposes RSSI on a CONNECTED peripheral via `readRSSI()` → `didReadRSSI`, so we can
    // gauge proximity without scanning. The LED-off / search-stop bytes are 🟡 probable (on/off
    // convention), self-validating on-device — see Command.findRingLightOff.

    /// True while the Find My Ring screen is open (ring in proximity mode + RSSI polling running).
    private(set) var findRingActive = false
    /// Whether the ring's locator LED is currently lit.
    private(set) var findRingLightOn = false
    /// Smoothed link RSSI (dBm), refreshed ~1 Hz while `findRingActive`; nil = no read yet / no signal.
    private(set) var ringRSSI: Int?
    /// Short window of raw RSSI reads, averaged into `ringRSSI` to tame the jitter.
    private var rssiSamples: [Int] = []
    private var rssiPollTask: Task<Void, Never>?

    /// Open Find My Ring: just start polling link RSSI for the distance readout. We send NO command to
    /// the ring on open — proximity comes from CoreBluetooth RSSI, and the ring must stay DARK until the
    /// user taps "light up" (the LED command `24 01 00` lit the ring the instant it was sent on open,
    /// which is why entering here used to auto-light it).
    func startFindingRing() {
        findRingActive = true
        findRingLightOn = false
        rssiSamples.removeAll()
        ringRSSI = nil
        rssiPollTask?.cancel()
        rssiPollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                if self.peripheral.state == .connected { self.peripheral.readRSSI() }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Turn the ring's locator LED on or off (#96). On = `24 01 00` (🟢 device-verified); off =
    /// `24 00 00` (🟡 probable, same opcode param 0).
    func setFindRingLight(on: Bool) {
        findRingLightOn = on
        write(on ? Command.findRingLight : Command.findRingLightOff)
    }

    /// Close Find My Ring: turn the LED off (if lit) and stop polling RSSI.
    func stopFindingRing() {
        rssiPollTask?.cancel()
        rssiPollTask = nil
        if findRingLightOn { write(Command.findRingLightOff) }
        findRingActive = false
        findRingLightOn = false
        ringRSSI = nil
        rssiSamples.removeAll()
    }

    /// Fold one raw RSSI read into the smoothed `ringRSSI` (5-sample moving average). Drops
    /// CoreBluetooth's out-of-range sentinel (127) and any implausible value.
    private func recordRSSI(_ value: Int) {
        guard value < 0, value > -120 else { return }
        rssiSamples.append(value)
        if rssiSamples.count > 5 { rssiSamples.removeFirst(rssiSamples.count - 5) }
        ringRSSI = Int((Double(rssiSamples.reduce(0, +)) / Double(rssiSamples.count)).rounded())
    }

    /// Put the ring into airplane mode. This DROPS the BLE link immediately — the ring re-wakes ONLY
    /// via the charging case (there is no BLE "off" command). The link will disconnect right after.
    func setAirplaneModeOn() {
        write(Command.airplaneModeOn)
    }

    // MARK: - Vibration motor (Gen 3)
    //
    // 🟢 `0b 03 <pattern> 64 00`, 12/12 buzzes across four frames on a tester's Gen 3 (FR05.011).
    // Full provenance in OpenCircuitKit/RingVibration.swift and docs/PROTOCOL.md §5.9.

    /// Whether this ring has a motor we can drive. Gen 3 only, and false until the DIS
    /// firmware-revision read lands — the settings UI hides the feature rather than offering a
    /// button that would do nothing.
    var supportsVibration: Bool { RingVibration.isSupported(firmwareInfo.generation) }

    /// Why the last vibration attempt did not reach the ring, or nil if it did. Kept so the
    /// settings screen can say what happened instead of leaving a silent ring unexplained.
    private(set) var lastVibrationBlock: RingAlarmBlock?

    /// Buzz the ring once.
    ///
    /// Returns false WITHOUT writing when the ring can't take the command; `lastVibrationBlock`
    /// says which condition stopped it. The idle guards are the same one-writer discipline every
    /// other command on this link observes (a stray write during a history drain or a native sport
    /// session is how this project has lost data before) — a caller that cares should retry rather
    /// than force its way past them.
    ///
    /// ⚠️ `true` means the bytes reached CoreBluetooth. The ring's `8b 00 8b` reply confirms the
    /// frame was accepted, not that the motor ran and not that anyone felt it. There is no
    /// delivery receipt.
    @discardableResult
    func vibrate(_ pattern: VibrationPattern) -> Bool {
        guard supportsVibration else { lastVibrationBlock = .ringUnsupported; return false }
        guard ready, notifySubscribed else { lastVibrationBlock = .linkNotReady; return false }
        guard syncTask == nil, !syncing, !monitoring, !livePreparing,
              !workoutHolding, !calibrationCapturing else {
            lastVibrationBlock = .ringBusy
            return false
        }
        // A ring in the charging case can buzz, but nobody is wearing it — treat a docked ring as
        // a block so an alarm keeps retrying (and eventually reports a miss) instead of silently
        // vibrating an empty case and marking the job done.
        if charging { lastVibrationBlock = .ringOnCharger; return false }
        guard write(Command.vibrate(pattern)) else { lastVibrationBlock = .linkNotReady; return false }
        lastVibrationBlock = nil
        ringLog.notice("vibrate: pattern 0x\(String(format: "%02x", pattern.rawValue), privacy: .public) (0b 03 xx 64 00)")
        return true
    }

    /// Buzz `count` times, `spacing` seconds apart, for an alarm that has to survive being slept
    /// through. Returns false if the FIRST buzz was blocked (nothing was sent and the caller should
    /// retry); once the first one lands the rest are best-effort — a link that drops mid-burst
    /// stops the burst rather than queueing writes at a ring that isn't there.
    @discardableResult
    func vibrateBurst(_ pattern: VibrationPattern, count: Int, spacing: TimeInterval) -> Bool {
        guard vibrate(pattern) else { return false }
        vibrationBurstTask?.cancel()
        vibrationBurstTask = nil
        vibrationBurstToken = nil
        endVibrationBurstAssertion()
        guard count > 1 else { return true }
        let token = UUID()
        vibrationBurstToken = token
        beginVibrationBurstAssertion(token: token)
        vibrationBurstTask = Task { [weak self] in
            defer {
                if let self, self.vibrationBurstToken == token {
                    self.vibrationBurstTask = nil
                    self.vibrationBurstToken = nil
                    self.endVibrationBurstAssertion()
                }
            }
            for _ in 1..<count {
                try? await Task.sleep(for: .seconds(spacing))
                guard let self, !Task.isCancelled, self.vibrationBurstToken == token else { return }
                guard self.vibrate(pattern) else { return }
            }
        }
        return true
    }

    private func beginVibrationBurstAssertion(token: UUID) {
        endVibrationBurstAssertion()
        vibrationBurstAssertion = UIApplication.shared.beginBackgroundTask(withName: "ring.alarm.burst") {
            [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.vibrationBurstToken == token else { return }
                self.vibrationBurstTask?.cancel()
                self.vibrationBurstTask = nil
                self.vibrationBurstToken = nil
                self.endVibrationBurstAssertion()
            }
        }
    }

    private func endVibrationBurstAssertion() {
        guard vibrationBurstAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(vibrationBurstAssertion)
        vibrationBurstAssertion = .invalid
    }

    /// Give the wake-up alarm a chance to fire.
    ///
    /// Called from every place this app reliably has runtime — the keepalive tick and the two
    /// frame handlers that double as background wake slots (`0x10`/`0x87` descriptors and the
    /// `0x11` heartbeat). That spread IS the mechanism: iOS gives us no timer that survives
    /// suspension, so the alarm rides on whatever moments the ring's own traffic buys us, and the
    /// controller decides whether the moment is inside the alarm's grace window. Cheap and
    /// idempotent by design — one occurrence fires once no matter how many times this is called.
    /// Immediate alarm evaluation + warm-up/probe scheduling after the user edits the alarm UI,
    /// so arming an alarm already inside its smart window starts probing without waiting ~2.5 min.
    func recheckRingAlarm() {
        checkRingAlarm()
    }

    private func checkRingAlarm() {
        RingAlarmController.shared.evaluate(session: self, deepHRBaseline: smartWakeDeepHRBaselineIfNeeded())
        maybeWarmUpForAlarm()
        maybeProbeSmartAlarmHR()
    }

    /// Hold the BLE link open across the alarm time so the buzz lands in seconds, not on the
    /// ring's next spontaneous beat.
    ///
    /// ══ THE MECHANISM, AND WHY IT IS NOT A HACK ══
    ///
    /// A suspended app cannot start a write — but this app already proves a request/response chain
    /// keeps itself alive while suspended: the overnight history drain runs to completion because
    /// its own `0x4c` page acks keep renewing the wake window (see `maybeDrainOnBackgroundWake`).
    /// The alarm uses the identical trick with a cheaper payload. We still need the ring to hand us
    /// ONE opening inside the warm-up window to start from — it offers one about every 2.5 min —
    /// and from there each `0xD0` reply buys the next slice, with a background-task assertion
    /// covering the gaps exactly as `performHistoryDrain` does.
    ///
    /// ⚠️ `0xD0` statusQuery is chosen deliberately, and nothing louder may be substituted here.
    /// It keeps the link warm WITHOUT walking the ring's history resume pointer — which is why the
    /// overnight keepalive already sends it instead of `0x07` inside the sleep window. A warm-up
    /// firing at 06:55 sits squarely in the tail of the night, and a `0x07` fetch there would
    /// contend the single resume pointer and risk the very data loss #111/#119 were about. This
    /// sends the same frame the night keepalive sends, only for a few minutes and more often.
    private func maybeWarmUpForAlarm() {
        guard alarmWarmUpTask == nil, smartAlarmProbeTask == nil else { return }
        guard let target = RingAlarmController.shared.warmUpTarget() else { return }
        // One-writer discipline: never take the link from a drain, a live read, or a workout. A
        // warm-up that can't start now simply retries on the next wake — it is an optimisation,
        // and the alarm still fires without it.
        guard ready, notifySubscribed, syncTask == nil, !syncing, !monitoring,
              !livePreparing, !workoutHolding, !calibrationCapturing else { return }

        beginAlarmWarmUpAssertion()
        ringLog.notice("alarm warm-up: holding the link until \(target, privacy: .public)")
        alarmWarmUpTask = Task { [weak self] in
            defer {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.alarmWarmUpTask = nil
                    self.endAlarmWarmUpAssertion()
                }
            }
            while !Task.isCancelled {
                guard let self else { return }
                // Stop the moment the alarm is dealt with — fired, or written off as missed.
                if RingAlarmController.shared.isHandled(target) { return }
                // Or if it stopped being the pending alarm at all (the user edited or disabled it).
                guard RingAlarmController.shared.warmUpTarget() == target
                        || Date() >= target else { return }
                // Hard cap past the alarm time. A buzz blocked at T-0 (ring docked, link busy) stays
                // unhandled for the whole 15-minute grace window, and polling every 8 s for all of it
                // to chase an alarm that is already failing is not worth the radio — ordinary wake
                // slots keep retrying it for free. iOS would reclaim the assertion long before this
                // in the background; the cap is what bounds the FOREGROUND case.
                guard Date() < target.addingTimeInterval(Self.alarmWarmUpTailSeconds) else { return }
                // Yield to anything that needs the link more than an optimisation does.
                guard self.ready, self.syncTask == nil, !self.syncing, !self.monitoring,
                      !self.livePreparing, !self.workoutHolding, !self.calibrationCapturing else { return }
                self.write(Command.statusQuery)     // D0 00 00 — warm, and does NOT walk the pointer
                RingAlarmController.shared.evaluate(session: self, deepHRBaseline: self.smartWakeDeepHRBaselineIfNeeded())
                try? await Task.sleep(for: .seconds(Self.alarmWarmUpPollSeconds))
            }
        }
    }

    /// Poll spacing during the warm-up. This is the alarm's worst-case lateness once a warm-up is
    /// running, so it is short — and cheap: a handful of 3-byte frames per minute, for a few
    /// minutes, once a day.
    private static let alarmWarmUpPollSeconds: TimeInterval = 8

    /// How long past the alarm time the warm-up keeps polling before giving the link back.
    private static let alarmWarmUpTailSeconds: TimeInterval = 120

    private func beginAlarmWarmUpAssertion() {
        endAlarmWarmUpAssertion()
        alarmWarmUpAssertion = UIApplication.shared.beginBackgroundTask(withName: "ring.alarm.warmup") {
            [weak self] in
            MainActor.assumeIsolated {
                self?.alarmWarmUpTask?.cancel()
                self?.endAlarmWarmUpAssertion()
            }
        }
    }

    private func endAlarmWarmUpAssertion() {
        guard alarmWarmUpAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(alarmWarmUpAssertion)
        alarmWarmUpAssertion = .invalid
    }

    /// Only reads the sleep store when an active, unhandled smart wake window is open so keepalive
    /// ticks outside a smart window (or with the alarm off) do zero extra database work.
    private func smartWakeDeepHRBaselineIfNeeded() -> Double? {
        guard let target = RingAlarmController.shared.smartWindowTarget(),
              !RingAlarmController.shared.isHandled(target) else {
            return nil
        }
        return currentSmartWakeDeepHRBaseline()
    }

    /// Rolling deep-sleep HR baseline from prior stored RingConn nights (excluding today if saved),
    /// returning `nil` until at least 3 prior nights exist (cold-start detector handles that case).
    private func currentSmartWakeDeepHRBaseline() -> Double? {
        guard let localStore else { return nil }
        let today = Calendar.current.startOfDay(for: Date())
        let recentDeepHR = LocalStore.ownershipLog()
            .only(.ringConn, (try? localStore.recentSleepSummaries(limit: 8)) ?? [], time: \.inBedStart)
            .filter { Calendar.current.startOfDay(for: $0.night) != today }
            .prefix(7)
            .map(\.hrDeep)
        return SleepStaging.PersonalBaseline.fromRecentDeepHR(Array(recentDeepHR))?.deepSleepHR
    }

    /// Periodically sample live HR inside an explicitly opted-in smart wake window when
    /// `RingPointerQuiet.autoMeasureMayStart` allows an automatic live read.
    /// Preconditions are checked first so `pointer-quiet:` only records a hold when a probe would
    /// genuinely have started; during overnight quiet the gate holds the probe so smart wake relies
    /// on worn step deltas the ring already pushes.
    private func maybeProbeSmartAlarmHR() {
        let now = Date()
        let target = RingAlarmController.shared.smartWindowTarget(now: now)
        let alreadyHandled = target.map { RingAlarmController.shared.isHandled($0) } ?? false
        guard RingSmartWakeProbeGate.preconditionsMet(
            probeRunning: smartAlarmProbeTask != nil,
            inSmartWindow: target != nil,
            alreadyHandled: alreadyHandled,
            lastProbeAt: lastSmartAlarmProbeAt,
            now: now,
            cooldown: Self.smartAlarmProbeInterval,
            notifySubscribed: notifySubscribed,
            charging: charging
        ), let target else { return }
        guard pointerQuiet.autoMeasureMayStart(link: linkState(syncing: syncTask != nil || syncing), inSleepWindow: isInSleepWindow) else { return }

        // Pause the 5-minute deadline warm-up while this 25 s HR probe runs, and re-arm it in defer.
        alarmWarmUpTask?.cancel(); alarmWarmUpTask = nil; endAlarmWarmUpAssertion()
        lastSmartAlarmProbeAt = now
        beginSmartAlarmProbeAssertion()
        ringLog.notice("smart alarm HR probe: starting bounded read for \(target, privacy: .public)")
        smartAlarmProbeTask = Task { [weak self] in
            var ownsCycle = false
            defer {
                if let self {
                    if ownsCycle, self.autoMeasuring {
                        if self.monitoring, self.liveMode == .hr {
                            self.stopLiveMonitoring(scheduleStatusRefresh: false)
                        }
                        self.autoMeasuring = false
                    }
                    self.smartAlarmProbeTask = nil
                    self.endSmartAlarmProbeAssertion()
                    if !Task.isCancelled, self.ready {
                        self.maybeWarmUpForAlarm()
                    }
                }
            }
            guard let self, !Task.isCancelled else { return }
            guard self.ready, self.notifySubscribed, !self.charging,
                  self.syncTask == nil, !self.syncing, !self.monitoring,
                  !self.livePreparing, !self.workoutHolding, !self.calibrationCapturing else { return }

            let cycleStart = Date()
            self.autoMeasuring = true
            ownsCycle = true
            self.startMonitoring(mode: .hr, userInitiated: false, quickLiveRead: true)
            let deadline = cycleStart.addingTimeInterval(Self.smartAlarmProbeTimeout)
            var freshHR: Int?
            while !Task.isCancelled && Date() < deadline {
                if LiveMeasureOwnership.autoShouldStandDown(autoMeasuring: self.autoMeasuring,
                                                            monitoring: self.monitoring,
                                                            modeMatches: self.liveMode == .hr,
                                                            calibrationCapturing: self.calibrationCapturing) {
                    ownsCycle = false
                    self.autoMeasuring = false
                    return
                }
                if let at = self.liveHRAt, at >= cycleStart,
                   let hr = LiveHR.settled(self.liveHRTrend) ?? self.liveHR {
                    freshHR = hr
                    break
                }
                try? await Task.sleep(for: .seconds(1))
            }
            if ownsCycle, self.autoMeasuring {
                if self.monitoring, self.liveMode == .hr {
                    self.stopLiveMonitoring(scheduleStatusRefresh: false)
                }
                self.autoMeasuring = false
                ownsCycle = false
            }
            guard !Task.isCancelled else { return }
            if let hr = freshHR {
                ringLog.notice("smart alarm HR probe: locked \(hr) bpm")
                RingAlarmController.shared.recordSmartWakeObservation(hr: hr, stepDelta: 0)
                RingAlarmController.shared.evaluate(session: self,
                                                    deepHRBaseline: self.currentSmartWakeDeepHRBaseline())
            }
        }
    }

    private static let smartAlarmProbeInterval: TimeInterval = 300
    private static let smartAlarmProbeTimeout: TimeInterval = 25

    private func beginSmartAlarmProbeAssertion() {
        endSmartAlarmProbeAssertion()
        smartAlarmProbeAssertion = UIApplication.shared.beginBackgroundTask(withName: "ring.alarm.smartprobe") {
            [weak self] in
            MainActor.assumeIsolated {
                self?.smartAlarmProbeTask?.cancel()
                self?.endSmartAlarmProbeAssertion()
            }
        }
    }

    private func endSmartAlarmProbeAssertion() {
        guard smartAlarmProbeAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(smartAlarmProbeAssertion)
        smartAlarmProbeAssertion = .invalid
    }

    /// The in-flight multi-buzz burst, its identity token, and background-task assertion so a new
    /// burst replacing an old one never has the old task's cleanup tear down the new burst.
    private var vibrationBurstTask: Task<Void, Never>?
    private var vibrationBurstToken: UUID?
    private var vibrationBurstAssertion: UIBackgroundTaskIdentifier = .invalid
    /// The in-flight pre-alarm link hold, and the background-task assertion covering its gaps.
    private var alarmWarmUpTask: Task<Void, Never>?
    private var alarmWarmUpAssertion: UIBackgroundTaskIdentifier = .invalid
    /// The in-flight smart-wake HR probe, its background-task assertion, and cooldown timestamp.
    private var smartAlarmProbeTask: Task<Void, Never>?
    private var smartAlarmProbeAssertion: UIBackgroundTaskIdentifier = .invalid
    private var lastSmartAlarmProbeAt: Date?

    /// Arm (or disarm) an overnight OSA sleep-apnea assessment (#91). `05 22 01` tells the ring to
    /// record the dense `0x48` PPG overnight; it buffers it store-and-forward and our morning sync's
    /// 0x48 handler drains → OSASpO2 → the Sleep card. Persistent on the ring (survives disconnects),
    /// so this is a single fire-and-forget write — the user arms it before bed and just wears the ring.
    /// Returns false (no-op) if the ring isn't ready or a sync is in flight (one-writer).
    @discardableResult
    func setOSAAssessment(armed: Bool) -> Bool {
        guard ready, syncTask == nil else { return false }
        write(armed ? Command.osaAssessmentStart : Command.osaAssessmentStop)
        osaAssessmentArmed = armed
        ringLog.notice("OSA: assessment \(armed ? "ARMED (05 22 01)" : "disarmed (05 22 02)", privacy: .public)")
        return true
    }

    /// Change the ring's automatic-workout detector (#179). `05 23 01 00` / `00 00` is
    /// captured ground truth from the official app. The local flag gates the extra foreground sport
    /// history drain and records the user's desired state; enabled state is re-asserted once per
    /// authenticated connection because firmware state cannot currently be queried.
    @discardableResult
    func setAutomaticWorkoutDetection(enabled: Bool) -> Bool {
        guard ready, syncTask == nil, !monitoring, !workoutHolding else { return false }
        write(Command.automaticSportRecognition(enabled: enabled))
        automaticWorkoutDetectionEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: automaticWorkoutDetectionKey)
        automaticWorkoutDetectionAppliedThisConnection = true
        automaticWorkoutReassertTask?.cancel()
        automaticWorkoutReassertTask = nil
        ringLog.notice("automatic workout detection: \(enabled ? "ENABLED (05 23 01 00)" : "disabled (05 23 00 00)", privacy: .public)")
        return true
    }

    /// A persisted toggle is desired state, not an observation of firmware state. Wait until the
    /// link has delivered authenticated data and the single-writer BLE path is idle, then arm the
    /// detector again. Never interrupts history, live measurement, calibration, or a manual workout.
    ///
    /// Fires at most once per ARMING, not once per RingSession: the connect path arms it, and
    /// `endSportSession()` re-arms it by clearing the latch (a manual workout is the one event in a
    /// connection's life after which the recognizer's state is least certain — see the note there).
    private func reassertAutomaticWorkoutDetectionIfNeeded() {
        guard automaticWorkoutDetectionEnabled,
              !automaticWorkoutDetectionAppliedThisConnection,
              automaticWorkoutReassertTask == nil else { return }
        automaticWorkoutReassertTask = Task { [weak self] in
            guard let self else { return }
            defer { self.automaticWorkoutReassertTask = nil }
            while !Task.isCancelled {
                if self.ready,
                   self.notifySubscribed,
                   self.gotDataFrame,
                   self.syncTask == nil,
                   !self.syncing,
                   !self.monitoring,
                   !self.livePreparing,
                   !self.workoutHolding,
                   !self.calibrationCapturing {
                    self.write(Command.automaticSportRecognition(enabled: true))
                    self.automaticWorkoutDetectionAppliedThisConnection = true
                    ringLog.notice("automatic workout detection: RE-ASSERTED after reconnect (05 23 01 00)")
                    print("[OC] automatic workout detection RE-ASSERTED after reconnect")
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Once per connection, tell a ring that nobody is working out to LEAVE SPORT MODE.
    ///
    /// ══ THE WORST DATA-LOSS MODE FOUND SO FAR, AND IT IS SILENT ══
    ///
    /// 🟢 PROVEN END-TO-END on the maintainer's own ring, 2026-08-16 (Gen 2, FR02.018, build 43).
    /// The app crashed MID-WORKOUT at 08-15 14:46 (mid-workout crashes are a known perf/watchdog
    /// issue). `SportStop` (`06 00 00`) is written by exactly one site — `endSportSession()` — which
    /// requires the APP to hold a live workout; after a crash it relaunches holding none and never
    /// calls it. The ring therefore stayed in sport mode for **19 h 56 m** and recorded **ZERO `0x4c`
    /// epochs** for the entire time: no HR, no SpO2, no HRV, no RR, and NO SLEEP. A whole night was
    /// not mis-staged, it was never written — nothing can recover it. Sending `06 00 00` by hand
    /// restored recording within one epoch (14:46:23 → 10:42:47).
    ///
    /// What made it invisible: **skin temperature stayed current the whole time**, because it rides
    /// the live `0x10/0x87` descriptor rather than the `0x4c` history. Battery, temperature and the
    /// connection all read perfectly normal while the ring recorded nothing.
    ///
    /// ⚠️ THIS MUST NOT BE GATED ON `workout.inProgress`. That durable flag is already reconciled by
    /// ContentView's crash-orphan cleanup, so on the proven incident it read **false** for 19 h while
    /// the ring was still stranded. Gating on it would have fixed nothing. The ring's mode cannot be
    /// queried, so the only safe move is to assert the state we want whenever we know no workout is
    /// running — which is exactly the reasoning `reassertAutomaticWorkoutDetectionIfNeeded` uses for
    /// `05 23`, and this mirrors it deliberately.
    ///
    /// ⚠️ `05 23 00 00` IS NOT A SUBSTITUTE. That disarms the recognizer; it does not end a session.
    /// The user tried it first and it changed nothing. Nor does a live-HR read: that sends `06 01`,
    /// and the ring rejects a direct `06 03`→`06 01` switch (see `fallBackToLivePoll`).
    ///
    /// SAFETY. `06 00 00` on an already-idle ring is a no-op — the same command the enter path and
    /// the calibration path already send unconditionally. The guards below are the reassert task's,
    /// plus the three that say a workout is genuinely live (`workoutHolding` / `sportSessionActive` /
    /// `workoutHRActive`); with any of those set this never fires, so a real workout — including one
    /// that started before this connection — is never cut short.
    private func clearStrandedSportModeIfNeeded() {
        guard !strandedSportClearedThisConnection,
              strandedSportClearTask == nil else { return }
        strandedSportClearTask = Task { [weak self] in
            guard let self else { return }
            defer { self.strandedSportClearTask = nil }
            while !Task.isCancelled {
                // A workout starting at any point cancels this permanently for the connection: the
                // ring is then in sport mode BY REQUEST and must be left alone.
                if self.workoutHolding || self.sportSessionActive || self.workoutHRActive {
                    self.strandedSportClearedThisConnection = true
                    return
                }
                if self.ready,
                   self.notifySubscribed,
                   self.gotDataFrame,
                   self.syncTask == nil,
                   !self.syncing,
                   !self.monitoring,
                   !self.livePreparing,
                   !self.calibrationCapturing {
                    self.write(Command.sportStop)
                    self.strandedSportClearedThisConnection = true
                    ringLog.notice("sport mode: cleared on connect (06 00 00) — no workout is active")
                    print("[OC] sport mode cleared on connect (06 00 00)")
                    return
                }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    /// Load v2 span bookkeeping, migrating a v1 head-cursor set on first run via the
    /// retention-widened `CursorSpan.migratedFromLegacyCursor` (a degenerate point provably misses
    /// a bout whose head the prune already moved past it). The v1 key is deliberately LEFT IN
    /// PLACE: the v2-first read below already makes a later v1 write inert, and removing it would
    /// hand a downgraded build an empty set and a full re-notify of the whole inbox.
    private func loadAutomaticWorkoutSpans(key: String, legacyKey: String) -> [CursorSpan] {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode([CursorSpan].self, from: data) {
            return saved
        }
        guard let data = defaults.data(forKey: legacyKey),
              let saved = try? JSONDecoder().decode(Set<UInt32>.self, from: data) else { return [] }
        let migrated = saved.sorted().map { CursorSpan.migratedFromLegacyCursor($0) }
        if let encoded = try? JSONEncoder().encode(migrated) {
            defaults.set(encoded, forKey: key)
        }
        return migrated
    }

    /// Persist minus the spans that can no longer overlap any future candidate — keeps the
    /// otherwise append-only bookkeeping bounded and caps a widened legacy span's reach.
    private func persistAutomaticWorkoutSpans(_ spans: [CursorSpan], key: String) {
        let relevant = spans.prunedToRelevant(now: Date())
        if let data = try? JSONEncoder().encode(relevant) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    /// Every span the detection inbox must not offer: bouts already saved or dismissed, the running
    /// manual workout, and workouts the user deleted from the history screen (#293). The deleted ones
    /// are listed separately from the resolved spans because a save made while the ring session was
    /// gone never reached `resolveAutomaticWorkoutCandidate`.
    static func suppressedAutomaticWorkoutSpans(resolved: [CursorSpan], manual: [CursorSpan],
                                                tombstones: WorkoutTombstones) -> [CursorSpan] {
        resolved + manual + tombstones.cursorSpans
    }

    /// Merge retransmitted sport pages, retain the official app's two-day review window, rebuild
    /// retroactive candidates, and persist across reconnects. Prefer the duplicate that has valid HR.
    private func mergeHistoricalSportSamples(_ incoming: [HistoricalSportFrame.Sample]) {
        let rebuilt = AutomaticWorkoutInbox.rebuild(
            existing: historicalSportSamples,
            incoming: incoming,
            resolvedSpans: Self.suppressedAutomaticWorkoutSpans(resolved: resolvedAutomaticWorkoutSpans,
                                                                manual: activeManualWorkoutSpans(),
                                                                tombstones: WorkoutTombstones())
        )
        let known = Set(historicalSportSamples.map(\.cursor))
        if incoming.contains(where: { !known.contains($0.cursor) }) { sportLedger.noteNewRecords(now: Date()) }
        historicalSportSamples = rebuilt.samples
        automaticWorkoutCandidates = rebuilt.candidates
        if let data = try? JSONEncoder().encode(historicalSportSamples) {
            UserDefaults.standard.set(data, forKey: automaticWorkoutSamplesKey)
        }
    }

    /// Post the one-time notification for every detected workout that is over. Asked when a drain or a
    /// workout pass ends and on each idle ring frame: a workout is usually read before it counts as
    /// over, and no later page may ever arrive to ask again.
    private func announceSettledWorkouts() {
        guard automaticWorkoutDetectionEnabled, !automaticWorkoutCandidates.isEmpty else { return }
        let now = Date()
        // Announce via the pure Kit gate: span-overlap dedup (a bout whose head moved is NOT a new
        // bout) + the max-age cut (a bout that ended half a day ago belongs in the inbox, not on
        // the lock screen — and its time-only copy would read as today).
        let fresh = automaticWorkoutCandidates.filter {
            AutomaticWorkoutAnnouncement.shouldAnnounce(
                $0,
                announcedSpans: notifiedAutomaticWorkoutSpans + pendingAutomaticWorkoutNotificationSpans,
                now: now
            )
        }
        guard !fresh.isEmpty else { return }
        let activity = RingActivityDrain.activity(RingActivityEventLedger.load(),
                                                  ring: peripheral.identifier.uuidString, now: now)
        let ledger = sportLedger
        let unannounced = fresh.filter {
            AutomaticWorkoutAnnouncement.isSettled(end: $0.end, activity: activity, newRecordsAt: ledger.newRecordsAt,
                                                   emptiedAt: ledger.emptiedAt, now: now)
        }
        if !unannounced.isEmpty {
            // Claim in memory before creating the task: several pages can rebuild the same candidate
            // faster than authorization returns. Persist after successful enqueue or an explicit
            // authorization decision; only a transient enqueue error remains retryable.
            pendingAutomaticWorkoutNotificationSpans.append(contentsOf: unannounced.map(\.cursorSpan))
            Task { [weak self] in
                guard let self else { return }
                for candidate in unannounced {
                    let span = candidate.cursorSpan
                    let handled = await self.postAutomaticWorkoutNotification(candidate)
                    self.pendingAutomaticWorkoutNotificationSpans.removeAll { $0 == span }
                    if handled {
                        self.notifiedAutomaticWorkoutSpans.append(span)
                        self.persistAutomaticWorkoutSpans(self.notifiedAutomaticWorkoutSpans,
                                                          key: self.notifiedAutomaticWorkoutSpansKey)
                    }
                }
            }
        }
    }

    /// Announce a newly reconstructed bout once. Authorization is requested lazily only when the
    /// opted-in detector actually finds something; provisional grants still receive it quietly.
    private func postAutomaticWorkoutNotification(
        _ candidate: AutomaticWorkoutDetector.Candidate
    ) async -> Bool {
        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined:
            // The prompt can only be answered with the app in front. In the background, leave the
            // workout unannounced (retryable) instead of recording a decision nobody made.
            guard UIApplication.shared.applicationState == .active else { return false }
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            // A declined prompt is a final user decision, not a reason to retry once per incoming
            // page. Treat it as handled; the workout remains visible in the dashboard inbox.
            guard granted else { return true }
        default:
            return true
        }

        let copy = Self.workoutDetectedCopy(kind: candidate.suggestedKind, duration: candidate.duration,
                                            start: candidate.start)
        let content = UNMutableNotificationContent()
        content.title = copy.title
        content.body = copy.body
        content.sound = .default
        let cursor = candidate.samples.first?.cursor ?? 0
        let identifier = "workout.detected.\(peripheral.identifier.uuidString).\(cursor)"
        do {
            try await center.add(UNNotificationRequest(identifier: identifier,
                                                       content: content,
                                                       trigger: nil))
            return true
        } catch {
            return false
        }
    }

    /// The detected-workout notification's text, pure so `AllNotificationsFitTests` can hold it to
    /// `NotificationBudget`. `now`/`calendar` are injectable for the same reason.
    nonisolated static func workoutDetectedCopy(kind suggested: AutomaticWorkoutDetector.SuggestedKind?,
                                                duration: TimeInterval, start: Date, now: Date = Date(),
                                                calendar: Calendar = .current) -> (title: String, body: String) {
        let minutes = max(Int(duration / 60), 1)
        // "about 1093 minutes" for a multi-hour bout is unreadable; switch to h/min at 90 min.
        let durationText = minutes >= 90
            ? String(localized: "\(String(minutes / 60))h \(String(minutes % 60))m")
            : String(localized: "\(String(minutes)) minutes")
        // Time-only copy made a Saturday bout read as "today" (its pruned start was exactly
        // now − 48 h, so it always looked one minute old). Include the date when it isn't today,
        // matching the Workouts inbox subtitle.
        let time = calendar.isDate(start, inSameDayAs: now)
            ? start.formatted(date: .omitted, time: .shortened)
            : start.formatted(date: .abbreviated, time: .shortened)
        // A whole title per kind, so a translation can inflect it (#397).
        let title: String
        switch suggested {
        case .walking: title = String(localized: "Possible walk detected")
        case .running: title = String(localized: "Possible run detected")
        case nil: title = String(localized: "Possible workout detected")
        }
        return (title,
                String(localized: "Your ring detected about \(durationText) starting at \(time). Open Workouts to review it."))
    }

    /// The morning sleep notification's text (held to `NotificationBudget` too).
    nonisolated static func morningSummaryCopy(asleepMin: Int) -> (title: String, body: String) {
        (String(localized: "Last night"), String(localized: "\(String(asleepMin / 60)) h \(String(asleepMin % 60)) min asleep — synced from your ring."))
    }

    /// The running manual workout's window as a cursor span (start → now), or nothing.
    private func activeManualWorkoutSpans(now: Date = Date()) -> [CursorSpan] {
        // Honoured only while the durable in-progress flag is set, so a crashed / ended workout can
        // never keep suppressing real detections for the rest of a session's life.
        guard UserDefaults.standard.bool(forKey: WorkoutSessionManager.workoutInProgressKey) else {
            activeManualWorkoutStart = nil   // never revive a stale start for a later workout
            return []
        }
        guard let start = activeManualWorkoutStart, start <= now else { return [] }
        return [CursorSpan(window: DateInterval(start: start, end: now))]
    }

    /// A manual workout started (or was re-adopted after a reconnect) at `start`: its window is the
    /// user's own session, so auto-detection must not offer it back. Drops any candidate already
    /// built over it.
    func noteManualWorkout(startedAt start: Date) {
        activeManualWorkoutStart = start
        let spans = activeManualWorkoutSpans()
        automaticWorkoutCandidates.removeAll { c in spans.contains { $0.overlaps(c.cursorSpan) } }
    }

    /// The manual workout ended and was SAVED: remember its window permanently (same bookkeeping as
    /// a reviewed candidate), so records the ring hands over later for that window stay suppressed.
    ///
    /// Called OPTIMISTICALLY at Stop, before the durable in-progress flag is cleared and before the
    /// HealthKit write (review 2026-09-28): clearing the flag first left the ~1–2 s of awaits
    /// unprotected, and the drain `endSportSession` re-arms can land a `0x4d` page that re-announces
    /// the whole workout. Persisted immediately, so a session built by a reconnect in that window
    /// loads it. `unresolveManualWorkout` takes it back if the workout is not saved.
    @discardableResult
    func resolveManualWorkout(window: DateInterval) -> CursorSpan {
        activeManualWorkoutStart = nil
        let span = CursorSpan(window: window)
        if !resolvedAutomaticWorkoutSpans.contains(span) { resolvedAutomaticWorkoutSpans.append(span) }
        automaticWorkoutCandidates.removeAll { $0.cursorSpan.overlaps(span) }
        persistAutomaticWorkoutSpans(resolvedAutomaticWorkoutSpans, key: resolvedAutomaticWorkoutSpansKey)
        return span
    }

    /// Undo an optimistic `resolveManualWorkout` for a workout that was NOT saved, so its records can
    /// be reviewed as a detected workout instead of vanishing. Removes only that exact span.
    func unresolveManualWorkout(_ span: CursorSpan) {
        activeManualWorkoutStart = nil
        resolvedAutomaticWorkoutSpans.removeAll { $0 == span }
        persistAutomaticWorkoutSpans(resolvedAutomaticWorkoutSpans, key: resolvedAutomaticWorkoutSpansKey)
    }

    /// The manual workout was discarded: its records may be offered as a detected workout again.
    func clearManualWorkout() {
        activeManualWorkoutStart = nil
    }

    /// Permanently remove a reviewed candidate from the two-day inbox. Saving and dismissing share
    /// this path: both mean the user has made a decision, and neither should reappear after a page
    /// retransmission, a reconnect, or a retention prune that moves the bout's head cursor —
    /// hence span-overlap, not first-cursor equality.
    func resolveAutomaticWorkoutCandidate(_ candidate: AutomaticWorkoutDetector.Candidate) {
        guard !candidate.samples.isEmpty else { return }
        let span = candidate.cursorSpan
        resolvedAutomaticWorkoutSpans.append(span)
        automaticWorkoutCandidates.removeAll { $0.cursorSpan.overlaps(span) }
        persistAutomaticWorkoutSpans(resolvedAutomaticWorkoutSpans,
                                     key: resolvedAutomaticWorkoutSpansKey)
    }

    /// Per-mode user-measure budget (seconds): HR needs longer stillness to converge than SpO₂.
    private func userMeasureBudget(for mode: LiveMode) -> TimeInterval {
        mode == .spo2 ? 45 : Self.userHeartRateMeasureBudget
    }

    /// How long a heart-rate Measure runs (seconds). The copy of "Live heart rate when the app opens" reads it.
    nonisolated static let userHeartRateMeasureBudget: TimeInterval = 90

    /// (Re)arm the user-measure poll deadline for the current mode, or clear it on the auto path.
    /// Called when the poll loop starts AND on a re-tap (`rearmUserMeasure`) so the budget is
    /// always measured from the latest request, never the original (#65).
    private func armUserMeasureDeadline() {
        userMeasureDeadline = userMeasuring
            ? Date().addingTimeInterval(userMeasureBudget(for: liveMode))
            : nil
    }

    /// The running heart-rate Measure gets a fresh budget from now, with nothing sent to the ring: the
    /// poll loop re-reads the deadline. Unlike a re-tap (`rearmUserMeasure`) the reading isn't restarted.
    /// False, with nothing changed, without a settled recent reading, so a read that isn't working still
    /// ends on time and says so.
    @discardableResult
    func extendHeartRateMeasure() -> Bool {
        guard monitoring, liveMode == .hr, userMeasureDeadline != nil,
              Self.heartRateMeasureMayExtend(settled: LiveHR.settled(liveHRTrend), at: liveHRAt, now: Date())
        else { return false }
        armUserMeasureDeadline()
        return true
    }

    nonisolated static func heartRateMeasureMayExtend(settled: Int?, at: Date?, now: Date) -> Bool {
        guard settled != nil, let at else { return false }
        return now.timeIntervalSince(at) <= liveStaleAfter
    }

    /// Re-arm an already-running live read for a fresh user measurement (#45 B/C): drop the
    /// stale value + convergence window, then re-issue the proven `d0` → mode → fetch enter so
    /// the ring restarts the measurement. The existing poll loop keeps sending `95 00 00`, so no
    /// second loop is spawned. This intentionally kicks HR back to warm-up — exactly what a user
    /// asking for a new reading wants.
    private func rearmUserMeasure() {
        liveHR = nil
        liveHRAt = nil
        liveHRTrend.removeAll()
        liveHRWarmup = nil
        // Re-tap on a live SpO2 read: drop the prior SpO2 lock too, else it counts as live/locked
        // for the fresh cycle (skips measuring UX; a failed retry never times out) (#125).
        if liveMode == .spo2 { liveSpO2 = nil; liveSpO2At = nil }
        userMeasureFailed = false        // retry: dismiss the prior error naturally (#55)
        userMeasureFailedMessage = nil
        armUserMeasureDeadline()         // fresh budget from THIS re-tap, not the original (#65)
        let modeCmd = liveMode == .hr ? Command.liveHRMode : Command.liveSpO2Mode
        Task { [weak self] in
            guard let self else { return }
            self.write(Command.statusQuery)
            try? await Task.sleep(for: .milliseconds(250))
            self.write(modeCmd)
            try? await Task.sleep(for: .milliseconds(250))
            self.write(Command.fetch)
        }
    }

    /// Switch live measurement between HR (`06 01 00`) and SpO2 (`06 02 00`). The ring
    /// measures one at a time; the other metric keeps its last value. No-op until the
    /// next start if not currently monitoring.
    /// Private (102i-2): it writes `Command.fetch`, so it is reached only through `startMonitoring`.
    private func setLiveMode(_ mode: LiveMode, clearStaleValue: Bool = false) {
        guard liveMode != mode else { return }
        liveMode = mode
        liveHRTrend.removeAll()   // restarting the HR window
        liveHRWarmup = nil
        if clearStaleValue {
            // User switched INTO this mode for a fresh read — the SpO2→HR→SpO2 toggle path that
            // `startLiveMonitoring(clearStaleValue:)` / `rearmUserMeasure` don't cover (#125). Drop
            // the TARGET mode's prior lock so it can't masquerade as live before the ring re-enters
            // the mode (skipping preparing/measuring) or count as a lock at the user-measure deadline
            // — without this, an off-finger read after the toggle times out with no failure banner.
            // Only on a user switch (`armDeadline`); auto keeps its prior value on screen.
            switch mode {
            case .hr:   liveHR = nil;   liveHRAt = nil
            case .spo2: liveSpO2 = nil; liveSpO2At = nil
            }
        }
        userMeasureFailed = false   // mode switch = fresh start, dismiss any prior failure (#55)
        userMeasureFailedMessage = nil
        guard monitoring else { return }
        let modeCmd = mode == .hr ? Command.liveHRMode : Command.liveSpO2Mode
        // Re-arm with the d0 status query before the mode byte (mirrors the proven enter
        // sequence) — switching the mode byte alone doesn't reliably restart the short
        // 15 00 HR stream when coming back from SpO2.
        Task { [weak self] in
            guard let self else { return }
            self.write(Command.statusQuery)
            try? await Task.sleep(for: .milliseconds(250))
            self.write(modeCmd)
            try? await Task.sleep(for: .milliseconds(250))
            self.write(Command.fetch)
        }
    }

    /// Stop the poll loop. HR/SpO2 keep their last value.
    func stopLiveMonitoring(scheduleStatusRefresh: Bool = true) {
        monitorTask?.cancel()
        monitorTask = nil
        monitoring = false
        livePreparing = false
        userMeasuring = false   // user read done (or timed out — `userMeasureFailed` is kept for the banner) (#55)
        userMeasureDeadline = nil   // no in-flight user-measure budget once the loop is torn down (#65)
        // Safety net for a background teardown that interrupted the live-enter drain before its
        // post-drain commit ran (#22 bg race): persist the captured pages so an overnight read
        // that never reached its finalize doesn't silently drop last night's sleep/vitals.
        // No-op once the drain already committed (bulkFinalized) or nothing was captured.
        if !bulkRecords.isEmpty, !bulkFinalized {
            commitDrainedRecords()   // archive merge + stitched re-stage + persist (shared path)
        }
        // Persist the last live reading so the dashboard shows it after disconnect — stamped at
        // WHEN THE VALUE WAS MEASURED (`liveHRAt`/`liveSpO2At`), not `lastFrameAt`. The idle
        // keepalive bumps `lastFrameAt` to ≈now on every descriptor frame, so a lingering
        // `liveHR`/`liveSpO2` (a prior lock — `liveSpO2` is never cleared) was re-stamped to ~now
        // at every stop. That now-dated STALE value advanced the sync cursor past genuinely newer
        // synced sleep epochs (which then deduped out of the store) AND out-ranked them in
        // VitalsTableView.latestReading — so HR/SpO₂ showed the old measured value and never the
        // newer synced one. Stamping at the true capture time, and only persisting a reading
        // measured in THIS cycle (`>= monitoringStartedAt`), makes any re-persist land at its real
        // (old) time: deduped harmlessly, never masking fresher sync data. (#36 still holds — a
        // real lock's capture time is when it was measured, never a wrong "now".)
        let cycleStart = monitoringStartedAt ?? .distantPast
        var last: [QuantitySample] = []
        // SETTLED, not the last frame (`LiveHR.settled`). What gets persisted must be the same
        // number the user was shown, and for the same reason: one read's locked frames span a wide
        // band, so the final frame is not the measurement. A read that never reached a full window
        // persists NOTHING rather than a value we would not display — a half-measured read is not a
        // reading, and writing one would push it into Health and out-rank real synced history.
        if let hr = LiveHR.settled(liveHRTrend), let at = liveHRAt, at >= cycleStart {
            last.append(QuantitySample(kind: .heartRate, start: at, value: Double(hr)))
        }
        if let spo2 = liveSpO2, let at = liveSpO2At, at >= cycleStart {
            last.append(QuantitySample(kind: .spo2, start: at, value: Double(spo2) / 100))
        }
        persistLiveReadings(last)
        if scheduleStatusRefresh {
            scheduleDeviceStatusRefresh(reason: "live-stop")
        }
    }

    /// Pull stored history from BOTH ring history channels — `0x00` (sleep/overnight) then `0x03`
    /// (awake/all-day: activity HR + a periodic ~10-min daytime SpO₂ reading). Each is opened at
    /// cursor ≈ now (`syncUpToNow`, §3 — drains the ring's un-delivered backlog on that channel; NOT
    /// `syncAll`/0xFFFFFFFF, which returns empty). The ring streams 0x4c/0x47 pages, drained+decoded
    /// in didUpdateValue; results land in `historySamples` once each channel's 0x50 arrives.
    ///
    /// The official app drains both channels every sync; we previously only pulled `0x00`, so daytime
    /// SpO₂ went stale (the #99 gap — resolved by mining the captures, not a byte[6] selector sweep).
    func syncHistory(manual: Bool = false) {
        syncHistory(request: manual ? .manual : .automatic)
    }

    /// Sleep Focus turned off (`RingScanner.captureForBackground(forceHistoryDrain:)`). It used to
    /// drain as `manual`, bypassing the gate outright — but Focus can end on its own schedule while
    /// the wearer still sleeps, and that drain walked the pointer past the rest of the night (#280).
    /// It still skips the session's learned window, not the clock floor.
    func syncHistoryAfterSleepFocus() {
        syncHistory(request: .sleepFocusEnded)
    }

    /// The app-open auto-sync (`ContentView.maybeAutoSyncOnReady`, its only caller; #454, decision
    /// 113b). An open is at least as strong a "the wearer is up" signal as Sleep Focus ending, so it
    /// skips the session's learned window the same way, but not the clock floor (an open in the lie-in
    /// releases the floor through `RingPointerQuiet.noteMorningOpen`). Once through, it is the
    /// automatic drain. Only while the app is in the foreground at this call (113j-1); fired in the
    /// background it is the `.automatic` request, as before #454. Returns whether a drain is running
    /// (not held), for the foreground throttle.
    @discardableResult
    func syncHistoryOnAppOpen(appInForeground: Bool) -> Bool {
        syncHistory(request: HistoryDrainCadence.foregroundAutoSyncRequest(appInForeground: appInForeground))
        return syncTask != nil
    }

    /// When the last history drain finished (`EpochArchiveStore.lastDrainAt`): stamped by a drain that
    /// ran, never by one the overnight-quiet gate held (decision 113c's throttle reads it).
    var lastHistoryDrainAt: Date? { epochArchiveStore.lastDrainAt }

    private func syncHistory(request: HistoryDrainCadence.Request) {
        // OVERNIGHT-QUIET gate (#111/#119): an AUTOMATIC drain inside the sleep window is suppressed.
        // Cadenced overnight drains were thought "safe and additive" (only the old 60 s `0x07` temp
        // heartbeat shredded the night), but Randy's 6/30 capture disproved that — draining every ~30
        // min, the ring still stopped handing off 0x4c sleep history at ~02:35 and lost the back ~3 h.
        // So we drain NOTHING inside the window (the keepalive keeps the link warm with statusQuery and
        // the night accumulates untouched on the ring) and pull the whole night in ONE pass at wake.
        // A user-initiated sync (`manual`) always bypasses the gate. (See HistoryDrainCadence header.)
        // The clock floor (`drainClockQuiet`, #280) holds automatic, Sleep Focus and app-open drains
        // even when the session window reads awake mid-sleep. Each non-manual decision is noted, so a
        // held drain is one `pointer-quiet:` line per transition plus a count (113d-2).
        let inWindow = isInSleepWindow
        let floor = drainClockQuiet
        pointerQuiet.noteDrain(request, inSleepWindow: inWindow, clockQuiet: floor)
        guard HistoryDrainCadence.shouldDrain(request, inSleepWindow: inWindow,
                                              clockQuiet: floor, isDue: true)
        else {
            ringLog.notice("sync: SKIP (overnight-quiet — drain deferred to wake, request=\(String(describing: request), privacy: .public))")
            return
        }
        yieldWorkoutPass()                       // a real sync outranks the workout pass
        guard syncTask == nil else { return }    // already syncing
        switch request {
        case .manual: historySyncTrigger = "manual"
        case .sleepFocusEnded: historySyncTrigger = "sleep-focus"
        case .appOpen: historySyncTrigger = "app-open"
        case .automatic: historySyncTrigger = "auto"
        }
        // Past the gate the open's drain is the automatic drain (113b): same backlog rules, same retry.
        let request = request.drainsAs
        stopLiveMonitoring(scheduleStatusRefresh: false)   // live polling would fight the drain
        syncTask = Task { [weak self] in
            await self?.performHistoryDrain(request: request)
        }
    }

    /// Capture raw push-stream PPG frames for calibration (`0x13`, 25 samples/frame). The caller
    /// receives decoded frames as they arrive and the async result returns the total sample count.
    func startPPGCalibrationCapture(duration: TimeInterval,
                                    onFrame: @escaping (PPGRawFrame) -> Void) async throws -> Int {
        guard ready else { throw NSError(domain: "OpenCircuit.Calibration", code: 1, userInfo: [NSLocalizedDescriptionKey: "Ring is not ready"]) }
        guard !syncing, !monitoring, !livePreparing, !calibrationCapturing else {
            throw NSError(domain: "OpenCircuit.Calibration", code: 2, userInfo: [NSLocalizedDescriptionKey: "Ring is busy"])
        }
        return try await withCheckedThrowingContinuation { continuation in
            calibrationContinuation = continuation
            calibrationFrameSink = onFrame
            calibrationSampleCount = 0
            calibrationMissCount = 0
            calibrationReenterCount = 0
            calibrationLastFrameAt = Date()
            calibrationCapturing = true
            syncTask?.cancel(); syncTask = nil
            stopLiveMonitoring(scheduleStatusRefresh: false)
            beginCalibrationPPGMode(duration: duration)
        }
    }

    private func beginCalibrationPPGMode(duration: TimeInterval) {
        calibrationKeepaliveTask?.cancel()
        calibrationWatchdogTask?.cancel()
        calibrationStopTask?.cancel()
        Task { [weak self] in
            guard let self else { return }
            await self.enterCalibrationPPGMode()

            self.calibrationKeepaliveTask = Task { [weak self] in
                while let self, !Task.isCancelled, self.calibrationCapturing {
                    try? await Task.sleep(for: .seconds(30))
                    guard !Task.isCancelled, self.calibrationCapturing else { return }
                    self.write([0x96, 0x01, 0x00, 0x00, 0x00])
                }
            }
            self.calibrationWatchdogTask = Task { [weak self] in
                while let self, !Task.isCancelled, self.calibrationCapturing {
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled, self.calibrationCapturing else { return }
                    // #138: the ring dropped but CoreBluetooth hasn't fired `didDisconnect` yet (or
                    // frames just stopped on a half-open link). Fail promptly instead of re-entering
                    // PPG mode against a dead peripheral forever (its writes only no-op).
                    if self.peripheral.state != .connected {
                        ringLog.notice("calibration: link down mid-capture (state != connected) — failing")
                        self.finishCalibrationPPGCapture(success: false)
                        return
                    }
                    let silentFor = Date().timeIntervalSince(self.calibrationLastFrameAt)
                    if silentFor < 1.4 { continue }
                    self.calibrationMissCount += 1
                    self.write([0x96, 0x01, 0x00, 0x00, 0x00])
                    if self.calibrationMissCount >= 5 {
                        // #138: give up after too many re-entries with no recovered frames — the link
                        // reads as connected but the ring stopped streaming for good (~30 s silence).
                        self.calibrationReenterCount += 1
                        if self.calibrationReenterCount > Self.calibrationMaxReenters {
                            ringLog.notice("calibration: raw PPG stalled through \(Self.calibrationMaxReenters) re-entries with no frames — failing")
                            self.finishCalibrationPPGCapture(success: false)
                            return
                        }
                        ringLog.notice("calibration: raw PPG stalled; re-enter mode10+mode01 (\(self.calibrationReenterCount)/\(Self.calibrationMaxReenters))")
                        await self.enterCalibrationPPGMode()
                        self.calibrationMissCount = 0
                        self.calibrationLastFrameAt = Date()
                    }
                }
            }
            self.calibrationStopTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(duration))
                guard let self else { return }
                // #138: don't report success blindly at the duration mark. If the link silently
                // dropped near the end (no `didDisconnect` yet) or the capture only trickled a few
                // frames, this is not a usable capture — fail so it isn't uploaded as valid.
                if self.peripheral.state != .connected {
                    ringLog.notice("calibration: stop mark reached but link is down — failing")
                    self.finishCalibrationPPGCapture(success: false)
                    return
                }
                let minSamples = Int(duration * Self.calibrationMinSamplesPerSecond)
                if self.calibrationSampleCount < minSamples {
                    ringLog.notice("calibration: stop mark reached with only \(self.calibrationSampleCount) samples (< \(minSamples)) — failing (partial)")
                    self.finishCalibrationPPGCapture(
                        success: false,
                        failureReason: String(localized: "The ring streamed too few PPG samples — try again and keep still."))
                    return
                }
                self.finishCalibrationPPGCapture(success: true)
            }
        }
    }

    private func enterCalibrationPPGMode() async {
        write(Command.status0)
        try? await Task.sleep(for: .milliseconds(250))
        write([0x06, 0x10, 0x00])
        try? await Task.sleep(for: .milliseconds(500))
        write([0x06, 0x00, 0x00])
        try? await Task.sleep(for: .milliseconds(500))
        write(Command.liveHRMode)
        try? await Task.sleep(for: .milliseconds(250))
        write([0x96, 0x01, 0x00, 0x00, 0x00])
    }

    /// How long after the sleep window's end a BACKGROUND drain is still treated as the morning
    /// overnight catch-up (sleep-channel-FIRST, #119). Beyond this, background drains are ordinary
    /// daytime refreshes (all-day-first, so a short window lands HR/steps before it's cut). (#daytime-bg-drain)
    private static let morningCatchUpWindow: TimeInterval = 3 * 3600

    /// Drain BOTH history channels into `bulkRecords` — `0x00` (sleep/overnight) then `0x03`
    /// (awake/all-day) — and COMMIT the union via `finalizeSync`. Sets `syncing` for the whole
    /// duration so the frame handler captures pages into `bulkRecords`. The firmware assigns each
    /// epoch to exactly ONE channel (🟢 the captures show 0 % counter overlap between `0x00` and
    /// `0x03`), so the two streams union cleanly in the EpochArchive with no counter collisions —
    /// the daytime channel never overwrites a sleep epoch's motion/HRV. `finalizeSync` clears
    /// `syncing`/`syncTask` on exit.
    ///
    /// - Parameter request: set for a `syncHistory` drain. Only those pull a pending backlog first
    ///   (decision 103b), and only `.manual` asks without the overnight floor (103c).
    private func performHistoryDrain(allDayOnly: Bool = false, request: HistoryDrainCadence.Request? = nil) async {
        // Backgrounded drain (#119): hold an assertion and remember what woke us — this drain
        // must deliver its own results (Health flush + morning notification) because the
        // foreground pipelines (ContentView's onChange(syncing) mirror) don't run suspended.
        let wakeTrigger = pendingDrainTrigger
        pendingDrainTrigger = nil
        let inBackground = UIApplication.shared.applicationState != .active
        if inBackground { beginDrainAssertion() }
        guard await waitOutStraySportStream() else {
            if inBackground { endDrainAssertion() }
            return
        }
        // Decision 103: one driver per sync owns the sleep backlog. While one is pending it is pulled
        // with bare `07` asks BEFORE anything else (the pages bank through the orphan path just below
        // and are adopted into this drain), and no channel is opened while that pull is still
        // yielding: a fresh open has been seen to skip what the ring was still handing over.
        drainIsAllDayOnly = allDayOnly
        let backlog = SleepBacklogDriver(link: BacklogLink(session: self), automatic: request != .manual)
        var mayOpen = true
        if request != nil, !allDayOnly, epochArchiveStore.backlogPending != nil {
            // `syncing` so the Sync button and pull-to-refresh show the pull as the sync it is;
            // `backlogPulling` for the WHOLE pull so the frame handler keeps every page on the orphan
            // path, including one that lands between asks (never in the last drain's finished buffer).
            // Cleared before the bank below with no suspension in between, so that bank takes them all.
            syncing = true
            backlogPulling = true
            mayOpen = await backlog.pullBeforeOpen()
            backlogPulling = false
            // A cancel during the pull (`invalidate()` on a link drop or session swap, a live read or
            // calibration taking the ring) must end this drain here, as a master drain cancelled at
            // the same point does. The pull is the drain's first suspension point, so carrying on
            // would re-run the prelude, set `syncing` again and let `finalizeSync` commit on a
            // torn-down session. Every page the pull brought is already banked through the orphan
            // path, so nothing is lost; the pending backlog stays set for the next sync.
            if Task.isCancelled {
                syncing = false
                if inBackground { endDrainAssertion() }
                return
            }
        }
        flushDrainedToArchive()                  // bank any pages a prior interrupted drain left uncommitted (#119)
        bankUnattributedRecords(restage: false)  // …and any orphaned pages (adopted below, so no re-stage)
        // Both banks above are durable, so the pending in-drain debounce has nothing left to save;
        // clear it so this drain's hold window starts at its own first page. (#188 follow-up)
        inDrainBankTask?.cancel(); inDrainBankTask = nil
        inDrainFirstUnbankedAt = nil
        rehydratedCounters.removeAll()
        bulkRecords.removeAll()
        // ADOPT orphaned pages (#188). They are physically in hand and already durable in the
        // archive, but `historySamples` and the sleep commit both run off `bulkRecords` — so without
        // this an orphaned night would sit on disk and never reach Health or the summary. Adopted
        // BEFORE `drainChannel` snapshots `recordsAtStart`, so `recordsAdded` stays an honest
        // measure of what THIS attempt pulled off the wire.
        adoptedRecordCount = pendingAdoption.count
        lastAdoptedRecordCount = adoptedRecordCount   // survives the commit-time consume, for the log
        bulkRecords = pendingAdoption
        pendingAdoption.removeAll()
        if adoptedRecordCount > 0 {
            ringLog.notice("sync: adopted \(self.adoptedRecordCount) orphaned records into this drain (#188)")
        }
        // …and RE-HYDRATE any archive records that were banked but never reached LocalStore.
        //
        // The eager in-drain bank makes the RAW records durable, and `restageFromArchive` rebuilds the
        // sleep SUMMARY from them — but `BulkSleep.samples` runs only off `bulkRecords`, so a night
        // recovered from the bank healed its summary while its per-epoch HR/HRV/SpO₂/RR stayed
        // stranded on disk forever. Folding them into THIS drain's buffer is what finally closes that:
        // they ride the drain's single `persist(historySamples)` call.
        //
        // ⚠️ WHY HERE AND NOT A SECOND `persist` CALL. `SyncCursor` is strictly forward-only, but
        // `LocalStore.ingest` filters a batch against the PRE-batch watermark and advances once — so
        // out-of-order timestamps are safe WITHIN one batch and unsafe ACROSS two. A standalone
        // persist of the archive would push the watermark to the newest epoch we hold and then
        // silently reject this drain's own all-day channel, which legitimately carries OLDER records
        // than the sleep channel. Adoption keeps it to one batch, so ordering cannot bite.
        //
        // Deliberately NOT counted in `adoptedRecordCount`: that value is sleep-commit CREDIT
        // (`HistoryCommitGate`), and re-hydrated records must not, on their own, earn a re-stage.
        let stranded = strandedArchiveRecords(alreadyHeld: bulkRecords)
        rehydratedCounters = Set(stranded.map(\.counter))
        if !stranded.isEmpty {
            bulkRecords += stranded
            ringLog.notice("sync: re-hydrated \(stranded.count) banked-but-unpersisted archive records into this drain")
            observability.recordMetricEvent(source: "history-orphan",
                                            detail: "rehydrated=\(stranded.count) (banked but never sample-persisted)")
        }
        bulkFinalized = false                    // fresh capture — uncommitted until finalizeSync
        historySamples.removeAll()
        drainTraces.removeAll()
        drainLastOpenedChannel = nil
        nightRecordsOnOtherChannels = 0
        activeDrainTrace = nil
        // Do NOT wipe the staged sleep here. A periodic drain often returns EMPTY (nothing un-synced),
        // and `finalizeSync`'s empty branch deliberately doesn't re-stage; wiping first would blank
        // `sleepSegments`/`stagedSegments` and `flushHealth` reads those live (no store fallback), so
        // last night's Health sleep-mirror could be skipped until the next non-empty drain. Keep the
        // last staged night standing — a non-empty drain overwrites it via `commitDrainedRecords`,
        // and a night that ages out of the archive is harmless to retain (the `.sleep` cursor blocks
        // re-writes and the dashboard reads the persisted summary, not these).
        syncing = true
        syncStatus = nil
        drainCountsByLabel.removeAll()
        // Channel order (#daytime-bg-drain). Two channels: 0x00 = sleep/overnight history (+ idle
        // epochs); 0x03 = awake/all-day log (activity HR + ~10-min daytime SpO₂, same 23-byte schema
        // → same BulkSleep decode → Health; the official app drains it too — pulling only 0x00 was
        // why daytime SpO₂ went stale, #99). Each drains to its own 0x50 end-of-history, or an iOS
        // task-cut that `flushDrainedToArchive` banks → resumes next wake (NEVER a mid-stream
        // truncation). WHICH goes first matters in the BACKGROUND, where the BGAppRefresh window is
        // ~30 s and iOS often cuts it ("ended early"):
        //   • BACKGROUND → ALL-DAY (0x03) FIRST — it carries the daytime HR / steps / RR / SpO₂ the
        //     background wake exists to refresh, so going first guarantees today's vitals land before
        //     the short window closes. The sleep channel can NO-ACK on a daytime cursor and burn the
        //     whole window on a timeout before all-day ever opens (device-observed 2026-07-13: sleep
        //     no-ack added=0, then all-day added=173) — so sleep-first was starving the wanted data.
        //   • FOREGROUND → SLEEP (0x00) FIRST, unchanged — the window is long and the morning
        //     overnight catch-up (the big sleep backlog) should complete first.
        // Safe to reorder: firmware assigns each epoch to exactly ONE channel (🟢 0 % counter
        // overlap), each channel self-advances its OWN resume pointer, and the union commit in
        // `finalizeSync` is order-independent. `allDayOnly` (the workout prime) still skips sleep
        // entirely — never touching the sleep pointer overnight (#119).
        //
        // EXCEPTION — the morning overnight CATCH-UP stays sleep-FIRST even in the background (#119):
        // shortly after the sleep window ends, the night accumulated untouched under overnight-quiet,
        // so the big sleep backlog must land BEFORE you open the app. Detect it by proximity to the
        // window's end (fresh here — the 0x11/descriptor wake path refreshes the window before this);
        // ordinary daytime background refreshes (far from wake) keep all-day-first. Worst case if
        // mis-timed is a delayed — never dropped — "Last night" summary that self-heals on the next
        // wake / foreground open (adversarial review 2026-07-13, wf verify-drain-reorder-dataloss).
        // The order described above now lives in the pure, unit-tested `HistoryDrainPlan` rather
        // than in inline booleans here — same behaviour, but the #119 invariant (the `allDayOnly`
        // workout prime must NEVER schedule the sleep channel) is locked by tests instead of prose.
        //
        // Automatic workout recognition is ring-side, but its store-and-forward 10-second samples
        // live on channel 0x02 — `HistoryDrainPlan` appends it foreground-only and last. In the
        // background it never shares the vitals' window: this drain commits and writes Health first,
        // and `startWorkoutPassIfOwed` reads the channel afterwards.
        //
        // Consume the resume hint ONCE, win or lose (#reconnect) — a channel that lost the race
        // against the last session replacement gets first crack this pass. It is handed to
        // `steps(…)` rather than applied to its result, because `steps` is where the gate lives:
        // the hint may reorder ONLY the plain foreground plan, never the background all-day-first
        // order or the morning catch-up. See `HistoryDrainPlan.resuming` for the four guards that
        // separate this from the standing reorder heuristic rejected above.
        let hint = resumeChannelHint
        resumeChannelHint = nil
        let plan = HistoryDrainPlan.steps(
            inBackground: inBackground,
            allDayOnly: allDayOnly,
            sportEnabled: automaticWorkoutDetectionEnabled,
            now: Date(),
            nightWindowEnd: nightWindow?.end,
            morningCatchUpWindow: Self.morningCatchUpWindow,
            resumeHint: hint)
        for step in plan where mayOpen {
            if Task.isCancelled { break }
            // HALF-NIGHT SYNC (2026-09-28): a channel that goes quiet with no `0x50` after adding
            // records is reopened while each round keeps yielding NEW records (`DrainContinuation`),
            // so the whole backlog lands in THIS sync and the night is staged once, complete —
            // instead of being staged from its first few minutes and trickling in over hours.
            // Progress is counted in UNIQUE record counters: `bulkRecords` is append-only, so a
            // ring re-sending pages would otherwise read as progress. Never for the sport channel
            // (its yield is `historicalSportSamples`, and its review data is not time-critical).
            // The workout-start prime (`allDayOnly`) gets NO continuation: its short budget exists to
            // put the ring into measuring mode, and overrunning it degrades the workout to live-poll.
            // TRICKLED BACKLOG (decision 103a): on the sleep channel an `0x50` no longer ends it while
            // the newest delivered epoch lags now by more than 20 min and the ring is still yielding;
            // `SleepBacklogDriver` keeps asking with bare `07`s inside its budget. The loop itself
            // lives there so the tests drive it.
            let continuationAllowed = !allDayOnly && step.channel != Command.syncChannelSport
            await backlog.drainStep(step, continuationAllowed: continuationAllowed)
        }
        backlog.finish()
        if mayOpen { await retryAllDayForActivitySession(request: request, allDayOnly: allDayOnly) }
        lastDrainSummary = Self.drainSummary(drainCountsByLabel, includesSport: automaticWorkoutDetectionEnabled)
        // Before the commit stamps the cadence clock the app-open throttle reads. The workout prime
        // is no sync of the day's history, so it changes nothing here.
        if automaticWorkoutDetectionEnabled, !allDayOnly { noteSportChannel(drainTraces) }
        finalizeSync()
        announceSettledWorkouts()
        if inBackground { await deliverBackgroundResults(trigger: wakeTrigger) }
        endDrainAssertion()
        // Only after a wake's drain: a BGTask (no trigger) still has its own Health write to do, and
        // tears the link down. The next wake reads what it left.
        if wakeTrigger != nil { startWorkoutPassIfOwed(afterDrain: true) }
    }

    // MARK: Workout pass (the sport channel, in the background)

    /// What this ring's sport channel still owes. Read and written through: a session swap must not
    /// carry a stale copy.
    private var sportLedger: SportDrainLedger {
        get {
            UserDefaults.standard.data(forKey: sportLedgerKey)
                .flatMap { try? JSONDecoder().decode(SportDrainLedger.self, from: $0) } ?? SportDrainLedger()
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: sportLedgerKey)
            }
        }
    }
    private var sportLedgerKey: String {
        "workout.automaticDetection.sportDrain.v1.\(peripheral.identifier.uuidString)"
    }

    private func noteSportChannel(_ traces: [HistoryChannelTrace]) {
        let now = Date()
        let activity = RingActivityDrain.activity(RingActivityEventLedger.load(),
                                                  ring: peripheral.identifier.uuidString, now: now)
        sportLedger.noteDrain(traces, activity: activity, now: now)
    }

    /// `foregroundSyncThrottled`, except that an open still syncs when the drain that throttles it left
    /// the sport channel owed.
    func openSyncThrottled(drainThrottled: Bool, interval: TimeInterval) -> Bool {
        guard drainThrottled, automaticWorkoutDetectionEnabled else { return drainThrottled }
        var ledger = sportLedger
        let throttled = ledger.openIsThrottled(drainThrottled: true, now: Date(), interval: interval)
        if ledger != sportLedger { sportLedger = ledger }
        return throttled
    }

    /// Read the owed sport channel on its own, after a background drain has committed and written
    /// Health, or on a later wake if that one had no time left. It owns `syncTask`, so nothing else
    /// automatic writes to the ring meanwhile, but not `syncing`: it is not a sync, commits nothing, and
    /// a stray `0x4c` page banks through the orphan path. A real sync, a live read, a calibration, a
    /// workout or a teardown takes the ring from it, and the channel stays owed.
    private func startWorkoutPassIfOwed(afterDrain: Bool) {
        guard automaticWorkoutDetectionEnabled, sportLedger.wantsPass(afterDrain: afterDrain, now: Date()),
              workoutPassTask == nil, syncTask == nil, probeTask == nil,
              ready, !syncing, !monitoring, !livePreparing, !workoutHolding, !calibrationCapturing,
              !holdsAutomaticPointerWalk(.keepalive) else { return }
        beginWorkoutPassAssertion()   // first: it is what extends a BLE wake's own few seconds
        let app = UIApplication.shared
        let left = app.applicationState == .active ? .greatestFiniteMagnitude : app.backgroundTimeRemaining
        guard SportDrainPolicy.mayOpenInBackground(secondsRemaining: left,
                                                   sleepBacklogPending: epochArchiveStore.backlogPending != nil) else {
            endWorkoutPassAssertion()
            if afterDrain {
                observability.recordMetricEvent(
                    source: "history-drain",
                    detail: "sport=deferred left=\(Int(min(left, 999)))s backlog=\(epochArchiveStore.backlogPending != nil)")
            }
            return
        }
        sportLedger.notePassStarted(now: Date())
        let task = Task { [weak self] in
            guard let self else { return }
            await self.runWorkoutPass()
        }
        workoutPassTask = task
        syncTask = task
    }

    private var workoutPassOwnsLink: Bool { workoutPassTask != nil && syncTask == workoutPassTask }

    /// Hand the ring to a sync that is about to start. The ring may still be sending the pass's stream:
    /// `waitOutStraySportStream` keeps the sync from opening a channel on top of it.
    private func yieldWorkoutPass() {
        guard workoutPassOwnsLink, let pass = workoutPassTask else { return }
        straySportStream = StraySportStream(pass: workoutPassTrace, now: Date())
        pass.cancel()
        syncTask = nil
    }

    /// Before a drain's first write: let a stopped pass's stream end, for at most
    /// `StraySportStream.waitCap`. `syncing` so everyone sees the sync that was asked for;
    /// `backlogPulling` so a stray `0x4c` stays on the orphan path. False when the drain was cancelled.
    private func waitOutStraySportStream() async -> Bool {
        guard straySportStream != nil else { return true }
        syncing = true
        backlogPulling = true
        let deadline = Date().addingTimeInterval(StraySportStream.waitCap)
        while let stray = straySportStream, !stray.isOver(now: Date()), Date() < deadline,
              canWriteCommands, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(250))
        }
        backlogPulling = false
        if straySportStream?.isOver(now: Date()) == true { straySportStream = nil }
        if Task.isCancelled { syncing = false; return false }
        return true
    }

    private func runWorkoutPass() async {
        workoutPassTrace = HistoryChannelTrace(label: HistoryDrainPlan.sportStep.label,
                                               channel: HistoryDrainPlan.sportStep.channel)
        let exit = await readSportChannel()
        if var trace = workoutPassTrace {
            workoutPassTrace = nil
            trace.finishedAt = Date()
            trace.exitReason = exit
            // Stopped with the ring still sending (its time ran out, a live read took the ring).
            if exit == .cancelled || exit == .hardTimeout, straySportStream?.isOver(now: Date()) ?? true {
                straySportStream = StraySportStream(pass: trace, now: Date())
            }
            noteSportChannel([trace])
            observability.recordMetricEvent(
                source: "history-drain",
                detail: Self.drainBreadcrumb(trigger: "workout-pass", trace: trace, corruptPages: corruptPage4CCount,
                                             delivered: [], activity: drainActivityFields()))
        }
        // Whoever took the ring already replaced or cleared `syncTask`; only release our own.
        if syncTask == workoutPassTask { syncTask = nil }
        workoutPassTask = nil
        announceSettledWorkouts()
        endWorkoutPassAssertion()
    }

    /// Open the sport channel up to now and wait for the ring to finish it. The frame handler acks and
    /// saves every `0x4d` page; this only decides when to stop (`SportDrainPolicy.passExit`).
    private func readSportChannel() async -> HistoryChannelExitReason {
        for cmd in [Command.status0, Command.syncUpToNow(channel: HistoryDrainPlan.sportStep.channel), Command.fetch] {
            if Task.isCancelled { return .cancelled }
            guard write(cmd) else {
                workoutPassTrace?.openWriteFailed = true
                return .linkUnusable
            }
            try? await Task.sleep(for: .milliseconds(300))
        }
        var tick = 0, quiet = 0, seen = 0
        while true {
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let trace = workoutPassTrace else { return .cancelled }
            tick += 1
            if trace.pageCount > seen { seen = trace.pageCount; quiet = 0 } else { quiet += 1 }
            let app = UIApplication.shared
            let inBackground = app.applicationState != .active
            if let exit = SportDrainPolicy.passExit(
                trace, tick: tick, quietTicks: quiet, linkUp: canWriteCommands, inBackground: inBackground,
                secondsRemaining: inBackground ? app.backgroundTimeRemaining : .greatestFiniteMagnitude) {
                return exit
            }
        }
    }

    private func beginWorkoutPassAssertion() {
        endWorkoutPassAssertion()
        workoutPassAssertion = UIApplication.shared.beginBackgroundTask(withName: "ring.workout.pass") { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.workoutPassTask?.cancel()
                self.endWorkoutPassAssertion()
            }
        }
    }

    private func endWorkoutPassAssertion() {
        guard workoutPassAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(workoutPassAssertion)
        workoutPassAssertion = .invalid
    }

    /// Decision 110b (#441): ONE all-day-only retry after an AUTOMATIC drain whose all-day channel came
    /// back `ack=true outcome=empty` while the ring has its own activity session open (or its descriptor
    /// reads non-idle) and the archive is stale. Whether to retry is `RingActivityDrain.decide`, tested
    /// row by row in the Kit; this only gathers its inputs and replays the workout prime's pre-drain
    /// steps (110a): one bare ask, then the all-day channel alone with no continuation. The ask goes out
    /// ONLY when the last channel this drain opened was all-day (110h(a), `RingActivityDrain.retryAsks`):
    /// after a sleep open it would be a sleep-pointer ask outside decision 103's rules, so the background
    /// `[all-day, sleep]` order gets the all-day reopen alone. It runs inside this drain, so its pages
    /// commit with the rest in `finalizeSync`. It never opens the sleep channel, never asks after a sleep
    /// open, never sends `06 03`, and sends nothing an automatic path does not already send.
    private func retryAllDayForActivitySession(request: HistoryDrainCadence.Request?, allDayOnly: Bool) async {
        let ring = peripheral.identifier.uuidString
        let now = Date()
        let outcome = RingActivityDrain.allDayOutcome(drainTraces)
        let stored = RingActivityRetryLedger.load()
        var retries = stored
        retries.noteDrain(ring: ring, allDayOutcome: outcome)
        let ledger = RingActivityEventLedger.load()
        let openStart = RingActivityDrain.activity(ledger, ring: ring, now: now) == .open
            ? RingActivityDrain.openSessionStart(ledger.events[ring] ?? [], now: now) : nil
        let inBackground = UIApplication.shared.applicationState == .background
        let decision = RingActivityDrain.decide(
            automatic: request == .automatic && !allDayOnly,
            allDayOutcome: outcome,
            openStart: openStart,
            descriptorMode: lastDescriptorMode,
            correction: ringClock.correction,
            isSpent: { retries.isSpent(ring: ring, key: $0, now: now) },
            backgroundSecondsRemaining: inBackground ? UIApplication.shared.backgroundTimeRemaining : nil,
            now: now,
            newestEpoch: { [self] in RingActivityDrain.newestEpoch(epochArchiveStore.load() + bulkRecords) },
            pointerQuiet: { [self] in holdsAutomaticPointerWalk(.keepalive) })
        guard case .retry(let key) = decision, !Task.isCancelled else {
            if retries != stored { retries.save() }
            return
        }
        let asks = RingActivityDrain.retryAsks(afterLastOpened: drainLastOpenedChannel)
        ringLog.notice("sync: all-day empty while the ring's activity session is open — one all-day retry (\(key.id, privacy: .public), ask=\(asks))")
        let recordsBefore = bulkRecords.count
        let trigger = historySyncTrigger
        historySyncTrigger = RingActivityDrain.retryTrigger
        if asks { _ = await backlogAsk(inDrain: true) }
        let steps = HistoryDrainPlan.steps(inBackground: inBackground, allDayOnly: true, sportEnabled: false,
                                           now: now, nightWindowEnd: nil)
        for step in steps where !Task.isCancelled {
            await drainChannel(channel: step.channel, label: step.label, allowContinuation: false)
        }
        historySyncTrigger = trigger
        retries.noteRetry(ring: ring, key: key, delivered: bulkRecords.count > recordsBefore, now: Date())
        retries.save()
    }

    /// One round of a plan step for `SleepBacklogDriver`: what the per-step loop did around
    /// `drainChannel` before the loop moved into the Kit.
    private func drainBacklogRound(_ step: HistoryDrainPlan.Step, round: Int,
                                   allowContinuation: Bool) async -> SleepBacklogRound {
        if round > 0 {
            ringLog.notice("sync: ch=\(step.label, privacy: .public) quiet without 0x50 after new records — reopening (round \(round))")
        }
        let countBefore = bulkRecords.count
        await drainChannel(channel: step.channel, label: step.label, reopenRound: round,
                           allowContinuation: allowContinuation)
        // Only NIGHT records earn the restage — the all-day channel's routine daytime SpO₂
        // shares the layout (`HistoryCommitGate.isNightRecord`). Not for the workout prime.
        if !drainIsAllDayOnly, step.channel != Command.syncChannelSleep, bulkRecords.count > countBefore {
            let window = nightWindow
            nightRecordsOnOtherChannels += bulkRecords[countBefore...].filter {
                $0.layout == .sleepVitals
                    && HistoryCommitGate.isNightRecord($0.date(epoch: Command.syncEpoch), window: window)
            }.count
        }
        let delivered = countBefore < bulkRecords.count ? Array(bulkRecords[countBefore...]) : []
        return SleepBacklogRound(exitReason: drainTraces.last?.exitReason, delivered: delivered)
    }

    /// One bare `07 00 00` for `SleepBacklogDriver` (decision 103), and its answer: the pages until
    /// they go quiet for 3 s (or a `0x50` after them), or nothing within `backlogAskNoPageCap`.
    /// `inDrain`: a sync is open and the pages land in `bulkRecords`. Otherwise (the pending pull, run
    /// before any open) they bank through the orphan path and this returns what was banked. nil when
    /// the write did not go out. The driver asks #418's floor before every automatic ask.
    private func backlogAsk(inDrain: Bool) async -> [BulkRecord]? {
        let countBefore = bulkRecords.count
        backlogAskPages = 0
        backlogAskSawEnd = false
        backlogPullBanked.removeAll()
        defer { backlogPullBanked.removeAll() }
        guard write(Command.fetch) else { return nil }
        var tick = 0
        var quiet = 0
        var seen = 0
        while tick < Self.backlogAskCeiling {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled { break }
            tick += 1
            if backlogAskPages > seen { seen = backlogAskPages; quiet = 0 } else { quiet += 1 }
            if seen > 0 {
                if quiet >= 3 || (backlogAskSawEnd && quiet >= 1) { break }
            } else if backlogAskSawEnd || tick >= Self.backlogAskNoPageCap || !canWriteCommands {
                break
            }
        }
        if inDrain {
            return countBefore < bulkRecords.count ? Array(bulkRecords[countBefore...]) : []
        }
        bankUnattributedRecords(restage: false)
        return backlogPullBanked
    }

    /// Every counter this ring's phone side already holds: the archive, the adoption queue and the
    /// orphan buffer. A pull's ask is progress only if it brings a counter outside this set.
    private func backlogKnownCounters() -> Set<UInt32> {
        var known = Set(epochArchiveStore.load().map(\.counter))
        known.formUnion(pendingAdoption.map(\.counter))
        known.formUnion(unattributedBuffer.records.map(\.counter))
        return known
    }

    /// `SleepBacklogDriver`'s view of this session (decision 103).
    @MainActor
    final class BacklogLink: SleepBacklogLink {
        private unowned let session: RingSession

        init(session: RingSession) { self.session = session }

        var now: Date { Date() }
        var isCancelled: Bool { Task.isCancelled }
        var backgroundSecondsRemaining: TimeInterval? {
            UIApplication.shared.applicationState == .background ? UIApplication.shared.backgroundTimeRemaining : nil
        }
        func archivedCounters() -> Set<UInt32> { session.backlogKnownCounters() }
        func drainCounters() -> Set<UInt32> { Set(session.bulkRecords.map(\.counter)) }
        func drainRound(_ step: HistoryDrainPlan.Step, round: Int,
                        allowContinuation: Bool) async -> SleepBacklogRound {
            await session.drainBacklogRound(step, round: round, allowContinuation: allowContinuation)
        }
        func ask(inDrain: Bool) async -> [BulkRecord]? { await session.backlogAsk(inDrain: inDrain) }
        /// A backlog ask is the same bare `07 00 00` the idle keepalive sends, so it answers to the
        /// keepalive's hold (#418): held at 03:00, and in the lie-in until a walk.
        func holdsAutomaticAsk() -> Bool { session.holdsAutomaticPointerWalk(.keepalive) }
        func noteBacklog(_ detail: String) {
            RingBacklogBreadcrumbs.record(detail, into: session.observability)
        }
        var pending: BacklogPending? {
            get { session.epochArchiveStore.backlogPending }
            set { session.epochArchiveStore.setBacklogPending(newValue) }
        }
    }

    // MARK: Background drain delivery (#119)

    private func beginDrainAssertion() {
        endDrainAssertion()
        drainAssertion = UIApplication.shared.beginBackgroundTask(withName: "ring.history.drain") { [weak self] in
            // iOS is ending the window mid-drain: bank the captured pages (the next commit
            // re-stages them from the archive — nothing is lost) and release the assertion.
            MainActor.assumeIsolated {
                guard let self else { return }
                self.flushDrainedToArchive()
                self.endDrainAssertion()
            }
        }
    }

    private func endDrainAssertion() {
        guard drainAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(drainAssertion)
        drainAssertion = .invalid
    }

    private func beginDeliverAssertion() {
        endDeliverAssertion()
        deliverAssertion = UIApplication.shared.beginBackgroundTask(withName: "ring.history.deliver") { [weak self] in
            MainActor.assumeIsolated { self?.endDeliverAssertion() }
        }
    }

    private func endDeliverAssertion() {
        guard deliverAssertion != .invalid else { return }
        UIApplication.shared.endBackgroundTask(deliverAssertion)
        deliverAssertion = .invalid
    }

    /// A drain that ran while backgrounded delivers its own results (#119). For BLE-wake drains
    /// (`trigger != nil`) that means the Health flush the foreground would have done, plus an
    /// attributed Diagnostics record ("Last background run" finally means something). BGTask
    /// drains (trigger == nil) skip both — `RingBackgroundSyncService`/AppDelegate own their
    /// flush and record. EVERY background drain gets a shot at the morning notification; it's
    /// per-night deduped, so whichever path lands the finished night first posts it.
    private func deliverBackgroundResults(trigger: String?) async {
        // Its own assertion: the drain's may already have expired on a long morning drain (the 0x4c
        // page wakes carried the drain itself), and without one iOS suspends the app mid-flush, leaving
        // the night in the store but not in Health until the next wake.
        beginDeliverAssertion()
        defer { endDeliverAssertion() }
        if let trigger {
            let epochs = drainCountsByLabel.values.reduce(0, +)
            var wrote = false
            if HealthKitWriter.isAvailable, let localStore {
                let result = await HealthKitWriter().flushToHealth(store: localStore,
                                                                   sleepSegments: healthSleepSegments)
                wrote = result.wroteAnything
                if wrote { ObservabilityStore().recordHealthWrite() }
            }
            ObservabilityStore().recordSyncOutcome(
                kind: .cbWake,
                success: epochs > 0 || wrote,
                detail: "\(trigger): \(lastDrainSummary ?? "no summary")")
            // #146: evaluate body-vital alerts on THIS background wake-drain's data. The BGTask path
            // (AppDelegate) already evaluates after its drain; the hourly 0x11-wake path — the primary
            // all-day delivery — did not, so an over-threshold HR/SpO2/temp crossing that arrives on a
            // wake-drain would otherwise sit silent in the store until app-open. Pass `session: self`
            // so the evaluator also sees this drain's freshly-decoded `historySamples` on top of the
            // just-committed store batch. Placed OUTSIDE the HealthKit-available guard: alerts post
            // local notifications and are independent of Health-mirror authorization. The evaluator's
            // quiet-hours gate + per-notification `lastFired` backoff dedupe any overlap with the
            // BGTask path, and the whole await is covered by the deliver assertion taken above.
            if let localStore {
                // #183: freeze today's overnight-signals row FIRST, so the alert pass right below
                // reads a row computed from THIS drain rather than one lagging a sync. The engine is
                // idempotent (a day freezes once) and this is the primary all-day delivery path, so
                // it runs here and nowhere else in the BLE layer.
                //
                // The engine's one expensive input is the resting-HR daily series, so it is fetched
                // ONLY when the user has opted in and then shared with the fever path below
                // (`restingHRDailySeries`) instead of being scanned twice. Opted out → no series, no
                // engine run, and `evaluate` falls back to its original lazy fetch: the cost of this
                // wake-drain is then exactly what it was before #183. Nothing is substituted for a
                // missing series — the engine is simply not called.
                let alerts = HealthNotificationCenter()
                let restingHRDaily = UserDefaults.standard.bool(forKey: HeadacheDefaults.enabled)
                    ? await alerts.restingHRDailySeries(store: localStore) : nil
                if let restingHRDaily {
                    await HeadacheEngine().refreshToday(store: localStore, restingHR: restingHRDaily)
                }
                await alerts.evaluate(store: localStore, session: self,
                                      restingHRDaily: restingHRDaily)
            }
        }
        await postMorningSummaryIfNeeded()
    }

    /// UserDefaults key: the `night` stamp of the last sleep summary announced by notification.
    static let lastNotifiedNightKey = "morning.lastNotifiedNight"

    /// One lock-screen notification per night (#119 UX): "Last night: 7 h 25 min asleep",
    /// posted by the first background drain that lands the finished night — the user sees
    /// their sleep synced BEFORE opening the app, and opening it renders instantly from the
    /// store. Morning-only (never mid-night or afternoon), per-night deduped, quiet
    /// (provisional) authorization so it never interrupts.
    private func postMorningSummaryIfNeeded() async {
        guard let window = nightWindow else { return }
        let now = Date()
        let sinceWake = now.timeIntervalSince(window.end)
        guard sinceWake >= 0, sinceWake <= 6 * 3600 else { return }
        guard let localStore,
              let summary = try? localStore.recentSleepSummaries(limit: 1).first,
              summary.asleepMin > 0,
              now.timeIntervalSince(summary.updatedAt) < 15 * 60   // committed by THIS morning's drain
        else { return }
        let defaults = UserDefaults.standard
        let nightKey = summary.night.timeIntervalSince1970
        guard defaults.double(forKey: Self.lastNotifiedNightKey) != nightKey else { return }

        let center = UNUserNotificationCenter.current()
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            break
        case .notDetermined:
            let granted = (try? await center.requestAuthorization(options: [.alert, .sound, .provisional])) ?? false
            guard granted else { return }
        default:
            return
        }
        let content = UNMutableNotificationContent()
        let copy = Self.morningSummaryCopy(asleepMin: summary.asleepMin)
        content.title = copy.title
        content.body = copy.body
        try? await center.add(UNNotificationRequest(identifier: "morning.summary",
                                                    content: content, trigger: nil))
        defaults.set(nightKey, forKey: Self.lastNotifiedNightKey)
    }

    /// Open ONE history channel at cursor ≈ now and drain its 0x4c/0x47 pages — the frame handler
    /// folds 0x4c records into `bulkRecords` while `syncing`. Bounded by the channel's `0x50` end
    /// marker, by 3 s of quiet AFTER pages have started (a lost end-marker), or the `drainTickCap`
    /// backstop — which EXTENDS while pages are still streaming (see the loop), so
    /// nothing can hang the sync. `syncDone`/`syncQuietTicks` reset per channel so each channel's
    /// end-marker is awaited independently.
    private func drainChannel(channel: UInt8, label: String, reopenRound: Int = 0,
                              allowContinuation: Bool = false) async {
        syncDone = false
        syncQuietTicks = 0
        activeDrainPageCount = 0
        let recordsAtStart = bulkRecords.count
        let sportSamplesAtStart = historicalSportSamples.count
        let open = Command.syncUpToNow(channel: channel)
        var trace = HistoryChannelTrace(label: label, channel: channel)
        trace.recordsAtStart = recordsAtStart
        trace.reopenRound = reopenRound
        activeDrainTrace = trace
        if captureRawFrames {
            rawCaptureLog.append("# --- history drain channel \(label) (0x\(String(format: "%02X", channel))) ---")
        }
        ringLog.notice("sync: START ch=\(label, privacy: .public) open=\(open.map { String(format: "%02x", $0) }.joined(separator: " "), privacy: .public) (cursor≈now, §3)")
        print("[OC] sync START ch=\(label)")
        // Open at cursor ≈ NOW: the ring streams its un-delivered backlog on this channel up to now
        // and advances its own resume pointer (§3). `syncAll`'s far-future cursor returns empty.
        // status0 re-primes the SM3 challenge per channel (the second open may be re-challenged).
        // ⚠️ That last clause ("may be re-challenged") is an UNSOURCED hypothesis with no confidence
        // tag — keep the `status0` (harmless, and the official app does re-auth per connection) but
        // do NOT reason from it. In particular it is NOT a workaround for a per-connection open
        // limit: whether such a limit exists is an open 🟡 question (see `HistoryDrainPlan`), and
        // sending `01 00 00` before every open plainly does not prevent the failure this tester saw.
        // Track whether the open actually got onto the wire. `write` returns false when the link is
        // down/half-open and it dropped the bytes; before this, drainChannel ignored that and then
        // sat in the tick loop below for 12+ s waiting for a reply to a command the ring never
        // received — burning a bounded background window and reporting `noAck`, which reads as "the
        // ring refused" (see `HistoryChannelOutcome.linkDown`).
        var openDelivered = true
        drainLastOpenedChannel = channel
        for cmd in [Command.status0, open, Command.fetch] {   // 81 00 challenge → reactive SM3 auth (#54)
            if !write(cmd) { openDelivered = false }
            try? await Task.sleep(for: .milliseconds(300))
            if Task.isCancelled {
                // Was returning WITHOUT finishing the trace, leaving `activeDrainTrace` dangling and
                // this channel with no breadcrumb at all — the tick loop's cancel branch below always
                // finished it. Matched up so a cancelled channel is visible in diagnostics either way.
                finishActiveDrainTrace(.cancelled)
                return
            }
        }
        if !openDelivered {
            activeDrainTrace?.openWriteFailed = true
            ringLog.notice("sync: ch=\(label, privacy: .public) ABORT — link unusable, open never sent")
            print("[OC] sync ABORT ch=\(label) link-down")
            finishActiveDrainTrace(.linkUnusable)
            drainCountsByLabel[label, default: 0] += 0
            return
        }
        var firstPageTick: Int? = nil
        // EXTEND WHILE STREAMING, never cut. This was a fixed `for tick in 0 ..< 45`, i.e. an absolute
        // wall that fired even while the ring was mid-handoff. 🟢 2026-08-07: the whole-night catch-up
        // streamed for 43 s and its `0x50` end-of-history landed at ~55 s from the open — INSIDE the
        // old cap by about a second of scheduling luck. A longer night loses outright: the loop falls
        // through to `finishActiveDrainTrace(.hardTimeout)` below → `.partial` → `allowsSleepCommit`
        // is false → `HistoryCommitGate` denies `.stage`, so the night is banked but never staged and
        // the user sees no sleep summary.
        //
        // The cap now only bounds a channel that has gone QUIET: it extends by another `drainTickCap`
        // whenever the budget runs out while the channel has NOT taken its quiet exit, up to
        // `drainTickCeiling`. Every existing exit is untouched and still fires first: the `0x50`
        // end-marker (`syncDone`), the 3-quiet-tick rule, the 12 s empty-channel cut, cancellation and
        // the link-down bail. So this can only ever let a LIVE stream finish — it can never delay a
        // quiet channel, and it never shortens anything.
        //
        // ⚠️ Do NOT re-narrow this into a mid-stream cut; that is the known data-loss bug.
        var cap = Self.drainTickCap
        var tick = 0
        // Quiet-without-0x50 re-asks (`DrainContinuation.shouldNudge`), counted against progress in
        // UNIQUE record counters so a re-sent page cannot keep a finished channel alive.
        var nudgesWithoutProgress = 0
        var nudgesThisRound = 0
        var uniqueAtLastNudge = -1
        while tick < cap {
            try? await Task.sleep(for: .seconds(1))
            if Task.isCancelled {
                finishActiveDrainTrace(.cancelled)
                return
            }
            // Link died mid-drain with NOTHING received → stop waiting; no page can arrive on a
            // dead link no matter how long we sit here, so the rest of the budget is pure waste.
            //
            // ⚠️ GATED ON `activeDrainPageCount == 0` ON PURPOSE — do not "simplify" this to bail
            // whenever the link drops. Once pages HAVE arrived, the shipped path is: pages stop,
            // `syncQuietTicks` reaches 3, the loop exits `.quietAfterPages`, and
            // `HistoryChannelTrace.outcome` returns `.complete` (page4CCount > 0 && quietAfterPages)
            // — which is what lets the night COMMIT. Exiting `.linkUnusable` instead would fall
            // through to `.partial`, whose `allowsSleepCommit` is false, and a sleep drain that had
            // already delivered its pages would be silently discarded. That is the night-losing
            // regression this project has shipped before; the pages are banked either way, but the
            // classification decides whether they are staged. Zero pages can never be `.complete`,
            // so bailing there changes no verdict — it only stops the wait.
            if !canWriteCommands, activeDrainPageCount == 0 {
                ringLog.notice("sync: ch=\(label, privacy: .public) link lost at \(tick)s with no pages — abandoning channel")
                activeDrainTrace?.openWriteFailed = true
                finishActiveDrainTrace(.linkUnusable)
                break
            }
            // Count seconds since the last page that advanced the drain. The quiet-exit only
            // applies once pages have actually started this channel,
            // so a slow open can't cut the drain off before the stream begins — an empty channel
            // exits on its 0x50 (`syncDone`); only a lost 0x50 falls through to the tick backstop.
            // Exception: when the ring's 0x82 ACK carries byte[1]==0xff (pointer-at-end signal, 🟡),
            // we know no pages are coming. Apply the same 3-tick quiet exit without waiting for pages
            // to start — saves up to 42 s per empty channel (observed: all-day channel 2026-06-28).
            syncQuietTicks += 1
            let sawPages = activeDrainPageCount > 0
            let ackedEmpty = activeDrainTrace?.sawEmptyHistorySignal == true && !sawPages
            // Instrumentation (T3 tuning): log the first-page latency once so the empty-channel cap
            // below stays safely above it.
            if sawPages, firstPageTick == nil {
                firstPageTick = tick
                ringLog.notice("sync: ch=\(label, privacy: .public) first page at ~\(tick + 1)s")
            }
            // T3: a channel that has streamed ZERO pages and given NO end signal (no 0x50 `syncDone`,
            // no 0x82-ff `ackedEmpty`) would otherwise burn the full `drainTickCap`. Once ANY page lands, `sawPages`
            // is true and this never applies — so this only ever cuts a genuinely empty channel, above
            // first-page latency. Lossless: nothing acked-but-unbanked (no pages were streamed).
            if !sawPages, !ackedEmpty, !syncDone, tick + 1 >= Self.drainEmptyNoPagesCap {
                ringLog.notice("sync: ch=\(label, privacy: .public) empty (no pages, no end signal) — cut at \(tick + 1)s (T3)")
                finishActiveDrainTrace(.quietNoPages)
                break
            }
            // A nudge must NOT `continue` past the budget-extension step at the bottom of this loop:
            // reaching `cap` right after one would fall out as `.hardTimeout` → `.partial` → the
            // night banked but never staged. So it only suppresses THIS tick's exit check.
            var nudged = false
            if !syncDone, sawPages, syncQuietTicks >= 3 {
                let unique = Set(bulkRecords.map(\.counter)).count
                if uniqueAtLastNudge >= 0, unique > uniqueAtLastNudge { nudgesWithoutProgress = 0 }
                let backgrounded = UIApplication.shared.applicationState == .background
                if DrainContinuation.shouldNudge(
                    sawPages: true, sawEndMarker: false,
                    nudgesWithoutProgress: nudgesWithoutProgress, nudgesThisRound: nudgesThisRound,
                    tick: tick, ceiling: Self.drainTickCeiling,
                    inBackground: backgrounded,
                    backgroundSecondsRemaining: backgrounded ? UIApplication.shared.backgroundTimeRemaining : 0,
                    allowed: allowContinuation),
                   write(Command.fetch) {
                    // Pages arrived, the ring went quiet, and it never said it was done: ask once
                    // more before calling the channel finished (half-night sync, 2026-09-28).
                    nudgesWithoutProgress += 1
                    nudgesThisRound += 1
                    uniqueAtLastNudge = unique
                    syncQuietTicks = 0
                    // Read, THEN write — never both in one statement. `activeDrainTrace?.x = (activeDrainTrace?.x
                    // ?? 0) + 1` holds a modify access on this class property while the right-hand side
                    // reads it: a Swift exclusivity violation that ABORTS the app at runtime (build 55
                    // crashed on every nudging sync, 2026-09-29).
                    let nudges = (activeDrainTrace?.fetchNudges ?? 0) + 1
                    activeDrainTrace?.fetchNudges = nudges
                    ringLog.notice("sync: ch=\(label, privacy: .public) quiet without 0x50 at \(tick)s — fetch nudge")
                    nudged = true
                }
            }
            if !nudged, syncDone || (sawPages && syncQuietTicks >= 3) || (ackedEmpty && syncQuietTicks >= 3) {
                let added = channel == Command.syncChannelSport
                    ? self.historicalSportSamples.count - sportSamplesAtStart
                    : self.bulkRecords.count - recordsAtStart
                ringLog.notice("sync: ch=\(label, privacy: .public) drained at \(tick)s (done=\(self.syncDone), quiet=\(self.syncQuietTicks), ackedEmpty=\(ackedEmpty), records=\(self.bulkRecords.count))")
                print("[OC] sync DRAIN ch=\(label) added=\(added) ackedEmpty=\(ackedEmpty)")
                finishActiveDrainTrace(syncDone ? .endMarker : .quietAfterPages)
                break
            }
            tick += 1
            // Budget exhausted but the ring is STILL handing pages over → buy another `drainTickCap`
            // rather than cutting it off. Bounded by `drainTickCeiling`.
            //
            // "Still streaming" is defined by NOT having taken the quiet exit above, not by a fresh
            // page on this exact tick. ⚠️ An earlier revision tested `syncQuietTicks <= 1` and that
            // was WRONG: reaching here with pages means the 3-quiet-tick exit did not fire, so
            // `syncQuietTicks ∈ {1, 2}` — and the measured inter-page gap is 2.26 s against 1 s
            // ticks, so `<= 1` would refuse to extend roughly half the time, purely on tick phase.
            // A refused extension falls through to `.hardTimeout` → `.partial` →
            // `allowsSleepCommit == false` → the night is banked but never staged, which is the exact
            // harm this rule exists to prevent. `syncQuietTicks < 3` is provably always true at this
            // point; `DrainBudget` encodes and tests that reasoning so it cannot silently regress.
            if DrainBudget.shouldExtend(tick: tick, cap: cap, ceiling: Self.drainTickCeiling,
                                        sawPages: activeDrainPageCount > 0,
                                        quietTicks: syncQuietTicks) {
                cap = DrainBudget.extendedCap(cap: cap, step: Self.drainTickCap,
                                              ceiling: Self.drainTickCeiling)
                ringLog.notice("sync: ch=\(label, privacy: .public) still streaming at tick \(tick) — drain budget extended to \(cap) ticks")
            }
        }
        if activeDrainTrace != nil {
            let sawPages = activeDrainPageCount > 0
            finishActiveDrainTrace(sawPages ? .hardTimeout : .quietNoPages)
        }
        // Accumulated, not assigned: a reopened channel (`DrainContinuation`) runs this once per round.
        drainCountsByLabel[label, default: 0] += channel == Command.syncChannelSport
            ? historicalSportSamples.count - sportSamplesAtStart
            : bulkRecords.count - recordsAtStart
    }

    /// Probe one speculative sync-open channel into the forensic raw log. Uses the same
    /// cursor≈now open as the proven channels; if the selector is unsupported or empty it simply
    /// goes quiet after a short backstop. Unknown channels are treated as RE-only and are not fed
    /// into the normal decode/persist path here.
    private func captureProbeChannel(channel: UInt8) async {
        rawCaptureLog.append("# --- probe: channel 0x\(String(format: "%02X", channel)) at \(Date()) ---")
        write(Command.status0)
        try? await Task.sleep(for: .milliseconds(200))
        write(Command.syncUpToNow(channel: channel))
        try? await Task.sleep(for: .milliseconds(200))
        write(Command.fetch)
        var lastCount = rawCaptureLog.count
        var quiet = 0
        for _ in 0..<40 {
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { break }
            if rawCaptureLog.count == lastCount {
                quiet += 1
                if quiet >= 5 { break }
            } else {
                quiet = 0
                lastCount = rawCaptureLog.count
            }
        }
    }

    /// Commit a freshly-captured batch of epoch records. A history-sync drain (`finalizeSync`), the
    /// live-enter backlog drain, AND the stop-time safety net all funnel through here, so every
    /// capture path stitches identically — fold the batch into the rolling EpochArchive and re-stage
    /// LAST night from the UNION. Centralising this means no path can persist a partial slice that
    /// overwrites a fuller summary, the archive stays complete regardless of which path drained the
    /// tail, and the periodic-drain cadence clock is stamped once per commit. Caller guarantees
    /// `!bulkRecords.isEmpty`.
    ///
    /// Each drain returns only the slice since the last (the ring advances its resume pointer on
    /// ACK), and the motion channel staging needs survives ONLY in the persisted raw records —
    /// derived HR/HRV/SpO₂ samples can't reconstruct it. `latestNightRecords` scopes the (possibly
    /// multi-night) union to LAST night so staging never picks the prior night (`findSleep` returns
    /// the earliest block) or a daytime nap.
    private func commitDrainedRecords() {
        epochArchiveStore.recordDrain()
        var anomalies = DecodeAnomaly.detect(records: bulkRecords)
        if DecodeAnomaly.hasSustainedTemperatureAnomaly(nightTemperatureLog.map(\.celsius)) {
            anomalies.insert(.skinTempOutOfPhysicalRange)
        }
        lastSyncAnomalies = anomalies
        if !anomalies.isEmpty {
            let names = anomalies.map(\.rawValue).joined(separator: ", ")
            ringLog.error("decode anomaly detected: \(names, privacy: .public) — possible firmware/format drift")
        }
        let temps = wearTemperatureSamples()
        let union = epochArchiveStore.merge(bulkRecords)
        let nightScope = BulkSleep.latestNight(from: union, temperatures: temps)
        RingSleepVetoBreadcrumbs.record(nightScope, into: observability)   // decision 120d
        let nightRecords = nightScope.records
        let sleepTrace = drainTraces.first { $0.label == "sleep" }
        let sleepOutcome = sleepTrace?.outcome
        // The staging decision lives in `OpenCircuitKit.HistoryCommitGate` so its two rules — the
        // conservative "only a `.complete` drain may overwrite a stored night" and the #188
        // adopted-night rescue — are asserted by tests rather than inferred from this call site.
        let commitDecision = HistoryCommitGate.decide(
            outcome: sleepOutcome,
            recordsAdded: sleepTrace?.recordsAdded ?? 0,
            adoptedRecordCount: adoptedRecordCount,
            nightRecordsOnOtherChannels: nightRecordsOnOtherChannels)
        // TEMP DIAGNOSTIC (sleep-empty investigation): pinpoint which stage of the staging pipeline
        // loses the night — archive union size, the night-scoped slice `latestNightRecords` picked,
        // and whether `mainSleep`'s motion-based block detector finds anything at all in that slice.
        // Remove once the root cause is confirmed.
        let mainSleepBlock = BulkSleep.mainSleep(from: nightRecords, temperatures: temps)
        ringLog.notice("sleep-diag: union=\(union.count) nightRecords=\(nightRecords.count) temps=\(temps.count) mainSleep=\(mainSleepBlock != nil ? "\(mainSleepBlock!.start)..\(mainSleepBlock!.end)" : "nil", privacy: .public)")
        // HealthKit path: THIS batch's new samples (the SyncCursor dedups against what's written).
        // The HRV POOLING VERDICT, however, is measured on the 30-h archive union (#185 regression):
        // a single drain is far too short to judge, and gating on the slice would either ship the
        // disagreeing device's ~15 ms HRV deficit or gut the Gen-2/Gen-3 recovery. Per-ring
        // namespacing on EpochArchiveStore means the calibration pool can never mix two rings.
        // The verdict CARRIES MEMORY. `hrvPooling` is recomputed from a 30-h rolling union on every
        // commit and this function has three call sites, so a memoryless gate would let one night be
        // committed under two verdicts — a nightly HRV mean that is an artifact of BGTask scheduling.
        // Worse, both of its pools are conditioned on the ring's quiet tail, so `.noEvidence`
        // correlates with RESTLESSNESS (the physiology being measured), and the forward-only
        // SyncCursor means a suppressed slice is never re-offered. So: persist the last DECIDED
        // verdict per ring, and treat `.noEvidence` as "keep the previous decision", falling back to
        // suppression only before the first-ever decision — 🟢 measured as the right cold-start
        // default (default-open still leaks −2.77 ms into the disagreeing device's FIRST day, which
        // is the day that becomes its `VitalsBaseline.overnightHRV`). (Adversarial review.)
        let measuredVerdict = BulkSleep.hrvPooling(union)
        let hrvVerdict: BulkSleep.HRVPooling
        if measuredVerdict == .noEvidence {
            hrvVerdict = epochArchiveStore.loadHRVPoolingVerdict() ?? .noEvidence
        } else {
            hrvVerdict = measuredVerdict
            epochArchiveStore.saveHRVPoolingVerdict(measuredVerdict)
        }
        historySamples = BulkSleep.samples(from: persistedBeforeShift.unpersisted(bulkRecords), verdict: hrvVerdict)
        // Breadcrumb. A silent verdict flip (firmware that stops zeroing sleep-vitals tails would
        // starve the reference pool → permanent `.noEvidence`) is otherwise invisible: it shows up
        // only as a quietly thinner HRV chart. `ringLog` is os_log and NEVER reaches a tester's
        // Diagnostics export, so this ALSO goes to ObservabilityStore, which does. (Review.)
        let hrvDetail = "measured=\(measuredVerdict) effective=\(hrvVerdict) union=\(union.count) slice=\(bulkRecords.count)"
        observability.recordMetricEvent(source: "hrv-pool", detail: hrvDetail)
        ringLog.notice("hrv-pool: \(hrvDetail, privacy: .public)")
        // Sleep staging + persistence are conservative: a partial / PPG-only / no-ack sleep drain
        // must NOT overwrite a fuller stored night. We still keep the raw records + scalar samples.
        var committedSleep = false
        var stagedThisDrain = false
        if commitDecision == .stage {
            stagedThisDrain = true
            sleepSegments = BulkSleep.sleepSegments(from: nightRecords, temperatures: temps)   // wear gate (#41)
            stagedSegments = overnightStagedSegments(from: nightRecords, archive: union)   // overnight gate (review #1)
            persistSleepAndSteps(nightRecords: nightRecords, archive: union)
            // Persist segments to the archive store so they survive session teardown. Without this,
            // a background task expiry or session reconnect clears the in-memory arrays and
            // `flushHealth()` fires with empty segments — sleep is permanently stranded in
            // StoredSleepSummary and never reaches HealthKit. The `.sleep` cursor prevents re-writes.
            // A pass that staged NOTHING is a no-op inside the store (it must not erase the last-good
            // fallback — see `savePendingSleepSegments`), so say which of the two happened rather than
            // logging "saved 0" for a write that never ran.
            let publishedSegments = !sleepSegments.isEmpty || !stagedSegments.isEmpty
            epochArchiveStore.savePendingSleepSegments(coarse: sleepSegments, staged: stagedSegments)
            ringLog.notice("sleep-persist: \(publishedSegments ? "saved" : "STAGED NOTHING — kept previously persisted", privacy: .public) coarse=\(self.sleepSegments.count) staged=\(self.stagedSegments.count) segments to archive (survives teardown)")
            print("[OC] sleep COMMITTED coarse=\(self.sleepSegments.count) staged=\(self.stagedSegments.count)")
            // #204: "committed" now means the STORE took it, not that we walked the stage path.
            committedSleep = lastSleepPersistOutcome?.wroteRow ?? false
        } else {
            if let sleepOutcome {
                let detail = "outcome=\(sleepOutcome.rawValue) recordsAdded=\(sleepTrace?.recordsAdded ?? 0) 4c=\(sleepTrace?.page4CCount ?? 0) 47=\(sleepTrace?.page47Count ?? 0) 50=\(sleepTrace?.endMarkerCount ?? 0) decision=\(commitDecision.rawValue)"
                observability.recordMetricEvent(source: "sleep-sync", detail: detail)
                ringLog.notice("sleep: skip re-stage/persist — \(detail, privacy: .public)")
            }
            if commitDecision == .restageFromArchive {
                ringLog.notice("sleep: this drain may not stage its own slice, but \(self.adoptedRecordCount) adopted + \(self.nightRecordsOnOtherChannels) night-on-other-channel records are in the archive — re-staging from the union (#188)")
                let restaged = restageFromArchive()
                stagedThisDrain = restaged != nil
                committedSleep = restaged?.wroteRow ?? false
            }
        }
        // TEMP DIAGNOSTIC (HR-not-recording investigation): how many of THIS drain's raw records
        // decoded a valid HR (byte[4]) vs how many HR samples that produced, BEFORE ingest. If this
        // shows 0, the decode itself is the problem (bad records this drain); if it's >0 but the
        // local store still isn't growing, the problem is downstream in `persist`/`ingest`. Remove
        // once the root cause is confirmed.
        let decodedHRCount = bulkRecords.compactMap(\.heartRate).count
        let hrSampleCount = historySamples.filter { $0.kind == .heartRate }.count
        ringLog.notice("hr-diag: bulkRecords=\(self.bulkRecords.count) decodedHR=\(decodedHRCount) hrSamplesPreIngest=\(hrSampleCount)")
        persist(historySamples)   // auto-persist HR/HRV/SpO2 for the dashboard
        // Everything in this buffer has now been through `persist`, so retire it from the
        // banked-but-unpersisted ledger. Unconditional by design — see `clearUnpersisted`. (#188)
        epochArchiveStore.clearUnpersisted(bulkRecords.map(\.counter))
        // A drain that did not stage reports NO outcome rather than the previous drain's — a stale
        // `updated` on an empty poll would read as "last night landed just now".
        recordHistorySyncEvidence(nightRow: stagedThisDrain ? lastSleepPersistOutcome : nil)
        bulkFinalized = true      // committed — the stop-time safety net can skip these records
        // Consume the adoption credit (#188). `commitDrainedRecords` has three call sites
        // (`finalizeSync`, `startLiveMonitoring`, `stopLiveMonitoring`); leaving this set would let a
        // LATER commit with no fresh records inherit a stale "has fresh records" and re-stage a night
        // it never pulled — exactly the kind of unearned commit `allowsSleepCommit` exists to block.
        adoptedRecordCount = 0
    }

    /// Durably merge any not-yet-committed drained pages into the persisted EpochArchive BEFORE they're
    /// dropped. Archive-only (no re-stage); idempotent (EpochArchive dedups by counter). A drain can be
    /// superseded before it reaches `finalizeSync` — `startLiveMonitoring`/`performHistoryDrain` wipe
    /// `bulkRecords` up front and `invalidate()` cancels `syncTask` without committing — and the ring
    /// won't re-send those epochs (cursor≈now self-advances its resume pointer on ACK), so without this
    /// they left PERMANENT holes in the committed archive even though they reached the phone (the gap
    /// behind Randy's truncated sleep, #119). Cheap: fires only at the few supersession points, not per
    /// page. The follow-up `restageFromArchive()` turns the retained pages into a summary.
    private func flushDrainedToArchive() {
        guard !bulkRecords.isEmpty, !bulkFinalized else { return }
        _ = epochArchiveStore.merge(bulkRecords)
        // Banked WITHOUT their samples — this is a teardown path, not a commit. Ledger them so the
        // next drain re-hydrates them into its `persist` (#188 follow-up).
        epochArchiveStore.markUnpersisted(bulkRecords.map(\.counter))
        ringLog.notice("sync: flushed \(self.bulkRecords.count) uncommitted page-records to archive before teardown")
    }

    /// Archive records that were banked (durable) but whose vitals samples never reached LocalStore,
    /// read from the explicit ledger `EpochArchiveStore` keeps for exactly this.
    ///
    /// Records already in hand are excluded so a re-hydration can never duplicate an adopted orphan:
    /// `EpochArchive.merge` dedups on the archive side, but `BulkSleep.samples` runs off the in-memory
    /// buffer and would otherwise emit the same epoch twice (and `LocalStore.ingest` has no
    /// within-batch dedup).
    ///
    /// On a healthy ring the ledger is empty and this returns `[]` every time.
    private func strandedArchiveRecords(alreadyHeld: [BulkRecord]) -> [BulkRecord] {
        let unpersisted = epochArchiveStore.loadUnpersistedCounters()
        guard !unpersisted.isEmpty else { return [] }
        return StrandedEpochLedger.select(archive: epochArchiveStore.load(),
                                          ledger: unpersisted,
                                          alreadyHeld: Set(alreadyHeld.map(\.counter)))
    }

    /// Arm a durable bank for the pages this drain has ALREADY ACKED but not yet committed
    /// (#188 follow-up).
    ///
    /// `write(Command.pageAck4C)` is unconditional and advances the ring's single resume pointer, so
    /// from the ack onward the phone holds the only copy. Until this existed that copy lived solely
    /// in `bulkRecords` until `commitDrainedRecords` — for the once-a-morning whole-night catch-up,
    /// tens of seconds of un-re-requestable data with no durability behind it.
    ///
    /// 🟢 MEASURED 2026-08-07 (Gen 2 Air / FR04.009, build 38): a 43 s burst delivered 119 contiguous
    /// records (01:31:47 → 06:26:46 local, 150 s cadence) terminated by a clean `0x50`, and not one
    /// reached the archive — while the epochs either side of the burst are both present. Every
    /// graceful teardown path banks correctly (`invalidate`, `stopLiveMonitoring`,
    /// `performHistoryDrain`, the background-assertion expiry), which leaves this window as the only
    /// one that can lose an acked page.
    ///
    /// Cadence lives in the pure `OpenCircuitKit.DrainBankCadence` so the "a continuous burst must
    /// still bank on the way through" half is unit-tested rather than inferred — the orphan path
    /// above shipped without that half and needed `unattributedMaxHold` added in review.
    private func scheduleInFlightDrainBank() {
        if inDrainFirstUnbankedAt == nil { inDrainFirstUnbankedAt = Date() }
        if DrainBankCadence.decide(firstUnbankedAt: inDrainFirstUnbankedAt, now: Date()) == .bankNow {
            bankInFlightDrainPages()
            return
        }
        inDrainBankTask?.cancel()
        inDrainBankTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(DrainBankCadence.quiet))
            guard !Task.isCancelled else { return }
            self?.bankInFlightDrainPages()
        }
    }

    /// Durably merge the in-flight drain's acked pages into the EpochArchive WITHOUT finalizing them.
    ///
    /// Deliberately does NOT set `bulkFinalized` and does NOT stage: `commitDrainedRecords` still
    /// runs at `finalizeSync` and remains the sole owner of staging, the sample path and the sleep
    /// summary. `EpochArchive.merge` is idempotent dedup-by-counter (`EpochArchive.swift:32-46`), so
    /// merging the same records again at commit is a no-op and can neither double-count nor reorder.
    private func bankInFlightDrainPages() {
        inDrainBankTask?.cancel(); inDrainBankTask = nil
        inDrainFirstUnbankedAt = nil          // a fresh hold window starts with the next page
        guard !bulkRecords.isEmpty, !bulkFinalized else { return }
        _ = epochArchiveStore.merge(bulkRecords)
        // Durable but NOT yet persisted as samples — `commitDrainedRecords` retires them.
        epochArchiveStore.markUnpersisted(bulkRecords.map(\.counter))
        ringLog.debug("sync: banked \(self.bulkRecords.count) in-flight drain records to archive (#188)")
    }

    /// Hold a `0x4c` page that arrived with NO drain open (#188). We have already acked it — the ring
    /// has dropped its copy — so the ONLY correct action is to keep it. Banking is debounced so one
    /// burst costs one archive write, and capped so a pathological stream can't grow unbounded.
    private func retainUnattributedPage(_ records: [BulkRecord]) {
        guard !records.isEmpty else { return }
        if unattributedFirstRetainedAt == nil { unattributedFirstRetainedAt = Date() }
        if unattributedBuffer.retain(records) {   // cap reached → bank now, never drop
            bankUnattributedRecords()
            return
        }
        // The debounce re-arms on EVERY page, so a continuous handoff (both testers' rings streamed
        // for ~40 s straight) would otherwise hold ALREADY-ACKED records in volatile memory for the
        // whole burst + 3 s, with no background assertion protecting it. Bound the total window too:
        // once the buffer is older than `unattributedMaxHold`, bank what we have and start a new
        // window. Banking is idempotent (EpochArchive dedups by counter), so splitting one burst
        // across two banks costs nothing. (#188 review)
        if let first = unattributedFirstRetainedAt,
           Date().timeIntervalSince(first) >= Self.unattributedMaxHold {
            bankUnattributedRecords()
            return
        }
        unattributedFlushTask?.cancel()
        unattributedFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.unattributedFlushQuiet)
            guard !Task.isCancelled else { return }
            self?.bankUnattributedRecords()
        }
    }

    /// Durably bank orphaned pages and surface them as a night. `EpochArchive.merge` dedups by
    /// counter (idempotent) and `saveSleepSummary` is merge-protected (`SleepSummaryMerge`), so this
    /// can only ever GROW a stored night, never shrink one.
    ///
    /// The `restageFromArchive()` at the end is what actually rescues the user-visible summary: when
    /// NO drain follows (the Gen 2 Air tester's 06:31 case — her only drain banked 3 records) the
    /// archive would otherwise hold a full night behind a summary that never got recomputed. It is
    /// skipped while `syncing`, because the in-flight drain's own `commitDrainedRecords` will stage
    /// the union anyway and re-staging underneath it would churn the card (`sleep-shrinks-per-sync`).
    ///
    /// `restage: false` is for callers that are ABOUT to stage anyway (`performHistoryDrain`, which
    /// adopts these records one line later) or that must stay cheap (`invalidate`, mid-teardown —
    /// the records are durable in the archive and the next session's `restageFromArchive` surfaces
    /// them). Banking itself is never optional.
    @discardableResult
    private func bankUnattributedRecords(restage: Bool = true) -> [BulkRecord] {
        unattributedFlushTask?.cancel(); unattributedFlushTask = nil
        guard !unattributedBuffer.isEmpty else { return [] }
        let pages = unattributedBuffer.pages
        let banked = unattributedBuffer.drain()
        unattributedFirstRetainedAt = nil            // a fresh hold window starts with the next page
        _ = epochArchiveStore.merge(banked)          // durability NOW — survives session teardown
        // Convert to vitals samples HERE, not at adoption (#188 review). `BulkSleep.samples` has
        // exactly one other call site — `commitDrainedRecords`, off `bulkRecords` — and
        // `pendingAdoption` is in-memory session state that `invalidate()` cannot carry across a
        // session SWAP, which is the very window these pages arrive in. Without this, a swap between
        // the bank and the next drain leaves a whole night of HR/HRV/SpO₂/RR durable in the archive
        // but permanently absent from LocalStore, Trends and Health — `restageFromArchive` writes
        // only the sleep summary and deliberately leaves `historySamples` alone.
        //
        // Uses the LAST DECIDED pooling verdict rather than recomputing: a banked slice is far too
        // short to judge HRV pooling on (#185), and banking is not a commit, so it must not move the
        // stored verdict. `persist` dedups through the forward-only SyncCursor, so the adoption path
        // re-persisting these same epochs later is a no-op.
        let bankVerdict = epochArchiveStore.loadHRVPoolingVerdict() ?? .noEvidence
        persist(BulkSleep.samples(from: banked, verdict: bankVerdict))
        pendingAdoption += banked                    // sleep-commit credit on the next drain
        if pendingAdoption.count > Self.unattributedRecordCap {
            pendingAdoption.removeFirst(pendingAdoption.count - Self.unattributedRecordCap)
        }
        let detail = Self.orphanBreadcrumb(banked: banked, pages: pages, syncing: syncing, monitoring: monitoring)
        observability.recordMetricEvent(source: "history-orphan", detail: detail)
        ringLog.notice("sync: banked \(banked.count) UNATTRIBUTED 0x4c records from \(pages) pages — arrived with no drain open (#188)")
        print("[OC] sync ORPHAN banked=\(banked.count) pages=\(pages)")
        // A backlog pull (decision 103b) banks page by page and is followed by its own drain's commit,
        // which stages the union once: re-staging under every ask would churn the card.
        if backlogPulling { backlogPullBanked += banked }
        if restage, !syncing, !backlogPulling { restageFromArchive() }
        return banked
    }

    /// The `history-orphan` breadcrumb: counts, then the banked epochs' range (decision 103d).
    static func orphanBreadcrumb(banked: [BulkRecord], pages: Int, syncing: Bool, monitoring: Bool,
                                 timeZone: TimeZone? = nil) -> String {
        "banked=\(banked.count) pages=\(pages) syncing=\(syncing) monitoring=\(monitoring) "
            + SleepBacklog.span(banked.map { $0.date(epoch: Command.syncEpoch) }, timeZone: timeZone)
    }

    /// Re-stage last night from the PERSISTED archive union (not the in-memory drain slice) and refresh
    /// the stored summary. Closes the loop on `flushDrainedToArchive`: pages that merged-on-arrival but
    /// never reached a non-empty `commitDrainedRecords` (an interrupted drain whose follow-up came back
    /// empty) would otherwise sit on disk while the summary stayed truncated. `saveSleepSummary` is
    /// merge-protected (SleepSummaryMerge) so this can only GROW a fuller night, never shrink one, and it
    /// leaves `historySamples` alone (no new HealthKit samples to write). Run once per session (at
    /// connect) so retained-but-unstaged data surfaces without churning the periodic empty-poll path.
    /// Returns what the re-staged night's write did, or nil when there was nothing to re-stage —
    /// so a caller can never report a PREVIOUS drain's outcome as this one's (#204).
    @discardableResult
    private func restageFromArchive() -> SleepPersistOutcome? {
        let union = epochArchiveStore.load()
        guard !union.isEmpty else { return nil }
        let temps = wearTemperatureSamples()
        let nightScope = BulkSleep.latestNight(from: union, temperatures: temps)
        RingSleepVetoBreadcrumbs.record(nightScope, into: observability)   // decision 120d
        let nightRecords = nightScope.records
        sleepSegments = BulkSleep.sleepSegments(from: nightRecords, temperatures: temps)
        stagedSegments = overnightStagedSegments(from: nightRecords, archive: union)
        persistSleepAndSteps(nightRecords: nightRecords, archive: union)
        ringLog.notice("sync: re-staged last night from archive union (\(union.count) epochs)")
        return lastSleepPersistOutcome
    }

    /// Decode a completed OSA `0x48` burst into a SpO₂ night summary (#91). Fired ~5 s after the
    /// last `0x48` frame (debounce). Issues no BLE writes and is off the sync resume-pointer
    /// contract, so it can neither stall the ring nor truncate a night. The decode (thousands of
    /// frames) runs off the main actor; the result is published back on the main actor.
    ///
    /// The buffer is NOT cleared on entry: if a mid-burst BLE stall > the debounce window splits the
    /// burst, this first fires on a partial set, then re-runs on the fuller buffer once the rest
    /// arrives — so the PUBLISHED summary reflects the whole night, not a slice. `osaDecoding`
    /// serializes the two decodes; the buffer is freed only once a burst decodes with no growth.
    private func finalizeOSABurst() {
        osaDebounceTask = nil
        guard !osaDecoding, !osaFrames.isEmpty else { return }
        osaDecoding = true
        let frames = osaFrames                 // value snapshot; keep the buffer for a stalled burst
        let count = frames.count
        ringLog.notice("OSA: decoding 0x48 burst — \(count) frames")
        Task.detached(priority: .utility) { [weak self] in
            let summary = OSASpO2.summarize(frames: frames)
            // Burst IDENTITY, computed on this same off-main pass. `dominantSessionFrames` is the
            // exact filter `summarize` applies, so `nightFrames`/`sessionCursor` describe the frames
            // the summary was actually built from — not the whole buffer, which can hold a re-dumped
            // previous night (a real capture held 13141 frames = one night plus a re-dump).
            let nightFrames = OSAWaveform.dominantSessionFrames(frames)
            let cursor = nightFrames.first.flatMap { OSAWaveform.sessionCursor(of: $0) }
            await MainActor.run {
                guard let self else { return }
                self.osaDecoding = false
                let provenance = OSABurstProvenance(
                    decodedAt: Date(), wireFrames: count, nightFrames: nightFrames.count,
                    sessionCursor: cursor, durationHours: summary?.durationHours)
                self.latestOSABurst = provenance
                // Persisted (unlike os_log, which no tester bundle carries) so "is this last night's
                // burst or a re-dump of an older one?" is answerable after the fact. The cursor is
                // the discriminator: two reports with the SAME cursor are the same night dumped twice.
                self.observability.recordMetricEvent(
                    source: "osa",
                    detail: "burst decoded wireFrames=\(count) nightFrames=\(nightFrames.count) cursor=\(cursor.map { String(format: "0x%08x", $0) } ?? "none") hours=\(summary.map { String(format: "%.2f", $0.durationHours) } ?? "none") windows=\(summary?.validWindows ?? 0)")
                if let summary {
                    self.latestOSASummary = summary
                    let attached = self.localStore?.applyOSASummary(summary) ?? false
                    ringLog.notice("""
                    OSA: SpO₂ avg=\(String(format: "%.1f", summary.averageSpO2))% \
                    min=\(String(format: "%.1f", summary.minSpO2))% \
                    t<90=\(Int(summary.timeBelow90Seconds))s ODI≈\(String(format: "%.1f", summary.odi)) \
                    windows=\(summary.validWindows) dur=\(String(format: "%.2f", summary.durationHours))h \
                    persisted=\(attached)
                    """)
                } else {
                    ringLog.notice("OSA: burst produced no usable SpO₂ series (too few clean windows)")
                }
                if self.osaFrames.count > count {
                    // The burst kept streaming during the decode (a stall split it) — re-run on the
                    // fuller buffer so the published summary is the WHOLE night, not the first slice.
                    self.osaDebounceTask?.cancel()
                    self.osaDebounceTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(for: Self.osaBurstQuiet)
                        guard !Task.isCancelled else { return }
                        self?.finalizeOSABurst()
                    }
                } else {
                    self.osaFrames.removeAll(keepingCapacity: false)   // burst complete → free frames
                    self.osaHitCap = false
                }
            }
        }
    }

    private func finalizeSync() {
        guard syncing else { return }
        persistDiagnosticsCaptureIfDirty()
        if bulkRecords.isEmpty {
            // An empty poll (the periodic cadence fires even with nothing un-synced) brings no new
            // epochs — nothing to stitch. Stamp the cadence clock and finalize WITHOUT re-staging /
            // re-saving / re-flushing, so a periodic drain doesn't churn the stored night.
            epochArchiveStore.recordDrain()
            ringLog.notice("sync: FINALIZE records=0 (no re-stage; cadence stamped)")
            print("[OC] sync FINALIZE records=0 (ring empty)")
            syncStatus = steps != nil
                ? String(localized: "Up to date — last night is likely already in the vitals dashboard. The ring clears history after each sync, so nothing new to fetch.")
                : String(localized: "No data received — make sure the ring is on your finger and nearby.")
            recordHistorySyncEvidence(nightRow: nil)
        } else {
            commitDrainedRecords()
            let sleepOutcome = drainTraces.first { $0.label == "sleep" }?.outcome
            ringLog.notice("sync: FINALIZE records=\(self.bulkRecords.count) samples=\(self.historySamples.count) sleepSegs=\(self.sleepSegments.count) sleepOutcome=\(sleepOutcome?.rawValue ?? "none", privacy: .public) steps=\(self.steps ?? -1)")
            print("[OC] sync FINALIZE records=\(self.bulkRecords.count) sleepSegs=\(self.sleepSegments.count) sleepOutcome=\(sleepOutcome?.rawValue ?? "none") steps=\(self.steps ?? -1)")
            // Count only what came off the WIRE: a drain that pulled nothing but re-hydrated banked
            // epochs must not report "Synced N epochs" (#188 follow-up).
            let wireRecords = bulkRecords.count - rehydratedCounters.count
            // ⚠️ This is the ONLY place `.empty` is load-bearing beyond `allowsSleepCommit`, so the
            // 2026-08-27 `.sportOnly` split is visible here: a sleep channel that returned no page
            // but picked up a stray `0x4d` (an OSA assessment pushes one at start —
            // `docs/RUNBOOK_OSA_APNEA.md`, §Opcodes) now reads `.sportOnly` and takes the "Partial
            // sync" branch where it used to say "Up to date". Deliberately NOT special-cased back:
            // a sleep open that delivered no epoch page and no ACK-clean empty IS worth surfacing,
            // and suppressing it would also have to suppress the `.noAck`-derived half of the same
            // case, which is a real fault. Cosmetic either way — nothing reads `syncStatus`.
            if let sleepOutcome, sleepOutcome != .complete, sleepOutcome != .empty {
                syncStatus = String(localized: "Partial sync — the rest will be fetched next time")
            } else if wireRecords > 0 {
                syncStatus = String(localized: "Synced")
            } else {
                syncStatus = String(localized: "Up to date")
            }
        }
        syncing = false
        syncTask = nil
        scheduleDeviceStatusRefresh(reason: "post-sync")
    }

    private func finishActiveDrainTrace(_ exitReason: HistoryChannelExitReason) {
        guard var trace = activeDrainTrace else { return }
        trace.finishedAt = Date()
        trace.recordsAtEnd = bulkRecords.count
        trace.exitReason = exitReason
        drainTraces.append(trace)
        // `4cBad` is the SESSION-cumulative count of acked-but-undecodable 0x4c pages (see
        // `corruptPage4CCount`). Reported here rather than as its own event so a burst of corrupt
        // pages cannot flood the observability ring buffer and evict the very evidence it explains —
        // one field on an event that already fires once per channel drain, and it is what turns
        // "this drain added fewer records than the ring had" into an attributable cause.
        // `4d`/`sport` are the sport channel's ONLY evidence: it streams no 0x4c and no 0x47, so
        // without them every sport drain read `outcome=empty added=0` in the one place a tester's
        // bundle surfaces drains (`DiagnosticsReport`'s "# History drains & burst decodes" section
        // reads these `history-drain` rows verbatim). `added` is a `bulkRecords` delta and is
        // STRUCTURALLY 0 on the sport channel — do not read it as "the sport drain pulled nothing".
        let start = min(trace.recordsAtStart, bulkRecords.count)
        observability.recordMetricEvent(
            source: "history-drain",
            detail: Self.drainBreadcrumb(trigger: historySyncTrigger, trace: trace, corruptPages: corruptPage4CCount,
                                         delivered: bulkRecords[start...].map { $0.date(epoch: Command.syncEpoch) },
                                         activity: drainActivityFields())
        )
        noteDrainForStallEvidence(trace)
        activeDrainTrace = nil
    }

    /// The `history-drain` breadcrumb. `first=`/`last=`/`jump=` are the delivered epochs' times
    /// (decision 103d): oldest, newest, and the largest gap of 6 min or more between consecutive ones.
    /// `activity` (decision 110d) is `RingActivityDrain.breadcrumbFields`: `act=` and `mode=`, appended last.
    static func drainBreadcrumb(trigger: String, trace: HistoryChannelTrace, corruptPages: Int, delivered: [Date],
                                timeZone: TimeZone? = nil, activity: String? = nil) -> String {
        "trigger=\(trigger) label=\(trace.label) outcome=\(trace.outcome.rawValue) ack=\(trace.sawSyncAck) 4c=\(trace.page4CCount) 4cBad=\(corruptPages) 47=\(trace.page47Count) 47ArchiveFailed=\(trace.page47ArchiveFailureCount ?? 0) 4d=\(trace.page4DCount ?? 0) sport=\(trace.sportSampleCount ?? 0) 50=\(trace.endMarkerCount) added=\(trace.recordsAdded) round=\(trace.reopenRound ?? 0) nudges=\(trace.fetchNudges ?? 0) "
            + SleepBacklog.span(delivered, timeZone: timeZone)
            + (activity.map { " " + $0 } ?? "")
    }

    /// Decision 110d: this ring's activity-session state and last descriptor work-mode for its
    /// `history-drain` lines. Read-only: the ledger and the last descriptor byte.
    private func drainActivityFields() -> String {
        RingActivityDrain.breadcrumbFields(
            activity: RingActivityDrain.activity(RingActivityEventLedger.load(), ring: peripheral.identifier.uuidString,
                                                 now: Date()),
            mode: lastDescriptorMode)
    }

    /// Feed `RecorderStall` one drain's worth of evidence. READ-ONLY with respect to the ring:
    /// this runs after the trace is sealed and touches no ack, no cursor and no resume pointer.
    ///
    /// Only channels that carry epochs can count as evidence (counting sport drains would
    /// manufacture a stall on every healthy workout sync). A drain that delivered newer epochs
    /// resets the counter even if the link dropped before the end signal.
    private func noteDrainForStallEvidence(_ trace: HistoryChannelTrace) {
        guard trace.label == HistoryDrainPlan.sleepStep.label
                || trace.label == HistoryDrainPlan.allDayStep.label else { return }
        let captured = bulkRecords.map { $0.date(epoch: Command.syncEpoch) }.max()
        epochArchiveStore.noteEpochDrain(headAt: captured, completed: RecorderStall.countsAsCompletedDrain(trace))
    }

    private func updateActiveDrainTrace(bytes: [UInt8]) {
        // Counted from the WIRE, before any decode (`HistoryChannelTrace.note`). The sport channel's
        // decoded yield is `sportSampleCount`, stamped in the 0x4d frame handler.
        activeDrainTrace?.note(frame: bytes)
    }

    static func handlePairedHistoryPage(_ wire: [UInt8], receivedAt: Date,
                                        context: PairedHistoryStore.Context, store: PairedHistoryStore?,
                                        trace: inout HistoryChannelTrace?, write: ([UInt8]) -> Void) {
        // The ring sends the sleep dump after this preamble. ACK all pages, including malformed ones.
        write(Command.pageAck47)
        // `page47Count` is counted from the wire by `HistoryChannelTrace.note(frame:)` in the frame
        // handler, as for every other page; only the archive failure is counted here.
        guard let store else { return }
        do {
            let receipt = try store.archive(wire, receivedAt: receivedAt, context: context)
            if case .quarantined(let reason) = receipt.page.disposition {
                ringLog.warning("0x47 paired history quarantined: \(reason.rawValue, privacy: .public)")
            }
        } catch {
            if var current = trace {
                current.page47ArchiveFailureCount = (current.page47ArchiveFailureCount ?? 0) + 1
                trace = current
            }
            ringLog.error("0x47 paired history archive failed: \(String(describing: error), privacy: .private)")
        }
    }

    /// ⚠️ `sleepCommitted` MEANS "A NIGHT ROW WAS WRITTEN" (#204). It used to mean "the stage path
    /// was taken", which is why a tester's export could report it `true` on drain after drain for a
    /// night that had no `StoredSleepSummary` row at all. `nightRowOutcome` names the branch, so a
    /// `false` here is never ambiguous: a deliberate keep (`keptFullerStoredNight`, `keptManualEdit`)
    /// is a healthy drain, while `noStagedSegments` / `deferredNightKeyMigration` /
    /// `refusedNightKeyCollision` / `failed` mean the wearer has nothing stored.
    ///
    /// ⚠️ `mergedRecordCount` and `rawRecordBlob` ARE THE SAME ARRAY (#203). Comparing the blob's
    /// record count against `mergedRecordCount` is therefore VACUOUS — it can never disagree, and it
    /// proves nothing about whether the export covers everything the app holds. See
    /// `ExportEngine.ArchiveCoverage` for the check that actually answers that.
    private func recordHistorySyncEvidence(nightRow: SleepPersistOutcome?) {
        let entry = HistorySyncEvidence(
            date: Date(),
            ringID: peripheral.identifier.uuidString,
            trigger: historySyncTrigger,
            sleepCommitted: nightRow?.wroteRow ?? false,
            stagedSleepSegments: sleepSegments.count,
            mergedRecordCount: bulkRecords.count,
            historySampleCount: historySamples.count,
            channels: drainTraces,
            rawRecordBlob: EpochArchive.encode(bulkRecords),
            nightRowOutcome: nightRow?.rawValue
        )
        observability.recordHistorySyncEvidence(entry)
    }

    /// Queue a device-status refresh for the next idle moment. Used after history syncs and after
    /// live monitoring tears down, because both often want an immediate steps/battery refresh but
    /// can overlap with a temporarily busy link.
    private func scheduleDeviceStatusRefresh(reason: String) {
        pendingDeviceStatusRefresh = true
        maybeRequestDeviceStatusRefresh(reason: reason)
    }

    /// Ask the ring for a fresh device-status descriptor (`0x10`/`0x87`) once the link is idle.
    /// The descriptor is the source for the "doesn't need overnight staging" metrics:
    /// today's step counter, battery %, charging state, case battery, and any live-only skin-temp
    /// snapshot. We try the proven command families in increasing strength: `fetch`, then
    /// `status0`→`fetch`, then `d0`→`fetch`. If the ring still stays quiet we leave the request
    /// queued so the next idle transition can retry.
    private func maybeRequestDeviceStatusRefresh(reason: String) {
        guard pendingDeviceStatusRefresh, postSyncStatusTask == nil else { return }
        // Not ready / busy / held by the sleep window or the overnight clock floor (#292): the request
        // stays queued for the next idle transition. Busy is answered before the gate is asked.
        switch pointerQuiet.statusRefresh(link: linkState(syncing: syncing), inSleepWindow: isInSleepWindow) {
        case .request:
            break
        case .waitNotReady:
            return
        case .deferBusy:
            ringLog.notice("status: defer device snapshot (\(reason, privacy: .public)) — busy (sync=\(self.syncing), monitor=\(self.monitoring), preparing=\(self.livePreparing), workout=\(self.workoutHolding), calibration=\(self.calibrationCapturing))")
            return
        case .deferHeld:
            ringLog.notice("status: defer device snapshot (\(reason, privacy: .public)) — overnight quiet, would walk the history pointer (0x07)")
            return
        }
        pendingDeviceStatusRefresh = false
        let previousBatteryFetch = batteryFetchedAt
        postSyncStatusTask = Task { [weak self] in
            guard let self else { return }
            defer { self.postSyncStatusTask = nil }
            ringLog.notice("status: request device snapshot (\(reason, privacy: .public))")
            self.write(Command.fetch)
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            if self.batteryFetchedAt == previousBatteryFetch {
                ringLog.notice("status: no device snapshot after fetch — re-prime status0 then fetch")
                self.write(Command.status0)
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                self.write(Command.fetch)
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled else { return }
            }
            if self.batteryFetchedAt == previousBatteryFetch {
                ringLog.notice("status: no device snapshot after status0/fetch — try d0 then fetch")
                self.write(Command.statusQuery)
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
                self.write(Command.fetch)
                try? await Task.sleep(for: .milliseconds(750))
                guard !Task.isCancelled else { return }
            }
            // A fresh device-status frame always carries battery too, so `batteryFetchedAt`
            // advancing is a reliable witness that steps/charger/case-state had the chance to
            // refresh. If it never moved, keep the request queued for the next idle transition.
            if self.batteryFetchedAt == previousBatteryFetch {
                self.pendingDeviceStatusRefresh = true
                ringLog.notice("status: no 0x10/0x87 device snapshot arrived (\(reason, privacy: .public)); will retry on the next idle transition")
            }
        }
    }


    /// Send one command. Returns whether it actually reached CoreBluetooth — `false` means the link
    /// was unusable and the bytes were DROPPED. Callers that need the ring to answer (the history
    /// drain's sync-open) must check this: silently dropping the open and then waiting out the full
    /// timeout for a reply that can never come is exactly how the all-day channel was being
    /// mis-reported as `noAck` for a whole day (see `HistoryDrainPlan`). Discardable because the
    /// callers without a submission policy (such as keepalives) can ignore the result.
    @discardableResult
    private func write(_ bytes: [UInt8]) -> Bool {
        guard let writeChar else {
            ringLog.warning("write DROPPED (no writeChar yet): \(bytes.map { String(format: "%02x", $0) }.joined(separator: " "), privacy: .public)")
            return false
        }
        guard canWriteCommands else {
            let state: String
            switch peripheral.state {
            case .connected: state = "connected"
            case .connecting: state = "connecting"
            case .disconnected: state = "disconnected"
            case .disconnecting: state = "disconnecting"
            @unknown default: state = "unknown"
            }
            let hex = bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
            let detail = "skipped state=\(state) ready=\(ready) notify=\(notifySubscribed) bytes=\(hex)"
            observability.recordMetricEvent(source: "ble-write", detail: detail)
            ringLog.warning("write SKIPPED (unusable link): \(detail, privacy: .public)")
            return false
        }
        if captureRawFrames {
            rawCaptureLog.append("Write 0x0802 " + bytes.map { String(format: "%02x", $0) }.joined(separator: " "))
        }
        ringLog.debug("→ write \(bytes.map { String(format: "%02x", $0) }.joined(separator: " "), privacy: .public)")
        // FR05.014 (#458): `status0` (01 00 00) is the PRE-session auth kick. Inside the ChaCha
        // session the ring reads it as "restart auth" and re-issues the 81 00 challenge, which tears
        // the session down (counters reset, in-flight commands leak plaintext). The official app never
        // sends it in-session. So once the session is open, drop status0 re-primes silently — the
        // 02 00 open already replaced it. 🟢 on-device: sessions that sent 01 00 01 got re-challenged;
        // the one that didn't drained the full history (sleep/PPG/HR/HRV) clean.
        if self.sessionCipher != nil, bytes == [0x01, 0x00, 0x00] {
            ringLog.notice("FR05.014 suppress in-session status0 (would force re-challenge)")   // machine
            return true
        }
        // FR05.014 (#458): once the session is open every command is a ChaCha20 frame
        // `header4 ‖ ct` (header = 0x80000000 | txCtr). Encrypt transparently so all existing
        // command flows (status0 / fetch / statusQuery / sync) drive the ring unchanged.
        // FR05.014 (#458): the encrypted ring's sync-open wants `02 00 <cur4> <ch> 01 38 3d b6 42 <xor>`
        // (13B + XOR checksum), not the legacy `…01 00` (9B). Rewrite the open here so all open call
        // sites stay unchanged. 🟡 `38 3d b6 42` is constant across this ring's captures; general
        // source not yet RE'd (bring-up constant, like the auth table was).
        var plain = bytes
        if self.encryptedProtocol, plain.count == 9,
           plain[0] == 0x02, plain[1] == 0x00, plain[7] == 0x01, plain[8] == 0x00 {
            plain = Array(plain[0..<8]) + [0x38, 0x3d, 0xb6, 0x42]
            plain.append(plain.reduce(0, ^))   // trailing XOR checksum over the 12 bytes
            ringLog.notice("FR05.014 open → \(plain.map { String(format: "%02x", $0) }.joined(separator: " "), privacy: .public)")   // machine
        } else if self.encryptedProtocol, plain.count >= 2 {
            // FR05.014 (#458): every command frame ends with a 1-byte XOR checksum of the preceding
            // bytes; the legacy builders leave a 00 placeholder there. Fill it in, or the ring
            // silently drops the command (noAck): fetch 07 00 00 → 07 00 07, live 95 00 00 → 95 00 95,
            // vibrate 0b 03 01 64 00 → …6d. 🟢 decoded from the official app's own HCI btsnoop.
            // Idempotent on frames already carrying a valid checksum (e.g. the plaintext auth reply).
            plain[plain.count - 1] = plain[0..<(plain.count - 1)].reduce(0, ^)
        }
        var outBytes = plain
        if let cipher = self.sessionCipher {
            let header = RingSessionCipher.txHeader(counter: self.txSessionCounter)
            self.txSessionCounter &+= 1
            outBytes = header + cipher.seal(plaintext: plain, header4: header)
        }
        // Write char advertises `write` (with response).
        peripheral.writeValue(Data(outBytes), for: writeChar, type: .withResponse)
        return true
    }

    /// Recover a half-open link. On a restored / already-connected reconnect, the persisted
    /// notify subscription can deliver frames before THIS session has matched the notify/write
    /// characteristics — discovery from `init` fires before the central is fully ready and
    /// silently no-ops, so `ready` is stuck false and page-acks get dropped (the ring then
    /// stalls waiting for an ack). Re-running discovery once data is actually flowing relands
    /// the characteristics → `ready` flips true → keepalive/sync resume. Throttled so a burst
    /// of frames doesn't spam discovery. Safe no-op once ready. (Ground-truthed from a device
    /// log: "write DROPPED (no writeChar yet)" with no preceding `ready=`.)
    func rediscoverIfNeeded() {
        guard !ready else { return }
        if let last = lastDiscoveryKick, Date().timeIntervalSince(last) < 2 { return }
        lastDiscoveryKick = Date()
        ringLog.notice("rediscover: link up but not ready (notify=\(self.notifyChar != nil), write=\(self.writeChar != nil)) — re-running discovery")
        peripheral.discoverServices(nil)
    }
}

extension RingSession: CBPeripheralDelegate {
    /// Link RSSI for Find My Ring (#96). Polled ~1 Hz while the locator screen is open; folded into
    /// the smoothed `ringRSSI` on the main actor.
    nonisolated func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        guard error == nil else { return }
        let value = RSSI.intValue
        Task { @MainActor in self.recordRSSI(value) }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let hasDataService = peripheral.services?.contains {
            $0.uuid == CBUUID(string: OpenCircuitKit.Transport.dataServiceUUID)
        } ?? false
        guard error == nil, hasDataService else {
            ringLog.error("service discovery failed (data service found=\(hasDataService)): \(error?.localizedDescription ?? "no error", privacy: .public)")
            Task { @MainActor in self.onLinkUnusable?() }
            return
        }
        for service in peripheral.services ?? [] {
            peripheral.discoverCharacteristics(nil, for: service)
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didDiscoverCharacteristicsFor service: CBService,
                                error: Error?) {
        Task { @MainActor in
            for ch in service.characteristics ?? [] {
                if ch.uuid == self.notifyUUID {
                    self.notifyChar = ch
                    peripheral.setNotifyValue(true, for: ch)
                } else if ch.uuid == self.writeUUID {
                    self.writeChar = ch
                } else if ch.uuid == self.systemIDUUID, self.ringMAC == nil {
                    peripheral.readValue(for: ch)   // → MAC for the auth challenge-response (#54)
                } else if ch.uuid == self.firmwareRevUUID {
                    peripheral.readValue(for: ch)   // → FW version string (#79)
                } else if ch.uuid == self.manufacturerUUID {
                    peripheral.readValue(for: ch)   // → Manufacturer Name (#79)
                } else if ch.uuid == self.hardwareRevUUID {
                    peripheral.readValue(for: ch)   // → Hardware Revision (#79)
                }
            }
            self.ready = (self.notifyChar != nil && self.writeChar != nil)
            ringLog.notice("ready=\(self.ready) (notify=\(self.notifyChar != nil), write=\(self.writeChar != nil))")
            if !self.ready, service.uuid == self.dataServiceUUID {
                ringLog.error("data characteristics missing: \(error?.localizedDescription ?? "no error", privacy: .public)")
                self.onLinkUnusable?()
                return
            }
            if self.ready {
                self.startKeepalive()      // continuous descriptor polling (temp/steps/battery)
                self.startAutoMeasure()    // periodic HR/SpO₂ reads so those refresh on their own
                self.reassertAutomaticWorkoutDetectionIfNeeded()
                self.clearStrandedSportModeIfNeeded()
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        guard let value = characteristic.value else { return }
        let wire = [UInt8](value)
        let receivedAt = Date()
        Task { @MainActor in
            // System ID read (DIS 0x2a23) — recover the ring's MAC for the auth challenge-response
            // (#54). Not a ring data frame, so handle + return before the frame logic below.
            if characteristic.uuid == self.systemIDUUID {
                if let mac = RingAuth.macFromSystemID(wire, advertisedName: peripheral.name) {
                    self.ringMAC = mac
                    let macStr = mac.map { String(format: "%02x", $0) }.joined(separator: ":")
                    ringLog.notice("ring MAC (System ID): \(macStr, privacy: .public) → auth V=0x\(String(format: "%02x", RingAuth.macTailXor(mac)), privacy: .public)")
                    self.firmwareInfo.mac = macStr.uppercased()   // (#79) surfaced in DeviceInfoView
                    // The auth challenge can arrive BEFORE this read completes (service-discovery
                    // race). When it does, it was answered with the legacy fixed fallback — correct
                    // ONLY for the originally-captured ring, so ANY OTHER ring never starts streaming
                    // (#multi-ring). Now that we have THIS ring's MAC, re-prime the handshake so the
                    // ring re-challenges and we answer correctly. The kick is protocol-specific:
                    // FR05.014 (#458) ignores `status0` and re-challenges only on `encryptedHello`
                    // (`01 00 01`); the legacy path (#54) uses `status0` (`01 00 00`). Gated on a ready
                    // write path + no data yet, so it's a one-shot that never disturbs a live stream.
                    if self.writeChar != nil, !self.gotDataFrame || self.answeredWithoutMAC {
                        self.answeredWithoutMAC = false
                        if self.encryptedProtocol {
                            ringLog.notice("auth: MAC arrived after challenge — re-priming encryptedHello for BLAKE2s reply (#458)")   // machine
                            self.write(Command.encryptedHello)
                        } else {
                            ringLog.notice("auth: MAC arrived after challenge — re-priming status0 for SM3 reply (#54)")   // machine
                            self.write(Command.status0)
                        }
                    }
                } else {
                    ringLog.notice("System ID unparsed (\(wire.count, privacy: .public)B): \(wire.map { String(format: "%02x", $0) }.joined(separator: " "), privacy: .public)")
                }
                return
            }
            // DIS string reads (firmware/manufacturer/hardware revision) — UTF-8 strings (#79).
            if characteristic.uuid == self.firmwareRevUUID {
                if let s = String(bytes: wire, encoding: .utf8) {
                    self.firmwareInfo.version = s
                    self.cacheRingMetadata()   // version → generation; both are export metadata
                }
                return
            }
            if characteristic.uuid == self.manufacturerUUID {
                if let s = String(bytes: wire, encoding: .utf8) { self.firmwareInfo.manufacturer = s }
                return
            }
            if characteristic.uuid == self.hardwareRevUUID {
                if let s = String(bytes: wire, encoding: .utf8) { self.firmwareInfo.hardwareRevision = s }
                return
            }
            // FR05.014 (#458): after AUTH-OK the ring's frames are ChaCha20 session frames
            // `header4 ‖ ct` (header = RX counter, starts 0x00). Decrypt transparently here so the
            // rest of the pipeline sees ordinary plaintext. 🟢 key + nonce confirmed on hardware.
            var wire = wire
            if let cipher = self.sessionCipher, wire.first == 0x00, wire.count >= 4,
               let pt = cipher.open(frame: wire) {
                self.rxSessionCounter &+= 1
                wire = pt
            }
            // RING CLOCK (decision 109). Every ring frame passes here exactly once, RAW, before anything
            // reads it: a `0x4c` page is an estimator sample, a correction that engages, changes or is
            // removed shifts the archive (in the store) and what this session holds (below) in the
            // same step, and every counter-bearing frame comes back with its ring counters corrected.
            // Legacy consumers read the corrected frame; captures and paired history preserve the raw one.
            // With no correction engaged `bytes == wire`, byte for byte.
            let bytes = self.arriveRingFrame(wire, receivedAt: receivedAt)
            let data = Data(bytes)
            self.lastFrame = wire.map { String(format: "%02x", $0) }.joined(separator: " ")
            // Freshness anchor for staleness + last-reading timestamp (#36). Re-stamped at most once a
            // second: a history drain delivers dozens of frames a second, and every write invalidated
            // each view reading `liveReadingsStale` (the vitals cards) at that rate. Staleness is
            // judged over 30 s and up, so a second of resolution changes nothing it decides.
            let frameAt = Date()
            if self.lastFrameAt.map({ frameAt.timeIntervalSince($0) >= Self.frameStampResolution }) ?? true {
                self.lastFrameAt = frameAt
            }
            self.recordDiagnosticFrameIfEnabled(wire)   // diagnostics capture (#111) — no-op when off
            // Raw capture for the activity-channel probe (#93/#99-style RE) — every inbound frame,
            // any opcode, while a probe is in flight. Format matches the desktop `decode-log` text
            // dump so captures here can feed `desktop/decode_activity.py` unchanged.
            if self.captureRawFrames {
                self.rawCaptureLog.append("Notification 0x0804 " + self.lastFrame!)
            }
            // A frame of a stopped workout pass's stream is acked and saved like any other, but it never
            // counts for the channel a drain has open now.
            let channel = self.activeDrainTrace
            let stray = self.straySportStream?.claims(frame: bytes, channel: channel, now: Date()) ?? false
            if self.syncing, self.activeDrainTrace != nil, !stray {
                self.updateActiveDrainTrace(bytes: bytes)
            }
            self.workoutPassTrace?.notePass(frame: bytes)
            // A DATA frame (anything but the cold `0x81` status reply, which even an un-activated ring
            // answers) proves the ring's data path is live: clear `notStreaming` + satisfy the
            // activation watchdog (#54). Guarded so `@Observable` doesn't republish on every frame.
            if let op = bytes.first, op != 0x81 {
                if !self.gotDataFrame { self.gotDataFrame = true }
                if self.notStreaming { self.notStreaming = false }
                if self.ringActivityQuiet { self.ringActivityQuiet = false }
                self.streamWatchdog.noteDataFrame()   // `probe-answered` if a probe went out (111d)
                self.streamWatchdogTask?.cancel(); self.streamWatchdogTask = nil
                // Durable "last ring data received" timestamp for the wear reminder (#84): a real
                // data frame proves the ring is worn/streaming. Persisted (unlike the in-memory
                // `lastFrameAt`) so a cold foreground doesn't falsely fire "put your ring back on".
                // At most once a minute (the reminder works in hours, and it also reads the live
                // `lastFrameAt`), not on every frame of a drain.
                if self.lastRingDataPersistedAt.map({ frameAt.timeIntervalSince($0) >= 60 }) ?? true {
                    self.lastRingDataPersistedAt = frameAt
                    UserDefaults.standard.set(frameAt.timeIntervalSince1970,
                                              forKey: ReminderDefaults.lastRingDataAt)
                }
            }
            // Frames arriving while the link isn't `ready` mean discovery didn't land on this
            // (restored) reconnect — re-run it so we can ack and the buttons enable. #reconnect
            if !self.ready { self.rediscoverIfNeeded() }
            // The ring's onboard step field (descriptor [4:6], §5.4) is a QUARTER-HOUR BUCKET —
            // steps since the last :00/:15/:30/:45, cleared at each boundary (🟢 #192, 268 rolls
            // measured across two rings). Fold repeated reads into deltas so the keepalive doesn't
            // re-add the bucket every time, and credit the raw value whole whenever it drops (the
            // bucket rolled) or the calendar day turns. That fold IS "sum the observed buckets";
            // what it can never do is recover a quarter nobody was connected for. The pure,
            // unit-tested StepAccumulator owns that math; this stays a thin caller.
            // Track the ring's work-mode from every 0x10/0x87 descriptor byte[2] (idle 0x02/0x03,
            // charger 0x04, sport 0x06) so the sport-enter fast path can send `06 03` the instant the
            // ring is confirmably idle (#174). Gated on the descriptor opcode (the whole block runs for
            // every frame; the DeviceStatus decoders below return nil for non-descriptors).
            if let op = bytes.first, op == 0x10 || op == 0x87, bytes.count > 2 {
                self.lastDescriptorMode = bytes[2]
                self.lastDescriptorModeAt = Date()
            }
            let stepCounter = DeviceStatus.steps(bytes)
            let skinTemp = DeviceStatus.skinTemperature(bytes)
            let onCharger = DeviceStatus.isOnCharger(bytes)
            let batteryMV = DeviceStatus.batteryVoltageMillivolts(bytes)
            let caseB = DeviceStatus.caseBattery(bytes)
            let battery = DeviceStatus.battery(bytes)
            if let v = stepCounter {
                // Stamp by SAMPLE time (when the descriptor arrived), not a hardcoded Date(), so a
                // delta lands on the right StoredDaily row at a day boundary (#34). NOTE: on the LIVE
                // path lastFrameAt was just set to now (line ~689), so sampleDate ≈ ingest time — this
                // picks the correct day for the row/persist + display re-read, but it cannot back-date
                // steps actually taken at 23:59 onto the prior day (no per-step timestamps on the wire).
                let sampleDate = frameAt   // this frame's arrival (`lastFrameAt` is stamped at 1 s resolution)
                // The day test, the rollover's nil previous sample and the next baseline all live in
                // the tested `StepAccumulator.read` (#199). What stays here, and is reviewed by eye
                // only (the app suite cannot host a CoreBluetooth wiring test): the store write when
                // `windowStart` is non-nil, and persisting `nextBaseline`.
                let baseline = self.persistedStepBaseline
                let reading = StepAccumulator.read(newRaw: v, sampleDate: sampleDate, baseline: baseline)
                let previousRaw = baseline.raw
                let dayChanged = reading.dayChanged
                let update = reading.update
                if update.isReset {
                    // The ring's quarter-hour bucket rolled. EXPECTED and frequent (~24×/day
                    // measured) — it used to be logged at .notice as an anomalous "handoff/reboot/
                    // wrap", which was the day-count premise talking and buried the real signals
                    // in the tester logs (#192). A genuine reboot/16-bit wrap is not separable
                    // from a roll on the wire, so there is nothing louder to say.
                    ringLog.debug("steps: bucket rolled \(previousRaw ?? -1)→\(v) — counting \(v) as the new quarter-hour")
                }
                if let windowStart = reading.windowStart {
                    // Window this delta to when it was actually observed (#steps-history): from
                    // the LAST same-day reading we saw, so a steady ~30-60s descriptor poll yields
                    // narrow, accurately-timed snapshots. FLOORED to the sample's own quarter-hour
                    // bucket (#192): a bucket delta cannot represent a step taken before that
                    // bucket began, so a reconnect after a gap — and the day's first reading, which
                    // used to stamp local midnight — must not smear it backwards. Measured: 22 of
                    // 989 credits (5.3% of all step mass) were smeared, six across 11–22 hours.
                    // StepAccumulator.windowStart also does the ordering/day clamping.
                    try? localStore?.addDailySteps(update.deltaToAdd, day: sampleDate, windowStart: windowStart)
                    // Record activity time for the sedentary reminder (#84).
                    UserDefaults.standard.set(sampleDate.timeIntervalSince1970,
                                              forKey: ReminderDefaults.lastActivityAt)
                    // Morning-wake latch for the drain gate: a genuine walking BOUT past this night's
                    // earliest wake = the user is up. End overnight-quiet so the ONE morning drain fires
                    // at real wake instead of at the learned median (which lands mid-sleep on a lie-in and
                    // truncates the night). MUST be a real same-day increment: `dayChanged` / fresh-baseline
                    // / reset branches return `deltaToAdd = newRaw` (a whole bucket handed to us at once,
                    // NOT an observed walk), and a single post-midnight step is a blip — either would
                    // falsely open the gate mid-sleep and re-truncate (review F2/Trigger-B). Requires a
                    // real prior-same-day delta over `morningWakeStepThreshold`. (#192: `isReset` is now
                    // known to be the ordinary quarter-hour bucket roll, ~24×/day, so this skips the FIRST
                    // reading of each new bucket. Deliberately kept — a real bout is sampled every ~1.8 min,
                    // so the next reading inside the same bucket clears the threshold and the latch still
                    // fires within one descriptor period.) Stamped with the night's start so a stale latch
                    // can't leak across nights (see the read bound in `isInSleepWindow`).
                    if self.morningWakeConfirmedAt == nil, !self.nightWindowIsExplicit,
                       !update.isReset, !dayChanged, previousRaw != nil,
                       update.deltaToAdd >= Self.morningWakeStepThreshold,
                       let w = self.nightWindow,
                       Date() >= w.end.addingTimeInterval(-Self.drainWakeMarginTrim) {
                        self.morningWakeConfirmedAt = Date()
                        self.morningWakeConfirmedForNightStart = w.start
                        ringLog.notice("drain-gate: morning wake observed (\(update.deltaToAdd) steps) → overnight-quiet ends")
                    }
                    // The clock floor's lie-in walk (#280): the same real-bout test, but stamped by the
                    // clock alone (07:00–11:00), whatever the window is or whether the latch above fired.
                    if self.pointerQuiet.noteLieInWalk(stepDelta: update.deltaToAdd,
                                                       isRealIncrement: !update.isReset && !dayChanged && previousRaw != nil,
                                                       threshold: Self.morningWakeStepThreshold) {
                        ringLog.notice("drain-gate: lie-in walk observed (\(update.deltaToAdd) steps) → clock floor released")
                    }
                    // Smart wake motion cue: only a real observed increment while worn (not a
                    // quarter-hour bucket roll or fresh baseline) counts as a stir inside the window.
                    if !self.charging, !update.isReset, !dayChanged, previousRaw != nil, update.deltaToAdd > 0 {
                        RingAlarmController.shared.recordSmartWakeObservation(hr: nil,
                                                                              stepDelta: update.deltaToAdd,
                                                                              at: sampleDate)
                    }
                }
                // Re-read the sample day's total from the store as the live display value: a fresh
                // row on midnight rollover reads its own total (no prior-day baseline bleed), and a
                // baseline-only first reading recovers today's already-accumulated count.
                dailyStepsTotal = (try? localStore?.todaySteps(day: sampleDate)) ?? dailyStepsTotal
                self.steps = dailyStepsTotal
                // Persist the raw counter + its day + this reading's timestamp for the NEXT
                // reading (cross-session, #34 / #steps-history).
                self.persistStepBaseline(reading.nextBaseline)
            }
            // Skin temperature rides the same 0x10/0x87 descriptor (§5.4). It streams live
            // (~30–60 s) and is NOT in the sleep sync, so the connected UI should reflect it
            // immediately whenever the reading looks worn/plausible. Persistence remains stricter:
            // ONLY night-window + worn readings are stored / mirrored into the overnight trend.
            if let t = skinTemp {
                // Wear proxy (#56/#41): record the RAW reading BEFORE the night-window / worn
                // gates below. A cold (off-wrist/charging) reading is exactly what the not-worn
                // inference and the sleep wear-gate need, and neither survives those gates.
                self.lastRawSkinTempC = t.celsius
                self.refreshWornState()
                // Window-miss guard: if we're outside the cached window (or it's nil), the cache
                // may simply be stale/expired (night just started, or midnight rolled the window
                // forward). Force a synchronous re-resolve BEFORE deciding to drop — this whole
                // block already runs inside the `Task { @MainActor in … }` above, so the await is
                // safe. Otherwise (we're inside the window) refresh in the background without
                // blocking the frame. Without the force path, up to 30 min of onset samples are
                // silently dropped against a stale window.
                if self.nightWindow?.contains(Date()) != true {
                    await self.refreshNightWindowIfNeeded(force: true)
                } else {
                    Task { await self.refreshNightWindowIfNeeded() }   // background, don't block the frame
                }
                let inNightWindow = self.nightWindow?.contains(Date()) ?? false
                let worn = t.celsius >= ActivityPeriod.wornMinTemperatureC
                // Keep EVERY night reading (worn AND cold) in-memory for the sleep wear-gate's
                // median test (#41) — the cold ones are what reclassify a charging block out of
                // sleep. The store (below) keeps worn temps only, so this log is their sole home.
                if inNightWindow {
                    self.nightTemperatureLog.append(TemperatureSample(time: Date(), celsius: t.celsius))
                    if self.nightTemperatureLog.count > Self.nightTemperatureLogCap {
                        self.nightTemperatureLog.removeFirst(self.nightTemperatureLog.count - Self.nightTemperatureLogCap)
                    }
                }
                // Display any worn/plausible live reading immediately, even by day, so the UI
                // reflects the same device-status snapshot Healthops uses. Still suppress cold
                // charger / off-wrist values from the user-facing skin-temp row.
                self.liveTemperature = worn ? t.celsius : nil
                // Persist ONLY a worn overnight reading into the NIGHTLY path: daytime values
                // must not pollute the nightly average or reach Apple Health (#41).
                if inNightWindow, worn {
                    self.persist([QuantitySample(kind: .temperature, start: Date(), value: t.celsius)])
                } else if worn {
                    // Daytime reading: Trends-only, via the separate StoredDaytimeTemp table —
                    // #41's guarantee above is untouched.
                    self.persistDaytimeTemperature(t.celsius, at: Date())
                }
            }
            // Confirmed charging state (#61 🟢): descriptor [2]==0x04 ⟺ on the charger. Per-frame
            // and instant — drives the auto-measure skip (#56) and a true "charging" UI signal,
            // superseding the rising-% inference while connected. Also decode ring voltage (#89).
            if let onCharger {
                if onCharger != self.charging { self.charging = onCharger }
            }
            // OFF-FINGER evidence for the reminders (#84). A ring that isn't on a finger counts no
            // steps and locks no reading, so a charge reads to the sedentary rule as a stretch of
            // perfect stillness and to the wear rule as a vanished ring — the two false positives
            // testers actually see ("Move reminder" / "Ring not detected" while it sits on the
            // charger). Stamp what we OBSERVED so those rules can tell unmeasured from measured:
            //   • docked          — 🟢 the decoded charging byte, definitive.
            //   • cold skin temp  — 🟡 `DeviceStatus.isWorn`, the same wear proxy the sleep gate
            //     (#41) and the auto-measure backoff (#56) already run on. It catches the ring
            //     parked on a desk or in the case, which the charging byte alone does not.
            // Durable (UserDefaults, not session state): a charge outlives the session, and the
            // reminders are evaluated on a scene-active pass that may follow a cold launch.
            // Written only while off-finger, so a worn ring pays nothing.
            let offFinger = (onCharger == true) || (DeviceStatus.isWorn(bytes) == false)
            if offFinger {
                UserDefaults.standard.set(Date().timeIntervalSince1970,
                                          forKey: ReminderDefaults.lastOffFingerAt)
            }
            // Mirror the charger verdict itself, paired with `lastRingDataAt` above, so the wear
            // rule can ask "where was the ring when we last heard from it" after the link drops.
            if let onCharger {
                UserDefaults.standard.set(onCharger, forKey: ReminderDefaults.lastKnownOnCharger)
            }
            if let mv = batteryMV {
                if mv != self.batteryVoltageMV { self.batteryVoltageMV = mv }
            }
            // Charging-case battery (#89): [17] low7 = case %, bit 0x80 = case charging, 0xff = not
            // docked. Always reassign (nil when the ring leaves the case) so the UI clears promptly.
            if caseB != self.caseBattery { self.caseBattery = caseB }
            // Ring battery % is descriptor byte[1] (§5.4 🟢, ground-truthed).
            // Also stamps `batteryFetchedAt` (#57) and extends the charging-inference trend (#60)
            // and the TTE sample window (#86).
            if let b = battery {
                self.batteryPercent = b
                self.batteryFetchedAt = Date()   // dedicated freshness anchor (#57)
                // Charging inference: rolling window of distinct readings (#60).
                if self.batteryTrend.last != b {
                    self.batteryTrend.append(b)
                    if self.batteryTrend.count > Self.batteryTrendCapacity {
                        self.batteryTrend.removeFirst()
                    }
                }
                // TTE (#86): fold into the persisted per-ring discharge history via the pure
                // accumulator — it noise-filters with the decoded charging byte (#61), prunes, and
                // keeps a clean slope across reconnects. Persist only when the history changed.
                let updated = BatteryTTE.record(self.batteryHistory, percent: b, at: Date(),
                                                charging: self.charging,
                                                cap: Self.batteryHistoryCap)
                if updated != self.batteryHistory {
                    self.batteryHistory = updated
                    if let data = try? JSONEncoder().encode(updated) {
                        UserDefaults.standard.set(data, forKey: self.batteryHistoryKey)
                    }
                }
                // Time-to-FULL (#61): mirror window, active only while the charging byte is set.
                let charge = BatteryTTE.recordCharge(self.batteryChargeHistory, percent: b, at: Date(),
                                                     charging: self.charging,
                                                     cap: Self.batteryHistoryCap)
                if charge != self.batteryChargeHistory {
                    self.batteryChargeHistory = charge
                    if let data = try? JSONEncoder().encode(charge) {
                        UserDefaults.standard.set(data, forKey: self.batteryChargeHistoryKey)
                    }
                }
            }
            if stepCounter != nil || skinTemp != nil || onCharger != nil || batteryMV != nil || caseB != nil || battery != nil {
                self.pendingDeviceStatusRefresh = false
                self.postSyncStatusTask?.cancel(); self.postSyncStatusTask = nil
                let tempText = self.liveTemperature.map { String(format: "%.2f", $0) } ?? "-"
                // `mode` = descriptor byte[2]: 0x02/0x03 idle, 0x06 = SPORT MODE ACTIVE. Surfaced so a
                // workout capture shows whether the ring entered sport mode after our SportStart (#90).
                let mode = bytes.count > 2 ? String(format: "0x%02x", bytes[2]) : "-"
                ringLog.notice("status frame: mode=\(mode, privacy: .public) stepsRaw=\(stepCounter ?? -1) total=\(self.steps ?? -1) batt=\(self.batteryPercent ?? -1)% charging=\(self.charging) case=\(self.caseBattery?.percent ?? -1)% temp=\(tempText, privacy: .public)")
            }
            // Descriptor (0x10/0x87) frames are this ring's steady ~2.5-min background beat: on
            // FR02.018/Gen2 the stream carries descriptors, NOT the 0x11 heartbeat the all-day
            // background drain keys off (see the 0x11 case below). Keying the drain trigger on 0x11
            // alone therefore leaves the daytime background drain with NO trigger on this ring — the
            // app is woken (a descriptor arrives) but never evaluates whether a drain is due, so HR/
            // steps/RR only refresh on foreground. Treat any descriptor arriving while suspended as a
            // background wake slot too. `maybeDrainOnBackgroundWake` is background-only, and
            // `evaluatePeriodicDrain` re-checks the ~1 h cadence + overnight-quiet gate + syncTask, so
            // this is a safe no-op unless a drain is genuinely due (no extra radio, no double-drain,
            // overnight-quiet preserved). (#daytime-bg-drain)
            if let op = bytes.first, op == 0x10 || op == 0x87 {
                self.maybeDrainOnBackgroundWake(trigger: "descriptor-wake")
                self.announceSettledWorkouts()
                self.checkRingAlarm()
            }
            // Bulk history pages: accumulate + ack to continue draining (47→c7, 4c→cc).
            switch bytes.first {
            case 0x47:
                self.drainSawPage = true
                if self.syncing {
                    self.syncQuietTicks = 0
                    self.activeDrainPageCount += 1
                }
                let firmware = self.firmwareInfo
                let context = PairedHistoryStore.Context(
                    firmware: firmware.version.isEmpty ? nil : firmware.version,
                    generation: firmware.generation == .unknown ? nil : firmware.generation.rawValue,
                    correctionSeconds: self.ringClock.correction,
                    openChannel: self.activeDrainTrace?.channel)
                // A notification already enqueued during teardown must not recreate a deleted archive.
                let store = self.peripheral.delegate === self ? self.pairedHistoryStore : nil
                Self.handlePairedHistoryPage(wire, receivedAt: receivedAt, context: context,
                                             store: store, trace: &self.activeDrainTrace) { self.write($0) }
                self.handlePPGPage(data)   // Layer-A epoch decode, gated off (epochDecodingEnabled=false)
                self.logPPGTrend(bytes)    // diagnostic-only optical-trend decode (PROTOCOL.md §5.2)
                return
            case 0x4C:
                self.drainSawPage = true
                // A page arriving AFTER a commit starts a FRESH batch. `commitDrainedRecords` sets
                // `bulkFinalized = true` without clearing `bulkRecords`, and `livePreparing` stays
                // true for ~750 ms afterwards — so without this reset, a page landing in that window
                // is appended to an already-finalized buffer that BOTH rescue paths skip
                // (`flushDrainedToArchive` and `stopLiveMonitoring` guard on `!bulkFinalized`),
                // making it unrescuable. Pre-existing, same loss class. (#188 review)
                // A backlog pull (decision 103b) runs with `syncing` set but banks through the orphan
                // path, so its pages never join a drain buffer.
                let drainOpen = (self.syncing && !self.backlogPulling) || self.livePreparing
                if self.bulkFinalized, drainOpen {
                    self.bulkRecords.removeAll()     // already committed + merged into the archive
                    self.bulkFinalized = false
                }
                // RETAIN WHATEVER WE ACK (#188). `write(Command.pageAck4C)` below is UNCONDITIONAL
                // and that ack advances the ring's single resume pointer, so a page dropped here can
                // NEVER be re-offered. Any state in which the ack and the retention disagree is
                // silent, permanent data loss — it cost two testers a whole night each on
                // 2026-08-04. See `unattributedBuffer` for the measured evidence.
                let pageRecords = BulkSleep.records(fromPage: bytes)
                // …and NAME the one state where ack-vs-retention legitimately cannot agree: a page
                // whose XOR trailer doesn't validate. `BulkSleep.records(fromPage:)` returns `[]` for
                // BOTH "structurally corrupt" and "valid page that carried no whole 23-byte record",
                // so `pageRecords.isEmpty` alone cannot tell them apart — `Frame.parse` is the
                // discriminator (we are inside `case 0x4C`, so `bytes[0]` already matches
                // `Frame.responseID(Opcode.page4C)`; only the trailer/length check can fail here).
                // ⚠️ This is OBSERVABILITY ONLY. The `write(Command.pageAck4C)` below stays
                // unconditional on purpose — it is what keeps the drain flowing, and this project has
                // a documented history of drain-flow regressions. Mirrors the 0x4d treatment below.
                if pageRecords.isEmpty, Frame.parse(bytes) == nil {
                    self.corruptPage4CCount += 1
                    ringLog.warning("← 0x4c sleep page (\(bytes.count)B): invalid page (acked, not decoded) — sessionTotal=\(self.corruptPage4CCount)")
                }
                if !pageRecords.isEmpty { self.backlogAskPages += 1 }   // decision 103: an ask's answer
                if drainOpen {   // keep records during a sync OR a live-enter drain
                    self.bulkRecords += pageRecords
                    self.syncQuietTicks = 0
                    if self.syncing { self.activeDrainPageCount += 1 }
                    // …and make that retention DURABLE while the burst is still running, not only at
                    // commit. The ack below has already cost us the ring's copy, so `bulkRecords`
                    // alone is not retention — it is a promise to retain later. (#188 follow-up,
                    // measured 2026-08-07: see `scheduleInFlightDrainBank`.)
                    if !pageRecords.isEmpty { self.scheduleInFlightDrainBank() }
                } else {
                    self.retainUnattributedPage(pageRecords)
                }
                ringLog.debug("← 0x4c sleep page (\(bytes.count)B) → records=\(self.bulkRecords.count), ack")
                self.write(Command.pageAck4C)
                self.handleActivityPage(data)   // Layer-A epoch decode, gated (#24)
                return   // always ack to keep draining
            case 0x4D:
                // Channel 0x02 store-and-forward sport history (#179). ACK every valid or invalid
                // page so one malformed record cannot stall the remaining workout history, matching
                // the official app's `4d` → `cd 00 00` exchange. The pure decoder validates XOR.
                self.write(Command.pageAck4D)
                self.drainSawPage = true
                if self.syncing, !stray {
                    // A malformed page still proves that this drain made progress. Count it here,
                    // before decode, so the quiet-window state machine cannot misclassify a real
                    // sport response as an empty/refused channel and retry it unnecessarily.
                    self.syncQuietTicks = 0
                    self.activeDrainPageCount += 1
                }
                if let samples = HistoricalSportFrame.decode(bytes) {
                    self.mergeHistoricalSportSamples(samples)
                    // The DECODED yield, paired with `page4DCount` (stamped from the wire in
                    // `updateActiveDrainTrace`). Kept separate on purpose: pages > 0 with samples == 0
                    // says the ring delivered and our decode dropped it; both zero on an acked channel
                    // says the ring really had nothing. Before these two existed a bundle could not
                    // tell those apart from an empty channel at all.
                    if self.syncing, !stray, var t = self.activeDrainTrace {
                        t.sportSampleCount = (t.sportSampleCount ?? 0) + samples.count
                        self.activeDrainTrace = t
                    }
                    if var t = self.workoutPassTrace {
                        t.sportSampleCount = (t.sportSampleCount ?? 0) + samples.count
                        self.workoutPassTrace = t
                    }
                    ringLog.notice("← 0x4d sport history: +\(samples.count) samples, candidates=\(self.automaticWorkoutCandidates.count)")
                } else {
                    ringLog.warning("← 0x4d sport history: invalid page (acked, not decoded)")
                }
                return
            case 0x82:
                // Sync-open ACK. At NOTICE so an ACCEPTED open (0x82 arrives) is distinguishable
                // from a refused one (silence — cursor out of range); debug writes don't persist.
                ringLog.notice("← 0x82 sync-open ACK: \(self.lastFrame ?? "", privacy: .public)")
                // #157: the sync-open ACK marks the START of a fresh drain and always precedes this
                // drain's first 0x47/0x4c page, so re-seed the (gated, #24) epoch-decode session here.
                // Otherwise its raw page buffers accumulate for the whole life of the connection and
                // every 0x50 re-parses ALL pages ever seen (O(n²) CPU, unbounded memory). Re-seeding at
                // the open bounds the buffers to a single drain AND discards a previous drain's partial
                // pages when it ended without a 0x50 (dropped link / watchdog-terminated sync). Safe:
                // `syncSession` is a parallel decode SINK only — the drain's cursor/resume is driven by
                // the ring's self-advancing resume pointer + the persisted SyncCursor, and real history
                // records flow into the separate `bulkRecords` buffer (untouched here), so clearing this
                // can neither drop drain data nor disturb a resume. The correct stream-high byte is
                // recomputed from each drain's own 0x50 in `complete(with:)`, so a plain re-seed is fine.
                self.syncSession = EpochSyncSession()
                return
            case 0x50:
                // End-of-history cursor report (§5.5) — NO XOR trailer, so it never
                // reaches Frame.parse. Mark done; the sync watchdog / live-enter drain finalizes.
                if !stray {
                    self.drainDone = true
                    self.backlogAskSawEnd = true
                }
                if self.syncing, !stray { self.syncDone = true }
                ringLog.notice("← 0x50 END-OF-HISTORY (records=\(self.bulkRecords.count)) raw=\(self.lastFrame ?? "", privacy: .public)")
                self.handleEndOfHistory(data)   // finalize epoch session, gated persist (#24)
                self.recordRingActivityEvents(bytes)
                return
            case 0x11:
                // Ring heartbeat (unsolicited keepalive, ~2.5 min idle). The official app answers
                // every `0x11` with a constant `91 00 00`; mirror that so an activated ring has no
                // reason to throttle our stream (#54 / §5.8). Don't echo the counter/token.
                self.lastHeartbeatAt = Date()
                ringLog.debug("← 0x11 heartbeat, ack 91 00 00")
                self.write(Command.heartbeatAck)
                // This heartbeat is the app's steady background wake source — use it (#119):
                // previously it was spent ack-only, so a suspended app never drained all day.
                self.maybeDrainOnBackgroundWake(trigger: "0x11-wake")
                self.announceSettledWorkouts()
                self.checkRingAlarm()
                return
            case 0x13:
                if self.calibrationCapturing {
                    self.handleCalibrationPPGFrame(bytes)
                    return
                }
            case 0x4E:
                // Native sport-mode stream (#90): HR (byte[5]) + steps (byte[6]) every ~10 s, each
                // acked with `ce 00 00` to keep it flowing. Decode HR into `liveHR`/`liveHRAt` so the
                // workout's existing HR pipeline (WorkoutHRGate → aggregator) and the live UI pick it
                // up, and sum steps into `sportSteps`. Ignored unless a native sport session is active.
                if self.sportSessionActive {
                    self.sportGotFirstFrame = true   // stream is live → stop the SportStart retry watchdog
                    self.lastSportFrameAt = Date()   // stream-health heartbeat (drives the stall watchdog)
                    // ACK EVERY 0x4e, before (and independent of) decode. Ground truth (fresh Android
                    // snoop): the official app sends `ce 00 00` for every 0x4e regardless of content —
                    // the ring only emits the NEXT frame once it sees the ack. Gating the ack on a
                    // successful decode meant one undecodable/warm-up frame skipped the ack → the ring
                    // went silent → the 35 s stall watchdog fired → fallback to the dead 0x95 poll → 0
                    // further HR. A bad frame must never stall the stream.
                    self.write(Command.sportStreamAck)
                    if let sample = SportFrame.decode(bytes) {
                        self.sportSteps += sample.steps
                        self.sportFrameCursors.insert(sample.cursor)
                        if let hr = sample.hr {
                            self.liveHR = hr
                            self.liveHRAt = Date()   // true capture time (drives the workout dedup gate)
                            self.liveHRWarmup = nil
                            ringLog.notice("← 0x4e sport: HR \(hr) bpm, +\(sample.steps) steps (Σ \(self.sportSteps))")
                        }
                    }
                    return
                }
            case 0x81:
                // Auth handshake (#54, §5.8). `81 00 <chal>` (← our `01 00 00`) is the ring's
                // challenge — reply with `01 01 <SM3([V,chal])[-3:]> 00` so the ring activates its
                // data stream. Needs the MAC (read from System ID); without it, fall back to the
                // legacy fixed auth (`status1`), which is only correct when the challenge is 0xb0.
                if RingAuth.isEncryptedChallenge(bytes) {
                    // FR05.014 encrypted protocol (#458): reply `01 01 <BLAKE2s((chal⊕mac[5])‖mac)[-3:]> <xor>`.
                    // MAC-only, no cloud key (🟢 RE'd + confirmed end-to-end on hardware). Needs the MAC (System ID).
                    self.encryptedProtocol = true
                    self.challengesSeen += 1
                    self.lastEncryptedChallenge = Array(bytes.prefix(8))   // eightBytes for the session key (#458)
                    self.sessionCipher = nil; self.txSessionCounter = 0; self.rxSessionCounter = 0
                    if let mac = self.ringMAC, let auth = RingAuth.encryptedAuthCommand(challengeFrame: bytes, mac: mac) {
                        self.observability.recordMetricEvent(source: RingScanner.linkBreadcrumbSource, detail: "encrypted protocol auth (#458)")   // i18n: machine
                        ringLog.notice("← 0x81 FR05.014 challenge, reply BLAKE2s auth")
                        self.answeredWithoutMAC = false
                        self.write(auth)
                    } else {
                        self.observability.recordMetricEvent(source: RingScanner.linkBreadcrumbSource, detail: "encrypted protocol, no MAC (#458)")   // i18n: machine
                        ringLog.notice("← 0x81 FR05.014 challenge but no MAC yet — cannot auth")
                        self.answeredWithoutMAC = true
                    }
                    return
                }
                if bytes.count >= 3, bytes[1] == 0x00 {
                    let chal = bytes[2]
                    self.challengesSeen += 1
                    let auth = self.ringMAC.map { RingAuth.authCommand(challenge: chal, mac: $0) } ?? Command.status1
                    ringLog.notice("← 0x81 challenge=0x\(String(format: "%02x", chal), privacy: .public), reply \(self.ringMAC == nil ? "legacy-fixed" : "SM3 auth", privacy: .public)")
                    self.answeredWithoutMAC = self.ringMAC == nil
                    self.write(auth)
                } else if bytes.count >= 2, bytes[1] == 0x01, self.encryptedProtocol {
                    // FR05.014 AUTH-OK (`81 01 …`): open the BLAKE2s-AEAD session and drive data (#458).
                    self.authReplySeen = true
                    self.openEncryptedSession()
                } else {
                    self.authReplySeen = true
                }
                return
            case 0x86:
                // Response to a `0x06`-family command (SportStart `06 03 …` / SportStop `06 00 …` /
                // live-HR `06 01 …`). `86 00 86` = accepted. `86 fc …` = "already in sport" — benign:
                // the ring IS in sport and will stream `0x4e`, so treat it as accepted (ground truth
                // `fresh_decoded.txt` L397–401: the app's redundant `06 03` while already in sport drew
                // `86 fc 7a`, then the `0x4e` stream flowed). `86 <other>` (err≠0, e.g. `86 fd 7b` =
                // "not ready") = a real REJECT → the enter loop re-sends the identical `06 03` (app-
                // faithful, no drain). The enter loop watches `sportStartRejected`/`sportStartAccepted`.
                let err: UInt8 = bytes.count >= 2 ? bytes[1] : 0xFF
                let accepted = (err == 0x00 || err == 0xFC)
                self.sportStartRejected = !accepted
                self.sportStartAccepted = accepted
                ringLog.notice("← 0x86 sport-cmd resp: \(self.lastFrame ?? "", privacy: .public)")
                return
            case 0x48:
                // OSA dense-PPG store-and-forward burst (#91). Collect raw wire frames (retransmit-
                // heavy — dedup happens later in OSAWaveform.channels); decode once the burst goes
                // quiet (debounce). NO ack — unlike the 0x4e sport stream, the ring floods these
                // unprompted after the 0x50/d0, so sending an unspecified ack risks stalling it. NOT
                // gated on `syncing`: the burst arrives AFTER the drain's 0x50 (when `syncing` may
                // already be false), so gating would drop it. Read-only wrt the ring and off the
                // resume-pointer contract → cannot truncate a night.
                if self.osaFrames.count < Self.osaFrameCap {
                    self.osaFrames.append(bytes)
                } else if !self.osaHitCap {
                    self.osaHitCap = true
                    ringLog.warning("OSA: 0x48 buffer hit cap \(Self.osaFrameCap) — burst truncated, SpO₂ summary will be partial")
                }
                self.osaDebounceTask?.cancel()
                self.osaDebounceTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: Self.osaBurstQuiet)
                    guard !Task.isCancelled else { return }
                    self?.finalizeOSABurst()
                }
                return
            default: break
            }
            guard let frame = Frame.parse(bytes) else { return }   // XOR-validate responses
            // 0x15 = live-sample stream (resp of 0x95 poll). Two shapes:
            //   short `15 00 <hr> 0a b0`  → HR at byte[2] (🟢)
            //   long  `15 01 … <spo2> …`  → byte[2]=0; SpO2 at byte[14] (🟡)
            // Only the short frame carries HR — don't let a long frame zero it out.
            if frame.opcode == Frame.responseID(Opcode.poll) {
                if let hr = LiveHR.decodeLocked(bytes) {                         // short frame, locked on
                    self.liveHR = hr
                    self.liveHRAt = Date()   // true capture time for the stop-time persist (not lastFrameAt)
                    self.liveHRWarmup = nil
                    self.liveHRTrend.append(hr)
                    if self.liveHRTrend.count > 12 { self.liveHRTrend.removeFirst() }
                    ringLog.notice("live HR LOCKED: \(hr) bpm")
                } else if let raw = LiveHR.decode(bytes) {                       // short frame, still warming up
                    self.liveHRWarmup = raw
                    ringLog.notice("live HR warmup: byte2=\(raw) (frame \(self.lastFrame ?? "", privacy: .public))")
                } else if bytes.first == 0x15 {
                    ringLog.notice("live 0x15 frame (no HR): \(self.lastFrame ?? "", privacy: .public)")
                }
                if let spo2 = LiveHR.decodeSpO2(bytes) {                         // long frame, 🟡
                    self.liveSpO2 = spo2
                    self.liveSpO2At = Date()   // true capture time for the stop-time persist (not lastFrameAt)
                    ringLog.notice("live SpO2: \(spo2)%")
                }
            }
        }
    }

    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didWriteValueFor characteristic: CBCharacteristic,
                                error: Error?) {
        if let error {
            ringLog.error("write FAILED: \(error.localizedDescription, privacy: .public)")
            let code = "\((error as NSError).domain) \((error as NSError).code)"
            Task { @MainActor in self.lastWriteError = code }
        }
    }

    /// Notify-subscription result (#54). `ready` only means the characteristic was DISCOVERED; this
    /// is the first point we know whether notifications will actually flow. On failure (e.g. the
    /// data char needs an encrypted link the ring hasn't granted yet) we surface
    /// `notStreaming` immediately instead of writing commands into the void; on success we arm the
    /// first-DATA-frame watchdog.
    nonisolated func peripheral(_ peripheral: CBPeripheral,
                                didUpdateNotificationStateFor characteristic: CBCharacteristic,
                                error: Error?) {
        Task { @MainActor in
            guard characteristic.uuid == self.notifyUUID else { return }
            if let error {
                ringLog.error("notify subscribe FAILED: \(error.localizedDescription, privacy: .public)")
                self.notifySubscribed = false
                // The first subscribe can race the bond's encryption: try once more before giving up.
                if !self.subscribeRetried {
                    self.subscribeRetried = true
                    try? await Task.sleep(for: .seconds(2))
                    guard peripheral.delegate === self, peripheral.state == .connected else { return }
                    peripheral.setNotifyValue(true, for: characteristic)
                    return
                }
                self.notStreaming = true
                return
            }
            self.notifySubscribed = characteristic.isNotifying
            ringLog.notice("notify subscribed=\(characteristic.isNotifying)")
            if characteristic.isNotifying {
                self.startStreamWatchdog()
                Task { await self.reauthenticateIfSilent() }
                self.reassertAutomaticWorkoutDetectionIfNeeded()
                self.clearStrandedSportModeIfNeeded()
            }
        }
    }

    /// Decision 109: the one place a frame from the ring is corrected (109c), after its raw `0x4c`
    /// page has fed the estimator (109a/b). When the correction moved by D, the archive was shifted by
    /// the store and the records this session holds are shifted here, before the frame is decoded,
    /// so nothing held ever mixes two time bases (109d).
    private func arriveRingFrame(_ wire: [UInt8], receivedAt: Date) -> [UInt8] {
        let arrival = epochArchiveStore.arriveRingFrame(wire, receivedAt: receivedAt,
                                                        backlogPulling: backlogPulling, clock: &ringClock)
        if let delta = arrival.shift { shiftHeldEpochs(by: delta) }
        return arrival.frame
    }

    private func shiftHeldEpochs(by delta: Int) {
        // Already persisted, in the old base: banked orphans (still pending or adopted into this
        // drain) and a committed drain's records (109h).
        let persisted = PersistedBeforeShift.alreadyPersisted(pendingAdoption: pendingAdoption, bulkRecords: bulkRecords,
                                                              bulkFinalized: bulkFinalized, adoptedRecordCount: adoptedRecordCount)
        persistedBeforeShift.shift(by: delta, persisted: persisted)
        bulkRecords = RingClockOffset.shifted(bulkRecords, by: delta)
        pendingAdoption = RingClockOffset.shifted(pendingAdoption, by: delta)
        unattributedBuffer.shift(by: delta)
        rehydratedCounters = RingClockOffset.shifted(rehydratedCounters, by: delta)
        var ledger = RingActivityEventLedger.load()
        ledger.shift(ring: peripheral.identifier.uuidString, by: delta)
        ledger.save()
        var sleepMarkers = RingSleepMarkerLedger.load()
        sleepMarkers.shift(ring: peripheral.identifier.uuidString, by: delta)
        sleepMarkers.save()
        let line = ringClock.diagnosticsLine(now: Date())
        ringLog.notice("ring clock: correction moved by \(delta, privacy: .public) s, held epochs shifted — \(line, privacy: .public)")
        observability.recordMetricEvent(source: "ring-clock", detail: "shift=\(delta)s \(line)")
    }

    private func handleActivityPage(_ data: Data) {
        decodedEpochRecords += syncSession.appendActivityPage(data).count
    }

    private func handlePPGPage(_ data: Data) {
        decodedEpochRecords += syncSession.appendPPGPage(data).count
    }

    /// Diagnostic-only decode of a `0x47` page's optical-trend samples
    /// (PROTOCOL.md §5.2). Surfaces a summary for inspection (`lastPPGTrendSummary`, e.g. the
    /// Debug card); never feeds HealthKit or any analytic — channel identity and absolute
    /// units are still unconfirmed (see `PPGTrend.swift`'s header).
    private func logPPGTrend(_ bytes: [UInt8]) {
        let records = EpochRecord.parsePPGPage(Data(bytes))
        guard !records.isEmpty else { return }
        let allSamples = records.flatMap { PPGTrend.samples(from: $0.rawPayload) }
        guard let lo = allSamples.min(), let hi = allSamples.max() else { return }
        let mean = Double(allSamples.reduce(0, +)) / Double(allSamples.count)
        let summary = "\(records.count) records, \(allSamples.count) samples, range \(lo)–\(hi), mean \(String(format: "%.0f", mean))"
        self.lastPPGTrendSummary = summary
        ringLog.debug("0x47 optical-trend (diagnostic): \(summary, privacy: .public)")
    }

    /// Bank the ring's own activity start/stop markers from a `0x50` event list (§5.5.1) for the
    /// elevated-HR-while-inactive gate. Read-only with respect to the ring — no write, no ack —
    /// and runs AFTER the end-of-history handling above, which it does not touch.
    private func recordRingActivityEvents(_ bytes: [UInt8]) {
        guard let frame = RingEventLog.decodeFrame(bytes) else { return }
        let ring = peripheral.identifier.uuidString
        // The overnight 07/08 markers (meaning unconfirmed), banked for the diagnostics export only:
        // nothing reads them for a decision (`RingSleepMarkers`).
        let storedMarkers = RingSleepMarkerLedger.load()
        var markers = storedMarkers
        markers.merge(frame, ring: ring, now: Date())
        if markers != storedMarkers { markers.save() }
        let stored = RingActivityEventLedger.load()
        var ledger = stored
        ledger.merge(frame, ring: ring, now: Date())
        guard ledger != stored else { return }
        ledger.save()
        let count = ledger.events[ring]?.count ?? 0
        if frame.hiddenCount > 0 {
            // The frame shows the OLDEST 40 entries only (§5.5.1): newer activity markers are not
            // on the wire, so the ring-activity alert gate is blind until the ring clears its log.
            ringLog.notice("ring-activity: event log OVERFLOWED (\(frame.hiddenCount) entries hidden) — gate blind; \(count) marker(s) on record")
        } else {
            ringLog.notice("ring-activity: \(count) marker(s) on record (was \(stored.events[ring]?.count ?? 0))")
        }
    }

    private func handleEndOfHistory(_ data: Data) {
        guard syncSession.complete(with: data) != nil,
              epochDecodingEnabled else { return }
        let samples = syncSession.placeholderQuantitySamples()
        guard !samples.isEmpty else { return }
        do {
            storedMetricSamples += try localStore?.ingest(samples).count ?? 0
        } catch {
            // Persistence failures should not interrupt the BLE drain/ACK loop.
        }
    }

    private func handleCalibrationPPGFrame(_ bytes: [UInt8]) {
        guard bytes.count >= 156 else { return }
        calibrationLastFrameAt = Date()
        calibrationMissCount = 0
        calibrationReenterCount = 0   // #138: a real frame recovered the stream — re-arm the stall ceiling
        let seq = bytes[2]
        let wallClockS = Date().timeIntervalSince1970
        var chA: [Int] = []
        var chB: [Int] = []
        var chC: [Int] = []
        chA.reserveCapacity(25)
        chB.reserveCapacity(25)
        chC.reserveCapacity(25)
        for i in 0..<25 {
            let offset = 6 + i * 6
            guard offset + 5 < bytes.count else { break }
            chA.append(Int(bytes[offset]) << 8 | Int(bytes[offset + 1]))
            let rawB = UInt16(bytes[offset + 2]) << 8 | UInt16(bytes[offset + 3])
            let rawC = UInt16(bytes[offset + 4]) << 8 | UInt16(bytes[offset + 5])
            chB.append(Int(Int16(bitPattern: rawB)))
            chC.append(Int(Int16(bitPattern: rawC)))
        }
        let frame = PPGRawFrame(seq: seq, wallClockS: wallClockS, chA: chA, chB: chB, chC: chC)
        calibrationSampleCount += chA.count
        calibrationFrameSink?(frame)
    }

    private func finishCalibrationPPGCapture(success: Bool, failureReason: String? = nil) {
        calibrationKeepaliveTask?.cancel()
        calibrationKeepaliveTask = nil
        calibrationWatchdogTask?.cancel()
        calibrationWatchdogTask = nil
        calibrationStopTask?.cancel()
        calibrationStopTask = nil
        // #138: only exit raw-PPG mode on the ring if the link is still up. On a disconnect the
        // peripheral is gone and `invalidate()` may have already nil-ed the delegate, so this write
        // would just no-op with a noisy "unusable link" warning. (`write()` itself also guards on
        // `.connected`; this makes the intent explicit and keeps the failure path quiet.)
        if calibrationCapturing, peripheral.state == .connected {
            write([0x06, 0x00, 0x00])
        }
        calibrationCapturing = false
        calibrationFrameSink = nil
        let count = calibrationSampleCount
        calibrationSampleCount = 0
        calibrationMissCount = 0
        calibrationReenterCount = 0
        calibrationLastFrameAt = .distantPast
        if success {
            calibrationContinuation?.resume(returning: count)
        } else {
            // #138: make the (previously dead) failure branch real and specific. Default to the
            // disconnect message — that is the dominant failure (official-app contention, charger,
            // out of range) — but let callers pass a more precise reason (e.g. a partial capture).
            let message = failureReason ?? String(localized: "Ring disconnected — try again")
            calibrationContinuation?.resume(throwing: NSError(domain: "OpenCircuit.Calibration", code: 3, userInfo: [NSLocalizedDescriptionKey: message]))
        }
        calibrationContinuation = nil
        scheduleDeviceStatusRefresh(reason: "calibration-stop")
    }
}

extension RingSession {
    /// The drain's one-line summary. Machine text (#397, 99d): it goes into the raw capture log and the
    /// sync-outcome detail that the diagnostics bundle and the activity-log export print verbatim, so it
    /// is plain English and never goes through the catalog.
    nonisolated static func drainSummary(_ countsByLabel: [String: Int], includesSport: Bool) -> String {
        let sport = includesSport ? " · sport \(countsByLabel["sport"] ?? 0) samples" : ""
        return "sleep \(countsByLabel["sleep"] ?? 0) · all-day \(countsByLabel["all-day"] ?? 0) epochs\(sport)"
    }
}
