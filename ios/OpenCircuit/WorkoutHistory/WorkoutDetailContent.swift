// WorkoutDetailContent.swift: what the workout history screens show, as pure functions (#293).
//
// The rule every function here keeps: a value the workout doesn't have is LEFT OUT, never shown as
// 0 or "--". A workout saved without heart rate has no heart-rate rows, no zones and no training
// load; one without a route has no distance, pace or map.
//
// No physiology of its own: zones are `HRZoneClassifier.timeInZonesHeld` over the user's
// `HeartRateZones` as set now (decision 83f: history re-derives from the stored readings), and the
// load is `TrainingLoad.workoutLoad(hrSamples:zones:sessionEnd:)`, exactly what the weekly load line
// scores the same workout with.

import CoreLocation
import Foundation
import HealthKit
import OpenCircuitKit

/// A pause or resume event on a saved workout (`HKWorkoutEvent`, reduced to what the arithmetic needs).
enum WorkoutPauseMarker: Equatable {
    case pause(Date)
    case resume(Date)

    var date: Date {
        switch self {
        case .pause(let d), .resume(let d): return d
        }
    }
}

enum WorkoutDetailContent {

    // MARK: Pauses

    /// The paused stretches: each pause up to the next resume. A pause never resumed lasts to the
    /// workout's end; a resume without a pause before it is ignored.
    static func pauses(_ markers: [WorkoutPauseMarker], end: Date) -> [DateInterval] {
        var result: [DateInterval] = []
        var openPause: Date?
        for marker in markers.sorted(by: { $0.date < $1.date }) {
            switch marker {
            case .pause(let d):
                if openPause == nil { openPause = d }
            case .resume(let d):
                if let start = openPause, d > start { result.append(DateInterval(start: start, end: d)) }
                openPause = nil
            }
        }
        if let start = openPause, end > start { result.append(DateInterval(start: start, end: end)) }
        return result
    }

    // MARK: Heart rate

    enum HeartRateSource: Equatable {
        /// Saved with the workout in Apple Health.
        case health
        /// None in Apple Health; OpenCircuit's own stored readings for the workout's window.
        case appHistory
        case none
    }

    /// Apple Health's heart rate for the workout when it has any; otherwise the app's stored readings
    /// inside the workout's window (asked for only then). Readings outside the window are dropped.
    static func heartRate(health: [HRSample], window: DateInterval,
                          appHistory: () -> [HRSample]) -> (samples: [HRSample], source: HeartRateSource) {
        let inWindow: (HRSample) -> Bool = { $0.start >= window.start && $0.start <= window.end && $0.bpm > 0 }
        let fromHealth = health.filter(inWindow)
        if !fromHealth.isEmpty { return (fromHealth.sorted { $0.start < $1.start }, .health) }
        let fromApp = appHistory().filter(inWindow)
        if !fromApp.isEmpty { return (fromApp.sorted { $0.start < $1.start }, .appHistory) }
        return ([], .none)
    }

    /// Time in each zone, or nil when no reading reached a zone (nothing to draw).
    static func zones(_ hr: [HRSample], zones userZones: HeartRateZones, end: Date) -> WorkoutZoneBreakdown? {
        guard !hr.isEmpty else { return nil }
        let zones = HRZoneClassifier.timeInZonesHeld(hrSamples: hr, zones: userZones, sessionEnd: end)
        return zones.totalZoneSeconds > 0 ? zones : nil
    }

    /// The same over the default zones for `age` (Automatic max HR, % of max).
    static func zones(_ hr: [HRSample], age: Int, end: Date) -> WorkoutZoneBreakdown? {
        zones(hr, zones: HeartRateZones(percentOfMax: TrainingLoad.zoneMaxHR(age: age)), end: end)
    }

    // MARK: Heart rate recovery (#337)

    /// HRR1/HRR2 for a strap workout that had a recovery window, or nil (the row is then left out:
    /// a ring workout, or one recorded before #337). The recovery readings are OpenCircuit's own
    /// stored rows (`LocalStore`), never Health's: only rows with a real span (a workout-shaped
    /// reading, `end > start`) inside the window this app recorded for the workout, so neither the
    /// all-day history instants nor the next workout's readings can stand in for them.
    static func recovery(workoutHR: [HRSample], storedRows: [HRSample], window: DateInterval?,
                         age: Int) -> HeartRateRecovery.Outcome? {
        recovery(workoutHR: workoutHR, storedRows: storedRows, window: window,
                 zones: HeartRateZones(percentOfMax: TrainingLoad.zoneMaxHR(age: age)))
    }

