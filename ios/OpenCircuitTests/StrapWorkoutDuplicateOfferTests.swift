import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// The strap's inbox never offers a workout Apple Health already holds (#226, decision 91c/91h). Two
// shapes read off the owner's own phone, both of which used to produce a duplicate in Health:
//
//   (A) CONTINUATION. An OpenCircuit indoor walk's own window ended 18:52:49.5; the strap opened its
//       OWN record at 18:52:51 — 1.5 s later — and ran 48 min with the heart rate continuing. The
//       keep rule only tested for an overlap, so the record was kept, announced, and saving it would
//       have written the same activity, heart rate and energy to Health twice.
//   (B) ANOTHER APP. A workout recorded in another app with the strap as its heart-rate source. The
//       strap keeps a record of that too, and saving it duplicates the other app's workout.
//
// Every time, window and record here is synthetic. Mutants these must catch: `adjoinGap` = 0;
// other-source windows ignored by `judge` or by `reconcile`; a nil (failed / locked) read treated as
// an empty one.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
private let strapID = "5B1E4C2A-0000-4000-8000-0000000000D4"
private let strapTimeline = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: strapID)
private func freshDefaults() -> UserDefaults { UserDefaults(suiteName: "strap-dupe-\(UUID().uuidString)")! }

// MARK: - Synthetic records (the spec's §22.2 / §22.3 layouts)

private enum Record {
    static func varint(_ value: UInt64) -> [UInt8] {
        var v = value
        var out: [UInt8] = []
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }
    static func field(_ n: UInt64, _ v: UInt64) -> [UInt8] { varint(n << 3) + varint(v) }
    static func message(_ n: UInt64, _ body: [UInt8]) -> [UInt8] { varint(n << 3 | 2) + varint(UInt64(body.count)) + body }

    static func summary(start: UInt64, duration: UInt64, kcal: UInt64, sport: UInt64) -> [UInt8] {
        [0x00, 0x80] + message(1, Array("2.1".utf8))
            + message(2, field(1, start) + field(3, 39) + field(13, sport == 0xdf ? 257 : 1))
            + message(3, field(1, sport)) + message(7, field(1, duration) + field(2, duration))
            + message(16, field(1, kcal)) + message(19, field(1, 118) + field(2, 151) + field(3, 92))
    }

    /// A 1 Hz track from a minute before `start` to a minute after the end, a block every 30 s.
    static func detail(start: UInt64, duration: UInt64) -> [UInt8] {
        var out: [UInt8] = []
        var t = start - 60
        while t < start + duration + 60 {
            let ms = t * 1000
            out += [0x01, 0x0c, 0x70, 0x73, 0x6d, 0x68] + (0..<6).map { UInt8((ms >> (8 * UInt64($0))) & 0xFF) } + [0, 0]
            for k in 0..<UInt64(30) where t + k < start + duration + 60 {
                let offset = UInt16(k * 1000)
                out += [0x08, 0x03, UInt8(offset & 0xFF), UInt8(offset >> 8), UInt8(110 + (t + k) % 30)]
            }
            t += 30
        }
        return out
    }

    static func parsed(start: Date, minutes: Double, kcal: UInt64 = 150, sport: UInt64 = 0xdf) throws -> ZeppWorkoutRecord {
        let s = UInt64(start.timeIntervalSince1970)
        let d = UInt64(minutes * 60)
        let parsedSummary = try ZeppWorkoutSummary.parse(summary(start: s, duration: d, kcal: kcal, sport: sport))
        let track = try ZeppWorkoutDetail.parse(detail(start: s, duration: d), window: parsedSummary.window)
        return ZeppWorkoutRecord(summary: parsedSummary, heartRate: track.heartRate)
    }
}

@MainActor
private final class DupeHealth: StrapWorkoutHealthWriting {
    private(set) var writes: [StrapWorkoutWrite] = []
    func save(_ write: StrapWorkoutWrite) async -> Bool { writes.append(write); return true }
}

// MARK: - Tests

@MainActor
final class StrapWorkoutDuplicateOfferTests: XCTestCase {
    private let now = at(4 * 3600)
    private let ownership = OwnershipOverride()
    private let defaults = freshDefaults()
    private let health = DupeHealth()
    private var notified: [Date] = []
    /// What the one Apple Health workout read answers. nil = a failed / locked read (91h).
    private var read: StrapWorkoutHistoryRead? = StrapWorkoutHistoryRead()
    /// Every span the inbox asked Health about.
    private var readSpans: [DateInterval] = []

