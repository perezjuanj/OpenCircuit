import Foundation

// Decision 122 (#487): a key the strap has accepted before is retried a few times, spaced, before the
// app calls it rejected, and a rejected key that worked is still tried again now and then.
//
// Why: `10 05 25` has never been seen on our own strap (docs/ZEPP_PROTOCOL.md §4.3), so "the key is
// wrong" is an assumption about what it means. People report a working key turning "rejected",
// mostly with the Zepp app signed in on the same phone. A key that was just typed or fetched is still
// rejected on the first refusal, so a typo is reported at once (122d).
//
// Everything here is pure and clock-injected; `HelioKeyTrustStore` persists it as ONE UserDefaults
// value, so every change is a single write and a kill can never leave half of one behind.

/// Why a connection is about to try the key: it decides how soon after a refusal it may.
enum HelioKeyAttempt: String, Equatable, Sendable {
    /// Any connection nobody asked for just now: a background run, a standing reconnect, a restoration,
    /// a Shortcut. Spaced by `HelioKeyRetryRule.spacing`.
    case automatic
    /// The app in front: opened, pulled to refresh, a connect from a screen. At most once a minute.
    case opened
    /// "Try again" on a rejected key (122c, 122d). At most once every 10 s.
    case byHand
    /// The rest of a foreground search past a strap that refused the key (#372): the same connect,
    /// bounded by the straps one 20 s search reaches, so never held back.
    case search
}

/// What the strap has said about the saved key. Reset by `save` and `forget` (a new key starts fresh).
struct HelioKeyTrust: Codable, Equatable, Sendable {
    /// The strap accepted this key (`10 05 01`) at this time: the key is proven (122a).
    var acceptedAt: Date?
    /// Refusals (`10 05 25`) since the last acceptance, in a row.
    var refusals = 0
    var firstRefusalAt: Date?
    var lastRefusalAt: Date?
    /// The key is marked rejected (the 4th refusal in a row, or an unproven key's first).
    var rejected = false
    /// The last time a connection started auth while the key had a refusal on record. With the last
    /// refusal, the time the spacing counts from.
    var lastTriedAt: Date?
    /// The last "Try again" that went through (122c's 10 s).
    var lastHandTryAt: Date?

    var isProven: Bool { acceptedAt != nil }
}

/// The rules of decision 122, over a `HelioKeyTrust` and a time.
enum HelioKeyRetryRule {
    /// The earliest next automatic attempt after the 1st, 2nd and 3rd refusal in a row (122b).
    static let spacing: [TimeInterval] = [60, 15 * 60, 60 * 60]
    /// The refusal in a row that marks a proven key rejected (122b).
    static let refusalsToReject = 4
    /// Opening the app or pulling to refresh retries at once, but at most this often (122b).
    static let openedSpacing: TimeInterval = 60
    /// A rejected proven key is tried once more this often, by a connection that happens then (122c).
    static let rejectedSpacing: TimeInterval = 6 * 3600
    /// "Try again" goes through at most this often (122c).
    static let byHandSpacing: TimeInterval = 10

    enum Gate: Equatable {
        /// Start auth on this connection.
        case authenticate
        /// A proven key between refusals: no auth on this connection; the app tries again by itself.
        case holdRefused
        /// The key is marked rejected and isn't due for a try on this connection.
        case holdRejected
    }

    /// Whether a connection made for `attempt` at `now` may start auth with the saved key.
    static func gate(_ trust: HelioKeyTrust, attempt: HelioKeyAttempt, now: Date) -> Gate {
        if attempt == .search { return .authenticate }
        if attempt == .byHand, elapsed(since: trust.lastHandTryAt, now: now, atLeast: byHandSpacing) { return .authenticate }
        if trust.rejected {
            // 122d: an unproven key is retried by hand only.
            guard trust.isProven, attempt != .byHand,
                  elapsed(since: reference(trust), now: now, atLeast: rejectedSpacing) else { return .holdRejected }
            return .authenticate
        }
        guard trust.refusals > 0 else { return .authenticate }
        let wait = attempt == .automatic ? spacingAfter(refusals: trust.refusals) : openedSpacing
        return elapsed(since: reference(trust), now: now, atLeast: wait) ? .authenticate : .holdRefused
    }

    /// The earliest time an automatic attempt may try the key, nil when nothing holds it back.
    static func nextAutomaticTry(_ trust: HelioKeyTrust) -> Date? {
        guard let reference = reference(trust) else { return nil }
        if trust.rejected { return trust.isProven ? reference.addingTimeInterval(rejectedSpacing) : nil }
        guard trust.refusals > 0 else { return nil }
        return reference.addingTimeInterval(spacingAfter(refusals: trust.refusals))
    }

    static func spacingAfter(refusals: Int) -> TimeInterval {
        spacing[min(max(refusals, 1), spacing.count) - 1]
    }

