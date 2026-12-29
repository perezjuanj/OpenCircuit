import Foundation
import OpenCircuitKit
import SwiftData
import ZeppKit

// Decision 129: a strap nap the app has found but can't save yet.
//
// A strap nap is judged only 60 min after it ended (`HelioSleepSelection.napSettleTime`), because a sleep
// that starts within that hour joins it. Until then nothing showed it, so a nap looked missed for an hour
// or more. Now its window is remembered, and the Naps screen and the Sleep card show it as not final.
//
// It changes no sync and asks for none (129c): by day the app already asks for a refresh every 15 min.
// It is not a nap yet: no `StoredNap` row, never in a total, a score or sleep need, never exported, never
// written to Apple Health, and no night reads it. Only the ordinary save (`storeNaps`) makes it a nap.

/// The settling windows as they are kept and shown. Pure, so views and tests read one rule.
enum HelioSettlingNaps {
    /// Standard-defaults key: `[[start, end]]` in seconds since 1970, as JSON (a view observes it with
    /// `@AppStorage`, which takes `Data`).
    static let key = "nap.strapSettling.v1"

    /// How long after it ended a window is still remembered. Past this its sync isn't coming today: it
    /// stops being shown. The nap itself is still saved by any later sync that finds it.
    static let lifetime: TimeInterval = 6 * 3600

    static func decode(_ data: Data) -> [DateInterval] {
        let raw = (try? JSONDecoder().decode([[Double]].self, from: data)) ?? []
        return raw.compactMap { pair in
            guard pair.count == 2, pair[1] > pair[0] else { return nil }
            return DateInterval(start: Date(timeIntervalSince1970: pair[0]), end: Date(timeIntervalSince1970: pair[1]))
        }
    }

    static func encode(_ windows: [DateInterval]) -> Data {
        (try? JSONEncoder().encode(windows.map { [$0.start.timeIntervalSince1970, $0.end.timeIntervalSince1970] })) ?? Data()
    }

    static func isLive(_ window: DateInterval, now: Date) -> Bool {
        // A strap clock may run a little ahead; anything further is no window of today's.
        (-3600...lifetime).contains(now.timeIntervalSince(window.end))
    }

    /// 129b: what a screen shows, latest first: the live windows no stored nap overlaps (`stored`: the
    /// saved naps' windows, so a nap is never on screen twice).
    static func shown(_ data: Data, stored: [DateInterval], now: Date) -> [DateInterval] {
        decode(data)
            .filter { window in
                isLive(window, now: now) && !stored.contains { $0.start < window.end && window.start < $0.end }
            }
            .sorted { $0.start > $1.start }
    }

    /// The windows after one sync judged its naps. `found` are this sync's settling naps; `read` are the
    /// times of the activity minutes it read. A window kept from an earlier sync stays only when this sync
    /// could not judge it (it did not read every one of its minutes) and `found` does not replace it.
    static func merged(kept: [DateInterval], found: [DateInterval], read: Set<Date>, now: Date) -> [DateInterval] {
        let unjudged = kept.filter { old in
            let minutes = read.filter { old.start <= $0 && $0 < old.end }.count
            if Double(minutes) * 60 >= old.duration { return false }
            return !found.contains { $0.start < old.end && old.start < $0.end }
        }
        return (unjudged + found).filter { isLive($0, now: now) }.sorted { $0.start < $1.start }
    }
}

extension LocalStore {
    /// 129: remember what this sync made of the settling naps, dropping every window a stored night or nap
    /// has taken since (the rule that drops a kept-out block, `helioKeptOutBlockIsGone`).
    func updateHelioSettlingNaps(found: [DateInterval], read: Set<Date>, now: Date) {
        let kept = Self.helioSettlingNaps()
        guard !kept.isEmpty || !found.isEmpty else { return }
        let windows = HelioSettlingNaps.merged(kept: kept, found: found, read: read, now: now)
            .filter { !helioKeptOutBlockIsGone($0) }
        guard windows != kept else { return }
        if windows.isEmpty {
            UserDefaults.standard.removeObject(forKey: HelioSettlingNaps.key)
        } else {
            UserDefaults.standard.set(HelioSettlingNaps.encode(windows), forKey: HelioSettlingNaps.key)
        }
    }

    static func helioSettlingNaps() -> [DateInterval] {
        UserDefaults.standard.data(forKey: HelioSettlingNaps.key).map(HelioSettlingNaps.decode) ?? []
    }
}
