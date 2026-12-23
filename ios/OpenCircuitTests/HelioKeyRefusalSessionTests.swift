import XCTest
import OpenCircuitKit
import ZeppKit
@testable import OpenCircuit

// Decision 122 (#487) end to end: `HelioSession` against the simulated strap (`FakeZeppDevice`), the
// background run, the #372 search's run-out, and the status the screens show. The key store is a stub
// with a real trust record on a throwaway UserDefaults suite: no Keychain. Every key and time is
// synthetic and in the past.

/// 2026-09-20T12:00:00Z.
private let t0 = Date(timeIntervalSince1970: 1_789_862_400 + 12 * 3600)
private let keyHex = "00112233445566778899aabbccddeeff"
private let otherKeyHex = "ffeeddccbbaa99887766554433221100"
private let strapPrivateKey = Array(UInt8(0x81)...UInt8(0x98))
private let strapRandom = Array(UInt8(0xf0)...UInt8(0xff))
private let strapID = "5B1E4C2A-0000-4000-8000-0000000000D7"

/// A strap holding `authKey`: it accepts `keyHex` only when that is its key.
private func makeStrap(authKey: String) -> FakeZeppDevice {
    let device = FakeZeppDevice(authKey: ZeppHex.bytes(authKey)!, privateKey: strapPrivateKey, random: strapRandom, writeLength: 244)
    device.deviceInfoReply = [0x02, 0x01, 0x0c, 0, 0, 0, 0, 0, 0, 0] + Array("9.9.9.9".utf8) + [0] + Array("1.2.3.4".utf8) + [0]
    return device
}

/// `HelioTransport` over `FakeZeppDevice`; deliveries are queued and handed over by `drain()`.
@MainActor
private final class Transport: HelioTransport {
    let device: FakeZeppDevice
    weak var session: HelioSession?
    private var inbox: [(ZeppCharacteristic, [UInt8]?, Bool)] = []
    private(set) var writes: [ZeppWrite] = []
    var maxWriteLength = 244
    /// The strap hears every write but nothing it says reaches the session: a connection the app
    /// was killed on, or one whose link dropped, before the strap's answer.
    var silent = false
    /// Chunks that aren't this session's (too short for their header), delivered right after the
    /// first auth write and before the strap's answer: someone else's traffic on the link.
    var foreignChunksDuringAuth = 0

    init(device: FakeZeppDevice) { self.device = device }

    func has(_ characteristic: ZeppCharacteristic) -> Bool {
        !([.firmwareRevision, .currentTime] as [ZeppCharacteristic]).contains(characteristic)
    }
    func canNotify(_ characteristic: ZeppCharacteristic) -> Bool {
        has(characteristic) && characteristic != .hardwareRevision
    }
    func write(_ write: ZeppWrite) {
        writes.append(write)
        let authBefore = authMessages
        let replies = device.phoneWrote(write)
        if authMessages > authBefore, foreignChunksDuringAuth > 0 {
            for _ in 0..<foreignChunksDuringAuth { inbox.append((.chunkedRead, [ZeppChunkCodec.chunkMarker], false)) }
            foreignChunksDuringAuth = 0
        }
        if !silent { for n in replies { inbox.append((n.characteristic, n.bytes, false)) } }
    }
    func setNotify(_ characteristic: ZeppCharacteristic, enabled: Bool) { inbox.append((characteristic, nil, enabled)) }
    func read(_ characteristic: ZeppCharacteristic) {}
    func drain() {
        var n = 0
        while !inbox.isEmpty, n < 100_000 {
            n += 1
            let (characteristic, bytes, enabled) = inbox.removeFirst()
            if let bytes { session?.received(characteristic, bytes) } else {
                session?.notificationStateChanged(characteristic, enabled: enabled, failed: false)
            }
        }
    }
    /// Auth messages (endpoint `0x0082`) this connection sent: `04` and `05` make one auth.
    var authMessages: Int { device.receivedEndpoints.filter { $0 == ZeppEndpoint.authentication }.count }
}

