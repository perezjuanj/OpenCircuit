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
    private let center: UNUserNotificationCenter
    private var asking = false

    init(center: UNUserNotificationCenter = .current()) {
        self.center = center
    }

    func askOnceIfNeverAsked() async {
        guard !asking else { return }
        asking = true
        defer { asking = false }
        let status = await center.notificationSettings().authorizationStatus
        guard status == .notDetermined else { return }
        _ = try? await center.requestAuthorization(options: [.alert, .sound])
    }

    func schedule(at date: Date, title: String, body: String) {
        let seconds = date.timeIntervalSinceNow
        guard seconds > 0.5 else { cancel(); return }
        let center = center
        Task {
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional || status == .ephemeral else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, date.timeIntervalSinceNow), repeats: false)
            // One identifier: adding replaces the pending one, so there is never more than one.
            try? await center.add(UNNotificationRequest(identifier: RestNotification.identifier, content: content, trigger: trigger))
        }
    }

    func cancel() {
        center.removePendingNotificationRequests(withIdentifiers: [RestNotification.identifier])
        center.removeDeliveredNotifications(withIdentifiers: [RestNotification.identifier])
    }
}
