import UIKit
import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 125e/125f (#226): a strap workout record kept while the phone was locked (the Apple Health read
// returned nil, decision 91h) is announced later: when protected data becomes available, when the app
// comes to the front, at the end of each background run. Fail-closed, never twice, never after 24 h.
// Every time and record is synthetic.

private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
private func at(_ s: TimeInterval) -> Date { t0.addingTimeInterval(s) }
private let timeline = SyncDeviceID.timeline(for: .zeppOS(model: "Helio Strap"), identityID: "5B1E4C2A-0000-4000-8000-000000125C01")

@MainActor
final class StrapAnnouncementReaskTests: XCTestCase {
    private var now = t0
    private var suite = ""
    private var defaults: UserDefaults!
    /// nil: Health can't be read (a locked phone).
    private var read: StrapWorkoutHistoryRead? = nil
    private var reads = 0
    private var notified: [Date] = []
    /// What the notification hook answers: false = not handled (retried later).
    private var notifyHandles = true
    /// Suspends inside the notification hook, so two asks overlap.
    private var notifyYields = false
    private var strapChosen = true
    private let ownership = OwnershipOverride()

    override func setUp() {
        super.setUp()
        suite = "strap-announce-reask-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)
        ownership.install(.strapOwnsAllTime)
    }

    override func tearDown() {
        ownership.restore()
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeInbox() -> StrapDetectedWorkouts {
        StrapDetectedWorkouts(defaults: defaults,
                              historyWindows: { [unowned self] _ in self.reads += 1; return self.read },
                              notify: { [unowned self] item in
                                  if self.notifyYields { await Task.yield(); await Task.yield() }
                                  guard self.notifyHandles else { return false }
                                  self.notified.append(item.start)
                                  return true
                              },
                              zones: { HeartRateZones(percentOfMax: 185) },
                              isStrapChosen: { [unowned self] in self.strapChosen }, clock: { [unowned self] in self.now })
    }

    private func record(start: Date, minutes: Int = 30) -> ZeppWorkoutRecord {
        ZeppWorkoutRecord(summary: ZeppWorkoutSummary(start: start, durationSeconds: minutes * 60, kilocalories: 120,
                                                      averageHeartRate: 120, maximumHeartRate: 150, minimumHeartRate: 90,
                                                      sportCode: 0xdf, raw2_13: 1), heartRate: [])
    }

    /// A record a background walk kept with the phone locked: judged, reconciled with a nil read.
    private func keptWhileLocked(_ inbox: StrapDetectedWorkouts) async -> Date {
        let start = at(-3 * 3600)
        inbox.judge(record(start: start), timeline: timeline, owned: true, now: now)
        await inbox.reconcile()
        return start
    }

    func testANilReadAnnouncesNothingAndTheUnlockAnnouncesItOnce() async {
        let inbox = makeInbox()
        let start = await keptWhileLocked(inbox)
        XCTAssertEqual(inbox.items.map(\.start), [start])
        XCTAssertTrue(notified.isEmpty, "fail-closed: no announcement without a successful read")

        let center = NotificationCenter()
        let reask = StrapWorkoutAnnounceReask(strapChosen: { [unowned self] in self.strapChosen }, inbox: { inbox })
        reask.install(center: center)
        // Still locked when a notification arrives: still nothing.
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await reask.lastAsk?.value
        XCTAssertTrue(notified.isEmpty)

        read = StrapWorkoutHistoryRead()   // unlocked: the read succeeds
        now = at(60)
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await reask.lastAsk?.value
        XCTAssertEqual(notified, [start])
        center.post(name: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil)
        await reask.lastAsk?.value
        XCTAssertEqual(notified, [start], "never twice")
    }

    func testTheAppComingToTheFrontAsksAgain() async {
        let inbox = makeInbox()
        let start = await keptWhileLocked(inbox)
        let center = NotificationCenter()
        let reask = StrapWorkoutAnnounceReask(strapChosen: { true }, inbox: { inbox })
        reask.install(center: center)
        read = StrapWorkoutHistoryRead()
        center.post(name: UIApplication.didBecomeActiveNotification, object: nil)
        await reask.lastAsk?.value
        XCTAssertEqual(notified, [start])
    }

    func testNothingIsReadWhenNothingIsOwed() async {
        let inbox = makeInbox()
        read = StrapWorkoutHistoryRead()
        await inbox.reaskIfOwed()
        XCTAssertEqual(reads, 0, "an empty inbox reads nothing")
        let start = await keptWhileLocked(inbox)   // this read succeeds: announced at once
        XCTAssertEqual(notified, [start])
        let readsAfter = reads
        await inbox.reaskIfOwed()
        XCTAssertEqual(reads, readsAfter, "everything announced: nothing read again")
    }

    func testNeverAfterADay() async {
        let inbox = makeInbox()
        _ = await keptWhileLocked(inbox)
        read = StrapWorkoutHistoryRead()
        now = at(-3 * 3600 + 30 * 60 + 24 * 3600 + 1)   // a day and a second after its end
        await inbox.reaskIfOwed()
        XCTAssertTrue(notified.isEmpty)
    }

    func testConcurrentAsksAnnounceOnce() async {
        let inbox = makeInbox()
        let start = await keptWhileLocked(inbox)
        read = StrapWorkoutHistoryRead()
        notifyYields = true
        async let a: Void = inbox.reaskIfOwed()
        async let b: Void = inbox.reaskIfOwed()
        async let c: Void = inbox.reconcile()
        _ = await (a, b, c)
        XCTAssertEqual(notified, [start])
    }

    /// 125f: a background detection that couldn't ask for permission isn't marked announced, so the next
    /// ask (the app in front) announces it.
    func testANotificationThatCouldNotBePostedStaysRetryable() async {
        let inbox = makeInbox()
        read = StrapWorkoutHistoryRead()
        notifyHandles = false
        let start = await keptWhileLocked(inbox)
        XCTAssertTrue(notified.isEmpty)
        XCTAssertFalse(inbox.state.announced.contains(start))
        notifyHandles = true
        await inbox.reaskIfOwed()
        XCTAssertEqual(notified, [start])
    }

    func testWithTheRingChosenNothingIsAsked() async {
        let inbox = makeInbox()
        _ = await keptWhileLocked(inbox)
        strapChosen = false
        read = StrapWorkoutHistoryRead()
        let readsBefore = reads
        let reask = StrapWorkoutAnnounceReask(strapChosen: { [unowned self] in self.strapChosen }, inbox: { inbox })
        await reask.ask()
        XCTAssertEqual(reads, readsBefore)
        XCTAssertTrue(notified.isEmpty)
    }
}
