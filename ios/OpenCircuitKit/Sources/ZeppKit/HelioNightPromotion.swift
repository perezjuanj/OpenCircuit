import Foundation
import OpenCircuitKit

// Decision 104 (#278, reopened on build 110): a later, bigger sleep of a night that the stitch left
// apart from a shorter one already in Apple Health. Before this, 58b kept the later sleep out for good
// (it doesn't overlap the written span, so it never "extends" it), and it was stored neither as a night
// nor as a nap. 104a is 28d/28f's ordinary rule ("of two same-key sleeps that do not overlap, the longer
// one ending in the wake window is the night") applied once the shorter one is already in Health. It is
// a predicate of its own: `overnightVerdict`, `areOneNight`, `stitch` and `napGap` are untouched (104f),
// and a pair the stitch joins never reaches it.

extension HelioSleepSelection {

    /// What `promotion(of:over:)` found. Only `.promote` lets the incoming sleep become the night.
    public enum PromotionVerdict: Equatable {
        /// 104a holds: the incoming sleep becomes the night, the written one demotes to a nap.
        case promote
        /// The two overlap (touching edges don't count): 58b's rule, never this one.
        case overlaps
        /// They file under different night keys (judged in the incoming sleep's recorded zone, 28e).
        case otherNightKey
        /// The incoming sleep doesn't end in its key's wake window (28d).
        case endsOutsideWakeWindow
        /// The incoming sleep isn't LONGER asleep than the written one (equal is not longer).
        case notLonger
    }

    /// Decision 104a: whether `incoming`, a sleep the stitch left apart from the night already written
    /// to Apple Health for its key (`written`: its segments as stored, its window the written span),
    /// becomes that key's night. All of these, judged in `incoming`'s recorded zone (28e):
    /// - the two are disjoint (touching edges are not an overlap);
    /// - both file under the same night key, and `incoming` ends in that key's wake window (28d);
    /// - `incoming` is LONGER asleep: the asleep stages of each, never the in-bed envelope, so neither a
    ///   lead-in (77) nor an awake fill (74) decides which half wins.
    ///
    /// The strap must own both wholly (decision 28): the caller's check, as the ownership log is the
    /// app's. Pure: nothing is read or stored.
    public static func promotion(of incoming: Night, over written: Night) -> PromotionVerdict {
        guard !overlaps(incoming.window, written.window) else { return .overlaps }
        let calendar = incoming.recordedCalendar
        let key = SleepNightKey.night(inBedStart: incoming.window.start, inBedEnd: incoming.window.end, calendar: calendar)
        guard SleepNightKey.night(inBedStart: written.window.start, inBedEnd: written.window.end, calendar: calendar) == key else {
            return .otherNightKey
        }
        guard SleepNightKey.endsInWakeWindow(incoming.window.end, calendar: calendar) else { return .endsOutsideWakeWindow }
        guard SleepStaging.totalAsleep(incoming.segments) > SleepStaging.totalAsleep(written.segments) else { return .notLonger }
        return .promote
    }
}

extension HelioFetchPlan {

    /// Decision 104e: how far back a re-derivation may reach: the plan's own floor (`maxLookback`) and
    /// the strap's current ownership start (`notBefore`, decision 28), rounded UP to its minute so the
    /// fetch never starts even seconds inside time the strap didn't own.
    public static func sleepRehealFloor(now: Date, notBefore: Date?) -> Date {
        let floor = floorToMinute(now.addingTimeInterval(-maxLookback))
        guard let notBefore else { return floor }
        return max(floor, Date(timeIntervalSince1970: (notBefore.timeIntervalSince1970 / 60).rounded(.up) * 60))
    }

    /// Decision 104e: where the sleep-session fetch must start for the strap to re-deliver the night
    /// keyed `nightKey`: the start of the day BEFORE the key (a night keyed K, the start of the day it
    /// ends on, began after it, and so did its record's session timestamp), never before
    /// `sleepRehealFloor`. nil when the night ended before that floor: nothing may re-fetch it.
    public static func sleepRehealStart(nightKey: Date, now: Date, notBefore: Date?) -> Date? {
        let floor = sleepRehealFloor(now: now, notBefore: notBefore)
        guard nightKey.addingTimeInterval(86_400) > floor else { return nil }
        return max(floorToMinute(nightKey.addingTimeInterval(-86_400)), floor)
    }

    /// Decision 104e: the sleep-session (`0x48`) watermark that makes the strap re-deliver the nights
    /// keyed `nightKeys` once more (one re-derivation each, the caller's ledger): the earliest
    /// `sleepRehealStart` among them. nil when none can be re-fetched, or when the plan already starts
    /// the sleep fetch there or earlier (`plannedSince`, `plan`'s sleep-session start without a
    /// rewind): those nights are re-delivered anyway. `plan` takes the earlier of this watermark and
    /// its temperature overlap, and bounds it by `notBefore` again.
    public static func sleepRehealCursor(nightKeys: [Date], plannedSince: Date, now: Date, notBefore: Date?) -> Date? {
        guard let target = nightKeys.compactMap({ sleepRehealStart(nightKey: $0, now: now, notBefore: notBefore) }).min() else {
            return nil
        }
        return target < plannedSince ? target : nil
    }
}
