import Foundation
import HealthKit
import OpenCircuitKit

@MainActor
struct HealthKitHistoryInspector {
    private let store = HKHealthStore()

    struct MetricCoverage: Equatable {
        let title: String
        let nightsWithData: Int
        let minimumBaselineNights: Int
        let supportsCurrentBaseline: Bool

        var baselineReady: Bool { nightsWithData >= minimumBaselineNights }
    }

    struct Report: Equatable {
        let lookbackDays: Int
        let nightsFound: Int
        let metrics: [MetricCoverage]
        let missingCapabilities: [String]
    }

    struct NightWindow: Equatable {
        let key: Date
        let window: DateInterval
    }

    private static let minimumNightDuration: TimeInterval = 3 * 3600
    private static let minimumBaselineNights = SkinTempBaseline.minBaselineNights

    /// Health's RMSSD type where this OS has it (decision 59f), else nil and the report is exactly
    /// what it was. A stand-in only in tests.
    var recoveryHRVType: HKQuantityType? = HealthKitWriter.systemRecoveryHRVType

    /// The Recovery HRV row, present only where the type exists. Not a baseline input: the baseline
    /// reader reads the regular HRV type, which every HRV reading also reaches while its switch is on.
    static func recoveryHRVCoverage(nightsWithData: Int) -> MetricCoverage {
        MetricCoverage(title: String(localized: "Sleep Recovery HRV"), nightsWithData: nightsWithData,
                       minimumBaselineNights: minimumBaselineNights, supportsCurrentBaseline: false)
    }

    func inspectHistoricalCoverage(lookbackDays: Int = 30) async throws -> Report {
        guard HKHealthStore.isHealthDataAvailable() else {
            return Report(lookbackDays: lookbackDays, nightsFound: 0, metrics: [], missingCapabilities: [])
        }

        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -(lookbackDays + 2), to: end) ?? end
        let nights = try await fetchNightWindows(from: start, to: end)
        guard !nights.isEmpty else {
            return Report(
                lookbackDays: lookbackDays,
                nightsFound: 0,
                metrics: [
                    MetricCoverage(title: String(localized: "Skin temperature"), nightsWithData: 0,
                                   minimumBaselineNights: Self.minimumBaselineNights,
                                   supportsCurrentBaseline: true),
                    MetricCoverage(title: String(localized: "Sleep heart rate"), nightsWithData: 0,
                                   minimumBaselineNights: Self.minimumBaselineNights,
                                   supportsCurrentBaseline: false),
                    MetricCoverage(title: String(localized: "Sleep HRV"), nightsWithData: 0,
                                   minimumBaselineNights: Self.minimumBaselineNights,
                                   supportsCurrentBaseline: true),
                    MetricCoverage(title: String(localized: "Sleep SpO₂"), nightsWithData: 0,
                                   minimumBaselineNights: Self.minimumBaselineNights,
                                   supportsCurrentBaseline: true),
                    MetricCoverage(title: String(localized: "Sleep respiratory rate"), nightsWithData: 0,
                                   minimumBaselineNights: Self.minimumBaselineNights,
                                   supportsCurrentBaseline: false),
                ] + (recoveryHRVType == nil ? [] : [Self.recoveryHRVCoverage(nightsWithData: 0)]),
                missingCapabilities: Self.defaultMissingCapabilities
            )
        }

