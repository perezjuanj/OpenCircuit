// "Your week" (#427, decision 106): the last complete calendar week against the one before, the
// plan lines for the coming week, and the facts handed to Apple's on-device model to phrase them.
//
// Every number, comparison and suggestion is worked out here, in Swift. The model only rewords the
// facts (`readFacts`) and the plan lines (`planFacts`); `vetRead` and `vetPlan` check each reply
// with `SleepRecap.vet` plus the Today brief's coverage, colon, greeting, feeling and advice rules
// before the app shows it. Without the model, or when a reply fails, the app shows its own template
// built from the same `Summary`.
//
// Weeks (106a). Calendar weeks that start on the calendar's `firstWeekday`. The card covers the last
// COMPLETE week; a metric is compared only when both weeks have at least `minDays` days of it, and
// with no daily metric left there is no summary at all (the card's empty state, no model call).
//
// Directions (106b). A change reads "up" or "down" only when it is outside the person's own band: the
// robust z (`RobustBaseline`, median / MAD over both weeks' daily values) of the difference between
// the two weekly averages, with the per-metric floor the Today tiles use (HRV 3 ms, resting HR 2 bpm,
// steps 1,000; the Sleep recap's 10 minutes and 3 points for time asleep and score). |z| < 1 is
// "about the same". Weekly-only figures (bedtime spread, counts, workouts, load) have no daily band
// and use a fixed difference instead, stated with each.
//
// Pure Foundation, no FoundationModels: the model call lives in the app target.

import Foundation

public enum WeeklyRead {

    // MARK: - Weeks

    /// The two calendar weeks the card compares. Both are half-open, `[start, end)`.
    public struct Weeks: Equatable, Sendable {
        /// The last complete calendar week.
        public let this: DateInterval
        /// The calendar week before it.
        public let previous: DateInterval
    }

    /// The last complete week before `now` and the week before it, in `calendar` (its `firstWeekday`
    /// and time zone). Weeks are stepped in calendar weeks, not 7 × 24 hours, so a week holding a
    /// daylight-saving change still runs midnight to midnight.
    public static func weeks(now: Date, calendar: Calendar) -> Weeks? {
        guard let current = calendar.dateInterval(of: .weekOfYear, for: now),
              let thisStart = calendar.date(byAdding: .weekOfYear, value: -1, to: current.start),
              let previousStart = calendar.date(byAdding: .weekOfYear, value: -2, to: current.start)
        else { return nil }
        return Weeks(this: DateInterval(start: thisStart, end: current.start),
                     previous: DateInterval(start: previousStart, end: thisStart))
    }

    /// The start of each day in `week`.
    public static func days(in week: DateInterval, calendar: Calendar) -> [Date] {
        var out: [Date] = []
        var day = calendar.startOfDay(for: week.start)
        while day < week.end {
            out.append(day)
            guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
            day = next
        }
        return out
    }

    /// Today is the first day of the locale's week: the only day Today shows the card (106e).
    public static func isFirstWeekday(_ now: Date, calendar: Calendar) -> Bool {
        calendar.component(.weekday, from: now) == calendar.firstWeekday
    }

    // MARK: - Input

    /// One calendar day's stored values. nil = nothing stored for it (never a zero).
    public struct Day: Equatable, Sendable {
        /// Start of the day.
        public var date: Date
        /// The night that ENDS on this day: stored nights are keyed by their wake day (`SleepNightKey`),
        /// so "a week" holds the nights that ended Mon..Sun (or the locale's week). Its asleep minutes.
        public var asleepMin: Int?
        public var sleepScore: Int?
        /// That night's in-bed start (usually the evening before `date`) as minutes after local midnight (0 ..< 1440).
        public var bedtimeMinutes: Int?
        public var steps: Int?
        public var exerciseMin: Double?
        public var restingHR: Double?
        /// The night's average HRV (ms).
        public var hrv: Double?
        /// The night's overnight stress, 1...100.
        public var stress: Int?

        public init(date: Date, asleepMin: Int? = nil, sleepScore: Int? = nil, bedtimeMinutes: Int? = nil,
                    steps: Int? = nil, exerciseMin: Double? = nil, restingHR: Double? = nil,
                    hrv: Double? = nil, stress: Int? = nil) {
            self.date = date
            self.asleepMin = asleepMin
            self.sleepScore = sleepScore
            self.bedtimeMinutes = bedtimeMinutes
            self.steps = steps
            self.exerciseMin = exerciseMin
            self.restingHR = restingHR
            self.hrv = hrv
            self.stress = stress
        }
    }

    /// A recorded workout's window.
    public struct Workout: Equatable, Sendable {
        public var start: Date
        public var end: Date
        public init(start: Date, end: Date) { self.start = start; self.end = end }
    }

    public struct Input: Sendable {
        /// Any order; days outside both weeks are ignored.
        public var days: [Day]
        public var workouts: [Workout]
        public var loads: [TrainingLoad.DatedLoad]
        /// The step and sleep goals (weekday / weekend), as the Goals card uses them.
        public var goals: GoalHistory.Goals
        public var now: Date
        public var calendar: Calendar

        public init(days: [Day], workouts: [Workout] = [], loads: [TrainingLoad.DatedLoad] = [],
                    goals: GoalHistory.Goals = .init(), now: Date, calendar: Calendar) {
            self.days = days
            self.workouts = workouts
            self.loads = loads
            self.goals = goals
            self.now = now
            self.calendar = calendar
        }
    }

