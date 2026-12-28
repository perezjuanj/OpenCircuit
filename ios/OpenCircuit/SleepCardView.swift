import SwiftUI
import SwiftData
import OpenCircuitKit

/// Dedicated, always-visible Sleep section (its own card, sits below Vitals).
///
/// The whole point of this view is PERSISTENCE: the most recent night's sleep stays on screen
/// all day — across reconnects, foreground auto-refreshes, and manual "Sync from ring" taps —
/// until a *newer* night replaces it. Earlier, sleep was only drawn from the live session's
/// `stagedSegments` (and the sync card's just-synced batch), so a daytime sync that returned no
/// new history cleared those and the morning's sleep vanished. Here the source of truth is the
/// persisted `StoredSleepSummary` rollup (upserted by night in `LocalStore.saveSleepSummary`,
/// untouched by sample-retention pruning), so it survives offline and across launches.
///
/// A just-finished sync is still reflected instantly: `liveSegments` (this connection's freshly
/// staged night) is preferred over the store when present, mirroring the #67 rationale for the
/// vitals rows. Once the link drops, `liveSegments` is empty and the @Query store fallback
/// carries the same night forward.
///
/// Stages (Deep/Light/REM/Awake) are an on-device ESTIMATE for the ring — it doesn't transmit a
/// hypnogram (PROTOCOL.md §5.3) — so the card labels them "est.". A Helio Strap night carries the
/// strap's own staging (its sleep-session record, ZEPP_PROTOCOL.md §6.6), the same stages Zepp draws.
/// Either way the timeline is drawn as a hypnogram under the headline (`SleepHypnogramChart`).
struct SleepCardView: View {
    @Environment(\.modelContext) private var modelContext
    /// Temperature display unit (#83). Syncs with the Units section in UserProfileSettingsView.
    @AppStorage("units.temperature") private var tempUnitRaw = TemperatureUnit.localeDefault.rawValue
    /// User's manual sleep schedule (same keys as SleepScheduleDefaults) — used only to judge whether
    /// last night looks buffer-limited (the overnight-charging hint). Read directly so the card needs
    /// no async schedule provider.
    @AppStorage("sleepSchedule.enabled") private var scheduleEnabled = false
    @AppStorage("sleepSchedule.bedMinutes") private var bedMinutes = 22 * 60 + 30
    @AppStorage("sleepSchedule.wakeMinutes") private var wakeMinutes = 6 * 60 + 30
    /// Trailing persisted nights (latest first) — the offline source of truth. The window is
    /// wider than 1 so the rolling skin-temp baseline + the offset mini-chart (#69) have history;
    /// `latest` (= `storedSleep.first`) still drives the headline night.
    @Query private var storedSleep: [StoredSleepSummary]
    /// Today's auto-detected naps (#76), latest first.
    @Query private var todayNaps: [StoredNap]
    /// Decision 129: the strap naps still inside their hour (`HelioSettlingNaps`): shown, never counted.
    @AppStorage(HelioSettlingNaps.key) private var settlingNapsData = Data()
    /// What this night's two edges and its duration honestly support (#198), resolved in the same
    /// off-render-path `.task(id:)` — never read from the store inside `body`.
    ///
    /// Replaces the two separate verdict properties this card used to hold. They were rendered by
    /// two independently-guarded hint builders, which is how a night could be told its duration
    /// "may read a little high" while its own trailing edge said four hours were missing. One
    /// assessment, one ordered reason list, one place that decides what is said.
    /// nil until the task has run; nil renders nothing.
    ///
    /// Carries the night it was resolved FOR, for the reason `AssertedStages` does: `.task(id:)`
    /// restarts only AFTER the render that observed the new key, so without the tag one frame paints
    /// the previous night's instants under the current night's heading.
    @State private var coverage: (nightKey: Date, assessment: SleepConfidence.Assessment)?
    /// The asserted share of the displayed night's stage minutes (#export-honesty). nil until the
    /// off-render-path task has resolved it, and on every night that has none — which is every
    /// unedited night, so the bar and legend are byte-identical to before for almost all of them.
    @State private var assertedStages: AssertedStages?
    /// The displayed night's stage timeline, for the hypnogram under the headline — the stages-over-
    /// time graph the Zepp app shows for the strap. Resolved by `refreshStageProvenance` from the SAME
    /// timeline the stage minutes came from (live staging or the stored row's `hypnogramData`), so
    /// the decode stays off the render path. Tagged with its night for the reason `coverage` is.
    /// nil (or empty segments) draws no graph: a night without a stored timeline keeps the bar alone.
    @State private var hypnogram: (nightKey: Date, segments: [SleepSegment], isRing: Bool, epochCoverage: SleepEpochCoverage?)?
    /// Freshly staged segments from the just-finished sync (empty when none / after disconnect).
    /// Preferred over the store so a completed sync updates the card immediately.
    var liveSegments: [SleepSegment]
    var liveEpochCoverage: SleepEpochCoverage?
    /// Runs a manual sleep-time edit (#176) for a night → new asleep minutes (nil = failed). Injected
    /// by ContentView (→ RingSession.applySleepEdit). nil hides the Edit affordance entirely.
    var onEditSleep: ((Date, SleepEdit.Times, ClosedRange<Date>?) async -> Int?)? = nil
    /// Resolves the archive coverage for a night's recorded onset/wake. Injected (rather than
    /// computed here) so it is the SAME `RingSession.sleepEditDataCoverage` the server-side
    /// validator uses — the picker must never offer a time `applySleepEdit` would reject (#188).
    var sleepEditDataCoverage: ((Date, Date) -> ClosedRange<Date>?)? = nil
    @State private var editTarget: EditTarget?
    /// The "How this score is made" sheet (the factors behind the badge).
    @State private var showScoreBreakdown = false
    /// Sleep need, debt and bedtime (#382), worked out off the render path from the stored nights and
    /// naps. nil until the task has run; nil renders no line. Carries the time it was worked out at.
    @State private var sleepNeed: (result: SleepNeed.Result, at: Date)?
    /// The "How sleep need is worked out" sheet.
    @State private var showSleepNeed = false
    @Environment(\.scenePhase) private var scenePhase
    /// Runs a manual nap add/edit (#nap-parity) → success. nil originalStart = add, else edit.
    /// Injected by ContentView (→ RingSession.applyNapEdit). nil hides the nap edit/add affordance.
    var onNap: ((Date?, NapEdit.Window) async -> Bool)? = nil
    @State private var napTarget: NapTarget?
    /// Completion time of the most recent successful sync/drain (from `ObservabilityStore`), used to
    /// tell "last night hasn't drained yet" from "you didn't sleep" (#148). A drain that lands AFTER
    /// this morning's wake yet stages no night ending today is a genuine miss; before that, the
    /// missing-night banner is suppressed in favour of a soft "not synced yet" note. nil ⇒ never
    /// synced. Uses the SYNC time, not a sample timestamp (device timestamps can be 60+ min stale).
    var lastSyncAt: Date?
    /// Whether this app is actually mirroring SLEEP to Apple Health right now — i.e. the wearer
    /// granted the sleep-analysis share type and has not since turned it off.
    ///
    /// Injected, never inferred, and deliberately defaulting to `false`. It gates one sentence of the
    /// edited-night notice: the sentence that tells the user what Apple Health holds. Telling
    /// someone whose sleep permission is off what "reaches Apple Health" would be an unearned claim
    /// about a surface we are not writing to — the exact failure mode this whole change removes —
    /// so absent evidence the sentence is dropped rather than reworded.
    var mirrorsSleepToHealth: Bool = false
    /// What the last drain's attempt to STORE the night actually did (#204). nil = no drain has
    /// tried this session. When it reports a silent loss AND the night on screen has no stored row,
    /// the card says so instead of quietly presenting live staging that will not survive relaunch
    /// and will never reach Apple Health. Injected rather than inferred: a query that has not
    /// refreshed yet is indistinguishable from a row that was never written.
    var sleepPersistOutcome: SleepPersistOutcome? = nil
    /// Sleep-vitals samples (HR / HRV / SpO₂) over the last few days — narrowed in memory to the
    /// resolved night window for the "overnight average" row under the stage breakdown. Bounded
    /// (value-positive + windowed) so it never scans all history (#32), the pattern the Vitals card's
    /// `recentTemp` set before #245 removed it. A night older than this window keeps its totals but omits the
    /// averages (its raw samples have aged out of the query window).
    ///
    /// Read off the main thread and held grouped by kind (`DashboardReads.sleepCardVitals`, decision
    /// 75a): as a `@Query` its ~3 days of minute rows were re-fetched on the main thread on every store
    /// save, and grouped again on every `body` pass. Empty until the first read lands.
    @State private var recentVitalsLoader = DashboardReadLoader<[String: [OvernightAverages.Point]]>("sleep")
    private var recentVitalsByKind: [String: [OvernightAverages.Point]] { recentVitalsLoader.value ?? [:] }
    /// The start of the window, fixed when the view is built (as the `@Query` predicate was).
    private let vitalsLookback: Date
    @Environment(\.storeRefreshSignal) private var injectedRefresh
    private var refresh: StoreRefreshSignal { injectedRefresh ?? .shared }
    /// Days of HR/HRV/SpO₂ history scanned before the precise night window is applied in memory.
    private static let vitalsWindowDays: TimeInterval = 3

    /// Trailing nights queried for the baseline + temp chart (#69). 35 ≥ the 30-night baseline.
    private static let historyNights = 35