        let tempNights = try await countCoveredNights(
            type: HKQuantityType(.bodyTemperature),
            from: start,
            to: end,
            nights: nights,
            minimumValue: 0
        )
        let hrNights = try await countCoveredNights(
            type: HKQuantityType(.heartRate),
            from: start,
            to: end,
            nights: nights,
            minimumValue: 0
        )
        let hrvNights = try await countCoveredNights(
            type: HKQuantityType(.heartRateVariabilitySDNN),
            from: start,
            to: end,
            nights: nights,
            minimumValue: 0
        )
        let spo2Nights = try await countCoveredNights(
            type: HKQuantityType(.oxygenSaturation),
            from: start,
            to: end,
            nights: nights,
            minimumValue: 0
        )
        let rrNights = try await countCoveredNights(
            type: HKQuantityType(.respiratoryRate),
            from: start,
            to: end,
            nights: nights,
            minimumValue: 0
        )
        var recoveryHRVNights: Int?
        if let recoveryHRVType {
            recoveryHRVNights = try await countCoveredNights(
                type: recoveryHRVType,
                from: start,
                to: end,
                nights: nights,
                minimumValue: 0
            )
        }

        return Report(
            lookbackDays: lookbackDays,
            nightsFound: nights.count,
            metrics: [
                MetricCoverage(title: String(localized: "Skin temperature"), nightsWithData: tempNights,
                               minimumBaselineNights: Self.minimumBaselineNights,
                               supportsCurrentBaseline: true),
                MetricCoverage(title: String(localized: "Sleep heart rate"), nightsWithData: hrNights,
                               minimumBaselineNights: Self.minimumBaselineNights,
                               supportsCurrentBaseline: false),
                MetricCoverage(title: String(localized: "Sleep HRV"), nightsWithData: hrvNights,
                               minimumBaselineNights: Self.minimumBaselineNights,
                               supportsCurrentBaseline: true),
                MetricCoverage(title: String(localized: "Sleep SpO₂"), nightsWithData: spo2Nights,
                               minimumBaselineNights: Self.minimumBaselineNights,
                               supportsCurrentBaseline: true),
                MetricCoverage(title: String(localized: "Sleep respiratory rate"), nightsWithData: rrNights,
                               minimumBaselineNights: Self.minimumBaselineNights,
                               supportsCurrentBaseline: false),
            ] + (recoveryHRVNights.map { [Self.recoveryHRVCoverage(nightsWithData: $0)] } ?? []),
            missingCapabilities: Self.defaultMissingCapabilities
        )
    }

    private static let defaultMissingCapabilities: [String] = [
        String(localized: "Apple Health history can now help Vitals Status baseline-building for skin temperature, overnight HRV and overnight SpO₂."),
        String(localized: "Apple Health history still can't rebuild OpenCircuit's stage-estimated sleep architecture."),
        String(localized: "Sleep Score, movement, resting-stage HR and per-stage HR still require your wearable's own overnight data."),
        String(localized: "This check only reads Apple Health. It doesn't copy anything into OpenCircuit.")
    ]

    private func fetchNightWindows(from start: Date, to end: Date) async throws -> [NightWindow] {
        let sleepType = HKCategoryType(.sleepAnalysis)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let samples = try await categorySamples(type: sleepType, predicate: predicate)
        let inBed = HKCategoryValueSleepAnalysis.inBed.rawValue
        let asleep = Set(HKCategoryValueSleepAnalysis.allAsleepValues.map(\.rawValue))
        let relevant = samples.filter { $0.value == inBed || asleep.contains($0.value) }

        var grouped: [Date: DateInterval] = [:]
        let cal = Calendar.current
        for sample in relevant {
            guard sample.endDate > sample.startDate else { continue }
            guard sample.endDate.timeIntervalSince(sample.startDate) >= Self.minimumNightDuration else { continue }
            let key = cal.startOfDay(for: sample.endDate)
            let candidate = DateInterval(start: sample.startDate, end: sample.endDate)
            if let existing = grouped[key] {
                grouped[key] = DateInterval(start: min(existing.start, candidate.start),
                                            end: max(existing.end, candidate.end))
            } else {
                grouped[key] = candidate
            }
        }

        return grouped.keys.sorted().compactMap { key in
            guard let window = grouped[key], window.end > window.start else { return nil }
            return NightWindow(key: key, window: window)
        }
    }

    private func countCoveredNights(
        type: HKQuantityType,
        from start: Date,
        to end: Date,
        nights: [NightWindow],
        minimumValue: Double
    ) async throws -> Int {
        guard !nights.isEmpty else { return 0 }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let samples = try await quantitySamples(type: type, predicate: predicate)
        return Self.coveredNightCount(samples: samples, nights: nights,
                                      unit: Self.canonicalUnit(for: type, recoveryHRVType: recoveryHRVType),
                                      minimumValue: minimumValue)
    }

    /// How many of `nights` hold at least one of `samples` above `minimumValue` in `unit`. Every type
    /// the check counts goes through here, Recovery HRV included.
    static func coveredNightCount(samples: [HKQuantitySample], nights: [NightWindow],
                                  unit: HKUnit, minimumValue: Double) -> Int {
        var covered = Set<Date>()
        for sample in samples where sample.quantity.doubleValue(for: unit) > minimumValue {
            if let night = nights.first(where: { $0.window.intersects(DateInterval(start: sample.startDate, end: sample.endDate)) }) {
                covered.insert(night.key)
            }
        }
        return covered.count
    }

    /// The unit a counted type is read in. Recovery HRV is in ms, like the regular HRV type (an
    /// incompatible unit would raise an Objective-C exception in `doubleValue(for:)`).
    static func canonicalUnit(for type: HKQuantityType, recoveryHRVType: HKQuantityType?) -> HKUnit {
        if let recoveryHRVType, type.isEqual(recoveryHRVType) { return .secondUnit(with: .milli) }
        switch type.identifier {
        case HKQuantityTypeIdentifier.heartRate.rawValue,
             HKQuantityTypeIdentifier.respiratoryRate.rawValue:
            return HKUnit.count().unitDivided(by: .minute())
        case HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue:
            return .secondUnit(with: .milli)
        case HKQuantityTypeIdentifier.oxygenSaturation.rawValue:
            return .percent()
        case HKQuantityTypeIdentifier.bodyTemperature.rawValue:
            return .degreeCelsius()
        default:
            return .count()
        }
    }

    private func categorySamples(type: HKCategoryType,
                                 predicate: NSPredicate?) async throws -> [HKCategorySample] {
        try await withCheckedThrowingContinuation { cont in
            let query = HKSampleQuery(sampleType: type, predicate: predicate,
                                      limit: HKObjectQueryNoLimit,
                                      sortDescriptors: [NSSortDescriptor(keyPath: \HKSample.startDate, ascending: true)]) { _, result, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: (result as? [HKCategorySample]) ?? [])
                }
            }
            store.execute(query)
        }
    }

    private func quantitySamples(type: HKQuantityType,
                                 predicate: NSPredicate?) async throws -> [HKQuantitySample] {
        try await withCheckedThrowingContinuation { cont in
            let query = HKSampleQuery(sampleType: type, predicate: predicate,
                                      limit: HKObjectQueryNoLimit,
                                      sortDescriptors: [NSSortDescriptor(keyPath: \HKSample.startDate, ascending: true)]) { _, result, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: (result as? [HKQuantitySample]) ?? [])
                }
            }
            store.execute(query)
        }
    }
}

