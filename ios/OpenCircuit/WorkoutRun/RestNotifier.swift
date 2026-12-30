// The one "Rest is over" notification of a run (#504, decision 132i): scheduled when a rest starts at
// the rest's end, moved when the rest changes, cancelled on skip, pause, end or undo (the pure plan is
// `RestNotificationPlan` in the Kit). Permission is asked at most once, on the first Start of a saved
// workout and only when it was never asked; without it everything else works and nothing is scheduled.
// While the run screen is in front the app doesn't show it (`AppDelegate.willPresent`).

import Foundation
import UserNotifications

@MainActor
protocol RestNotifying: AnyObject {
    /// Asks for permission when it was never asked. Never asks twice.
    func askOnceIfNeverAsked() async
    /// Replaces the pending rest notification with one at `date`.
    func schedule(at date: Date, title: String, body: String)
    func cancel()
}

/// The identifier `AppDelegate.willPresent` recognises.
enum RestNotification {
    static let identifier = "workout.run.restOver" // i18n: machine
    /// True while the run screen is on screen: the notification isn't shown then (132i).
    @MainActor static var runScreenInFront = false
}

@MainActor
final class SystemRestNotifier: RestNotifying {
    /// The notification center's calls, injected so tests run without the system's.
    struct Center {
        var authorizationStatus: @MainActor () async -> UNAuthorizationStatus
        var requestAuthorization: @MainActor () async -> Void
        var add: @MainActor (UNNotificationRequest) async -> Void
        var remove: @MainActor (String) -> Void

        static func system(_ center: UNUserNotificationCenter = .current()) -> Center {
            Center(authorizationStatus: { await center.notificationSettings().authorizationStatus },
                   requestAuthorization: { _ = try? await center.requestAuthorization(options: [.alert, .sound]) },
                   add: { try? await center.add($0) },
                   remove: { id in
                       center.removePendingNotificationRequests(withIdentifiers: [id])
                       center.removeDeliveredNotifications(withIdentifiers: [id])
                   })
        }
    }

    private let center: Center
    private let now: () -> Date
    private var asking = false
    /// Bumped by every schedule and cancel, so a schedule still checking permission when a cancel
    /// came never adds its notification afterwards.
    private var generation = 0

    init(center: Center = .system(), now: @escaping () -> Date = Date.init) {
        self.center = center
        self.now = now
    }

    func askOnceIfNeverAsked() async {
        guard !asking else { return }
        asking = true
        defer { asking = false }
        guard await center.authorizationStatus() == .notDetermined else { return }
        await center.requestAuthorization()
    }

    func schedule(at date: Date, title: String, body: String) {
        generation += 1
        let mine = generation
        guard date.timeIntervalSince(now()) > 0.5 else { cancel(); return }
        Task { @MainActor in
            let status = await center.authorizationStatus()
            guard status == .authorized || status == .provisional || status == .ephemeral, mine == generation else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSince(now())), repeats: false)
            // One identifier: adding replaces the pending one, so there is never more than one.
            await center.add(UNNotificationRequest(identifier: RestNotification.identifier, content: content, trigger: trigger))
        }
    }

    func cancel() {
        generation += 1
        center.remove(RestNotification.identifier)
    }
}
