import HealthKit
import SwiftData
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

// Decision 126 (#498): a night's old copy that could not be deleted is still owed.
//
// `mirrorSettledNight` writes a night's new staging, then deletes the old copy. A delete that threw was
// swallowed and the signature recorded, so nothing retried it until the staging changed again. These
// tests drive the write-then-clean step (`HealthKitWriter.writeNightThenClean`) and the retry
// (`retryOwedNightCleans`) with their HealthKit effects passed in, against a stand-in for Apple Health
// holding this app's sleep samples, in the order `flushToHealth` runs them (the night, then the retry).
// The production call sites are pinned by a source scan at the end. Every time, key and id is synthetic.

private let oMidnight: TimeInterval = 1_789_862_400          // 2026-09-20T00:00:00Z
private let oNow = Date(timeIntervalSince1970: oMidnight + 12 * 3600)
/// Local hour `h` of the test day (fixed zone); negative is the evening before.
private func hour(_ h: Double) -> Date { Calendar.current.startOfDay(for: oNow).addingTimeInterval(h * 3600) }
private func span(_ from: Double, _ to: Double) -> DateInterval { DateInterval(start: hour(from), end: hour(to)) }
private func seg(_ from: Double, _ to: Double, _ stage: SleepStage) -> SleepSegment {
    SleepSegment(start: hour(from), end: hour(to), stage: stage)
}

/// The error a delete throws here: HealthKit's "database inaccessible" (what a locked phone would give;
/// that a locked phone is the cause is NOT known, which is why 126g logs the code).
private let inaccessible = NSError(domain: HKErrorDomain, code: HKError.Code.errorDatabaseInaccessible.rawValue)

/// The night first written: in bed 23:00–07:00.
private let firstStaging = [seg(-1, 7, .inBed), seg(-1, 2, .asleepCore), seg(2, 4, .asleepDeep), seg(4, 7, .asleepREM)]
/// The same night re-staged (a later, fuller morning re-stage): same span, different stages.
private let reStaged = [seg(-1, 7, .inBed), seg(-1, 1, .asleepCore), seg(1, 3, .asleepDeep), seg(3, 7, .asleepREM)]
/// A third staging of it.
private let thirdStaging = [seg(-1, 7, .inBed), seg(-1, 3, .asleepCore), seg(3, 5, .asleepDeep), seg(5, 7, .asleepREM)]

/// This app's sleep samples in a stand-in for Apple Health.
private final class FakeSleepHealth {
    struct Sample: Equatable { let id: String; let interval: DateInterval }
    var samples: [Sample] = []
    private var next = 0

    func add(_ interval: DateInterval) -> String {
        next += 1
        let id = UUID().uuidString
        samples.append(Sample(id: id, interval: interval))
        return id
    }

    func write(_ segments: [SleepSegment]) -> [String] {
        segments.map { add(DateInterval(start: $0.start, end: $0.end)) }
    }

    /// The write path's delete as `deleteNightSleep` asks HealthKit: every sample overlapping the span
    /// (edges touching included, the conservative reading), except the kept UUIDs and any sample that
    /// touches an excluded window.
    func nightClean(_ span: DateInterval, excluded: [DateInterval], keep: [String]) {
        samples.removeAll { s in
            Self.touches(s.interval, span) && !keep.contains(s.id) && !excluded.contains { Self.touches(s.interval, $0) }
        }
    }

    /// The retry's delete as `owedNightCleanPredicate` asks HealthKit: only samples wholly inside the
    /// owed span, never a kept UUID, never one touching an excluded window.
    func owedClean(_ work: OwedNightCleanWork) {
        samples.removeAll { s in
            s.interval.start >= work.span.start && s.interval.end <= work.span.end && !work.keep.contains(s.id)
                && !work.excluded.contains { Self.touches(s.interval, $0) }
        }
    }

    func has(_ ids: [String]) -> Bool { ids.allSatisfy { id in samples.contains { $0.id == id } } }
    func hasNone(_ ids: [String]) -> Bool { ids.allSatisfy { id in !samples.contains { $0.id == id } } }

    static func touches(_ a: DateInterval, _ b: DateInterval) -> Bool { a.start <= b.end && a.end >= b.start }
}

@MainActor
final class NightDeleteOwedTests: XCTestCase {
    private var containers: [ModelContainer] = []
    private let ownership = OwnershipOverride()
    private var savedZone = NSTimeZone.default
    private var health = FakeSleepHealth()
    private var nightDeletes: [(span: DateInterval, excluded: [DateInterval], keep: [String])] = []
    private var retries: [OwedNightCleanWork] = []
    private var notes: [NightHealthCleanEvent] = []

    override func setUp() {
        super.setUp()
        savedZone = NSTimeZone.default
        NSTimeZone.default = TimeZone(identifier: "America/New_York")!
        clearDefaults()
        ownership.install(DeviceOwnershipLog())
    }

    override func tearDown() {
        clearDefaults()
        NSTimeZone.default = savedZone
        ownership.restore()
        containers.removeAll()
        super.tearDown()
    }