    override func setUp() { super.setUp(); ownership.install(.strapOwnsAllTime) }
    override func tearDown() { ownership.restore(); super.tearDown() }

    private func makeInbox() -> StrapDetectedWorkouts {
        StrapDetectedWorkouts(defaults: defaults, writer: health,
                              historyWindows: { [unowned self] span in
                                  self.readSpans.append(span)
                                  return self.read
                              },
                              notify: { [unowned self] item in self.notified.append(item.start); return true },
                              zones: { HeartRateZones(percentOfMax: 185) }, isStrapChosen: { true },
                              clock: { [unowned self] in self.now })
    }

    // MARK: (A) The continuation: the strap's record opens seconds after our workout ends

    /// The owner's shape, through the app's own dedup list: our indoor walk ran 18:01:55 → 18:52:49.5
    /// and the strap's record starts 1.5 s later. `judge` must refuse it, with no Health read at all.
    func testTheStrapsRecordStartingSecondsAfterOurOwnWorkoutIsNeverOffered() throws {
        let ourWalk = DateInterval(start: at(0), end: at(50 * 60 + 54.5))
        OwnWorkoutWindows(defaults).record(start: ourWalk.start, end: ourWalk.end, now: ourWalk.end)
        let inbox = makeInbox()

        let continuation = try Record.parsed(start: ourWalk.end.addingTimeInterval(1.5), minutes: 48, sport: 0x34)
        XCTAssertEqual(inbox.judge(continuation, timeline: strapTimeline, owned: true, now: now), .drop(.inHistory),
                       "1.5 s after our End is the same workout, not a new one")
        XCTAssertTrue(inbox.items.isEmpty)

        // A genuine workout 20 minutes later is still offered: the gap didn't swallow the next session.
        let genuine = try Record.parsed(start: ourWalk.end.addingTimeInterval(20 * 60), minutes: 25)
        XCTAssertEqual(inbox.judge(genuine, timeline: strapTimeline, owned: true, now: now), .keep)
        XCTAssertEqual(inbox.items.map(\.start), [genuine.summary.start])
        XCTAssertGreaterThan(genuine.summary.start.timeIntervalSince(ourWalk.end), HelioStrapWorkoutKeep.adjoinGap)
    }

    /// THE OWNER'S LIVE INBOX: the duplicate is already pending when the fix arrives, so it has to be
    /// removed by the next reconcile rather than only refused on re-delivery.
    func testAPendingContinuationDuplicateIsRemovedOnTheNextReconcile() async throws {
        let ourWalk = DateInterval(start: at(0), end: at(50 * 60 + 54.5))
        // Judged and kept before the own window existed (the strap's record reached us first).
        let inbox = makeInbox()
        let continuation = try Record.parsed(start: ourWalk.end.addingTimeInterval(1.5), minutes: 48, sport: 0x34)
        XCTAssertEqual(inbox.judge(continuation, timeline: strapTimeline, owned: true, now: now), .keep)
        XCTAssertEqual(inbox.items.count, 1)

        OwnWorkoutWindows(defaults).record(start: ourWalk.start, end: ourWalk.end, now: ourWalk.end)
        await inbox.reconcile()
        XCTAssertTrue(inbox.items.isEmpty, "the pending duplicate is gone")
        XCTAssertTrue(notified.isEmpty, "and it was never announced")
        XCTAssertTrue(makeInbox().state.pending.isEmpty, "the removal is persisted")
    }

    /// Same removal, driven by OUR OWN workout as Apple Health lists it rather than the local list.
    func testAPendingDuplicateOfOurHealthWorkoutIsRemovedOnReconcile() async throws {
        let inbox = makeInbox()
        let ourWalk = DateInterval(start: at(0), end: at(50 * 60 + 54.5))
        let continuation = try Record.parsed(start: ourWalk.end.addingTimeInterval(1.5), minutes: 48, sport: 0x34)
        XCTAssertEqual(inbox.judge(continuation, timeline: strapTimeline, owned: true, now: now), .keep)

        read = StrapWorkoutHistoryRead(own: [ourWalk])
        await inbox.reconcile()
        XCTAssertTrue(inbox.items.isEmpty)
        XCTAssertTrue(notified.isEmpty)
    }

    // MARK: (B) Another app's workout in Apple Health

