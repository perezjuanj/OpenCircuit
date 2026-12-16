import CoreLocation
import HealthKit
import OpenCircuitKit
import XCTest
@testable import OpenCircuit

/// Decision 118d/118e against the REAL Health store of the simulator the test host runs on: HealthKit
/// accepts `HKMetadataKeyAlgorithmVersion` from this app, keeps it, every save path that now carries
/// it still validates, and the own-sample cleanup paths find an old (no key) and a new (keyed) sample
/// alike.
///
/// SIGNED host only (an unsigned host has no HealthKit entitlement). Each test needs the share grant
/// for its types and SKIPS without it: it never asks, because a permission sheet would hang an
/// unattended run. The report for #466 says how the throwaway simulator was granted.
@MainActor
final class HealthAlgorithmVersionHealthStoreTests: XCTestCase {
    private let store = HKHealthStore()
    private var cleanup: [HKObject] = []
    /// Two days back, so no daily credit or "today" rule of the writers is touched.
    private let t0 = Calendar.current.startOfDay(for: Date()).addingTimeInterval(-2 * 86_400 + 10 * 3600)
    private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }

    override func tearDown() async throws {
        if !cleanup.isEmpty { try? await store.delete(cleanup) }
        cleanup = []
        try await super.tearDown()
    }

    private func requireSharing(_ types: [HKObjectType]) throws {
        guard HKHealthStore.isHealthDataAvailable() else { throw XCTSkip("HealthKit is not available here") }
        let missing = types.filter { store.authorizationStatus(for: $0) != .sharingAuthorized }
        if !missing.isEmpty {
            throw XCTSkip("Health sharing not granted to the test host for "
                          + missing.map(\.identifier).joined(separator: ", ") + " (signed host, granted simulator only)")
        }
    }

    private func samples(_ type: HKSampleType, _ predicate: NSPredicate) async throws -> [HKSample] {
        try await withCheckedThrowingContinuation { cont in
            let query = HKSampleQuery(sampleType: type, predicate: predicate, limit: HKObjectQueryNoLimit,
                                      sortDescriptors: nil) { _, samples, error in
                if let error, (error as? HKError)?.code != .errorNoData { cont.resume(throwing: error) }
                else { cont.resume(returning: samples ?? []) }
            }
            store.execute(query)
        }
    }

    /// The app's own samples of `type` inside `[start, end]`.
    private func own(_ type: HKSampleType, from start: Date, to end: Date) async throws -> [HKSample] {
        try await samples(type, NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: .default()),
            HKQuery.predicateForSamples(withStart: start, end: end, options: []),
        ]))
    }

    private func byUUID(_ type: HKSampleType, _ ids: [UUID]) async throws -> [HKSample] {
        try await samples(type, HKQuery.predicateForObjects(with: Set(ids)))
    }

    private func assertVersion(_ sample: HKObject?, _ algorithm: HealthAlgorithmVersion, _ what: String,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard let sample else { return XCTFail("\(what): not found in Health", file: file, line: line) }
        let value = sample.metadata?[HKMetadataKeyAlgorithmVersion]
        XCTAssertNotNil(value, "\(what): Health kept the algorithm version", file: file, line: line)
        XCTAssertFalse(value is String, "\(what): an integer, never a String", file: file, line: line)
        XCTAssertEqual((value as? NSNumber)?.intValue, algorithm.version, "\(what)", file: file, line: line)
    }

    // MARK: 118d — the key round-trips

    func testAKeyedSampleIsSavedAndReadBackWithItsKey() async throws {
        let distance = HKQuantityType(.distanceWalkingRunning)
        try requireSharing([distance])
        let sample = try XCTUnwrap(HealthKitWriter.quantitySample(
            QuantitySample(kind: .distance, start: at(0), end: at(600), value: 812), device: nil))
        try await store.save(sample)
        cleanup.append(sample)

        let read = try await byUUID(distance, [sample.uuid])
        XCTAssertEqual(read.count, 1, "the saved sample is in Health")
        assertVersion(read.first, .distanceEstimate, "distance estimate")
        XCTAssertEqual(read.first?.metadata?["OpenCircuitDistanceSource"] as? String, "steps×stride-estimate",
                       "the existing keys stay beside it")

        // A later migration can find the samples by the key itself.
        let byKey = try await samples(distance, NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(withMetadataKey: HKMetadataKeyAlgorithmVersion,
                                        allowedValues: [HealthAlgorithmVersion.distanceEstimate.metadataValue]),
            HKQuery.predicateForSamples(withStart: at(0), end: at(600), options: []),
        ]))
        XCTAssertEqual(byKey.map(\.uuid), [sample.uuid])
    }

    // MARK: 118d — every save path that now carries the key still validates

    func testTheWritersOwnSavesAreAcceptedWithTheKey() async throws {
        let basal = HKQuantityType(.basalEnergyBurned)
        let active = HKQuantityType(.activeEnergyBurned)
        let resting = HKQuantityType(.restingHeartRate)
        let sleep = HKCategoryType(.sleepAnalysis)
        try requireSharing([basal, active, resting, sleep, HKQuantityType(.heartRate)])
        let writer = HealthKitWriter()

        // `store.save(_:)` of one sample: the hourly basal energy, through the writer itself.
        try await writer.writePassiveCalories(profile: UserProfile(age: 40, weightKg: 70, heightCm: 175, sex: .male),
                                              date: at(0))
        let basalSaved = try await own(basal, from: at(0), to: at(3600))
        cleanup += basalSaved
        XCTAssertEqual(basalSaved.count, 1)
        assertVersion(basalSaved.first, .basalEnergy, "basal energy (writePassiveCalories)")

        // A batch save: the active-energy estimate.
        let activeSample = try XCTUnwrap(HealthKitWriter.activeEnergySample(kcal: 31, start: at(3600), end: at(7200)))
        try await store.save([activeSample])
        cleanup.append(activeSample)
        assertVersion(try await byUUID(active, [activeSample.uuid]).first, .activeEnergy, "active energy (batch save)")

        // The derived resting HR, through the writer.
        let restingID = try await writer.writeRestingHR(bpm: 54, day: Calendar.current.startOfDay(for: t0))
        let restingSaved = try await byUUID(resting, [restingID])
        cleanup += restingSaved
        assertVersion(restingSaved.first, .restingHeartRate, "resting HR (writeRestingHR)")

        // A ring night, through the writer's own sleep write (no ownership log on this host: the ring's).
        let night = [SleepSegment(start: at(4 * 3600), end: at(6 * 3600), stage: .inBed),
                     SleepSegment(start: at(4 * 3600), end: at(5 * 3600), stage: .asleepCore),
                     SleepSegment(start: at(5 * 3600), end: at(6 * 3600), stage: .asleepDeep)]
        let sleepIDs = try await writer.writeReturningSleepUUIDs(night).compactMap(UUID.init(uuidString:))
        let sleepSaved = try await byUUID(sleep, sleepIDs)
        cleanup += sleepSaved
        XCTAssertEqual(sleepSaved.count, night.count)
        for sample in sleepSaved { assertVersion(sample, .sleepStaging, "ring night (writeReturningSleepUUIDs)") }
    }

    func testTheBloodPressureCorrelationIsAcceptedWithTheKey() async throws {
        let systolic = HKQuantityType(.bloodPressureSystolic)
        try requireSharing([systolic, HKQuantityType(.bloodPressureDiastolic)])
        let when = at(9 * 3600)
        let saved = await HealthKitWriter().writeBPEstimate(sbp: 118, dbp: 76, at: when)
        XCTAssertTrue(saved, "the correlation, its members and their metadata validate")
        let correlations = try await samples(HKCorrelationType(.bloodPressure), NSCompoundPredicate(andPredicateWithSubpredicates: [
            HKQuery.predicateForObjects(from: .default()),
            HKQuery.predicateForSamples(withStart: when.addingTimeInterval(-1), end: when.addingTimeInterval(1), options: []),
        ]))
        cleanup += correlations
        let correlation = try XCTUnwrap(correlations.first as? HKCorrelation)
        assertVersion(correlation, .bloodPressure, "blood pressure correlation")
        for member in correlation.objects { assertVersion(member, .bloodPressure, "blood pressure member") }
    }

    func testCardioRecoveryAndVO2MaxAreAcceptedWithTheKey() async throws {
        let recovery = HeartRateRecoveryHealthWriter.cardioRecoveryType
        try requireSharing([recovery, VO2MaxHealthWriter.vo2MaxType, HKQuantityType(.heartRate)])
        let status = await HeartRateRecoveryHealthWriter().saveCardioRecovery(24, at: at(10 * 3600), timeline: .ringConn)
        XCTAssertEqual(status, .saved)
        let recoverySaved = try await own(recovery, from: at(10 * 3600 - 1), to: at(10 * 3600 + 1))
        cleanup += recoverySaved
        assertVersion(recoverySaved.first, .cardioRecovery, "Cardio Recovery (saveCardioRecovery)")

        // VO2 max with the writer's own metadata (its test type is required by HealthKit's validation).
        let vo2 = HKQuantitySample(type: VO2MaxHealthWriter.vo2MaxType,
                                   quantity: HKQuantity(unit: VO2MaxHealthWriter.unit, doubleValue: 44),
                                   start: at(11 * 3600), end: at(11 * 3600),
                                   metadata: HealthAlgorithmVersion.vo2Max.tagging([
                                       HKMetadataKeyVO2MaxTestType: HKVO2MaxTestType.predictionSubMaxExercise.rawValue,
                                       HKMetadataKeyWasUserEntered: false,
                                       VO2MaxHealthWriter.methodMetadataKey: VO2MaxHealthWriter.methodMetadataValue,
                                   ]))
        try await store.save(vo2)
        cleanup.append(vo2)
        assertVersion(try await byUUID(VO2MaxHealthWriter.vo2MaxType, [vo2.uuid]).first, .vo2Max, "VO2 max")
    }

    func testIndoorRunSpeedAndStrideAreAcceptedWithTheKey() async throws {
        let speed = IndoorRunHealthWriter.runningSpeedType
        let stride = IndoorRunHealthWriter.runningStrideLengthType
        try requireSharing([speed, stride, HKQuantityType(.heartRate)])
        let minutes = [IndoorRunMinuteSample(start: at(12 * 3600), end: at(12 * 3600 + 60), speed: 2.8, strideLength: 1.1)]
        let status = await IndoorRunHealthWriter().saveRunningMetrics(minutes, estimated: true, timeline: .ringConn)
        XCTAssertEqual(status, .saved)
        for type in [speed, stride] {
            let saved = try await own(type, from: at(12 * 3600), to: at(12 * 3600 + 60))
            cleanup += saved
            assertVersion(saved.first, .indoorRunSpeedAndStride, type.identifier)
        }
    }

    /// The workout builder path: a real `HKWorkoutBuilder` through the strap's own save, with
    /// OpenCircuit's energy estimate and a GPS ride's distance (cycling, so no daily walk/run credit).
    func testAWorkoutBuildersSamplesAreAcceptedWithTheKey() async throws {
        let energy = HKQuantityType(.activeEnergyBurned)
        let cycling = HKQuantityType(.distanceCycling)
        try requireSharing([HKWorkoutType.workoutType(), HKSeriesType.workoutRoute(), energy, cycling,
                            HKQuantityType(.heartRate)])
        let start = at(13 * 3600)
        let route = Swift.stride(from: 0.0, through: 600, by: 2).map {
            CLLocation(coordinate: CLLocationCoordinate2D(latitude: 25.7 + $0 * 6 / 111_000, longitude: -80.2),
                       altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: start.addingTimeInterval($0))
        }
        let meters = zip(route, route.dropFirst()).reduce(0) { $0 + $1.1.distance(from: $1.0) }
        let summary = WorkoutSummary(sport: .cyclingOutdoor, startDate: start, endDate: start.addingTimeInterval(600),
                                     avgHR: 130, maxHR: 150, estimatedActiveKcal: 95, zoneBreakdown: WorkoutZoneBreakdown(),
                                     distanceMeters: meters, hasRoute: true, hrSampleCount: 0)
        let write = StrapWorkoutWrite(summary: StrapWorkoutSummary(summary: summary, activeSeconds: 600, pauses: [], gaps: []),
                                      samples: [], route: route, timeline: .ringConn, routeLegStarts: [0])
        let committed = await StrapWorkoutHealthWriter().save(write)
        XCTAssertTrue(committed, "the workout commits with keyed samples")

        let workouts = try await own(HKWorkoutType.workoutType(), from: start, to: start.addingTimeInterval(600))
        let workout = try XCTUnwrap(workouts.first as? HKWorkout)
        let energySaved = try await samples(energy, HKQuery.predicateForObjects(from: workout))
        let distanceSaved = try await samples(cycling, HKQuery.predicateForObjects(from: workout))
        cleanup += energySaved + distanceSaved + workouts
        XCTAssertEqual(energySaved.count, 1)
        assertVersion(energySaved.first, .workoutActiveEnergy, "workout energy (builder)")
        XCTAssertFalse(distanceSaved.isEmpty)
        for sample in distanceSaved { assertVersion(sample, .workoutGPSDistance, "GPS distance (builder)") }
    }

    // MARK: 118e — own-sample cleanup finds old (no key) and new (keyed) samples alike

    /// `HealthKitIndoorRunSamples.estimatedSamples` is the one path that matches samples by metadata
    /// (`OpenCircuitEstimated = true`); `replaceEstimate` deletes what it finds.
    func testTheIndoorEstimateCleanupFindsOldAndKeyedSamplesAlike() async throws {
        let distance = HKQuantityType(.distanceWalkingRunning)
        try requireSharing([distance])
        let span = DateInterval(start: at(14 * 3600), duration: 1800)
        // Both strictly inside the span: the predicate's `.strictEndDate` leaves out a sample that ends
        // exactly at the span's end, keyed or not, so the edge is kept out of this comparison.
        let old = HKQuantitySample(type: distance, quantity: HKQuantity(unit: .meter(), doubleValue: 1200),
                                   start: span.start, end: span.start.addingTimeInterval(900),
                                   metadata: [HKMetadataKeyWasUserEntered: false, IndoorRunMetadata.estimatedKey: true])
        let keyed = HKQuantitySample(type: distance, quantity: HKQuantity(unit: .meter(), doubleValue: 1300),
                                     start: span.start.addingTimeInterval(900), end: span.end.addingTimeInterval(-60),
                                     metadata: HealthAlgorithmVersion.indoorDistanceMetadata(typed: false))
        try await store.save([old, keyed])
        cleanup += [old, keyed]

        let indoor = HealthKitIndoorRunSamples()
        let found = try await indoor.estimatedSamples(of: distance, in: span)
        XCTAssertEqual(Set(found.map(\.uuid)), [old.uuid, keyed.uuid], "both the old and the keyed estimate are found")
        try await indoor.delete(found)
        let left = try await byUUID(distance, [old.uuid, keyed.uuid])
        XCTAssertTrue(left.isEmpty, "both are deleted")
    }

    /// The resting-HR replace path deletes by the UUID it recorded: an old (no key) and a keyed sample alike.
    func testTheRestingHRDeleteRemovesOldAndKeyedSamplesAlike() async throws {
        let resting = HKQuantityType(.restingHeartRate)
        try requireSharing([resting, HKQuantityType(.heartRate)])
        let writer = HealthKitWriter()
        let day = Calendar.current.startOfDay(for: t0).addingTimeInterval(-86_400)
        let old = HKQuantitySample(type: resting, quantity: HKQuantity(unit: HealthKitWriter.unit(for: .restingHeartRate), doubleValue: 57),
                                   start: day, end: day, metadata: nil)
        try await store.save(old)
        cleanup.append(old)
        let keyedID = try await writer.writeRestingHR(bpm: 56, day: day)
        let keyed = try await byUUID(resting, [keyedID])
        cleanup += keyed
        assertVersion(keyed.first, .restingHeartRate, "keyed resting HR")

        try await writer.deleteRestingHR(uuid: old.uuid)
        try await writer.deleteRestingHR(uuid: keyedID)
        let left = try await byUUID(resting, [old.uuid, keyedID])
        XCTAssertTrue(left.isEmpty, "both are deleted")
    }
}