/// A key store with a real decision-122 record and no Keychain.
@MainActor
private final class TrustingKeyStore: HelioKeyStoring {
    var text: String? = keyHex
    let trustStore: HelioKeyTrustStore
    init(defaults: UserDefaults) { trustStore = HelioKeyTrustStore(defaults: defaults) }
    func load() -> ZeppAuthKey? { text.flatMap(HelioKeyText.parse) }
    func save(pasted text: String) throws -> Bool {
        guard HelioKeyText.normalized(text) != nil else { return false }
        self.text = text
        trustStore.clear()
        return true
    }
    func forget() { text = nil; trustStore.clear() }
    var isRejected: Bool { trustStore.isRejected }
    func markRejected() { trustStore.markRejected() }
    var trust: HelioKeyTrustStore? { trustStore }
}

@MainActor
final class HelioKeyRefusalSessionTests: XCTestCase {
    private var suites: [String] = []
    private var clock = t0
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        let suite = "HelioKeyRefusalSessionTests.\(UUID().uuidString)"
        suites.append(suite)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) }
        suites.removeAll()
        super.tearDown()
    }

    /// A key store as a relaunched process would build it: nothing in memory, the same defaults.
    private func relaunchedKeys() -> TrustingKeyStore { TrustingKeyStore(defaults: defaults) }

    private func provenKeys(workedAt: Date = t0.addingTimeInterval(-86_400)) -> TrustingKeyStore {
        let keys = relaunchedKeys()
        keys.trustStore.recordAcceptance(now: workedAt)
        return keys
    }

    private struct Connection {
        let session: HelioSession
        let transport: Transport
        let events: [HelioSessionEvent]
        /// Auth messages THIS connection sent (each auth is one `04` and one `05`).
        let authMessages: Int
    }

    /// One connection to `device` made for `attempt`, started and drained.
    /// `killed`: the strap's answers never arrive and the connection ends with the app killed (no
    /// tick, nothing after the first write).
    private func connect(_ device: FakeZeppDevice, keys: TrustingKeyStore, attempt: HelioKeyAttempt = .automatic,
                         background: Bool = false, killed: Bool = false, passesOn: Bool = false,
                         foreignChunks: Int = 0) -> Connection {
        let before = device.receivedEndpoints.filter { $0 == ZeppEndpoint.authentication }.count
        let transport = Transport(device: device)
        transport.silent = killed
        transport.foreignChunksDuringAuth = foreignChunks
        var events: [HelioSessionEvent] = []
        let session = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys, sink: nil,
                                   findState: HelioFindState(), onEvent: { events.append($0) },
                                   clock: { [unowned self] in self.clock }, autoTick: false, autoSyncOnConnect: false)
        session.keyAttempt = attempt
        session.appInBackground = background
        session.passesWrongKeyOn = passesOn
        transport.session = session
        session.start()
        transport.drain()
        if killed { return Connection(session: session, transport: transport, events: events, authMessages: transport.authMessages - before) }
        // Time on this connection: nothing more is sent (one auth per connection, no retry loop).
        session.tick(now: clock.addingTimeInterval(HelioSession.authTimeout + 1))
        transport.drain()
        return Connection(session: session, transport: transport, events: events, authMessages: transport.authMessages - before)
    }

    private func refusals(_ connection: Connection) -> [HelioKeyRefusalReport] {
        connection.events.compactMap { if case .keyRefusal(let r) = $0 { return r } else { return nil } }
    }

    // MARK: 122b: a proven key refused

    func testAProvenKeyIsNotMarkedOnTheFirstRefusalAndThisConnectionStops() {
        let keys = provenKeys()
        let refusing = makeStrap(authKey: otherKeyHex)
        let c = connect(refusing, keys: keys, background: true)
        XCTAssertEqual(c.session.phase, .keyRefused)
        XCTAssertFalse(keys.isRejected)
        XCTAssertEqual(keys.trustStore.trust.refusals, 1)
        XCTAssertEqual(c.authMessages, 2, "one 04 and one 05: one auth on this connection, never a retry on it")
        XCTAssertEqual(refusals(c).map(\.final), [false])
        XCTAssertEqual(refusals(c).first?.line.hasPrefix("key refused, will retry"), true)
        XCTAssertEqual(refusals(c).first?.foreground, false)
        XCTAssertNil(c.session.busyReason, "a refusal is not a busy strap")
        XCTAssertTrue(HelioKeyRetryRule.endsStandingConnect(c.session.phase), "no reconnect by itself when the link drops")
    }

    func testTheFourthRefusalInARowMarksAProvenKey() {
        let keys = provenKeys()
        let refusing = makeStrap(authKey: otherKeyHex)
        for n in 1...4 {
            let c = connect(refusing, keys: keys)
            XCTAssertEqual(c.authMessages, 2, "refusal \(n)")
            XCTAssertEqual(c.session.phase, n < 4 ? .keyRefused : .keyRejected, "refusal \(n)")
            XCTAssertEqual(keys.isRejected, n == 4, "refusal \(n)")
            if n < 4 { clock = clock.addingTimeInterval(HelioKeyRetryRule.spacingAfter(refusals: n)) }
        }
        XCTAssertEqual(keys.trustStore.trust.refusals, 4)
    }

    func testAnAutomaticReconnectWaitsForTheTable() {
        let keys = provenKeys()
        let refusing = makeStrap(authKey: otherKeyHex)
        XCTAssertEqual(connect(refusing, keys: keys).authMessages, 2)
        // A standing reconnect or a restoration 30 s later: no auth, the refused phase, Tier 0 only.
        clock = clock.addingTimeInterval(30)
        let early = connect(refusing, keys: keys, background: true)
        XCTAssertEqual(early.authMessages, 0)
        XCTAssertFalse(early.transport.writes.contains { $0.characteristic == .chunkedWrite })
        XCTAssertEqual(early.session.phase, .keyRefused)
        // A minute after the refusal it is tried again.
        clock = t0.addingTimeInterval(60)
        XCTAssertEqual(connect(refusing, keys: keys, background: true).authMessages, 2)
        // After the 2nd refusal, the next automatic try waits 15 minutes.
        clock = clock.addingTimeInterval(14 * 60 + 59)
        XCTAssertEqual(connect(refusing, keys: keys).authMessages, 0)
        clock = clock.addingTimeInterval(1)
        XCTAssertEqual(connect(refusing, keys: keys).authMessages, 2)
    }

    func testOpeningTheAppRetriesAtOnceAtMostOnceAMinute() {
        let keys = provenKeys()
        let refusing = makeStrap(authKey: otherKeyHex)
        _ = connect(refusing, keys: keys)
        clock = clock.addingTimeInterval(60)
        _ = connect(refusing, keys: keys)   // 2nd refusal: automatic waits 15 min
        clock = clock.addingTimeInterval(59)
        XCTAssertEqual(connect(refusing, keys: keys, attempt: .opened).authMessages, 0)
        clock = clock.addingTimeInterval(1)
        XCTAssertEqual(connect(refusing, keys: keys, attempt: .opened).authMessages, 2, "opening the app needn't wait 15 min")
    }

    func testAnAcceptanceClearsEverythingAndSaysSo() {
        let keys = provenKeys()
        let refusing = makeStrap(authKey: otherKeyHex)
        for n in 1...3 {
            _ = connect(refusing, keys: keys)
            clock = clock.addingTimeInterval(HelioKeyRetryRule.spacingAfter(refusals: n))
        }
        let accepting = makeStrap(authKey: keyHex)
        let c = connect(accepting, keys: keys)
        XCTAssertTrue(accepting.authenticated)
        XCTAssertNotEqual(c.session.phase, .keyRefused)
        XCTAssertEqual(keys.trustStore.trust, HelioKeyTrust(acceptedAt: clock), "only the proof is left")
        let accepted = c.events.compactMap { if case .keyAcceptedAfterRefusals(let r) = $0 { return r } else { return nil } }
        XCTAssertEqual(accepted.map(\.refusalsBefore), [3])
    }

    // MARK: 122d: an unproven key is marked on the first refusal

    func testAnUnprovenKeyIsMarkedOnTheFirstRefusalAndNotRetriedByItself() {
        let keys = relaunchedKeys()   // just typed: never accepted
        let refusing = makeStrap(authKey: otherKeyHex)
        let c = connect(refusing, keys: keys)
        XCTAssertEqual(c.session.phase, .keyRejected)
        XCTAssertTrue(keys.isRejected)
        XCTAssertEqual(refusals(c).map(\.final), [true])
        for later: TimeInterval in [60, 3600, 6 * 3600, 7 * 86_400] {
            clock = t0.addingTimeInterval(later)
            XCTAssertEqual(connect(refusing, keys: keys).authMessages, 0, "after \(later) s")
            XCTAssertEqual(connect(refusing, keys: keys, attempt: .opened).authMessages, 0, "after \(later) s, opened")
        }
        // "Try again" tries it (122d).
        XCTAssertEqual(connect(refusing, keys: keys, attempt: .byHand).authMessages, 2)
    }

    // MARK: 122c: a rejected proven key is tried every 6 h and by hand

    func testARejectedProvenKeyIsTriedEverySixHoursAndRecoversWithNothingToReEnter() {
        let keys = provenKeys()
        let refusing = makeStrap(authKey: otherKeyHex)
        for n in 1...4 {
            _ = connect(refusing, keys: keys)
            if n < 4 { clock = clock.addingTimeInterval(HelioKeyRetryRule.spacingAfter(refusals: n)) }
        }
        XCTAssertTrue(keys.isRejected)
        let markedAt = clock
        clock = markedAt.addingTimeInterval(6 * 3600 - 1)
        XCTAssertEqual(connect(refusing, keys: keys).authMessages, 0)
        clock = markedAt.addingTimeInterval(6 * 3600)
        let accepting = makeStrap(authKey: keyHex)
        let c = connect(accepting, keys: keys, background: true)
        XCTAssertEqual(c.authMessages, 2)
        XCTAssertFalse(keys.isRejected, "the mark and the record clear")
        XCTAssertEqual(keys.trustStore.trust.refusals, 0)
        XCTAssertEqual(keys.text, keyHex, "the same key, nothing re-entered")
    }

    func testTryAgainGoesThroughAtMostOnceEveryTenSeconds() {
        let keys = provenKeys()
        keys.trustStore.trust = HelioKeyTrust(acceptedAt: t0.addingTimeInterval(-86_400), refusals: 4, firstRefusalAt: t0,
                                              lastRefusalAt: t0, rejected: true, lastTriedAt: t0)
        let refusing = makeStrap(authKey: otherKeyHex)
        clock = t0.addingTimeInterval(1)
        XCTAssertEqual(connect(refusing, keys: keys, attempt: .byHand).authMessages, 2)
        clock = clock.addingTimeInterval(9)
        XCTAssertEqual(connect(refusing, keys: keys, attempt: .byHand).authMessages, 0)
        clock = clock.addingTimeInterval(1)
        XCTAssertEqual(connect(refusing, keys: keys, attempt: .byHand).authMessages, 2)
        XCTAssertTrue(keys.isRejected, "still rejected while the strap refuses")
    }

    // MARK: 122m: a clock that went back

    /// The review's probe, kept: a clock that went back gets one try, and when that try never ends
    /// (the app killed before the strap answered) the table still holds on the new clock.
    func testAClockThatWentBackGetsOneTryEvenWhenThatTryIsKilled() {
        let keys = provenKeys()
        keys.trustStore.recordRefusal(now: t0)
        let refusing = makeStrap(authKey: otherKeyHex)
        clock = t0.addingTimeInterval(-3600)
        let first = connect(refusing, keys: keys, background: true, killed: true)
        XCTAssertGreaterThan(first.authMessages, 0, "one try on the clock that went back")
        clock = clock.addingTimeInterval(5)
        let second = connect(refusing, keys: relaunchedKeys(), background: true)
        XCTAssertEqual(second.authMessages, 0, "then the table holds on the new clock, though that try never ended")
        XCTAssertEqual(second.session.phase, .keyRefused)
        clock = t0.addingTimeInterval(-3600 + 60)
        let third = connect(refusing, keys: relaunchedKeys(), background: true)
        XCTAssertEqual(third.authMessages, 2, "and runs out on the new clock")
    }

    // MARK: 122j: sweep orderings across relaunch, background and foreground

    /// 122b's table, written out here so the sweep doesn't take the code under test as its oracle.
    private func expectedSpacing(afterRefusals n: Int) -> TimeInterval {
        let table: [TimeInterval] = [60, 900, 3600]
        return table[min(max(n, 1), table.count) - 1]
    }

    /// Sequences of 5 connections, each a refusing or an accepting strap, reached in the
    /// background or by opening the app, with a relaunch or not before it, at a gap of 30 s, 2 min,
    /// 16 min or 61 min. Starting proven and unproven. Invariants on every connection: at most one auth;
    /// a proven key is never marked before 4 refusals in a row; no two automatic auths closer than the
    /// table; an acceptance clears everything; an unproven key is marked on its first refusal.
    func testSweepOfConnectionOrderings() {
        struct Step { var accepts: Bool; var opened: Bool; var relaunch: Bool; var gap: TimeInterval }
        var options: [Step] = []
        for accepts in [false, true] { for opened in [false, true] { for relaunch in [false, true] {
            for gap: TimeInterval in [30, 120, 16 * 60, 61 * 60] { options.append(Step(accepts: accepts, opened: opened, relaunch: relaunch, gap: gap)) }
        } } }
        let refusing = makeStrap(authKey: otherKeyHex)
        let accepting = makeStrap(authKey: keyHex)
        var seed: UInt64 = 0x5eed_0122
        func next() -> Int { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int(seed >> 33) }
        var checked = 0
        // 32^5 sequences is too many for a unit test: straight runs of every step, plus 240 sequences
        // from a fixed-seed generator (the same ones every run).
        var sequences: [[Step]] = options.map { Array(repeating: $0, count: 5) }
        for _ in 0..<240 { sequences.append((0..<5).map { _ in options[next() % options.count] }) }
        for startProven in [false, true] {
            for sequence in sequences {
                let suite = "HelioKeyRefusalSessionTests.sweep.\(UUID().uuidString)"
                suites.append(suite)
                defaults = UserDefaults(suiteName: suite)
                var keys = startProven ? provenKeys(workedAt: t0.addingTimeInterval(-3600)) : relaunchedKeys()
                clock = t0
                var inARow = 0
                var lastAutomaticAuth: (at: Date, refusals: Int)?
                for step in sequence {
                    clock = clock.addingTimeInterval(step.gap)
                    if step.relaunch { keys = relaunchedKeys() }
                    let before = keys.trustStore.trust
                    let c = connect(step.accepts ? accepting : refusing, keys: keys, attempt: step.opened ? .opened : .automatic,
                                    background: !step.opened)
                    XCTAssertTrue(c.authMessages == 0 || c.authMessages == 2, "one auth per connection")
                    let authed = c.authMessages == 2
                    if authed, !step.opened, before.refusals > 0, !before.rejected {
                        XCTAssertGreaterThanOrEqual(clock.timeIntervalSince(before.lastRefusalAt!),
                                                    expectedSpacing(afterRefusals: before.refusals))
                        if let last = lastAutomaticAuth, last.refusals == before.refusals {
                            XCTAssertGreaterThanOrEqual(clock.timeIntervalSince(last.at), expectedSpacing(afterRefusals: before.refusals))
                        }
                        lastAutomaticAuth = (clock, before.refusals)
                    }
                    guard authed else { continue }
                    if step.accepts {
                        inARow = 0
                        lastAutomaticAuth = nil
                        XCTAssertEqual(keys.trustStore.trust, HelioKeyTrust(acceptedAt: clock), "an acceptance clears everything")
                    } else {
                        inARow += 1
                        if !before.isProven {
                            XCTAssertTrue(keys.isRejected, "an unproven key is marked on its first refusal")
                        } else if inARow < HelioKeyRetryRule.refusalsToReject {
                            XCTAssertFalse(keys.isRejected, "a proven key before 4 in a row")
                            XCTAssertEqual(c.session.phase, .keyRefused)
                        }
                    }
                    checked += 1
                }
            }
        }
        XCTAssertGreaterThan(checked, 500)
    }

    // MARK: 122g: #372's search still passes a refusing strap over first; its run-out goes through 122b

    func testTheSearchsRunOutRecordsOneRefusalAndNeverMarksAProvenKeyAtOnce() throws {
        let a = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let keys = provenKeys()
        var search = HelioStrapSearch()
        XCTAssertNil(search.ranOut(recordingIn: keys, now: t0), "nothing refused: a plain not found")
        XCTAssertEqual(keys.trustStore.trust.refusals, 0, "and nothing recorded")
        search.refusedBy(a)
        search.refusedBy(b)
        let out = try XCTUnwrap(search.ranOut(recordingIn: keys, now: t0))
        XCTAssertEqual(out.strap, a)
        XCTAssertFalse(keys.isRejected, "a proven key is not marked at the run-out")
        XCTAssertEqual(keys.trustStore.trust.refusals, 1, "two refusing straps are one refusal of the key")
        XCTAssertEqual(out.refusal?.final, false)
        // The session made for going back to the first refusing strap doesn't try the key again.
        clock = t0.addingTimeInterval(1)
        XCTAssertEqual(connect(makeStrap(authKey: otherKeyHex), keys: keys, attempt: .opened).authMessages, 0)

        let unproven = relaunchedKeys()
        unproven.trustStore.clear()
        var again = HelioStrapSearch()
        again.refusedBy(a)
        XCTAssertEqual(again.ranOut(recordingIn: unproven, now: t0)?.refusal?.final, true)
        XCTAssertTrue(unproven.isRejected, "an unproven key is marked, as decision 7 did")
    }

    /// 122m: the run-out's line says what the refusing connections counted (the highest of several),
    /// carried from each session on `.keyRefusedByStrap`; a refusal nobody counted is "not counted".
    func testTheSearchsRunOutReportsWhatTheRefusingConnectionsCounted() throws {
        let a = UUID(uuidString: "00000000-0000-0000-0000-00000000000A")!
        let b = UUID(uuidString: "00000000-0000-0000-0000-00000000000B")!
        let keys = provenKeys()
        var search = HelioStrapSearch()
        for (id, foreign) in [(a, 2), (b, 5)] {
            let c = connect(makeStrap(authKey: otherKeyHex), keys: keys, attempt: .opened, passesOn: true, foreignChunks: foreign)
            let counted = c.events.compactMap { event -> Int? in
                if case .keyRefusedByStrap(let n) = event { return n } else { return nil }
            }
            XCTAssertEqual(counted, [foreign], "the refusing session's own count rides on the event")
            search.refusedBy(id, otherTraffic: counted.first)
        }
        let out = try XCTUnwrap(search.ranOut(recordingIn: keys, now: t0))
        XCTAssertEqual(out.refusal?.otherTraffic, 5, "the highest")
        XCTAssertEqual(out.refusal?.refusingConnections, 2)
        XCTAssertEqual(out.refusal?.line.contains("other traffic, highest of 2 refusing connections=5"), true, out.refusal?.line ?? "")
        XCTAssertEqual(search.otherTrafficCounts, [], "the run-out ends the connect's counts too")

        var uncounted = HelioStrapSearch()
        uncounted.refusedBy(a)
        let line = try XCTUnwrap(uncounted.ranOut(recordingIn: keys, now: t0.addingTimeInterval(3600))?.refusal?.line)
        XCTAssertTrue(line.contains("other traffic on this connection=not counted"), line)
        XCTAssertFalse(line.contains("traffic on this connection=0"), "never a 0 nobody counted")

        var one = HelioStrapSearch()
        one.refusedBy(a, otherTraffic: 0)
        let counted = try XCTUnwrap(one.ranOut(recordingIn: keys, now: t0.addingTimeInterval(7200))?.refusal?.line)
        XCTAssertTrue(counted.contains("other traffic on this connection=0"), "a 0 that was counted is printed")
    }

    func testTheRestOfASearchIsNeverHeldBack() {
        let keys = provenKeys()
        keys.trustStore.recordRefusal(now: t0)
        clock = t0.addingTimeInterval(1)
        XCTAssertEqual(connect(makeStrap(authKey: keyHex), keys: keys, attempt: .search).authMessages, 2)
    }

    func testTheAttemptKindFollowsHowTheConnectionWasMade() {
        XCTAssertEqual(HelioKeyAttempt.forConnection(appIsActive: false, passingOver: true, tryAgain: true), .automatic)
        XCTAssertEqual(HelioKeyAttempt.forConnection(appIsActive: true, passingOver: true, tryAgain: true), .search)
        XCTAssertEqual(HelioKeyAttempt.forConnection(appIsActive: true, passingOver: false, tryAgain: true), .byHand)
        XCTAssertEqual(HelioKeyAttempt.forConnection(appIsActive: true, passingOver: false, tryAgain: false), .opened)
        // A "Try again" whose reconnect never completed doesn't make a much later connection a by-hand one.
        XCTAssertTrue(HelioKeyAttempt.tryAgainApplies(requestedAt: t0, now: t0.addingTimeInterval(30)))
        XCTAssertFalse(HelioKeyAttempt.tryAgainApplies(requestedAt: t0, now: t0.addingTimeInterval(31)))
        XCTAssertFalse(HelioKeyAttempt.tryAgainApplies(requestedAt: t0, now: t0.addingTimeInterval(-1)))
        XCTAssertFalse(HelioKeyAttempt.tryAgainApplies(requestedAt: nil, now: t0))
    }

    func testOnlyARefusedKeyMakesOpeningTheAppReconnect() {
        let keys = provenKeys()
        keys.trustStore.recordRefusal(now: t0)
        XCTAssertFalse(HelioKeyRetryRule.foregroundRetryDue(phase: .keyRefused, keyStore: keys, now: t0.addingTimeInterval(59)))
        XCTAssertTrue(HelioKeyRetryRule.foregroundRetryDue(phase: .keyRefused, keyStore: keys, now: t0.addingTimeInterval(60)))
        for phase: HelioSession.Phase in [.keyRejected, .ready, .strapBusy, .keyless] {
            XCTAssertFalse(HelioKeyRetryRule.foregroundRetryDue(phase: phase, keyStore: keys, now: t0.addingTimeInterval(3600)), "\(phase)")
        }
        XCTAssertFalse(HelioKeyRetryRule.endsStandingConnect(.keyRejected), "decision 7's rejected link is unchanged")
        XCTAssertFalse(HelioKeyRetryRule.endsStandingConnect(.ready))
    }

    // MARK: 122h: background runs

    func testABackgroundRefusalEndsTheRunWithItsOwnWordAndALaterRunRetries() async throws {
        let keys = provenKeys()
        let link = Link(device: makeStrap(authKey: otherKeyHex), keys: keys, clock: { [unowned self] in self.clock })
        let first = await service(link).run(kind: .appRefresh, timeout: 28)
        XCTAssertEqual(first.ending, .keyRefused)
        XCTAssertTrue(first.detail.hasPrefix("helio strap: key refused, will retry"))
        XCTAssertFalse(first.detail.contains("key rejected"))
        XCTAssertEqual(link.connects, 1)
        XCTAssertEqual(link.disconnects, 1)
        XCTAssertEqual(link.rearms, 0, "no extra connection is armed for a retry")
        XCTAssertFalse(keys.isRejected)

        // A run inside the table's minute: no radio work at all.
        clock = clock.addingTimeInterval(20)
        let early = await service(link).run(kind: .appRefresh, timeout: 28)
        XCTAssertEqual(early.ending, .keyRefused)
        XCTAssertEqual(link.connects, 1)

        // A run after it: connects and tries once.
        clock = keys.trustStore.trust.lastRefusalAt!.addingTimeInterval(60)
        link.device = makeStrap(authKey: keyHex)
        _ = await service(link).run(kind: .appRefresh, timeout: 28)
        XCTAssertEqual(link.connects, 2)
        XCTAssertEqual(keys.trustStore.trust.refusals, 0, "accepted: everything cleared")
    }

    func testARejectedProvenKeyIsTriedByABackgroundRunSixHoursLater() async {
        let keys = provenKeys()
        keys.trustStore.trust = HelioKeyTrust(acceptedAt: t0.addingTimeInterval(-86_400), refusals: 4, firstRefusalAt: t0,
                                              lastRefusalAt: t0, rejected: true, lastTriedAt: t0)
        let link = Link(device: makeStrap(authKey: keyHex), keys: keys, clock: { [unowned self] in self.clock })
        clock = t0.addingTimeInterval(3600)
        let early = await service(link).run(kind: .processing, timeout: 60)
        XCTAssertEqual(early.ending, .keyRejected)
        XCTAssertEqual(link.connects, 0)
        clock = t0.addingTimeInterval(6 * 3600)
        _ = await service(link).run(kind: .processing, timeout: 60)
        XCTAssertEqual(link.connects, 1, "the run's own connect, no wake of its own")
        XCTAssertFalse(keys.isRejected)
    }

    private func service(_ link: Link) -> HelioBackgroundSyncService {
        HelioBackgroundSyncService(
            link: link, keyStore: link.keys, observability: ObservabilityStore(defaults),
            flush: { _, _, _, _ in nil },
            now: { [unowned self] in self.clock },
            pause: { [unowned self] in
                link.transport?.drain()
                self.clock = self.clock.addingTimeInterval(1)
                link.session?.tick(now: self.clock)
                await Task.yield()
            },
            grace: { link.transport?.drain() },
            appIsActive: { false })
    }

    // MARK: 122f: what the screens and Shortcuts say

    func testTheStatusSaysRefusedBetweenRefusalsAndRejectedOnceMarked() {
        let refused = HelioStatus.from(connection: .connected, phase: .keyRefused, hasKey: true, keyRejected: false, hasSavedStrap: true)
        XCTAssertEqual(refused.kind, .keyRefused)
        XCTAssertEqual(refused, HelioStatus.refused)
        XCTAssertEqual(HelioStatus.from(connection: .idle, phase: nil, hasKey: true, keyRejected: false, hasSavedStrap: true,
                                        keyRefused: true).kind, .keyRefused)
        XCTAssertEqual(HelioStatus.from(connection: .idle, phase: nil, hasKey: true, keyRejected: true, hasSavedStrap: true,
                                        keyRefused: true).kind, .keyRejected, "the mark wins")
        XCTAssertEqual(HelioStatus.from(connection: .idle, phase: nil, hasKey: true, keyRejected: false, hasSavedStrap: true).kind,
                       .disconnected, "no refusal on record: as before")
        XCTAssertEqual(TodayDeviceCard.strapLink(.keyRefused), .down)
        XCTAssertNotEqual(WearableShortcuts.sentence(.keyRefused, "strap"), WearableShortcuts.sentence(.keyRejected, "strap"))
        XCTAssertEqual(WearableShortcuts.Unreachable.keyRefused.label, "key refused, will retry")
    }

    func testTheRefusedCopyNamesTheCommonCauseWithoutClaimingIt() {
        let detail = HelioStatus.refused.detail ?? ""
        XCTAssertEqual(HelioStatus.refused.title, String(localized: "Strap refused the key"))
        XCTAssertTrue(detail.contains("Zepp"))
        XCTAssertEqual(HelioStatus.rejected.title, String(localized: "Key rejected"), "today's rejected status is kept")
        XCTAssertNotEqual(HelioStatus.refused.detail, HelioStatus.rejected.detail)
    }

    func testTheSignInSheetSaysItCanSignZeppOut() {
        // Decision 122l: one sentence, worded "can", on the in-app sign-in screen.
        XCTAssertEqual(ZeppSignInCopy.mayEndZeppSession, String(localized: "Signing in here can sign the Zepp app out on this phone."))
        XCTAssertTrue(ZeppSignInCopy.signInFootnote.contains(ZeppSignInCopy.mayEndZeppSession))
        XCTAssertTrue(ZeppSignInCopy.signInFootnote.hasPrefix(ZeppSignInCopy.privacy))
        XCTAssertTrue(ZeppSignInCopy.signInFootnote.hasSuffix(ZeppSignInCopy.mayStopWorking))
    }

    func testTheKeyStateHelperReadsTheRecord() {
        let keys = provenKeys()
        XCTAssertFalse(keys.isRefusedPendingRetry)
        keys.trustStore.recordRefusal(now: t0)
        XCTAssertTrue(keys.isRefusedPendingRetry)
        for _ in 0..<3 { keys.trustStore.recordRefusal(now: t0) }
        XCTAssertFalse(keys.isRefusedPendingRetry, "rejected now")
        XCTAssertTrue(keys.isRejected)
    }
}

