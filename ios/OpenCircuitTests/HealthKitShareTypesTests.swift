import HealthKit
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

@MainActor
final class HealthKitShareTypesTests: XCTestCase {
    /// Correlation types (blood pressure) are NOT authorizable: putting one in the `toShare`
    /// set of `requestAuthorization`/`statusForAuthorizationRequest` raises the same
    /// uncatchable NSInvalidArgumentException as #110 — it crashed the app whenever the auth
    /// path ran after PR #121 added it (e.g. right after the user revoked Health access in the
    /// Health app, when the auth-recovery path re-requests). BP auth rides on the two
    /// constituent quantity types instead; guard against the correlation type creeping back.
    func testAuthTypeSetContainsNoCorrelationTypes() {
        let types = HealthKitWriter().allTypes
        XCTAssertFalse(types.contains { $0 is HKCorrelationType },
                       "correlation types must never enter the HealthKit auth set")
        XCTAssertTrue(types.contains(HKQuantityType(.bloodPressureSystolic)))
        XCTAssertTrue(types.contains(HKQuantityType(.bloodPressureDiastolic)))
    }

    // MARK: One authorization request (the build-50 workout permission loop)

    /// Workouts are WRITTEN and — since the strap-inbox decision (2026-12) — READ, both named by
    /// the ONE request. The read has exactly one consumer: `StrapDetectedWorkouts.healthHistory`
    /// dedupes the strap's own record of a workout ANOTHER app ran with the strap as its heart-rate
    /// source (Bevel), so the inbox never offers that workout back. Share permission alone hides
    /// other sources — Apple, on `HKHealthStore.authorizationStatus(for:)`: "If your app is given
    /// share permission but not read permission, you see only the data that your app has written to
    /// the store." — which is what kept that dedupe inert until now.
    ///
    /// Build 50's lesson is UNCHANGED and still pinned by the Kit's
    /// `HealthKitAuthorizationSurfaceTests`: the loop came from TWO requests disagreeing about the
    /// workout type's `toShare` membership, not from reading workouts. One request naming the type
    /// in both halves is a different operation — and an UNVERIFIED one on device until the owner's
    /// upgrade test; the failure tells (the Workouts WRITE grant reverting to not-determined, or
    /// the sheet returning on every launch) are in `HealthKitWriter.authorizationReadTypes`.
    func testWorkoutTypeIsSharedAndReadByTheOneRequest() {
        let writer = HealthKitWriter()
        XCTAssertTrue(writer.allTypes.contains(HKWorkoutType.workoutType()),
                      "workouts are written — the share half must keep naming the type")
        XCTAssertTrue(writer.authorizationReadTypes.contains(HKObjectType.workoutType()),
                      "the strap inbox dedupes against OTHER apps' workouts, which share permission "
                      + "alone cannot see. The read lives in the one request's read half — if it "
                      + "ever has to go, remove it HERE, never by adding a second request.")
    }

    /// VO₂ max (#232) is shared through its OWN lazy request (`VO2MaxHealthWriter`), so it must
    /// appear in neither half of the main request: a type named by two requests is the build-50
    /// shape, and a type in `allTypes` would also make the #129 probe prompt every install at launch.
    func testVO2MaxStaysOutOfTheMainRequest() {
        let writer = HealthKitWriter()
        let vo2 = HKQuantityType(.vo2Max)
        XCTAssertFalse(writer.allTypes.contains(vo2),
                       "vo2Max is requested lazily by VO2MaxHealthWriter, never at launch")
        XCTAssertFalse(writer.authorizationReadTypes.contains(vo2),
                       "no type may be named by both authorization requests")
        XCTAssertEqual(VO2MaxHealthWriter.vo2MaxType, vo2)
    }

    /// Body mass (#284) is READ through its OWN lazy request (`HealthKitWeightReader`), so it must
    /// appear in neither half of the main request — same reasoning as `vo2Max` above.
    func testBodyMassStaysOutOfTheMainRequest() {
        let writer = HealthKitWriter()
        let mass = HKQuantityType(.bodyMass)
        XCTAssertFalse(writer.allTypes.contains(mass),
                       "bodyMass is requested lazily by HealthKitWeightReader, never at launch")
        XCTAssertFalse(writer.authorizationReadTypes.contains(mass),
                       "no type may be named by both authorization requests")
        XCTAssertEqual(HealthKitWeightReader.bodyMassType, mass)
    }

