import Foundation
import OpenCircuitKit

/// Decision 111d's `stream-watchdog:` breadcrumb: one per connection that reached the first-frame
/// timeout, with the outcome word only (`probe-answered`, `still-silent`, `suppressed-activity`).
/// It goes to the metric log, so the activity-log export prints it, and the diagnostics export
/// prints it with the history drains (`DiagnosticsReport.historyDrainSection`).
enum RingStreamWatchdogBreadcrumbs {
    static let source = RingStreamWatchdog.breadcrumbSource

    static func record(_ outcome: RingStreamWatchdog.Outcome, into observability: ObservabilityStore, at date: Date = Date()) {
        observability.recordMetricEvent(source: source, detail: RingStreamWatchdog.breadcrumb(outcome), at: date)
        ringLog.notice("stream-watchdog: \(RingStreamWatchdog.breadcrumb(outcome), privacy: .public)")
    }
}
