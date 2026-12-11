// The words for Body age (#426, decision 105e). Tests pin the key phrases and the banned ones
// (`BodyAgeCopyTests`). The number is an estimate from a published fitness model, never a medical
// finding: the copy says so, and never promises a direction of change.

import Foundation
import OpenCircuitKit

enum BodyAgeCopy {
    static let title = String(localized: "Body age")
    static let estimateTag = String(localized: "estimate", comment: "Body age tile tag: the number is an estimate")

    // MARK: Delta against the real age

    /// "3 years younger than your age", "1 year older than your age", "Same as your age".
    static func delta(_ years: Int) -> String {
        if years == 0 { return String(localized: "Same as your age") }
        if years < 0 {
            return CountText.format(NSLocalizedString("%lld years younger than your age", comment: "Body age vs the real age"), -years)
        }
        return CountText.format(NSLocalizedString("%lld years older than your age", comment: "Body age vs the real age"), years)
    }

    static func realAge(_ age: Int) -> String { String(localized: "Your age: \(String(age))") }

    // MARK: States

    static func gate(_ gate: BodyAge.Gate) -> String {
        switch gate {
        case .ageNotSet, .sexNotSet:
            return String(localized: "Set your age and sex in Profile to see your body age.")
        case .stale:
            return String(localized: "No new data in the last 7 days. Wear your device and sync to update it.")
        case .restingHRDays(let n):
            return String(localized: "\(String(n)) of 14 days with a resting heart rate so far.")
        case .activityDays(let n):
            return String(localized: "\(String(n)) of 7 days with activity data so far.")
        }
    }

    /// The tile's short line for a gated state.
    static func tileGate(_ gate: BodyAge.Gate) -> String {
        switch gate {
        case .ageNotSet, .sexNotSet:  return String(localized: "Set age and sex")
        case .stale:                  return String(localized: "No new data in 7 days")
        case .restingHRDays(let n):   return String(localized: "\(String(n)) of 14 days")
        case .activityDays(let n):    return String(localized: "\(String(n)) of 7 active days")
        }
    }

    static let gatedExplainer = String(localized: "Body age needs at least 14 days with a resting heart rate in the last 30, and activity data on each of the last 7 days.")

    // MARK: VoiceOver

    /// "Body age 34, 3 years younger than your age, estimate".
    static func accessibility(shown: Int?, years: Int?, gate: BodyAge.Gate?) -> String {
        guard let shown, let years else {
            return String(localized: "Body age, \(gate.map(tileGate) ?? String(localized: "no value yet"))")
        }
        if let gate {
            return String(localized: "Body age \(String(shown)), \(delta(years)), estimate, \(tileGate(gate))")
        }
        return String(localized: "Body age \(String(shown)), \(delta(years)), estimate")
    }

    // MARK: Detail page

    static let chartTitle = String(localized: "Last 90 days")
    static let habitsTitle = String(localized: "What moves it")
    static let habitsNote = String(localized: "These habits are shown for context. They don't change the number.")
    static let methodTitle = String(localized: "How it's calculated")
    static let method = String(localized: "Body age compares your estimated fitness with an average person of your age and sex. It uses a published model from a large Norwegian study (HUNT) that estimates fitness from age, sex, resting heart rate and a weekly activity index, without an exercise test. Your resting heart rate is the median of the last 7 days. The activity index multiplies how often you exercised in the last 7 days, how hard (your heart-rate zones) and for how long. Body age is the age at which an average person has your estimated fitness. Waist size is part of the model, but it is the same for you and the comparison, so it cancels out.")
    static let peerAssumption = String(localized: "The average person is assumed to exercise 2–3 times a week, hard enough to be breathless and sweaty, for 30–60 minutes. This reference is OpenCircuit's own assumption, not a published figure. The average resting heart rate (57.8 bpm for men, 61.3 bpm for women) comes from the same study.")
    static let direction = String(localized: "Estimates like this get the direction of a change right only about half the time, so it moves slowly on purpose.")
    static let smoothing = String(localized: "Each day the number moves 12 percent of the way towards that day's estimate, and it stays between 20 and 80 and within 15 years of your age.")
    static let notMedicalAdvice = String(localized: "Not medical advice. Body age is an estimate of fitness, not a measure of your health.")
    /// The detail page's "How it's calculated" lines, in order.
    static var methodLines: [String] { [method, workoutsMethod, peerAssumption, smoothing, direction] }
    /// Decision 105k: which workouts count.
    static let workoutsMethod = String(localized: "Workouts count from every app that saves them to Apple Health, not only OpenCircuit. They are only read, never written back, and a workout two apps logged counts once.")

    /// The activity row's footnote (decision 105k): how many workouts the last 7 days counted.
    static func workoutsNote(counted: Int, otherApps: Int) -> String {
        if counted == 0 {
            return String(localized: "No workouts in Apple Health in the last 7 days. Workouts from other apps count when OpenCircuit may read Workouts in the Health app.")
        }
        if otherApps == 0 {
            return String(localized: "Workouts counted in the last 7 days: \(String(counted))")
        }
        return String(localized: "Workouts counted in the last 7 days: \(String(counted)), from other apps: \(String(otherApps))")
    }
    static let historyStarts = String(localized: "History starts when OpenCircuit first had enough data.")

