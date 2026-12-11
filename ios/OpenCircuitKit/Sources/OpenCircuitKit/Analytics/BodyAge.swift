// Body age (#426, decision 105): a fitness-age estimate from resting heart rate and a weekly
// activity index, compared with an average peer of the same age and sex. Pure: no clock, no store.
//
// MODEL (105a). Nes BM et al., Med Sci Sports Exerc 2011;43(11):2024-2030 (HUNT), coefficients as
// reprinted in Peterman et al., JAHA 2020;9(11):e015117, Table 2:
//   men:   VO2 = 100.27 − 0.296·age + 0.226·PA − 0.369·WC − 0.155·RHR
//   women: VO2 = 74.736 − 0.247·age + 0.198·PA − 0.259·WC − 0.114·RHR
// Body age is the age at which an average peer (RHRref, PAref, same waist) has the user's VO2:
//   age + (rhrC·(RHR − RHRref) − paC·(PA − PAref)) / ageC
// The waist term is on both sides, so it cancels and no waist input is needed.
// RHRref: HUNT 3 Fitness Study means, Nauman J et al., PLoS ONE 2012;7(9):e45021, Table 1.
// PAref 3.75 ("2–3 times a week × breathless and sweaty × 30–60 min") is an OpenCircuit ASSUMPTION.
//
// PA INDEX (HUNT, Kurtze 2008; scoring per Nauman 2012): frequency × intensity × duration, 0–15.
// Measured from data (an OpenCircuit mapping): a session is a run of exercise minutes
// (`ExerciseMinutes.elevatedPieces`) of at least 10 minutes with gaps of at most 5 minutes, or a
// recorded workout. Where a workout covers the time, its exercise minutes are the workout's, never
// counted again. Workouts are every app's in Apple Health, read only (decision 105k): overlapping ones
// are merged first (`mergedWorkouts`), so one session two apps logged counts once.
//
// SMOOTHING, CLAMP, GATES (105b): the shown value moves 12% of the way to each day's estimate,
// clamped to 20–80 and to ±15 years of the real age. The gates are in `evaluate`.
//
// HABIT ROWS (105c) are display only: they never change the number.

import Foundation

public enum BodyAge {

    // MARK: - Constants (105a, 105b)

    public struct Coefficients: Equatable, Sendable {
        public let intercept: Double
        public let ageC: Double
        public let paC: Double
        public let wcC: Double
        public let rhrC: Double
        /// The reference peer's resting heart rate (Nauman 2012, Table 1).
        public let rhrRef: Double
    }

    public static let men = Coefficients(intercept: 100.27, ageC: 0.296, paC: 0.226, wcC: 0.369, rhrC: 0.155,
                                         rhrRef: 57.8)
    public static let women = Coefficients(intercept: 74.736, ageC: 0.247, paC: 0.198, wcC: 0.259, rhrC: 0.114,
                                           rhrRef: 61.3)

    public static func coefficients(_ sex: BiologicalSex) -> Coefficients {
        switch sex {
        case .male:   return men
        case .female: return women
        }
    }

    /// The reference peer's activity index: an OpenCircuit assumption, not a published number.
    public static let paRef = 3.75
    /// EMA weight: the shown value moves this share of the way to each day's estimate.
    public static let alpha = 0.12
    public static let shownRange: ClosedRange<Double> = 20...80
    /// The shown value stays within this many years of the real age.
    public static let maxDeltaYears = 15.0

    /// Gates (105b).
    public static let minRestingHRDays = 14
    public static let restingHRWindowDays = 30
    public static let rhrMedianDays = 7
    public static let activityWindowDays = 7

    /// Session rule (105a mapping).
    public static let minSessionMinutes = 10.0
    public static let maxSessionGap: TimeInterval = 5 * 60

    // MARK: - Model

    /// The full Nes 2011 non-exercise VO2peak (ml/kg/min). Only the tests need the waist: it cancels in
    /// `estimate`.
    public static func vo2Peak(sex: BiologicalSex, age: Double, pa: Double, waistCm: Double, rhr: Double) -> Double {
        let c = coefficients(sex)
        return c.intercept - c.ageC * age + c.paC * pa - c.wcC * waistCm - c.rhrC * rhr
    }