    /// A workout another app recorded with the strap as its heart-rate source: the strap's own record
    /// of it must leave the inbox on the reconcile that first sees it, and must never be announced.
    func testAnotherAppsWorkoutInHealthDropsThePendingRecordAndSuppressesItsNotification() async throws {
        let inbox = makeInbox()
        let theirWorkout = DateInterval(start: at(0), duration: 45 * 60)
        // The strap's record of it: same stretch, a few seconds either side.
        let strapsCopy = try Record.parsed(start: at(3), minutes: 44.5, sport: 0x34)
        XCTAssertEqual(inbox.judge(strapsCopy, timeline: strapTimeline, owned: true, now: now), .keep,
                       "nothing known about it yet")
        XCTAssertEqual(inbox.items.count, 1)

        read = StrapWorkoutHistoryRead(otherSources: [theirWorkout])
        await inbox.reconcile()
        XCTAssertTrue(inbox.items.isEmpty, "the other app already has this workout in Apple Health")
        XCTAssertTrue(notified.isEmpty, "no 'Workout recorded by your strap' for it")

        // And the cached other-source window keeps it out on every re-delivery, including after a relaunch.
        XCTAssertEqual(inbox.judge(strapsCopy, timeline: strapTimeline, owned: true, now: now), .drop(.inHealth))
        XCTAssertEqual(makeInbox().state.otherSourceHistory.map(\.interval), [theirWorkout], "persisted")
        XCTAssertEqual(makeInbox().judge(strapsCopy, timeline: strapTimeline, owned: true, now: now), .drop(.inHealth),
                       "and consulted by judge after a relaunch")
    }

    /// The strap's record of another app's workout can also START after that workout ends (shape A's
    /// timing with shape B's owner), so the adjoin gap applies to the other-source list too.
    func testAnotherAppsWorkoutAlsoCoversARecordThatStartsJustAfterIt() async throws {
        let inbox = makeInbox()
        let theirWorkout = DateInterval(start: at(0), duration: 45 * 60)
        read = StrapWorkoutHistoryRead(otherSources: [theirWorkout])
        await inbox.reconcile()

        let continuation = try Record.parsed(start: theirWorkout.end.addingTimeInterval(2), minutes: 20, sport: 0x34)
        XCTAssertEqual(inbox.judge(continuation, timeline: strapTimeline, owned: true, now: now), .drop(.inHealth))

        let genuine = try Record.parsed(start: theirWorkout.end.addingTimeInterval(20 * 60), minutes: 20)
        XCTAssertEqual(inbox.judge(genuine, timeline: strapTimeline, owned: true, now: now), .keep)
    }

    /// Another app's workout must not make OUR OWN cache lie: the two halves land in their own lists.
    func testTheReadSplitsOurWorkoutsFromOtherAppsAndKeepsBothLists() async throws {
        let ours = DateInterval(start: at(0), duration: 1500)
        let theirs = DateInterval(start: at(2 * 3600), duration: 1500)
        read = StrapWorkoutHistoryRead(own: [ours], otherSources: [theirs])
        let inbox = makeInbox()
        await inbox.reconcile()
        XCTAssertEqual(inbox.state.history.map(\.interval), [ours])
        XCTAssertEqual(inbox.state.otherSourceHistory.map(\.interval), [theirs])
        XCTAssertEqual(readSpans.count, 1, "one Health read, not two")
    }

    // MARK: Fail-closed (91h): a read that failed is never "no workouts"

    /// A nil read keeps BOTH caches and announces nothing. Mutant: nil treated as empty — the
    /// other-source cache would be cleared, the record would be announced, and the duplicate returns.
    func testAFailedOrLockedReadKeepsBothCachesAndPostsNothing() async throws {
        let ours = DateInterval(start: at(0), duration: 1500)
        let theirs = DateInterval(start: at(2 * 3600), duration: 45 * 60)
        read = StrapWorkoutHistoryRead(own: [ours], otherSources: [theirs])
        let inbox = makeInbox()
        await inbox.reconcile()

        // A record kept while Health was readable but before its covering workout existed.
        let fresh = try Record.parsed(start: at(-3 * 3600), minutes: 25)
        XCTAssertEqual(inbox.judge(fresh, timeline: strapTimeline, owned: true, now: now), .keep)
        notified.removeAll()

        read = nil   // locked phone / query error
        await inbox.reconcile()
        XCTAssertEqual(inbox.state.history.map(\.interval), [ours], "our cache is kept")
        XCTAssertEqual(inbox.state.otherSourceHistory.map(\.interval), [theirs], "the other-source cache is kept")
        XCTAssertTrue(notified.isEmpty, "a pass that couldn't read Health announces nothing")

        // The kept other-source cache still covers the other app's workout.
        let strapsCopy = try Record.parsed(start: theirs.start.addingTimeInterval(3), minutes: 44.5, sport: 0x34)
        XCTAssertEqual(inbox.judge(strapsCopy, timeline: strapTimeline, owned: true, now: now), .drop(.inHealth))
        XCTAssertEqual(makeInbox().state.otherSourceHistory.map(\.interval), [theirs], "and survives a relaunch")

        read = StrapWorkoutHistoryRead(own: [ours], otherSources: [theirs])   // readable again
        await inbox.reconcile()
        XCTAssertEqual(notified, [at(-3 * 3600)], "announced once the read works")
    }