    /// A connection starts auth: the spacing counts from now (written before the `04` goes out).
    /// A time on record that is later than `now` means the clock went back: this try is the one it
    /// gets, and the spacing counts from the new clock from here on, whatever the try ends in (122m).
    static func attemptStarted(_ trust: inout HelioKeyTrust, attempt: HelioKeyAttempt, now: Date) {
        if let last = trust.lastRefusalAt, last > now { trust.lastRefusalAt = now }
        if let last = trust.lastHandTryAt, last > now { trust.lastHandTryAt = now }
        if trust.refusals > 0 || trust.rejected { trust.lastTriedAt = now }
        if attempt == .byHand { trust.lastHandTryAt = now }
    }

    enum Verdict: Equatable {
        /// A proven key's refusal under the limit: not rejected, retried later.
        case willRetry
        /// The key is (now, or still) marked rejected.
        case rejected
    }

    /// The strap answered `10 05 25`.
    static func refused(_ trust: inout HelioKeyTrust, now: Date) -> Verdict {
        trust.refusals += 1
        if trust.firstRefusalAt == nil { trust.firstRefusalAt = now }
        trust.lastRefusalAt = now
        trust.lastTriedAt = now
        if !trust.isProven || trust.refusals >= refusalsToReject { trust.rejected = true }
        return trust.rejected ? .rejected : .willRetry
    }

    /// The strap answered `10 05 01`: proven, and every refusal and the mark are cleared (122b, 122c).
    static func accepted(_ trust: inout HelioKeyTrust, now: Date) {
        trust = HelioKeyTrust(acceptedAt: now)
    }

    /// The time spacing counts from: the later of the last refusal and the last try.
    private static func reference(_ trust: HelioKeyTrust) -> Date? {
        [trust.lastRefusalAt, trust.lastTriedAt].compactMap { $0 }.max()
    }

    /// `atLeast` has passed since `since`, or there is nothing to wait for. A clock that went back
    /// (`since` in the future) doesn't hold the key: like the busy latch, it gets one try, and
    /// `attemptStarted` moves every time on record back to that try's clock, so the spacing then holds
    /// on the new clock whatever the try ended in (a refusal, a timeout, a link drop or a kill).
    private static func elapsed(since: Date?, now: Date, atLeast: TimeInterval) -> Bool {
        guard let since else { return true }
        let age = now.timeIntervalSince(since)
        return age < 0 || age >= atLeast
    }
}

/// `HelioKeyTrust` in UserDefaults, beside the Keychain key (`HelioKeyStore`).
@MainActor
final class HelioKeyTrustStore {
    /// The trust record (JSON). Versioned; read only here.
    nonisolated static let key = "helio.keyTrust.v1"
    /// The old build's "rejected" mark (decision 7). Never written again: the one-time migration
    /// removes it (122e).
    nonisolated static let legacyRejectedKey = "helio.keyRejected.v1"
    /// Set once the one-time migration ran on this install (122e).
    nonisolated static let migratedKey = "helio.keyTrust.migrated.v1"

    let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var trust: HelioKeyTrust {
        get {
            guard let data = defaults.data(forKey: Self.key),
                  let trust = try? JSONDecoder().decode(HelioKeyTrust.self, from: data) else { return HelioKeyTrust() }
            return trust
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { defaults.set(data, forKey: Self.key) }
        }
    }

    var isRejected: Bool { trust.rejected }

    func gate(attempt: HelioKeyAttempt, now: Date) -> HelioKeyRetryRule.Gate {
        HelioKeyRetryRule.gate(trust, attempt: attempt, now: now)
    }

    /// Persisted BEFORE the auth it covers goes out, so a kill mid-auth still spaces the next try.
    func attemptStarted(_ attempt: HelioKeyAttempt, now: Date) {
        let before = self.trust
        var trust = before
        HelioKeyRetryRule.attemptStarted(&trust, attempt: attempt, now: now)
        if trust != before { self.trust = trust }   // a key with nothing on record costs no write
    }

    /// A refusal, recorded. Returns the verdict and the record as it is now (for the diagnostics line).
    @discardableResult
    func recordRefusal(now: Date) -> (verdict: HelioKeyRetryRule.Verdict, trust: HelioKeyTrust) {
        var trust = self.trust
        let verdict = HelioKeyRetryRule.refused(&trust, now: now)
        self.trust = trust
        return (verdict, trust)
    }

    /// An acceptance, recorded. Returns the record as it was before (its refusals, for the diagnostics line).
    @discardableResult
    func recordAcceptance(now: Date) -> HelioKeyTrust {
        let before = trust
        var after = before
        HelioKeyRetryRule.accepted(&after, now: now)
        trust = after
        return before
    }

