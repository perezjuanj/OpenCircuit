// Decision 125e (#226): a strap workout record kept while the phone was locked is announced later.
//
// `StrapDetectedWorkouts.reconcile` is fail-closed (decision 91h): with the phone locked the Apple Health
// read returns nil, and nothing is announced. Before 125 nothing asked again, so a record a background
// sync kept overnight never got its notification. Now the inbox is asked again (`reaskIfOwed`, which
// does nothing unless a kept record is still due its notification) when the phone's protected data
// becomes available, when the app comes to the front, and at the end of each background run's task,
// after its alert passes (`StrapRunFollowUp`, 125l). It stays fail-closed, never announces twice and
// never after 24 h: all of that is `reconcile`'s and `HelioStrapWorkoutAnnouncement`'s, unchanged.

import Foundation
import UIKit

@MainActor
final class StrapWorkoutAnnounceReask {
    static let shared = StrapWorkoutAnnounceReask()

    private let strapChosen: @MainActor () -> Bool
    private let inbox: @MainActor () -> StrapDetectedWorkouts
    private var observers: [NSObjectProtocol] = []
    /// The last ask the notifications started, so a test can wait for it.
    private(set) var lastAsk: Task<Void, Never>?

    /// With the ring chosen nothing is asked and the strap's inbox is never constructed.
    init(strapChosen: @escaping @MainActor () -> Bool = { ActiveDeviceChoiceStore.persisted() == .helioStrap },
         inbox: @escaping @MainActor () -> StrapDetectedWorkouts = { StrapDetectedWorkouts.shared }) {
        self.strapChosen = strapChosen
        self.inbox = inbox
    }

    /// Once, at launch: the two moments the app itself is told about.
    func install(center: NotificationCenter = .default) {
        guard observers.isEmpty else { return }
        for name in [UIApplication.protectedDataDidBecomeAvailableNotification, UIApplication.didBecomeActiveNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.askSoon() }
            })
        }
    }

    @discardableResult
    func askSoon() -> Task<Void, Never> {
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.ask()
        }
        lastAsk = task
        return task
    }

    func ask() async {
        guard strapChosen() else { return }
        await inbox().reaskIfOwed()
    }
}

/// Decisions 125k, 125l: what follows a strap background run in its task (the BGTask handler, a
/// catch-up's `afterRun`, the Sleep Focus run). The alert passes come first, and only when the run allows
/// them (`HelioBackgroundRun.allowsAlertPasses`: not after an expiry, during the walk included, nor for a
/// coalesced task) and the task hasn't ended. Then, never before them and never in an ended task, the
/// announcement re-ask (125e), so it can't eat the time the passes were left (`afterRunReserve`).
enum StrapRunFollowUp {
    @MainActor
    static func perform(_ run: HelioBackgroundRun, taskEnded: @MainActor () -> Bool,
                        alertPasses: @MainActor (HelioBackgroundRun) async -> Void,
                        reask: @MainActor () async -> Void) async {
        if run.allowsAlertPasses, !taskEnded() { await alertPasses(run) }
        guard !run.taskEndedInWalk, !taskEnded() else { return }
        await reask()
    }
}
