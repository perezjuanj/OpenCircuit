import SwiftUI
import SwiftData
import OpenCircuitKit

/// Vitals Status panel (#72). Compares the latest day's resting HR, overnight SpO₂, overnight HRV
/// and skin temperature to the user's PERSONAL 7–30 day baseline and shows a normal / watch /
/// anomaly status with the contributing signals — including the HR+temp suspected-fever flag.
///
/// Everything is derived from already-decoded data and judged against the user's OWN history (no
/// hardcoded "healthy" ranges, no fabricated values). It's an on-device estimate, labeled as such,
/// and carries the medical disclaimer. Empty until enough nights/days of history accrue.
struct VitalsStatusCardView: View {
    /// Where the card's report comes from: its own loader (every caller but Today), or a report Today's
    /// one `VitalsStatusLoader` already computed (decision 95a: the card is display-only there, so the
    /// verdict exists wherever the row is, built or not).
    private let suppliedReport: VitalsBaseline.Report??
    @State private var ownReport: VitalsBaseline.Report?
    private var report: VitalsBaseline.Report? { suppliedReport ?? ownReport }

    /// User's temperature-unit preference (#83), so the skin-temp delta matches the rest of the app.
    @AppStorage("units.temperature") private var tempUnitRaw = TemperatureUnit.localeDefault.rawValue

    /// Reports every recomputed report, so the Today synthesis line (#216) names possible fever signs
    /// only when this card does. nil while there isn't enough baseline history.
    var onReport: ((VitalsBaseline.Report?) -> Void)?

    /// The card loads and computes its own report.
    init(onReport: ((VitalsBaseline.Report?) -> Void)? = nil) {
        self.onReport = onReport
        suppliedReport = nil
    }

