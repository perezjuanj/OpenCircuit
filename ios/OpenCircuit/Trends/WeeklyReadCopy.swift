// "Your week" card's words (#427, decision 106). The template read and plan are built here from the
// Kit's `WeeklyRead.Summary`, so they are localized; the facts handed to the on-device model stay
// English (`WeeklyRead.readFacts`, machine text). Tests pin the key phrases.

import Foundation
import OpenCircuitKit

enum WeeklyReadCopy {
    static let title = String(localized: "Your week")
    static let nextWeek = String(localized: "Next week")
    static let empty = String(localized: "Your week needs at least 4 days of data in each of the last two weeks before it can compare them.")
    static let writing = String(localized: "Writing with Apple Intelligence…")
    /// Same words as the Today brief's byline (one catalog key).
    static var byline: String { TodayBriefCopy.byline }

    /// 106d: the byline shows only while model text is on screen. `read` / `plan` are the model
    /// texts shown (nil = that part shows the template). The card asks once for the read panel
    /// (`plan: nil`) and, when the read panel has none, once for the plan.
    static func showsByline(read: String?, plan: String?) -> Bool {
        read != nil || plan != nil
    }
    static let footnote = String(localized: "Compared with the week before. Not medical advice.")
    static let loading = String(localized: "Comparing your last two weeks…")

    /// "Jun 2 – 8": the compared week, in the locale's order.
    static func range(_ week: DateInterval, calendar: Calendar = .current) -> String {
        let last = calendar.date(byAdding: .day, value: -1, to: week.end) ?? week.end
        return (week.start..<last).formatted(.interval.month(.abbreviated).day())
    }

    // MARK: Metric names and values

    static func name(_ m: WeeklyRead.Metric) -> String {
        switch m {
        case .timeAsleep: return String(localized: "Time asleep")
        case .sleepScore: return String(localized: "Sleep score")
        case .bedtimeSpread: return String(localized: "Bedtime spread")
        case .nightsUnderNeed: return String(localized: "Short nights")
        case .steps: return String(localized: "Steps a day")
        case .stepGoalDays: return String(localized: "Step goal days")
        case .exercise: return String(localized: "Exercise a day")
        case .restingHR: return String(localized: "Resting HR")
        case .hrv: return String(localized: "Overnight HRV")
        case .stress: return String(localized: "Overnight stress")
        case .workouts: return String(localized: "Workouts")
        case .trainingLoad: return String(localized: "Training load")
        }
    }

    /// The value in a row: this week's when `thisWeek`, the week before's otherwise.
    static func value(_ c: WeeklyRead.Comparison, thisWeek: Bool) -> String {
        let v = thisWeek ? c.thisWeek : c.previousWeek
        let whole = Int(v.rounded())
        switch c.metric {
        case .timeAsleep, .bedtimeSpread:
            return Duration.seconds(whole * 60).formatted(.units(allowed: [.hours, .minutes], width: .narrow))
        case .sleepScore, .stress:
            return String(whole)
        case .nightsUnderNeed, .stepGoalDays:
            let of = thisWeek ? c.outOfThisWeek : c.outOfPreviousWeek
            return String(localized: "\(String(whole)) of \(String(of))")
        case .steps:
            return (Int((v / 100).rounded()) * 100).formatted(.number)
        case .exercise:
            return String(localized: "\(String(whole)) min")
        case .restingHR:
            return String(localized: "\(String(whole)) bpm")
        case .hrv:
            return String(localized: "\(String(whole)) ms")
        case .workouts:
            return String(whole)
        case .trainingLoad:
            return String(whole)
        }
    }

    /// The row as one VoiceOver sentence.
    static func rowAccessibility(_ c: WeeklyRead.Comparison) -> String {
        let (name, this, prev) = (name(c.metric), value(c, thisWeek: true), value(c, thisWeek: false))
        switch c.direction {
        case .up: return String(localized: "\(name), \(this) last week, up from \(prev) the week before")
        case .down: return String(localized: "\(name), \(this) last week, down from \(prev) the week before")
        case .same: return String(localized: "\(name), \(this) last week, about the same as \(prev) the week before")
        }
    }

    // MARK: Template read (the must-mention facts, never omitted)

    static func templateRead(_ s: WeeklyRead.Summary) -> String {
        var out: [String] = []
        if s.watchPair, let rhr = s.comparison(.restingHR), let hrv = s.comparison(.hrv) {
            out.append(String(localized: "Your resting heart rate went up to \(value(rhr, thisWeek: true)) while your overnight HRV went down to \(value(hrv, thisWeek: true))."))
        }
        if let m = s.biggestChange, let c = s.comparison(m) {
            let (name, this, prev) = (name(m), value(c, thisWeek: true), value(c, thisWeek: false))
            switch c.direction {
            case .up: out.append(String(localized: "Biggest change: \(name), up to \(this) from \(prev)."))
            case .down: out.append(String(localized: "Biggest change: \(name), down to \(this) from \(prev)."))
            case .same: break
            }
        }
        if out.isEmpty { out.append(String(localized: "Your numbers were about the same as the week before.")) }
        return out.joined(separator: " ")
    }

    // MARK: Template plan (106c lines)

    static func planLine(_ rule: WeeklyRead.PlanRule) -> String {
        switch rule {
        case .easierDays: return String(localized: "An easier day or two may help you recover.")
        case .earlierBedtime(let n): return String(localized: "Try getting to bed about \(String(n)) minutes earlier.")
        case .regularBedtime: return String(localized: "Going to bed within the same hour each night can help.")
        case .moreWalks: return String(localized: "A short walk on more days could get you to your step goal.")
        case .steady: return String(localized: "Keep doing what you did this week.")
        }
    }
}