    private func clearDefaults() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: LocalStore.owedNightCleansKey)
        defaults.removeObject(forKey: NightHealthCleanBreadcrumbs.budgetKey)
        defaults.removeObject(forKey: LocalStore.prunedNapHealthSpansKey)
        defaults.removeObject(forKey: LocalStore.demotedNapNearnessExemptKey)
        let days = (-3...2).map { Calendar.current.startOfDay(for: hour(Double($0) * 24)).timeIntervalSince1970 }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix("sleep.") {
            if days.contains(where: { key.hasSuffix(".\($0)") }) { defaults.removeObject(forKey: key) }
        }
    }

    private func makeStore() throws -> LocalStore {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return LocalStore(container.mainContext)
    }

    /// Store `segments` as a night (its in-bed span is the segments' extent), returning its key.
    @discardableResult
    private func saveNight(_ segments: [SleepSegment], store: LocalStore, device: SyncDeviceID = .ringConn) throws -> Date {
        let start = segments.map(\.start).min()!, end = segments.map(\.end).max()!
        var extras = LocalStore.SleepNightExtras()
        extras.hypnogram = segments
        let key = SleepNightKey.night(inBedStart: start, inBedEnd: end)
        try store.saveSleepSummary(SleepStaging.summary(segments), night: key, inBedStart: start, inBedEnd: end,
                                   sleepOnset: start, sleepWake: end, extras: extras, device: device)
        return try XCTUnwrap(try store.sleepSummaryOverlapping(start: start, end: end)).night
    }

    /// One flush's sleep part, in `flushToHealth`'s order: the night through `mirrorSettledNight`'s
    /// bails that matter here (its key and the signature no-op) into `writeNightThenClean`, then the
    /// owed cleans' retry. nil `night`: a flush that carried no night.
    @discardableResult
    private func flush(_ store: LocalStore, night segments: [SleepSegment]?, deleteFails: Bool = false,
                       retryFails: Bool = false, at now: Date = hour(9)) async -> HealthKitWriter.MirrorOutcome? {
        var outcome: HealthKitWriter.MirrorOutcome?
        if let segments {
            let start = segments.map(\.start).min()!, end = segments.map(\.end).max()!
            let row = try? store.sleepSummaryOverlapping(start: start, end: end)
            let night = row?.night ?? SleepNightKey.night(inBedStart: start, inBedEnd: end)
            let signature = HealthKitWriter.sleepSignature(segments)
            let last = store.mirroredNight(night: night)
            if last?.signature == signature {
                outcome = .unchanged
            } else {
                outcome = await HealthKitWriter.writeNightThenClean(
                    local: store, segments: segments, night: night, signature: signature, start: start, end: end,
                    last: last, row: row, family: LocalStore.ownershipLog().owner(ofNightFrom: start, to: end), now: now,
                    write: { self.health.write($0) },
                    delete: { span, excluded, keep in
                        self.nightDeletes.append((span, excluded, keep))
                        if deleteFails { throw inaccessible }
                        self.health.nightClean(span, excluded: excluded, keep: keep)
                    },
                    note: { self.notes.append($0) })
            }
        }
        await HealthKitWriter.retryOwedNightCleans(store: store, now: now, delete: { work in
            self.retries.append(work)
            if retryFails { throw inaccessible }
            self.health.owedClean(work)
        }, note: { self.notes.append($0) })
        return outcome
    }

    private func wrote(_ outcome: HealthKitWriter.MirrorOutcome?) -> Bool {
        if case .wrote = outcome { return true }
        return false
    }

    /// A night written once (delete succeeded), then re-staged with the delete throwing. The ids of the
    /// two copies in Health, oldest first.
    private func owedNight(_ store: LocalStore) async throws -> (night: Date, old: [String], new: [String]) {
        let night = try saveNight(firstStaging, store: store)
        let first = await flush(store, night: firstStaging)
        XCTAssertTrue(wrote(first))
        let old = health.samples.map(\.id)
        XCTAssertEqual(old.count, firstStaging.count)
        let second = await flush(store, night: reStaged, deleteFails: true, retryFails: true)
        XCTAssertTrue(wrote(second), "the new staging is written whatever the delete does")
        let new = health.samples.map(\.id).filter { !old.contains($0) }
        XCTAssertEqual(new.count, reStaged.count)
        XCTAssertTrue(health.has(old), "the old copy stayed: the delete threw")
        return (night, old, new)
    }

    // MARK: 126f: a delete that succeeds is master's, byte for byte

    /// Same write, same delete (span, exclusions, kept UUIDs), same record, nothing remembered: the ring.
    func testADeleteThatSucceedsIsUnchangedForTheRing() async throws {
        try await assertSuccessfulDeleteIsUnchanged(device: .ringConn, family: .ringConn)
    }

    /// The same for the strap: the function is shared.
    func testADeleteThatSucceedsIsUnchangedForTheStrap() async throws {
        ownership.install(.strapOwnsAllTime)
        try await assertSuccessfulDeleteIsUnchanged(
            device: .timeline(for: .zeppOS(model: ""), identityID: "5B1E4C2A-0000-4000-8000-00000000D07A"), family: .zeppOS)
    }

    private func assertSuccessfulDeleteIsUnchanged(device: SyncDeviceID, family: DeviceOwnershipLog.Family) async throws {
        let store = try makeStore()
        let night = try saveNight(firstStaging, store: store, device: device)
        // A wider earlier write on record (21:00–07:00), a Health-written nap inside that span, one outside.
        store.setMirroredNight(night: night, signature: "earlier", spanStart: hour(-3), spanEnd: hour(7))
        try store.saveNap(start: hour(-6), end: hour(-5), asleepMin: 50, isLongNap: false, family: family)
        try store.markNapWritten(start: hour(-6))
        try store.saveNap(start: hour(-3.5), end: hour(-2.5), asleepMin: 50, isLongNap: false, family: family)
        try store.markNapWritten(start: hour(-3.5))
        let earlier = health.write([seg(-1, 7, .asleepCore)])

        let outcome = await flush(store, night: reStaged)
        XCTAssertTrue(wrote(outcome))
        let fresh = health.samples.map(\.id).filter { !earlier.contains($0) }
        XCTAssertEqual(nightDeletes.count, 1, "one delete")
        XCTAssertEqual(nightDeletes.first?.span, span(-3, 7), "the union of the record, the staging and the recorded span")
        XCTAssertEqual(nightDeletes.first?.excluded, [span(-3.5, -2.5)], "the Health-written nap the span touches")
        XCTAssertEqual(nightDeletes.first?.keep, fresh, "the samples just written")
        XCTAssertEqual(store.mirroredNight(night: night)?.signature, HealthKitWriter.sleepSignature(reStaged))
        XCTAssertEqual(store.mirroredNight(night: night)?.spanStart, hour(-3))
        XCTAssertEqual(store.mirroredNight(night: night)?.spanEnd, hour(7))
        XCTAssertNil(UserDefaults.standard.object(forKey: LocalStore.owedNightCleansKey), "nothing remembered")
        XCTAssertNil(UserDefaults.standard.object(forKey: NightHealthCleanBreadcrumbs.budgetKey), "nothing logged")
        XCTAssertEqual(retries, [], "nothing to retry")
        XCTAssertEqual(notes, [])
        XCTAssertTrue(health.hasNone(earlier), "the old copy is gone")
    }

    // MARK: 126a: a delete that throws is owed

    func testADeleteThatThrowsIsOwedAndTheNightIsNotRewrittenForIt() async throws {
        let store = try makeStore()
        let (night, _, new) = try await owedNight(store)
        let owed = try XCTUnwrap(store.owedNightClean(night: night), "the clean is remembered")
        XCTAssertEqual(owed.night, night)
        XCTAssertEqual(owed.span, span(-1, 7))
        XCTAssertEqual(owed.keep, new, "the samples just written are what Health should keep")
        XCTAssertEqual(owed.signature, HealthKitWriter.sleepSignature(reStaged))
        XCTAssertEqual(owed.firstOwedAt, hour(9))
        XCTAssertEqual(store.mirroredNight(night: night)?.signature, HealthKitWriter.sleepSignature(reStaged),
                       "the signature is still recorded")
        let writes = health.samples.count
        let again = await flush(store, night: reStaged, retryFails: true, at: hour(10))
        guard case .unchanged = again else { return XCTFail("the night is never rewritten for the owed clean") }
        XCTAssertEqual(health.samples.count, writes, "nothing written")
        XCTAssertEqual(notes.first, .owed(errorDomain: HKErrorDomain, errorCode: HKError.Code.errorDatabaseInaccessible.rawValue,
                                          replaced: false, nightsOwed: 1))
    }

    // MARK: 126b: every flush retries; forgotten only on success

    func testTheNextFlushRemovesTheOldCopyEvenWithoutANight() async throws {
        let store = try makeStore()
        let (night, old, new) = try await owedNight(store)
        retries = []
        await flush(store, night: nil, at: hour(10))
        XCTAssertEqual(retries.count, 1, "a flush that carried no night still retries")
        XCTAssertTrue(health.hasNone(old), "the old copy is gone")
        XCTAssertTrue(health.has(new), "the kept UUIDs are never deleted")
        XCTAssertEqual(health.samples.count, new.count, "a retry only deletes: nothing written")
        XCTAssertNil(store.owedNightClean(night: night), "forgotten once its delete succeeded")
        XCTAssertNil(UserDefaults.standard.object(forKey: LocalStore.owedNightCleansKey))
        XCTAssertEqual(notes.last, .doneOnRetry(failedRetries: 1, nightsOwed: 0), "the same flush's retry had failed once")
        retries = []
        await flush(store, night: nil, at: hour(11))
        XCTAssertEqual(retries, [], "nothing left to retry")
    }

    func testARetryThatFailsStaysOwedUntilOneSucceeds() async throws {
        let store = try makeStore()
        let (night, old, new) = try await owedNight(store)
        await flush(store, night: nil, retryFails: true, at: hour(10))
        await flush(store, night: nil, retryFails: true, at: hour(11))
        XCTAssertEqual(store.owedNightClean(night: night)?.failedRetries, 3, "still owed, its failures counted (the owing flush's retry too)")
        XCTAssertTrue(health.has(old + new))
        await flush(store, night: nil, at: hour(12))
        XCTAssertNil(store.owedNightClean(night: night))
        XCTAssertTrue(health.hasNone(old))
        XCTAssertTrue(health.has(new))
        XCTAssertEqual(notes.last, .doneOnRetry(failedRetries: 3, nightsOwed: 0))
    }

    // MARK: 126d: a later write of the night replaces or clears the owed clean

    func testAReStageWhoseDeleteSucceedsClearsTheOwedClean() async throws {
        let store = try makeStore()
        let (night, old, new) = try await owedNight(store)
        retries = []
        await flush(store, night: thirdStaging, at: hour(10))
        XCTAssertNil(store.owedNightClean(night: night), "cleared by the night's own write")
        XCTAssertEqual(retries, [], "nothing left for the retry")
        XCTAssertTrue(health.hasNone(old + new), "both earlier copies are gone")
        XCTAssertEqual(health.samples.count, thirdStaging.count, "one copy: the newest")
        XCTAssertEqual(notes.last, .doneByRewrite(nightsOwed: 0))
    }

    func testAReStageWhoseDeleteFailsAgainReplacesTheOwedCleanWithItsOwn() async throws {
        let store = try makeStore()
        let (night, old, new) = try await owedNight(store)
        let first = try XCTUnwrap(store.owedNightClean(night: night))
        await flush(store, night: thirdStaging, deleteFails: true, retryFails: true, at: hour(10))
        let replaced = try XCTUnwrap(store.owedNightClean(night: night))
        let newest = health.samples.map(\.id).filter { !(old + new).contains($0) }
        XCTAssertEqual(store.owedNightCleans().count, 1, "one per night")
        XCTAssertEqual(replaced.keep, newest, "its own UUIDs")
        XCTAssertEqual(replaced.signature, HealthKitWriter.sleepSignature(thirdStaging))
        XCTAssertTrue(replaced.span.start <= first.span.start && replaced.span.end >= first.span.end, "the union span")
        XCTAssertEqual(replaced.firstOwedAt, first.firstOwedAt, "the bound runs from when the night first owed")
        XCTAssertEqual(notes.last, .owed(errorDomain: HKErrorDomain, errorCode: HKError.Code.errorDatabaseInaccessible.rawValue,
                                         replaced: true, nightsOwed: 1))
        await flush(store, night: nil, at: hour(11))
        XCTAssertTrue(health.hasNone(old + new), "both earlier copies go with the one retry")
        XCTAssertTrue(health.has(newest))
        XCTAssertEqual(health.samples.count, thirdStaging.count)
    }

    // MARK: 126d: when the owed clean no longer describes the night

    func testARetryNeverRunsOnAnEditedNight() async throws {
        let store = try makeStore()
        let (night, old, new) = try await owedNight(store)
        let times = SleepEdit.Times(inBedStart: hour(-0.5), sleepOnset: hour(-0.25), sleepWake: hour(7))
        let edited = SleepEdit.recompute(baseSegments: reStaged, times: times)
        XCTAssertTrue(try store.applySleepEdit(night: night, times: times, summary: SleepStaging.summary(edited), hypnogram: edited))
        // What the edit reconcile wrote for it, inside the owed span.
        let editWrite = health.write(edited)
        retries = []
        await flush(store, night: nil, at: hour(10))
        XCTAssertEqual(retries, [], "the edit reconcile owns an edited night")
        XCTAssertTrue(health.has(old + new + editWrite), "nothing deleted")
        XCTAssertNotNil(store.owedNightClean(night: night), "kept, not forgotten: it did not run")
    }

    func testARetryNeverRunsOnceTheMirrorSignatureChanged() async throws {
        let store = try makeStore()
        let (night, old, new) = try await owedNight(store)
        let record = try XCTUnwrap(store.mirroredNight(night: night))
        store.setMirroredNight(night: night, signature: "another", spanStart: record.spanStart, spanEnd: record.spanEnd)
        retries = []
        await flush(store, night: nil, at: hour(10))
        XCTAssertEqual(retries, [], "the owed clean no longer describes what Health holds")
        XCTAssertTrue(health.has(old + new))
        XCTAssertNotNil(store.owedNightClean(night: night))
    }

    /// Decision 104c: a demoted night's record is cleared and its span handed to the pruned-nap clean.
    /// The owed retry stops; the night's next write under the key (the promoted night) clears the owed
    /// clean, and the 104c clean then covers the old copy.
    func testADemotedNightBelongsToTheDemotionPath() async throws {
        let store = try makeStore()
        let (night, old, new) = try await owedNight(store)
        let record = try XCTUnwrap(store.mirroredNight(night: night))
        store.rememberDroppedNightHealthSpan(DateInterval(start: record.spanStart, end: record.spanEnd), night: night)
        MirroredNightOverlay.clear(storedNight: night)
        retries = []
        await flush(store, night: nil, at: hour(10))
        XCTAssertEqual(retries, [], "the record is gone: the demotion owns it")
        XCTAssertTrue(health.has(old + new))
        XCTAssertEqual(store.prunedNapHealthCleanWork(now: hour(10)).count, 0, "104c waits for the promoted night's write")

        // The stored row now stands for the promoted night (a sleep later the same morning).
        let row = try XCTUnwrap(try store.sleepSummary(night: night))
        row.inBedStart = hour(8); row.inBedEnd = hour(11)
        try store.context.save()
        let promoted = [seg(8, 11, .inBed), seg(8, 11, .asleepCore)]
        await flush(store, night: promoted, at: hour(11.5))
        XCTAssertNil(store.owedNightClean(night: night), "the night's own write clears it")
        let work = store.prunedNapHealthCleanWork(now: hour(11.5))
        XCTAssertEqual(work.count, 1)
        let pieces = try XCTUnwrap(work.first?.pieces)
        for sample in health.samples where (old + new).contains(sample.id) {
            XCTAssertTrue(pieces.contains { $0.start <= sample.interval.start && $0.end >= sample.interval.end },
                          "the 104c clean reaches every old sample")
        }
    }

    // MARK: 126c: what a retry may delete, read again at each retry

    /// A nap stored and written inside the owed span after it was owed: its samples stay; an old sample
    /// that touches it stays too (the conservative side); the rest of the old copy goes.
    func testARetrySparesANapWrittenInsideTheSpanAfterItWasOwed() async throws {
        let store = try makeStore()
        // The earlier, longer copy (20:00–07:00), on record; the stored night is now 23:00–07:00.
        let night = try saveNight(firstStaging, store: store)
        store.setMirroredNight(night: night, signature: "longer", spanStart: hour(-4), spanEnd: hour(7))
        let beforeNap = health.write([seg(-4, -3.75, .awake)])
        let touchingNap = health.write([seg(-3.75, -2, .asleepCore)])
        let rest = health.write([seg(-2, 7, .asleepCore)])
        await flush(store, night: reStaged, deleteFails: true, retryFails: true)
        XCTAssertEqual(store.owedNightClean(night: night)?.span, span(-4, 7))
        let new = health.samples.map(\.id).filter { !(beforeNap + touchingNap + rest).contains($0) }

        try store.saveNap(start: hour(-3.5), end: hour(-2.5), asleepMin: 50, isLongNap: false)
        try store.markNapWritten(start: hour(-3.5))
        let nap = health.write([seg(-3.5, -2.5, .inBed), seg(-3.5, -2.5, .asleepCore)])
        await flush(store, night: nil, at: hour(10))
        XCTAssertTrue(health.has(nap), "the nap is never deleted")
        XCTAssertTrue(health.has(new), "nor the kept UUIDs")
        XCTAssertTrue(health.has(touchingNap), "an old sample touching the nap is left")
        XCTAssertTrue(health.hasNone(beforeNap + rest), "the rest of the old copy goes")
    }

    /// Another stored night whose recorded window lies inside the owed span: its samples stay.
    func testARetrySparesAnotherStoredNightInsideTheSpan() async throws {
        let store = try makeStore()
        let night = try saveNight(firstStaging, store: store)
        store.setMirroredNight(night: night, signature: "longer", spanStart: hour(-5), spanEnd: hour(7))
        let oldEarly = health.write([seg(-5, -4.75, .awake)])
        let oldRest = health.write([seg(-1.5, 7, .asleepCore)])
        await flush(store, night: reStaged, deleteFails: true, retryFails: true)
        XCTAssertEqual(store.owedNightClean(night: night)?.span, span(-5, 7))
        let new = health.samples.map(\.id).filter { !(oldEarly + oldRest).contains($0) }

        // An evening sleep stored as the previous day's night, inside the owed span, and written.
        let evening = [seg(-4.5, -3, .inBed), seg(-4.5, -3, .asleepCore)]
        let other = try saveNight(evening, store: store)
        XCTAssertNotEqual(other, night)
        let eveningWrite = health.write(evening)
        await flush(store, night: nil, at: hour(10))
        XCTAssertTrue(health.has(eveningWrite), "another stored night is never deleted")
        XCTAssertTrue(health.has(new))
        XCTAssertTrue(health.hasNone(oldEarly + oldRest), "the old copy goes")
    }

    /// Another stored night whose samples lie only in its MIRROR record's span (its recorded window moved
    /// after it was written): they stay.
    func testARetrySparesAnotherNightsMirroredSpan() async throws {
        let store = try makeStore()
        let night = try saveNight(firstStaging, store: store)
        store.setMirroredNight(night: night, signature: "longer", spanStart: hour(-5), spanEnd: hour(7))
        let old = health.write([seg(-1.5, 7, .asleepCore)])
        await flush(store, night: reStaged, deleteFails: true, retryFails: true)
        let other = try saveNight([seg(-4.5, -4, .inBed)], store: store)
        store.setMirroredNight(night: other, signature: "evening", spanStart: hour(-4.5), spanEnd: hour(-3))
        let eveningWrite = health.write([seg(-3.75, -3.25, .asleepCore)])
        await flush(store, night: nil, at: hour(10))
        XCTAssertTrue(health.has(eveningWrite), "inside another night's mirrored span: never deleted")
        XCTAssertTrue(health.hasNone(old))
    }

    /// Every cut is read at the retry, not when the clean was owed: the work carries no cut for a nap
    /// stored after the first failed retry until the next one reads it.
    func testTheCutsAreReadAgainAtEachRetry() async throws {
        let store = try makeStore()
        let night = try saveNight(firstStaging, store: store)
        store.setMirroredNight(night: night, signature: "longer", spanStart: hour(-4), spanEnd: hour(7))
        await flush(store, night: reStaged, deleteFails: true, retryFails: true)
        XCTAssertEqual(retries.last?.excluded, [], "nothing to spare yet")
        try store.saveNap(start: hour(-3.5), end: hour(-2.5), asleepMin: 50, isLongNap: false)
        await flush(store, night: nil, retryFails: true, at: hour(10))
        let widened = DateInterval(start: hour(-3.5).addingTimeInterval(-1), end: hour(-2.5).addingTimeInterval(1))
        XCTAssertEqual(retries.last?.excluded, [widened], "the nap stored since, one second clear")
    }

    // MARK: 126e: bound

    func testAnOwedCleanIsDroppedFourteenDaysAfterItWasFirstOwed() async throws {
        let store = try makeStore()
        let (night, old, new) = try await owedNight(store)
        let lifetime = LocalStore.owedNightCleanLifetime
        XCTAssertEqual(lifetime, 14 * 86_400)
        await flush(store, night: nil, retryFails: true, at: hour(9).addingTimeInterval(lifetime))
        XCTAssertNotNil(store.owedNightClean(night: night), "exactly 14 days: still owed")
        retries = []
        await flush(store, night: nil, at: hour(9).addingTimeInterval(lifetime + 1))
        XCTAssertNil(store.owedNightClean(night: night), "dropped")
        XCTAssertEqual(retries, [], "and not run")
        XCTAssertTrue(health.has(old + new))
        XCTAssertEqual(notes.last, .dropped(expired: 1, overLimit: 0, nightsOwed: 0))
    }

    func testTheListIsBounded() throws {
        let store = try makeStore()
        for i in 0..<(LocalStore.owedNightCleanLimit + 3) {
            let key = hour(Double(i) * -24)
            store.oweNightClean(OwedNightClean(night: key, spanStart: key, spanEnd: key.addingTimeInterval(3600), keep: [],
                                               signature: "s\(i)", firstOwedAt: hour(9).addingTimeInterval(Double(i))))
        }
        let list = store.owedNightCleans()
        XCTAssertEqual(list.count, LocalStore.owedNightCleanLimit)
        XCTAssertEqual(Set(list.map(\.signature)), Set((3..<(LocalStore.owedNightCleanLimit + 3)).map { "s\($0)" }),
                       "the ones first owed longest ago go first")
    }

    // MARK: 126a: a process killed at any point

    /// Every UserDefaults write between the write and the end of the delete, and the moment the delete
    /// returns, is a point the process can be killed at. At each one the state is either master's (the
    /// night's old record: its next write cleans the span) or an owed clean a retry may run, and a retry
    /// run there can't remove the night's only copy; a new record with no runnable owed clean has no
    /// old copy left behind. Four orders: nothing owed or an owed clean already there, the delete failing
    /// or succeeding.
    func testAKillAtAnyStepLeavesMastersStateOrAnOwedClean() async throws {
        for (alreadyOwed, deleteFails) in [(false, true), (false, false), (true, false), (true, true)] {
            let label = "\(alreadyOwed ? "already owed" : "nothing owed"), delete \(deleteFails ? "fails" : "succeeds")"
            clearDefaults()
            health = FakeSleepHealth()
            let store = try makeStore()
            let night: Date
            let staging: [SleepSegment]
            if alreadyOwed {
                night = try await owedNight(store).night
                staging = thirdStaging
            } else {
                night = try saveNight(firstStaging, store: store)
                await flush(store, night: firstStaging)
                staging = reStaged
            }
            let oldRecord = try XCTUnwrap(store.mirroredNight(night: night)?.signature)
            let oldCopies = health.samples.map(\.id)
            var states: [(record: String?, owed: OwedNightClean?, health: [FakeSleepHealth.Sample])] = []
            func snapshot() {
                states.append((store.mirroredNight(night: night)?.signature, store.owedNightClean(night: night), health.samples))
            }
            let observer = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: nil, queue: nil) { _ in
                MainActor.assumeIsolated { snapshot() }
            }
            await HealthKitWriter.writeNightThenClean(
                local: store, segments: staging, night: night, signature: HealthKitWriter.sleepSignature(staging),
                start: hour(-1), end: hour(7), last: store.mirroredNight(night: night), row: try store.sleepSummary(night: night),
                family: .ringConn, now: hour(10),
                write: { self.health.write($0) },
                delete: { span, excluded, keep in
                    snapshot()
                    if deleteFails { throw inaccessible }
                    self.health.nightClean(span, excluded: excluded, keep: keep)
                    snapshot()
                })
            NotificationCenter.default.removeObserver(observer)
            XCTAssertGreaterThan(states.count, 2, "\(label): the steps were observed")
            for (i, state) in states.enumerated() {
                let runnable = state.owed != nil && state.owed?.signature == state.record
                if runnable, let owed = state.owed {
                    XCTAssertTrue(owed.keep.allSatisfy { id in state.health.contains { $0.id == id } },
                                  "\(label), step \(i): a retry here would remove the night's only copy")
                } else if state.record != oldRecord {
                    XCTAssertFalse(state.health.contains { oldCopies.contains($0.id) },
                                   "\(label), step \(i): new record, nothing owed, old copy still there: a lost clean")
                }
            }
            XCTAssertEqual(store.mirroredNight(night: night)?.signature, HealthKitWriter.sleepSignature(staging), label)
            XCTAssertEqual(store.owedNightClean(night: night)?.signature, deleteFails ? HealthKitWriter.sleepSignature(staging) : nil, label)
        }
    }

    // MARK: 126g: diagnostics

    func testTheLinesCarryCodesAndCountsOnly() {
        let owed = NightHealthCleanBreadcrumbs.text(.owed(errorDomain: HKErrorDomain, errorCode: 6, replaced: false, nightsOwed: 2),
                                                    protectedData: false)
        XCTAssertEqual(owed, "night health clean owed: the old copy's delete failed (com.apple.healthkit 6), protected data unavailable; 2 night(s) owed")
        XCTAssertEqual(NightHealthCleanBreadcrumbs.text(.doneOnRetry(failedRetries: 1, nightsOwed: 0), protectedData: true),
                       "night health clean done on retry after 1 failed retry, protected data available; 0 night(s) owed")
        XCTAssertEqual(NightHealthCleanBreadcrumbs.text(.doneByRewrite(nightsOwed: 1), protectedData: true),
                       "night health clean done by the night's next write, protected data available; 1 night(s) owed")
        XCTAssertEqual(NightHealthCleanBreadcrumbs.text(.dropped(expired: 1, overLimit: 0, nightsOwed: 0), protectedData: true),
                       "night health clean dropped unfinished: 1 after 14 days, 0 over the list bound, protected data available; 0 night(s) owed")
    }

    func testTheLinesAreBudgeted() throws {
        let suite = "NightDeleteOwedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var clock = hour(9)
        let crumbs = NightHealthCleanBreadcrumbs(defaults: defaults, observability: ObservabilityStore(defaults),
                                                 protectedDataAvailable: { false }, now: { clock })
        for _ in 0..<(NightHealthCleanBreadcrumbBudget.linesPerWindow + 2) { crumbs.record(.doneByRewrite(nightsOwed: 0)) }
        var lines = ObservabilityStore(defaults).metricRecords().filter { $0.source == "sleep-sync" }
        XCTAssertEqual(lines.count, NightHealthCleanBreadcrumbBudget.linesPerWindow)
        clock = hour(9).addingTimeInterval(NightHealthCleanBreadcrumbBudget.window)
        crumbs.record(.doneByRewrite(nightsOwed: 0))
        lines = ObservabilityStore(defaults).metricRecords().filter { $0.source == "sleep-sync" }
        XCTAssertEqual(lines.count, NightHealthCleanBreadcrumbBudget.linesPerWindow + 1)
        XCTAssertTrue(lines.last?.detail.hasSuffix("[2 line(s) over budget earlier]") == true, lines.last?.detail ?? "")
        XCTAssertTrue(lines.allSatisfy { $0.detail.contains("protected data unavailable") })
    }

    // MARK: Reset sync state keeps the ledger

    func testResetSyncStateKeepsTheOwedCleans() throws {
        let suite = "NightDeleteOwedTests.reset.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("[]".utf8), forKey: LocalStore.owedNightCleansKey)
        defaults.set(Data("{}".utf8), forKey: NightHealthCleanBreadcrumbs.budgetKey)
        let reset = SyncStateReset(defaults: defaults, syncRunning: { false }, workoutRunning: { false }, clearStrapBusyLatch: {})
        XCTAssertEqual(reset.run(), .done)
        XCTAssertNotNil(defaults.object(forKey: LocalStore.owedNightCleansKey), "an obligation toward Health samples, kept")
        XCTAssertNotNil(defaults.object(forKey: NightHealthCleanBreadcrumbs.budgetKey), "diagnostics state, kept")
        XCTAssertFalse(SyncStateReset.clearedKeys.contains(LocalStore.owedNightCleansKey))
        XCTAssertFalse(SyncStateReset.staleOnlyKeys.contains(LocalStore.owedNightCleansKey))
    }

    // MARK: The production predicate and call sites

    /// The retry's real predicate, evaluated on samples: wholly inside the span, never a kept UUID, never
    /// one touching an excluded window.
    func testTheRetryPredicateDeletesOnlyWhatItMay() throws {
        let type = HKCategoryType(.sleepAnalysis)
        func sample(_ from: Double, _ to: Double) -> HKCategorySample {
            HKCategorySample(type: type, value: HKCategoryValueSleepAnalysis.asleepCore.rawValue, start: hour(from), end: hour(to))
        }
        let inside = sample(0, 1), kept = sample(1, 2), straddling = sample(-2, 0.5), touchingNap = sample(3, 4.5), clear = sample(5.5, 6)
        let work = OwedNightCleanWork(
            clean: OwedNightClean(night: hour(0), spanStart: hour(-1), spanEnd: hour(7), keep: [kept.uuid.uuidString],
                                  signature: "s", firstOwedAt: hour(9)),
            excluded: [span(4.5, 5).addingOneSecondEachSide])
        let predicate = HealthKitWriter.owedNightCleanPredicate(work)
        XCTAssertTrue(predicate.evaluate(with: inside), "inside the span: deleted")
        XCTAssertTrue(predicate.evaluate(with: clear), "inside, a second clear of the nap: deleted")
        XCTAssertFalse(predicate.evaluate(with: kept), "a kept UUID: never")
        XCTAssertFalse(predicate.evaluate(with: straddling), "not wholly inside the span: never")
        XCTAssertFalse(predicate.evaluate(with: touchingNap), "touching an excluded window: never")
    }

    /// A nap in Apple Health that ends exactly where the night starts (the strap's in-bed lead-in stops at
    /// such a nap) stays there when the night is written and when it is written again, and the night's
    /// old copy still goes. Judged with the write path's real predicate: this file's stand-in counts both
    /// touching ends as overlap, HealthKit only the start.
    func testANapThatTouchesTheNightStaysInHealth() async throws {
        let store = try makeStore()
        try saveNight(firstStaging, store: store)
        for (from, to) in [(-2.0, -1.0), (7.0, 8.0)] {   // ends at the night's start; starts at its end
            try store.saveNap(start: hour(from), end: hour(to), asleepMin: 50, isLongNap: false, family: .ringConn)
            try store.markNapWritten(start: hour(from))
        }
        await flush(store, night: firstStaging)
        await flush(store, night: reStaged)
        XCTAssertEqual(nightDeletes.count, 2)

        let type = HKCategoryType(.sleepAnalysis)
        func sample(_ from: Double, _ to: Double) -> HKCategorySample {
            HKCategorySample(type: type, value: HKCategoryValueSleepAnalysis.asleepCore.rawValue, start: hour(from), end: hour(to))
        }
        for (i, delete) in nightDeletes.enumerated() {
            let predicate = HealthKitWriter.nightSleepDeletePredicate(
                from: delete.span.start, to: delete.span.end, napWindows: delete.excluded, keeping: delete.keep)
            XCTAssertFalse(predicate.evaluate(with: sample(-2, -1)), "write \(i): the nap that ends at the night's start stays")
            XCTAssertFalse(predicate.evaluate(with: sample(7, 8)), "write \(i): the nap that starts at the night's end stays")
            for old in firstStaging {
                let copy = HKCategorySample(type: type, value: HKCategoryValueSleepAnalysis.asleepCore.rawValue, start: old.start, end: old.end)
                XCTAssertTrue(predicate.evaluate(with: copy), "write \(i): the night's old copy goes, its first and last sample too")
            }
        }
    }

    /// `mirrorSettledNight` reaches `writeNightThenClean` with the live write and delete, and
    /// `flushToHealth` retries the owed cleans on every flush (not inside a branch), after the ring's and
    /// the strap's night and before the edit backfill, with the live owed-clean delete and breadcrumbs.
    func testTheProductionCallSites() throws {
        let source = try Self.source("OpenCircuit/Health/HealthKitWriter.swift")
        let mirror = try XCTUnwrap(source.range(of: "func mirrorSettledNight("))
        let mirrorBody = String(source[mirror.lowerBound...].prefix(9000))
        XCTAssertTrue(mirrorBody.contains("return await Self.writeNightThenClean("))
        XCTAssertTrue(mirrorBody.contains("write: { try await self.writeReturningSleepUUIDs($0) },"))
        XCTAssertTrue(mirrorBody.contains("delete: { try await self.deleteNightSleep(from: $0.start, to: $0.end, napWindows: $1, keeping: $2) },"))
        XCTAssertTrue(mirrorBody.contains("note: { NightHealthCleanBreadcrumbs().record($0) })"))

        let flush = try XCTUnwrap(source.range(of: "func flushToHealth("))
        let flushBody = String(source[flush.lowerBound...].prefix(20000))
        let retry = try XCTUnwrap(flushBody.range(of: "\n        await Self.retryOwedNightCleans(store: store, now: Date(),"),
                                  "called at the function's top level, so every flush that may write sleep retries")
        let strap = try XCTUnwrap(flushBody.range(of: "mirrorStrapNight(local: store, segments: night)"))
        let ring = try XCTUnwrap(flushBody.range(of: "await mirrorSettledNight(local: store, segments: sleepSegments)"))
        let backfill = try XCTUnwrap(flushBody.range(of: "store.pendingSleepEditHealthWrites()"))
        XCTAssertLessThan(ring.lowerBound, retry.lowerBound)
        XCTAssertLessThan(strap.lowerBound, retry.lowerBound)
        XCTAssertLessThan(retry.lowerBound, backfill.lowerBound)
        let call = String(flushBody[retry.lowerBound...].prefix(400))
        XCTAssertTrue(call.contains("delete: { try await self.deleteOwedNightSleep($0) },"))
        XCTAssertTrue(call.contains("note: { NightHealthCleanBreadcrumbs().record($0) })"))
        let deleter = try XCTUnwrap(source.range(of: "private func deleteOwedNightSleep(_ work: OwedNightCleanWork) async throws {"))
        let deleterBody = String(source[deleter.lowerBound...].prefix(400))
        XCTAssertTrue(deleterBody.contains("predicate: Self.owedNightCleanPredicate(work)"))
    }

    /// A source file of the app with every `//` comment line removed.
    static func source(_ path: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}

private extension DateInterval {
    var addingOneSecondEachSide: DateInterval {
        DateInterval(start: start.addingTimeInterval(-1), end: end.addingTimeInterval(1))
    }
}
