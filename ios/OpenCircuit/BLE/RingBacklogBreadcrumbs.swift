import Foundation
import OpenCircuitKit

/// Decision 103d's `backlog:` breadcrumbs: when `SleepBacklogDriver` kept asking a ring that trickles
/// a lagging night out (`continue …`), pulled a pending backlog before an open (`pull …`), and when
/// the pending state was set or cleared (`set lag=…m reason=…`, `clear lag=…m reason=…`). Times and
/// counts only. They go to the metric log, so the activity-log export prints them, and the
/// diagnostics export prints them with the history drains.
enum RingBacklogBreadcrumbs {
    static let source = "backlog"

    static func record(_ detail: String, into observability: ObservabilityStore, at date: Date = Date()) {
        observability.recordMetricEvent(source: source, detail: detail, at: date)
        ringLog.notice("backlog: \(detail, privacy: .public)")
    }
}
