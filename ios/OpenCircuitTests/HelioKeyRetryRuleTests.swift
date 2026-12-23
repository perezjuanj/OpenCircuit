import XCTest
import OpenCircuitKit
import SwiftData
import ZeppKit
@testable import OpenCircuit

// Decision 122 (#487): the pure retry rule (`HelioKeyRetryRule`), its store (`HelioKeyTrustStore`) and
// the one-time migration. Every time is synthetic and in the past; no Keychain is touched.

/// 2026-09-20T12:00:00Z.
private let t0 = Date(timeIntervalSince1970: 1_789_862_400 + 12 * 3600)

private func minutes(_ m: Double) -> TimeInterval { m * 60 }

@MainActor
final class HelioKeyRetryRuleTests: XCTestCase {
    private var suites: [String] = []

    override func tearDown() {
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        suites.removeAll()
        containers.removeAll()
        super.tearDown()
    }

    private func freshDefaults() -> UserDefaults {
        let suite = "HelioKeyRetryRuleTests.\(UUID().uuidString)"
        suites.append(suite)
        return UserDefaults(suiteName: suite)!
    }

    private func proven(at date: Date = t0.addingTimeInterval(-86_400)) -> HelioKeyTrust {
        HelioKeyTrust(acceptedAt: date)
    }

    // MARK: 122d: an unproven key is rejected on the first refusal