@MainActor
struct HealthKitVitalsBaselineReader {
    private let store = HKHealthStore()
    /// Decision 29: whose Apple Health history may stand in for a short local baseline. nil (no switch
    /// on record): every sample, as before. Set: only that device's (`isFrom`).
    var device: DeviceOwnershipLog.Family?

    /// Whether a sample written with `localIdentifier` may count for `family`'s baseline. Our writes name
    /// the strap `zeppos:<id>` and the ring `ringconn`; the ring keeps every other sample it counted
    /// before the strap existed (legacy device-less writes included), the strap only its own.
    nonisolated static func isFrom(_ family: DeviceOwnershipLog.Family, localIdentifier: String?) -> Bool {
        let isStrap = localIdentifier?.hasPrefix("zeppos:") == true
        return family == .zeppOS ? isStrap : !isStrap
    }

    struct DailyValue: Equatable {
        let day: Date
        let value: Double
    }

    struct Report: Equatable {
        let restingHR: [DailyValue]
        let overnightSpO2: [DailyValue]
        let overnightHRV: [DailyValue]
        let skinTempOffsetC: Double?
        /// The night (its key day) `skinTempOffsetC` is for, so Recovery can tell its age (decision 98).
        var skinTempNight: Date? = nil

        var hasAnyData: Bool {
            !restingHR.isEmpty || !overnightSpO2.isEmpty || !overnightHRV.isEmpty || skinTempOffsetC != nil
        }
    }