    /// Display only: `report` was computed by a `VitalsStatusLoader` the caller owns. Runs no read.
    init(report: VitalsBaseline.Report?) {
        onReport = nil
        suppliedReport = .some(report)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "waveform.path.ecg").foregroundStyle(statusColor)
                Text("VITALS STATUS").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                if let report { statusBadge(report.status) }
            }

            if let report {
                if report.feverSuspected {
                    signalRow(icon: "thermometer.medium", color: .red, title: String(localized: "Possible fever signs"),
                              detail: String(localized: "Skin temperature and heart rate are both elevated above baseline."))
                }
                ForEach(Array(report.signals.enumerated()), id: \.offset) { _, signal in
                    signalRow(icon: icon(for: signal), color: color(for: signal.severity),
                              title: title(for: signal), detail: detail(for: signal))
                }
                if report.status == .normal && !report.feverSuspected {
                    Text("All tracked vitals are within your personal baseline.")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Text("Compared to your personal 7–30 day baseline. On-device estimate — not a medical device.")
                    .font(.caption2).foregroundStyle(.tertiary)
            } else {
                Text("Building your baseline")
                    .font(.subheadline.weight(.medium))
                // Decision 29: after a switch the new device learns its own baseline, like a new user.
                // One whole sentence per device (#397, decision 101a).
                Text(LocalStore.ownershipLog().currentFamily == .zeppOS
                     ? String(localized: "Wear the strap overnight for about a week so OpenCircuit can learn your personal resting HR, SpO₂, HRV and skin-temperature ranges, then flag unusual days.")
                     : String(localized: "Wear the ring overnight for about a week so OpenCircuit can learn your personal resting HR, SpO₂, HRV and skin-temperature ranges, then flag unusual days."))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .ocCardSurface()
        .background {
            if suppliedReport == nil {
                VitalsStatusLoader { result in
                    ownReport = result.report
                    onReport?(result.report)
                }
            }
        }
    }

    // MARK: Report

    /// Decision 29: the rows the current device measured in its own time, and its own nights. The rows
    /// unchanged with an empty log.
    static func currentDeviceRows<Row: DeviceTimedRow>(samples: [[Row]], nights: [StoredSleepSummary],
                                                       log: DeviceOwnershipLog) -> (samples: [[Row]], nights: [StoredSleepSummary]) {
        (ownSamples(samples, log: log), ownNights(nights, log: log))
    }

    /// The samples half of `currentDeviceRows`, for the detached task (decision 75a).
    nonisolated static func ownSamples<Row: DeviceTimedRow>(_ samples: [[Row]], log: DeviceOwnershipLog) -> [[Row]] {
        guard !log.isEmpty else { return samples }
        let device = log.currentFamily
        return samples.map { rows in
            rows.filter { log.isOwn(recordedBy: SyncDeviceID(rawValue: $0.deviceID), at: $0.start, by: device) }
        }
    }

    /// The nights `computeReport` reads: the current device's own (`ownNights`), each as `reportNight`.
    /// The card's call line (decision 79d: one expression the view and a test both call).
    static func reportNights(_ rows: [StoredSleepSummary], log: DeviceOwnershipLog)
        -> [(night: Date, skinTempC: Double, inBedStart: Date, inBedEnd: Date)] {
        ownNights(rows, log: log).map { reportNight($0, log: log) }
    }

    /// One stored night as `computeReport` reads it. Decision 77h: its sleep window, so a strap night's
    /// in-bed lead-in is never averaged as overnight HRV. Decision 79a/79b: the RECORDED window, without
    /// the recorded night's lead-in (an edited strap night included), and only a strap night has one.
    static func reportNight(_ row: StoredSleepSummary, log: DeviceOwnershipLog) -> (night: Date, skinTempC: Double, inBedStart: Date, inBedEnd: Date) {
        (night: row.night, skinTempC: row.skinTempC, inBedStart: row.recordedSleepWindowStart(log: log), inBedEnd: row.inBedEnd)
    }

    /// `reportNight(_:log:)` with the store's ownership log.
    static func reportNight(_ row: StoredSleepSummary) -> (night: Date, skinTempC: Double, inBedStart: Date, inBedEnd: Date) {
        reportNight(row, log: LocalStore.ownershipLog())
    }

    /// The nights half of `currentDeviceRows`.
    static func ownNights(_ nights: [StoredSleepSummary], log: DeviceOwnershipLog) -> [StoredSleepSummary] {
        guard !log.isEmpty else { return nights }
        let device = log.currentFamily
        return nights.filter { log.owner(ofNightFrom: $0.inBedStart, to: $0.inBedEnd) == device }
    }

    /// The Vitals Status report for the latest day, or nil until at least one vital has enough
    /// baseline history. Pure logic lives in OpenCircuitKit.VitalsBaseline; this assembles its inputs.
    ///
    /// `nonisolated static` + Sendable-snapshot parameters (no `@Query`/`@State`/`self` access) so the
    /// whole 32-day analysis runs on `Task.detached`, OFF the main actor — that's the reader-side half
    /// of the 0x8BADF00D fix. The numbers are byte-identical to the previous main-actor version: the
    /// callers below pass the exact same rows, just pre-snapshotted to value tuples on the main actor.
    nonisolated static func computeReport(
        hr: [HRSample],
        restingReported: [HRSample] = [],
        spo2: [(start: Date, value: Double)],
        hrv: [(start: Date, value: Double)],
        nights: [(night: Date, skinTempC: Double, inBedStart: Date, inBedEnd: Date)],
        fallbackRestingHR: [(day: Date, value: Double)]?,
        fallbackSpO2: [(day: Date, value: Double)]?,
        fallbackHRV: [(day: Date, value: Double)]?,
        fallbackSkinTempOffsetC: Double?
    ) -> VitalsBaseline.Report? {
        computeDatedReport(hr: hr, restingReported: restingReported, spo2: spo2, hrv: hrv, nights: nights,
                           fallbackRestingHR: fallbackRestingHR, fallbackSpO2: fallbackSpO2,
                           fallbackHRV: fallbackHRV, fallbackSkinTempOffsetC: fallbackSkinTempOffsetC)?.report
    }

    /// A report with the nights its values come from (decision 98).
    struct DatedReport: Equatable, Sendable {
        let report: VitalsBaseline.Report
        /// Nil when no judged value has a known day (a fallback skin-temperature offset without its night).
        let nights: VitalsVerdictNights?
    }

    /// `computeReport` plus the day each judged value comes from: a vital's latest day (local or Apple
    /// Health, whichever was judged) and the skin-temperature offset's night. The report is the same.
    /// Days are read in `Calendar.current`, the calendar the series are keyed in.
    nonisolated static func computeDatedReport(
        hr: [HRSample],
        restingReported: [HRSample] = [],
        spo2: [(start: Date, value: Double)],
        hrv: [(start: Date, value: Double)],
        nights: [(night: Date, skinTempC: Double, inBedStart: Date, inBedEnd: Date)],
        fallbackRestingHR: [(day: Date, value: Double)]?,
        fallbackSpO2: [(day: Date, value: Double)]?,
        fallbackHRV: [(day: Date, value: Double)]?,
        fallbackSkinTempOffsetC: Double?,
        fallbackSkinTempNight: Date? = nil
    ) -> DatedReport? {
        let config = VitalsBaseline.Config()
        var inputs: [VitalsBaseline.VitalInput] = []
        var days: [Date] = []
        if let i = vitalInput(.restingHR, localDays: restingHRDaily(hr, reported: restingReported),
                              fallback: fallbackRestingHR,
                              config: config) { inputs.append(i.input); days.append(i.day) }
        if let i = vitalInput(.overnightSpO2, localDays: dailyMeans(spo2, scale: 100),
                              fallback: fallbackSpO2,
                              config: config) { inputs.append(i.input); days.append(i.day) }
        // MUST stay night-scoped (#185). Since #185 the ring also emits HRV from QUIET daytime
        // `0x12` activity epochs, so `dailyMeans` — a whole-calendar-day mean — would hand a vital
        // literally named `.overnightHRV` (concern `.low`, the falling-HRV illness/stress flag) a
        // day/night blend whose value depends on how still the user sat that day, not on their
        // physiology. Before #185 HRV existed essentially only overnight, so the calendar-day mean
        // WAS the overnight mean and this was benign. `nightlyMeans` mirrors the night-scoping the
        // Apple-Health fallback branch already applies (`HealthKitHistoryInspector.nightlyMeans`),
        // so the local and fallback series stay the same quantity rather than silently diverging.
        if let i = vitalInput(.overnightHRV, localDays: nightlyMeans(hrv, nights: nights, scale: 1),
                              fallback: fallbackHRV,
                              config: config) { inputs.append(i.input); days.append(i.day) }
        let local = skinTempOffset(nights)
        let offset = local?.offsetC ?? fallbackSkinTempOffsetC
        if let local { days.append(local.night) } else if offset != nil, let night = fallbackSkinTempNight { days.append(night) }
        guard !inputs.isEmpty || offset != nil else { return nil }
        return DatedReport(report: VitalsBaseline.report(inputs, skinTempOffsetC: offset, config: config),
                           nights: VitalsVerdictNights(days: days, calendar: .current))
    }

    /// Build a VitalInput from local history first, falling back to Apple Health history when the
    /// local store has not yet accumulated enough baseline days. `day` is the day of the value judged.
    nonisolated private static func vitalInput(_ vital: VitalsBaseline.Vital,
                                               localDays: [(day: Date, value: Double)],
                                               fallback: [(day: Date, value: Double)]?,
                                               config: VitalsBaseline.Config) -> (input: VitalsBaseline.VitalInput, day: Date)? {
        let local = localDays.sorted { $0.day < $1.day }
        if let input = vitalInput(vital, series: local.map(\.value), config: config), let day = local.last?.day {
            return (input, day)
        }
        let fallbackDays = fallback?.sorted { $0.day < $1.day } ?? []
        guard let input = vitalInput(vital, series: fallbackDays.map(\.value), config: config),
              let day = fallbackDays.last?.day else { return nil }
        return (input, day)
    }

    /// Build a VitalInput from a chronological (oldest→newest) series, requiring enough prior days.
    nonisolated private static func vitalInput(_ vital: VitalsBaseline.Vital,
                                               series: [Double],
                                               config: VitalsBaseline.Config) -> VitalsBaseline.VitalInput? {
        guard let today = series.last else { return nil }
        let prior = Array(series.dropLast())
        guard prior.count >= config.minBaselineDays else { return nil }
        return VitalsBaseline.VitalInput(vital: vital, today: today, prior: prior)
    }

    /// Resting HR per day = the day's sleep/low-activity HR estimate (RestingHR analytics). A day
    /// below `RestingHR.dayCoverage` has no value (#298), so a few awake readings synced so far today
    /// are never judged as today's resting HR; the latest day WITH a value is judged instead, as when
    /// today has no readings at all.
    /// Decision 92: a day the device reported its own resting HR for (`reported`) takes that value.
    nonisolated static func restingHRDaily(_ hr: [HRSample],
                                           reported: [HRSample] = []) -> [(day: Date, value: Double)] {
        RestingHR.dailyValues(hr: hr, daytimeCoverage: RestingHR.dayCoverage, reported: reported)
            .map { (day: $0.day, value: $0.bpm) }
    }

    /// Per-calendar-day mean of a sample kind (SpO₂ fraction → percent via `scale`).
    nonisolated private static func dailyMeans(_ samples: [(start: Date, value: Double)],
                                               scale: Double) -> [(day: Date, value: Double)] {
        let byDay = Dictionary(grouping: samples) { Calendar.current.startOfDay(for: $0.start) }
        return byDay.map { (day, rows) in
            (day: day, value: rows.reduce(0.0) { $0 + $1.value * scale } / Double(rows.count))
        }
    }

    /// Per-NIGHT mean of a sample kind, intersected with that night's recorded in-bed window and
    /// keyed by the night's start-of-day so it drops straight into `VitalsBaseline`'s day series.
    /// A night with no stored window, or no samples inside it, contributes nothing — absence of
    /// coverage must not become a fabricated data point. See the `.overnightHRV` call site for why
    /// this exists rather than `dailyMeans` (#185).
    nonisolated private static func nightlyMeans(
        _ samples: [(start: Date, value: Double)],
        nights: [(night: Date, skinTempC: Double, inBedStart: Date, inBedEnd: Date)],
        scale: Double
    ) -> [(day: Date, value: Double)] {
        nights.compactMap { n in
            guard n.inBedEnd > n.inBedStart else { return nil }
            let inWindow = samples.filter { $0.start >= n.inBedStart && $0.start <= n.inBedEnd }
            guard !inWindow.isEmpty else { return nil }
            return (day: Calendar.current.startOfDay(for: n.night),
                    value: inWindow.reduce(0.0) { $0 + $1.value * scale } / Double(inWindow.count))
        }
    }

    /// Latest night's signed skin-temp offset from the rolling baseline (#69), with that night's day, or nil.
    nonisolated private static func skinTempOffset(
        _ nights: [(night: Date, skinTempC: Double, inBedStart: Date, inBedEnd: Date)]
    ) -> (offsetC: Double, night: Date)? {
        let valid = nights.filter { $0.skinTempC > 0 }
        guard let latest = valid.max(by: { $0.night < $1.night }) else { return nil }
        let cal = Calendar.current
        let tonightDay = cal.startOfDay(for: latest.night)
        let prior = valid
            .filter { cal.startOfDay(for: $0.night) != tonightDay }
            .map { SkinTempBaseline.NightlyTemp(night: $0.night, celsius: $0.skinTempC) }
        guard let baseline = SkinTempBaseline.baseline(priorNights: prior) else { return nil }
        return (latest.skinTempC - baseline, tonightDay)
    }

    // MARK: Presentation

    private var statusColor: Color {
        guard let status = report?.status else { return .green }
        switch status {
        case .anomaly: return .red
        case .watch: return .orange
        case .normal: return .green
        }
    }

    @ViewBuilder private func statusBadge(_ status: VitalsBaseline.Status) -> some View {
        let (label, color): (String, Color) = {
            switch status {
            case .normal: return (String(localized: "Normal"), .green)
            case .watch: return (String(localized: "Watch"), .orange)
            case .anomaly: return (String(localized: "Anomaly"), .red)
            }
        }()
        Text(label.uppercased())
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 8).padding(.vertical, 3)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundStyle(color)
    }

    private func signalRow(icon: String, color: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.subheadline.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func color(for severity: VitalsBaseline.Severity) -> Color {
        severity == .significant ? .red : .orange
    }

    private func icon(for signal: VitalsBaseline.Signal) -> String {
        if signal.isTemperature { return "thermometer.medium" }
        switch signal.vital {
        case .restingHR: return "heart.fill"
        case .overnightSpO2: return "lungs.fill"
        case .overnightHRV: return "waveform.path.ecg"
        case .none: return "exclamationmark.circle"
        }
    }

    private func title(for signal: VitalsBaseline.Signal) -> String {
        // Whole titles per severity and direction, so a translation can agree the adjective with the
        // noun and place it (#397, decision 101a).
        let rise = signal.direction == .rise
        let major = signal.severity == .significant
        if signal.isTemperature {
            switch (major, rise) {
            case (true, true):   return String(localized: "Significant skin-temperature change (rise)")
            case (true, false):  return String(localized: "Significant skin-temperature change (drop)")
            case (false, true):  return String(localized: "Minor skin-temperature change (rise)")
            case (false, false): return String(localized: "Minor skin-temperature change (drop)")
            }
        }
        switch (signal.vital, major, rise) {
        case (.restingHR, true, true):       return String(localized: "Significant resting heart rate (elevated)")
        case (.restingHR, true, false):      return String(localized: "Significant resting heart rate (low)")
        case (.restingHR, false, true):      return String(localized: "Minor resting heart rate (elevated)")
        case (.restingHR, false, false):     return String(localized: "Minor resting heart rate (low)")
        case (.overnightSpO2, true, true):   return String(localized: "Significant overnight SpO₂ (elevated)")
        case (.overnightSpO2, true, false):  return String(localized: "Significant overnight SpO₂ (low)")
        case (.overnightSpO2, false, true):  return String(localized: "Minor overnight SpO₂ (elevated)")
        case (.overnightSpO2, false, false): return String(localized: "Minor overnight SpO₂ (low)")
        case (.overnightHRV, true, true):    return String(localized: "Significant overnight HRV (elevated)")
        case (.overnightHRV, true, false):   return String(localized: "Significant overnight HRV (low)")
        case (.overnightHRV, false, true):   return String(localized: "Minor overnight HRV (elevated)")
        case (.overnightHRV, false, false):  return String(localized: "Minor overnight HRV (low)")
        case (.none, true, _):               return String(localized: "Significant deviation")
        case (.none, false, _):              return String(localized: "Minor deviation")
        }
    }

    private func detail(for signal: VitalsBaseline.Signal) -> String {
        if signal.isTemperature {
            // Skin-temp delta in the user's chosen unit (a delta scales by 9/5 with no +32 offset).
            let unit = TemperatureUnit(rawValue: tempUnitRaw) ?? .celsius
            return String(localized: "\(UnitsFormatter.temperatureDelta(signal.delta, unit: unit)) vs your baseline.")
        }
        guard let base = signal.baselineMean else { return String(localized: "Outside your usual range.") }
        switch signal.vital {
        case .restingHR: return OnScreenFormat.string(format: String(localized: "%+.0f bpm vs your ~%.0f bpm baseline."), signal.delta, base)
        case .overnightSpO2: return OnScreenFormat.string(format: String(localized: "%+.0f%% vs your ~%.0f%% baseline."), signal.delta, base)
        case .overnightHRV: return OnScreenFormat.string(format: String(localized: "%+.0f ms vs your ~%.0f ms baseline."), signal.delta, base)
        case .none: return String(localized: "Outside your usual range.")
        }
    }
}