    func testAnUnprovenKeyIsRejectedOnTheFirstRefusal() {
        var trust = HelioKeyTrust()
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: t0), .authenticate, "a new key is tried")
        XCTAssertEqual(HelioKeyRetryRule.refused(&trust, now: t0), .rejected)
        XCTAssertTrue(trust.rejected)
        XCTAssertEqual(trust.refusals, 1)
    }

    func testAnUnprovenRejectedKeyIsNeverRetriedByItself() {
        var trust = HelioKeyTrust()
        HelioKeyRetryRule.refused(&trust, now: t0)
        for later: TimeInterval in [minutes(1), minutes(61), 6 * 3600, 30 * 86_400] {
            for attempt in [HelioKeyAttempt.automatic, .opened] {
                XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: attempt, now: t0.addingTimeInterval(later)), .holdRejected,
                               "\(attempt) after \(later) s")
            }
        }
        XCTAssertNil(HelioKeyRetryRule.nextAutomaticTry(trust))
        // It gets "Try again" (122d), at most once every 10 s.
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .byHand, now: t0.addingTimeInterval(1)), .authenticate)
        HelioKeyRetryRule.attemptStarted(&trust, attempt: .byHand, now: t0.addingTimeInterval(1))
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .byHand, now: t0.addingTimeInterval(10.5)), .holdRejected)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .byHand, now: t0.addingTimeInterval(11)), .authenticate)
    }

    // MARK: 122b: a proven key gets spaced retries; the 4th refusal in a row marks it

    func testAProvenKeyIsMarkedOnlyOnTheFourthRefusalInARow() {
        var trust = proven()
        var now = t0
        for n in 1...3 {
            XCTAssertEqual(HelioKeyRetryRule.refused(&trust, now: now), .willRetry, "refusal \(n)")
            XCTAssertFalse(trust.rejected)
            XCTAssertEqual(trust.refusals, n)
            now = now.addingTimeInterval(HelioKeyRetryRule.spacingAfter(refusals: n))
        }
        XCTAssertEqual(HelioKeyRetryRule.refused(&trust, now: now), .rejected)
        XCTAssertTrue(trust.rejected)
        XCTAssertEqual(trust.firstRefusalAt, t0)
        XCTAssertEqual(trust.lastRefusalAt, now)
    }

    func testTheSpacingTableHoldsAutomaticAttemptsBack() {
        XCTAssertEqual(HelioKeyRetryRule.spacing, [60, 900, 3600])
        var trust = proven()
        var now = t0
        for n in 1...3 {
            HelioKeyRetryRule.refused(&trust, now: now)
            let wait = HelioKeyRetryRule.spacing[n - 1]
            XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: now.addingTimeInterval(wait - 1)), .holdRefused,
                           "refusal \(n): one second early")
            XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: now.addingTimeInterval(wait)), .authenticate,
                           "refusal \(n): on time")
            XCTAssertEqual(HelioKeyRetryRule.nextAutomaticTry(trust), now.addingTimeInterval(wait))
            now = now.addingTimeInterval(wait)
            HelioKeyRetryRule.attemptStarted(&trust, attempt: .automatic, now: now)
        }
    }

    func testOpeningTheAppRetriesAtOnceButAtMostOnceAMinute() {
        var trust = proven()
        HelioKeyRetryRule.refused(&trust, now: t0)
        HelioKeyRetryRule.refused(&trust, now: t0.addingTimeInterval(60))
        // After the 2nd refusal the automatic wait is 15 min; opening the app needs only a minute.
        let refusedAt = t0.addingTimeInterval(60)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .opened, now: refusedAt.addingTimeInterval(59)), .holdRefused)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .opened, now: refusedAt.addingTimeInterval(60)), .authenticate)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: refusedAt.addingTimeInterval(60)), .holdRefused)
        // An attempt that started (and didn't end in a refusal: the link went, or the strap was busy)
        // restarts the minute.
        HelioKeyRetryRule.attemptStarted(&trust, attempt: .opened, now: refusedAt.addingTimeInterval(60))
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .opened, now: refusedAt.addingTimeInterval(100)), .holdRefused)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: refusedAt.addingTimeInterval(60 + 899)), .holdRefused,
                       "an automatic attempt waits the table from the last try")
    }

    // MARK: 122c: a rejected proven key is tried again every 6 h, and by hand

    func testARejectedProvenKeyIsTriedAgainEverySixHours() {
        var trust = proven()
        trust.refusals = 3
        trust.lastRefusalAt = t0
        HelioKeyRetryRule.refused(&trust, now: t0)
        XCTAssertTrue(trust.rejected)
        for attempt in [HelioKeyAttempt.automatic, .opened] {
            XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: attempt, now: t0.addingTimeInterval(6 * 3600 - 1)), .holdRejected)
            XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: attempt, now: t0.addingTimeInterval(6 * 3600)), .authenticate)
        }
        // Refused again: still rejected, and the next try is 6 h later again.
        let later = t0.addingTimeInterval(6 * 3600)
        HelioKeyRetryRule.attemptStarted(&trust, attempt: .automatic, now: later)
        XCTAssertEqual(HelioKeyRetryRule.refused(&trust, now: later), .rejected)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: later.addingTimeInterval(3600)), .holdRejected)
        XCTAssertEqual(HelioKeyRetryRule.nextAutomaticTry(trust), later.addingTimeInterval(6 * 3600))
        // "Try again" any time, at most once every 10 s.
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .byHand, now: later.addingTimeInterval(1)), .authenticate)
    }

    func testAnAcceptanceClearsEverything() {
        for state in [HelioKeyTrust(), proven()] {
            var trust = state
            HelioKeyRetryRule.refused(&trust, now: t0)
            HelioKeyRetryRule.refused(&trust, now: t0.addingTimeInterval(120))
            HelioKeyRetryRule.attemptStarted(&trust, attempt: .byHand, now: t0.addingTimeInterval(200))
            let acceptedAt = t0.addingTimeInterval(300)
            HelioKeyRetryRule.accepted(&trust, now: acceptedAt)
            XCTAssertEqual(trust, HelioKeyTrust(acceptedAt: acceptedAt), "only the proof is left")
            XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: acceptedAt), .authenticate)
            XCTAssertEqual(HelioKeyRetryRule.refused(&trust, now: acceptedAt.addingTimeInterval(1)), .willRetry,
                           "the count starts again, and the key is proven now")
        }
    }

    func testASearchPastAnotherStrapIsNeverHeldBack() {
        var trust = proven()
        HelioKeyRetryRule.refused(&trust, now: t0)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .search, now: t0.addingTimeInterval(1)), .authenticate)
    }

    func testAClockThatWentBackDoesNotHoldTheKeyForever() {
        var trust = proven()
        HelioKeyRetryRule.refused(&trust, now: t0)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: t0.addingTimeInterval(-86_400)), .authenticate)
        HelioKeyRetryRule.attemptStarted(&trust, attempt: .automatic, now: t0.addingTimeInterval(-86_400))
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: t0.addingTimeInterval(-86_400 + 30)), .holdRefused,
                       "the one try on the new clock was taken, so the table holds on it even before that try ends")
        HelioKeyRetryRule.refused(&trust, now: t0.addingTimeInterval(-86_400 + 30))
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: t0.addingTimeInterval(-86_400 + 31)), .holdRefused,
                       "from there the table holds again on the new clock")
    }

    /// 122m: the one try a clock that went back gets holds the table on the new clock whatever it
    /// ended in: a refusal, or nothing at all (a timeout, a dropped link, a killed app).
    func testAClockThatWentBackGetsOneTryWhateverItEndsIn() {
        let back = t0.addingTimeInterval(-3600)
        for endsInRefusal in [false, true] {
            var trust = proven()
            HelioKeyRetryRule.refused(&trust, now: t0)
            XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: back), .authenticate, "one try")
            HelioKeyRetryRule.attemptStarted(&trust, attempt: .automatic, now: back)
            if endsInRefusal { HelioKeyRetryRule.refused(&trust, now: back.addingTimeInterval(2)) }
            let wait = endsInRefusal ? 900.0 : 60.0
            let tried = endsInRefusal ? back.addingTimeInterval(2) : back
            XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: tried.addingTimeInterval(wait - 1)), .holdRefused,
                           "the table holds on the new clock (refusal: \(endsInRefusal))")
            XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .automatic, now: tried.addingTimeInterval(wait)), .authenticate,
                           "and runs out on the new clock (refusal: \(endsInRefusal))")
            XCTAssertEqual(HelioKeyRetryRule.nextAutomaticTry(trust), tried.addingTimeInterval(wait))
        }
    }

    /// 122m: the same for "Try again"'s 10 s, and for a rejected proven key's 6 h.
    func testAClockThatWentBackGetsOneTryByHandAndForARejectedKey() {
        let back = t0.addingTimeInterval(-3600)
        var trust = HelioKeyTrust()
        HelioKeyRetryRule.refused(&trust, now: t0)
        HelioKeyRetryRule.attemptStarted(&trust, attempt: .byHand, now: t0)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .byHand, now: back), .authenticate, "one try by hand")
        HelioKeyRetryRule.attemptStarted(&trust, attempt: .byHand, now: back)
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .byHand, now: back.addingTimeInterval(9)), .holdRejected,
                       "then 10 s on the new clock, though that try never answered")
        XCTAssertEqual(HelioKeyRetryRule.gate(trust, attempt: .byHand, now: back.addingTimeInterval(10)), .authenticate)

        var rejected = proven()
        for n in 0..<4 { HelioKeyRetryRule.refused(&rejected, now: t0.addingTimeInterval(TimeInterval(n))) }
        XCTAssertTrue(rejected.rejected)
        XCTAssertEqual(HelioKeyRetryRule.gate(rejected, attempt: .automatic, now: back), .authenticate, "one try")
        HelioKeyRetryRule.attemptStarted(&rejected, attempt: .automatic, now: back)
        XCTAssertEqual(HelioKeyRetryRule.gate(rejected, attempt: .automatic, now: back.addingTimeInterval(6 * 3600 - 1)), .holdRejected)
        XCTAssertEqual(HelioKeyRetryRule.gate(rejected, attempt: .automatic, now: back.addingTimeInterval(6 * 3600)), .authenticate)
    }

    /// 122b's table, written out here so the sweep doesn't take the code under test as its oracle.
    private func expectedSpacing(afterRefusals n: Int) -> TimeInterval {
        let table: [TimeInterval] = [60, 900, 3600]
        return table[min(max(n, 1), table.count) - 1]
    }

    // MARK: 122j: sweep every ordering of refusals and acceptances with an injected clock

    /// Every sequence of up to 7 events (refused, accepted, a relaunch, a foreground opening), each at
    /// every gap the table cares about, with automatic attempts tried every 30 s between them. The
    /// invariants: a proven key is never rejected before 4 refusals in a row; no two automatic
    /// attempts are closer than the table; an acceptance always clears everything; an unproven key is
    /// marked on its first refusal.
    func testSweepOfRefusalAndAcceptanceOrderings() throws {
        enum Step: CaseIterable { case refused, accepted, relaunch, opened }
        var sequences: [[Step]] = [[]]
        for _ in 0..<5 { sequences = sequences.flatMap { s in Step.allCases.map { s + [$0] } } }
        var checked = 0
        for startProven in [false, true] {
            for sequence in sequences {
                let defaults = freshDefaults()
                defaults.set(true, forKey: HelioKeyTrustStore.migratedKey)
                var store = HelioKeyTrustStore(defaults: defaults)
                if startProven { store.recordAcceptance(now: t0.addingTimeInterval(-3600)) }
                var now = t0
                var inARow = 0
                var lastAutomatic: (at: Date, refusals: Int)?
                func tryAutomatic() {
                    let trust = store.trust
                    if store.gate(attempt: .automatic, now: now) == .authenticate, trust.refusals > 0, !trust.rejected {
                        XCTAssertGreaterThanOrEqual(now.timeIntervalSince(trust.lastRefusalAt!),
                                                    expectedSpacing(afterRefusals: trust.refusals), "\(sequence)")
                        if let last = lastAutomatic, last.refusals == trust.refusals {
                            XCTAssertGreaterThanOrEqual(now.timeIntervalSince(last.at),
                                                        expectedSpacing(afterRefusals: trust.refusals), "\(sequence)")
                        }
                        store.attemptStarted(.automatic, now: now)
                        lastAutomatic = (now, trust.refusals)
                    }
                }
                for step in sequence {
                    for _ in 0..<4 { now = now.addingTimeInterval(30); tryAutomatic() }
                    switch step {
                    case .refused:
                        let wasProven = store.trust.isProven
                        let (verdict, trust) = store.recordRefusal(now: now)
                        inARow += 1
                        if !wasProven {
                            XCTAssertEqual(verdict, .rejected, "an unproven key is marked on its first refusal: \(sequence)")
                        } else if inARow < HelioKeyRetryRule.refusalsToReject, !trust.rejected {
                            XCTAssertEqual(verdict, .willRetry, "\(sequence)")
                        }
                        if wasProven, inARow < HelioKeyRetryRule.refusalsToReject {
                            XCTAssertFalse(store.isRejected, "a proven key before 4 in a row: \(sequence)")
                        }
                        if verdict == .rejected, wasProven { XCTAssertGreaterThanOrEqual(inARow, HelioKeyRetryRule.refusalsToReject) }
                    case .accepted:
                        store.recordAcceptance(now: now)
                        inARow = 0
                        lastAutomatic = nil
                        XCTAssertEqual(store.trust, HelioKeyTrust(acceptedAt: now), "\(sequence)")
                        XCTAssertFalse(store.isRejected)
                    case .relaunch:
                        store = HelioKeyTrustStore(defaults: defaults)   // a kill and a relaunch: nothing in memory
                        XCTAssertNil(store.migrateOnce(hasSavedStrap: true, lastCompletedSync: now, now: now),
                                     "the migration ran at install, never again: \(sequence)")
                    case .opened:
                        if store.gate(attempt: .opened, now: now) == .authenticate { store.attemptStarted(.opened, now: now) }
                    }
                }
                checked += 1
            }
        }
        XCTAssertEqual(checked, 2 * Int(pow(4.0, 5.0)))
    }

    // MARK: The store: one value, kill-safe, cleared with the key

    func testEveryStepIsOneWriteThatSurvivesAKill() {
        let defaults = freshDefaults()
        let steps: [(String, (HelioKeyTrustStore) -> Void, (HelioKeyTrust) -> Bool)] = [
            ("accepted", { $0.recordAcceptance(now: t0) }, { $0.acceptedAt == t0 && $0.refusals == 0 }),
            ("refused", { $0.recordRefusal(now: t0.addingTimeInterval(60)) }, { $0.refusals == 1 && !$0.rejected }),
            ("attempt", { $0.attemptStarted(.automatic, now: t0.addingTimeInterval(120)) },
             { $0.lastTriedAt == t0.addingTimeInterval(120) && $0.refusals == 1 }),
            ("refused", { $0.recordRefusal(now: t0.addingTimeInterval(180)) }, { $0.refusals == 2 }),
            ("refused", { $0.recordRefusal(now: t0.addingTimeInterval(1200)) }, { $0.refusals == 3 && !$0.rejected }),
            ("refused", { $0.recordRefusal(now: t0.addingTimeInterval(6000)) }, { $0.refusals == 4 && $0.rejected }),
            ("attempt", { $0.attemptStarted(.byHand, now: t0.addingTimeInterval(7000)) },
             { $0.lastHandTryAt == t0.addingTimeInterval(7000) && $0.rejected }),
            ("accepted", { $0.recordAcceptance(now: t0.addingTimeInterval(7001)) },
             { $0 == HelioKeyTrust(acceptedAt: t0.addingTimeInterval(7001)) }),
        ]
        for (name, step, check) in steps {
            step(HelioKeyTrustStore(defaults: defaults))
            // Killed right after the step: a new process reads it back whole.
            XCTAssertTrue(check(HelioKeyTrustStore(defaults: defaults).trust), "after \(name)")
        }
        XCTAssertEqual(Array(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix("helio.") }).sorted(),
                       [HelioKeyTrustStore.key], "one value holds it all")
    }

    func testAKillMidAuthStillSpacesTheNextTry() {
        let defaults = freshDefaults()
        let store = HelioKeyTrustStore(defaults: defaults)
        store.recordAcceptance(now: t0.addingTimeInterval(-3600))
        store.recordRefusal(now: t0)
        store.attemptStarted(.automatic, now: t0.addingTimeInterval(60))
        // Killed before the strap answered: the relaunched process still waits the table from that try.
        let relaunched = HelioKeyTrustStore(defaults: defaults)
        XCTAssertEqual(relaunched.gate(attempt: .automatic, now: t0.addingTimeInterval(100)), .holdRefused)
        XCTAssertEqual(relaunched.gate(attempt: .automatic, now: t0.addingTimeInterval(120)), .authenticate)
    }

    func testClearForgetsWhatTheStrapSaidAboutTheOldKey() {
        let defaults = freshDefaults()
        let store = HelioKeyTrustStore(defaults: defaults)
        store.recordAcceptance(now: t0)
        store.recordRefusal(now: t0.addingTimeInterval(60))
        defaults.set(true, forKey: HelioKeyTrustStore.legacyRejectedKey)
        store.clear()
        XCTAssertEqual(store.trust, HelioKeyTrust(), "a new key starts unproven")
        XCTAssertNil(defaults.object(forKey: HelioKeyTrustStore.legacyRejectedKey))
    }

    // MARK: 122e: the one-time migration

    func testTheMigrationClearsAnOldMarkOnceAndProvesAnExistingInstallsKey() {
        let defaults = freshDefaults()
        defaults.set(true, forKey: HelioKeyTrustStore.legacyRejectedKey)
        let store = HelioKeyTrustStore(defaults: defaults)
        let lastSync = t0.addingTimeInterval(-7200)
        XCTAssertEqual(store.migrateOnce(hasSavedStrap: true, lastCompletedSync: lastSync, now: t0),
                       .init(clearedOldMark: true, proven: true))
        XCTAssertNil(defaults.object(forKey: HelioKeyTrustStore.legacyRejectedKey))
        XCTAssertFalse(store.isRejected, "a fresh start under 122b")
        XCTAssertEqual(store.trust.acceptedAt, lastSync)
        XCTAssertEqual(store.gate(attempt: .automatic, now: t0), .authenticate)
        // Its first refusal after the update is a retry, not a mark.
        XCTAssertEqual(store.recordRefusal(now: t0).verdict, .willRetry)
    }

    func testTheMigrationRunsOnlyOnceSoALaterKeyStartsUnproven() {
        let defaults = freshDefaults()
        let store = HelioKeyTrustStore(defaults: defaults)
        XCTAssertNotNil(store.migrateOnce(hasSavedStrap: true, lastCompletedSync: t0.addingTimeInterval(-60), now: t0))
        // The person replaces the key (a typo, say): `save` clears the trust.
        store.clear()
        // Every later launch: the migration doesn't run, so the replacement isn't proven by the old sync.
        for launch in 1...3 {
            XCTAssertNil(HelioKeyTrustStore(defaults: defaults).migrateOnce(hasSavedStrap: true,
                                                                            lastCompletedSync: t0, now: t0.addingTimeInterval(Double(launch))))
        }
        XCTAssertFalse(store.trust.isProven)
        XCTAssertEqual(store.recordRefusal(now: t0.addingTimeInterval(10)).verdict, .rejected, "the typo is reported at once")
        // And a mark made under the new rules survives every later launch.
        for _ in 1...3 { _ = HelioKeyTrustStore(defaults: defaults).migrateOnce(hasSavedStrap: true, lastCompletedSync: t0, now: t0) }
        XCTAssertTrue(HelioKeyTrustStore(defaults: defaults).isRejected)
    }

    func testTheMigrationLeavesAKeyUnprovenWithoutASavedStrapOrACompletedSync() {
        for (saved, sync) in [(false, Optional(t0)), (true, nil), (false, nil)] {
            let store = HelioKeyTrustStore(defaults: freshDefaults())
            XCTAssertEqual(store.migrateOnce(hasSavedStrap: saved, lastCompletedSync: sync, now: t0)?.proven, false)
            XCTAssertFalse(store.trust.isProven)
        }
    }

    // MARK: 122m: history that strap already synced proves the key, after a reset took the stamp

    private let strapTimeline = SyncDeviceID(rawValue: "zeppos:5B1E4C2A-0000-4000-8000-0000000000D7")
    private let otherStrapTimeline = SyncDeviceID(rawValue: "zeppos:5B1E4C2A-0000-4000-8000-0000000000E8")
    private var containers: [ModelContainer] = []

    private func memoryContainer() throws -> ModelContainer {
        let container = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(container)
        return container
    }

    /// An install updated from an old build: a rejected mark, a saved strap, a completed sync's stamp,
    /// and then "Reset sync state" (the real one) taking the stamp.
    private func oldInstallAfterAReset() -> UserDefaults {
        let defaults = freshDefaults()
        defaults.set(true, forKey: HelioKeyTrustStore.legacyRejectedKey)
        HelioWakeState(defaults).lastCompletedSync = t0.addingTimeInterval(-86_400)
        let reset = SyncStateReset(defaults: defaults, syncRunning: { false }, workoutRunning: { false }, clearStrapBusyLatch: {})
        XCTAssertEqual(reset.run(), .done)
        XCTAssertNil(HelioWakeState(defaults).lastCompletedSync, "the reset took the stamp")
        XCTAssertNotNil(defaults.object(forKey: HelioKeyTrustStore.legacyRejectedKey), "and left the key's state")
        return defaults
    }

    /// The Keychain-backed store, its migration's evidence injected; only its trust record is read.
    private func keyStore(_ defaults: UserDefaults, container: @escaping @MainActor () -> ModelContainer?) -> HelioKeyStore {
        HelioKeyStore(service: "com.standardsoftwaresolutions.opencircuit.tests.helio.migration", account: "t", defaults: defaults,
                      runsMigration: true,
                      migrationEvidence: .init(afterFirstUnlock: { true }, savedTimeline: { [strapTimeline] in strapTimeline },
                                               container: container))
    }

    func testHistoryThatStrapSyncedProvesTheKeyAfterAResetTookTheStamp() throws {
        let defaults = oldInstallAfterAReset()
        let container = try memoryContainer()
        try LocalStore(container.mainContext).setHelioFetchCursor(.activity, to: t0.addingTimeInterval(-90_000), device: strapTimeline)
        let store = keyStore(defaults, container: { container })
        let trust = try XCTUnwrap(store.trust)
        XCTAssertTrue(trust.trust.isProven, "the saved strap's own synced history is a completed sync")
        XCTAssertFalse(store.isRejected)
        XCTAssertNil(defaults.object(forKey: HelioKeyTrustStore.legacyRejectedKey), "the old mark is gone")
        XCTAssertTrue(trust.hasMigrated)
        XCTAssertEqual(trust.recordRefusal(now: t0).verdict, .willRetry, "its first refusal after the update is a retry")
    }

    func testWithoutThatStrapsHistoryTheKeyStaysUnprovenAfterAReset() throws {
        let defaults = oldInstallAfterAReset()
        let container = try memoryContainer()
        let local = LocalStore(container.mainContext)
        // The ring's history and another strap's: neither is this strap's.
        local.stageHelioCursor(HelioFetchPlan.cursorName(for: .activity), to: t0.addingTimeInterval(-90_000), device: .ringConn)
        try local.setHelioFetchCursor(.activity, to: t0.addingTimeInterval(-90_000), device: otherStrapTimeline)
        // A cursor of this strap that isn't a fetch watermark (the step ledger) isn't synced history either.
        local.stageHelioCursor(LocalStore.helioStepCursorName, to: t0.addingTimeInterval(-90_000), device: strapTimeline)
        try container.mainContext.save()
        XCTAssertEqual(HelioKeyStore.strapHistorySynced(timeline: otherStrapTimeline, in: container), true, "the fixture has rows")
        let store = keyStore(defaults, container: { container })
        let trust = try XCTUnwrap(store.trust)
        XCTAssertFalse(trust.trust.isProven)
        XCTAssertTrue(trust.hasMigrated)
        XCTAssertNil(defaults.object(forKey: HelioKeyTrustStore.legacyRejectedKey))
        XCTAssertEqual(trust.recordRefusal(now: t0).verdict, .rejected, "an unproven key is marked on its first refusal")
    }

    /// No store open when the key's state is first read: nothing is guessed and nothing waits. The
    /// migration writes nothing and runs on a later read, once the store is open.
    func testTheMigrationWaitsForTheStoreRatherThanGuess() throws {
        let defaults = oldInstallAfterAReset()
        let container = try memoryContainer()
        try LocalStore(container.mainContext).setHelioFetchCursor(.spo2, to: t0.addingTimeInterval(-90_000), device: strapTimeline)
        var open: ModelContainer?
        let store = keyStore(defaults, container: { open })
        XCTAssertFalse(store.isRejected)
        XCTAssertFalse(try XCTUnwrap(store.trust).hasMigrated, "not run")
        XCTAssertNotNil(defaults.object(forKey: HelioKeyTrustStore.legacyRejectedKey), "nothing written")
        XCTAssertNil(defaults.object(forKey: HelioKeyTrustStore.key))
        open = container
        XCTAssertTrue(try XCTUnwrap(store.trust).trust.isProven, "run on the next read, with the store open")
        XCTAssertTrue(try XCTUnwrap(store.trust).hasMigrated)
    }

    func testWithTheStampTheMigrationNeedsNoStore() throws {
        let defaults = freshDefaults()
        defaults.set(true, forKey: HelioKeyTrustStore.legacyRejectedKey)
        HelioWakeState(defaults).lastCompletedSync = t0.addingTimeInterval(-3600)
        let store = keyStore(defaults, container: { nil })
        XCTAssertEqual(try XCTUnwrap(store.trust).trust.acceptedAt, t0.addingTimeInterval(-3600))
        XCTAssertTrue(try XCTUnwrap(store.trust).hasMigrated)
    }

    func testAMigrationStillWaitingNeverProvesAReplacedKeyOrDropsARecordWrittenMeanwhile() {
        // A key saved while the migration waits: its history is the old key's, so the wait ends unproven.
        let replaced = HelioKeyTrustStore(defaults: freshDefaults())
        XCTAssertNil(replaced.migrateOnce(hasSavedStrap: true, lastCompletedSync: nil, now: t0, strapHistorySynced: { nil }))
        replaced.clear()
        XCTAssertNil(replaced.migrateOnce(hasSavedStrap: true, lastCompletedSync: nil, now: t0, strapHistorySynced: { true }))
        XCTAssertFalse(replaced.trust.isProven)

        // A refusal recorded while it waited is kept; the migration only adds the proof it lacks.
        let waited = HelioKeyTrustStore(defaults: freshDefaults())
        XCTAssertNil(waited.migrateOnce(hasSavedStrap: true, lastCompletedSync: nil, now: t0, strapHistorySynced: { nil }))
        waited.recordRefusal(now: t0)
        XCTAssertNotNil(waited.migrateOnce(hasSavedStrap: true, lastCompletedSync: nil, now: t0.addingTimeInterval(60),
                                           strapHistorySynced: { true }))
        XCTAssertEqual(waited.trust.refusals, 1)
        XCTAssertTrue(waited.trust.isProven)
    }

    // MARK: 122i: the diagnostics lines are counts, times and codes only

    func testTheRefusalLineSaysWhatHappenedWithoutTheKey() {
        var trust = proven(at: t0.addingTimeInterval(-90 * 60))
        HelioKeyRetryRule.refused(&trust, now: t0)
        HelioKeyRetryRule.refused(&trust, now: t0)
        let report = HelioKeyRefusalReport(status: 0x25, trust: trust, now: t0, foreground: false, otherTraffic: 3)
        XCTAssertEqual(report.line, "key refused, will retry (status 25, 2 in a row, key last worked 90 min ago, background, "
                       + "other traffic on this connection=3); next automatic try in 15 min or later")
        var unproven = HelioKeyTrust()
        HelioKeyRetryRule.refused(&unproven, now: t0)
        XCTAssertEqual(HelioKeyRefusalReport(status: 0x25, trust: unproven, now: t0, foreground: true, otherTraffic: 0).line,
                       "key marked rejected (status 25, 1 in a row, key never worked on this phone, foreground, "
                       + "other traffic on this connection=0); no automatic try")
        XCTAssertTrue(HelioKeyRefusalReport(status: 0x25, trust: unproven, now: t0, foreground: true, otherTraffic: nil).line
            .contains("other traffic on this connection=not counted"), "nothing counted is never printed as 0")
        XCTAssertTrue(HelioKeyRefusalReport(status: 0x25, trust: unproven, now: t0, foreground: true, otherTraffic: 4, refusingConnections: 3).line
            .contains("other traffic, highest of 3 refusing connections=4"))
    }

    func testTheAcceptanceLineIsOnlyForAnAcceptanceAfterRefusals() {
        XCTAssertNil(HelioKeyAcceptanceReport(before: proven(), now: t0, foreground: true))
        var trust = proven()
        HelioKeyRetryRule.refused(&trust, now: t0)
        let report = HelioKeyAcceptanceReport(before: trust, now: t0.addingTimeInterval(120), foreground: false)
        XCTAssertEqual(report?.line, "key accepted after 1 refusal(s), first 2 min ago (background)")
    }

    // MARK: The reset inventory keeps the key's state

    func testResetSyncStateKeepsWhatTheStrapSaidAboutTheKey() {
        // Decision 119b's reset clears only WHEN a sync runs. Whether the key worked, how many times
        // in a row it was refused, and the rejected mark are about the key: they stay, so a reset can't
        // hand a refused key four more refusals or prove an unproven one.
        let all = SyncStateReset.clearedKeys + SyncStateReset.staleOnlyKeys
        for key in [HelioKeyTrustStore.key, HelioKeyTrustStore.migratedKey, HelioKeyTrustStore.legacyRejectedKey] {
            XCTAssertFalse(all.contains(key), key)
        }
    }
}