    // MARK: - Constants

    /// Days of a metric each week needs before it is compared (106a).
    public static let minDays = 4
    /// |z| below this reads "about the same" (106b).
    public static let sameZ = 1.0
    /// Per-metric floors under the band: the Today tiles' (HRV, resting HR, steps) and the Sleep
    /// recap's (time asleep, score). Exercise and stress have no tile, so these are our own.
    static let floorAsleepMin = Double(SleepRecap.sameBandMin)
    static let floorScore = Double(SleepRecap.sameBandScore)
    static let floorSteps = 1_000.0
    static let floorExerciseMin = 5.0
    static let floorRestingHR = 2.0
    static let floorHRV = 3.0
    static let floorStress = 5.0
    /// Bedtime spread: a difference of 15 minutes or less between the weeks is "about the same".
    static let sameSpreadMin = 15
    /// Workout load within ±10 % of the week before is "about the same" (`TrainingLoad.similarBand`).
    static let sameLoadBand = TrainingLoad.similarBand

    // MARK: - Summary

    public enum Metric: String, CaseIterable, Sendable {
        case timeAsleep, sleepScore, bedtimeSpread, nightsUnderNeed
        case steps, stepGoalDays, exercise
        case restingHR, hrv
        case stress
        case workouts, trainingLoad

        /// Metrics with a daily value, the ones that can decide whether there is a week to read.
        var isDaily: Bool { self != .workouts && self != .trainingLoad }
    }

    public enum Direction: String, Equatable, Sendable { case up, down, same }

    /// One metric, the last complete week against the one before.
    public struct Comparison: Equatable, Sendable {
        public let metric: Metric
        /// The week's figure: an average (time asleep, score, steps, exercise, resting HR, HRV,
        /// stress), minutes (bedtime spread), a count (nights under need, step-goal days, workouts) or
        /// a sum (training load).
        public let thisWeek: Double
        public let previousWeek: Double
        public let direction: Direction
        /// The band z; nil for the weekly-only figures.
        public let z: Double?
        /// For the counts: how many days (or nights) the count is out of, this week and the one before.
        public let outOfThisWeek: Int
        public let outOfPreviousWeek: Int
        /// Workouts only: total minutes, this week and the one before.
        public let minutesThisWeek: Int
        public let minutesPreviousWeek: Int

        init(metric: Metric, thisWeek: Double, previousWeek: Double, direction: Direction, z: Double? = nil,
             outOfThisWeek: Int = 0, outOfPreviousWeek: Int = 0, minutesThisWeek: Int = 0,
             minutesPreviousWeek: Int = 0) {
            self.metric = metric
            self.thisWeek = thisWeek
            self.previousWeek = previousWeek
            self.direction = direction
            self.z = z
            self.outOfThisWeek = outOfThisWeek
            self.outOfPreviousWeek = outOfPreviousWeek
            self.minutesThisWeek = minutesThisWeek
            self.minutesPreviousWeek = minutesPreviousWeek
        }
    }

    /// The fixed plan suggestions (106c), in priority order.
    public enum PlanRule: Equatable, Sendable {
        case easierDays
        /// Minutes earlier: the average shortfall, rounded to 5, within 15...60.
        case earlierBedtime(minutes: Int)
        case regularBedtime
        case moreWalks
        case steady

        /// The line the template shows (in English) and the model is given to rephrase.
        public var line: String {
            switch self {
            case .easierDays: return "An easier day or two may help you recover."
            case .earlierBedtime(let n): return "Try getting to bed about \(n) minutes earlier."
            case .regularBedtime: return "Going to bed within the same hour each night can help."
            case .moreWalks: return "A short walk on more days could get you to your step goal."
            case .steady: return "Keep doing what you did this week."
            }
        }

        /// Phrases a rephrase must keep (any one of each group).
        var required: [[String]] {
            switch self {
            case .easierDays: return [["easier", "easy", "lighter", "gentle"]]
            // "about 45 earlier" dropped the unit in the live run: the number must come with it.
            case .earlierBedtime(let n): return [["\(n) minutes", "\(n) min"], ["earlier", "sooner"]]
            case .regularBedtime: return [["same hour", "same time", "consistent", "regular"]]
            case .moreWalks: return [["walk"], ["step"]]
            // "Keep moving." kept the verb and lost the meaning: the week itself must be named.
            case .steady: return [["keep", "same", "continue", "stick", "carry on"],
                                  ["this week", "last week", "routine", "what you did", "what you've been doing", "same"]]
            }
        }
    }

    public struct Summary: Equatable, Sendable {
        public let weeks: Weeks
        /// Every metric both weeks had enough of, in `Metric` order.
        public let comparisons: [Comparison]
        /// The must-mention metric: the largest band change (|z| ≥ 1); without one, the first
        /// weekly-only figure that moved; nil when nothing did.
        public let biggestChange: Metric?
        /// Resting HR up AND HRV down, against the week before.
        public let watchPair: Bool
        /// 1...3 plan suggestions; `.steady` alone when no rule fires.
        public let plan: [PlanRule]

        public func comparison(_ m: Metric) -> Comparison? { comparisons.first { $0.metric == m } }