/// The Vitals Status computation (#72), with no view of its own: the history read, the Apple Health
/// fallback and the off-main analysis. `VitalsStatusCardView` embeds one; Today mounts exactly one
/// outside its lazy list (decision 95a), so Recovery's verdict never depends on the card's row.
struct VitalsStatusLoader: View {
    /// ~32 days of readings — enough to fill the 30-day baseline window plus today. Read off the main
    /// thread (`DashboardReads.vitalsHistory`, decision 75a): as three `@Query`s they re-fetched about
    /// 36 k rows on the main thread on every store save. nil until the first read lands.
    @State private var historyLoader = DashboardReadLoader<DashboardReads.VitalsHistory>("vitals")
    private var history: DashboardReads.VitalsHistory? { historyLoader.value }
    /// The start of the 32-day window, fixed when the view is built (as the `@Query` predicate was).
    private let since: Date
    @Environment(\.modelContext) private var modelContext
    @Environment(\.storeRefreshSignal) private var injectedRefresh
    private var refresh: StoreRefreshSignal { injectedRefresh ?? .shared }
    /// Trailing nights for the canonical skin-temp baseline/offset (#69).
    @Query private var sleepNights: [StoredSleepSummary]
    /// The Apple Health fallback read and the start hook (tests inject both).
    @Environment(\.vitalsStatusLoader) private var dependencies
    @State private var healthBaselineReport: HealthKitVitalsBaselineReader.Report?