    /// An EMPTY successful read is a real answer and clears the other-source cache — Health genuinely
    /// no longer holds that workout (the other app's workout was deleted). It is not fail-closed,
    /// because the dedup it feeds can only ever remove an offer.
    func testAnEmptySuccessfulReadClearsTheOtherSourceCache() async throws {
        read = StrapWorkoutHistoryRead(otherSources: [DateInterval(start: at(0), duration: 45 * 60)])
        let inbox = makeInbox()
        await inbox.reconcile()
        XCTAssertEqual(inbox.state.otherSourceHistory.count, 1)

        read = StrapWorkoutHistoryRead()
        await inbox.reconcile()
        XCTAssertTrue(inbox.state.otherSourceHistory.isEmpty)
    }

    // MARK: Storage

    /// The stored state from BEFORE `otherSourceHistory` existed must decode, not reset the inbox.
    ///
    /// Swift's synthesized `Decodable` init throws on a missing key, and the loader is
    /// `try? decode(...) ?? StrapWorkoutInboxState()` — so a synthesized init would silently wipe
    /// every existing install's pending records, discards, saves, cursors and announced set on the
    /// first launch after this field was added.
    func testTheStateDecodesFromTheJSONShapeShippedBeforeTheOtherSourceList() throws {
        let item = StrapDetectedWorkout(try Record.parsed(start: at(-3 * 3600), minutes: 25), timeline: strapTimeline)
        var shipped = StrapWorkoutInboxState()
        shipped.pending = [item]
        shipped.discarded = [.init(start: at(-10 * 3600), end: at(-9 * 3600))]
        shipped.saved = [.init(start: at(-20 * 3600), end: at(-19 * 3600))]
        shipped.history = [.init(start: at(-30 * 3600), end: at(-29 * 3600))]
        shipped.announced = [at(-3 * 3600)]
        shipped.cursors = [strapTimeline.rawValue: at(-3 * 3600)]

        // The old shape is this JSON with the new key removed.
        var json = try XCTUnwrap(try JSONSerialization.jsonObject(with: JSONEncoder().encode(shipped)) as? [String: Any])
        XCTAssertNotNil(json.removeValue(forKey: "otherSourceHistory"), "the field is encoded, so removing it is the old shape")
        let old = try JSONSerialization.data(withJSONObject: json)

        let decoded = try JSONDecoder().decode(StrapWorkoutInboxState.self, from: old)
        XCTAssertEqual(decoded.pending, [item], "the pending records survive the upgrade")
        XCTAssertEqual(decoded.discarded, shipped.discarded)
        XCTAssertEqual(decoded.saved, shipped.saved)
        XCTAssertEqual(decoded.history, shipped.history)
        XCTAssertEqual(decoded.announced, shipped.announced)
        XCTAssertEqual(decoded.cursors, shipped.cursors)
        XCTAssertTrue(decoded.otherSourceHistory.isEmpty, "the new list starts empty, filled by the next reconcile")

        // And through the real loader, from the real key.
        defaults.set(old, forKey: StrapDetectedWorkouts.key)
        XCTAssertEqual(makeInbox().state.pending, [item], "an existing install's inbox is not reset")
    }

    /// The other-source cache is pruned on the same schedule as our own.
    func testTheOtherSourceCacheIsPrunedWithTheRestOfTheBookkeeping() async throws {
        let old = DateInterval(start: at(-5 * 86_400), duration: 1500)
        read = StrapWorkoutHistoryRead(own: [old], otherSources: [old])
        let inbox = makeInbox()
        await inbox.reconcile()
        XCTAssertTrue(inbox.state.otherSourceHistory.isEmpty, "older than the inbox's bookkeeping window")
        XCTAssertTrue(inbox.state.history.isEmpty, "same rule as our own cache")
    }
}