        /// The card's rows: the must-mention metrics first, then the usual order, at most 5.
        public var rows: [Comparison] {
            var order: [Metric] = []
            if watchPair { order += [.restingHR, .hrv] }
            if let biggestChange { order.append(biggestChange) }
            order += [.timeAsleep, .steps, .restingHR, .hrv, .workouts, .sleepScore, .exercise, .stress,
                      .bedtimeSpread, .stepGoalDays, .nightsUnderNeed, .trainingLoad]
            var seen = Set<Metric>(), out: [Comparison] = []
            for m in order where !seen.contains(m) {
                seen.insert(m)
                if let c = comparison(m) { out.append(c) }
                if out.count == maxRows { break }
            }
            return out
        }
    }

    public static let maxRows = 5
    public static let maxPlanLines = 3

    /// The summary for `input.now`, or nil when no daily metric has `minDays` in both weeks (106a).
    public static func summarize(_ input: Input) -> Summary? {
        let cal = input.calendar
        guard let weeks = weeks(now: input.now, calendar: cal) else { return nil }
        let thisDays = Set(days(in: weeks.this, calendar: cal))
        let previousDays = Set(days(in: weeks.previous, calendar: cal))
        var byDay: [Date: Day] = [:]
        for d in input.days { byDay[cal.startOfDay(for: d.date)] = d }
        let this = thisDays.sorted().compactMap { byDay[$0] }
        let previous = previousDays.sorted().compactMap { byDay[$0] }

        var out: [Comparison] = []
        func averaged(_ m: Metric, floor: Double, _ pick: (Day) -> Double?) {
            let a = this.compactMap(pick).filter { $0.isFinite && $0 > 0 }
            let b = previous.compactMap(pick).filter { $0.isFinite && $0 > 0 }
            guard a.count >= minDays, b.count >= minDays else { return }
            let (direction, z) = banded(this: a, previous: b, floor: floor)
            out.append(Comparison(metric: m, thisWeek: mean(a), previousWeek: mean(b), direction: direction, z: z))
        }
        // Exercise minutes: 0 is a real day (steps but no exercise), unlike the other averages.
        func averagedAllowingZero(_ m: Metric, floor: Double, _ pick: (Day) -> Double?) {
            let a = this.compactMap(pick).filter { $0.isFinite && $0 >= 0 }
            let b = previous.compactMap(pick).filter { $0.isFinite && $0 >= 0 }
            guard a.count >= minDays, b.count >= minDays else { return }
            let (direction, z) = banded(this: a, previous: b, floor: floor)
            out.append(Comparison(metric: m, thisWeek: mean(a), previousWeek: mean(b), direction: direction, z: z))
        }

        averaged(.timeAsleep, floor: floorAsleepMin) { $0.asleepMin.map(Double.init) }
        averaged(.sleepScore, floor: floorScore) { $0.sleepScore.map(Double.init) }

        // Bedtime spread: circular SD of the in-bed starts, nights with a time asleep only.
        let bedA = this.compactMap { ($0.asleepMin ?? 0) > 0 ? $0.bedtimeMinutes : nil }
        let bedB = previous.compactMap { ($0.asleepMin ?? 0) > 0 ? $0.bedtimeMinutes : nil }
        if bedA.count >= minDays, bedB.count >= minDays,
           let sa = circularSDMinutes(bedA), let sb = circularSDMinutes(bedB) {
            let d = sa - sb
            out.append(Comparison(metric: .bedtimeSpread, thisWeek: Double(sa), previousWeek: Double(sb),
                                  direction: abs(d) <= sameSpreadMin ? .same : (d > 0 ? .up : .down)))
        }

        // Nights under need: a night shorter than the sleep goal of the day it ends on, which is the
        // day it is keyed by (SleepNeed's goal rule, decision 92a, and the Goals card; 106g). The debt
        // carry is a forecast for tonight, not a past night's need.
        func underNeed(_ days: [Day]) -> (count: Int, of: Int, shortfalls: [Int]) {
            var count = 0, of = 0, shortfalls: [Int] = []
            for d in days {
                guard let asleep = d.asleepMin, asleep > 0 else { continue }
                of += 1
                let need = input.goals.sleepGoalMinutes(on: d.date, calendar: cal)
                if asleep < need { count += 1; shortfalls.append(need - asleep) }
            }
            return (count, of, shortfalls)
        }
        let needA = underNeed(this), needB = underNeed(previous)
        if needA.of >= minDays, needB.of >= minDays {
            out.append(Comparison(metric: .nightsUnderNeed, thisWeek: Double(needA.count),
                                  previousWeek: Double(needB.count), direction: counted(needA.count, needB.count),
                                  outOfThisWeek: needA.of, outOfPreviousWeek: needB.of))
        }

        averaged(.steps, floor: floorSteps) { $0.steps.map(Double.init) }

        func goalDays(_ days: [Day]) -> (met: Int, of: Int) {
            var met = 0, of = 0
            for d in days {
                guard let steps = d.steps, steps > 0 else { continue }
                of += 1
                if steps >= input.goals.stepGoal(on: d.date, calendar: cal) { met += 1 }
            }
            return (met, of)
        }
        let goalA = goalDays(this), goalB = goalDays(previous)
        if goalA.of >= minDays, goalB.of >= minDays {
            out.append(Comparison(metric: .stepGoalDays, thisWeek: Double(goalA.met), previousWeek: Double(goalB.met),
                                  direction: counted(goalA.met, goalB.met),
                                  outOfThisWeek: goalA.of, outOfPreviousWeek: goalB.of))
        }

        averagedAllowingZero(.exercise, floor: floorExerciseMin) { $0.exerciseMin }
        averaged(.restingHR, floor: floorRestingHR) { $0.restingHR }
        averaged(.hrv, floor: floorHRV) { $0.hrv }
        averaged(.stress, floor: floorStress) { $0.stress.map(Double.init) }

        // No daily metric in both weeks: nothing to compare, whatever the workouts say.
        guard out.contains(where: { $0.metric.isDaily }) else { return nil }

        // Workouts: by end time, half-open weeks, like the load.
        func inside(_ d: Date, _ w: DateInterval) -> Bool { d >= w.start && d < w.end }
        let wA = input.workouts.filter { inside($0.end, weeks.this) }
        let wB = input.workouts.filter { inside($0.end, weeks.previous) }
        if !wA.isEmpty || !wB.isEmpty {
            func minutes(_ ws: [Workout]) -> Int {
                Int((ws.reduce(0.0) { $0 + max(0, $1.end.timeIntervalSince($1.start)) } / 60).rounded())
            }
            out.append(Comparison(metric: .workouts, thisWeek: Double(wA.count), previousWeek: Double(wB.count),
                                  direction: counted(wA.count, wB.count),
                                  minutesThisWeek: minutes(wA), minutesPreviousWeek: minutes(wB)))
        }
        let load = TrainingLoad.calendarWeekLoad(input.loads, week: weeks.this, previousWeek: weeks.previous)
        if load.thisWeek > 0 || load.previousWeek > 0 {
            let direction: Direction
            if let r = load.ratio {
                direction = r - 1 > sameLoadBand ? .up : (r - 1 < -sameLoadBand ? .down : .same)
            } else {
                direction = .up
            }
            out.append(Comparison(metric: .trainingLoad, thisWeek: load.thisWeek, previousWeek: load.previousWeek,
                                  direction: direction))
        }

        out.sort { Metric.allCases.firstIndex(of: $0.metric)! < Metric.allCases.firstIndex(of: $1.metric)! }
        let rhr = out.first { $0.metric == .restingHR }, hrv = out.first { $0.metric == .hrv }
        let watch = rhr?.direction == .up && hrv?.direction == .down
        let candidates = out.filter { !(watch && ($0.metric == .restingHR || $0.metric == .hrv)) }
        // The largest band change; with none, the first weekly-only figure that moved (they have no
        // z), so a week whose only change is its bedtimes is never called "about the same".
        let biggest = candidates.filter { ($0.z.map(abs) ?? 0) >= sameZ }.max { abs($0.z!) < abs($1.z!) }?.metric
            ?? candidates.first { $0.z == nil && $0.direction != .same }?.metric

        let plan = planRules(PlanInput(
            loadThisWeek: load.thisWeek, loadPreviousWeek: load.previousWeek,
            hrvDirection: hrv?.direction,
            nightsUnderNeed: out.contains { $0.metric == .nightsUnderNeed } ? needA.count : nil,
            shortfallsMin: needA.shortfalls,
            bedtimeSpreadMin: out.first { $0.metric == .bedtimeSpread }.map { Int($0.thisWeek) },
            stepGoalDays: out.contains { $0.metric == .stepGoalDays } ? goalA.met : nil))

        return Summary(weeks: weeks, comparisons: out, biggestChange: biggest, watchPair: watch, plan: plan)
    }