    /// The raw body age (years), unsmoothed and unclamped.
    public static func estimate(age: Double, sex: BiologicalSex, rhr: Double, pa: Double) -> Double {
        let c = coefficients(sex)
        return age + (c.rhrC * (rhr - c.rhrRef) - c.paC * (pa - paRef)) / c.ageC
    }

    /// `value` held within ±15 years of `age`, then within 20–80.
    public static func clamp(_ value: Double, age: Int) -> Double {
        let a = Double(age)
        let near = min(max(value, a - maxDeltaYears), a + maxDeltaYears)
        return min(max(near, shownRange.lowerBound), shownRange.upperBound)
    }

    /// The next shown value: the first one is the estimate itself; after that it moves 12% of the gap.
    public static func smoothed(previous: Double?, raw: Double, age: Int) -> Double {
        guard let previous else { return clamp(raw, age: age) }
        return clamp(previous + alpha * (raw - previous), age: age)
    }

    // MARK: - Activity index

    /// One session of exercise: a run of exercise minutes or a recorded workout.
    public struct Session: Equatable, Sendable {
        public let start: Date
        public let end: Date
        /// Exercise time in the session (a workout: its whole length).
        public let minutes: Double
        /// Seconds of the session's heart rate in zones 4–5, and in zones 2–5.
        public let highSeconds: Double
        public let moderateSeconds: Double
        public let totalSeconds: Double
        public let isWorkout: Bool
    }

    /// Sessions from the exercise-minute pieces and the recorded workouts. Pieces inside a workout's time
    /// are dropped (the workout counts once); the rest join across gaps of at most 5 minutes and count from
    /// 10 minutes. `hr` gives a workout's zones; a piece carries its own bpm.
    public static func sessions(pieces: [ExerciseMinutes.ElevatedPiece], workouts: [DateInterval],
                                hr: [HRSample], zones: HeartRateZones) -> [Session] {
        let outside = pieces.flatMap { clip($0, outside: workouts) }.sorted { $0.start < $1.start }
        var runs: [[ExerciseMinutes.ElevatedPiece]] = []
        for piece in outside {
            if let last = runs.last?.last, piece.start.timeIntervalSince(last.end) <= maxSessionGap {
                runs[runs.count - 1].append(piece)
            } else {
                runs.append([piece])
            }
        }
        var out: [Session] = runs.compactMap { run in
            let seconds = run.reduce(0) { $0 + $1.seconds }
            guard seconds / 60 >= minSessionMinutes, let first = run.first, let last = run.last else { return nil }
            var high = 0.0, moderate = 0.0
            for p in run {
                let z = zones.zone(bpm: p.bpm)?.rawValue ?? 0
                if z >= 4 { high += p.seconds }
                if z >= 2 { moderate += p.seconds }
            }
            return Session(start: first.start, end: last.end, minutes: seconds / 60, highSeconds: high,
                           moderateSeconds: moderate, totalSeconds: seconds, isWorkout: false)
        }
        for w in workouts where w.duration > 0 {
            var high = 0.0, moderate = 0.0, total = 0.0
            let inside = hr.filter { w.contains($0.start) && $0.start < w.end && $0.bpm > 0 }
                .sorted { $0.start < $1.start }
            for (i, s) in inside.enumerated() {
                let own = s.end.timeIntervalSince(s.start)
                let next = i + 1 < inside.count ? inside[i + 1].start : w.end
                let weight = own > 0 ? own : min(max(next.timeIntervalSince(s.start), 0), maxSessionGap)
                let z = zones.zone(bpm: s.bpm)?.rawValue ?? 0
                total += weight
                if z >= 4 { high += weight }
                if z >= 2 { moderate += weight }
            }
            out.append(Session(start: w.start, end: w.end, minutes: w.duration / 60, highSeconds: high,
                               moderateSeconds: moderate, totalSeconds: total, isWorkout: true))
        }
        return out.sorted { $0.start < $1.start }
    }