    /// The same with the user's zones (decision 83): Zone 4's lower bound is where THEY set it.
    static func recovery(workoutHR: [HRSample], storedRows: [HRSample], window: DateInterval?,
                         zones: HeartRateZones) -> HeartRateRecovery.Outcome? {
        guard let window else { return nil }
        // 85c: the peak comes from workout-shaped rows only (`end > start`), the filter the recovery
        // rows already get: an all-day history instant in the workout's span is not a workout reading.
        let workoutHR = workoutHR.filter { $0.end > $0.start }
        let readings = storedRows.filter {
            $0.end > $0.start && $0.start >= window.start && $0.end <= window.end
        }
        let bound = HeartRateRecovery.zoneFourLowerBound { zones.zone(bpm: $0) }
            ?? LiveHR.validBPM.upperBound + 1
        return HeartRateRecovery.measure(activeReadings: workoutHR, recoveryReadings: readings,
                                         end: window.start, zoneFourLowerBound: bound)
    }

    /// The detail's recovery row: the values, and why one is missing.
    static func recoveryRow(_ outcome: HeartRateRecovery.Outcome) -> Row {
        let reasons = HeartRateRecoveryText.reasons(outcome)
        return Row(title: String(localized: "Heart rate recovery"), value: HeartRateRecoveryText.values(outcome),
                   caption: reasons.isEmpty ? nil : reasons.joined(separator: " "))
    }

    // MARK: Device

    /// Which wearable recorded the workout. The strap's workouts name it (`HKDevice`, decision 11).
    /// The ring's are saved under the phone (`HKDevice.local()`), as is a strap workout saved before
    /// the strap had an identity, so for those the device that owned that time decides (decision 28).
    static func recordedWith(deviceName: String?, deviceManufacturer: String?,
                             owner: DeviceOwnershipLog.Family) -> String {
        if let name = deviceName, !name.isEmpty,
           let maker = deviceManufacturer, !maker.localizedCaseInsensitiveContains("apple") {
            return name
        }
        switch owner {
        case .ringConn: return String(localized: "RingConn ring")
        case .zeppOS: return String(localized: "Helio Strap")
        }
    }

    /// Whether the Helio Strap recorded the workout: it names the strap (`HKDevice`, decision 11), or
    /// it is saved under the phone in time the strap owned (decision 28), as `recordedWith` decides.
    static func isStrapWorkout(deviceName: String?, deviceManufacturer: String?,
                               owner: DeviceOwnershipLog.Family) -> Bool {
        if let name = deviceName, !name.isEmpty,
           let maker = deviceManufacturer, !maker.localizedCaseInsensitiveContains("apple") {
            return maker == WearableDeviceKind.zeppOS(model: "").brand
        }
        return owner == .zeppOS
    }

    // MARK: Heart rate below Zone 1 (#355)

    /// Whether the detail shows `StrapWorkoutLowHeartRateNote.text` (decision 88): a strap workout only,
    /// over its moving time and the workout-shaped readings (`end > start`) outside its pauses, with
    /// the zones the detail shows. An activity type no OpenCircuit sport writes shows nothing. On the
    /// main actor for `WorkoutSessionManager.hkActivityType(for:)`, the mapping the save uses. 89h: not
    /// for a workout whose metadata says the strap's workout mode ran (a missing flag is phone-side).
    @MainActor
    static func showsLowHeartRateNote(_ item: WorkoutHistoryReader.Item, hr: [HRSample], zones: HeartRateZones,
                                      isStrapWorkout: Bool) -> Bool {
        guard let sport = WorkoutSportType.allCases.first(where: {
            WorkoutSessionManager.hkActivityType(for: $0) == item.activityType
        }) else { return false }
        var ledger = WorkoutActivityLedger(start: item.start)
        for pause in item.pauses.sorted(by: { $0.start < $1.start }) {
            ledger.pause(at: pause.start)
            ledger.resume(at: pause.end)
        }
        return StrapWorkoutLowHeartRateNote.applies(isStrapWorkout: isStrapWorkout,
                                                    ranWithWorkoutMode: item.strapExtras.ranWithWorkoutMode,
                                                    sport: sport, ledger: ledger,
                                                    samples: hr.filter { $0.end > $0.start },
                                                    end: item.end, zones: zones)
    }