    // MARK: - Plan rules (106c)

    /// What the rules read. nil = the metric isn't compared this week (fewer than `minDays` days in
    /// either week), so no rule can fire from it, and none fires from a single night.
    public struct PlanInput: Equatable, Sendable {
        public var loadThisWeek: Double
        public var loadPreviousWeek: Double
        public var hrvDirection: Direction?
        public var nightsUnderNeed: Int?
        /// Each under-need night's shortfall in minutes.
        public var shortfallsMin: [Int]
        public var bedtimeSpreadMin: Int?
        public var stepGoalDays: Int?

        public init(loadThisWeek: Double = 0, loadPreviousWeek: Double = 0, hrvDirection: Direction? = nil,
                    nightsUnderNeed: Int? = nil, shortfallsMin: [Int] = [], bedtimeSpreadMin: Int? = nil,
                    stepGoalDays: Int? = nil) {
            self.loadThisWeek = loadThisWeek
            self.loadPreviousWeek = loadPreviousWeek
            self.hrvDirection = hrvDirection
            self.nightsUnderNeed = nightsUnderNeed
            self.shortfallsMin = shortfallsMin
            self.bedtimeSpreadMin = bedtimeSpreadMin
            self.stepGoalDays = stepGoalDays
        }
    }

    public static let loadSpikeRatio = 1.5
    public static let minNightsUnderNeed = 3
    public static let maxBedtimeSpreadMin = 60
    public static let minStepGoalDays = 3
    public static let earlierRangeMin = 15...60

