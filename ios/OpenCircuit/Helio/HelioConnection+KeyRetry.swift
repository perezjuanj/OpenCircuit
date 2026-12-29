import Foundation

// Decision 122 (#487): the two ways a person retries the key: opening the app (or pulling to
// refresh) and "Try again" on a rejected key. Neither creates a wake, a timer or a scan of its own.

extension HelioConnection {
    /// The app came to the front, or was pulled to refresh (ContentView): the standing reconnect, as
    /// before. With a refused key held on the live link (`.keyRefused`), a fresh connection instead
    /// when the key may be tried (at most once a minute): one auth per connection, so a retry needs one.
    func reconnectFromForeground() {
        if let session, HelioKeyRetryRule.foregroundRetryDue(phase: session.phase, keyStore: keyStore, now: Date()) {
            helioLog.notice("helio: the app came to the front with a refused key; reconnecting to try it")
            reconnectNow()
            return
        }
        reconnectKnown()
    }

    /// "Try again" on a rejected key (122c, 122d): a fresh connection that tries the saved key, at most
    /// once every 10 s. false (nothing done) when it is too soon.
    @discardableResult
    func tryKeyAgain() -> Bool {
        guard HelioKeyRetryRule.hold(keyStore, attempt: .byHand, now: Date()) == nil else { return false }
        tryAgainRequestedAt = Date()
        reconnectNow()
        return true
    }
}
