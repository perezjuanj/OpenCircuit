import SwiftUI

// The wearable's link and battery as one small pill in Today's top bar, next to Edit. A tap opens the
// full connection card (the ring's or the strap's) in a popover. The card itself stays on the Today
// list only while it has something to act on or read (`TodayDeviceCard`); a healthy, connected
// wearable is just the pill. Nothing the card held is lost: every line, button and notice is still
// in it, one tap away, and pull-to-refresh still syncs.

/// What the pill shows. Built from the active device's live state by `ContentView`; pure, so tests pin it.
struct TodayDeviceSummary: Equatable {
    enum Link: Equatable { case up, working, down }

    var device: ActiveDeviceChoice
    var link: Link
    var battery: Int?
    var charging = false
    var batteryStale = false
    /// A sync, scan, connect or measurement start is running: the pill shows a small spinner.
    var busy = false
    /// The full card is on the Today list because something needs the user (`TodayDeviceCard`).
    var needsAttention = false

    /// Same threshold as the ring card's red battery (≤ 20 %), never while charging.
    var isLow: Bool { !charging && (battery.map { $0 <= 20 } ?? false) }

    var linkPhrase: String {
        switch link {
        case .up: return String(localized: "todayPill.link.up", defaultValue: "connected", comment: "VoiceOver, Today's device pill: the wearable's link is up")
        case .working: return String(localized: "todayPill.link.working", defaultValue: "connecting", comment: "VoiceOver, Today's device pill: connecting or syncing")
        case .down: return String(localized: "todayPill.link.down", defaultValue: "not connected", comment: "VoiceOver, Today's device pill: no link")
        }
    }

    /// VoiceOver reads the pill as a list: device, link, battery, charging, attention.
    var accessibilityLabel: String {
        var parts = [device.displayName, linkPhrase]
        if let battery {
            parts.append(String(localized: "todayPill.battery", defaultValue: "battery \(String(battery)) percent", comment: "VoiceOver, Today's device pill"))
        }
        if charging { parts.append(String(localized: "todayPill.charging", defaultValue: "charging", comment: "VoiceOver, Today's device pill")) }
        if needsAttention { parts.append(String(localized: "todayPill.attention", defaultValue: "needs attention", comment: "VoiceOver, Today's device pill: the connection card below has something to act on")) }
        return parts.joined(separator: ", ")
    }

    static let accessibilityHint = String(localized: "todayPill.hint", defaultValue: "Shows the connection, battery and sync details", comment: "VoiceOver hint for Today's device pill")
}

/// When the full connection card stays on the Today list. A healthy link, or one that is only
/// connecting or syncing, is the pill alone; anything the user has to act on or should read keeps
/// the card inline, exactly as before.
enum TodayDeviceCard {
    /// The ring's link in the pill's terms. A reconnect that has stalled is down, not "working".
    static func ringLink(_ state: RingScanner.State, reconnectStalled: Bool) -> TodayDeviceSummary.Link {
        switch state {
        case .connected: return .up
        case .connecting: return reconnectStalled ? .down : .working
        case .scanning: return .working
        case .idle, .noRingFound, .poweredOff, .unauthorized: return .down
        }
    }

    /// Ring: inline unless connected and quiet, or quietly reconnecting a saved ring. A scan stays
    /// inline (its ring picker and Cancel live there), and so do the not-streaming, failed-measure
    /// and recorder-stall notices.
    static func ringInline(_ state: RingScanner.State, reconnectStalled: Bool, notStreaming: Bool,
                           measureFailed: Bool, recorderStalled: Bool) -> Bool {
        switch state {
        case .connected: return notStreaming || measureFailed || recorderStalled
        case .connecting: return reconnectStalled
        case .scanning, .idle, .noRingFound, .poweredOff, .unauthorized: return true
        }
    }

    /// The strap's link in the pill's terms (one mapping, from `HelioStatus`).
    static func strapLink(_ kind: HelioStatus.Kind) -> TodayDeviceSummary.Link {
        switch kind {
        case .ready, .syncing: return .up
        case .searching, .connecting, .authenticating, .settingUp: return .working
        case .bluetoothOff, .bluetoothDenied, .notSetUp, .keyNeeded, .notFound, .keyRejected,
             .strapBusy, .unsupported, .disconnected: return .down
        }
    }

    /// Strap: inline for every state with an action or a problem (set up, add the key, try again,
    /// Bluetooth, busy, unsupported) and whenever the strap reports it isn't recording everything.
    static func strapInline(_ kind: HelioStatus.Kind, hasRecordingWarnings: Bool) -> Bool {
        hasRecordingWarnings || strapLink(kind) == .down
    }
}

/// The pill: "76%" and a Keyline battery filled to the level, a spinner while busy, and a small dot
/// when the card below needs the user. No battery reading yet: the Bluetooth glyph instead.
struct TodayDevicePill: View {
    let summary: TodayDeviceSummary

    /// Neutral like the status bar's battery (the toolbar's accent tint would wash it blue).
    private var tint: Color {
        if summary.charging { return .green }
        if summary.isLow { return .red }
        return Color(.label)
    }

    var body: some View {
        HStack(spacing: 5) {
            if summary.busy {
                ProgressView().controlSize(.mini)
            }
            if let pct = summary.battery {
                Text((Double(pct) / 100).formatted(.percent.precision(.fractionLength(0))))
                    .font(.subheadline.weight(.medium).monospacedDigit())
                    .foregroundStyle(summary.isLow ? Color.red : Color(.secondaryLabel))
                BatteryLevelGlyph(percent: pct, fill: tint, size: 22)
                if summary.charging {
                    KeylineGlyph(.plug, size: 12).foregroundStyle(.green)
                }
            } else {
                KeylineGlyph(.bluetooth, size: 16)
                    .foregroundStyle(summary.link == .up ? Color(.secondaryLabel) : Color(.tertiaryLabel))
            }
        }
        .opacity(summary.batteryStale || summary.link == .down ? 0.55 : 1)
        .overlay(alignment: .topTrailing) {
            if summary.needsAttention {
                Circle().fill(.orange).frame(width: 7, height: 7).offset(x: 4, y: -3)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary.accessibilityLabel)
        .accessibilityHint(TodayDeviceSummary.accessibilityHint)
    }
}

/// Keyline's battery outline with the level drawn inside it. The outline is the unmodified Keyline
/// glyph; only the fill bar is ours (inside its 24-unit body: x 4.5–15.5, y 8.5–15.5).
struct BatteryLevelGlyph: View {
    let percent: Int
    var fill: Color = Color(.label)
    var size: CGFloat = 22

    @ScaledMetric(relativeTo: .subheadline) private var scale: CGFloat = 1

    var body: some View {
        let side = size * scale
        let unit = side / 24
        let level = CGFloat(min(max(percent, 0), 100)) / 100
        ZStack(alignment: .topLeading) {
            KeylineGlyph(.battery, size: size).foregroundStyle(Color(.secondaryLabel))
            if level > 0 {
                RoundedRectangle(cornerRadius: unit * 1.2)
                    .fill(fill)
                    .frame(width: max(unit * 1.5, unit * 11 * level), height: unit * 7)
                    .offset(x: unit * 4.5, y: unit * 8.5)
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}
