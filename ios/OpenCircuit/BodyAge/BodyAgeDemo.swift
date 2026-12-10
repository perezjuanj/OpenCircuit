// DEBUG SIMULATOR-ONLY: `-OCDemoScreen bodyAge | bodyAge-tile` with `-OCDemoBodyAgeState younger | older |
// gated | unset | stale` (#426). A SYNTHETIC 90-day history from smooth formulas, so the tile and the detail
// can be reviewed by screenshot in every state. Nothing is read from or written to the store or the file.

#if DEBUG && targetEnvironment(simulator)
import SwiftUI
import OpenCircuitKit

enum BodyAgeDemo {
    static let stateKey = "OCDemoBodyAgeState"

    static func summary(_ state: String, now: Date = Date(), calendar cal: Calendar = .current) -> BodyAgeSummary {
        let age = 42
        let today = cal.startOfDay(for: now)
        // Younger: resting HR drifting 58 → 52 and an index of 7.5; older: 66 → 70 and 0.75.
        let older = state == "older"
        let lastOffset = state == "stale" ? 9 : 0
        let days: [BodyAgeComputedDay] = (lastOffset..<90).reversed().compactMap { offset in
            guard let day = cal.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let t = Double(89 - offset) / 89
            let rhr = (older ? 66 + 4 * t : 58 - 6 * t) + 1.5 * sin(Double(offset) / 3)
            let pa = older ? 0.75 : (t > 0.4 ? 7.5 : 3.75)
            let raw = BodyAge.estimate(age: Double(age), sex: .male, rhr: rhr, pa: pa)
            return BodyAgeComputedDay(date: day, result: .init(rawEstimate: raw, rhr: rhr, pa: pa), sex: .male, age: age)
        }
        let entries = BodyAgeHistory.merging([], computed: days)
        let habits: [BodyAge.HabitRow] = [
            BodyAge.sleepRow(asleepMinutes: Array(repeating: older ? 380 : 470, count: 14), needMin: 470),
            BodyAge.bedtimeRow(onsetMinutes: older ? [1290, 60, 1380, 120, 1320] : [1380, 1395, 1370, 1410, 1390]),
            BodyAge.stepsRow(dailySteps: Array(repeating: older ? 6200 : 9400, count: 7), goal: 8000),
            BodyAge.hrvRow(nightlyRMSSD: Array(repeating: older ? 26 : 44, count: 7), age: age),
            BodyAge.activityRow(pa: older ? 0.75 : 7.5),
        ].compactMap { $0 }
        switch state {
        case "gated":
            return BodyAgeSummary(state: .gated(.restingHRDays(8)), realAge: age, entries: [], habits: habits,
                                  workoutsCounted: older ? 1 : 4, otherAppWorkoutsCounted: older ? 0 : 3)
        case "unset":
            return BodyAgeSummary(state: .gated(.ageNotSet), realAge: nil, entries: entries, habits: [])
        case "stale":
            return BodyAgeSummary(state: .gated(.stale), realAge: age, entries: entries, habits: habits,
                                  workoutsCounted: older ? 1 : 4, otherAppWorkoutsCounted: older ? 0 : 3)
        default:
            return BodyAgeSummary(state: .normal, realAge: age, entries: entries, habits: habits,
                                  workoutsCounted: older ? 1 : 4, otherAppWorkoutsCounted: older ? 0 : 3)
        }
    }
}

/// The tile in a Your Numbers-width grid, or the detail page.
struct DemoBodyAgeScreen: View {
    let tileOnly: Bool

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var summary: BodyAgeSummary {
        BodyAgeDemo.summary(UserDefaults.standard.string(forKey: BodyAgeDemo.stateKey) ?? "younger")
    }

    var body: some View {
        if tileOnly {
            ScrollView {
                let columns = Array(repeating: GridItem(.flexible(), spacing: 12, alignment: .top),
                                    count: dynamicTypeSize.isAccessibilitySize ? 1 : 2)
                LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
                    BodyAgeTileView(summary: summary)
                }
                .padding()
            }
            .navigationTitle(BodyAgeCopy.title)
        } else {
            BodyAgeDetailView(summary: summary)
        }
    }
}
#endif
