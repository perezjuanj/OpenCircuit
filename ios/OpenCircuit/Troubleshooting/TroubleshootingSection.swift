import SwiftUI

/// Decision 119a (#467): the Troubleshooting section at the bottom of the device screen that lists
/// Diagnostics (the ring's Device Info and the strap's screen). One row: Reset sync state (119b).
///
/// The second row of 119a, "Erase local data and start over" (119c-e), is not offered: on this build
/// an erase that leaves a fresh-install state would fetch and write pre-erase history again, which
/// 119d forbids. See the sync-reset report.
struct TroubleshootingSection: View {
    var reset: SyncStateReset = .live
    @State private var outcome: SyncStateReset.Outcome?

    var body: some View {
        Section {
            Button("Reset sync state") { outcome = reset.run() }
            if let outcome {
                Text(Self.message(for: outcome))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Troubleshooting")
        } footer: {
            Text("If syncing seems stuck, this clears the short waits and flags that decide when the next sync runs. Your data, your settings and what's already in Apple Health stay as they are.")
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
