import Foundation
import OpenCircuitKit

/// Decision 120d's `sleep-veto` breadcrumbs (#482): when the night-scoping step's wear or HR gate
/// judged an overnight block (and whether the dense-sleep-vitals exemption kept it), and when the
/// stale-remnant backstop declined a remnant. Counts and clock times only. They go to the metric log,
/// within `SleepVetoBreadcrumb.Budget`, so the activity-log export prints them, and the diagnostics
/// export prints them with the history drains.
enum RingSleepVetoBreadcrumbs {
    static let source = SleepVetoBreadcrumb.source
    static let budgetKey = "sleepVeto.breadcrumbBudget.v1"

    static func record(_ scope: BulkSleep.NightScope, into observability: ObservabilityStore,
                       defaults: UserDefaults = .standard, timeZone: TimeZone = .current, at date: Date = Date()) {
        let lines = SleepVetoBreadcrumb.lines(for: scope, timeZone: timeZone)
        guard !lines.isEmpty else { return }
        var budget = defaults.data(forKey: budgetKey)
            .flatMap { try? JSONDecoder().decode(SleepVetoBreadcrumb.Budget.self, from: $0) }
            ?? SleepVetoBreadcrumb.Budget()
        let before = budget
        for line in lines where budget.admit(line, now: date) {
            observability.recordMetricEvent(source: source, detail: line.detail, at: date)
            ringLog.notice("sleep-veto: \(line.detail, privacy: .public)")
        }
        if budget != before, let data = try? JSONEncoder().encode(budget) {
            defaults.set(data, forKey: budgetKey)
        }
    }
}