    /// The plan lines, in priority order, at most `maxPlanLines`; `.steady` only when none fires.
    public static func planRules(_ i: PlanInput) -> [PlanRule] {
        var out: [PlanRule] = []
        // (1) Load spike with HRV down. A week with no load before it has nothing to be 1.5 times.
        if i.loadPreviousWeek > 0, i.loadThisWeek > loadSpikeRatio * i.loadPreviousWeek, i.hrvDirection == .down {
            out.append(.easierDays)
        }
        // (2) Short sleep.
        if let n = i.nightsUnderNeed, n >= minNightsUnderNeed, !i.shortfallsMin.isEmpty {
            let avg = Double(i.shortfallsMin.reduce(0, +)) / Double(i.shortfallsMin.count)
            let five = Int((avg / 5).rounded()) * 5
            out.append(.earlierBedtime(minutes: min(max(five, earlierRangeMin.lowerBound), earlierRangeMin.upperBound)))
        }
        // (3) Irregular bedtimes.
        if let s = i.bedtimeSpreadMin, s > maxBedtimeSpreadMin { out.append(.regularBedtime) }
        // (4) Step goal.
        if let g = i.stepGoalDays, g < minStepGoalDays { out.append(.moreWalks) }
        return out.isEmpty ? [.steady] : Array(out.prefix(maxPlanLines))
    }

    // MARK: - Facts for the model

    /// The read's facts: must = the watch pair and the biggest change (or "about the same" when
    /// nothing moved); may = every other comparison. No clock times. No plan lines, so the read may
    /// carry no advice.
    public static func readFacts(_ s: Summary) -> SleepRecap.Facts {
        var must: [String] = [], may: [String] = [], required: [[String]] = []
        // The pair carries its own numbers, and the two metrics leave "May mention": in the live run,
        // with the pair here and the two averages again below, one reply said both went down.
        if s.watchPair, let rhr = s.comparison(.restingHR), let hrv = s.comparison(.hrv) {
            func r(_ v: Double) -> Int { Int(v.rounded()) }
            must.append("Resting heart rate went up to \(r(rhr.thisWeek)) bpm from \(r(rhr.previousWeek)), while overnight HRV "
                        + "went down to \(r(hrv.thisWeek)) ms from \(r(hrv.previousWeek)), compared with the week before.")
            required += [keyPhrases(.restingHR), keyPhrases(.hrv)]
        }
        if let m = s.biggestChange, let c = s.comparison(m) {
            must.append(line(c))
            required.append(keyPhrases(m))
        }
        if must.isEmpty {
            must.append("Every number compared was about the same as the week before.")
            required.append(["about the same", "similar", "steady", "unchanged", "much the same", "consistent"])
        }
        // Unchanged figures go in one line without their numbers. Listed one by one, ten "about the
        // same as the week before (81)" lines made long replies that spelled the numbers out (7 of 8
        // replies in one live week), which the vet rejects.
        var unchanged: [String] = []
        for c in s.comparisons where c.metric != s.biggestChange
            && !(s.watchPair && (c.metric == .restingHR || c.metric == .hrv)) {
            if c.direction == .same { unchanged.append(name(c.metric)) } else { may.append(line(c)) }
        }
        if !unchanged.isEmpty {
            let list = unchanged.count == 1 ? unchanged[0]
                : unchanged.dropLast().joined(separator: ", ") + " and " + unchanged.last!
            let sentence = list.prefix(1).uppercased() + list.dropFirst()
            may.append("\(sentence) \(unchanged.count == 1 ? "was" : "were") about the same as the week before.")
        }
        return SleepRecap.Facts(lines: must, optionalLines: may, required: required,
                                header: "Facts about the person's last week, compared with the week before:",
                                request: "Write the look back in two or three natural sentences.")
    }

    /// The plan's facts, one per rule line: each line is reworded in its own session. In the live
    /// run, asked for all lines at once, the model padded the plan with suggestions of its own (meal
    /// plans, "aim for 10,000 steps") in 35 of 48 replies; one line per session it has nothing to list.
    public static func planFacts(_ s: Summary) -> [SleepRecap.Facts] {
        s.plan.map { rule in
            SleepRecap.Facts(lines: [rule.line], required: rule.required, header: "Suggestion for next week:",
                             request: "Reword the suggestion as one short sentence.")
        }
    }

    public static let readInstructions = """
    You write a short look back at the person's last week for a health app, comparing it with the \
    week before.
    Cover every fact under "Must mention". You may add one or two facts from "May mention" if they fit.
    Write two or three flowing sentences in your own words, under 55 words, speaking to the person as \
    "you". Do not copy the facts as a list and do not use colons.
    Do not greet the person. Do not say how they feel or how their week went in general; say only what \
    their numbers show.
    Use only the facts you are given. Copy every number exactly as it is written in the facts. Never \
    calculate, round, estimate or invent a number, and do not write numbers as words.
    Give no advice and no suggestions.
    Do not give medical advice, do not diagnose, and do not name any health condition.
    """

    public static let planInstructions = """
    You reword one suggestion for the person's coming week in a health app.
    Write exactly one short, friendly sentence in your own words and nothing else: no list, no \
    second suggestion.
    Keep the meaning of the suggestion. Do not add suggestions, reasons, times or details.
    Copy every number exactly as it is written, with its unit, for example "20 minutes". Never \
    calculate, round, estimate or invent a number, and do not write numbers as words.
    Do not use colons. Do not greet the person and do not say how they feel.
    Do not give medical, diet or supplement advice, do not diagnose, and do not name any health condition.
    """