    // MARK: Habit rows

    static func habitTitle(_ h: BodyAge.Habit) -> String {
        switch h {
        case .sleep:    return String(localized: "Sleep")
        case .bedtime:  return String(localized: "Bedtime consistency")
        case .steps:    return String(localized: "Steps")
        case .hrv:      return String(localized: "HRV")
        case .activity: return String(localized: "Activity index")
        }
    }

    static func verdict(_ v: BodyAge.Verdict) -> String {
        switch v {
        case .better:  return String(localized: "Better", comment: "Body age habit verdict")
        case .typical: return String(localized: "Typical", comment: "Body age habit verdict")
        case .worse:   return String(localized: "Worse", comment: "Body age habit verdict")
        }
    }

    static func sentence(_ row: BodyAge.HabitRow) -> String {
        switch (row.habit, row.verdict) {
        case (.sleep, .better):     return String(localized: "You sleep as long as you need, or longer.")
        case (.sleep, .typical):    return String(localized: "You sleep a little less than you need.")
        case (.sleep, .worse):      return String(localized: "You sleep well under what you need.")
        case (.bedtime, .better):   return String(localized: "You go to sleep at about the same time each night.")
        case (.bedtime, .typical):  return String(localized: "Your time of falling asleep varies by an hour or so.")
        case (.bedtime, .worse):    return String(localized: "Your time of falling asleep varies a lot.")
        case (.steps, .better):     return String(localized: "You reach your step goal on average.")
        case (.steps, .typical):    return String(localized: "You are a little under your step goal on average.")
        case (.steps, .worse):      return String(localized: "You are well under your step goal on average.")
        case (.hrv, .better):       return String(localized: "Your HRV is above the norm for your age.")
        case (.hrv, .typical):      return String(localized: "Your HRV is close to the norm for your age.")
        case (.hrv, .worse):        return String(localized: "Your HRV is below the norm for your age.")
        case (.activity, .better):  return String(localized: "You exercise more than the average person in the comparison.")
        case (.activity, .typical): return String(localized: "You exercise about as much as the average person in the comparison, or a little less.")
        case (.activity, .worse):   return String(localized: "You exercise less than the average person in the comparison.")
        }
    }

    static func suggestion(_ row: BodyAge.HabitRow) -> String {
        if row.verdict == .better { return String(localized: "Keep it up.") }
        switch row.habit {
        case .sleep:    return String(localized: "Try going to bed a little earlier.")
        case .bedtime:  return String(localized: "Going to bed within the same hour each night can help.")
        case .steps:    return String(localized: "A short walk on more days can help.")
        case .hrv:      return String(localized: "Regular sleep and exercise tend to help HRV over time.")
        case .activity: return String(localized: "Sessions of 30 minutes or more that leave you breathless, a few times a week, raise the index most.")
        }
    }

    /// The row's measured value, e.g. "7 h 40 m a night, need 8 h".
    static func value(_ row: BodyAge.HabitRow) -> String {
        switch row.habit {
        case .sleep:
            let need = row.reference.map { SleepNeedText.duration(Int($0.rounded())) } ?? ""
            return String(localized: "\(SleepNeedText.duration(Int(row.value.rounded()))) a night, need \(need)")
        case .bedtime:
            return String(localized: "Spread \(String(Int(row.value.rounded()))) min")
        case .steps:
            let goal = Int((row.reference ?? 0).rounded()).formatted()
            return String(localized: "\(Int(row.value.rounded()).formatted()) a day, goal \(goal)")
        case .hrv:
            let norm = String(Int((row.reference ?? 0).rounded()))
            return String(localized: "\(String(Int(row.value.rounded()))) ms, norm \(norm) ms (OpenCircuit estimate)")
        case .activity:
            return String(localized: "\(OnScreenFormat.fixed(row.value, digits: 1)) of 15, comparison 3.75")
        }
    }

    /// One sentence VoiceOver reads for a habit row.
    static func rowAccessibility(_ row: BodyAge.HabitRow) -> String {
        String(localized: "\(habitTitle(row.habit)): \(verdict(row.verdict)). \(value(row)). \(sentence(row)) \(suggestion(row))")
    }

    static let noHabitData = String(localized: "Not enough data yet for the habit rows.")

    // MARK: Sources & methods (HealthSources topic)

    static let sourcesTitle = String(localized: "Body age (estimate)")
    static let sourcesMethod = String(localized: "Body age is the age at which an average person of your sex has the fitness (VO₂ max) the HUNT non-exercise model estimates for you from your age, resting heart rate (median of the last 7 days) and a weekly activity index (how often, how hard and how long you exercised in the last 7 days, from your exercise minutes, heart-rate zones and the workouts any app saved to Apple Health). The model's waist term cancels out. The reference resting heart rate is the HUNT 3 fitness study mean; the reference activity (2–3 times a week, breathless and sweaty, 30–60 minutes) is OpenCircuit's own assumption. The number moves 12 percent of the way to each day's estimate. Estimates like this get the direction of a change right only about half the time.")
}