    /// The Apple Health fallback has been tried (loaded or failed).
    @State private var healthBaselineTried = false

    /// The assembled report, held as STATE and recomputed off the render path in `.task(id:)` below.
    /// It was a computed `var` read TWICE per `body` pass, so the full 32-day baseline analysis (incl.
    /// the resting-HR derivation) ran ~2× on every SwiftUI invalidation — and, fatally, SYNCHRONOUSLY
    /// inside the background scene-update layout when a workout's `stop()` batch-ingest invalidated the
    /// @Query. That blew the 10 s scene-update watchdog (0x8BADF00D). As @State it renders instantly and
    /// the analysis runs once per data change, OFF the main actor (snapshot → `Task.detached`, below).
    @State private var report: VitalsBaseline.Report?

    /// Identity for the recompute `.task`: changes only when an input that affects the report changes,
    /// so the analysis re-runs on new data (not on every unrelated re-render).
    private var reportInputsKey: String {
        "\(history == nil ? "-" : "")\(history?.heartRate.count ?? 0)|\(history?.spo2.count ?? 0)|\(history?.hrv.count ?? 0)|\(sleepNights.first?.night.timeIntervalSince1970 ?? 0)|\(healthBaselineReport == nil ? 0 : 1)\(healthBaselineTried ? 1 : 0)"
    }