/// A background link over the simulated strap.
@MainActor
private final class Link: HelioBackgroundLink {
    var device: FakeZeppDevice
    let keys: TrustingKeyStore
    let clock: () -> Date
    let findState = HelioFindState()
    var endedBusyAt: Date?
    func clearBusyLatch() { endedBusyAt = nil }
    var strapTimeline: SyncDeviceID? { SyncDeviceID.timeline(for: .zeppOS(model: HelioSession.displayName), identityID: strapID) }
    var activeBackgroundRuns = 0
    var backgroundRunAdoptsNewSessions = false
    var pendingNightsFinalization: Date?
    var activeRun: HelioActiveRun?
    var handOver: HelioHandOver?
    private(set) var session: HelioSession?
    private(set) var transport: Transport?
    private(set) var connects = 0
    private(set) var disconnects = 0
    private(set) var rearms = 0

    init(device: FakeZeppDevice, keys: TrustingKeyStore, clock: @escaping () -> Date) {
        self.device = device
        self.keys = keys
        self.clock = clock
    }

    func connectForBackground() -> Bool {
        connects += 1
        let transport = Transport(device: device)
        let session = HelioSession(transport: transport, identityID: strapID, key: keys.load(), keyStore: keys, sink: nil,
                                   findState: findState, clock: clock, autoTick: false)
        session.backgroundRunOwnsSyncs = backgroundRunAdoptsNewSessions
        session.appInBackground = true
        transport.session = session
        self.transport = transport
        self.session = session
        session.start()
        return true
    }

    func disconnectForBackground(cancelNow: Bool) {
        disconnects += 1
        session?.linkLost()
        session = nil
        transport = nil
    }

    func rearmAfterTeardown() { rearms += 1 }
    func noteBackgroundRunStarted(at date: Date) {}
}