    /// The workouts as one interval per stretch of time: overlapping workouts (the same session logged
    /// by a watch and by another app, or by OpenCircuit and another app) become one, so a session two
    /// apps recorded counts once. Workouts that only touch end to start stay apart, and zero-length
    /// ones are dropped. Sorted by start.
    public static func mergedWorkouts(_ workouts: [DateInterval]) -> [DateInterval] {
        var out: [DateInterval] = []
        for w in workouts.filter({ $0.duration > 0 }).sorted(by: { $0.start < $1.start }) {
            if let last = out.last, w.start < last.end {
                out[out.count - 1] = DateInterval(start: last.start, end: max(last.end, w.end))
            } else {
                out.append(w)
            }
        }
        return out
    }

    /// The parts of `piece` outside every workout.
    static func clip(_ piece: ExerciseMinutes.ElevatedPiece, outside workouts: [DateInterval])
        -> [ExerciseMinutes.ElevatedPiece] {
        var parts = [piece]
        for w in workouts {
            parts = parts.flatMap { p -> [ExerciseMinutes.ElevatedPiece] in
                guard p.start < w.end, p.end > w.start else { return [p] }
                var keep: [ExerciseMinutes.ElevatedPiece] = []
                if p.start < w.start { keep.append(.init(start: p.start, end: w.start, bpm: p.bpm)) }
                if p.end > w.end { keep.append(.init(start: w.end, end: p.end, bpm: p.bpm)) }
                return keep
            }
        }
        return parts
    }

    public struct ActivityIndex: Equatable, Sendable {
        public let frequency: Double
        public let intensity: Double
        public let duration: Double
        public let sessionDays: Int
        public let medianSessionMinutes: Double?
        public var value: Double { frequency * intensity * duration }
    }

    /// Days with a session → HUNT frequency: 0 → 0, 1 → 1, 2–4 → 2.5, 5–7 → 5.
    public static func frequencyScore(sessionDays: Int) -> Double {
        switch sessionDays {
        case ..<1:  return 0
        case 1:     return 1
        case 2...4: return 2.5
        default:    return 5
        }
    }

    /// Zone shares → HUNT intensity: ≥ 50% in zones 4–5 → 3, else ≥ 50% in zones 2–5 → 2, else 1.
    public static func intensityScore(highShare: Double, moderateShare: Double) -> Double {
        if highShare >= 0.5 { return 3 }
        if moderateShare >= 0.5 { return 2 }
        return 1
    }

    /// Median session minutes → HUNT duration: < 15 → 0.1, 15–29 → 0.38, 30–60 → 0.75, > 60 → 1.0.
    public static func durationScore(medianMinutes: Double) -> Double {
        if medianMinutes < 15 { return 0.1 }
        if medianMinutes < 30 { return 0.38 }
        if medianMinutes <= 60 { return 0.75 }
        return 1.0
    }

    /// The activity index over `window` (the last 7 complete days): sessions count by the day they start.
    public static func activityIndex(sessions all: [Session], window: DateInterval,
                                     calendar: Calendar = .current) -> ActivityIndex {
        let sessions = all.filter { window.contains($0.start) && $0.start < window.end }
        let days = Set(sessions.map { calendar.startOfDay(for: $0.start) }).count
        let frequency = frequencyScore(sessionDays: days)
        guard !sessions.isEmpty else {
            return ActivityIndex(frequency: 0, intensity: 1, duration: 0.1, sessionDays: 0, medianSessionMinutes: nil)
        }
        let total = sessions.reduce(0) { $0 + $1.totalSeconds }
        let high = sessions.reduce(0) { $0 + $1.highSeconds }
        let moderate = sessions.reduce(0) { $0 + $1.moderateSeconds }
        let intensity = total > 0 ? intensityScore(highShare: high / total, moderateShare: moderate / total) : 1
        let median = Self.median(sessions.map(\.minutes))!
        return ActivityIndex(frequency: frequency, intensity: intensity, duration: durationScore(medianMinutes: median),
                             sessionDays: days, medianSessionMinutes: median)
    }

    // MARK: - Gates and one day

    public enum Gate: Equatable, Sendable {
        case ageNotSet
        case sexNotSet
        /// No resting heart rate or no activity data in the last 7 days.
        case stale
        /// Fewer than 14 of the last 30 days have a resting heart rate.
        case restingHRDays(Int)
        /// Fewer than 7 of the last 7 days have steps or heart rate.
        case activityDays(Int)
    }