    private struct NightWindow: Equatable {
        let key: Date
        let window: DateInterval
    }

    private static let minimumNightDuration: TimeInterval = 3 * 3600

    func loadReport(lookbackDays: Int = 32) async throws -> Report {
        guard HKHealthStore.isHealthDataAvailable() else {
            return Report(restingHR: [], overnightSpO2: [], overnightHRV: [], skinTempOffsetC: nil)
        }

        let end = Date()
        let start = Calendar.current.date(byAdding: .day, value: -(lookbackDays + 2), to: end) ?? end
        let nights = try await fetchNightWindows(from: start, to: end)

        let restingHR = try await dailyMeans(
            type: HKQuantityType(.restingHeartRate),
            from: start,
            to: end
        )
        let overnightSpO2 = try await nightlyMeans(
            type: HKQuantityType(.oxygenSaturation),
            from: start,
            to: end,
            nights: nights,
            scale: 100
        )
        let overnightHRV = try await nightlyMeans(
            type: HKQuantityType(.heartRateVariabilitySDNN),
            from: start,
            to: end,
            nights: nights,
            scale: 1
        )
        let nightlyTemp = try await nightlyMeans(
            type: HKQuantityType(.bodyTemperature),
            from: start,
            to: end,
            nights: nights,
            scale: 1
        )

        let skinTemp = skinTempOffset(from: nightlyTemp)
        return Report(
            restingHR: restingHR,
            overnightSpO2: overnightSpO2,
            overnightHRV: overnightHRV,
            skinTempOffsetC: skinTemp?.offsetC,
            skinTempNight: skinTemp?.night
        )
    }

    private func skinTempOffset(from nights: [DailyValue]) -> (offsetC: Double, night: Date)? {
        let sorted = nights.sorted { $0.day < $1.day }
        guard let latest = sorted.last else { return nil }
        let prior = sorted.dropLast().map { SkinTempBaseline.NightlyTemp(night: $0.day, celsius: $0.value) }
        guard let baseline = SkinTempBaseline.baseline(priorNights: prior) else { return nil }
        return (latest.value - baseline, latest.day)
    }

    private func dailyMeans(type: HKQuantityType,
                            from start: Date,
                            to end: Date) async throws -> [DailyValue] {
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let samples = try await quantitySamples(type: type, predicate: predicate)
        let unit = canonicalUnit(for: type)
        let byDay = Dictionary(grouping: samples) { Calendar.current.startOfDay(for: $0.startDate) }
        return byDay.map { day, rows in
            let mean = rows.reduce(0.0) { $0 + $1.quantity.doubleValue(for: unit) } / Double(rows.count)
            return DailyValue(day: day, value: mean)
        }
        .sorted { $0.day < $1.day }
    }

    private func nightlyMeans(type: HKQuantityType,
                              from start: Date,
                              to end: Date,
                              nights: [NightWindow],
                              scale: Double) async throws -> [DailyValue] {
        guard !nights.isEmpty else { return [] }
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let samples = try await quantitySamples(type: type, predicate: predicate)
        let unit = canonicalUnit(for: type)
        var grouped: [Date: [Double]] = [:]

        for sample in samples {
            let interval = sample.endDate > sample.startDate
                ? DateInterval(start: sample.startDate, end: sample.endDate)
                : DateInterval(start: sample.startDate, duration: 1)
            guard let night = nights.first(where: { $0.window.intersects(interval) }) else { continue }
            grouped[night.key, default: []].append(sample.quantity.doubleValue(for: unit) * scale)
        }

        return grouped.map { day, values in
            let mean = values.reduce(0.0, +) / Double(values.count)
            return DailyValue(day: day, value: mean)
        }
        .sorted { $0.day < $1.day }
    }

