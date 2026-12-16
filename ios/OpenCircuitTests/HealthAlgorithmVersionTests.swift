import CoreLocation
import HealthKit
import OpenCircuitKit
import XCTest
@testable import OpenCircuit

/// Decision 118 (#466): every sample OpenCircuit derives or estimates carries
/// `HKMetadataKeyAlgorithmVersion` from the one registry; device-reported and user-entered values
/// carry none, and every existing key stays. These are the pure builders, without a live
/// `HKHealthStore`; `HealthAlgorithmVersionSourceScanTests` pins every write site and
/// `HealthAlgorithmVersionHealthStoreTests` proves HealthKit keeps the key.
@MainActor
final class HealthAlgorithmVersionTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    private func version(_ metadata: [String: Any]?) -> NSNumber? {
        metadata?[HKMetadataKeyAlgorithmVersion] as? NSNumber
    }

    private func assertTagged(_ metadata: [String: Any]?, _ algorithm: HealthAlgorithmVersion, _ what: String,
                              file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(version(metadata)?.intValue, algorithm.version, "\(what): carries its version", file: file, line: line)
    }

    private func assertUntagged(_ metadata: [String: Any]?, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(metadata?[HKMetadataKeyAlgorithmVersion], "\(what): no algorithm version", file: file, line: line)
    }

    // MARK: The registry (118a)

    func testEveryAlgorithmStartsAtOneOrMore() {
        XCTAssertFalse(HealthAlgorithmVersion.allCases.isEmpty)
        for algorithm in HealthAlgorithmVersion.allCases {
            XCTAssertGreaterThanOrEqual(algorithm.version, 1, "\(algorithm)")
        }
    }

    /// HealthKit documents the value as an `NSNumber` holding an `NSInteger`. A String or a Double
    /// would be a different key type.
    func testTheValueIsAnIntegerNSNumberNeverAString() throws {
        for algorithm in HealthAlgorithmVersion.allCases {
            let value = try XCTUnwrap(algorithm.tagging()[HKMetadataKeyAlgorithmVersion])
            XCTAssertFalse(value is String, "\(algorithm): never a String")
            let number = try XCTUnwrap(value as? NSNumber, "\(algorithm): an NSNumber")
            XCTAssertFalse(CFNumberIsFloatType(number), "\(algorithm): an integer, not a floating-point number")
            XCTAssertEqual(String(cString: number.objCType), String(cString: NSNumber(value: Int(1)).objCType),
                           "\(algorithm): an NSInteger")
            XCTAssertEqual(number.intValue, algorithm.version)
        }
    }

    func testTaggingKeepsEveryExistingKey() {
        let base: [String: Any] = ["A": true, HKMetadataKeyWasUserEntered: false]
        let tagged = HealthAlgorithmVersion.basalEnergy.tagging(base)
        XCTAssertEqual(tagged.count, 3)
        XCTAssertEqual(tagged["A"] as? Bool, true)
        XCTAssertEqual(tagged[HKMetadataKeyWasUserEntered] as? Bool, false)
        assertTagged(tagged, .basalEnergy, "tagged")
    }

    func testNoAlgorithmLeavesTheMetadataExactlyAsItWas() {
        XCTAssertNil(HealthAlgorithmVersion.tagging(nil, with: nil), "nil stays nil")
        let base: [String: Any] = ["A": 1]
        let same = HealthAlgorithmVersion.tagging(base, with: nil)
        XCTAssertEqual(same?.count, 1)
        XCTAssertEqual(same?["A"] as? Int, 1)
    }

    // MARK: The scalar flush (device values stay untagged, the distance estimate is tagged)

    func testOnlyTheDistanceEstimateIsTaggedAmongTheScalarKinds() throws {
        for kind in MetricKind.allCases {
            let row = QuantitySample(kind: kind, start: at(0), end: at(60), value: 50)
            guard let sample = HealthKitWriter.quantitySample(row, device: nil) else { continue }
            if kind == .distance {
                assertTagged(sample.metadata, .distanceEstimate, "distance")
                XCTAssertEqual(sample.metadata?["OpenCircuitDistanceSource"] as? String, "steps×stride-estimate",
                               "the existing distance tag stays")
                XCTAssertEqual(sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool, false)
            } else {
                assertUntagged(sample.metadata, "\(kind) is the device's number")
                XCTAssertEqual(sample.metadata?.count, HealthKitWriter.metadata(for: kind)?.count,
                               "\(kind): exactly the metadata it had before")
            }
        }
    }

    func testDeviceReportedHeartRateIsNeverTagged() throws {
        let hr = try XCTUnwrap(HealthKitWriter.quantitySample(
            QuantitySample(kind: .heartRate, start: at(0), end: at(1), value: 72), device: nil))
        XCTAssertNil(hr.metadata, "a heart-rate reading is written with no metadata, as before")
        XCTAssertNil(HealthKitWriter.algorithm(for: .heartRate))
        XCTAssertNil(HealthKitWriter.algorithm(for: .hrvSDNN))
    }

    // MARK: Energy

    func testActiveEnergyEstimateIsTaggedAndKeepsItsEstimateFlag() throws {
        let sample = try XCTUnwrap(HealthKitWriter.activeEnergySample(kcal: 12, start: at(0), end: at(3600)))
        assertTagged(sample.metadata, .activeEnergy, "active energy")
        XCTAssertEqual(sample.metadata?[HealthKitWriter.activeEnergyEstimateMetadataKey] as? Bool, true)
        XCTAssertEqual(sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool, false)
    }

    // MARK: Resting heart rate (derived, unless the strap reported the day)

    func testDerivedRestingHRIsTaggedAndAReportedDayIsNot() {
        let derived = HealthKitWriter.restingHRSample(bpm: 55, day: t0, device: nil, reported: false)
        assertTagged(derived.metadata, .restingHeartRate, "derived resting HR")
        let reported = HealthKitWriter.restingHRSample(bpm: 55, day: t0, device: nil, reported: true)
        XCTAssertNil(reported.metadata, "the strap's own value is written exactly as before")
    }

    func testReportedDaysAreTheDaysTheDeviceReported() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let day = cal.date(from: DateComponents(year: 2026, month: 12, day: 14))!
        let reading = HRSample(bpm: 52, start: day.addingTimeInterval(6 * 3600), end: day.addingTimeInterval(6 * 3600 + 60))
        let days = HealthKitWriter.restingHRReportedDays([reading], calendar: cal)
        XCTAssertEqual(days, Set(RestingHR.reportedDailyValues([reading], calendar: cal).map(\.day)))
        XCTAssertEqual(days.count, 1)
        XCTAssertTrue(HealthKitWriter.restingHRReportedDays([], calendar: cal).isEmpty, "the ring reports none")
    }

    // MARK: Sleep (ring staging tagged, the strap's own staging and the wearer's claims not)

    private var night: [SleepSegment] {
        [SleepSegment(start: at(0), end: at(8 * 3600), stage: .inBed),
         SleepSegment(start: at(0), end: at(3600), stage: .asleepCore),
         SleepSegment(start: at(3600), end: at(7200), stage: .asleepDeep)]
    }

    func testARingNightsMeasuredSamplesCarryTheStagingVersion() {
        let samples = HealthKitWriter.sleepSamples(night, device: nil, algorithm: .sleepStaging, site: "test")
        XCTAssertEqual(samples.count, night.count)
        for sample in samples { assertTagged(sample.metadata, .sleepStaging, "ring night") }
    }

    func testTheStrapsOwnStagingIsWrittenAsBefore() {
        let samples = HealthKitWriter.sleepSamples(night, device: nil, algorithm: nil, site: "test")
        XCTAssertTrue(samples.allSatisfy { $0.metadata == nil }, "no metadata, as before")
    }

    func testAUserEnteredNapIsNeverTagged() {
        let samples = HealthKitWriter.sleepSamples(night, allUserEntered: true, device: nil,
                                                   algorithm: .sleepStaging, site: "test")
        XCTAssertFalse(samples.isEmpty)
        for sample in samples {
            assertUntagged(sample.metadata, "typed nap")
            XCTAssertEqual(sample.metadata?[HKMetadataKeyWasUserEntered] as? Bool, true)
        }
    }

    func testAnAssertedSpanInAnEditedNightIsNeverTagged() {
        let edited = night + [SleepSegment(start: at(7200), end: at(9000), stage: .asleepCore, provenance: .asserted)]
        let samples = HealthKitWriter.sleepSamples(edited, device: nil, algorithm: .sleepStaging, site: "test")
        let entered = samples.filter { ($0.metadata?[HKMetadataKeyWasUserEntered] as? Bool) == true }
        let measured = samples.filter { ($0.metadata?[HKMetadataKeyWasUserEntered] as? Bool) != true }
        XCTAssertFalse(entered.isEmpty, "the asserted span is published as the wearer's entry")
        for sample in entered { assertUntagged(sample.metadata, "asserted span") }
        for sample in measured { assertTagged(sample.metadata, .sleepStaging, "measured span") }
    }

    func testOnlyTheRingsNightsAreStagedOnThePhone() {
        XCTAssertEqual(HealthKitWriter.sleepAlgorithm(owner: .ringConn), .sleepStaging)
        XCTAssertNil(HealthKitWriter.sleepAlgorithm(owner: .zeppOS))
    }

    // MARK: Workouts

    func testATypedIndoorDistanceIsUserEnteredAndTheStepEstimateIsTagged() {
        let typed = HealthAlgorithmVersion.indoorDistanceMetadata(typed: true)
        assertUntagged(typed, "typed distance")
        XCTAssertEqual(typed.count, 1)
        XCTAssertEqual(typed[HKMetadataKeyWasUserEntered] as? Bool, true)

        let estimate = HealthAlgorithmVersion.indoorDistanceMetadata(typed: false)
        assertTagged(estimate, .indoorWorkoutDistance, "step estimate")
        XCTAssertEqual(estimate[IndoorRunMetadata.estimatedKey] as? Bool, true, "the estimate flag stays")
        XCTAssertEqual(estimate[HKMetadataKeyWasUserEntered] as? Bool, false)
    }

    private func strapWrite(kcal: Double?) -> StrapWorkoutWrite {
        let summary = WorkoutSummary(sport: .strengthTraining, startDate: t0, endDate: at(1800), avgHR: 120, maxHR: 150,
                                     estimatedActiveKcal: kcal, zoneBreakdown: WorkoutZoneBreakdown(),
                                     distanceMeters: nil, hasRoute: false, hrSampleCount: 0)
        return StrapWorkoutWrite(summary: StrapWorkoutSummary(summary: summary, activeSeconds: 1800, pauses: [], gaps: []),
                                 samples: [], route: [],
                                 timeline: .timeline(for: .zeppOS(model: "Strap"), identityID: "STRAP-A"))
    }

    func testOpenCircuitsWorkoutEnergyIsTaggedAndTheStrapsOwnKcalIsNot() throws {
        let estimate = try XCTUnwrap(StrapWorkoutHealthWriter.energySamples(strapWrite(kcal: 210), device: nil).first)
        assertTagged(estimate.metadata, .workoutActiveEnergy, "OpenCircuit's estimate")
        XCTAssertEqual(estimate.metadata?[HealthKitWriter.activeEnergyEstimateMetadataKey] as? Bool, true)

        var detected = strapWrite(kcal: 210)
        detected.energyIsStrapReported = true
        let strapKcal = try XCTUnwrap(StrapWorkoutHealthWriter.energySamples(detected, device: nil).first)
        assertUntagged(strapKcal.metadata, "the strap's own kcal")
        XCTAssertEqual(strapKcal.metadata?.count, 2, "its existing keys, unchanged")
    }

    func testGPSDistanceSamplesCarryTheGPSDistanceVersion() async {
        final class Builder: StrapWorkoutBuilding {
            var samples: [HKSample] = []
            func beginCollection(at date: Date) async throws {}
            func addWorkoutEvents(_ events: [HKWorkoutEvent]) async throws {}
            func addSamples(_ samples: [HKSample]) async throws { self.samples += samples }
            func addMetadata(_ metadata: [String: Any]) async throws {}
            func endCollection(at date: Date) async throws {}
            func finishWorkout() async throws -> HKWorkout? { nil }
        }
        // A straight run north at 3 m/s, a fix every 2 s for 5 minutes: fine samples.
        let route = stride(from: 0.0, through: 300, by: 2).map {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 25.7 + $0 * 3 / 111_000, longitude: -80.2),
                       altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: at($0))
        }
        let meters = zip(route, route.dropFirst()).reduce(0) { $0 + $1.1.distance(from: $1.0) }
        let fine = Builder()
        let landed = await WorkoutRouteDetail.addDistance(
            meters: meters, type: HKQuantityType(.distanceWalkingRunning), route: route, legStarts: [0], pauses: [],
            start: at(0), end: at(300), addSamples: { try await fine.addSamples($0) }, addEvents: { _ in })
        XCTAssertTrue(landed)
        XCTAssertGreaterThan(fine.samples.count, 1, "the fine samples")
        for sample in fine.samples { assertTagged(sample.metadata, .workoutGPSDistance, "fine GPS distance") }

        // No usable route: the one whole-workout sample, tagged the same way.
        let whole = Builder()
        _ = await WorkoutRouteDetail.addDistance(
            meters: 500, type: HKQuantityType(.distanceWalkingRunning), route: [], legStarts: nil, pauses: [],
            start: at(0), end: at(300), addSamples: { try await whole.addSamples($0) }, addEvents: { _ in })
        XCTAssertEqual(whole.samples.count, 1)
        assertTagged(whole.samples.first?.metadata, .workoutGPSDistance, "whole-workout GPS distance")
        XCTAssertEqual(whole.samples.first?.metadata?[HKMetadataKeyWasUserEntered] as? Bool, false)
    }

    // MARK: Readers of Health metadata (118e)

    /// The strap workout's extras are read from the workout's metadata by key. A workout never carries
    /// the version, and if one ever did, the extras would read the same.
    func testStrapWorkoutExtrasReadTheSameWithTheKeyPresent() {
        let metadata: [String: Any] = [StrapWorkoutMetadata.workoutModeKey: 1, StrapWorkoutMetadata.swingCountKey: 42]
        var keyed = metadata
        keyed[HKMetadataKeyAlgorithmVersion] = NSNumber(value: 1)
        XCTAssertEqual(StrapWorkoutMetadata.extras(from: keyed), StrapWorkoutMetadata.extras(from: metadata))
    }
}