    // MARK: Rows

    struct Row: Identifiable, Equatable {
        let title: String
        let value: String
        var caption: String?
        var id: String { title }
    }

    /// The summary rows, in order, holding only what the workout has.
    static func rows(_ item: WorkoutHistoryReader.Item, hr: [HRSample], age: Int,
                     unit: DistanceUnit, recordedWith: String,
                     recovery: HeartRateRecovery.Outcome? = nil) -> [Row] {
        rows(item, hr: hr, zones: HeartRateZones(percentOfMax: TrainingLoad.zoneMaxHR(age: age)),
             unit: unit, recordedWith: recordedWith, recovery: recovery)
    }

    static func rows(_ item: WorkoutHistoryReader.Item, hr: [HRSample], zones: HeartRateZones,
                     unit: DistanceUnit, recordedWith: String,
                     recovery: HeartRateRecovery.Outcome? = nil) -> [Row] {
        var rows: [Row] = []
        let paused = item.pausedSeconds
        let moving = item.movingSeconds
        rows.append(Row(title: String(localized: "Duration"), value: duration(moving)))
        if paused >= 1 { rows.append(Row(title: String(localized: "Paused"), value: duration(paused))) }
        if let kcal = item.activeKcal, kcal > 0 {
            rows.append(Row(title: String(localized: "Active energy"), value: String(localized: "\(String(Int(kcal.rounded()))) kcal"),
                            caption: String(localized: "Estimated from heart rate or distance, not measured.")))
        }
        // #359 (89e): the strap's own estimate, beside OpenCircuit's (which is the one in Apple Health).
        if let strapKcal = item.strapExtras.strapKilocalories {
            rows.append(Row(title: String(localized: "Strap estimate"), value: String(localized: "\(String(strapKcal)) kcal"),
                            caption: String(localized: "The strap's own count from its workout mode. Apple Health has OpenCircuit's estimate.")))
        }
        if let avg = item.avgHR ?? mean(hr) { rows.append(Row(title: String(localized: "Average heart rate"), value: String(localized: "\(String(avg)) bpm"))) }
        if let max = item.maxHR ?? hr.map(\.bpm).max() { rows.append(Row(title: String(localized: "Maximum heart rate"), value: String(localized: "\(String(max)) bpm"))) }
        if let meters = item.distanceMeters, meters > 0 {
            rows.append(Row(title: String(localized: "Distance"), value: UnitsFormatter.distance(meters, unit: unit, fractionDigits: 2)))
            if let pace = paceOrSpeed(meters: meters, movingSeconds: moving,
                                      isCycling: item.activityType == .cycling, unit: unit) {
                rows.append(pace)
            }
        }
        if let swings = item.strapExtras.swings { rows.append(Row(title: String(localized: "Swings"), value: "\(swings)")) }
        if let load = TrainingLoad.workoutLoad(hrSamples: hr, zones: zones, sessionEnd: item.end) {
            rows.append(Row(title: String(localized: "Training load"), value: "\(Int(load.rounded()))",
                            caption: String(localized: "Minutes in each heart-rate zone times the zone number (1 to 5).")))
        }
        if let recovery { rows.append(recoveryRow(recovery)) }
        rows.append(Row(title: String(localized: "Recorded with"), value: recordedWith))
        return rows
    }

    /// Average pace for foot sports, average speed for cycling, over the moving time.
    static func paceOrSpeed(meters: Double, movingSeconds: TimeInterval, isCycling: Bool,
                            unit: DistanceUnit) -> Row? {
        guard meters > 0, movingSeconds > 0 else { return nil }
        if isCycling {
            let perHour = unit == .metric ? meters / 1_000 : meters / 1_609.344
            let speed = perHour / (movingSeconds / 3600)
            return Row(title: String(localized: "Average speed"),
                       value: OnScreenFormat.string(format: "%.1f %@", speed, unit == .metric ? String(localized: "km/h") : String(localized: "mph")))
        }
        return Row(title: String(localized: "Average pace"),
                   value: WorkoutTrainingMetricsSection.pace(meters / (movingSeconds / 60), unit: unit))
    }