    /// One comparison as a fact line. Durations in the Sleep card's style, no clock times.
    static func line(_ c: Comparison) -> String {
        let d = SleepRecap.duration
        func avg(_ label: String, _ this: String, _ prev: String, unit: String = "") -> String {
            switch c.direction {
            case .up: return "\(label) \(this)\(unit), up from \(prev) the week before."
            case .down: return "\(label) \(this)\(unit), down from \(prev) the week before."
            case .same: return "\(label) \(this)\(unit), about the same as the week before (\(prev))."
            }
        }
        let this = Int(c.thisWeek.rounded()), prev = Int(c.previousWeek.rounded())
        switch c.metric {
        case .timeAsleep:
            let diff = abs(this - prev)
            switch c.direction {
            case .up: return "Time asleep averaged \(d(this)) a night, \(d(diff)) more than the week before (\(d(prev)))."
            case .down: return "Time asleep averaged \(d(this)) a night, \(d(diff)) less than the week before (\(d(prev)))."
            case .same: return "Time asleep averaged \(d(this)) a night, about the same as the week before (\(d(prev)))."
            }
        case .sleepScore:
            return avg("Sleep score averaged", "\(this)", "\(prev)")
        case .bedtimeSpread:
            switch c.direction {
            case .up: return "Bedtime varied by about \(d(this)) from night to night, more than the week before (\(d(prev)))."
            case .down: return "Bedtime varied by about \(d(this)) from night to night, less than the week before (\(d(prev)))."
            case .same: return "Bedtime varied by about \(d(this)) from night to night, about the same as the week before (\(d(prev)))."
            }
        case .nightsUnderNeed:
            return "\(this) of \(c.outOfThisWeek) nights were shorter than the sleep goal, against \(prev) of \(c.outOfPreviousWeek) the week before."
        case .steps:
            return avg("Steps averaged", stepsText(c.thisWeek), stepsText(c.previousWeek), unit: " a day")
        case .stepGoalDays:
            return "The step goal was met on \(this) of \(c.outOfThisWeek) days, against \(prev) of \(c.outOfPreviousWeek) the week before."
        case .exercise:
            return avg("Exercise averaged", "\(this)", "\(prev)", unit: " minutes a day")
        case .restingHR:
            return avg("Resting heart rate averaged", "\(this)", "\(prev)", unit: " bpm")
        case .hrv:
            return avg("Overnight HRV averaged", "\(this)", "\(prev)", unit: " ms")
        case .stress:
            return avg("Overnight stress averaged", "\(this)", "\(prev)", unit: " out of 100")
        case .workouts:
            func n(_ k: Int) -> String { k == 1 ? "1 workout" : "\(k) workouts" }
            let thisPart = this == 0 ? "No workouts were recorded" : "\(n(this)) for \(d(c.minutesThisWeek)) in total"
            let prevPart = prev == 0 ? "none the week before" : "\(n(prev)) for \(d(c.minutesPreviousWeek)) the week before"
            return "\(thisPart), against \(prevPart)."
        case .trainingLoad:
            switch c.direction {
            case .up: return "Workout training load was higher than the week before."
            case .down: return "Workout training load was lower than the week before."
            case .same: return "Workout training load was about the same as the week before."
            }
        }
    }

    /// Steps rounded to the hundred, grouped "8,200": a daily average to the step is false precision.
    static func stepsText(_ v: Double) -> String {
        let h = Int((v / 100).rounded()) * 100
        return h >= 1_000 ? "\(h / 1_000),\(String(format: "%03d", h % 1_000))" : "\(h)"
    }

    /// The metric's name inside a fact sentence.
    static func name(_ m: Metric) -> String {
        switch m {
        case .timeAsleep: return "time asleep"
        case .sleepScore: return "sleep score"
        case .bedtimeSpread: return "how much bedtime varied"
        case .nightsUnderNeed: return "nights under the sleep goal"
        case .steps: return "steps"
        case .stepGoalDays: return "days the step goal was met"
        case .exercise: return "exercise"
        case .restingHR: return "resting heart rate"
        case .hrv: return "overnight HRV"
        case .stress: return "overnight stress"
        case .workouts: return "workouts"
        case .trainingLoad: return "workout training load"
        }
    }

    /// Phrases that show a reply covered `m` (lowercase, any one).
    static func keyPhrases(_ m: Metric) -> [String] {
        switch m {
        case .timeAsleep: return ["asleep", "slept", "time sleeping", "of sleep", "sleep time", "sleep each night"]
        case .sleepScore: return ["score"]
        case .bedtimeSpread: return ["bedtime", "bed time", "to bed"]
        case .nightsUnderNeed: return ["goal", "short"]
        case .steps, .stepGoalDays: return ["step"]
        case .exercise: return ["exercise"]
        case .restingHR: return ["resting heart rate", "resting hr"]
        case .hrv: return ["hrv", "heart rate variability"]
        case .stress: return ["stress"]
        case .workouts: return ["workout"]
        case .trainingLoad: return ["load"]
        }
    }

    // MARK: - Vetting

    /// Longest read shown, in characters (106d).
    public static let readMaxLength = 320
    public static let maxReadSentences = 3
    /// Longest plan line shown, in characters.
    public static let planLineMaxLength = 110