    /// The read half must stay clear of the same crash class the share half is pinned against.
    func testAuthorizationReadSetContainsNoCorrelationTypes() {
        XCTAssertFalse(HealthKitWriter().authorizationReadTypes.contains { $0 is HKCorrelationType },
                       "correlation types must never enter either half of the auth request")
    }

    /// The read set is exactly the share set minus the write-only GPS route series.
    ///
    /// The route is not excluded for SAFETY — `HKSeriesType` is a plain, readable `HKSampleType` —
    /// but because every route the app touches is its own: `WorkoutDeletion` collects a deleted
    /// workout's routes by association + our source, which the share grant covers, and nothing else
    /// queries the type. `HKWorkoutType` left this exclusion when the strap inbox's other-source
    /// dedupe got its read (`testWorkoutTypeIsSharedAndReadByTheOneRequest`).
    ///
    /// Pinned as an EQUALITY so a type added to `allTypes` cannot silently land in one half and not
    /// the other, and so a type added to the read half alone has to be argued for here.
    func testAuthorizationReadSetIsTheShareSetMinusTheWriteOnlyRouteSeries() {
        let writer = HealthKitWriter()
        var expected = Set<HKObjectType>()
        for type in writer.allTypes where !(type is HKSeriesType) {
            expected.insert(type)
        }
        XCTAssertEqual(writer.authorizationReadTypes, expected)
        XCTAssertFalse(writer.authorizationReadTypes.contains(HKSeriesType.workoutRoute()),
                       "routes are write-only — inserted by the builder, read back only via our own "
                       + "source under the share grant (WorkoutDeletion)")
        XCTAssertTrue(writer.allTypes.contains(HKSeriesType.workoutRoute()),
                      "…but they ARE written, so the share half must keep naming the type")
    }

    /// The upgrade path for the workout-read addition: an install that authorized under the
    /// PREVIOUS sets (workout read absent) is re-prompted by the #129 reconcile exactly once —
    /// not on every launch — and a fresh install, or one that already answered the current sheet,
    /// is never reconciled at all.
    ///
    /// `HKHealthStore` is not mockable and the simulator reports every type `.notDetermined`
    /// (see the Kit's `HealthKitAuthorizationSurfaceTests` header), so no runtime test can watch
    /// the real sheet. What CAN be pinned is the decision chain the reconcile is built from,
    /// over the REAL production sets:
    ///   • the old→new request delta is EXACTLY `HKObjectType.workoutType()` in the read half, so
    ///     the one-time sheet carries one new row and nobody is asked for anything else;
    ///   • `ContentView.reconcileNewlyAuthorizableShareTypes` requests iff the probe says
    ///     `.shouldRequest`, and Apple defines that probe as prompting "if the same collections of
    ///     types are passed to requestAuthorization" (HKHealthStore.h) — i.e. it reports
    ///     `.shouldRequest` while something requested has never been asked, `.unnecessary` once
    ///     everything has.
    ///
    /// The model tracks asked-ness per (half, type) PAIR, not per type: a type answered for SHARE
    /// has not thereby been asked for READ. That is a deduction from build 50's own device — the
    /// READ sheet appeared for a type whose SHARE was already granted — and it is the load-bearing
    /// premise here, because the workout type itself stays in the share half throughout. If the OS
    /// actually tracked per TYPE, the probe would answer `.unnecessary` for upgraders and the
    /// reconcile would never fire: no loop, but also no sheet and no read grant (the dedupe would
    /// stay inert for existing installs — the benign failure). Which of the two the device does is
    /// the owner's upgrade checklist; this pins the shape the code is built for.
    func testUpgradeRePromptFiresOnceForAnInstallAuthorizedUnderTheOldSets() {
        let writer = HealthKitWriter()
        let share = Set(writer.allTypes.map { $0 as HKObjectType })

        // The previous build's halves: share unchanged, read = today's read minus the workout type.
        var oldRead = writer.authorizationReadTypes
        oldRead.remove(HKObjectType.workoutType())
        XCTAssertEqual(writer.authorizationReadTypes.subtracting(oldRead),
                       [HKObjectType.workoutType()],
                       "this upgrade must add exactly one read type — anything more widens the sheet")

        // Apple's documented probe semantics over the current sets, given which (half, type)
        // pairs the install's past sheets have covered.
        struct Ask: Hashable { let read: Bool; let type: HKObjectType }
        func answering(share: Set<HKObjectType>, read: Set<HKObjectType>) -> Set<Ask> {
            Set(share.map { Ask(read: false, type: $0) }).union(read.map { Ask(read: true, type: $0) })
        }
        let currentRequest = answering(share: share, read: writer.authorizationReadTypes)
        func shouldRequest(asked: Set<Ask>) -> Bool { !currentRequest.isSubset(of: asked) }

        // An install that answered the OLD sheet: every old pair asked, the workout READ pair not.
        var asked = answering(share: share, read: oldRead)
        var requests = 0
        for _ in 1...3 {   // three launches after the upgrade
            // ContentView.reconcileNewlyAuthorizableShareTypes: request iff the probe says so.
            if shouldRequest(asked: asked) {
                requests += 1
                // One request covers both halves; answering it (allow OR decline) marks every
                // named pair asked. READ grants stay invisible afterwards, but "asked" is what
                // the probe keys on.
                asked.formUnion(currentRequest)
            }
        }
        XCTAssertEqual(requests, 1, "one sheet on the first launch after the upgrade, then quiet")

        // A fresh install that answered the CURRENT sheet is never reconciled.
        XCTAssertFalse(shouldRequest(asked: currentRequest),
                       "an install with nothing unasked must never see the reconcile fire")
    }