    /// Marks the key rejected without a refusal count (a stub-compatible `markRejected`).
    func markRejected() {
        var trust = self.trust
        trust.rejected = true
        self.trust = trust
    }

    /// A new key, or none: nothing the strap said about the old one applies, and nothing an old build
    /// said either, so a migration still waiting (122m) has nothing left to do: it can never prove the
    /// new key by the old key's history.
    func clear() {
        defaults.removeObject(forKey: Self.key)
        defaults.removeObject(forKey: Self.legacyRejectedKey)
        defaults.set(true, forKey: Self.migratedKey)
    }

    /// What the one-time migration did, for its diagnostics line; nil when it had already run.
    struct Migration: Equatable {
        /// An old build's rejected mark was there and is gone.
        var clearedOldMark: Bool
        /// The saved key counts as proven: this phone has a saved strap and a completed strap sync.
        var proven: Bool
    }

    /// The one-time migration has run on this install.
    var hasMigrated: Bool { defaults.bool(forKey: Self.migratedKey) }

    /// 122e, once per install, before anything reads the key's state: an old build's rejected mark is
    /// cleared, and an existing install's key counts as proven when this phone has a saved strap and
    /// a completed strap sync (122a). Never again after that: a key saved later starts unproven.
    ///
    /// The completed sync is shown by the last-sync stamp OR by history that saved strap has already
    /// synced to this phone (122m): "Reset sync state" deletes the stamp, never the store's rows.
    /// `strapHistorySynced` is asked only when the stamp is missing; nil means the store can't be read
    /// now, and then nothing is written and nil is returned (`hasMigrated` stays false): the caller
    /// tries again on a later read rather than guess, and launch never waits for the store.
    @discardableResult
    func migrateOnce(hasSavedStrap: Bool, lastCompletedSync: Date?, now: Date,
                     strapHistorySynced: () -> Bool? = { false }) -> Migration? {
        guard !hasMigrated else { return nil }
        var proof: Date?
        if hasSavedStrap {
            if let lastCompletedSync {
                proof = min(lastCompletedSync, now)
            } else {
                guard let synced = strapHistorySynced() else { return nil }
                if synced { proof = now }
            }
        }
        let clearedOldMark = defaults.object(forKey: Self.legacyRejectedKey) != nil
        // A record written while the migration waited is what the strap said since: kept, and only
        // given the proof it lacks (its refusals and mark stay as they are).
        var trust = defaults.data(forKey: Self.key) != nil ? self.trust : HelioKeyTrust()
        if trust.acceptedAt == nil { trust.acceptedAt = proof }
        self.trust = trust
        defaults.removeObject(forKey: Self.legacyRejectedKey)
        defaults.set(true, forKey: Self.migratedKey)
        return Migration(clearedOldMark: clearedOldMark, proven: trust.isProven)
    }
}

/// One refusal, for the `helio-link` breadcrumb (122i): counts, times and codes only.
struct HelioKeyRefusalReport: Equatable {
    /// The status byte of the session reply (`25`).
    var status: UInt8
    /// Refusals in a row, this one included.
    var inARow: Int
    /// Minutes since the strap last accepted the key; nil when it never has (an unproven key).
    var minutesSinceKeyWorked: Int?
    var foreground: Bool
    /// Chunks on this connection that weren't this session's own (dropped, undecryptable, or a
    /// message nothing asked for) before the refusal: another app's traffic on the shared link, maybe.
    /// For a #372 search's run-out, the highest any refusing connection counted. nil: nobody counted
    /// (never printed as 0).
    var otherTraffic: Int?
    /// How many refusing connections `otherTraffic` is the highest of: more than 1 only for a #372
    /// search's run-out.
    var refusingConnections = 1
    /// The key is now marked rejected.
    var final: Bool
    /// Minutes until the next automatic try may run; nil when none will (an unproven rejected key).
    var retryAfterMinutes: Int?

    init(status: UInt8, trust: HelioKeyTrust, now: Date, foreground: Bool, otherTraffic: Int?, refusingConnections: Int = 1) {
        self.status = status
        self.refusingConnections = refusingConnections
        inARow = trust.refusals
        minutesSinceKeyWorked = trust.acceptedAt.map { max(0, Int(now.timeIntervalSince($0) / 60)) }
        self.foreground = foreground
        self.otherTraffic = otherTraffic
        final = trust.rejected
        retryAfterMinutes = HelioKeyRetryRule.nextAutomaticTry(trust).map { max(0, Int(($0.timeIntervalSince(now) / 60).rounded(.up))) }
    }