    /// Advice wording: the Today brief's stems plus the plan's own verbs. Allowed only in a reply
    /// whose facts carry a plan rule line, so never in the read.
    public static let adviceStems: [String] = TodaySynthesis.adviceStems + [
        "try", "aim", "suggest", "going to bed", "get to bed", "getting to bed", "walk more", "a short walk",
        "keep doing", "keep up",
    ]

    /// Advice the review found passing in a READ (106g): checked, like `adviceStems`, only when no rule
    /// line is in the facts. On top of the shared lists, never instead of them.
    public static let readAdviceStems: [String] = [
        "go to bed", "bed earlier", "would help", "could help", "a good idea", "you could", "you should",
    ]

    /// Praise or a judgement of the week, which no number shows (106g). Prefix stems, plus whole
    /// words for the ones that start ordinary words ("greater", "roughly", "toughen").
    public static let praiseStems: [String] = ["well done", "awesome", "impressive", "congrat"]
    public static let praiseWords: Set<String> = ["great", "tough", "rough"]

    /// Diet, supplement and healing wording, on top of `SleepRecap.bannedStems` (106c: no medical or
    /// diet advice). "healing" came from the live run ("a gentler day or two might support your
    /// healing"); the stem is the whole word, as "heal" would catch "health".
    public static let dietStems: [String] = ["diet", "caffein", "alcohol", "nutrition", "fasting", "healing"]

    /// The read, trimmed, if it may be shown.
    public static func vetRead(_ reply: String, facts: SleepRecap.Facts,
                               locale: Locale = .current) -> Result<String, SleepRecap.Rejection> {
        let vetted = vetCommon(reply, facts: facts, maxLength: readMaxLength, locale: locale, isRead: true)
        guard case .success(let text) = vetted else { return vetted }
        if sentenceCount(text) > maxReadSentences { return .failure(.tooLong) }
        return .success(text)
    }

    /// One reworded plan line, if it may be shown: a single line (a second line is an added
    /// suggestion), one sentence, the rule's key phrases kept.
    public static func vetPlan(_ reply: String, facts: SleepRecap.Facts,
                               locale: Locale = .current) -> Result<String, SleepRecap.Rejection> {
        let lines = planLines(reply)
        guard let line = lines.first else { return .failure(.empty) }
        guard lines.count == 1, sentenceCount(line) == 1 else { return .failure(.tooLong) }
        return vetCommon(line, facts: facts, maxLength: planLineMaxLength, locale: locale, isRead: false)
    }

    /// The reply's lines without list markers ("- ", "• ", "1. ").
    public static func planLines(_ reply: String) -> [String] {
        reply.split(whereSeparator: \.isNewline).map { raw -> String in
            var l = Substring(raw.trimmingCharacters(in: .whitespaces))
            if let f = l.first, "-•*–".contains(f) { l = l.dropFirst() }
            if let dot = l.firstIndex(of: "."), dot <= l.index(l.startIndex, offsetBy: min(2, l.count)),
               l[l.startIndex..<dot].allSatisfy(\.isNumber), !l[l.startIndex..<dot].isEmpty {
                l = l[l.index(after: dot)...]
            }
            return l.trimmingCharacters(in: .whitespaces)
        }.filter { !$0.isEmpty }
    }

    /// `SleepRecap.vet` + `vetBrief`'s colon, greeting, feeling, coverage and advice rules.
    static func vetCommon(_ reply: String, facts: SleepRecap.Facts, maxLength: Int, locale: Locale = .current,
                          isRead: Bool = false) -> Result<String, SleepRecap.Rejection> {
        let text = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count <= maxLength else { return text.isEmpty ? .failure(.empty) : .failure(.tooLong) }
        let factsLower = (facts.lines + facts.optionalLines).joined(separator: " ").lowercased()
        // Grouped thousands are one number (106g): "9,100" split into 9 and 100 let a reply swap
        // 9,000 and 4,100 or round 12,300 to 12,000 and still find every token in the facts. Both the
        // facts and the reply are joined before the number check, so only the whole number counts.
        let separators = groupingSeparators(locale)
        let joinedFacts = SleepRecap.Facts(lines: facts.lines.map { joiningDigitGroups($0, separators) },
                                           optionalLines: facts.optionalLines.map { joiningDigitGroups($0, separators) },
                                           required: facts.required, header: facts.header, request: facts.request)
        // A number word the facts spell out themselves (the plan's "a day or two") is the fact's own
        // word, not an invented count: it is blanked for `SleepRecap.vet`'s number check only.
        let spelled = Set(factsLower.split(whereSeparator: { !$0.isLetter }).map(String.init))
            .intersection(SleepRecap.numberWords.keys)
        let checked = joiningDigitGroups(spelled.isEmpty ? text : text.split(separator: " ", omittingEmptySubsequences: false)
            .map { w in spelled.contains(w.lowercased().filter(\.isLetter)) ? "x" : String(w) }
            .joined(separator: " "), separators)
        if case .failure(let why) = SleepRecap.vet(checked, facts: joinedFacts, maxLength: maxLength) {
            return .failure(why)
        }
        let lower = text.lowercased()
        for stem in dietStems where SleepRecap.wordStarts(stem, in: lower) { return .failure(.medicalWording(stem)) }
        if text.contains(":") { return .failure(.listLike) }
        if greetingOpener(lower) { return .failure(.greeting) }
        // A feeling word the facts themselves use ("stress", the plan's "recover") is the fact, not a claim.
        for stem in TodaySynthesis.feelingStems
        where SleepRecap.wordStarts(stem, in: lower) && !SleepRecap.wordStarts(stem, in: factsLower) {
            return .failure(.claimsFeeling(stem))
        }
        for group in facts.required where !group.contains(where: { lower.contains($0) }) {
            return .failure(.missing(group.first ?? ""))
        }
        if !facts.lines.contains(where: isPlanLine) {
            for stem in adviceStems + readAdviceStems where SleepRecap.wordStarts(stem, in: lower) {
                return .failure(.unrequestedAdvice(stem))
            }
        }
        if isRead {
            for stem in praiseStems where SleepRecap.wordStarts(stem, in: lower) { return .failure(.claimsFeeling(stem)) }
            let words = Set(lower.split(whereSeparator: { !$0.isLetter }).map(String.init))
            if let w = praiseWords.sorted().first(where: words.contains) { return .failure(.claimsFeeling(w)) }
        }
        return .success(text)
    }

