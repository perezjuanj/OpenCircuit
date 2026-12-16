import XCTest
import SwiftUI
import SwiftData
import UIKit
import Observation
import OpenCircuitKit
@testable import OpenCircuit

// Suggested strain range, round d (#463, decisions 115i, 115j): the reviewer's round-c probe, ported. It hosts
// the real Today scores source (`TodayScoresSource` → `.task(id: tierToSave)` → `StrainHistoryStore.standard
// .saveTier` → `onStrainBasis`) on an in-memory store, so the production tier save is what's tested, not a
// hand call to the store. SYNTHETIC values.
@MainActor
final class TodayViewSettlesTheStrainTierTests: XCTestCase {
    @Observable final class Box { var basis: TargetStrain.Basis?; var adopted: [TargetStrain.Basis] = [] }
    final class Seen { var now: Date = .distantPast; var scores: [TodayScores] = [] }

    private var cal: Calendar = { var c = Calendar(identifier: .gregorian); c.timeZone = .current; return c }()

    override func setUp() { try? FileManager.default.removeItem(at: StrainHistoryStore.standard.typicalURL) }
    override func tearDown() { try? FileManager.default.removeItem(at: StrainHistoryStore.standard.typicalURL) }

    private func tier(_ s: TargetStrain.State?) -> WellnessBalance.Tier? {
        if case let .range(r)? = s { return r.tier }
        return nil
    }

    func testTodayViewSavesTheFirstTierAndARescoredNightDoesNotMoveTheRange() throws {
        let today = cal.startOfDay(for: Date())
        let now = today.addingTimeInterval(10 * 3600)
        let key = TargetStrain.dayKey(now, calendar: cal)
        let container = try ModelContainer(for: StoredSleepSummary.self,
                                           configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        // A partial night (ended 05:00); later the same row grows and is re-scored.
        let row = StoredSleepSummary(night: today, asleepMin: 330, inBedStart: today.addingTimeInterval(-3600),
                                     inBedEnd: today.addingTimeInterval(5 * 3600), sleepScore: 58, stressScore: 33)
        container.mainContext.insert(row)
        try container.mainContext.save()

        let box = Box()
        box.basis = .settled(.init(day: key, value: 11, days: 14))
        let seen = Seen()
        seen.now = now
        let cal = self.cal
        // As ContentView: the adopted basis keeps a tier already kept for the day.
        struct Host: View {
            let box: Box
            let seen: Seen
            var body: some View {
                TodayScoresSource(strain: nil, trendsLoaded: true, strainBasis: box.basis,
                                  onStrainBasis: { box.basis = $0.keepingTier(of: box.basis); box.adopted.append($0) }) { scores in
                    Color.clear
                        .onAppear { seen.scores.append(scores) }
                        .onChange(of: scores) { _, new in seen.scores.append(new) }
                }
            }
        }
        let vc = UIHostingController(rootView: AnyView(Host(box: box, seen: seen)
            .environment(\.dayClock, DayClock(now: { seen.now }, calendar: { cal }))
            .modelContainer(container)))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.rootViewController = vc
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { window.windowScene = scene }
        window.makeKeyAndVisible()
        defer { window.rootViewController = nil; window.isHidden = true }
        RunLoop.main.run(until: Date().addingTimeInterval(1.5))

        let first = seen.scores.last
        let firstTier = try XCTUnwrap(tier(first?.target), "the range shows: \(String(describing: first?.target))")
        XCTAssertEqual(StrainHistoryStore.standard.savedTypical()?.tier, firstTier, "the view saved the first tier")
        XCTAssertEqual(box.adopted.count, 1, "the saved basis is handed back once")

        // A later sync grows and re-scores the night.
        row.inBedEnd = today.addingTimeInterval(7.5 * 3600); row.sleepScore = 90; row.stressScore = 25; row.asleepMin = 480
        try container.mainContext.save()
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        let rescored = seen.scores.last
        XCTAssertNotEqual(first?.recovery.result?.tier, rescored?.recovery.result?.tier, "the night's re-score changes Recovery's tier")
        XCTAssertEqual(rescored?.target, first?.target, "the range moved after a re-score")

        // A load that read the file before the save lands afterwards (no tier), adopted as ContentView does:
        // every frame drawn keeps the first tier.
        let mark = seen.scores.count
        box.basis = TargetStrain.Basis.settled(.init(day: key, value: 11, days: 14)).keepingTier(of: box.basis)
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        for s in seen.scores[mark...] { XCTAssertEqual(s.target, first?.target, "a frame drew the live tier") }
        XCTAssertEqual(seen.scores.last?.target ?? first?.target, first?.target)
        XCTAssertEqual(StrainHistoryStore.standard.savedTypical()?.tier, firstTier)
    }
}