    private static let historyDays = 32

    /// One computed report. `isComplete` once the Apple Health fallback has been tried too (loaded or
    /// failed), so a caller can wait for the report that won't change for lack of that fallback.
    struct Result: Equatable {
        var report: VitalsBaseline.Report?
        var isComplete: Bool
        /// The nights the report's values come from (decision 98); nil with no report.
        var nights: VitalsVerdictNights? = nil
    }

    /// Every recomputed report. nil while there isn't enough baseline history.
    let onResult: (Result) -> Void

    init(onResult: @escaping (Result) -> Void) {
        self.onResult = onResult
        since = Calendar.current.startOfDay(for: Date())
            .addingTimeInterval(-Double(Self.historyDays) * 86_400)
        var nights = FetchDescriptor<StoredSleepSummary>(sortBy: [SortDescriptor(\.night, order: .reverse)])
        nights.fetchLimit = 40
        _sleepNights = Query(nights)
    }

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .allowsHitTesting(false)
            .onAppear { dependencies.onStart?() }
        .task {
            guard healthBaselineReport == nil else { return }
            // Decision 29: the Apple Health fallback keeps to the current device once a switch is on record.
            let log = LocalStore.ownershipLog()
            let fallback = try? await dependencies.healthFallback(log.isEmpty ? nil : log.currentFamily, Self.historyDays)
            // A read cut short by leaving the screen hasn't been tried: it runs again when the loader reappears.
            guard !Task.isCancelled else { return }
            healthBaselineReport = fallback
            healthBaselineTried = true
        }
        // Recompute the report OFF THE MAIN ACTOR whenever an input changes (0x8BADF00D fix). d338484
        // moved this to `.task`, but a View's `.task` still runs on the MAIN actor — so a workout
        // `stop()` ingest that invalidated the @Query still ran the full 32-day baseline analysis (the
        // heaviest card: resting-HR derivation + per-vital stats + skin-temp baseline) on the main
        // thread during the background scene-update snapshot, and the watchdog crash recurred. Snapshot
        // the SwiftData rows + the Health fallback to Sendable value types HERE (main actor), then run
        // the pure OpenCircuitKit math on `Task.detached` and publish the result back.
        //
        // Decision 75a/75b: the rows themselves are read off the main thread too, again whenever the
        // store-change signal moves (throttled while a sync runs), and the ownership filter and the
        // maps run on the detached task with the math.
        .task(id: DashboardReadKey(version: refresh.version, bound: since)) {
            let since = since
            historyLoader.request(DashboardReadKey(version: refresh.version, bound: since),
                                  container: modelContext.container) {
                await DashboardReads.vitalsHistory(container: $0, since: since)
            }
        }
        .task(id: reportInputsKey) {
            guard let history else { return }
            // Whether THIS analysis has the fallback, fixed before it runs: the live flag may change while
            // the detached work is in flight, and that change starts a newer analysis anyway.
            let complete = healthBaselineTried
            // Decision 29: "today" is the current device's, so its readings and nights are the only
            // baseline (a new device shows "Building your baseline"). Every row with an empty log.
            let log = LocalStore.ownershipLog()
            let nights = VitalsStatusCardView.reportNights(sleepNights, log: log)
            let fbRestingHR = healthBaselineReport?.restingHR.map { (day: $0.day, value: $0.value) }
            let fbSpO2 = healthBaselineReport?.overnightSpO2.map { (day: $0.day, value: $0.value) }
            let fbHRV = healthBaselineReport?.overnightHRV.map { (day: $0.day, value: $0.value) }
            let fbSkinTempOffsetC = healthBaselineReport?.skinTempOffsetC
            let fbSkinTempNight = healthBaselineReport?.skinTempNight
            let beforeAnalysis = dependencies.beforeAnalysis
            let computed = await Task.detached {
                if let beforeAnalysis { await beforeAnalysis(complete) }
                let own = VitalsStatusCardView.ownSamples([history.heartRate, history.spo2, history.hrv,
                                           history.restingHeartRate], log: log)
                let hr = own[0].map { HRSample(bpm: Int($0.value), start: $0.start, end: $0.end) }
                let reported = own[3].map { HRSample(bpm: Int($0.value), start: $0.start, end: $0.end) }
                let spo2 = own[1].map { (start: $0.start, value: $0.value) }
                let hrv = own[2].map { (start: $0.start, value: $0.value) }
                return VitalsStatusCardView.computeDatedReport(hr: hr, restingReported: reported, spo2: spo2, hrv: hrv,
                                          nights: nights, fallbackRestingHR: fbRestingHR, fallbackSpO2: fbSpO2,
                                          fallbackHRV: fbHRV, fallbackSkinTempOffsetC: fbSkinTempOffsetC,
                                          fallbackSkinTempNight: fbSkinTempNight)
            }.value
            // Superseded (an input changed, so a newer analysis is running) or the loader left the screen:
            // the detached work isn't cancelled with this task, so drop its result rather than publish it.
            guard !Task.isCancelled else { return }
            report = computed?.report
            onResult(Result(report: computed?.report, isComplete: complete, nights: computed?.nights))
        }
    }
}

