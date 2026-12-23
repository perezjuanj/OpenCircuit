import Foundation
import ZeppKit

/// #372: telling two Helio Straps apart.
///
/// Every strap advertises the same name (`docs/ZEPP_PROTOCOL.md` §1), so a search can't tell the
/// person's strap from one nearby (a strap given to someone in the same home). The key can: only the
/// strap it was minted for accepts it. So in a foreground connect, a strap that answers `10 05 25` is
/// passed over instead of having the key marked rejected, and the search goes on.
///
/// - A refusing strap is skipped for the rest of this connect, and its identifier isn't saved: a
///   strap reached while passing one over is saved only once it accepts the key.
/// - A search that runs out with only refusing straps counts as ONE refusal of the key, through decision
///   122b (`ranOut(recordingIn:now:)`): a key that worked before is retried later, an unproven one is
///   marked rejected as decision 7 always did. The app goes back to the first refusing strap (standard
///   heart rate only).
/// - Background paths never pass a refusal on (`HelioSession.passesWrongKeyOn` is off): iOS drops
///   unfiltered background scans, so there is nothing to search with.
struct HelioStrapSearch: Equatable {
    /// Straps that refused the key in this connect, in the order they were tried.
    private(set) var refused: [UUID] = []
    /// What each refusing connection counted as other traffic before its refusal (122i), for the
    /// run-out's line. A refusal reported without a count adds nothing: no 0 is made up.
    private(set) var otherTrafficCounts: [Int] = []

    /// A strap has refused the key in this connect: the next one is saved only once it accepts.
    var isPassingOver: Bool { !refused.isEmpty }

    /// A search result to ignore: it already refused the key.
    func skips(_ id: UUID) -> Bool { refused.contains(id) }

    /// A session should pass a wrong key on (look further) rather than mark it rejected: only with the
    /// app in front and no background run holding or adopting the link.
    static func passesWrongKeyOn(appIsActive: Bool, backgroundRunActive: Bool) -> Bool {
        appIsActive && !backgroundRunActive
    }

    /// The strap `id` refused the key: skip it from now on. `otherTraffic`: what that connection
    /// counted (`HelioSession.otherTrafficBeforeAuth`), nil when nothing counted.
    mutating func refusedBy(_ id: UUID, otherTraffic: Int? = nil) {
        if !refused.contains(id) { refused.append(id) }
        if let otherTraffic { otherTrafficCounts.append(otherTraffic) }
    }

    /// The search found no other strap. Returns the strap to go back to with the key marked rejected
    /// (the first that refused), or nil when nothing refused (a plain "not found"). Ends the connect.
    mutating func ranOut() -> UUID? {
        defer { reset() }
        return refused.first
    }

    /// `ranOut()`, with the search's refusal recorded once (decision 122b, 122g): a proven key gets a
    /// refusal on record, never the mark at once; an unproven one (or a store without a record) is
    /// marked rejected. Returns the strap to go back to, and the refusal's diagnostics line when a
    /// record is kept; nil when nothing refused (nothing is recorded).
    @MainActor
    mutating func ranOut(recordingIn keyStore: any HelioKeyStoring, now: Date,
                         foreground: Bool = true) -> (strap: UUID, refusal: HelioKeyRefusalReport?)? {
        let counts = otherTrafficCounts
        guard let first = ranOut() else { return nil }
        guard let trust = keyStore.trust else {
            keyStore.markRejected()
            return (first, nil)
        }
        let (_, record) = trust.recordRefusal(now: now)
        // 122m: what the refusing connections counted, the highest of several; never a 0 nobody counted.
        return (first, HelioKeyRefusalReport(status: ZeppAuthenticator.statusWrongKey, trust: record, now: now, foreground: foreground,
                                             otherTraffic: counts.max(), refusingConnections: max(counts.count, 1)))
    }

    /// A strap accepted the key, or a new connect started: forget the refusals.
    mutating func reset() {
        refused = []
        otherTrafficCounts = []
    }
}