    public struct DayResult: Equatable, Sendable {
        public let rawEstimate: Double
        public let rhr: Double
        public let pa: Double

        public init(rawEstimate: Double, rhr: Double, pa: Double) {
            self.rawEstimate = rawEstimate
            self.rhr = rhr
            self.pa = pa
        }
    }

    public enum Outcome: Equatable, Sendable {
        case gated(Gate)
        case estimate(DayResult)
    }

    /// The inputs for the estimate of `day` (its start of day). Resting HR: the days in `[day − 29, day]`
    /// count for the gate, `[day − 6, day]` for the median. Activity: `activityDays` (days with steps or
    /// heart rate) and `pa` cover the 7 complete days before `day`.
    public struct DayInputs: Equatable, Sendable {
        public var day: Date
        public var age: Int?
        public var sex: BiologicalSex?
        public var restingHR: [RestingHR.DailyValue]
        public var activityDays: Set<Date>
        public var pa: Double

        public init(day: Date, age: Int?, sex: BiologicalSex?, restingHR: [RestingHR.DailyValue],
                    activityDays: Set<Date>, pa: Double) {
            self.day = day
            self.age = age
            self.sex = sex
            self.restingHR = restingHR
            self.activityDays = activityDays
            self.pa = pa
        }
    }

    /// The 7 complete days before `day`: the activity window.
    public static func activityWindow(before day: Date, calendar: Calendar = .current) -> DateInterval {
        let end = calendar.startOfDay(for: day)
        let start = calendar.date(byAdding: .day, value: -activityWindowDays, to: end) ?? end
        return DateInterval(start: start, end: end)
    }

    /// The median of the resting HR days in `[day − 6, day]`, nil with none.
    public static func restingHRInput(_ values: [RestingHR.DailyValue], day: Date,
                                      calendar: Calendar = .current) -> Double? {
        median(values.filter { inDays($0.day, endingOn: day, count: rhrMedianDays, calendar) }.map(\.bpm))
    }

    public static func evaluate(_ input: DayInputs, calendar: Calendar = .current) -> Outcome {
        guard let age = input.age else { return .gated(.ageNotSet) }
        guard let sex = input.sex else { return .gated(.sexNotSet) }
        let day = calendar.startOfDay(for: input.day)
        let window = activityWindow(before: day, calendar: calendar)
        let activity = Set(input.activityDays.map { calendar.startOfDay(for: $0) })
            .filter { window.contains($0) && $0 < window.end }.count
        let rhr = restingHRInput(input.restingHR, day: day, calendar: calendar)
        if rhr == nil || activity == 0 { return .gated(.stale) }
        let rhrDays = Set(input.restingHR.map { calendar.startOfDay(for: $0.day) })
            .filter { inDays($0, endingOn: day, count: restingHRWindowDays, calendar) }.count
        if rhrDays < minRestingHRDays { return .gated(.restingHRDays(rhrDays)) }
        if activity < activityWindowDays { return .gated(.activityDays(activity)) }
        return .estimate(DayResult(rawEstimate: estimate(age: Double(age), sex: sex, rhr: rhr!, pa: input.pa),
                                   rhr: rhr!, pa: input.pa))
    }

    static func inDays(_ date: Date, endingOn day: Date, count: Int, _ calendar: Calendar) -> Bool {
        let d = calendar.startOfDay(for: date)
        guard let first = calendar.date(byAdding: .day, value: -(count - 1), to: calendar.startOfDay(for: day))
        else { return false }
        return d >= first && d <= calendar.startOfDay(for: day)
    }

