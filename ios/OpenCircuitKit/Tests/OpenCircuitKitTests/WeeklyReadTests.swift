import XCTest
@testable import OpenCircuitKit

// "Your week" (#427, decision 106): week windows, the metric gate, directions, plan rules and the vet.
// SYNTHETIC values only; every date is in the past.

final class WeeklyReadTests: XCTestCase {

    // MARK: Calendars

    private func calendar(firstWeekday: Int, zone: String = "Europe/Berlin") -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: zone)!
        c.firstWeekday = firstWeekday
        return c
    }
    private let monday = 2, sunday = 1

    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12, _ min: Int = 0, _ cal: Calendar) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    // MARK: Week windows

    func testMondayLocaleWeeksRunMondayToMonday() throws {
        let cal = calendar(firstWeekday: monday)
        // Wednesday 2025-06-11.
        let w = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 6, 11, 12, 0, cal), calendar: cal))
        XCTAssertEqual(w.this.start, date(2025, 6, 2, 0, 0, cal))
        XCTAssertEqual(w.this.end, date(2025, 6, 9, 0, 0, cal))
        XCTAssertEqual(w.previous.start, date(2025, 5, 26, 0, 0, cal))
        XCTAssertEqual(w.previous.end, w.this.start)
    }

    func testSundayLocaleWeeksRunSundayToSunday() throws {
        let cal = calendar(firstWeekday: sunday, zone: "America/New_York")
        let w = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 6, 11, 12, 0, cal), calendar: cal))
        XCTAssertEqual(w.this.start, date(2025, 6, 1, 0, 0, cal))
        XCTAssertEqual(w.this.end, date(2025, 6, 8, 0, 0, cal))
        XCTAssertEqual(w.previous.start, date(2025, 5, 25, 0, 0, cal))
    }

    func testAWeekSpanningADaylightSavingChangeHasSevenDays() throws {
        let cal = calendar(firstWeekday: monday)
        // Europe/Berlin springs forward on 2025-03-30 (a Sunday): the week Mon 24 – Sun 30 is 167 hours.
        let w = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 4, 2, 12, 0, cal), calendar: cal))
        XCTAssertEqual(w.this.start, date(2025, 3, 24, 0, 0, cal))
        XCTAssertEqual(w.this.end, date(2025, 3, 31, 0, 0, cal))
        XCTAssertEqual(w.this.duration, 167 * 3600)
        let days = WeeklyRead.days(in: w.this, calendar: cal)
        XCTAssertEqual(days.count, 7)
        XCTAssertEqual(days.last, date(2025, 3, 30, 0, 0, cal))
        // And the autumn change (2025-10-26), 169 hours.
        let fall = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 10, 29, 12, 0, cal), calendar: cal))
        XCTAssertEqual(fall.this.duration, 169 * 3600)
        XCTAssertEqual(WeeklyRead.days(in: fall.this, calendar: cal).count, 7)
    }

    func testTheLastCompleteWeekOnTheFirstWeekdayJustAfterMidnightIsTheWeekThatJustEnded() throws {
        let cal = calendar(firstWeekday: monday)
        let w = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 6, 9, 0, 1, cal), calendar: cal))
        XCTAssertEqual(w.this.start, date(2025, 6, 2, 0, 0, cal))
        XCTAssertEqual(w.this.end, date(2025, 6, 9, 0, 0, cal))
    }

    func testTheLastCompleteWeekOnTheLastWeekdayJustBeforeMidnightIsTheWeekBefore() throws {
        let cal = calendar(firstWeekday: monday)
        // Sunday 2025-06-15 23:59: the week of June 9 is not complete yet.
        let w = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 6, 15, 23, 59, cal), calendar: cal))
        XCTAssertEqual(w.this.start, date(2025, 6, 2, 0, 0, cal))
        XCTAssertEqual(w.this.end, date(2025, 6, 9, 0, 0, cal))
    }

    func testFirstWeekdayFollowsTheLocale() {
        let mon = calendar(firstWeekday: monday), sun = calendar(firstWeekday: sunday)
        let aMonday = date(2025, 6, 9, 8, 0, mon), aSunday = date(2025, 6, 8, 8, 0, mon)
        XCTAssertTrue(WeeklyRead.isFirstWeekday(aMonday, calendar: mon))
        XCTAssertFalse(WeeklyRead.isFirstWeekday(aSunday, calendar: mon))
        XCTAssertTrue(WeeklyRead.isFirstWeekday(aSunday, calendar: sun))
        XCTAssertFalse(WeeklyRead.isFirstWeekday(aMonday, calendar: sun))
    }

    // MARK: Builders

    private var cal: Calendar { calendar(firstWeekday: monday) }
    /// A Wednesday: this week = Mon 2 – Sun 8 June 2025, previous = Mon 26 May – Sun 1 June.
    private var now: Date { date(2025, 6, 11, 12, 0, cal) }
    private func thisDay(_ i: Int) -> Date { cal.date(byAdding: .day, value: i, to: date(2025, 6, 2, 0, 0, cal))! }
    private func prevDay(_ i: Int) -> Date { cal.date(byAdding: .day, value: i, to: date(2025, 5, 26, 0, 0, cal))! }

    private func week(_ start: (Int) -> Date, count: Int = 7, _ make: (Int, Date) -> WeeklyRead.Day) -> [WeeklyRead.Day] {
        (0..<count).map { make($0, start($0)) }
    }

    /// Two full, identical weeks: 7 h 30 m asleep, score 80, bedtime 23:00, 9,000 steps, 30 min
    /// exercise, RHR 56, HRV 50, stress 30.
    private func steadyDays(this: (inout WeeklyRead.Day, Int) -> Void = { _, _ in },
                            prev: (inout WeeklyRead.Day, Int) -> Void = { _, _ in }) -> [WeeklyRead.Day] {
        func base(_ d: Date, _ i: Int) -> WeeklyRead.Day {
            WeeklyRead.Day(date: d, asleepMin: 450 + (i % 2 == 0 ? 5 : -5), sleepScore: 80 + (i % 2),
                           bedtimeMinutes: 23 * 60 + (i % 3) * 5, steps: 9_000 + (i % 2) * 200,
                           exerciseMin: 30, restingHR: 56 + Double(i % 2), hrv: 50 + Double(i % 3),
                           stress: 30 + i % 2)
        }
        let a = week(thisDay) { i, d in var x = base(d, i); this(&x, i); return x }
        let b = week(prevDay) { i, d in var x = base(d, i); prev(&x, i); return x }
        return a + b
    }

    private func summary(_ days: [WeeklyRead.Day], workouts: [WeeklyRead.Workout] = [],
                         loads: [TrainingLoad.DatedLoad] = [], goals: GoalHistory.Goals = .init(workdaySteps: 8_000, weekendSteps: 8_000, workdaySleepMin: 420, weekendSleepMin: 420)) throws -> WeeklyRead.Summary {
        try XCTUnwrap(WeeklyRead.summarize(.init(days: days, workouts: workouts, loads: loads, goals: goals,
                                                 now: now, calendar: cal)))
    }

    // MARK: The metric gate (106a)

    func testAMetricWithFewerThanFourDaysInEitherWeekIsOmitted() throws {
        // HRV on 3 days this week, steps on 3 days last week.
        let days = steadyDays(this: { d, i in if i >= 3 { d.hrv = nil } },
                              prev: { d, i in if i >= 3 { d.steps = nil } })
        let s = try summary(days)
        XCTAssertNil(s.comparison(.hrv))
        XCTAssertNil(s.comparison(.steps))
        XCTAssertNil(s.comparison(.stepGoalDays))
        XCTAssertNotNil(s.comparison(.timeAsleep))
        XCTAssertNotNil(s.comparison(.restingHR))
        // Four days each is enough.
        let four = try summary(steadyDays(this: { d, i in if i >= 4 { d.hrv = nil } }))
        XCTAssertNotNil(four.comparison(.hrv))
    }

    func testEveryMetricOmittedGivesNoSummaryAndNoFacts() {
        // Three days of everything in each week.
        let thin = steadyDays().filter {
            let i = cal.component(.weekday, from: $0.date)
            return [2, 3, 4].contains(i)   // Mon, Tue, Wed of both weeks
        }
        XCTAssertNil(WeeklyRead.summarize(.init(days: thin, workouts: [.init(start: thisDay(1), end: thisDay(1).addingTimeInterval(3600))],
                                                now: now, calendar: cal)),
                     "workouts alone are not a week to read")
        XCTAssertNil(WeeklyRead.summarize(.init(days: [], now: now, calendar: cal)))
    }

    func testDaysOutsideTheTwoWeeksAreIgnored() throws {
        // The current, incomplete week has a terrible night; it must not count.
        var days = steadyDays()
        days.append(.init(date: cal.date(byAdding: .day, value: 7, to: thisDay(0))!, asleepMin: 60))
        let s = try summary(days)
        XCTAssertEqual(s.comparison(.timeAsleep)?.direction, .same)
    }

    // MARK: Directions (106b)

    func testTheBandDecidesTheDirectionNotTheRawDelta() throws {
        // Resting HR 1 bpm higher: a wobble inside the 2 bpm floor reads about the same.
        let wobble = try summary(steadyDays(this: { d, _ in d.restingHR = (d.restingHR ?? 0) + 1 }))
        XCTAssertEqual(wobble.comparison(.restingHR)?.direction, .same)
        // 5 bpm higher: up.
        let up = try summary(steadyDays(this: { d, _ in d.restingHR = (d.restingHR ?? 0) + 5 }))
        XCTAssertEqual(up.comparison(.restingHR)?.direction, .up)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(up.comparison(.restingHR)?.z), 1)
    }

    func testANoisyPersonNeedsABiggerMove() throws {
        // HRV swinging ±20 ms day to day: a 6 ms higher week is inside their band.
        let noisy = steadyDays(this: { d, i in d.hrv = (i % 2 == 0 ? 30 : 70) + 6 },
                               prev: { d, i in d.hrv = i % 2 == 0 ? 30 : 70 })
        XCTAssertEqual(try summary(noisy).comparison(.hrv)?.direction, .same)
    }

    func testWatchPairAndBiggestChangeAreMustMention() throws {
        let s = try summary(steadyDays(this: { d, _ in
            d.restingHR = (d.restingHR ?? 0) + 5
            d.hrv = (d.hrv ?? 0) - 10
            d.steps = 4_000
        }))
        XCTAssertTrue(s.watchPair)
        XCTAssertEqual(s.biggestChange, .steps)
        let f = WeeklyRead.readFacts(s)
        XCTAssertEqual(f.lines.first, "Resting heart rate went up to 61 bpm from 56, while overnight HRV went down to 41 ms from 51, compared with the week before.")
        XCTAssertFalse(f.optionalLines.contains { $0.hasPrefix("Resting heart rate averaged") || $0.hasPrefix("Overnight HRV averaged") },
                       "the pair's metrics are not repeated under May mention")
        XCTAssertTrue(f.lines.contains { $0.hasPrefix("Steps averaged 4,000 a day, down from 9,100") }, "\(f.lines)")
        XCTAssertTrue(f.required.contains(["resting heart rate", "resting hr"]))
        XCTAssertTrue(f.required.contains(["hrv", "heart rate variability"]))
        XCTAssertTrue(f.required.contains(["step"]))
        XCTAssertTrue(f.prompt.contains("Must mention:"))
        XCTAssertTrue(f.prompt.contains("May mention:"))
        XCTAssertEqual(Array(s.rows.prefix(3).map(\.metric)), [.restingHR, .hrv, .steps])
        XCTAssertLessThanOrEqual(s.rows.count, 5)
    }

    func testNothingMovedSaysSo() throws {
        let s = try summary(steadyDays())
        XCTAssertNil(s.biggestChange)
        XCTAssertFalse(s.watchPair)
        let f = WeeklyRead.readFacts(s)
        XCTAssertEqual(f.lines, ["Every number compared was about the same as the week before."])
    }

    func testFactsHoldNoClockTimes() throws {
        let s = try summary(steadyDays(this: { d, i in d.bedtimeMinutes = [22 * 60, 0, 1 * 60 + 30, 23 * 60][i % 4] }))
        let f = WeeklyRead.readFacts(s)
        let text = f.prompt
        XCTAssertNil(text.range(of: #"\d{1,2}:\d{2}"#, options: .regularExpression), text)
        XCTAssertFalse(text.contains(" AM") || text.contains(" PM"))
    }

    func testCircularSpreadWrapsAroundMidnight() {
        XCTAssertEqual(WeeklyRead.circularSDMinutes([23 * 60 + 50, 10, 23 * 60 + 50, 10]), 10)
        XCTAssertEqual(WeeklyRead.circularSDMinutes([600, 600, 600]), 0)
    }

    // MARK: Plan rules (106c)

    private typealias P = WeeklyRead.PlanInput

    func testLoadSpikeFiresAboveOneAndAHalfTimesOnlyWithHRVDown() {
        XCTAssertEqual(WeeklyRead.planRules(P(loadThisWeek: 150, loadPreviousWeek: 100, hrvDirection: .down)), [.steady],
                       "exactly 1.5 times does not fire")
        XCTAssertEqual(WeeklyRead.planRules(P(loadThisWeek: 151, loadPreviousWeek: 100, hrvDirection: .down)), [.easierDays])
        XCTAssertEqual(WeeklyRead.planRules(P(loadThisWeek: 300, loadPreviousWeek: 100, hrvDirection: .same)), [.steady])
        XCTAssertEqual(WeeklyRead.planRules(P(loadThisWeek: 300, loadPreviousWeek: 0, hrvDirection: .down)), [.steady],
                       "no load the week before: nothing to be a multiple of")
    }

    func testShortSleepFiresFromThreeNights() {
        XCTAssertEqual(WeeklyRead.planRules(P(nightsUnderNeed: 2, shortfallsMin: [40, 40])), [.steady])
        XCTAssertEqual(WeeklyRead.planRules(P(nightsUnderNeed: 3, shortfallsMin: [40, 40, 40])),
                       [.earlierBedtime(minutes: 40)])
    }

    func testEarlierMinutesAreRoundedToFiveWithinFifteenToSixty() {
        XCTAssertEqual(WeeklyRead.planRules(P(nightsUnderNeed: 3, shortfallsMin: [31, 33, 34])), [.earlierBedtime(minutes: 35)])
        XCTAssertEqual(WeeklyRead.planRules(P(nightsUnderNeed: 3, shortfallsMin: [5, 5, 5])), [.earlierBedtime(minutes: 15)])
        XCTAssertEqual(WeeklyRead.planRules(P(nightsUnderNeed: 4, shortfallsMin: [120, 90, 100, 150])), [.earlierBedtime(minutes: 60)])
    }

    func testBedtimeSpreadFiresAboveSixtyMinutes() {
        XCTAssertEqual(WeeklyRead.planRules(P(bedtimeSpreadMin: 60)), [.steady])
        XCTAssertEqual(WeeklyRead.planRules(P(bedtimeSpreadMin: 61)), [.regularBedtime])
    }

    func testStepGoalFiresBelowThreeDays() {
        XCTAssertEqual(WeeklyRead.planRules(P(stepGoalDays: 3)), [.steady])
        XCTAssertEqual(WeeklyRead.planRules(P(stepGoalDays: 2)), [.moreWalks])
    }

    func testRulesKeepPriorityOrderAndCapAtThree() {
        let all = P(loadThisWeek: 200, loadPreviousWeek: 100, hrvDirection: .down, nightsUnderNeed: 4,
                    shortfallsMin: [30, 30, 30, 30], bedtimeSpreadMin: 90, stepGoalDays: 1)
        XCTAssertEqual(WeeklyRead.planRules(all), [.easierDays, .earlierBedtime(minutes: 30), .regularBedtime])
        var noLoad = all
        noLoad.loadThisWeek = 100
        XCTAssertEqual(WeeklyRead.planRules(noLoad), [.earlierBedtime(minutes: 30), .regularBedtime, .moreWalks])
    }

    func testTheSteadyLineOnlyWhenNoRuleFires() {
        XCTAssertEqual(WeeklyRead.planRules(P()), [.steady])
        XCTAssertFalse(WeeklyRead.planRules(P(stepGoalDays: 0)).contains(.steady))
    }

    func testNoRuleFiresFromASingleNight() throws {
        // One very short, very late night this week; the other nights unrecorded.
        let days = steadyDays(this: { d, i in
            if i == 0 { d.asleepMin = 200; d.bedtimeMinutes = 4 * 60 } else { d.asleepMin = nil; d.bedtimeMinutes = nil }
        })
        let s = try summary(days)
        XCTAssertNil(s.comparison(.nightsUnderNeed))
        XCTAssertNil(s.comparison(.bedtimeSpread))
        XCTAssertEqual(s.plan, [.steady])
    }

    func testRulesFireFromTheSummary() throws {
        // Every night 6 h (goal 7 h) with bedtimes swinging ±2 h; steps under the goal every day.
        let days = steadyDays(this: { d, i in
            d.asleepMin = 360
            d.bedtimeMinutes = [21 * 60, 23 * 60, 1 * 60, 22 * 60, 0, 2 * 60, 23 * 60][i]
            d.steps = 5_000
        })
        let s = try summary(days)
        XCTAssertEqual(s.comparison(.nightsUnderNeed)?.thisWeek, 7)
        XCTAssertEqual(s.plan, [.earlierBedtime(minutes: 60), .regularBedtime, .moreWalks])
        let plan = WeeklyRead.planFacts(s)
        XCTAssertEqual(plan.map(\.lines), [["Try getting to bed about 60 minutes earlier."],
                                           ["Going to bed within the same hour each night can help."],
                                           ["A short walk on more days could get you to your step goal."]])
    }

    func testLoadSpikeFromCalendarWeeks() throws {
        let days = steadyDays(this: { d, _ in d.hrv = (d.hrv ?? 0) - 12 })
        let loads = [TrainingLoad.DatedLoad(end: thisDay(2).addingTimeInterval(9 * 3600), load: 160),
                     TrainingLoad.DatedLoad(end: prevDay(2).addingTimeInterval(9 * 3600), load: 100)]
        let workouts = [WeeklyRead.Workout(start: thisDay(2).addingTimeInterval(8 * 3600), end: thisDay(2).addingTimeInterval(9 * 3600)),
                        WeeklyRead.Workout(start: prevDay(2).addingTimeInterval(8 * 3600), end: prevDay(2).addingTimeInterval(9 * 3600))]
        let s = try summary(days, workouts: workouts, loads: loads)
        XCTAssertEqual(s.plan.first, .easierDays)
        XCTAssertEqual(s.comparison(.trainingLoad)?.direction, .up)
        XCTAssertEqual(s.comparison(.workouts)?.minutesThisWeek, 60)
    }

    // MARK: Vet (106d)

    private func readFacts() throws -> SleepRecap.Facts {
        WeeklyRead.readFacts(try summary(steadyDays(this: { d, _ in d.steps = 4_000 })))
    }

    func testVetAcceptsAFaithfulRephrase() throws {
        let f = try readFacts()
        let reply = "Your steps averaged 4,000 a day last week, down from 9,100 the week before. Your time asleep stayed about the same."
        XCTAssertEqual(WeeklyRead.vetRead(reply, facts: f), .success(reply))
    }

    func testVetRejectsAnInventedNumber() throws {
        let f = try readFacts()
        XCTAssertEqual(WeeklyRead.vetRead("Your steps fell to 4,000 a day, down 63% from the week before.", facts: f),
                       .failure(.inventedNumber("63")))
    }

    func testVetRejectsASpelledOutInventedNumber() throws {
        let f = try readFacts()
        XCTAssertEqual(WeeklyRead.vetRead("Your steps dropped on eleven days, averaging 4,000.", facts: f),
                       .failure(.inventedNumber("eleven")))
    }

    func testVetRejectsAdviceWithNoRuleLine() throws {
        let f = try readFacts()
        XCTAssertEqual(WeeklyRead.vetRead("Your steps averaged 4,000 a day, so try a longer walk.", facts: f),
                       .failure(.unrequestedAdvice("try")))
    }

    func testVetRejectsAGreeting() throws {
        let f = try readFacts()
        XCTAssertEqual(WeeklyRead.vetRead("Hello, your steps averaged 4,000 a day.", facts: f), .failure(.greeting))
    }

    func testVetRejectsAFeelingWord() throws {
        let f = try readFacts()
        XCTAssertEqual(WeeklyRead.vetRead("Your steps averaged 4,000 a day and you seem tired.", facts: f),
                       .failure(.claimsFeeling("tired")))
    }

    func testVetRejectsAColonList() throws {
        let f = try readFacts()
        XCTAssertEqual(WeeklyRead.vetRead("Steps: 4,000 a day, down from 9,100.", facts: f), .failure(.listLike))
    }

    func testVetRejectsAMissingMustMention() throws {
        let f = try readFacts()
        XCTAssertEqual(WeeklyRead.vetRead("Your time asleep and sleep score were about the same as the week before.", facts: f),
                       .failure(.missing("step")))
    }

    func testVetRejectsMoreThanThreeSentences() throws {
        let f = try readFacts()
        let reply = "Your steps averaged 4,000. That was down. From 9,100. The week before."
        XCTAssertEqual(WeeklyRead.vetRead(reply, facts: f), .failure(.tooLong))
    }

    func testVetRejectsDietWords() throws {
        let f = try readFacts()
        XCTAssertEqual(WeeklyRead.vetRead("Your steps averaged 4,000 a day and your diet changed.", facts: f),
                       .failure(.medicalWording("diet")))
    }

    func testAFeelingWordTheFactsUseIsAllowed() throws {
        let s = try summary(steadyDays(this: { d, _ in d.stress = 60 }))
        let f = WeeklyRead.readFacts(s)
        XCTAssertEqual(s.biggestChange, .stress)
        let reply = "Your overnight stress averaged 60 out of 100, up from 30 the week before."
        XCTAssertEqual(WeeklyRead.vetRead(reply, facts: f), .success(reply))
    }

    private func planFacts(_ plan: [WeeklyRead.PlanRule]) -> [SleepRecap.Facts] {
        WeeklyRead.planFacts(.init(weeks: WeeklyRead.weeks(now: now, calendar: cal)!, comparisons: [],
                                   biggestChange: nil, watchPair: false, plan: plan))
    }

    func testPlanVetAllowsAdviceOnlyBecauseARuleLineIsInTheFacts() {
        let f = planFacts([.easierDays, .earlierBedtime(minutes: 30)])
        XCTAssertEqual(WeeklyRead.vetPlan("- Try an easier day or two to help you recover.", facts: f[0]),
                       .success("Try an easier day or two to help you recover."),
                       "the rule's own words (\"a day or two\", \"recover\") are not invented")
        XCTAssertEqual(WeeklyRead.vetPlan("Aim to get to bed about 30 minutes earlier.", facts: f[1]),
                       .success("Aim to get to bed about 30 minutes earlier."))
        // The same advice wording with no rule line in the facts is rejected (the read's facts).
        XCTAssertEqual(WeeklyRead.vetRead("Your steps averaged 4,000 a day, so aim to walk.", facts: try! readFacts()),
                       .failure(.unrequestedAdvice("aim")))
    }

    func testPlanVetRejectsAWrongNumberADroppedUnitAnAddedLineAndAFeeling() {
        let f = planFacts([.easierDays, .earlierBedtime(minutes: 30)])
        XCTAssertEqual(WeeklyRead.vetPlan("Get to bed 45 minutes earlier.", facts: f[1]), .failure(.inventedNumber("45")))
        XCTAssertEqual(WeeklyRead.vetPlan("Try sleeping about 30 earlier next week.", facts: f[1]), .failure(.missing("30 minutes")))
        XCTAssertEqual(WeeklyRead.vetPlan("Take an easier day.\nDrink more water.", facts: f[0]), .failure(.tooLong))
        XCTAssertEqual(WeeklyRead.vetPlan("Take an easier day if you feel tired.", facts: f[0]), .failure(.claimsFeeling("tired")))
        XCTAssertEqual(WeeklyRead.vetPlan("A gentler day or two might support your healing.", facts: f[0]),
                       .failure(.medicalWording("healing")))
    }

    func testTheSteadyLineMustNameTheWeek() {
        let f = planFacts([.steady])
        XCTAssertEqual(WeeklyRead.vetPlan("Keep moving.", facts: f[0]), .failure(.missing("this week")))
        XCTAssertEqual(WeeklyRead.vetPlan("Stick with this week's routine.", facts: f[0]), .success("Stick with this week's routine."))
    }

    func testPlanLinesLoseTheirListMarkers() {
        XCTAssertEqual(WeeklyRead.planLines("1. Walk more.\n• Sleep earlier.\n\n- Keep going."),
                       ["Walk more.", "Sleep earlier.", "Keep going."])
    }

    func testTheInstructionsForbidWhatTheVetRejects() {
        for text in [WeeklyRead.readInstructions, WeeklyRead.planInstructions] {
            XCTAssertTrue(text.contains("Copy every number exactly"))
            XCTAssertTrue(text.contains("do not write numbers as words"))
            XCTAssertTrue(text.contains("colons"))
            XCTAssertTrue(text.contains("do not diagnose"))
        }
        XCTAssertTrue(WeeklyRead.readInstructions.contains("Give no advice"))
    }

    func testNoStemPrefixesAnOrdinaryWord() {
        // "pill" would catch "pillow": every stem is checked against words a week read uses.
        let ordinary = ["pillow", "steps", "stepped", "workout", "workouts", "bedtime", "earlier", "evening",
                        "average", "averaged", "weekend", "weekday", "resting", "variability", "minutes",
                        "night", "nights", "goal", "health", "steady", "score", "load", "exercise", "overnight", "week"]
        let stems = WeeklyRead.adviceStems + WeeklyRead.dietStems + SleepRecap.bannedStems
            + TodaySynthesis.feelingStems + TodaySynthesis.greetingStems
        for word in ordinary {
            for stem in stems where !stem.contains(" ") {
                XCTAssertFalse(word.hasPrefix(stem), "\(stem) catches \(word)")
            }
        }
    }

    // MARK: Review round (106g)

    /// Stored nights are keyed by the day they END on (`SleepNightKey`); the goal is that day's,
    /// as SleepNeed (92a) and the Goals card use it. Weekdays 7 h, weekends 8 h.
    private let unequalGoals = GoalHistory.Goals(workdaySteps: 8_000, weekendSteps: 8_000,
                                                 workdaySleepMin: 420, weekendSleepMin: 480)

    private func nightsSummary(_ thisWeek: [Int]) throws -> WeeklyRead.Summary {
        var days: [WeeklyRead.Day] = []
        for i in 0..<7 {
            days.append(.init(date: thisDay(i), asleepMin: thisWeek[i]))
            days.append(.init(date: prevDay(i), asleepMin: 500))
        }
        return try XCTUnwrap(WeeklyRead.summarize(.init(days: days, goals: unequalGoals, now: now, calendar: cal)))
    }

    func testNightsUnderNeedUseTheGoalOfTheDayTheNightEnded() throws {
        // Keys Mon..Sun (June 2..8): two weekday nights under 7 h; the Friday-key night (Thu→Fri,
        // 7 h 10 m) meets the weekday goal; the weekend-key nights (8 h 10 m) meet 8 h.
        let s = try nightsSummary([400, 400, 430, 430, 430, 490, 490])
        XCTAssertEqual(s.comparison(.nightsUnderNeed)?.thisWeek, 2)
        XCTAssertFalse(s.plan.contains { if case .earlierBedtime = $0 { return true }; return false },
                       "two short nights fire no bedtime line")
    }

    func testAThursdayNightMeetsTheWeekdayGoalAndASaturdayNightIsShortOfTheWeekendGoal() throws {
        // Fri key 7 h 05 m (Thu→Fri: weekday goal, met); Sun key 7 h 30 m (Sat→Sun: weekend goal, 30 min short).
        let one = try nightsSummary([500, 500, 500, 500, 425, 500, 450])
        XCTAssertEqual(one.comparison(.nightsUnderNeed)?.thisWeek, 1)
        // With two more nights 30 minutes short (Mon key vs 7 h, Sat key vs 8 h): 3 nights, 30 minutes earlier.
        let three = try nightsSummary([390, 500, 500, 500, 425, 450, 450])
        XCTAssertEqual(three.comparison(.nightsUnderNeed)?.thisWeek, 3)
        XCTAssertEqual(three.plan, [.earlierBedtime(minutes: 30)])
    }

    func testSundayFirstWeeksAtBothEdgesOfTheWeek() throws {
        let c = calendar(firstWeekday: sunday, zone: "America/New_York")
        let a = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 6, 8, 0, 1, c), calendar: c))
        XCTAssertEqual(a.this.start, date(2025, 6, 1, 0, 0, c))
        XCTAssertEqual(a.this.end, date(2025, 6, 8, 0, 0, c))
        let b = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 6, 14, 23, 59, c), calendar: c))
        XCTAssertEqual(b.this.start, date(2025, 6, 1, 0, 0, c))
        XCTAssertTrue(WeeklyRead.isFirstWeekday(date(2025, 6, 8, 0, 1, c), calendar: c))
        XCTAssertFalse(WeeklyRead.isFirstWeekday(date(2025, 6, 14, 23, 59, c), calendar: c))
    }

    func testAWeekWhoseFirstDayIsTheUSClockChangeHasSevenDays() throws {
        let c = calendar(firstWeekday: sunday, zone: "America/New_York")
        let w = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 3, 19, 12, 0, c), calendar: c))
        XCTAssertEqual(WeeklyRead.days(in: w.this, calendar: c).count, 7)
        XCTAssertEqual(w.this.duration, 167 * 3600)
        XCTAssertEqual(WeeklyRead.days(in: w.previous, calendar: c).count, 7)
    }

    func testAZoneWhereMidnightDoesNotExistStillHasSevenDayWeeks() throws {
        // America/Santiago: 2025-09-07 00:00 does not exist (clocks jump to 01:00).
        let c = calendar(firstWeekday: monday, zone: "America/Santiago")
        let w = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 9, 10, 12, 0, c), calendar: c))
        XCTAssertEqual(WeeklyRead.days(in: w.this, calendar: c).count, 7)
        let w2 = try XCTUnwrap(WeeklyRead.weeks(now: date(2025, 9, 17, 12, 0, c), calendar: c))
        XCTAssertEqual(WeeklyRead.days(in: w2.this, calendar: c).count, 7)
        XCTAssertEqual(WeeklyRead.days(in: w2.previous, calendar: c).count, 7)
    }

    private func stepFacts(this: Int, previous: Int) throws -> SleepRecap.Facts {
        var days: [WeeklyRead.Day] = []
        for i in 0..<7 {
            days.append(.init(date: thisDay(i), asleepMin: 450, steps: this))
            days.append(.init(date: prevDay(i), asleepMin: 450, steps: previous))
        }
        let s = try XCTUnwrap(WeeklyRead.summarize(.init(days: days, goals: .init(workdaySteps: 8_000, weekendSteps: 8_000,
                                                                                    workdaySleepMin: 420, weekendSleepMin: 420),
                                                         now: now, calendar: cal)))
        return WeeklyRead.readFacts(s)
    }

    private let en = Locale(identifier: "en_US"), de = Locale(identifier: "de_DE")

    func testGroupedThousandsAreOneNumberInTheVet() throws {
        let f = try stepFacts(this: 4_000, previous: 9_100)
        let truth = "Your steps averaged 4,000 a day, down from 9,100 the week before."
        XCTAssertEqual(WeeklyRead.vetRead(truth, facts: f, locale: en), .success(truth))
        XCTAssertEqual(WeeklyRead.vetRead("Your steps averaged 9,000 a day, down from 4,100 the week before.", facts: f, locale: en),
                       .failure(.inventedNumber("9000")), "swapped groups")
        let f2 = try stepFacts(this: 12_300, previous: 9_000)
        let truth2 = "Your steps rose to 12,300 a day, up from 9,000 the week before."
        XCTAssertEqual(WeeklyRead.vetRead(truth2, facts: f2, locale: en), .success(truth2))
        XCTAssertEqual(WeeklyRead.vetRead("Your steps rose to about 12,000 a day, up from 9,000 the week before.", facts: f2, locale: en),
                       .failure(.inventedNumber("12000")), "rounded")
        XCTAssertEqual(WeeklyRead.vetRead("Your steps averaged 300 a day, up from 9 the week before.", facts: f2, locale: en),
                       .failure(.inventedNumber("300")), "a group on its own")
    }

    func testGermanGroupedThousandsAreOneNumberToo() throws {
        let f = try stepFacts(this: 4_000, previous: 9_100)
        let truth = "Your steps averaged 4.000 a day, down from 9.100 the week before."
        XCTAssertEqual(WeeklyRead.vetRead(truth, facts: f, locale: de), .success(truth))
        XCTAssertEqual(WeeklyRead.vetRead("Your steps averaged 9.000 a day, down from 4.100 the week before.", facts: f, locale: de),
                       .failure(.inventedNumber("9000")))
    }

    func testJoiningLeavesDecimalsAndListsAlone() {
        let seps = WeeklyRead.groupingSeparators(de)
        XCTAssertEqual(WeeklyRead.joiningDigitGroups("7.5 and 80, 100 and 1.2345", seps), "7.5 and 80, 100 and 1.2345")
        XCTAssertEqual(WeeklyRead.joiningDigitGroups("12,300 and 1.234.567 and 9\u{202F}100", seps), "12300 and 1234567 and 9100")
    }

    func testTheWatchPairNeedsBothRestingHRUpAndHRVDown() throws {
        let rhrOnly = try summary(steadyDays(this: { d, _ in d.restingHR = (d.restingHR ?? 0) + 5 }))
        XCTAssertEqual(rhrOnly.comparison(.restingHR)?.direction, .up)
        XCTAssertEqual(rhrOnly.comparison(.hrv)?.direction, .same)
        XCTAssertFalse(rhrOnly.watchPair)
        let hrvOnly = try summary(steadyDays(this: { d, _ in d.hrv = (d.hrv ?? 0) - 10 }))
        XCTAssertEqual(hrvOnly.comparison(.hrv)?.direction, .down)
        XCTAssertEqual(hrvOnly.comparison(.restingHR)?.direction, .same)
        XCTAssertFalse(hrvOnly.watchPair)
        let both = try summary(steadyDays(this: { d, _ in
            d.restingHR = (d.restingHR ?? 0) + 5
            d.hrv = (d.hrv ?? 0) - 10
        }))
        XCTAssertTrue(both.watchPair)
    }

    func testTheBiggestChangeIsTheLargestBandMove() throws {
        // Both move past the band: steps by far more than their floor (|z| ≈ 1.35), resting HR by
        // 2.4 bpm against its 2 bpm floor (|z| = 1.2).
        let s = try summary(steadyDays(this: { d, _ in d.steps = 6_000; d.restingHR = 58.4 },
                                       prev: { d, _ in d.steps = 9_000; d.restingHR = 56 }))
        let steps = try XCTUnwrap(s.comparison(.steps)?.z), rhr = try XCTUnwrap(s.comparison(.restingHR)?.z)
        XCTAssertGreaterThanOrEqual(abs(rhr), 1)
        XCTAssertGreaterThan(abs(steps), abs(rhr) + 0.1)
        XCTAssertFalse(s.watchPair)
        XCTAssertEqual(s.biggestChange, .steps)
    }

    func testTheReadRejectsAdviceAndPraiseTheSharedListsMiss() throws {
        let f = try readFacts()
        for reply in ["Your steps averaged 4,000 a day, down from 9,100, so you could go to bed earlier and walk a bit more.",
                      "Your steps averaged 4,000 a day, down from 9,100, and more walking could help next week.",
                      "Your steps averaged 4,000 a day, down from 9,100, so a daily walk would be a good idea."] {
            guard case .failure(.unrequestedAdvice) = WeeklyRead.vetRead(reply, facts: f) else {
                return XCTFail("advice passed: \(reply)")
            }
        }
        XCTAssertEqual(WeeklyRead.vetRead("Great job! Your steps averaged 4,000 a day, down from 9,100 the week before.", facts: f),
                       .failure(.claimsFeeling("great")))
        XCTAssertEqual(WeeklyRead.vetRead("It was a tough week, with steps averaging 4,000 a day, down from 9,100.", facts: f),
                       .failure(.claimsFeeling("tough")))
        // Whole words only: "roughly" is not "rough".
        let fine = "Your steps averaged 4,000 a day, roughly half of the 9,100 the week before."
        XCTAssertEqual(WeeklyRead.vetRead(fine, facts: f), .success(fine))
    }
}