    /// The facts' own separator (","; they are en_US_POSIX machine text), the locale's, and the two
    /// no-break spaces some locales group with.
    static func groupingSeparators(_ locale: Locale) -> Set<Character> {
        var out: Set<Character> = [",", "\u{00A0}", "\u{202F}"]
        if let g = locale.groupingSeparator, g.count == 1, let c = g.first { out.insert(c) }
        return out
    }

    /// Drops a grouping separator that sits between a digit and exactly three digits not followed by
    /// another digit, so "9,100" (en) and "9.100" (de, es) read as 9100. "7.5" and "80, 100" are untouched.
    static func joiningDigitGroups(_ s: String, _ separators: Set<Character>) -> String {
        let c = Array(s)
        var out = ""
        for i in c.indices {
            if separators.contains(c[i]), i > 0, c[i - 1].isASCII, c[i - 1].isNumber, i + 3 < c.count {
                let next = c[(i + 1)...(i + 3)]
                let three = next.allSatisfy { $0.isASCII && $0.isNumber }
                let after = i + 4 < c.count ? c[i + 4] : nil
                if three, !(after.map { $0.isASCII && $0.isNumber } ?? false) { continue }
            }
            out.append(c[i])
        }
        return out
    }

    static func greetingOpener(_ lower: String) -> Bool {
        TodaySynthesis.greetingStems.contains { lower.hasPrefix($0) }
    }

    /// A plan rule's line (any N for the bedtime one). Its presence in the facts is what allows advice.
    static func isPlanLine(_ s: String) -> Bool {
        let fixed: [PlanRule] = [.easierDays, .regularBedtime, .moreWalks, .steady]
        if fixed.contains(where: { $0.line == s }) { return true }
        return s.hasPrefix("Try getting to bed about ") && s.hasSuffix(" minutes earlier.")
    }

    /// Sentences: runs ended by ".", "!" or "?" followed by a space or the end ("7.5" is one).
    static func sentenceCount(_ text: String) -> Int {
        let chars = Array(text)
        var n = 0
        for (i, ch) in chars.enumerated() where ".!?".contains(ch) {
            if i + 1 == chars.count || chars[i + 1].isWhitespace { n += 1 }
        }
        if let last = chars.last(where: { !$0.isWhitespace }), !".!?".contains(last) { n += 1 }
        return n
    }

    // MARK: - Math

    static func mean(_ xs: [Double]) -> Double { xs.isEmpty ? 0 : xs.reduce(0, +) / Double(xs.count) }

    /// The direction of this week's average against last week's, in the person's own band: the
    /// robust z of the difference (MAD scale over both weeks' days, floored at `floor`). Fewer than
    /// `RobustBaseline.minBaselineDays` days in all: no band, the raw difference against `floor`.
    static func banded(this a: [Double], previous b: [Double], floor: Double) -> (Direction, Double?) {
        let diff = mean(a) - mean(b)
        guard let stats = RobustBaseline.stats(b + a, maxDays: 2 * 7) else {
            return (abs(diff) < floor ? .same : (diff > 0 ? .up : .down), nil)
        }
        let z = RobustBaseline.z(today: mean(a), stats: .init(median: mean(b), mad: stats.mad, n: stats.n),
                                 noiseFloor: floor)
        return (abs(z) < sameZ ? .same : (z > 0 ? .up : .down), z)
    }

    static func counted(_ a: Int, _ b: Int) -> Direction { a == b ? .same : (a > b ? .up : .down) }

    /// Circular standard deviation of clock times (minutes after midnight), in whole minutes:
    /// sqrt(-2 ln R) of the mean resultant length R, so 23:50 and 00:10 are 20 minutes apart, not 23 hours.
    public static func circularSDMinutes(_ minutes: [Int]) -> Int? {
        guard !minutes.isEmpty else { return nil }
        let day = 1_440.0
        var c = 0.0, s = 0.0
        for m in minutes {
            let a = 2 * Double.pi * Double(m) / day
            c += cos(a); s += sin(a)
        }
        let r = min(1, (c * c + s * s).squareRoot() / Double(minutes.count))
        guard r > 0 else { return Int(day / 2) }
        let sd = (-2 * log(r)).squareRoot() * day / (2 * Double.pi)
        return Int(sd.rounded())
    }
}
