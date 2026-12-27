import Foundation
import UIKit

/// Decision 126g (#498): what happened to a night's owed clean, for a diagnostics bundle.
enum NightHealthCleanEvent: Equatable {
    /// The delete after a night's write threw; the clean is owed. `replaced`: it took the place of the
    /// same night's earlier owed clean.
    case owed(errorDomain: String, errorCode: Int, replaced: Bool, nightsOwed: Int)
    /// A retry's delete succeeded after `failedRetries` retries that threw.
    case doneOnRetry(failedRetries: Int, nightsOwed: Int)
    /// The night's next write cleaned the span (its delete succeeded).
    case doneByRewrite(nightsOwed: Int)
    /// Dropped unfinished: `expired` after 14 days, `overLimit` to keep the list bounded.
    case dropped(expired: Int, overLimit: Int, nightsOwed: Int)
}

/// Decision 126g: one budgeted line when a night's clean becomes owed (the HealthKit error's domain and
/// code, and whether protected data was available) and one when it is done or dropped. Counts, codes and
/// the number of nights owed only: no time, no health value, no identifier. Recorded under the
/// `sleep-sync` source, which both diagnostics bundles already print (background scheduling section).
@MainActor
struct NightHealthCleanBreadcrumbs {
    static let source = "sleep-sync"
    static let budgetKey = "sleep.mirror.owedCleanBreadcrumbBudget.v1"

    var defaults: UserDefaults = .standard
    var observability = ObservabilityStore()
    /// Whether the phone's protected data (and so the Health store) was readable when the line was made.
    var protectedDataAvailable: @MainActor () -> Bool = { UIApplication.shared.isProtectedDataAvailable }
    var now: @MainActor () -> Date = { Date() }

    func record(_ event: NightHealthCleanEvent) {
        let at = now()
        var budget = defaults.data(forKey: Self.budgetKey)
            .flatMap { try? JSONDecoder().decode(NightHealthCleanBreadcrumbBudget.self, from: $0) }
            ?? NightHealthCleanBreadcrumbBudget()
        if let suffix = budget.admit(now: at) {
            observability.recordMetricEvent(source: Self.source,
                                            detail: Self.text(event, protectedData: protectedDataAvailable()) + suffix, at: at)
        }
        if let data = try? JSONEncoder().encode(budget) { defaults.set(data, forKey: Self.budgetKey) }
    }

    nonisolated static func text(_ event: NightHealthCleanEvent, protectedData: Bool) -> String {
        let data = "protected data \(protectedData ? "available" : "unavailable")"
        switch event {
        case let .owed(domain, code, replaced, owed):
            return "night health clean owed: the old copy's delete failed (\(domain) \(code)), \(data)"
                + (replaced ? ", replaced the night's earlier owed clean" : "") + "; \(owed) night(s) owed"
        case let .doneOnRetry(failed, owed):
            return "night health clean done on retry after \(failed) failed retr\(failed == 1 ? "y" : "ies"), \(data); \(owed) night(s) owed"
        case let .doneByRewrite(owed):
            return "night health clean done by the night's next write, \(data); \(owed) night(s) owed"
        case let .dropped(expired, overLimit, owed):
            return "night health clean dropped unfinished: \(expired) after 14 days, \(overLimit) over the list bound, \(data); \(owed) night(s) owed"
        }
    }
}

/// At most `linesPerWindow` lines per 12-hour window; lines over it are counted and the count is added
/// to the next window's first line.
struct NightHealthCleanBreadcrumbBudget: Codable, Equatable {
    static let window: TimeInterval = 12 * 3600
    static let linesPerWindow = 8

    var windowStart: Date?
    var used = 0
    var suppressed = 0

    /// The suffix to add to the line when it may be recorded now, nil when this window's budget is spent.
    mutating func admit(now: Date) -> String? {
        if let start = windowStart, now >= start, now.timeIntervalSince(start) < Self.window {
            guard used < Self.linesPerWindow else {
                suppressed += 1
                return nil
            }
        } else {
            windowStart = now
            used = 0
        }
        used += 1
        var suffix = ""
        if suppressed > 0 {
            suffix = " [\(suppressed) line(s) over budget earlier]"
            suppressed = 0
        }
        return suffix
    }
}