    init(liveSegments: [SleepSegment] = [], liveEpochCoverage: SleepEpochCoverage? = nil, lastSyncAt: Date? = nil,
         mirrorsSleepToHealth: Bool = false,
         sleepPersistOutcome: SleepPersistOutcome? = nil,
         onEditSleep: ((Date, SleepEdit.Times, ClosedRange<Date>?) async -> Int?)? = nil,
         sleepEditDataCoverage: ((Date, Date) -> ClosedRange<Date>?)? = nil,
         onNap: ((Date?, NapEdit.Window) async -> Bool)? = nil) {
        self.liveSegments = liveSegments
        self.liveEpochCoverage = liveEpochCoverage
        self.lastSyncAt = lastSyncAt
        self.mirrorsSleepToHealth = mirrorsSleepToHealth
        self.sleepPersistOutcome = sleepPersistOutcome
        self.onEditSleep = onEditSleep
        self.sleepEditDataCoverage = sleepEditDataCoverage
        self.onNap = onNap
        var d = FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.night, order: .reverse)])
        d.fetchLimit = Self.historyNights
        _storedSleep = Query(d)

        // Naps that started today (#76).
        let dayStart = Calendar.current.startOfDay(for: Date())
        _todayNaps = Query(FetchDescriptor<StoredNap>(
            predicate: #Predicate { $0.start >= dayStart },
            sortBy: [SortDescriptor(\.start, order: .reverse)]))

        // Anchor the window to the start of the current hour so the descriptor stays stable across
        // rapid re-renders (re-fetching hourly or when data changes), not on every render.
        let hourStart = Calendar.current.dateInterval(of: .hour, for: Date())?.start ?? Date()
        vitalsLookback = hourStart.addingTimeInterval(-Self.vitalsWindowDays * 86_400)
    }

    /// `.task(id:)` key for the edge-provenance refresh — both in-bed edges, so a wake-only Edit
    /// re-runs it. A struct rather than a tuple because `.task(id:)` needs `Equatable`.
    ///
    /// ⚠️ IT CARRIES THE DURATION TOTALS TOO, since 2026-09-01. The task now resolves a whole
    /// `SleepConfidence.Assessment`, which is a function of `summary.totalAsleep` / `summary.inBed`
    /// as well as the edges — and `StageProvenanceKey` below exists precisely because "a re-stage
    /// can rewrite the timeline without moving either edge". On the edges alone, a re-stage that
    /// reclassifies interior awake→light, or a live→stored swap, would leave the caveat stale.
    /// The old `confidenceHint` was immune by accident: it read `SleepConfidence.classify` inline
    /// in `body`, so it could never be stale.
    private struct EdgeKey: Equatable {
        let start: Date?
        let end: Date?
        let asleep: TimeInterval?
        let inBed: TimeInterval?
        init(_ night: Night?) {
            start = night?.inBedStart
            end = night?.inBedEnd
            asleep = night?.summary.totalAsleep
            inBed = night?.summary.inBed
        }
    }

    /// One night resolved for display, from either the live staging or the persisted rollup.
    struct Night {
        let nightKey: Date
        let summary: SleepStaging.Summary
        let inBedStart: Date?
        let inBedEnd: Date?
        /// Actual sleep onset / final wake (first…last asleep epoch), narrower than the in-bed window
        /// by the sleep latency + any lie-in. nil when unknown (a legacy stored row, or no asleep
        /// block) — the card then falls back to the in-bed window for the clock labels.
        let onset: Date?
        let wake: Date?
        /// Reference time for the "last night / yesterday / date" label.
        let when: Date
        /// True when `when` is a real wake time. When false (a legacy rollup with no in-bed clock
        /// times, where `when` is only the start-of-day key) the label shows the date instead of a
        /// relative term, so a pre-midnight night isn't mislabeled "yesterday".
        let wakeKnown: Bool
        let isManuallyEdited: Bool
        /// WHICH TIMELINE THE STAGE MINUTES ABOVE CAME FROM. The stage bar's provenance overlay has
        /// to be computed from the SAME segments the totals were, or it would hatch a share of one
        /// night's minutes measured on another's timeline.
        let stageSource: StageSource
        enum StageSource: Equatable { case live, stored }
    }

    /// Per-stage seconds of the displayed night that are the WEARER'S OWN ACCOUNT over ground we can
    /// PROVE holds no records (`SleepProvenance.asserted`) — the share the stage bar hatches and the
    /// legend caption names.
    ///
    /// Carries its `nightKey` so a stale value from the previous night can never be painted over the
    /// current one while the refresh task is in flight.
    private struct AssertedStages: Equatable {
        let nightKey: Date
        let light: TimeInterval
        let deep: TimeInterval
        let rem: TimeInterval
        let awake: TimeInterval
        var total: TimeInterval { light + deep + rem + awake }
    }

    /// `.task(id:)` key for the stage-provenance refresh. The window alone is not enough: a re-stage
    /// can rewrite the timeline without moving either edge.
    private struct StageProvenanceKey: Equatable {
        let night: Date?
        let source: Night.StageSource?
        let asleepMin: Int
        let liveCount: Int
        let liveCoverage: SleepEpochCoverage?
        let storedUpdatedAt: Date?
        init(_ night: Night?, liveCount: Int, liveCoverage: SleepEpochCoverage?, storedUpdatedAt: Date?) {
            self.night = night?.nightKey
            self.source = night?.stageSource
            self.asleepMin = night?.summary.minutes.asleep ?? 0
            self.liveCount = liveCount
            self.liveCoverage = liveCoverage
            self.storedUpdatedAt = storedUpdatedAt
        }
    }

    /// Value snapshot for sheet presentation. Keeping it independent of the live SwiftData model
    /// prevents a query refresh during presentation from silently changing the night being edited.
    private struct EditTarget: Identifiable {
        let id = UUID()
        let night: Date
        let inBedStart: Date
        let sleepOnset: Date
        let sleepWake: Date
        let recordedOnset: Date
        let recordedWake: Date
        /// Epochs we actually hold for this night — widens the editable bounds so a truncated
        /// night stays correctable (#188 fallout). nil = fall back to the ±3 h parity margin.
        let dataCoverage: ClosedRange<Date>?
        /// The night's already-saved edited window (nil when never edited).
        let existingEdit: ClosedRange<Date>?
    }

    /// Value snapshot for the nap add/edit sheet, independent of the live SwiftData row.
    private struct NapTarget: Identifiable {
        let id = UUID()
        let originalStart: Date?    // nil = add a new nap
        let initialStart: Date
        let initialEnd: Date
    }

    /// Latest persisted night — the source of the detail metrics (#69/#70/#71). Aligns with the
    /// displayed `night`: a fresh sync upserts it before the card settles, and the store fallback
    /// already reads from it.
    private var latest: StoredSleepSummary? { storedSleep.first }

    /// The night to show. The persisted row is merge-protected (a shorter slice can never shrink a
    /// fuller stored night — `SleepSummaryMerge`), so for the SAME night we show whichever of {this
    /// sync's fresh staging, the stored rollup} has MORE time asleep. Preferring the live staging
    /// UNCONDITIONALLY was the "sleep shrinks on every sync" display bug: a re-sync that staged a
    /// thinner fragment repainted the smaller number over the fuller stored night. Live still wins
    /// instantly when it's at least as complete, or when it's a genuinely newer night. Only ever a
    /// real night (asleep > 0); daytime naps are gated out upstream by RingSession (review #1).
    private var night: Night? { Self.selectNight(liveSegments: liveSegments, stored: storedSleep.first) }

    /// The night selection above, over explicit inputs (extracted unchanged so a test can drive it).
    static func selectNight(liveSegments: [SleepSegment], stored latestRow: StoredSleepSummary?) -> Night? {
        let live: Night? = {
            guard !liveSegments.isEmpty else { return nil }
            let s = SleepStaging.summary(liveSegments)
            guard s.minutes.asleep > 0 else { return nil }
            let start = liveSegments.map(\.start).min()
            let end = liveSegments.map(\.end).max()
            let sleep = SleepStaging.sleepWindow(liveSegments)
            // Same keying rule as the stored row (`SleepNightKey` — the day the block ENDS on), so
            // the live/stored reconciliation below (`latest.night == night.nightKey`) still lines
            // up for a pre-midnight bedtime. Anchoring on `start` here would key the live night a
            // day earlier than the row it is compared against.
            return Night(nightKey: SleepNightKey.night(for: liveSegments)
                            ?? Calendar.current.startOfDay(for: Date()),
                         summary: s, inBedStart: start, inBedEnd: end,
                         onset: sleep?.onset, wake: sleep?.wake,
                         when: end ?? start ?? Date(), wakeKnown: end != nil,
                         isManuallyEdited: false,
                         stageSource: .live)
        }()
        let stored: Night? = {
            guard let s = latestRow, s.asleepMin > 0 else { return nil }
            let currentStart = s.sleepEditCurrentInBedStart
            let currentEnd = s.sleepEditCurrentInBedEnd
            let start = currentStart > .distantPast ? currentStart : nil
            let end = currentEnd > currentStart ? currentEnd : nil
            let currentOnset = s.sleepEditCurrentOnset
            let currentWake = s.sleepEditCurrentWake
            let onset = currentOnset > .distantPast ? currentOnset : nil
            let wake = currentWake > currentOnset ? currentWake : nil
            return Night(nightKey: s.night, summary: s.asSummary, inBedStart: start, inBedEnd: end,
                         onset: onset, wake: wake,
                         when: end ?? start ?? s.night, wakeKnown: end != nil,
                         isManuallyEdited: s.isManuallyEdited,
                         stageSource: .stored)
        }()
        switch (live, stored) {
        case let (l?, r?):
            // A manual overlay is authoritative for its own night, including a trim. Comparing only
            // asleep minutes made the larger live/raw staging win and visually undo every trim.
            if l.nightKey == r.nightKey, r.isManuallyEdited { return r }
            // A genuinely newer live night (wake a day+ past the stored one) always wins; otherwise
            // it's the same night → show the fuller (more asleep) so a thin re-stage can't shrink it.
            if l.when.timeIntervalSince(r.when) > 18 * 3600 { return l }
            return l.summary.minutes.asleep >= r.summary.minutes.asleep ? l : r
        case let (l?, nil): return l
        case let (nil, r?): return r
        default: return nil
        }
    }

    /// Only offer Edit for the persisted row that is actually on screen. During the short interval
    /// where a newer live night has staged but has not yet upserted, editing `storedSleep.first`
    /// would target the older night while the button appeared attached to the newer one.
    private var editableSleepSummary: StoredSleepSummary? {
        guard let latest, let night, latest.night == night.nightKey,
              latest.inBedEnd > latest.inBedStart,
              Self.ringMayEdit(latest, log: LocalStore.ownershipLog()) else { return nil }
        return latest
    }

    /// Edit re-stages the RING's epoch archive over the night (`RingSession.applySleepEdit`), so it is
    /// offered only on a night the ring owns: one the strap keeps would take the ring's readings of
    /// strap time (decision 28; review-224d U-1). Always true with an empty log (a ring-only install).
    static func ringMayEdit(_ row: StoredSleepSummary, log: DeviceOwnershipLog) -> Bool {
        log.isEmpty || log.owner(ofNightFrom: row.inBedStart, to: row.inBedEnd) == .ringConn
    }

    /// Recency of the night on screen, resolved by the shared kit predicate so this card and the
    /// Daily-Goals Sleep ring (`GoalsCardView`) can never disagree about what counts as last night.
    /// `.missing` (orange banner) requires: past THIS MORNING'S wake (fixed all day, so it doesn't
    /// vanish in the evening — #148 Bug 2), the shown night did NOT end today, AND a sync completed
    /// after wake yet staged no today night. Before such a sync it's `.notSyncedYet` (soft note, not
    /// an alarming false negative — #148 Bug 1). A legacy rollup with no clock time is never judged.
    private var recencyStatus: MissedNight.Status {
        guard let night else { return .ok }
        return MissedNight.status(now: Date(), bedMinutes: bedMinutes, wakeMinutes: wakeMinutes,
                                  nightWake: night.wakeKnown ? night.when : nil,
                                  wakeKnown: night.wakeKnown, lastSyncAt: lastSyncAt)
    }

    /// True when last night is a genuine miss (drives the orange banner + the Goals-ring agreement
    /// invariant: whenever this is true the Goals Sleep ring is empty).
    private var lastNightMissing: Bool { recencyStatus == .missing }

    /// The night on screen exists ONLY in memory: the last drain's write stored nothing, and no
    /// persisted row covers this night's key (#204).
    ///
    /// Both halves are required, and each rules out one false positive. The outcome alone would fire
    /// on a drain that legitimately stored nothing while a perfectly good row from an earlier drain
    /// still backs the night; the missing row alone would fire in the frame between staging and the
    /// `@Query` refresh. Together they are exactly the state the tester hit — a full hypnogram on
    /// screen, `"sleep": []` in the export — which is otherwise completely invisible.
    private var nightIsUnsaved: Bool {
        guard let outcome = sleepPersistOutcome, outcome.isSilentLoss, let night else { return false }
        return !storedSleep.contains { $0.night == night.nightKey && $0.asleepMin > 0 }
    }

    /// Says the one thing the wearer can act on — this night is not saved yet — without asking them
    /// to care which branch of the write path declined. Deliberately not phrased as data loss: the
    /// epochs are still in the ring's rolling archive for `deferredNightKeyMigration`,
    /// `noStagedSegments` and `failed`, so another sync genuinely can recover it.
    private var unsavedNightNotice: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "exclamationmark.icloud").font(.caption2).foregroundStyle(.orange)
            Text(Self.unsavedNightCopy(sleepPersistOutcome))
                .font(.caption2).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    /// The ring's live staging the card may show (review-224c S-3). When another device keeps the night
    /// (decision 28a: `.ownedByOtherDevice`) or owns it with none stored (`.ownedByOtherDeviceNoRow`),
    /// the ring's reading of it is not the night: the card shows the stored, kept night (and Edit and
    /// the display agree), or the honest notice. Every other outcome passes the staging through, so a
    /// ring-only install, which never gets either outcome, is unchanged.
    static func liveSegments(_ staged: [SleepSegment], outcome: SleepPersistOutcome?) -> [SleepSegment] {
        outcome == .ownedByOtherDevice || outcome == .ownedByOtherDeviceNoRow ? [] : staged
    }

    /// The unsaved-night warning's words. A night the Helio Strap owns (it was chosen when the night
    /// began, decision 28a) but has no stored strap night is not a failure and syncing the ring again
    /// can't store it, so it says exactly that (review-224b N-3, decision 25).
    static func unsavedNightCopy(_ outcome: SleepPersistOutcome?) -> String {
        if outcome == .ownedByOtherDeviceNoRow {
            return String(localized: "The ring’s latest night began while the Helio Strap was your chosen device, so it’s the strap’s night. The ring’s reading of it isn’t saved or sent to Apple Health, and no strap night is stored for it.")
        }
        return outcome?.isRecoverableByRetry == true
            ? String(localized: "This night hasn’t been saved yet, so it isn’t in Apple Health and won’t survive a restart. Sync again near the ring — the epochs are still on it.")
            : String(localized: "This night couldn’t be saved. It isn’t in Apple Health and won’t survive a restart. Send a diagnostics export from Device Info if it keeps happening.")
    }

    /// The recency note to show above the stage details, if any: the unsaved-night warning, the
    /// orange miss banner, the soft "not synced yet" note, or nothing. The unsaved warning outranks
    /// the recency notes — a night that is on screen but unstored is a stronger statement than
    /// anything about how recent it is.
    @ViewBuilder
    private var recencyNotice: some View {
        // The strap owns the ring's latest night and stored none: the ring's reading isn't on screen
        // (`liveSegments`), so say why last night is missing (review-224b N-3, review-224c S-3).
        if nightIsUnsaved || sleepPersistOutcome == .ownedByOtherDeviceNoRow {
            unsavedNightNotice
        } else {
            switch recencyStatus {
            case .missing:      missedNightNotice
            case .notSyncedYet: notSyncedYetNotice
            case .ok:           EmptyView()
            }
        }
    }

    /// Soft, NON-alarming note for the pre-morning-sync gap: last night simply hasn't drained off
    /// the ring yet (the app stays quiet during sleep and drains are ~hourly), so we don't yet know
    /// if it was missed. Deliberately not orange — a normal wake-and-open morning must not be told
    /// "No sleep recorded" (#148 Bug 1).
    private var notSyncedYetNotice: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "arrow.triangle.2.circlepath").font(.caption2).foregroundStyle(.secondary)
            Text("Last night hasn’t synced yet. Open OpenCircuit near your device to pull it in — showing your most recent recorded night until then.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.10)))
    }

    /// Honest fallback banner shown above the stage details when `lastNightMissing`: last night didn't
    /// make it into the store, so the night below is older. The header already carries its real date;
    /// this makes sure the big total isn't mistaken for last night.
    private var missedNightNotice: some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: "moon.zzz").font(.caption2).foregroundStyle(.orange)
            Text("No sleep recorded for last night. Showing your most recent recorded night — wear your device to bed and sync in the morning.")
                .font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6).padding(.horizontal, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "moon.zzz.fill").foregroundStyle(.indigo)
                Text("SLEEP").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let editableSleepSummary, onEditSleep != nil {
                    Button("Edit") { editTarget = makeEditTarget(editableSleepSummary) }
                        .font(.caption.weight(.semibold))
                        .buttonStyle(.plain)
                        .foregroundStyle(.tint)
                        .accessibilityLabel("Edit sleep times")
                    if editableSleepSummary.isManuallyEdited {
                        Text("edited")
                            .font(.caption2).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.15)))
                            .accessibilityLabel("Manually edited")
                    }
                }
                if let night {
                    Text(Self.nightLabel(night.when, wakeKnown: night.wakeKnown))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if let night {
                recencyNotice
                content(night)
            } else {
                // Review-224d N-1: with no stored night at all, a night the strap owns but never stored
                // still gets its notice, not only the generic empty state.
                if sleepPersistOutcome == .ownedByOtherDeviceNoRow { unsavedNightNotice }
                emptyState
            }
        }
        .ocCardSurface()
        // Bedtime provenance (#198). Recomputed off the render path — two fetchLimit-1 reads, but
        // `body` runs on every @Query invalidation and a store read there is how #14's black-screen
        // launch happened. Keyed on the edge itself, so it re-runs only when the night changes.
        // Keyed on BOTH edges: the same task now resolves the trailing edge too, and an Edit that
        // moves only the wake would otherwise leave `wakeProvenance` stale against the new window.
        .task(id: EdgeKey(night)) { await refreshBedtimeProvenance() }
        // Decision 75a/75b: the overnight-average rows, read off the main thread whenever the
        // store-change signal moves.
        .task(id: DashboardReadKey(version: refresh.version, bound: vitalsLookback)) {
            let lookback = vitalsLookback
            recentVitalsLoader.request(DashboardReadKey(version: refresh.version, bound: lookback),
                                       container: modelContext.container) {
                await DashboardReads.sleepCardVitals(container: $0, lookback: lookback)
            }
        }
        // Stage provenance, on its own key and its own task. Deliberately NOT folded into `EdgeKey`:
        // that key and `refreshBedtimeProvenance` are pinned by the corpus harness, and a re-stage
        // can rewrite the timeline without moving either edge, so the two need different triggers.
        .task(id: StageProvenanceKey(night, liveCount: liveSegments.count,
                                     liveCoverage: liveEpochCoverage, storedUpdatedAt: latest?.updatedAt)) {
            await refreshStageProvenance()
        }
        .task(id: SleepNeedKey(version: refresh.version, night: storedSleep.first?.night,
                               updatedAt: storedSleep.first?.updatedAt, rows: storedSleep.count,
                               active: scenePhase == .active)) {
            await refreshSleepNeed()
        }
        .sheet(isPresented: $showSleepNeed) {
            if let sleepNeed { SleepNeedView(result: sleepNeed.result, computedAt: sleepNeed.at) }
        }
        .sheet(isPresented: $showScoreBreakdown) {
            if let breakdown = latest?.scoreBreakdown { SleepScoreBreakdownView(breakdown: breakdown) }
        }
        .sheet(item: $editTarget) { target in
            EditSleepView(
                night: target.night,
                inBedStart: target.inBedStart,
                sleepOnset: target.sleepOnset, sleepWake: target.sleepWake,
                recordedOnset: target.recordedOnset, recordedWake: target.recordedWake,
                dataCoverage: target.dataCoverage,
                existingEdit: target.existingEdit,
                onSave: { window, coverage in
                    await onEditSleep?(target.night, window, coverage) ?? nil
                })
        }
    }

    /// The rows under the score: the "How this score is made" link (unchanged from #378), the sleep
    /// need line (#382) and the on-device recap. One ViewBuilder child, because `content` is at the
    /// child limit.
    @ViewBuilder
    private func scoreFooter(_ night: Night, hasScoreBreakdown: Bool) -> some View {
        if hasScoreBreakdown {
            Button { showScoreBreakdown = true } label: {
                HStack(spacing: 4) {
                    Text("How this score is made")
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        if let sleepNeed {
            Button { showSleepNeed = true } label: {
                HStack(spacing: 4) {
                    Text(SleepNeedText.line(sleepNeed.result, now: sleepNeed.at))
                        .multilineTextAlignment(.leading)
                    Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                }
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            .buttonStyle(.plain)
            .accessibilityHint("Shows how sleep need is worked out")
        }
        if SleepRecapModel.isAvailable,
           SleepRecapAdapter.mayHaveBaseline(storedSleep, excluding: night.nightKey) {
            SleepRecapRow { recapFacts(night) }
                .id(RecapKey(night: night.nightKey, asleep: night.summary.minutes.asleep,
                             edited: night.isManuallyEdited, updatedAt: latest?.updatedAt))
        }
    }

    /// The recap row's identity: a different night, a re-stage or an edit starts it over.
    private struct RecapKey: Hashable {
        let night: Date
        let asleep: Int
        let edited: Bool
        let updatedAt: Date?
    }

    /// The facts for the on-device recap, from the night on screen and this device's earlier nights.
    /// Called on the tap only (the rows are the `@Query` results already in memory). nil = too few
    /// earlier nights from this device.
    private func recapFacts(_ night: Night) -> SleepRecap.Facts? {
        let sameDevice = latest.map { LocalStore.sameDevice(storedSleep, as: $0) } ?? storedSleep
        return SleepRecap.facts(for: SleepRecapAdapter.night(night, row: latest),
                                prior: SleepRecapAdapter.prior(sameDevice, excluding: night.nightKey))
    }

    /// `.task(id:)` key for the sleep need line: the store-change signal plus the newest night.
    private struct SleepNeedKey: Equatable {
        let version: Int
        let night: Date?
        let updatedAt: Date?
        let rows: Int
        /// The app is in the foreground: the line is worked out again on becoming active, so a bedtime
        /// that has passed drops without waiting for a store change.
        let active: Bool
    }

    /// Works out sleep need from the stored nights and recent naps. Read in a task, never in `body`.
    private func refreshSleepNeed() async {
        let now = Date()
        let cutoff = Calendar.current.date(byAdding: .day, value: -SleepNeedAdapter.napLookbackDays, to: now) ?? now
        let naps = (try? modelContext.fetch(FetchDescriptor<StoredNap>(
            predicate: #Predicate { $0.start >= cutoff }))) ?? []
        let result = SleepNeedAdapter.compute(nights: storedSleep, naps: naps, now: now)
        guard !Task.isCancelled else { return }
        sleepNeed = (result, now)
    }

    private func makeEditTarget(_ row: StoredSleepSummary) -> EditTarget {
        // Clamp anchors come from the WIDENED-recorded view (frozen recorded window ∪ any fuller
        // stagings a keptManualEdit drain recorded), so re-editing a night whose archive grew can
        // reach the newly held data. Must match `RingSession.applySleepEdit`'s validator anchors.
        let clamp = row.sleepEditClampWindow
        let onset = clamp.sleepOnset > Date.distantPast
            ? clamp.sleepOnset : clamp.inBedStart
        let wake = clamp.sleepWake > onset
            ? clamp.sleepWake : clamp.inBedEnd
        return EditTarget(night: row.night,
                          inBedStart: row.sleepEditCurrentInBedStart,
                          sleepOnset: row.sleepEditCurrentOnset,
                          sleepWake: row.sleepEditCurrentWake,
                          recordedOnset: onset, recordedWake: wake,
                          dataCoverage: sleepEditDataCoverage?(onset, wake),
                          // A night already edited must stay fully selectable even if the archive
                          // has since pruned the coverage that first allowed it (#188 review).
                          existingEdit: row.sleepEditCurrentWake > row.sleepEditCurrentInBedStart
                              ? row.sleepEditCurrentInBedStart...row.sleepEditCurrentWake : nil)
    }

    @ViewBuilder
    private func content(_ night: Night) -> some View {
        let s = night.summary
        let m = s.minutes
        let hasScoreBreakdown = latest?.scoreBreakdown != nil
        // Headline: time ASLEEP, with TIME IN BED beneath it (the two-window model) + the
        // composite Sleep Score badge (#70). Asleep and in-bed are deliberately distinct — the
        // ring's "asleep" excludes the pre-sleep wind-down and any in-bed wake.
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text("\(m.asleep / 60)h \(m.asleep % 60)m")
                        .font(.system(.largeTitle, design: .rounded).weight(.bold))
                        .monospacedDigit().contentTransition(.numericText())
                        .lineLimit(1).minimumScaleFactor(0.6)
                    Text("asleep").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                }
                Text(inBedText(night))
                    .font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Spacer()
            // The same row and the same rule as Today's Sleep dial (`LastNight.score`), so the two agree.
            if let score = LastNight.score(latest?.sleepScore) {
                if hasScoreBreakdown {
                    Button { showScoreBreakdown = true } label: { scoreBadge(score) }
                        .buttonStyle(.plain)
                        .accessibilityHint("Shows how this score is made")
                } else {
                    scoreBadge(score)
                }
            }
        }
        scoreFooter(night, hasScoreBreakdown: hasScoreBreakdown)
        stageTimeline(night)
        stageBar(night, m)
        stageLegend(night, m)
        // When we actually fell asleep / woke (distinct from the bedtime window) + latency — this is
        // what makes the in-bed-vs-asleep gap legible ("I wasn't asleep yet at 11pm").
        sleepWindowCaption(night)
        // Overnight HR / HRV / SpO₂ averages for this night (moved out of the sync card, where
        // they read as a current "latest" reading). Computed over the night window from stored
        // samples, so they describe the same night the card is showing and persist with it.
        if let avg = overnightAverages(night) {
            overnightVitals(avg)
        }
        // Detail metrics (#69/#70/#71/#76), grouped so this builder stays under the ViewBuilder
        // child limit. All read from the latest persisted summary, so they survive offline.
        detailSection()
        // Footer: sleep window · efficiency · est. caveat.
        Text(footer(night).joined(separator: " · "))
            .font(.caption2).foregroundStyle(.tertiary)
        hints(night)
    }

    /// The caption rows under the footer, as ONE ViewBuilder child — `content` is already at the
    /// 10-child limit — and, more importantly, as the ONE place their precedence is stated.
    ///
    /// AT MOST TWO ROWS EVER RENDER. `coverageHints` replaced `bedtimeProvenanceHint` and
    /// `confidenceHint` (2026-09-01) and carries their mutual exclusion forward: it suppresses BOTH
    /// the front-edge reason and the duration note on a truncated night, so `captureHint` can never
    /// stack with either, and `assess` already makes an acquisition reason and the duration note
    /// mutually exclusive — leaving {back edge, front edge} as the coverage maximum.
    /// `editedNightNotice` displaces all of them, so the overall maximum is {capture, edited}.
    /// Three stacked caveats about one night is its own defect.
    ///
    /// WHY IT DISPLACES THEM, rather than sitting alongside:
    ///
    /// - the front-edge caveat ends "tap Edit to correct it" / "Tap Edit if it's wrong". On a night
    ///   the wearer has ALREADY edited that is not a caveat, it is the app failing to notice they did
    ///   the thing it is asking for. The new line makes the same underlying statement — the ring
    ///   recorded nothing across part of this window — and credits the correction instead.
    /// - the duration note says "very still night — duration may read a little high", attributing a
    ///   high efficiency to a sensor ceiling. On an asserted night `summary.efficiency` is inflated
    ///   by the FILL, not by stillness (it is `asleep / inBed` on the display basis, which is why
    ///   `SleepProvenanceBreakdown.efficiency` refuses to publish a ratio over uncovered ground). So
    ///   that attribution is not merely redundant here, it is wrong, and naming the real cause is
    ///   strictly more honest.
    ///
    /// `captureHint` is deliberately NOT displaced: it is the only actionable row of the four ("the
    /// rest of the night didn't transfer off the ring — make sure the official app isn't connected"),
    /// it names a different problem, and its buffer-limited signature is near-disjoint from an edited
    /// night anyway — neither tester night can reach it (both in-bed spans, 439 min and 491 min, are
    /// far past `SleepCaptureCoverage.ringBufferSeconds + bufferSlack`, so it returns `.full`).
    @ViewBuilder
    private func hints(_ night: Night) -> some View {
        let editedNotice = editedNightNoticeText(night)
        captureHint(night)
        if let editedNotice {
            hintRow(systemImage: "pencil", tint: .secondary, editedNotice)
        } else {
            coverageHints(night)
        }
    }

    // MARK: Edited night with asserted-unmeasured sleep

    /// Name the part of this night that is the wearer's own account rather than a measurement, on a
    /// night where both halves of the statement are CERTAIN.
    ///
    /// ⚠️ 2026-08-24: IT NO LONGER EXPLAINS A GAP, BECAUSE THERE ISN'T ONE. It shipped to account
    /// for the Health write dropping asleep segments over unrecorded ground (card 403 min, Health
    /// 162 on the tester's 08-18 night); the maintainer reversed that, so Health now holds the whole
    /// night with the asserted part tagged as user-entered. The line stays for the half that was
    /// always the honest half — which minutes she told us — and its Health sentence was rewritten to
    /// match what we actually write (`SleepEditedNightNotice`).
    ///
    /// ⚠️ IT CARRIES NO DETECTION RISK, and that is why it can ship while the coverage-caveat card
    /// stays parked. That card fires on a SUSPECTED data gap whose false-positive rate is unknown.
    /// This one fires on `isManuallyEdited` — set by the wearer's own Save — AND on
    /// `sleepBasis == .assertedTagged` with a positive `assertedAsleepSeconds`, both written by
    /// `applySleepEdit` from `SleepProvenanceBreakdown` over the actual record set. Neither is an
    /// inference, so neither can be a false positive.
    ///
    /// Reads only the row already on screen (`latest`, from the existing `@Query`) — no store fetch,
    /// no async, nothing that could put a read back on the render path (#14).
    private func editedNightNoticeText(_ night: Night) -> String? {
        // Same identity guard as `editableSleepSummary`: only the persisted row that IS the night on
        // screen may speak for it. `night.isManuallyEdited` can only be true on the stored branch.
        guard night.isManuallyEdited, let row = latest, row.night == night.nightKey else { return nil }
        // `.assertedTagged` is written ONLY by an edit whose breakdown carried asserted time. A
        // legacy row is `.unknown` — its split is genuinely not known, and a night we cannot describe
        // must stay silent rather than be described anyway.
        guard SleepBasis(stored: row.sleepBasis) == .assertedTagged else { return nil }
        return SleepEditedNightNotice.line(measuredAsleep: row.measuredAsleepSeconds,
                                           assertedAsleep: row.assertedAsleepSeconds,
                                           mirrorsSleepToHealth: mirrorsSleepToHealth)
    }

    /// The night's caveats, rendered from ONE `SleepConfidence.Assessment` in its own order:
    /// trailing edge, then leading edge, then the duration note.
    ///
    /// ⚠️ THIS IS THE CARD BRANCH THAT WAS PARKED (`feat/sleep-coverage-card`, a9f249c, 2026-08-19)
    /// on the stated grounds that "that card fires on a SUSPECTED data gap whose false-positive rate
    /// is unknown". What is known, measured over the 21 staged corpus nights by
    /// `SleepCoverageMeasureTests`: it moves "some caveat" from 7/21 to 8/21 — ONE extra night, not
    /// a flood — newly caveats `R2_2026-08-17` and `R2_2026-08-18` (the two nights understated by
    /// 246 min, which nothing shipped says a word about), drops the 21.4-min pre-bedtime gap on
    /// `R3_2026-08-09`, and takes the labelled cross-tab from TP 0 / FP 2 to TP 3 / FP 0.
    /// ⚠️ THAT "FP 0" IS OUT OF **ONE** GOOD LABELLED NIGHT. It is not a rate, and the original
    /// concern is therefore reduced, not answered.
    ///
    /// ⚠️ `!isLikelyTruncated` GUARDS TWO REASONS, NOT ONE. The deleted `bedtimeProvenanceHint`
    /// carried it for its own stated reason — "suppressed when `captureHint` already fired: a
    /// truncated night is the same class of statement … two stacked caveats about the same edge read
    /// as nagging". Applying it only to the duration note let `captureHint` ("Synced only from
    /// 01:12") and `.noRecordingBeforeBedtime` ("01:12 is when the ring started recording again")
    /// render together about the SAME edge, and with both acquisition reasons firing the card could
    /// show THREE rows — breaking the two-row ceiling `hints(_:)` above states as an invariant.
    /// `contiguous` really is the duration note's alone: it is an efficiency-artifact test.
    @ViewBuilder
    private func coverageHints(_ night: Night) -> some View {
        // The tag, not just the value: a stale assessment from the previous night must not be
        // painted under this one while the refresh task is still in flight.
        if let resolved = coverage, resolved.nightKey == night.nightKey {
            let assessment = resolved.assessment
            // Only meaningful on a CONTIGUOUS night: if the wall-clock in-bed span far exceeds the
            // summed in-bed there are gaps, so efficiency is an artifact rather than stillness.
            let contiguous: Bool = {
                guard let s = night.inBedStart, let e = night.inBedEnd else { return true }
                return SleepWindowCaption.isContiguous(span: e.timeIntervalSince(s),
                                                       measuredInBed: night.summary.inBed)
            }()
            let truncated = isLikelyTruncated(night)
            let rows = SleepConfidence.hints(assessment, clock: Self.clock,
                                             recorder: recordingDevice(night) == .helioStrap ? .strap : .ring).filter { hint in
                switch hint.reason {
                case .durationLikelyHigh:        return contiguous && !truncated
                case .noRecordingBeforeBedtime:  return !truncated
                case .noRecordingAfterWake:      return true
                }
            }
            // `Hint.reason` is Hashable and `assess` emits at most one of each case, so it is a
            // stable identity — unlike a positional offset, which reshuffles every row when the
            // list shrinks.
            ForEach(rows, id: \.reason) { hint in
                hintRow(systemImage: hint.systemImage, tint: .secondary, hint.text)
            }
        }
    }

    /// True when last night looks TRUNCATED — the synced window starts late / runs short vs the scheduled
    /// bedtime — positive evidence only (see `SleepCaptureCoverage`). Shared by the capture tip and the
    /// confidence note so the two stay MUTUALLY EXCLUSIVE: a truncated night is UNDER-captured, the exact
    /// opposite of the "duration may read high" case. (The cause is the ring not handing off the whole
    /// night — a contended/interrupted resume pointer, NOT a ~4.75 h buffer overflow: the ring buffers
    /// for days, PROTOCOL §3.)
    ///
    /// RING NIGHTS ONLY (#257). Every cause above, and every lever `captureHint` names, is the ring's
    /// hand-off. A strap night's in-bed start is the strap's own record's sleep start
    /// (`HelioSleepSelection.inBedSpan`, decision 70a), not a resume pointer, so a short strap night is not evidence of a
    /// truncated transfer and must not tell its wearer to close the RingConn app.
    private func isLikelyTruncated(_ night: Night) -> Bool {
        guard recordingDevice(night) == .ringConn else { return false }
        // Scheduled bedtime for this night, only when the user enabled a manual schedule — without it
        // we can't tell a truncated night from a genuinely short one, so no hint (see SleepCaptureCoverage).
        let bedtime: Date? = {
            guard scheduleEnabled, let wake = night.inBedEnd else { return nil }
            return SleepWindow.interval(bedMinutes: bedMinutes, wakeMinutes: wakeMinutes,
                                        nightEndingNear: wake)?.start
        }()
        guard let onset = night.inBedStart else { return false }
        return SleepCaptureCoverage.classify(capturedOnset: onset, capturedInBed: night.summary.inBed,
                                             scheduledBedtime: bedtime) == .likelyTruncated
    }

    /// The device that recorded `night`: the device you went to bed with keeps it (decision 28a,
    /// `DeviceOwnershipLog.owner(ofNightFrom:to:)`), which after a switch need not be the one in use.
    /// The ring with an empty log (a ring-only install). A legacy rollup with no clock times is
    /// judged at its night key.
    private func recordingDevice(_ night: Night) -> ActiveDeviceChoice {
        let start = night.inBedStart ?? night.nightKey
        let family = LocalStore.ownershipLog().owner(ofNightFrom: start, to: night.inBedEnd ?? start)
        return SharedScreenCopy.device(owning: family)
    }

    /// Actionable tip when last night looks truncated: the ring didn't hand off the whole night. The
    /// levers the user controls are keeping the official RingConn app from grabbing the ring (only one
    /// app can pull it) and opening OpenCircuit in the morning so the night syncs in one pass.
    @ViewBuilder
    private func captureHint(_ night: Night) -> some View {
        if let onset = night.inBedStart, isLikelyTruncated(night) {
            hintRow(systemImage: "bolt.badge.clock", tint: .orange,
                    String(localized: "Synced only from \(onset.formatted(date: .omitted, time: .shortened)) — the rest of the night didn’t transfer off the ring. Make sure the official RingConn app isn’t connected (only one app can pull the ring), then open OpenCircuit in the morning to sync the full night."))
        }
    }

    // MARK: Bedtime provenance (#198)

    /// Recompute whether this night's leading edge was WITNESSED or is just where recording resumed.
    ///
    /// Derived, never persisted — deliberately. The issue proposed a stored provenance flag, which
    /// means a SwiftData migration, and the sibling branch `fix/sleep-wake-evidence-persistence` is
    /// on HOLD for exactly that reason: every migration is a launch-crash surface whose recovery path
    /// (`wipeAndRecoverForeground`) deletes un-resyncable raw history, and its migration tests pass
    /// on the simulator only. The same answer is already computable from rows on disk, so this ships
    /// the user-visible half of #198 at zero schema risk. The cost is that a night older than sample
    /// retention degrades to `.unknown` — which the classifier reports honestly rather than
    /// mistaking for "witnessed".
    ///
    /// ⚠️ THE PERSISTED ROWS ALONE MEASURE OUR SYNC CURSOR, NOT THE RING — and this is the one of
    /// the three edge probes that says the answer to the WEARER, in plain English. The stored
    /// samples are what survived `SyncCursor.selectNew`, which is strictly forward-only, so a single
    /// late-stamped live auto-measure sample strands every earlier epoch the ring hands over
    /// afterwards. 🟢 Measured on the tester's night of 2026-08-25 (Gen 2 Air FR04.009, build 47) —
    /// in the EXPORT, which runs this same store-only probe: `bedtimeVerdict=resumedAfterGap`,
    /// `bedtimeGapSeconds=6641` before a 02:04:37 bedtime, where 02:04:37 − 6641 s = 00:13:56 is
    /// exactly the last PERSISTED heart-rate row — while the ring HAD recorded all 111 of those
    /// minutes, they being inside an unbroken run of 162 consecutive 150 s epochs
    /// (20:36:37 → 03:19:07). `BedtimeProvenance` turns that verdict into
    /// "…it recorded nothing for 1h 51m before that. If you were already in bed, tap Edit to
    /// correct it" — an invitation to overwrite a bedtime that was right.
    ///
    /// ⚠️ Stated as what the verdict DRIVES, not as what she saw. This function probes the window
    /// the card PRINTS (edit-aware) while the export probes the RECORDED one, so on an edited night
    /// the two edges are not the same instant; and `coverageHints` suppresses the front-edge reason
    /// when `isLikelyTruncated` fires. What is established is the probe's defect class, not that this
    /// exact sentence rendered on her phone.
    ///
    /// So the two instants are unioned with this ring's ~30 h epoch archive, exactly as the export's
    /// `coverageFraction` already is — `ExportCoverageWitness.edges` carries the derivation, the
    /// widening (`EpochArchive.retention`, not a number chosen here) and why the union can only ever
    /// SHRINK a reported gap, so a night whose recording really did stop still says so.
    ///
    /// The archive is read straight from `EpochArchiveStore` rather than injected, because this view
    /// has no `RingSession` and the hint must render with the ring disconnected — which is most of
    /// the day. `RingMetadataStore.load().identifier` is the same CoreBluetooth peripheral UUID
    /// `RingSession` namespaces the archive with (`RingSession.swift:822` / `:1752`), so it names an
    /// archive rather than inventing a key. Cost is one UserDefaults blob decode (~17 KB, capped by
    /// `EpochArchive.retention`) per appearance, off the `body` path in the same `.task(id:)` that
    /// already runs two indexed store fetches here.
    @MainActor
    private func refreshBedtimeProvenance() async {
        // Resolved ONCE: `night` re-stages `liveSegments` and re-reads the stored rollup on every
        // access, and this function needs both of its clock times.
        guard let resolved = night, let start = resolved.inBedStart else {
            coverage = nil
            return
        }
        let store = LocalStore(modelContext)
        // HEART RATE specifically: it is band-guarded to 30…220 bpm, so a charging or pocketed ring
        // yields none. A skin-temp or step row would NOT work — those keep arriving from a docked
        // ring, and the #198 night is precisely a charge cycle, so they would call it "witnessed".
        let last = try? store.latestSample(kind: .heartRate, before: start)
        let earliest = try? store.earliestSample(kind: .heartRate)
        // `inBedEnd` falls back to the bedtime on a legacy rollup that stored no wake clock; `edges`
        // normalises a degenerate window rather than collapsing it (`ExportCoverageWitness.edges`).
        let end = resolved.inBedEnd ?? start
        // THIRD fetchLimit-1 read, and the reason the trailing edge can be classified at all: this
        // argument was `nil` while only the bedtime hint consumed the result. Same kind and the same
        // band guard as the two above, so both edges are judged by one witness.
        let first = try? store.earliestSample(kind: .heartRate, after: end)
        let ringID = RingMetadataStore().load().identifier
        let archive = ringID.isEmpty ? [] : EpochArchiveStore(namespace: ringID).load()
        let edges = ExportCoverageWitness.edges(
            archives: archive.isEmpty ? [] : [archive],
            storedLastBeforeStart: last?.start,
            storedFirstAfterEnd: first?.start,
            storedEarliestRetained: earliest?.start,
            inBedStart: start,
            inBedEnd: end)
        // ONE assessment for both edges and the duration note. `edges.coverage` carries the run
        // after the trailing edge, not just its first instant — `edges` already unions the store
        // with the epoch archive, and it was that union's single 30 s epoch that bought a
        // `.witnessed` on the night this changed (see `WakeProvenance.resumeRunMaxSeconds`).
        //
        // `assess` also enforces the mutual exclusion the two old hint builders could not: an
        // acquisition reason suppresses the duration-reads-high note, because "your duration may
        // read a little HIGH" on a night that lost four hours is the inverse of the truth.
        coverage = (resolved.nightKey,
                    SleepConfidence.assess(resolved.summary, coverage: edges.coverage))
    }

    // MARK: Stage provenance (the hatched share of the bar)

    /// Resolve how much of each displayed stage is the wearer's own account over ground we can PROVE
    /// holds no records, from the SAME timeline the displayed minutes were summed from.
    ///
    /// Off the render path for the reason `refreshBedtimeProvenance` gives: `body` runs on every
    /// `@Query` invalidation, and the stored branch has to decode `hypnogramData` (a JSON blob whose
    /// backing store is faulted on first touch). One decode per night change, not one per render.
    ///
    /// A LIVE night can never produce a hatch: `SleepStaging.classify` emits only `.measured`
    /// segments, so this resolves to nil there and the bar is drawn exactly as before.
    @MainActor
    private func refreshStageProvenance() async {
        guard let resolved = night else {
            assertedStages = nil
            hypnogram = nil
            return
        }
        let segments: [SleepSegment]
        let isRing: Bool
        let epochCoverage: SleepEpochCoverage?
        switch resolved.stageSource {
        case .live:
            segments = liveSegments
            isRing = true
            epochCoverage = liveEpochCoverage
        case .stored:
            // Same identity guard as `editableSleepSummary`: only the row that IS the night on
            // screen may speak for it.
            guard let row = latest, row.night == resolved.nightKey else {
                assertedStages = nil
                hypnogram = nil
                return
            }
            segments = SleepHypnogramCodec.decode(row.hypnogramData)
            isRing = LocalStore.ownershipLog().owner(at: row.inBedStart) == .ringConn
            epochCoverage = isRing ? row.recordedEpochCoverage : nil
        }
        hypnogram = (resolved.nightKey, segments, isRing, epochCoverage)
        let b = SleepProvenanceBreakdown(segments: segments)
        // `.asserted` ONLY, matching `hasAssertedTime` — `.assertedCoverageUnknown` behaves exactly
        // as this app behaved before provenance existed, and hatching it would put a mark on every
        // night older than the ~30 h epoch archive.
        let resolvedStages = AssertedStages(nightKey: resolved.nightKey,
                                            light: b.assertedLight,
                                            deep: b.assertedDeep,
                                            rem: b.assertedREM,
                                            awake: b.assertedAwake)
        assertedStages = resolvedStages.total > 0 ? resolvedStages : nil
    }

    /// The asserted split for the night currently on screen, in whole minutes and CLAMPED to the
    /// minutes actually displayed for each stage.
    ///
    /// The clamp is load-bearing, not defensive tidiness: the displayed totals come from the stored
    /// minute COLUMNS while the split comes from the stored TIMELINE, and the two are written by
    /// different code paths. Without it a disagreement between them could hatch more of a bar than
    /// the bar contains, or print more asserted minutes for a stage than the legend shows for it —
    /// a caveat that contradicts its own headline. Clamping can only ever UNDER-state the asserted
    /// share, which is the safe direction for a caveat about our own honesty.
    private func assertedMinutes(_ night: Night,
                                 _ m: (inBed: Int, awake: Int, light: Int, deep: Int, rem: Int, asleep: Int))
        -> (light: Int, deep: Int, rem: Int, awake: Int)? {
        guard let a = assertedStages, a.nightKey == night.nightKey else { return nil }
        func mins(_ seconds: TimeInterval, cap: Int) -> Int {
            min(cap, max(0, Int((seconds / 60).rounded())))
        }
        let out = (light: mins(a.light, cap: m.light), deep: mins(a.deep, cap: m.deep),
                   rem: mins(a.rem, cap: m.rem), awake: mins(a.awake, cap: m.awake))
        return (out.light + out.deep + out.rem + out.awake) > 0 ? out : nil
    }

    /// The night's stages over time (`SleepHypnogramChart`), when its timeline is known. Nothing at
    /// all otherwise — the bar and legend below still give the totals, and a timeline is never drawn
    /// from the totals alone.
    @ViewBuilder
    private func stageTimeline(_ night: Night) -> some View {
        if let h = hypnogram, h.nightKey == night.nightKey, !SleepHypnogramChart.plotted(h.segments).isEmpty {
            SleepHypnogramChart(segments: h.segments, height: 130,
                                showsRingCoverage: h.isRing, epochCoverage: h.epochCoverage)
                .padding(.top, 4)
            if h.segments.contains(where: { $0.provenance != .measured }) {
                Text("Faded blocks are time you entered when editing this night, not something the device measured.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A gap rendered at the precision the measurement supports — whole minutes under an hour, then
    /// hours and minutes. Never seconds: the underlying edge is a 150 s epoch boundary.
    ///
    /// Delegates to the kit so this row and the edited-night notice beside it cannot drift into two
    /// different renderings of the same span.
    private static func approximateDuration(_ seconds: TimeInterval) -> String {
        SleepEditedNightNotice.duration(seconds)
    }

    /// One Sleep-card caption row: a small tinted SF Symbol + secondary caption text. Shared by the
    /// capture, bedtime, confidence and edited-night hints so their layout (spacing / font / padding)
    /// can't drift apart.
    ///
    /// The glyph is decorative — every one of these rows says in words what its symbol hints at — so
    /// it is hidden from VoiceOver and the row is combined into a single element. Without this the
    /// wearer hears the symbol's own name ("pencil", "bed double") announced ahead of the sentence,
    /// and the row is swiped through in two stops instead of one.
    @ViewBuilder
    private func hintRow(systemImage: String, tint: Color, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 6) {
            Image(systemName: systemImage).font(.caption2).foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(text).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
    }

    /// The Wave-1 sleep-detail rows in one group: per-stage HR, overnight stress, skin-temp
    /// baseline, movement chart, naps, and the subjective rating.
    @ViewBuilder
    private func detailSection() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            perStageHR()       // #70 per-stage average HR
            stressRow()        // #71 overnight stress
            osaRow()           // #91 sleep-apnea SpO₂ (dense 0x48 assessment)
            skinTempSection()  // #69 nightly skin-temp + baseline offset + mini chart
            movementSection()  // #70 2.5-min / 3-level movement chart
            napsRow()          // #76 daytime naps
            feelRating()       // #70 subjective rating
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Sleep Score badge (#70)

    /// Tier color for a 0–100 composite Sleep Score (≥85 / 70–84 / <70).
    private func scoreColor(_ score: Int) -> Color {
        switch SleepScore.Tier.of(score) {
        case .excellent: return .green
        case .good: return .teal
        case .needsImprovement: return .orange
        }
    }

    private func scoreBadge(_ score: Int) -> some View {
        VStack(spacing: 0) {
            Text("\(score)")
                .font(.system(.title2, design: .rounded).weight(.bold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.6)
            Text("score").font(.system(size: 9)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10).padding(.vertical, 4)
        .background(RoundedRectangle(cornerRadius: 10).fill(scoreColor(score).opacity(0.18)))
        .foregroundStyle(scoreColor(score))
    }

    // MARK: Per-stage HR (#70)

    @ViewBuilder
    private func perStageHR() -> some View {
        let stages: [(name: String, bpm: Int)] = [
            (String(localized: "Deep"), latest?.hrDeep ?? 0), (String(localized: "Light"), latest?.hrLight ?? 0),
            (String(localized: "REM"), latest?.hrRem ?? 0), (String(localized: "Awake"), latest?.hrAwake ?? 0),
        ].filter { $0.1 > 0 }
        if !stages.isEmpty {
            VStack(alignment: .leading, spacing: 4) {
                Text("Avg HR by stage").font(.caption2).foregroundStyle(.secondary)
                HStack(spacing: 16) {
                    ForEach(stages, id: \.name) { stage in stat(stage.name, "\(stage.bpm)", String(localized: "bpm")) }
                }
            }
            .padding(.top, 2)
        }
    }

    // MARK: Overnight stress (#71)

    @ViewBuilder
    private func stressRow() -> some View {
        if let score = latest?.stressScore, score > 0 {
            let band = SleepStress.Band.of(score)
            HStack(spacing: 6) {
                Image(systemName: "waveform.path.ecg").font(.caption2).foregroundStyle(stressColor(band))
                Text("Overnight stress").font(.caption2).foregroundStyle(.secondary)
                Text("\(score)").font(.caption.weight(.semibold)).monospacedDigit()
                Text(band.label).font(.caption2).foregroundStyle(stressColor(band))
                Text("· est.").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.top, 2)
        }
    }

    // MARK: Sleep-apnea SpO₂ (#91)

    /// Overnight blood-oxygen row from the dense `0x48` sleep-apnea assessment. Hidden unless a
    /// burst was decoded for this night (`osaValidWindows > 0`). Avg SpO₂ is validated (±1 %); the
    /// nadir / time-below-90 % / ODI are ESTIMATES, so the whole row is tagged EXPERIMENTAL with a
    /// not-a-diagnosis caveat (parallels the `· est.` convention on stress/naps).
    @ViewBuilder
    private func osaRow() -> some View {
        if let s = latest, s.osaValidWindows > 0 {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "lungs.fill").font(.caption2).foregroundStyle(.blue)
                    Text("Blood oxygen").font(.caption2).foregroundStyle(.secondary)
                    Text("EXPERIMENTAL")
                        .font(.system(size: 8).weight(.bold))
                        .padding(.horizontal, 4).padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 3).fill(Color.orange.opacity(0.18)))
                        .foregroundStyle(.orange)
                }
                HStack(spacing: 16) {
                    stat(String(localized: "Avg"), OnScreenFormat.string(format: "%.0f", s.osaAvgSpO2), "%")
                    stat(String(localized: "Min"), OnScreenFormat.string(format: "%.0f", s.osaMinSpO2), "%")
                    if s.osaTimeBelow90Sec >= 30 {
                        stat("<90%", "\(Int((s.osaTimeBelow90Sec / 60).rounded()))", String(localized: "min"))
                    }
                    stat(String(localized: "ODI"), OnScreenFormat.string(format: "%.1f", s.osaODI), "/h")
                }
                Text("Estimate from the ring's overnight PPG — not a medical diagnosis. See a clinician for sleep-apnea evaluation.")
                    .font(.system(size: 9)).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        }
    }

    private func stressColor(_ band: SleepStress.Band) -> Color {
        switch band {
        case .relaxed: return .green
        case .normal: return .teal
        case .medium: return .orange
        case .high: return .red
        }
    }

    // MARK: Skin-temperature baseline + nightly deviation (#69)

    /// Build a `SkinTempBaseline.NightReport` for the latest night from the trailing stored nights.
    private var tempReport: SkinTempBaseline.NightReport? {
        guard let latest, latest.skinTempC > 0 else { return nil }
        // Decision 29: only the latest night's own device's nights (every night with an empty log).
        let priorNights = LocalStore.sameDevice(storedSleep, as: latest)
            .filter { $0.skinTempC > 0 && $0.night != latest.night }
            .map { SkinTempBaseline.NightlyTemp(night: $0.night, celsius: $0.skinTempC) }
        return SkinTempBaseline.report(tonight: latest.skinTempC, priorNights: priorNights)
    }

    @ViewBuilder
    private func skinTempSection() -> some View {
        if let r = tempReport {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "thermometer.medium").font(.caption2).foregroundStyle(.pink)
                    Text("Skin temp").font(.caption2).foregroundStyle(.secondary)
                    Text(skinTempString(r.nightlyC))
                        .font(.caption.weight(.semibold)).monospacedDigit()
                    if let off = r.offsetC {
                        Text("\(skinTempDeltaString(off)) vs baseline")
                            .font(.caption2).foregroundStyle(tempColor(r.band))
                    } else {
                        Text("baseline building").font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                tempChart()
            }
            .padding(.top, 2)
        } else if latest != nil {
            // A night was staged but carries no usable temperature. Say so, and say WHY — a tester
            // who saw temperature appear on some nights and vanish on others reasonably assumed the
            // readings were unreliable (or that switching fingers had broken something). Skin temp
            // rides the LIVE 0x10/0x87 descriptor and is not in the drainable history, so a night
            // the link kept dropping simply has too few samples to represent the night's curve
            // (`SkinTempBaseline.minNightlySamples`). Showing nothing at all was the part that read
            // as a defect.
            HStack(spacing: 6) {
                Image(systemName: "thermometer.medium").font(.caption2).foregroundStyle(.tertiary)
                Text(Self.noSkinTempNote(nightOwner: latest.map {
                    LocalStore.ownershipLog().owner(ofNightFrom: $0.inBedStart, to: $0.inBedEnd)
                } ?? .ringConn))
                    .font(.caption2).foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 2)
        }
    }

    /// Why a staged night has no skin temperature, for the device that keeps the night (decision 28a:
    /// the device you went to bed with, `owner(ofNightFrom:to:)`; the ring for every ring-only
    /// install). The
    /// ring's reason is its live-only temperature above; the strap's temperature is in its history,
    /// but only its worn minutes inside its own sleep window, 30–42 °C, count (decisions 12, 25).
    static func noSkinTempNote(nightOwner: DeviceOwnershipLog.Family) -> String {
        switch nightOwner {
        case .zeppOS:
            return String(localized: "No skin temperature for this night — the strap recorded too few usable readings while worn during this sleep to compare.")
        case .ringConn:
            return String(localized: "No skin temperature for this night — it's only recorded while the ring stays connected, and there weren't enough readings to compare.")
        }
    }

    /// Format a Celsius skin-temp value in the user's chosen unit (#83).
    private func skinTempString(_ celsius: Double) -> String {
        let unit = TemperatureUnit(rawValue: tempUnitRaw) ?? .celsius
        return UnitsFormatter.temperature(celsius, unit: unit)
    }

    /// Format a skin-temp OFFSET from baseline in the user's chosen unit. A delta scales by 9/5
    /// (no +32), so this must use the delta formatter — not the absolute one — and must honour the
    /// same unit as the value above (it was hardcoded to °C while the value showed °F).
    private func skinTempDeltaString(_ celsiusDelta: Double) -> String {
        let unit = TemperatureUnit(rawValue: tempUnitRaw) ?? .celsius
        return UnitsFormatter.temperatureDelta(celsiusDelta, unit: unit)
    }

    private func tempColor(_ band: SkinTempBaseline.DeviationBand?) -> Color {
        switch band {
        case .abnormalRise: return .red
        case .abnormalDrop: return .blue
        default: return .secondary
        }
    }

    /// Bar color for a nightly offset: green within ±1 °C, red/blue when abnormal.
    private func tempBarColor(_ off: Double) -> Color {
        let band = SkinTempBaseline.deviationBand(offset: off)
        return band == .normal ? .green : tempColor(band)
    }

    /// Compact baseline chart (#69): each recent night's offset from the rolling baseline as a
    /// bar above (warmer) / below (cooler) a center baseline line.
    @ViewBuilder
    private func tempChart() -> some View {
        // Decision 29: the latest night's device's nights only (every night with an empty log).
        let nights = (latest.map { LocalStore.sameDevice(storedSleep, as: $0) } ?? storedSleep).filter { $0.skinTempC > 0 }
        if nights.count >= SkinTempBaseline.minBaselineNights,
           let baseline = SkinTempBaseline.baseline(
                priorNights: nights.map { SkinTempBaseline.NightlyTemp(night: $0.night, celsius: $0.skinTempC) }) {
            // Oldest→newest, last ~14 nights, as offsets from the baseline.
            let points = nights.sorted { $0.night < $1.night }.suffix(14).map { $0.skinTempC - baseline }
            let maxAbs = max(points.map { abs($0) }.max() ?? 0.5, 0.5)
            GeometryReader { geo in
                let halfH = geo.size.height / 2
                HStack(alignment: .center, spacing: 2) {
                    ForEach(Array(points.enumerated()), id: \.offset) { _, off in
                        let frac = min(max(off / maxAbs, -1), 1)         // -1…1
                        let barH = max(abs(frac) * halfH, 1)
                        VStack(spacing: 0) {
                            ZStack(alignment: .bottom) {
                                Color.clear
                                if frac >= 0 { Rectangle().fill(tempBarColor(off)).frame(height: barH) }
                            }.frame(height: halfH)
                            ZStack(alignment: .top) {
                                Color.clear
                                if frac < 0 { Rectangle().fill(tempBarColor(off)).frame(height: barH) }
                            }.frame(height: halfH)
                        }
                    }
                }
                .overlay(alignment: .center) {
                    Rectangle().fill(Color.secondary.opacity(0.4)).frame(height: 1)
                }
            }
            .frame(height: 24)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Skin temperature vs baseline, last \(points.count) nights")
            .accessibilityValue(tempChartSummary(points))
        }
    }

    /// VoiceOver summary for the skin-temp baseline chart: tonight's offset direction/size and how
    /// many of the shown nights fell outside the normal band. `offsets` are °C from the rolling baseline.
    private func tempChartSummary(_ offsets: [Double]) -> String {
        guard let tonight = offsets.last else { return "" }
        let abnormal = offsets.filter { SkinTempBaseline.deviationBand(offset: $0) != .normal }.count
        // Reuse the unit-aware delta formatter (signed, °C/°F per the user's setting) so a °F user
        // doesn't hear a raw Celsius magnitude.
        return String(localized: "Tonight \(skinTempDeltaString(tonight)) from baseline; \(String(abnormal)) of \(String(offsets.count)) nights outside the normal band")
    }

    // MARK: Body-movement chart (#70)

    @ViewBuilder
    private func movementSection() -> some View {
        let levels = latest?.movementLevels ?? []
        if !levels.isEmpty {
            let summary = movementSummary(levels)
            VStack(alignment: .leading, spacing: 4) {
                Text("Movement").font(.caption2).foregroundStyle(.secondary)
                // Encode level in BAR HEIGHT as well as colour (still=short, light=mid, active=full)
                // so the strip is legible in greyscale — yellow-vs-orange is a hard colourblind pair.
                //
                // ONE FIXED-WIDTH COLUMN PER EPOCH, with the bar drawn inside its column — rather
                // than sizing the bars and letting `HStack(spacing:)` add the gaps on top. The old
                // form paid for its 1pt gap out of each bar (`geo.width / N - 1`), which balances
                // only while that subtraction is affordable: once `geo.width / N` fell below 1.5 the
                // `max(…, 0.5)` floor took over, the gaps stopped being paid for, and the strip's
                // content grew to `1.5N - 1` — wider than the strip itself, so the end of the night
                // was silently clipped away. At the 329.4pt card that begins at N = 220 epochs, i.e.
                // a 9h09m night (`Command.syncEpoch`, 150 s per level); a 12h30m night lost 27% of
                // its strip. Columns sum to exactly `geo.size.width` for any N, so it cannot overflow.
                GeometryReader { geo in
                    let column = geo.size.width / CGFloat(levels.count)
                    // Spend a 1pt gap only where the column can afford one and still leave ink.
                    let bar = max(column - (column >= 1.5 ? 1 : 0), 0.5)
                    HStack(alignment: .bottom, spacing: 0) {
                        ForEach(Array(levels.enumerated()), id: \.offset) { _, lvl in
                            Rectangle().fill(movementColor(lvl))
                                .frame(width: bar,
                                       height: max(geo.size.height * movementHeightFraction(lvl), 1))
                                .frame(width: column, alignment: .leading)
                        }
                    }
                    .frame(maxHeight: .infinity, alignment: .bottom)
                }
                .frame(height: 16)
                .clipShape(RoundedRectangle(cornerRadius: 3))
                // Text summary for sighted colourblind users (and the VoiceOver value below).
                Text(summary).font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.top, 2)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Movement")
            .accessibilityValue(summary)
        }
    }

    /// One-line movement summary (dominant level + count of restless runs) shared by the visible
    /// caption and the VoiceOver value. `levels`: 0=still, 1=light, 2=active (may be a partial night).
    private func movementSummary(_ levels: [Int]) -> String {
        let still = levels.filter { $0 == 0 }.count
        let moving = levels.count - still
        guard moving > 0 else { return String(localized: "Still all night") }
        var runs = 0, inRun = false
        for l in levels {
            if l >= 1 { if !inRun { runs += 1; inRun = true } } else { inRun = false }
        }
        let lead = still >= moving ? String(localized: "Mostly still") : String(localized: "Restless")
        let periods = PluralCopy.restlessPeriods(runs)
        return String(localized: "\(lead) · \(periods)")
    }

    /// Bar-height fraction per movement level (the non-colour cue): still low, active full.
    private func movementHeightFraction(_ level: Int) -> CGFloat {
        switch level {
        case 2: return 1.0     // active
        case 1: return 0.65    // light
        default: return 0.35   // still
        }
    }

    private func movementColor(_ level: Int) -> Color {
        switch level {
        case 2: return .orange       // active
        case 1: return .yellow       // light
        default: return Color.secondary.opacity(0.25)   // still
        }
    }

    // MARK: Naps (#76)

    @ViewBuilder
    private func napsRow() -> some View {
        if let onNap {
            let totalMin = todayNaps.reduce(0) { $0 + $1.asleepMin }
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: "sun.max.fill").font(.caption2).foregroundStyle(.yellow)
                    Text("Naps today").font(.caption2).foregroundStyle(.secondary)
                    if !todayNaps.isEmpty {
                        Text("\(todayNaps.count)").font(.caption.weight(.semibold)).monospacedDigit()
                        Text("· \(totalMin)m · est.").font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { napTarget = addNapTarget() } label: {
                        Label("Add", systemImage: "plus.circle").font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.plain).foregroundStyle(.tint)
                }
                ForEach(todayNaps, id: \.start) { nap in
                    Button {
                        // originalStart is the STABLE dedup key; the initial window is the effective one.
                        napTarget = NapTarget(originalStart: nap.start,
                                              initialStart: nap.effectiveStart, initialEnd: nap.effectiveEnd)
                    } label: {
                        HStack(spacing: 6) {
                            Text(napTimeLabel(nap)).font(.caption2)
                            if nap.isManuallyAdded {
                                Text("added").font(.caption2).foregroundStyle(.secondary)
                            } else if nap.isManuallyEdited {
                                Text("edited").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "pencil").font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Edit nap, \(napTimeLabel(nap))")
                }
            }
            .padding(.top, 2)
            .sheet(item: $napTarget) { t in
                NapEditView(
                    originalStart: t.originalStart,
                    initialStart: t.initialStart, initialEnd: t.initialEnd,
                    night: nightInterval,
                    otherNaps: todayNaps.filter { $0.start != t.originalStart }
                        .map { DateInterval(start: $0.start, end: max($0.end, $0.start.addingTimeInterval(1))) },
                    onSave: { originalStart, window in await onNap(originalStart, window) })
            }
        } else {
            // "Today" as `todayNaps` means it: started today.
            let settling = HelioSettlingNaps.shown(settlingNapsData, stored: todayNaps.map(\.shownWindow), now: Date())
                .filter { Calendar.current.isDateInToday($0.start) }
            if !todayNaps.isEmpty || !settling.isEmpty {
                let totalMin = todayNaps.reduce(0) { $0 + $1.asleepMin }
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Image(systemName: "sun.max.fill").font(.caption2).foregroundStyle(.yellow)
                        Text("Naps today").font(.caption2).foregroundStyle(.secondary)
                        if !todayNaps.isEmpty {
                            Text("\(todayNaps.count)").font(.caption.weight(.semibold)).monospacedDigit()
                            Text("· \(totalMin)m total · est.").font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(settling, id: \.start) { SettlingNapRow(window: $0, font: .caption2) }
                }
                .padding(.top, 2)
            }
        }
    }

    /// Default window for a new nap — a 30-min block ending an hour ago (the user adjusts it).
    private func addNapTarget() -> NapTarget {
        let end = Date().addingTimeInterval(-3600)
        return NapTarget(originalStart: nil, initialStart: end.addingTimeInterval(-1800), initialEnd: end)
    }

    /// The main night's in-bed window (for nap-overlap validation), nil when unknown.
    private var nightInterval: DateInterval? {
        guard let s = latest, s.inBedEnd > s.inBedStart else { return nil }
        return DateInterval(start: s.inBedStart, end: s.inBedEnd)
    }

    private func napTimeLabel(_ nap: StoredNap) -> String {
        String(localized: "\(nap.effectiveStart.formatted(date: .omitted, time: .shortened))–\(nap.effectiveEnd.formatted(date: .omitted, time: .shortened)) · \(String(nap.durationMin))m")
    }

    // MARK: Subjective rating (#70)

    @ViewBuilder
    private func feelRating() -> some View {
        if let latest {
            VStack(alignment: .leading, spacing: 4) {
                Text("How did you sleep?").font(.caption2).foregroundStyle(.secondary)
                // Each dot is a Button filling an equal share of the row at ≥44pt tall so the whole
                // cell is a valid tap target (was a 16pt circle at 22pt pitch); maxWidth:.infinity keeps
                // all 9 reachable without clipping on the narrowest device (SE), edge-to-edge (no dead
                // gaps). Selection carries a non-color ring + VoiceOver label/value/selected trait.
                HStack(spacing: 0) {
                    ForEach(1...9, id: \.self) { n in
                        let filled = n <= latest.feelScore
                        let isCurrent = n == latest.feelScore
                        Button {
                            setFeel(n, night: latest.night)
                        } label: {
                            Circle()
                                .fill(filled ? Color.indigo : Color.secondary.opacity(0.18))
                                .frame(width: 16, height: 16)
                                .overlay(Text("\(n)").font(.system(size: 9))
                                    .foregroundStyle(filled ? .white : .secondary))
                                .overlay(isCurrent
                                    ? Circle().stroke(Color.primary, lineWidth: 2).frame(width: 24, height: 24)
                                    : nil)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Sleep quality")
                        .accessibilityValue("\(n) of 9")
                        .accessibilityAddTraits(isCurrent ? .isSelected : [])
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    private func setFeel(_ score: Int, night: Date) {
        try? LocalStore(modelContext).setFeelScore(score, night: night)
    }

    /// Mean HR (bpm) / HRV (ms) / SpO₂ (%) over the night's in-bed window, from the bounded
    /// `recentVitalsByKind` read narrowed in memory. nil when the window is unknown (a legacy rollup
    /// with no clock times) or no samples fall inside it (e.g. a night older than the query
    /// window). SpO₂ is stored 0…1 and surfaced as a whole percent.
    private func overnightAverages(_ night: Night) -> (hr: Int?, hrv: Int?, spo2: Int?)? {
        guard let window = Self.overnightWindow(for: night, latest: latest) else { return nil }
        // Shared overnight-mean helper — the SAME computation the Vitals HRV/RR rows use, so the
        // two surfaces can't disagree (HRV "86 in Vitals vs 64 in Sleep" was a point-vs-mean clash).
        // The rows come grouped by kind from the off-main read, so `body` no longer walks them.
        let pointsByKind = recentVitalsByKind
        func mean(_ kind: MetricKind) -> Double? {
            OvernightAverages.mean(pointsByKind[kind.rawValue] ?? [], window: window)
        }
        let hr = mean(.heartRate).map { Int($0.rounded()) }
        let hrv = mean(.hrvSDNN).map { Int($0.rounded()) }
        let spo2 = mean(.spo2).map { Int(($0 * 100).rounded()) }   // SpO₂ stored 0…1, surfaced as %
        return (hr == nil && hrv == nil && spo2 == nil) ? nil : (hr, hrv, spo2)
    }

    /// The window the card's overnight averages read for the night it shows: `overnightWindow(_:row:)`
    /// with the stored row `latest` when the night shown IS the stored one, never for a live staging.
    /// The card's call line (decision 79d: one expression the view and a test both call).
    static func overnightWindow(for night: Night, latest: StoredSleepSummary?) -> DateInterval? {
        overnightWindow(night, row: night.stageSource == .stored ? latest : nil)
    }

    /// The window the overnight averages read: the night's in-bed window, from its SLEEP window's start
    /// (decision 77h: never a strap night's in-bed lead-in; `row` is the stored night shown, nil for a
    /// live staging). nil when the window is unknown.
    static func overnightWindow(_ night: Night, row: StoredSleepSummary?) -> DateInterval? {
        guard let start = night.inBedStart, let end = night.inBedEnd, end > start else { return nil }
        return DateInterval(start: row?.sleepWindowStart(from: start) ?? start, end: end)
    }

    /// "Overnight average" mini-stat row (omits any metric with no samples that night).
    @ViewBuilder
    private func overnightVitals(_ avg: (hr: Int?, hrv: Int?, spo2: Int?)) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Overnight average").font(.caption2).foregroundStyle(.secondary)
            HStack(spacing: 20) {
                if let hr = avg.hr { stat(String(localized: "HR"), "\(hr)", String(localized: "bpm")) }
                if let hrv = avg.hrv { stat(String(localized: "HRV"), "\(hrv)", String(localized: "ms")) }
                if let spo2 = avg.spo2 { stat(String(localized: "SpO₂"), "\(spo2)", "%") }
            }
        }
        .padding(.top, 2)
    }

    /// Compact labeled stat for the overnight-average row.
    private func stat(_ label: String, _ value: String, _ unit: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
                Text(unit).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    /// Proportional Deep/Light/REM/Awake bar, driven by the night's stage minutes.
    ///
    /// ⚠️ THE ASSERTED SHARE IS HATCHED, AND IT IS NOT SUBTRACTED. On an edited night part of a
    /// stage's minutes is the wearer's own account over ground the ring never recorded — on the
    /// committed `R2_2026-08-18` tester fixture the app stored 329 Light minutes of which only 88
    /// are measured, so 241 of that bar is her account (`SleepProvenanceTesterNightTests`
    /// `.testPerStageMinutesExcludeTheInventedBlock` / `.testTheAssertedLightIsTheHatchedShare`) —
    /// and the bar drew all 329 as solid Light, i.e. gave
    /// fabricated fill a stage name and the ring's authority. Clause 1 of the provenance rule says
    /// an assertion WINS FOR DISPLAY, so the minutes stay (removing them would contradict the
    /// headline, and the build-47 withholding was shipped and then deliberately reversed — see
    /// `SleepProvenanceBreakdown`). What changes is that the claim now looks like a claim.
    private func stageBar(_ night: Night,
                          _ m: (inBed: Int, awake: Int, light: Int, deep: Int, rem: Int, asleep: Int)) -> some View {
        let total = Double(m.deep + m.light + m.rem + m.awake)
        let asserted = assertedMinutes(night, m)
        // Only the stages this night actually has. A zero-minute stage drew a zero-width rectangle
        // but still cost a 1pt gap, so a night with no REM spent a gap on nothing.
        let drawn = Self.stages.filter { $0.minutes(m) > 0 }
        let gaps = CGFloat(max(drawn.count - 1, 0))     // matches `HStack(spacing: 1)` below
        return GeometryReader { geo in
            // Proportion the stages over the width LEFT AFTER the gaps. Proportioning over the FULL
            // width and then letting the HStack add 1pt between segments made the bar `geo.width + 3`
            // wide, so the capsule clipped 3pt off the trailing stage on every night.
            let usable = max(geo.size.width - gaps, 0)
            HStack(spacing: 1) {
                ForEach(drawn, id: \.name) { stage in
                    let mins = stage.minutes(m)
                    let claimed = asserted.map { stage.asserted($0) } ?? 0
                    let width = total > 0 ? usable * Double(mins) / total : 0
                    let claimedWidth = mins > 0 ? width * Double(claimed) / Double(mins) : 0
                    // Split only when there IS an asserted share. An unedited night renders the
                    // single solid rectangle it always did, with no Canvas in the tree.
                    if claimedWidth > 0 {
                        HStack(spacing: 0) {
                            Rectangle().fill(stage.color)
                                .frame(width: max(0, width - claimedWidth))
                            Rectangle().fill(stage.color.opacity(0.45))
                                .overlay(AssertedHatch())
                                .frame(width: claimedWidth)
                        }
                        .frame(width: width)
                    } else {
                        Rectangle().fill(stage.color).frame(width: width)
                    }
                }
            }
        }
        .frame(height: 12)
        .clipShape(Capsule())
    }

    /// Diagonal hatch marking the part of a stage block the WEARER asserted rather than the ring
    /// measured. Drawn rather than tinted because colour alone is not a distinction — the four stage
    /// colours are already carrying meaning, and a de-saturated teal next to a solid teal is exactly
    /// the comparison a colour-vision deficiency loses.
    private struct AssertedHatch: View {
        var body: some View {
            Canvas { ctx, size in
                var path = Path()
                var x = -size.height
                while x < size.width {
                    path.move(to: CGPoint(x: x, y: size.height))
                    path.addLine(to: CGPoint(x: x + size.height, y: 0))
                    x += 4
                }
                // The card's own background colour, so the stripes read against every stage colour
                // in both light and dark appearance without picking a literal.
                ctx.stroke(path, with: .color(Color(.secondarySystemGroupedBackground).opacity(0.85)),
                           lineWidth: 1.2)
            }
            .allowsHitTesting(false)
        }
    }

    /// Color key with per-stage minutes (omits stages with no time), plus — only on a night that has
    /// any — one line naming the minutes that are the wearer's own account rather than a recording.
    ///
    /// The numbers go in a CAPTION rather than inside each legend item on purpose: four legend items
    /// already fill the row on the narrowest device, and a suffix on two of them would clip exactly
    /// the words that carry the caveat. The legend item still marks itself — its dot is hatched the
    /// same way its share of the bar is — so the caption and the bar are visibly about one thing.
    @ViewBuilder
    private func stageLegend(_ night: Night,
                             _ m: (inBed: Int, awake: Int, light: Int, deep: Int, rem: Int, asleep: Int)) -> some View {
        let asserted = assertedMinutes(night, m)
        VStack(alignment: .leading, spacing: 4) {
            StageLegendFlow(items: Self.stages.compactMap { stage -> AnyView? in
                let mins = stage.minutes(m)
                guard mins > 0 else { return nil }
                let hatched = (asserted.map { stage.asserted($0) } ?? 0) > 0
                return AnyView(
                    HStack(spacing: 4) {
                        Circle().fill(stage.color).frame(width: 7, height: 7)
                            .overlay {
                                if hatched {
                                    Circle().fill(stage.color.opacity(0.45))
                                        .overlay(AssertedHatch())
                                        .clipShape(Circle())
                                        .mask(alignment: .trailing) {
                                            Rectangle().frame(width: 3.5)
                                        }
                                }
                            }
                        Text("\(stage.name) \(StageDuration.label(minutes: mins))")
                            .font(.caption2).foregroundStyle(.secondary)
                            .accessibilityLabel("\(stage.name), \(StageDuration.spoken(minutes: mins))")
                    })
            })
            if let asserted, let line = Self.assertedStagesLine(asserted) {
                Text(line).font(.caption2).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Reads, on a night with an asserted Light and Awake share:
    /// "Hatched: <n>m Light · <n>m Awake — your own account of time the ring recorded nothing
    /// across." The minutes are whatever `assertedMinutes` resolved for the night on screen; no
    /// example is quoted here, because a number in a comment is read as a measurement.
    ///
    /// Names the stages and their minutes rather than one lump total, because the defect is that a
    /// STAGE NAME was applied to fabricated fill; a bare "3h 56m asserted" would leave the reader to
    /// guess which of the four bars it came out of. nil when nothing is asserted.
    ///
    /// ⚠️ IT SAYS NOTHING ABOUT APPLE HEALTH, and that is deliberate — the same rule
    /// `editedNightNoticeText` follows via `mirrorsSleepToHealth`. Whether these minutes reach
    /// Health depends on a share permission this line has no access to, and telling someone whose
    /// sleep permission is off what Health holds would be exactly the unearned claim this whole
    /// change removes. The line states provenance only.
    private static func assertedStagesLine(_ a: (light: Int, deep: Int, rem: Int, awake: Int)) -> String? {
        let parts = [(String(localized: "Light"), a.light), (String(localized: "Deep"), a.deep), (String(localized: "REM"), a.rem), (String(localized: "Awake"), a.awake)]
            .filter { $0.1 > 0 }
            .map { "\(StageDuration.label(minutes: $0.1)) \($0.0)" }
        guard !parts.isEmpty else { return nil }
        return String(localized: "Hatched: \(parts.joined(separator: " · ")) — your own account of time the ring recorded nothing across. Still counted in the totals above, marked so it reads as yours rather than as a measurement.")
    }

    /// The actual-sleep clock window + sleep latency, shown as a caption under the stage legend.
    /// Falls back to the in-bed window when the onset/wake aren't recorded (a legacy stored night).
    /// This is the surface that distinguishes "in bed" from "asleep" at a glance.
    @ViewBuilder
    private func sleepWindowCaption(_ night: Night) -> some View {
        if let text = sleepWindowText(night) {
            HStack(spacing: 6) {
                Image(systemName: "bed.double.fill").font(.caption2).foregroundStyle(.indigo)
                Text(text).font(.caption2).foregroundStyle(.secondary)
            }
            .padding(.top, 2)
        }
    }

    /// "Asleep 12:24 AM–8:49 AM · 21m to fall asleep", or nil when the actual sleep window is
    /// unknown. Requires a real onset/wake (NOT a fallback to the in-bed window) — labeling the
    /// whole bedtime "Asleep" would re-assert the very over-count this change removes, so a legacy
    /// stored night (no onset recorded) simply omits the caption.
    ///
    /// On a STITCHED night the caption switches to "Asleep between X and Y · nothing was recorded
    /// across part of that N window" — `SleepWindowCaption` owns both renderings and the contiguity
    /// test they share with `inBedText` and `coverageHints`. An en-dash between two clock times
    /// asserts a continuous block, which on a night carrying a multi-hour hole printed an 11 h span
    /// beside a 4 h total (tester report, build 52).
    private func sleepWindowText(_ night: Night) -> String? {
        SleepWindowCaption.line(onset: night.onset,
                                wake: night.wake,
                                inBedStart: night.inBedStart,
                                measuredInBed: night.summary.inBed,
                                clock: Self.clock)
    }

    private static func clock(_ d: Date) -> String {
        d.formatted(date: .omitted, time: .shortened)
    }

    /// Time-in-bed duration plus its clock range when the night is contiguous. A stitched night can
    /// contain archive gaps, so its wall-clock span may be much wider than the summed in-bed duration;
    /// omit the range in that case rather than presenting two values that cannot reconcile.
    private func inBedText(_ night: Night) -> String {
        let minutes = night.summary.minutes.inBed
        var text = String(localized: "\(String(minutes / 60))h \(String(minutes % 60))m in bed")
        if let start = night.inBedStart, let end = night.inBedEnd, end > start,
           night.summary.inBed > 0,
           SleepWindowCaption.isContiguous(span: end.timeIntervalSince(start),
                                           measuredInBed: night.summary.inBed) {
            text += " · \(Self.clock(start))–\(Self.clock(end))"
        }
        return text
    }

    /// Footer parts: efficiency + the estimate caveat. The time-in-bed DURATION sits under the
    /// headline and the ASLEEP clock window in `sleepWindowCaption`; the old wall-clock in-bed range
    /// is dropped here because it disagreed with the (gap-excluded) in-bed duration on stitched
    /// multi-fragment nights — efficiency, in-bed, asleep and awake now all reconcile to one basis.
    private func footer(_ night: Night) -> [String] {
        [String(localized: "\(String(Int((night.summary.efficiency * 100).rounded())))% efficiency"), String(localized: "est.")]
    }

    /// No-sleep state, scoped to SLEEP only. It deliberately does NOT claim HRV / Resting HR /
    /// Respiratory Rate are unavailable: those are decoded independently and can already be present
    /// (e.g. a daytime HR measurement gives a Resting HR) while no stageable sleep block exists, so
    /// asserting otherwise here would contradict the populated vitals rows above. (Review #2, #58.)
    private var emptyState: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "moon.zzz").font(.subheadline).foregroundStyle(.indigo)
            VStack(alignment: .leading, spacing: 2) {
                Text("Your sleep appears here after an overnight sync")
                    .font(.subheadline.weight(.medium))
                Text("Wear your device to bed and connect in the morning. Once it syncs, last night's sleep stays here all day.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Stage table

    private struct Stage {
        let name: String
        let color: Color
        let minutes: (_ m: (inBed: Int, awake: Int, light: Int, deep: Int, rem: Int, asleep: Int)) -> Int
        /// This stage's share of the asserted minutes — the same selector as `minutes`, over the
        /// provenance split, so the bar cannot hatch one stage's share onto another's block.
        let asserted: (_ a: (light: Int, deep: Int, rem: Int, awake: Int)) -> Int
    }
    /// Display order + colors (match the prior sync-card stage bar): Deep, Light, REM, Awake.
    private static let stages: [Stage] = [
        Stage(name: "Deep", color: .indigo, minutes: { $0.deep }, asserted: { $0.deep }),
        Stage(name: "Light", color: .teal, minutes: { $0.light }, asserted: { $0.light }),
        Stage(name: "REM", color: .purple, minutes: { $0.rem }, asserted: { $0.rem }),
        Stage(name: "Awake", color: .orange, minutes: { $0.awake }, asserted: { $0.awake }),
    ]

    // MARK: Night label

    private static let nightDate: DateFormatter = {
        OnScreenFormat.dateFormatter(template: "MMMd")   // en_US: "MMM d" (#397)
    }()
    /// "last night" when the sleep ended today, "yesterday" when it ended yesterday, else the date —
    /// so a days-old persisted night isn't mistaken for this morning's. Falls back to the date when
    /// the wake time is unknown (a legacy rollup with only a start-of-day key), since the relative
    /// term can't be computed reliably from the start-of-day alone. (Review #3.)
    private static func nightLabel(_ when: Date, wakeKnown: Bool) -> String {
        guard wakeKnown else { return nightDate.string(from: when) }
        let cal = Calendar.current
        let days = cal.dateComponents([.day], from: cal.startOfDay(for: when),
                                      to: cal.startOfDay(for: Date())).day ?? 0
        switch days {
        case ..<0: return nightDate.string(from: when)   // future (shouldn't happen) — show date
        case 0: return String(localized: "last night")
        case 1: return String(localized: "yesterday")
        default: return nightDate.string(from: when)
        }
    }
}