    /// Apple Exercise Time is an Apple-COMPUTED Activity-ring metric and is NOT third-party
    /// shareable. Listing it in HealthKit's auth `toShare` set raises an Obj-C
    /// NSInvalidArgumentException (-[HKHealthStore _throwIfAuthorizationDisallowedForSharing:])
    /// that crashed the app on first Health authorization (TestFlight #110). It must therefore
    /// have no writable quantity type, which excludes it from both the auth request and the
    /// write path. Guard against it silently creeping back in.
    func testExerciseMinutesHasNoWritableHealthKitType() {
        XCTAssertNil(HealthKitWriter.quantityType(for: .exerciseMinutes))
    }

    /// #239: the strap's all-day stress is stored in the app only. Apple Health has no stress type
    /// (decision 15), so `.stress` maps to none and can't enter the auth request or a write.
    func testStressHasNoHealthKitType() {
        XCTAssertNil(HealthKitWriter.quantityType(for: .stress))
    }

    /// Decision 45: the strap's PAI is stored in the app only. Apple Health has no PAI type
    /// (decision 15), so `.pai` maps to none and can't enter the auth request or a write.
    func testPAIHasNoHealthKitType() {
        XCTAssertNil(HealthKitWriter.quantityType(for: .pai))
    }

    /// #239 added `MetricKind.stress` and decision 45 `MetricKind.pai`, and `allTypes` loops
    /// `MetricKind.allCases`. Pinned as an
    /// EQUALITY of identifiers, so a new kind can't silently add a type to the share request (which
    /// would put a fresh Health sheet in front of every existing install).
    func testTheShareTypeSetIsExactlyTheShippedOne() {
        let shipped: Set<String> = [
            HKQuantityTypeIdentifier.heartRate.rawValue,
            HKQuantityTypeIdentifier.restingHeartRate.rawValue,
            HKQuantityTypeIdentifier.heartRateVariabilitySDNN.rawValue,
            HKQuantityTypeIdentifier.oxygenSaturation.rawValue,
            HKQuantityTypeIdentifier.bodyTemperature.rawValue,
            HKQuantityTypeIdentifier.respiratoryRate.rawValue,
            HKQuantityTypeIdentifier.stepCount.rawValue,
            HKQuantityTypeIdentifier.activeEnergyBurned.rawValue,
            HKQuantityTypeIdentifier.distanceWalkingRunning.rawValue,
            HKQuantityTypeIdentifier.basalEnergyBurned.rawValue,
            HKQuantityTypeIdentifier.distanceCycling.rawValue,
            HKQuantityTypeIdentifier.heartRateRecoveryOneMinute.rawValue,   // decision 82e (#337)
            HKQuantityTypeIdentifier.bloodPressureSystolic.rawValue,
            HKQuantityTypeIdentifier.bloodPressureDiastolic.rawValue,
            HKCategoryTypeIdentifier.sleepAnalysis.rawValue,
            HKCategoryTypeIdentifier.menstrualFlow.rawValue,
            HKCategoryTypeIdentifier.headache.rawValue,
            HKWorkoutType.workoutType().identifier,
            HKSeriesType.workoutRoute().identifier,
        ]
        XCTAssertEqual(Set(HealthKitWriter().allTypes.map(\.identifier)), shipped)
        XCTAssertEqual(HealthKitWriter().allTypes.count, shipped.count)
    }