    private func fetchNightWindows(from start: Date, to end: Date) async throws -> [NightWindow] {
        let sleepType = HKCategoryType(.sleepAnalysis)
        let predicate = HKQuery.predicateForSamples(withStart: start, end: end, options: .strictStartDate)
        let samples = try await categorySamples(type: sleepType, predicate: predicate)
        let inBed = HKCategoryValueSleepAnalysis.inBed.rawValue
        let asleep = Set(HKCategoryValueSleepAnalysis.allAsleepValues.map(\.rawValue))
        let relevant = samples.filter { $0.value == inBed || asleep.contains($0.value) }

        var grouped: [Date: DateInterval] = [:]
        let cal = Calendar.current
        for sample in relevant {
            guard sample.endDate > sample.startDate else { continue }
            guard sample.endDate.timeIntervalSince(sample.startDate) >= Self.minimumNightDuration else { continue }
            let key = cal.startOfDay(for: sample.endDate)
            let candidate = DateInterval(start: sample.startDate, end: sample.endDate)
            if let existing = grouped[key] {
                grouped[key] = DateInterval(start: min(existing.start, candidate.start),
                                            end: max(existing.end, candidate.end))
            } else {
                grouped[key] = candidate
            }
        }

        return grouped.keys.sorted().compactMap { key in
            guard let window = grouped[key], window.end > window.start else { return nil }
            return NightWindow(key: key, window: window)
        }
    }

    private func canonicalUnit(for type: HKQuantityType) -> HKUnit {
        switch type.identifier {
        case HKQuantityTypeIdentifier.heartRate.rawValue,
             HKQuantityTypeIdentifier.restingHeartRate.rawValue,
             HKQuantityTypeIdentifier.respiratoryRate.rawValue:
            return HKUnit.count().unitDivided(by: .minute())
        case HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue:
            return .secondUnit(with: .milli)
        case HKQuantityTypeIdentifier.oxygenSaturation.rawValue:
            return .percent()
        case HKQuantityTypeIdentifier.bodyTemperature.rawValue:
            return .degreeCelsius()
        default:
            return .count()
        }
    }

    private func categorySamples(type: HKCategoryType,
                                 predicate: NSPredicate?) async throws -> [HKCategorySample] {
        try await withCheckedThrowingContinuation { cont in
            let query = HKSampleQuery(sampleType: type, predicate: predicate,
                                      limit: HKObjectQueryNoLimit,
                                      sortDescriptors: [NSSortDescriptor(keyPath: \HKSample.startDate, ascending: true)]) { _, result, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: (result as? [HKCategorySample]) ?? [])
                }
            }
            store.execute(query)
        }
    }

    private func quantitySamples(type: HKQuantityType,
                                 predicate: NSPredicate?) async throws -> [HKQuantitySample] {
        let samples: [HKQuantitySample] = try await withCheckedThrowingContinuation { cont in
            let query = HKSampleQuery(sampleType: type, predicate: predicate,
                                      limit: HKObjectQueryNoLimit,
                                      sortDescriptors: [NSSortDescriptor(keyPath: \HKSample.startDate, ascending: true)]) { _, result, error in
                if let error {
                    cont.resume(throwing: error)
                } else {
                    cont.resume(returning: (result as? [HKQuantitySample]) ?? [])
                }
            }
            store.execute(query)
        }
        guard let device else { return samples }
        return samples.filter { Self.isFrom(device, localIdentifier: $0.device?.localIdentifier) }
    }
}
