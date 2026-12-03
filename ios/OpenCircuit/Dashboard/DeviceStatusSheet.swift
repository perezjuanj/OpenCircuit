import SwiftUI

/// The Device sheet (decision 108b): opens from the chip and renders the chosen device's EXISTING
/// connection card unchanged, so nothing the card showed is lost (battery details, time to empty or
/// full, case battery, measuring status, hints, Sync now, live heart rate, the device picker).
struct DeviceStatusSheet<Card: View>: View {
    let deviceName: String
    /// The last-synced line and Sync now, for a device whose card has none of its own.
    var sync: Sync?
    @ViewBuilder let card: () -> Card
    @Environment(\.dismiss) private var dismiss

    struct Sync {
        var lastSyncAt: Date?
        var syncing: Bool
        var canSync: Bool
        var onSync: () -> Void
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(deviceName)
                        .font(.subheadline).foregroundStyle(.secondary)
                    card()
                    if let sync { syncRow(sync) }
                }
                .padding(16)
            }
            .background(Theme.pageBackground)
            .navigationTitle(DeviceChipCopy.sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(DeviceChipCopy.done) { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func syncRow(_ sync: Sync) -> some View {
        OCCard {
            HStack {
                if let last = sync.lastSyncAt {
                    Text(DeviceChipCopy.lastSynced(last.formatted(.relative(presentation: .named))))
                } else {
                    Text(DeviceChipCopy.lastSyncedNever)
                }
                Spacer()
                Button(sync.syncing ? DeviceChipCopy.syncing : DeviceChipCopy.syncNow, action: sync.onSync)
                    .buttonStyle(.bordered)
                    .disabled(!sync.canSync || sync.syncing)
            }
            .font(.caption).foregroundStyle(.secondary)
        }
    }
}