    // MARK: Splits (#365)

    struct SplitRow: Identifiable, Equatable {
        let id: Int
        /// "Km 3", "Mile 2"; a partial last split names its distance ("0.40 km").
        let label: String
        /// Pace over the split's moving time (speed for cycling).
        let value: String
        let isPartial: Bool
    }

    /// The workout's splits in the user's unit, from its saved route and pauses (`WorkoutSplits`,
    /// the same boundaries the save writes as segment events). Empty — the card is left out — for a
    /// workout without a timed route or one that never covered a whole unit.
    static func splitRows(route: [CLLocation], item: WorkoutHistoryReader.Item, unit: DistanceUnit) -> [SplitRow] {
        guard route.count >= 2, item.end > item.start else { return [] }
        let unitMeters = unit == .metric ? WorkoutSplits.kilometerMeters : WorkoutSplits.mileMeters
        let track = WorkoutRouteDetail.track(route, legStarts: nil, pauses: item.pauses, start: item.start, end: item.end)
        let splits = WorkoutSplits.splits(track, every: unitMeters, start: item.start, end: item.end,
                                          pauses: item.pauses)
        guard splits.contains(where: { !$0.isPartial }) else { return [] }
        let isCycling = item.activityType == .cycling
        return splits.compactMap { split in
            guard split.movingSeconds > 0 else { return nil }
            let label = split.isPartial
                ? UnitsFormatter.distance(split.meters, unit: unit, fractionDigits: 2)
                : (unit == .metric ? String(localized: "Km \(String(split.index))") : String(localized: "Mile \(String(split.index))"))
            let value: String
            if isCycling {
                let speed = unit.convert(fromMeters: split.meters) / (split.movingSeconds / 3600)
                value = OnScreenFormat.string(format: "%.1f %@", speed, unit == .metric ? String(localized: "km/h") : String(localized: "mph"))
            } else {
                value = WorkoutTrainingMetricsSection.pace(split.meters / (split.movingSeconds / 60), unit: unit)
            }
            return SplitRow(id: split.index, label: label, value: value, isPartial: split.isPartial)
        }
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let t = Int(seconds.rounded())
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        if h > 0 { return OnScreenFormat.string(format: String(localized: "%dh %02dm %02ds"), h, m, s) }
        return OnScreenFormat.string(format: String(localized: "%dm %02ds"), m, s)
    }

    private static func mean(_ hr: [HRSample]) -> Int? {
        guard !hr.isEmpty else { return nil }
        return Int((Double(hr.reduce(0) { $0 + $1.bpm }) / Double(hr.count)).rounded())
    }

    // MARK: History list

    struct MonthSection: Identifiable, Equatable {
        let month: Date
        let items: [WorkoutHistoryReader.Item]
        var id: Date { month }
    }

    /// The list's sections: one per calendar month, newest month first, newest workout first.
    static func monthSections(_ items: [WorkoutHistoryReader.Item],
                              calendar: Calendar = .current) -> [MonthSection] {
        let grouped = Dictionary(grouping: items) {
            calendar.dateInterval(of: .month, for: $0.start)?.start ?? $0.start
        }
        return grouped.keys.sorted(by: >).map { month in
            MonthSection(month: month, items: grouped[month]!.sorted { $0.start > $1.start })
        }
    }

    /// Append one page (fetched newest first, before the oldest item held) to the list.
    /// `reachedEnd` once a page comes back short: there is nothing older.
    static func appendPage(_ page: [WorkoutHistoryReader.Item], to items: [WorkoutHistoryReader.Item],
                           pageSize: Int) -> (items: [WorkoutHistoryReader.Item], reachedEnd: Bool) {
        let held = Set(items.map(\.id))
        let fresh = page.filter { !held.contains($0.id) }
        let merged = (items + fresh).sorted { $0.start > $1.start }
        return (merged, page.count < pageSize || fresh.isEmpty)
    }
}