    /// Sanity: the genuinely writable ring metrics still map to a quantity type, so the fix
    /// above didn't over-broadly drop real Health writes.
    func testWritableMetricsStillMapToAType() {
        for kind in [MetricKind.heartRate, .restingHeartRate, .hrvSDNN, .spo2, .temperature,
                     .respiratoryRate, .steps, .activeEnergy, .distance] {
            XCTAssertNotNil(HealthKitWriter.quantityType(for: kind), "\(kind) should be writable")
        }
    }

    /// HealthKit requires HKMetadataKeyMenstrualCycleStart on EVERY menstrual-flow sample.
    /// Omitting it after day one throws an uncatchable NSInvalidArgumentException during sample
    /// construction, which caused the build 17–22 TestFlight crash loop on every foreground or
    /// background Health flush for testers who logged a multi-day period.
    func testMultiDayMenstrualFlowMarksEverySampleWithCycleStartMetadata() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_752_192_000) // 2025-07-11 00:00:00 UTC
        let end = calendar.date(byAdding: .day, value: 2, to: start)!

        let samples = HealthKitWriter.menstrualFlowSamples(
            start: start,
            end: end,
            flowLevelRaw: 2,
            today: end,
            calendar: calendar
        )

        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(
            samples.map { $0.metadata?[HKMetadataKeyMenstrualCycleStart] as? Bool },
            [true, false, false]
        )
    }

    /// The auto-extension cap has to actually reach the SAMPLE BUILDER, not just exist in
    /// `CyclePredictor`. The Kit suite pins the date math; this pins the wiring, which is the part
    /// that decides what really lands in the user's Health store.
    ///
    /// Reported 2026-08-24: an unended period kept mirroring "the following days as period days
    /// even after it has ended", one new sample per elapsed day, without bound.
    func testOpenPeriodStopsAddingDaysAtTheAutoExtendCap() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_752_192_000) // 2025-07-11 00:00:00 UTC
        let fortyDaysLater = calendar.date(byAdding: .day, value: 40, to: start)!

        let open = HealthKitWriter.menstrualFlowSamples(
            start: start, end: nil, flowLevelRaw: 2, today: fortyDaysLater, calendar: calendar)
        XCTAssertEqual(open.count, CyclePredictor.maxAutoExtendPeriodDays,
                       "an open period 40 days in must stop at the cap, not write 41 days")

        // Every sample still carries the cycle-start key — the cap must not disturb the metadata
        // contract that caused the build 17–22 crash loop.
        XCTAssertEqual(open.compactMap { $0.metadata?[HKMetadataKeyMenstrualCycleStart] as? Bool },
                       [true] + Array(repeating: false, count: open.count - 1))
    }

    /// The cap bounds AUTO-extension only. A period the user explicitly ended is their own
    /// statement and must be mirrored at whatever length they logged.
    func testExplicitlyEndedPeriodIsNotTruncatedByTheAutoExtendCap() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let start = Date(timeIntervalSince1970: 1_752_192_000) // 2025-07-11 00:00:00 UTC
        let end = calendar.date(byAdding: .day, value: 13, to: start)!   // 14 days, logged
        let later = calendar.date(byAdding: .day, value: 40, to: start)!

        let samples = HealthKitWriter.menstrualFlowSamples(
            start: start, end: end, flowLevelRaw: 2, today: later, calendar: calendar)
        XCTAssertEqual(samples.count, 14,
                       "a logged 14-day period must survive the cap intact")
    }

    // MARK: Headache log (headache-signals Phase 1)

    /// The user-logged headache mirrors to Apple Health as `HKCategoryTypeIdentifierHeadache`, so
    /// the type has to be in the auth set: a type absent from `toShare` is never granted, and every
    /// `save` of it then fails "not authorized" — silently, for the whole label series. It is a
    /// plain category type, so it also stays clear of the correlation-type trap guarded above.
    func testAuthTypeSetIncludesHeadache() {
        let types = HealthKitWriter().allTypes
        XCTAssertTrue(types.contains(HKCategoryType(.headache)))
    }

    /// The partial-grant / write-failure warnings name the denied types, so a headache the user
    /// turned off must read "Headache" — not the raw `HKCategoryTypeIdentifierHeadache` fallback.
    func testFriendlyNameForHeadache() {
        XCTAssertEqual(HealthKitWriter.friendlyName(for: HKCategoryType(.headache)), "Headache")
    }

    func testEnergyWritesCountAsFlushOutput() {
        var basal = HealthKitWriter.FlushResult()
        basal.passiveHours = 1
        XCTAssertTrue(basal.wroteAnything)

        var active = HealthKitWriter.FlushResult()
        active.activeKcal = 12.5
        XCTAssertTrue(active.wroteAnything)
    }

    func testWorkoutActiveKcalLedgerIsDayScopedAndAccumulates() {
        let suite = "HealthKitShareTypesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let day = Date(timeIntervalSince1970: 10_000)
        HealthKitWriter.recordWorkoutActiveKcal(80, day: day, defaults)
        HealthKitWriter.recordWorkoutActiveKcal(20, day: day.addingTimeInterval(60), defaults)

        XCTAssertEqual(defaults.double(forKey: HealthKitWriter.workoutActiveKcalKey), 100)

        HealthKitWriter.recordWorkoutActiveKcal(30, day: day.addingTimeInterval(86_400), defaults)
        XCTAssertEqual(defaults.double(forKey: HealthKitWriter.workoutActiveKcalKey), 30)
    }

    // MARK: Partial-grant share state (#132)

    /// A PARTIAL grant (heart rate on, other types off) must resolve to `.partial` with exactly the
    /// denied set — not the blanket "authorized" that silently drops those metrics.
    func testShareStatePartialListsDeniedTypes() {
        let types = HealthKitWriter().allTypes
        let spo2 = HKQuantityType(.oxygenSaturation)
        let temp = HKQuantityType(.bodyTemperature)
        let state = HealthKitWriter.resolveShareState(authorizableTypes: types) { type in
            (type.isEqual(spo2) || type.isEqual(temp)) ? .sharingDenied : .sharingAuthorized
        }
        guard case .partial(let denied) = state else {
            return XCTFail("expected .partial, got \(state)")
        }
        XCTAssertEqual(Set(denied), [spo2, temp])
    }

    func testShareStateAuthorizedWhenAllGranted() {
        let types = HealthKitWriter().allTypes
        let state = HealthKitWriter.resolveShareState(authorizableTypes: types) { _ in .sharingAuthorized }
        XCTAssertEqual(state, .authorized)
    }

    /// Heart rate itself not granted ⇒ unauthorized regardless of the rest (mirrors isShareAuthorized).
    func testShareStateUnauthorizedWhenHeartRateNotGranted() {
        let types = HealthKitWriter().allTypes
        let state = HealthKitWriter.resolveShareState(authorizableTypes: types) { type in
            type.isEqual(HKQuantityType(.heartRate)) ? .notDetermined : .sharingAuthorized
        }
        XCTAssertEqual(state, .unauthorized)
    }

    /// Friendly names map through MetricKind, collapse both BP constituents to one label, and sort.
    func testFriendlyNamesMapAndDedupe() {
        let names = HealthKitWriter.friendlyNames(for: [
            HKQuantityType(.oxygenSaturation),
            HKQuantityType(.bodyTemperature),
            HKQuantityType(.bloodPressureSystolic),
            HKQuantityType(.bloodPressureDiastolic),   // collapses with systolic → one "Blood Pressure"
            HKCategoryType(.sleepAnalysis),
        ])
        XCTAssertEqual(names, ["Blood Pressure", "Skin Temp", "Sleep", "SpO₂"])
    }

    // MARK: Persisted per-metric write-failure map (#135)

    /// The failure map stamps failed metrics, clears a metric on its next successful write, and
    /// keeps "nothing pending" (empty map) distinct from "writes failing".
    func testWriteFailureMapPersistsAndClearsPerMetric() {
        let suite = "HealthKitShareTypesTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertTrue(HealthKitWriter.healthWriteFailures(defaults).isEmpty)

        // SpO₂ + Sleep fail this pass; HR wrote fine.
        HealthKitWriter.recordFlushOutcome(written: [.heartRate], failed: [.spo2, .sleep],
                                           now: Date(timeIntervalSince1970: 1000), defaults)
        XCTAssertEqual(Set(HealthKitWriter.healthWriteFailures(defaults).keys), [.spo2, .sleep])

        // Next pass: SpO₂ recovers (a later success wins), Sleep still failing → only Sleep remains.
        HealthKitWriter.recordFlushOutcome(written: [.spo2], failed: [.sleep],
                                           now: Date(timeIntervalSince1970: 2000), defaults)
        XCTAssertEqual(Set(HealthKitWriter.healthWriteFailures(defaults).keys), [.sleep])

        // Sleep recovers → map empties (back to a clean "nothing failing" state).
        HealthKitWriter.recordFlushOutcome(written: [.sleep], failed: [],
                                           now: Date(timeIntervalSince1970: 3000), defaults)
        XCTAssertTrue(HealthKitWriter.healthWriteFailures(defaults).isEmpty)
    }

    /// A FlushResult with a failure but no writes is still NOT "wrote anything" — the UI must be able
    /// to tell an idle store (no failures) from a failing one.
    func testFlushResultFailuresDefaultEmptyAndDoNotCountAsWrite() {
        var r = HealthKitWriter.FlushResult()
        XCTAssertTrue(r.failures.isEmpty)
        XCTAssertFalse(r.wroteAnything)
        r.failures = [.sleep]
        XCTAssertFalse(r.wroteAnything)
    }

    /// Distance is DERIVED from step rows and rides their single watermark, so it must only write
    /// when steps saved — else a granted distance re-derives + re-writes every flush while the rows
    /// stay pending and HealthKit sums the duplicate (~N× inflation). Guards that regression.
    func testDistanceOnlyWritesWhenStepsSucceeded() {
        // Steps failed → distance must NOT write/commit, regardless of distance's own status.
        XCTAssertFalse(HealthKitWriter.distanceMayWrite(stepsFailed: true, distanceFailed: false))
        XCTAssertFalse(HealthKitWriter.distanceMayWrite(stepsFailed: true, distanceFailed: true))
        // Steps ok + distance denied → skip distance (deferred with the rows).
        XCTAssertFalse(HealthKitWriter.distanceMayWrite(stepsFailed: false, distanceFailed: true))
        // Both ok → distance writes.
        XCTAssertTrue(HealthKitWriter.distanceMayWrite(stepsFailed: false, distanceFailed: false))
    }

    func testDailyActiveEnergyNetsWorkoutCaloriesFromChosenDailyEstimate() {
        // HR channel dominates → credit nets the HR-derived daily estimate.
        XCTAssertEqual(
            HealthKitWriter.netDailyActiveKcalEstimate(hrKcal: 300, stepKcal: 80, workoutActiveKcal: 125),
            175,
            accuracy: 0.001
        )
        // HR channel dominates but the workout kcal exceeds it → clamp at 0 (never negative).
        XCTAssertEqual(
            HealthKitWriter.netDailyActiveKcalEstimate(hrKcal: 100, stepKcal: 80, workoutActiveKcal: 125),
            0,
            accuracy: 0.001
        )
        // Step channel dominates (indoor/treadmill: steps counted, HR sparse) → credit STILL nets
        // the step-derived estimate. The old "HR side only" netting left this double-counted.
        XCTAssertEqual(
            HealthKitWriter.netDailyActiveKcalEstimate(hrKcal: 50, stepKcal: 200, workoutActiveKcal: 120),
            80,
            accuracy: 0.001
        )
        // No workout → the plain daily estimate (larger of the two channels) passes through.
        XCTAssertEqual(
            HealthKitWriter.netDailyActiveKcalEstimate(hrKcal: 90, stepKcal: 140, workoutActiveKcal: 0),
            140,
            accuracy: 0.001
        )
    }

    // MARK: Active-energy sample windows (tester 2026-07-27: "300 calories at 12am")

    /// Every active-energy delta used to be stamped `[startOfDay, startOfDay + 1h]`, so Apple
    /// Health apportioned the whole day's active burn into the midnight bar. The sample must now
    /// carry the window the energy actually accrued in, verbatim — no re-anchoring, no fixed width.
    func testActiveEnergySampleCarriesItsWindowVerbatim() throws {
        let start = Date(timeIntervalSince1970: 1_785_027_000)
        let end = start.addingTimeInterval(37 * 60)
        let sample = try XCTUnwrap(HealthKitWriter.activeEnergySample(kcal: 42.5, start: start, end: end))
        XCTAssertEqual(sample.startDate, start)
        XCTAssertEqual(sample.endDate, end)
        XCTAssertNotEqual(sample.endDate, start.addingTimeInterval(3600),
                          "the hardcoded 1-hour window must not come back")
        XCTAssertEqual(sample.quantity.doubleValue(for: .kilocalorie()), 42.5, accuracy: 0.001)
        XCTAssertEqual(sample.quantityType, HKQuantityType(.activeEnergyBurned))
    }

    /// The sample stays labelled a derived ESTIMATE — it is a Keytel/steps model, not a ring reading.
    func testActiveEnergySampleKeepsItsEstimateMetadata() {
        let start = Date(timeIntervalSince1970: 1_785_027_000)
        let sample = HealthKitWriter.activeEnergySample(kcal: 10, start: start,
                                                        end: start.addingTimeInterval(600))
        XCTAssertEqual(sample?.metadata?[HealthKitWriter.activeEnergyEstimateMetadataKey] as? Bool, true)
        XCTAssertEqual(sample?.metadata?[HKMetadataKeyWasUserEntered] as? Bool, false)
    }

    /// HKHealthStore.save REJECTS `end < start`, and a throw inside `flushActiveCalories` leaves the
    /// kcal watermark AND the window anchor unadvanced — active energy would then fail on every
    /// later flush until wall-clock passed the anchor. Refuse to build the sample instead.
    func testActiveEnergySampleRefusesInvalidInputs() {
        let start = Date(timeIntervalSince1970: 1_785_027_000)
        XCTAssertNil(HealthKitWriter.activeEnergySample(kcal: 0, start: start,
                                                        end: start.addingTimeInterval(600)),
                     "zero kcal must not produce a sample")
        XCTAssertNil(HealthKitWriter.activeEnergySample(kcal: -5, start: start,
                                                        end: start.addingTimeInterval(600)),
                     "negative kcal must not produce a sample")
        XCTAssertNil(HealthKitWriter.activeEnergySample(kcal: 10, start: start, end: start),
                     "zero-width window must not produce a sample")
        XCTAssertNil(HealthKitWriter.activeEnergySample(kcal: 10, start: start,
                                                        end: start.addingTimeInterval(-60)),
                     "inverted window must not produce a sample")
    }

    /// End-to-end on the seam the flush actually uses: the Kit resolves the window, the app target
    /// stamps it. Pins the reported symptom — nothing lands in the midnight hour on a normal day.
    func testResolvedWindowForAWakeCatchUpFlushNeverTouchesMidnight() throws {
        let dayStart = Date(timeIntervalSince1970: 1_785_000_000)
        let wake = dayStart.addingTimeInterval(7.5 * 3600)
        let now = dayStart.addingTimeInterval(9 * 3600)
        let window = try XCTUnwrap(ActiveEnergyWindow.resolve(anchor: nil, notBefore: wake,
                                                              now: now, dayStart: dayStart))
        let sample = try XCTUnwrap(HealthKitWriter.activeEnergySample(kcal: 300,
                                                                      start: window.start,
                                                                      end: window.end))
        XCTAssertEqual(sample.startDate, wake)
        XCTAssertGreaterThan(sample.startDate, dayStart.addingTimeInterval(3600),
                             "no active energy may be attributed to the 00:00–01:00 bar")
    }
}