/// `VitalsStatusLoader`'s two outside dependencies, injectable through the environment (#396 review round 2).
/// The app uses the defaults: Apple Health for the fallback, and no start hook.
struct VitalsStatusLoaderDependencies {
    /// Reads the Apple Health fallback for the current device (nil: no switch on record), over `lookbackDays`.
    var healthFallback: @Sendable (_ device: DeviceOwnershipLog.Family?, _ lookbackDays: Int) async throws
        -> HealthKitVitalsBaselineReader.Report = { device, lookbackDays in
            try await HealthKitVitalsBaselineReader(device: device).loadReport(lookbackDays: lookbackDays)
        }
    /// Called each time a loader appears and starts its reads, so a test can count the copies running.
    var onStart: (@MainActor () -> Void)?
    /// Awaited at the start of each off-main analysis, with whether it has the fallback, so a test can hold
    /// one in flight while the fallback lands. Nil in the app.
    var beforeAnalysis: (@Sendable (_ hasFallback: Bool) async -> Void)?
}

private struct VitalsStatusLoaderKey: EnvironmentKey {
    static let defaultValue = VitalsStatusLoaderDependencies()
}

extension EnvironmentValues {
    var vitalsStatusLoader: VitalsStatusLoaderDependencies {
        get { self[VitalsStatusLoaderKey.self] }
        set { self[VitalsStatusLoaderKey.self] = newValue }
    }
}
