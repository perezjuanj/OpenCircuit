import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// "Your week" (#427, decision 106) in the app: the cache, the Today gate, the no-data path, the
/// model glue and the copy. SYNTHETIC values only, every date in the past.
final class WeeklyReadAppTests: XCTestCase {

    /// These classes also run under de and es: English words are pinned only in English.
    private var english: Bool { Bundle.main.preferredLocalizations.first == "en" }

    private func calendar(firstWeekday: Int) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Berlin")!
        c.firstWeekday = firstWeekday
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ cal: Calendar) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    // MARK: A synthetic week

    private func summary(steps: Int = 4_000) -> WeeklyRead.Summary {
        let cal = calendar(firstWeekday: 2)
        let now = date(2025, 6, 11, 12, cal)
        let thisMon = date(2025, 6, 2, 0, cal), prevMon = date(2025, 5, 26, 0, cal)
        func days(_ start: Date, steps: Int) -> [WeeklyRead.Day] {
            (0..<7).map { i in
                WeeklyRead.Day(date: cal.date(byAdding: .day, value: i, to: start)!, asleepMin: 450, sleepScore: 80,
                               bedtimeMinutes: 23 * 60, steps: steps + (i % 2) * 100, exerciseMin: 30,
                               restingHR: 56, hrv: 50, stress: 30)
            }
        }
        let input = WeeklyRead.Input(days: days(thisMon, steps: steps) + days(prevMon, steps: 9_000),
                                     goals: .init(workdaySteps: 8_000, weekendSteps: 8_000,
                                                  workdaySleepMin: 420, weekendSleepMin: 420),
                                     now: now, calendar: cal)
        return WeeklyRead.summarize(input)!
    }

    // MARK: Cache (test 5)

    func testCachedTextIsShownOnlyForTheCurrentPrompt() {
        let cached = WeeklyReadText(prompt: "facts A", text: "model text")
        XCTAssertEqual(WeeklyReadCache.shown(cached, prompt: "facts A", modelAvailable: true), "model text")
        XCTAssertNil(WeeklyReadCache.shown(cached, prompt: "facts B", modelAvailable: true),
                     "a changed fact shows the template, never the old text")
        XCTAssertNil(WeeklyReadCache.shown(cached, prompt: nil, modelAvailable: true))
        XCTAssertNil(WeeklyReadCache.shown(cached, prompt: "facts A", modelAvailable: false))
        XCTAssertNil(WeeklyReadCache.shown(nil, prompt: "facts A", modelAvailable: true))
    }

    func testAChangedFactChangesThePromptSoTheCardFallsBackToTheTemplate() {
        let a = WeeklyRead.readFacts(summary(steps: 4_000)), b = WeeklyRead.readFacts(summary(steps: 3_000))
        XCTAssertNotEqual(a.prompt, b.prompt)
        let cached = WeeklyReadText(prompt: a.prompt, text: "Your steps averaged 4,000 a day.")
        XCTAssertNil(WeeklyReadCache.shown(cached, prompt: b.prompt, modelAvailable: true))
    }

    func testCacheRoundTripsEachPartSeparately() throws {
        let suite = "WeeklyReadCacheTests"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertNil(WeeklyReadCache.load(.read, defaults))
        WeeklyReadCache.save(.init(prompt: "r", text: "read"), .read, defaults)
        WeeklyReadCache.save(.init(prompt: "p", text: "plan"), .plan, defaults)
        XCTAssertEqual(WeeklyReadCache.load(.read, defaults), .init(prompt: "r", text: "read"))
        XCTAssertEqual(WeeklyReadCache.load(.plan, defaults), .init(prompt: "p", text: "plan"))
    }

    // MARK: No data, no model call (test 2)

    func testNoSummaryMakesNoModelCall() async {
        let calls = Counter()
        let out = await WeeklyReadModel.texts(for: nil, cachedRead: nil, cachedPlan: nil) { _, _, _, _ in
            await calls.bump(); return "anything"
        }
        let n = await calls.value
        XCTAssertEqual(n, 0, "the model closure must never be invoked without a week to read")
        XCTAssertNil(out.read)
        XCTAssertNil(out.plan)
    }

    func testAPlanIsAllModelTextOrAllTemplate() async {
        let s = summary()   // steps under the goal every day → the walk line
        XCTAssertEqual(s.plan, [.moreWalks])
        let good = await WeeklyReadModel.writePlan(WeeklyRead.planFacts(s)) { _, _, _, accept in
            accept("Add a short walk on more days to reach your step goal.")
        }
        XCTAssertEqual(good, "Add a short walk on more days to reach your step goal.")
        let bad = await WeeklyReadModel.writePlan(WeeklyRead.planFacts(s)) { _, _, _, accept in
            accept("Walk 10,000 steps a day.")   // invented number: rejected, so no model plan at all
        }
        XCTAssertNil(bad)
    }

    func testCachedPartsAreNotRewritten() async {
        let s = summary()
        let read = WeeklyRead.readFacts(s)
        let calls = Counter()
        let out = await WeeklyReadModel.texts(for: s, cachedRead: .init(prompt: read.prompt, text: "cached"),
                                              cachedPlan: nil) { _, instructions, _, accept in
            await calls.bump()
            XCTAssertEqual(instructions, WeeklyRead.planInstructions, "only the plan is written")
            return accept("Add a short walk on more days to reach your step goal.")
        }
        let n = await calls.value
        XCTAssertEqual(n, 1)
        XCTAssertNil(out.read)
        XCTAssertNotNil(out.plan)
    }

    // MARK: Today gate (test 6)

    func testTodayShowsTheCardOnlyOnTheFirstWeekday() {
        let all = DashboardSection.allCases
        let mon = calendar(firstWeekday: 2), sun = calendar(firstWeekday: 1)
        let aMonday = date(2025, 6, 9, 9, mon), aSunday = date(2025, 6, 8, 9, mon), aTuesday = date(2025, 6, 10, 9, mon)
        XCTAssertTrue(WeeklyReadToday.sections(all, now: aMonday, calendar: mon).contains(.weeklyRead))
        XCTAssertFalse(WeeklyReadToday.sections(all, now: aTuesday, calendar: mon).contains(.weeklyRead))
        XCTAssertFalse(WeeklyReadToday.sections(all, now: aSunday, calendar: mon).contains(.weeklyRead))
        XCTAssertTrue(WeeklyReadToday.sections(all, now: aSunday, calendar: sun).contains(.weeklyRead))
        XCTAssertFalse(WeeklyReadToday.sections(all, now: aMonday, calendar: sun).contains(.weeklyRead))
        // Every other section is untouched, in order.
        XCTAssertEqual(WeeklyReadToday.sections(all, now: aTuesday, calendar: mon), all.filter { $0 != .weeklyRead })
    }

    func testHidingItInEditTodayHidesItEvenOnTheFirstWeekday() {
        let mon = calendar(firstWeekday: 2)
        var layout = TodayLayout.standard
        XCTAssertTrue(TodayLayout.canHide(.weeklyRead))
        layout.setShown(.weeklyRead, false)
        let gates = TodayFeatureGates(womensHealth: true, headache: true)
        XCTAssertTrue(layout.editableSections(gates: gates).contains(.weeklyRead), "still listed in Edit Today")
        let shown = WeeklyReadToday.sections(layout.shownSections(gates: gates), now: date(2025, 6, 9, 9, mon), calendar: mon)
        XCTAssertFalse(shown.contains(.weeklyRead))
        XCTAssertEqual(layout.stored.hiddenSections, "weeklyRead")
    }

    func testTheCardIsFirstInTheDefaultOrderAndLastInAnOlderSavedOrder() {
        XCTAssertEqual(Array(DashboardSection.allCases.prefix(2)), [.weeklyRead, .metrics])
        XCTAssertEqual(DashboardSectionOrder.decode("metrics,vitalsStatus,calories,goals,cycle,headache,sync").last,
                       .weeklyRead, "a saved order that predates it gets it appended, as any new section")
        XCTAssertEqual(DashboardSection.weeklyRead.editTitle, WeeklyReadCopy.title)
        if english { XCTAssertEqual(DashboardSection.weeklyRead.editTitle, "Your week") }
    }

    // MARK: Byline (106d)

    func testTheBylineShowsOnlyWhileModelTextIsOnScreen() {
        XCTAssertFalse(WeeklyReadCopy.showsByline(read: nil, plan: nil), "template only: no byline")
        XCTAssertTrue(WeeklyReadCopy.showsByline(read: "model read", plan: nil))
        XCTAssertTrue(WeeklyReadCopy.showsByline(read: nil, plan: "model plan"))
        XCTAssertTrue(WeeklyReadCopy.showsByline(read: "model read", plan: "model plan"))
    }

    // MARK: Copy

    func testCopyPinsTheKeyPhrases() throws {
        try XCTSkipUnless(english, "English phrases")
        XCTAssertEqual(WeeklyReadCopy.title, "Your week")
        XCTAssertEqual(WeeklyReadCopy.nextWeek, "Next week")
        XCTAssertTrue(WeeklyReadCopy.empty.contains("at least 4 days"))
        XCTAssertEqual(WeeklyReadCopy.byline, "Written on this iPhone by Apple Intelligence")
        XCTAssertTrue(WeeklyReadCopy.footnote.contains("Not medical advice"))
    }

    func testTemplatePlanLinesAreTheDecisionsLines() throws {
        try XCTSkipUnless(english, "English lines")
        for rule in [WeeklyRead.PlanRule.easierDays, .earlierBedtime(minutes: 30), .regularBedtime, .moreWalks, .steady] {
            XCTAssertEqual(WeeklyReadCopy.planLine(rule), rule.line, "English template = the decision's line")
        }
    }

    func testTemplateReadNeverOmitsTheMustMention() {
        let s = summary()
        XCTAssertEqual(s.biggestChange, .steps)
        let t = WeeklyReadCopy.templateRead(s)
        let steps = s.comparison(.steps)!
        XCTAssertTrue(t.contains(WeeklyReadCopy.name(.steps)))
        XCTAssertTrue(t.contains(WeeklyReadCopy.value(steps, thisWeek: true)))
        XCTAssertTrue(t.contains(WeeklyReadCopy.value(steps, thisWeek: false)))
        let steady = WeeklyReadCopy.templateRead(summary(steps: 9_000))
        XCTAssertFalse(steady.isEmpty)
        if english {
            XCTAssertTrue(t.contains("Biggest change"))
            XCTAssertTrue(t.contains("4,000"))
            XCTAssertTrue(steady.contains("about the same"))
        }
    }

    func testEachRowIsOneSentenceForVoiceOver() throws {
        let s = summary()
        let steps = try XCTUnwrap(s.comparison(.steps))
        XCTAssertEqual(steps.direction, .down)
        let label = WeeklyReadCopy.rowAccessibility(steps)
        XCTAssertTrue(label.hasPrefix(WeeklyReadCopy.name(.steps)))
        XCTAssertTrue(label.contains(WeeklyReadCopy.value(steps, thisWeek: true)))
        XCTAssertTrue(label.contains(WeeklyReadCopy.value(steps, thisWeek: false)))
        if english { XCTAssertTrue(label.hasPrefix("Steps a day, 4,000 last week, down from 9,000")) }
        XCTAssertFalse(label.contains("\n"))
        XCTAssertLessThanOrEqual(s.rows.count, WeeklyRead.maxRows)
    }

    func testDemoCannedTextPassesTheVet() {
        #if DEBUG && targetEnvironment(simulator)
        let canned = DemoData.weeklyReadCanned(summary())
        XCTAssertNotNil(canned.read, "the canned read must be one the vet accepts")
        XCTAssertNotNil(canned.plan)
        #endif
    }
}

private actor Counter {
    var value = 0
    func bump() { value += 1 }
}
