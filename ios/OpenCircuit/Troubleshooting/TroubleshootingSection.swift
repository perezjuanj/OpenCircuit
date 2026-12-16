import SwiftUI
import UIKit

/// Decision 119a (#467): the Troubleshooting section at the bottom of the device screen that lists
/// Diagnostics (the ring's Device Info and the strap's screen; 119g(5) keeps it on both). One row:
/// Reset sync state (119b).
///
/// The second row of 119a, "Erase local data and start over" (119c-e), is not offered: on this build
/// an erase that leaves a fresh-install state would fetch and write pre-erase history again, which
/// 119d forbids (ratified in 119g). See the sync-reset report.
struct TroubleshootingSection: View {
    /// The device whose screen shows the section: the footnote says what the reset does for it (119g(1)).
    let device: ActiveDeviceChoice
    var reset: SyncStateReset = .live
    @State private var outcome: SyncStateReset.Outcome?

    var body: some View {
        Section {
            Button("Reset sync state") {
                let result = reset.run()
                outcome = result
                // 119g(4): the result line appears below the button; VoiceOver hears it too.
                UIAccessibility.post(notification: .announcement, argument: Self.message(for: result))
            }
            if let outcome {
                Text(Self.message(for: outcome))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Troubleshooting")
        } footer: {
            Text(Self.footnote(for: device))
        }
        // A result from an earlier visit says nothing about now.
        .onDisappear { outcome = nil }
    }

    /// Only what is true for `device` (119g(1)). Exhaustive (decision 51e): a new device doesn't
    /// compile until it says what the reset does for it.
    static func footnote(for device: ActiveDeviceChoice) -> String {
        switch device {
        case .helioStrap:
            return String(localized: "If the strap's syncing seems stuck, this clears the note that the strap was busy and the timers that space out its syncs, so they don't hold back the next one. Your data, your settings and what's already in Apple Health stay as they are.")
        case .ringConn:
            return String(localized: "This reset is mainly for the strap. The ring has nothing here for it to clear, so the ring's syncing carries on as before. Your data, your settings and what's already in Apple Health stay as they are.")
        }
    }

    static func message(for outcome: SyncStateReset.Outcome) -> String {
        switch outcome {
        case .done:
            return String(localized: "Sync state reset. The next sync starts as usual.")
        case .blocked(.syncing):
            return String(localized: "Not now: a sync is running. Try again when it finishes.")
        case .blocked(.workout):
            return String(localized: "Not now: a workout is running. Try again when it ends.")
        }
    }
}