    /// The machine-text line.
    var line: String {
        let worked = minutesSinceKeyWorked.map { "key last worked \($0) min ago" } ?? "key never worked on this phone"   // i18n: machine (breadcrumb)
        let head = final ? "key marked rejected" : "key refused, will retry"   // i18n: machine (breadcrumb)
        let next = retryAfterMinutes.map { "next automatic try in \($0) min or later" } ?? "no automatic try"   // i18n: machine (breadcrumb)
        return "\(head) (status \(String(format: "%02x", status)), \(inARow) in a row, \(worked), "   // i18n: machine (breadcrumb)
            + "\(foreground ? "foreground" : "background"), \(trafficText)); \(next)"
    }
}

extension HelioKeyRefusalReport {
    /// "other traffic on this connection=3", "other traffic, highest of 2 refusing connections=3", or
    /// "…=not counted".
    var trafficText: String {
        let label = refusingConnections > 1 ? "other traffic, highest of \(refusingConnections) refusing connections"   // i18n: machine (breadcrumb)
            : "other traffic on this connection"   // i18n: machine (breadcrumb)
        return label + "=" + (otherTraffic.map(String.init) ?? "not counted")   // i18n: machine (breadcrumb)
    }
}

/// An acceptance after refusals, for the breadcrumb (122i).
struct HelioKeyAcceptanceReport: Equatable {
    var refusalsBefore: Int
    /// Minutes from the first refusal of the run to this acceptance.
    var minutesSinceFirstRefusal: Int?
    var wasRejected: Bool
    var foreground: Bool

    init?(before: HelioKeyTrust, now: Date, foreground: Bool) {
        guard before.refusals > 0 || before.rejected else { return nil }
        refusalsBefore = before.refusals
        minutesSinceFirstRefusal = before.firstRefusalAt.map { max(0, Int(now.timeIntervalSince($0) / 60)) }
        wasRejected = before.rejected
        self.foreground = foreground
    }

    var line: String {
        let since = minutesSinceFirstRefusal.map { ", first \($0) min ago" } ?? ""   // i18n: machine (breadcrumb)
        return "key accepted after \(refusalsBefore) refusal(s)\(since)\(wasRejected ? "; the rejected mark is cleared" : "")"   // i18n: machine (breadcrumb)
            + " (\(foreground ? "foreground" : "background"))"
    }
}

extension HelioKeyRetryRule {
    /// The phase a session stays in instead of authenticating, or nil to authenticate. A key store
    /// without a trust record (`HelioKeyStoring.trust` nil) keeps decision 7: a marked key is never tried.
    @MainActor
    static func hold(_ keyStore: (any HelioKeyStoring)?, attempt: HelioKeyAttempt, now: Date) -> HelioSession.Phase? {
        guard let keyStore else { return nil }
        guard let trust = keyStore.trust else { return keyStore.isRejected ? .keyRejected : nil }
        switch trust.gate(attempt: attempt, now: now) {
        case .authenticate: return nil
        case .holdRefused: return .keyRefused
        case .holdRejected: return .keyRejected
        }
    }
}

extension HelioKeyAttempt {
    /// A connection's attempt kind, from how it was made (`HelioConnection.makeSession`). In the
    /// background every connection is automatic, whatever asked for it.
    static func forConnection(appIsActive: Bool, passingOver: Bool, tryAgain: Bool) -> HelioKeyAttempt {
        guard appIsActive else { return .automatic }
        if passingOver { return .search }
        return tryAgain ? .byHand : .opened
    }

    /// How long a "Try again" stays the reason for the next connection.
    static let tryAgainLifetime: TimeInterval = 30

    static func tryAgainApplies(requestedAt: Date?, now: Date) -> Bool {
        guard let requestedAt else { return false }
        let age = now.timeIntervalSince(requestedAt)
        return age >= 0 && age <= tryAgainLifetime
    }
}

extension HelioKeyRetryRule {
    /// A link whose session holds a refused key (122b) doesn't reconnect by itself when it drops, like
    /// a busy strap's (no reconnect loop), and without the busy latch.
    static func endsStandingConnect(_ phase: HelioSession.Phase?) -> Bool {
        phase == .keyRefused
    }

    /// The app came to the front (or was pulled to refresh) with a refused key held on the live link:
    /// a fresh connection may try it now (122b: at once, at most once a minute). A rejected key is not
    /// reconnected for: it waits for a connection that happens anyway, or "Try again" (122c).
    @MainActor
    static func foregroundRetryDue(phase: HelioSession.Phase?, keyStore: any HelioKeyStoring, now: Date) -> Bool {
        phase == .keyRefused && hold(keyStore, attempt: .opened, now: now) == nil
    }
}

extension HelioKeyStoring {
    /// Decision 122b: the strap refused the saved key, which worked before, and it isn't marked
    /// rejected: the app retries it by itself. For the status line while no session holds it.
    var isRefusedPendingRetry: Bool {
        guard let trust = trust?.trust else { return false }
        return trust.refusals > 0 && !trust.rejected
    }
}