/// `HealthKitWriter.beginActiveEnergyDay` — the day-rollover reset.
///
/// Five independent review lenses found the same blocker here before release: stamping only the
/// day marker on a flush that writes nothing left YESTERDAY's `writtenKcal` in place, so the next
/// flush seeded every one of today's buckets as already paid and Apple Health stayed silent for
/// the rest of the day. That is the very symptom the attribution change exists to fix.
@MainActor
final class ActiveEnergyDayRolloverTests: XCTestCase {

    private var defaults: UserDefaults!
    private let suite = "ActiveEnergyDayRolloverTests"

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        UserDefaults.standard.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "America/New_York")!
        return c
    }

    private func day(_ offsetDays: Int) -> Date {
        cal.startOfDay(for: Date(timeIntervalSince1970: 1_753_660_800)
            .addingTimeInterval(Double(offsetDays) * 86_400))
    }

    /// THE regression. Yesterday ended at 450 kcal; today's first flush writes nothing (a sub-gate
    /// morning). The reset must already be persisted, so the SECOND flush still sees a clean day.
    func testRolloverResetSurvivesAFlushThatWritesNothing() {
        defaults.set(day(0).timeIntervalSince1970, forKey: HealthKitWriter.activeDayKey)
        defaults.set(450.0, forKey: HealthKitWriter.activeWrittenKey)
        defaults.set([10.0, 20.0], forKey: HealthKitWriter.activeBucketKcalKey)
        defaults.set(day(0).timeIntervalSince1970, forKey: HealthKitWriter.activeBucketSeedDayKey)
        defaults.set(450.0, forKey: HealthKitWriter.activeSavedKey)
        defaults.set("America/New_York", forKey: HealthKitWriter.activeDayTZKey)

        let first = HealthKitWriter.beginActiveEnergyDay(defaults, today: day(1), calendar: cal,
                                                         timeZoneID: "America/New_York")
        XCTAssertTrue(first.isNewDay)
        XCTAssertEqual(first.written, 0)

        // No write happens. The next flush must NOT see yesterday's 450.
        let second = HealthKitWriter.beginActiveEnergyDay(defaults, today: day(1), calendar: cal,
                                                          timeZoneID: "America/New_York")
        XCTAssertFalse(second.isNewDay)
        XCTAssertEqual(second.written, 0, "yesterday's total must not survive into today")
        XCTAssertNil(defaults.array(forKey: HealthKitWriter.activeBucketKcalKey))
        XCTAssertNil(defaults.object(forKey: HealthKitWriter.activeBucketSeedDayKey))
        XCTAssertEqual(defaults.double(forKey: HealthKitWriter.activeSavedKey), 0)
    }

    func testSameDayFlushPreservesEverything() {
        defaults.set(day(1).timeIntervalSince1970, forKey: HealthKitWriter.activeDayKey)
        defaults.set(120.0, forKey: HealthKitWriter.activeWrittenKey)
        defaults.set([10.0, 20.0], forKey: HealthKitWriter.activeBucketKcalKey)
        defaults.set("America/New_York", forKey: HealthKitWriter.activeDayTZKey)

        let state = HealthKitWriter.beginActiveEnergyDay(defaults, today: day(1), calendar: cal,
                                                         timeZoneID: "America/New_York")
        XCTAssertFalse(state.isNewDay)
        XCTAssertEqual(state.written, 120)
        XCTAssertEqual(defaults.array(forKey: HealthKitWriter.activeBucketKcalKey) as? [Double],
                       [10.0, 20.0])
    }

    /// Flying west makes `startOfDay` map the stored marker onto the previous calendar day, so the
    /// rollover test fires MID-DAY over a day Health already holds writes for. Resetting there
    /// would re-pay the whole morning, and `activeEnergyBurned` SUMS — it could never be undone.
    func testTravellingWestIsNotTreatedAsANewDay() {
        var london = Calendar(identifier: .gregorian)
        london.timeZone = TimeZone(identifier: "Europe/London")!
        let londonMidnight = london.startOfDay(for: Date(timeIntervalSince1970: 1_753_660_800))

        defaults.set(londonMidnight.timeIntervalSince1970, forKey: HealthKitWriter.activeDayKey)
        defaults.set(601.0, forKey: HealthKitWriter.activeWrittenKey)
        defaults.set(601.0, forKey: HealthKitWriter.activeSavedKey)
        defaults.set("Europe/London", forKey: HealthKitWriter.activeDayTZKey)
        defaults.set(londonMidnight.timeIntervalSince1970,
                     forKey: HealthKitWriter.activeBucketSeedDayKey)

        var newYork = Calendar(identifier: .gregorian)
        newYork.timeZone = TimeZone(identifier: "America/New_York")!
        let nyToday = newYork.startOfDay(for: londonMidnight.addingTimeInterval(14 * 3600))

        let state = HealthKitWriter.beginActiveEnergyDay(defaults, today: nyToday,
                                                         calendar: newYork,
                                                         timeZoneID: "America/New_York")
        XCTAssertFalse(state.isNewDay, "a time-zone change is travel, not a rollover")
        XCTAssertEqual(state.written, 601)
        XCTAssertEqual(defaults.double(forKey: HealthKitWriter.activeSavedKey), 601)
        XCTAssertNil(defaults.object(forKey: HealthKitWriter.activeBucketSeedDayKey),
                     "marks must be re-seeded onto the new day grid")
    }

    func testFirstEverRunResetsCleanly() {
        let state = HealthKitWriter.beginActiveEnergyDay(defaults, today: day(1), calendar: cal,
                                                         timeZoneID: "America/New_York")
        XCTAssertTrue(state.isNewDay)
        XCTAssertEqual(state.written, 0)
    }
}