    static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let s = values.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }

    // MARK: - Habit rows (105c, display only)

    public enum Verdict: String, Equatable, Sendable {
        case better, typical, worse
    }

    public enum Habit: String, CaseIterable, Sendable {
        case sleep, bedtime, steps, hrv, activity
    }

    public struct HabitRow: Equatable, Sendable {
        public let habit: Habit
        public let verdict: Verdict
        /// The person's value: minutes asleep, bedtime spread (minutes), steps, RMSSD (ms), PA index.
        public let value: Double
        /// What it is compared with: sleep need, —, step goal, the age norm, 3.75.
        public let reference: Double?

        public init(habit: Habit, verdict: Verdict, value: Double, reference: Double?) {
            self.habit = habit
            self.verdict = verdict
            self.value = value
            self.reference = reference
        }
    }

    public static let habitNights = 14
    public static let habitDays = 7
    /// Fewest nights or days a row is shown from.
    public static let minHabitSamples = 3

    /// Sleep: average time asleep vs need. At or above need is better; within 30 minutes under is typical
    /// (the band is an OpenCircuit choice).
    public static func sleepRow(asleepMinutes: [Int], needMin: Int) -> HabitRow? {
        let known = asleepMinutes.filter { $0 > 0 }
        guard known.count >= minHabitSamples else { return nil }
        let avg = Double(known.reduce(0, +)) / Double(known.count)
        let v: Verdict = avg >= Double(needMin) ? .better : (avg >= Double(needMin - 30) ? .typical : .worse)
        return HabitRow(habit: .sleep, verdict: v, value: avg, reference: Double(needMin))
    }

    /// Bedtime consistency: circular SD of sleep onsets. ≤ 45 min better, ≤ 90 min typical, else worse.
    public static func bedtimeRow(onsetMinutes: [Int]) -> HabitRow? {
        guard onsetMinutes.count >= minHabitSamples, let sd = circularSDMinutes(onsetMinutes) else { return nil }
        let v: Verdict = sd <= 45 ? .better : (sd <= 90 ? .typical : .worse)
        return HabitRow(habit: .bedtime, verdict: v, value: sd, reference: nil)
    }

    /// Steps: 7-day average vs the step goal. At goal better, from 75% typical (an OpenCircuit choice).
    public static func stepsRow(dailySteps: [Int], goal: Int) -> HabitRow? {
        guard dailySteps.count >= minHabitSamples, goal > 0 else { return nil }
        let avg = Double(dailySteps.reduce(0, +)) / Double(dailySteps.count)
        let v: Verdict = avg >= Double(goal) ? .better : (avg >= 0.75 * Double(goal) ? .typical : .worse)
        return HabitRow(habit: .steps, verdict: v, value: avg, reference: Double(goal))
    }

    /// The HRV age norm, max(20, 70 − 0.75·age) ms: an OpenCircuit estimate.
    public static func hrvNorm(age: Int) -> Double { max(20, 70 - 0.75 * Double(age)) }

    /// HRV: 7-day median nightly RMSSD vs the age norm. 10% or more above is better, within 10% typical.
    public static func hrvRow(nightlyRMSSD: [Double], age: Int) -> HabitRow? {
        let known = nightlyRMSSD.filter { $0 > 0 }
        guard known.count >= minHabitSamples, let m = median(known) else { return nil }
        let norm = hrvNorm(age: age)
        let v: Verdict = m >= 1.1 * norm ? .better : (m >= 0.9 * norm ? .typical : .worse)
        return HabitRow(habit: .hrv, verdict: v, value: m, reference: norm)
    }

    /// Activity: the PA index vs 3.75. Above is better, from half of it typical.
    public static func activityRow(pa: Double) -> HabitRow {
        let v: Verdict = pa > paRef ? .better : (pa >= paRef / 2 ? .typical : .worse)
        return HabitRow(habit: .activity, verdict: v, value: pa, reference: paRef)
    }

    /// The circular standard deviation of clock times (minutes since midnight), in minutes:
    /// sqrt(−2 ln R) on the 24-hour circle. nil for no times.
    public static func circularSDMinutes(_ minutes: [Int]) -> Double? {
        guard !minutes.isEmpty else { return nil }
        let k = 2 * Double.pi / 1440
        let c = minutes.reduce(0.0) { $0 + cos(Double($1) * k) } / Double(minutes.count)
        let s = minutes.reduce(0.0) { $0 + sin(Double($1) * k) } / Double(minutes.count)
        let r = min(max(sqrt(c * c + s * s), 1e-12), 1)
        return sqrt(-2 * log(r)) / k
    }
}
