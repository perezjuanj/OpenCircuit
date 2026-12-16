import XCTest
import SwiftData
import CoreText
import UIKit
import OpenCircuitKit
@testable import OpenCircuit

// Suggested strain range, round c (#463, decision 115i), through the real loader (`StrainHistoryStore.refresh`
// over a SwiftData store, `todayBasis`, `TodayScores.build`, `saveTier`), as Today does it:
//   - at the day change the last load's basis (another day's) is never drawn as today's range;
//   - the Recovery tier is saved with the typical day the first time Recovery exists, so a later re-score of
//     last night doesn't move today's range;
//   - the range text never splits across lines, and the Strain detail no longer says there is no range.
// Every reading is synthetic.
final class StrainRangeSettledTierTests: XCTestCase {

    private var containers: [ModelContainer] = []
    private var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.removeItem(at: d) }
        containers = []
        super.tearDown()
    }

    private let profile = UserProfile(age: 35, weightKg: 70, heightCm: 175, sex: .female)
    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Europe/Madrid")!
        return c
    }()

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ mi: Int = 0) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: mi))!
    }

    private func container() throws -> ModelContainer {
        let c = try ModelContainer(
            for: StoredSample.self, StoredCursor.self, StoredSleepSummary.self, StoredDaily.self, StoredNap.self,
            StoredPeriodEntry.self, StoredDaytimeTemp.self, StoredStepSample.self,
            StoredHeadacheEntry.self, StoredHeadacheRisk.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        containers.append(c)
        return c
    }

    private func store() -> StrainHistoryStore {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        dirs.append(d)
        return StrainHistoryStore(url: d.appendingPathComponent(StrainHistoryStore.fileName))
    }

    private func insertHR(_ ctx: ModelContext, from: Date, minutes: Int, bpm: Double, step: Int = 1) {
        for i in stride(from: 0, to: minutes, by: step) {
            let t = from.addingTimeInterval(Double(i) * 60)
            ctx.insert(StoredSample(QuantitySample(kind: .heartRate, start: t, end: t.addingTimeInterval(60), value: bpm)))
        }
    }

    /// The device's own resting HR, stamped 08:00 so it files to its own day.
    private func insertResting(_ ctx: ModelContext, day: Date) {
        ctx.insert(StoredSample(QuantitySample(kind: .restingHeartRate, start: day.addingTimeInterval(8 * 3600),
                                               end: day.addingTimeInterval(8 * 3600), value: 55)))
    }

    /// 14 complete days before `day` with a strain each.
    private func history(_ ctx: ModelContext, before day: Date) {
        for n in 1...14 {
            let d = cal.date(byAdding: .day, value: -n, to: day)!
            insertResting(ctx, day: d)
            insertHR(ctx, from: d.addingTimeInterval(10 * 3600), minutes: 60, bpm: 125 + Double(n))
        }
    }

    /// Last night, ending at `wake`, scored `score` with `stress`.
    private func night(wake: Date, score: Int, stress: Int, asleep: Int = 440) -> TodayScores.Night {
        .init(nightKey: cal.startOfDay(for: wake), inBedStart: wake.addingTimeInterval(-8 * 3600),
              inBedEnd: wake, sleepScore: score, stressScore: stress, asleepMin: asleep)
    }

    private func basis(_ s: StrainHistoryStore, _ c: ModelContainer, _ now: Date) -> TargetStrain.Basis {
        let e = s.refresh(container: c, profile: profile, ownership: DeviceOwnershipLog(), now: now, calendar: cal)
        return s.todayBasis(entries: e, now: now, calendar: cal)
    }

    private func build(_ b: TargetStrain.Basis, night: TodayScores.Night, _ now: Date) -> TodayScores {
        TodayScores.build(night: night, strain: nil, trendsLoaded: true, strainBasis: b, now: now, calendar: cal)
    }

    private func isRange(_ s: TargetStrain.State?) -> Bool {
        if case .range? = s { return true }
        return false
    }

    // MARK: SF1: the day change (the reviewer's rollover probe, ported)

    /// Today keeps `trends.strainBasis` from the last load (no reload at midnight; the foreground reload is
    /// async). On 16 Dec, before the reload lands, 15 Dec's basis waits instead of showing 15 Dec's typical
    /// day as today's range, and the reload then gives the range a fresh store would.
    func testYesterdaysBasisIsNotShownAsTodaysRange() throws {
        let c = try container(), ctx = ModelContext(c)
        history(ctx, before: at(2026, 12, 15, 0))
        insertHR(ctx, from: at(2026, 12, 15, 1), minutes: 300, bpm: 58, step: 5)
        insertHR(ctx, from: at(2026, 12, 15, 17), minutes: 120, bpm: 185)
        try ctx.save()
        let s = store()
        let evening = at(2026, 12, 15, 21)
        let stale = basis(s, c, evening)                      // the last load of 15 Dec
        let fifteenth = build(stale, night: night(wake: at(2026, 12, 15, 7), score: 85, stress: 33), evening)
        XCTAssertTrue(isRange(fifteenth.target), "\(String(describing: fifteenth.target))")
        if let t = fifteenth.tierToSave { s.saveTier(t) }      // 15 Dec's tier, saved as Today would

        let morning = at(2026, 12, 16, 7, 45)                 // unlocked next morning, before the reload lands
        let todaysNight = night(wake: at(2026, 12, 16, 7), score: 40, stress: 80)
        let before = build(stale, night: todaysNight, morning)
        XCTAssertEqual(before.target, .waitingForYesterday, "16 Dec drew 15 Dec's basis as its range")
        XCTAssertNil(before.tierToSave, "another day's basis is never given today's tier")

        insertHR(ctx, from: at(2026, 12, 16, 1), minutes: 300, bpm: 58, step: 5)   // the night syncs
        try ctx.save()
        let later = morning.addingTimeInterval(60)
        let after = build(basis(s, c, later), night: todaysNight, later)
        XCTAssertTrue(isRange(after.target), "\(String(describing: after.target))")

        let fresh = store()                                    // no saved day at all
        XCTAssertEqual(after.target, build(basis(fresh, c, later), night: todaysNight, later).target,
                       "16 Dec's range used something saved on 15 Dec")
        if case let .range(r)? = after.target { XCTAssertEqual(r.tier, .needsImprovement) }
    }

    // MARK: SF2: the tier is settled for the day

    /// The reviewer's re-score probe, ported: the night grows in a later sync and Recovery is re-scored, but
    /// today's range keeps the tier it first had, through the store and a reload.
    func testANightRescoredLaterDoesNotMoveTheRange() throws {
        let c = try container(), ctx = ModelContext(c)
        history(ctx, before: at(2026, 12, 15, 0))
        insertHR(ctx, from: at(2026, 12, 15, 1), minutes: 240, bpm: 58, step: 5)
        try ctx.save()
        let s = store()
        let partial = TodayScores.Night(nightKey: at(2026, 12, 15, 0), inBedStart: at(2026, 12, 14, 23),
                                        inBedEnd: at(2026, 12, 15, 5), sleepScore: 58, stressScore: 33, asleepMin: 330)
        let full = TodayScores.Night(nightKey: at(2026, 12, 15, 0), inBedStart: at(2026, 12, 14, 23),
                                     inBedEnd: at(2026, 12, 15, 7, 30), sleepScore: 90, stressScore: 25, asleepMin: 480)

        let first = at(2026, 12, 15, 10)
        let a = build(basis(s, c, first), night: partial, first)
        let saving = try XCTUnwrap(a.tierToSave, "the first Recovery of the day hands its tier back to save")
        let kept = s.saveTier(saving)
        XCTAssertEqual(kept, saving)
        XCTAssertNil(build(.settled(kept), night: full, first).tierToSave, "a saved tier is never replaced")

        // Later in the day: the night has grown and been re-scored, and trends reload.
        insertHR(ctx, from: at(2026, 12, 15, 13), minutes: 90, bpm: 175)
        try ctx.save()
        let later = at(2026, 12, 15, 15)
        let b = build(basis(s, c, later), night: full, later)
        XCTAssertNotEqual(a.recovery.result?.tier, b.recovery.result?.tier, "the probe needs a re-score that changes the tier")
        XCTAssertTrue(isRange(a.target), "\(String(describing: a.target))")
        XCTAssertEqual(b.target, a.target, "range moved with a re-scored night")

        // A second save attempt (a stale load raced the first) keeps the first tier of the day.
        let other = TargetStrain.Typical(day: kept.day, value: kept.value, days: kept.days,
                                         tier: kept.tier == .excellent ? .good : .excellent)
        XCTAssertEqual(s.saveTier(other), kept)
        XCTAssertEqual(s.savedTypical(), kept)
    }

    /// Without the save (the round-b behaviour) the same re-score would have moved the range: the check above
    /// is not vacuous.
    func testWithoutASavedTierTheRescoreWouldMoveTheRange() {
        let now = at(2026, 12, 15, 10)
        let basis = TargetStrain.Basis.settled(.init(day: "2026-12-15", value: 11, days: 14))
        let a = build(basis, night: night(wake: at(2026, 12, 15, 5), score: 58, stress: 33), now)
        let b = build(basis, night: night(wake: at(2026, 12, 15, 7), score: 90, stress: 25), now)
        XCTAssertNotEqual(a.target, b.target)
    }

    // MARK: NITs

    /// "Vorschlag: 10,5–13,0" in the dial's narrow column: the line may break before the range, never in it.
    func testTheRangeNeverSplitsAcrossLines() {
        let font = UIFont.systemFont(ofSize: UIFont.preferredFont(forTextStyle: .caption1).pointSize, weight: .medium) as CTFont
        for text in ["Vorschlag: 10,5–13,0", "Suggested 10.5–13.0", "Suggéré : 10,5–13,0", "Sugerido: 10,5–13,0"] {
            let joined = TodayScoresCopy.keepingRangeTogether(text)
            XCTAssertEqual(joined.replacingOccurrences(of: "\u{2060}", with: ""), text, "display only: the words stay the same")
            for width in stride(from: 40.0, through: 160.0, by: 4.0) {
                for line in lines(joined, font: font, width: width) {
                    let visible = line.replacingOccurrences(of: "\u{2060}", with: "").trimmingCharacters(in: .whitespaces)
                    XCTAssertFalse(visible.hasSuffix("–"), "\(text) at \(width) pt: \(lines(joined, font: font, width: width))")
                    XCTAssertFalse(visible.hasPrefix("–"), "\(text) at \(width) pt")
                }
            }
        }
    }

    private func lines(_ text: String, font: CTFont, width: CGFloat) -> [String] {
        let attr = NSAttributedString(string: text, attributes: [.font: font])
        let setter = CTFramesetterCreateWithAttributedString(attr)
        let frame = CTFramesetterCreateFrame(setter, CFRange(location: 0, length: 0),
                                             CGPath(rect: CGRect(x: 0, y: 0, width: width, height: 10_000), transform: nil), nil)
        let ns = text as NSString
        return (CTFrameGetLines(frame) as? [CTLine] ?? []).map {
            let r = CTLineGetStringRange($0)
            return ns.substring(with: NSRange(location: r.location, length: r.length))
        }
    }

    /// The master bullet said there was no usual range on the Strain detail; the detail now has one.
    func testTheStrainDetailNoLongerSaysThereIsNoRange() {
        let words = StrainDetailView.bullets.joined(separator: " ").lowercased()
        XCTAssertFalse(words.contains("no usual range"), words)
        XCTAssertTrue(words.contains("the suggested range is for the whole day"), words)
    }
}
