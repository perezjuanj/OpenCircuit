// What the wearable battery widget draws (#465, decision 117), from a stored snapshot and the time it
// is drawn at.
//
// SHARED SOURCE (app + `ScoresWidget` extension): the extension renders these on the home and lock
// screens; the app compiles them for its tests and the DEBUG widget preview. Pure drawing: the levels
// come from the snapshot as the app wrote them, and the only decisions made here are how old a reading
// is (`BatteryWidgetSnapshot.staleAfter`) and whether it is low (`BatteryLevelThreshold`).

import SwiftUI
import WidgetKit

// MARK: - Display model

struct BatteryWidgetRow: Equatable, Identifiable {
    enum Reading: Equatable {
        /// Saved, but no level was ever read. Drawn as a dash with "Not read yet", never as 0 %.
        case unread
        case current
        /// Older than `BatteryWidgetSnapshot.staleAfter` (or stamped in the future): dimmed, with "as of".
        case stale
    }

    let id: String
    let label: String
    let percent: Int?
    let readAt: Date?
    let reading: Reading
    /// Known only for a current reading: a stale one doesn't claim the device is still charging.
    let charging: Bool
    /// At or under the low line, and the reading wasn't taken on the charger (same rule as Today's pill).
    let isLow: Bool
    /// "As of 9:41"; nil while unread.
    let asOf: String?
    /// The reading time alone ("9:41"), for the rows with no room for "As of"; nil while unread.
    let readTime: String?
    /// The lock-screen circle's mark under a stale entry: the time when read today, else the date ("Mar 7"),
    /// so a reading days old never reads as this morning's. Nil while unread.
    let staleMark: String?
    let spoken: String

    var isDimmed: Bool { reading == .stale }
}

struct BatteryWidgetDisplay: Equatable {
    enum State: Equatable {
        /// No readable snapshot: the app hasn't written one.
        case notWritten
        /// A snapshot with no saved wearable.
        case noDevices
        case devices
    }

    let state: State
    let rows: [BatteryWidgetRow]

    static let notWrittenText = String(localized: "batteryWidget.notWritten", defaultValue: "Open the app", comment: "Battery widget: no data has been written yet")
    static let noDevicesText = String(localized: "batteryWidget.noDevices", defaultValue: "No wearable saved", comment: "Battery widget: no wearable is saved in the app")
    static let notReadText = String(localized: "batteryWidget.notRead", defaultValue: "Not read yet", comment: "Battery widget: the wearable is saved but its battery level hasn't been read")
    static let title = String(localized: "batteryWidget.title", defaultValue: "Battery", comment: "Battery widget: the small widget's heading")

    /// "76%", in the phone's locale.
    static func percentText(_ percent: Int) -> String {
        (Double(percent) * 0.01).formatted(.percent.precision(.fractionLength(0)))
    }

    /// The first device with a level, else the first. No view draws from it since decision 117f (the circle
    /// uses `shownRows(.circular)`); kept for the round-a test that pins it.
    var primary: BatteryWidgetRow? { rows.first { $0.percent != nil } ?? rows.first }

    enum Layout { case small, rectangular, circular }

    static let circularMaxDevices = 2
    static let rectangularMaxDevices = 3

    /// The rows a family draws. The lock-screen circle fits two: with more saved, the two most recently
    /// read (a never-read device ranks last), kept in the snapshot's order.
    func shownRows(_ layout: Layout) -> [BatteryWidgetRow] {
        switch layout {
        case .small:       return rows
        case .rectangular: return Array(rows.prefix(Self.rectangularMaxDevices))
        case .circular:
            let newest = rows.enumerated().sorted { lhs, rhs in
                switch (lhs.element.readAt, rhs.element.readAt) {
                case let (a?, b?): return a != b ? a > b : lhs.offset < rhs.offset
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil):   return lhs.offset < rhs.offset
                }
            }.prefix(Self.circularMaxDevices).map(\.offset)
            return rows.enumerated().filter { newest.contains($0.offset) }.map(\.element)
        }
    }

    /// The level the battery glyph is filled to: nil for a device never read, so no view can draw an empty
    /// (0 %) battery for an unknown level.
    static func glyphPercent(_ row: BatteryWidgetRow) -> Int? { row.percent }

    /// The level text every view draws: "76%", or a dash for a device never read. Never "0%" for unknown.
    static func levelText(_ row: BatteryWidgetRow) -> String {
        guard let percent = row.percent else { return TodayScoresWords.missing }
        return percentText(percent)
    }

    static func make(_ snapshot: BatteryWidgetSnapshot?, now: Date, calendar: Calendar = .current,
                     locale: Locale = .current) -> BatteryWidgetDisplay {
        guard let snapshot else { return BatteryWidgetDisplay(state: .notWritten, rows: []) }
        guard !snapshot.devices.isEmpty else { return BatteryWidgetDisplay(state: .noDevices, rows: []) }
        return BatteryWidgetDisplay(state: .devices,
                                    rows: snapshot.devices.map { row($0, now: now, calendar: calendar, locale: locale) })
    }

    /// Whether a reading taken at `readAt` is stale at `now`. A future stamp (a clock change) is no
    /// proof of freshness: it counts as stale.
    static func isStale(readAt: Date, now: Date) -> Bool {
        let age = now.timeIntervalSince(readAt)
        return age > BatteryWidgetSnapshot.staleAfter || age < -5 * 60
    }

    /// When the widget must redraw on its own: as each reading turns stale.
    static func changeDates(_ snapshot: BatteryWidgetSnapshot, after now: Date) -> [Date] {
        snapshot.devices.compactMap { $0.readAt?.addingTimeInterval(BatteryWidgetSnapshot.staleAfter) }
            .filter { $0 > now }.sorted()
    }

    private static func row(_ device: BatteryWidgetSnapshot.Device, now: Date, calendar: Calendar,
                            locale: Locale) -> BatteryWidgetRow {
        let label = device.family.label
        guard let percent = device.percent, let readAt = device.readAt else {
            return BatteryWidgetRow(id: device.id, label: label, percent: nil, readAt: nil, reading: .unread, charging: false,
                                    isLow: false, asOf: nil, readTime: nil, staleMark: nil, spoken: "\(label), \(notReadText)")
        }
        let stale = isStale(readAt: readAt, now: now)
        let charging = !stale && device.charging == true
        // Low is never drawn for a reading taken on the charger, stale or not.
        let low = BatteryLevelThreshold.isLow(percent: percent, charging: device.charging == true)
        let asOf = asOfText(readAt, now: now, calendar: calendar, locale: locale)
        var parts = [label, String(localized: "batteryWidget.spoken.percent", defaultValue: "battery \(percent) percent", comment: "VoiceOver, battery widget row")]
        if charging { parts.append(String(localized: "batteryWidget.spoken.charging", defaultValue: "charging", comment: "VoiceOver, battery widget row")) }
        if low { parts.append(String(localized: "batteryWidget.spoken.low", defaultValue: "low", comment: "VoiceOver, battery widget row: the level is at or under the low line")) }
        parts.append(asOf)
        return BatteryWidgetRow(id: device.id, label: label, percent: percent, readAt: readAt,
                                reading: stale ? .stale : .current, charging: charging, isLow: low,
                                asOf: asOf, readTime: timeText(readAt, calendar: calendar, locale: locale),
                                staleMark: staleMarkText(readAt, now: now, calendar: calendar, locale: locale),
                                spoken: parts.joined(separator: ", "))
    }

    private static func staleMarkText(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        guard !calendar.isDate(date, inSameDayAs: now) else { return timeText(date, calendar: calendar, locale: locale) }
        var style = Date.FormatStyle().month(.abbreviated).day()
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return date.formatted(style)
    }

    private static func timeText(_ date: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return date.formatted(style)
    }

    private static func asOfText(_ date: Date, now: Date, calendar: Calendar, locale: Locale) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        if !calendar.isDate(date, inSameDayAs: now) {
            style = Date.FormatStyle(date: .abbreviated, time: .shortened)
        }
        style.calendar = calendar
        style.timeZone = calendar.timeZone
        style.locale = locale
        return String(localized: "As of \(date.formatted(style))")
    }
}

// MARK: - The glyph

/// Keyline's battery outline with the level drawn inside it. The outline is the unmodified Keyline
/// glyph (the `Keyline/battery` image set in both targets' asset catalogs); only the fill bar is ours
/// (inside its 24-unit body: x 4.5–15.5, y 8.5–15.5). Shared by Today's device pill and the widget.
struct BatteryLevelGlyph: View {
    let percent: Int
    var fill: Color = Color(.label)
    var size: CGFloat = 22

    @ScaledMetric(relativeTo: .subheadline) private var scale: CGFloat = 1

    var body: some View {
        let side = size * scale
        let unit = side / 24
        let level = CGFloat(min(max(percent, 0), 100)) * 0.01
        ZStack(alignment: .topLeading) {
            Image("Keyline/battery").resizable().renderingMode(.template).scaledToFit()
                .frame(width: side, height: side)
                .foregroundStyle(Color(.secondaryLabel))
            if level > 0 {
                RoundedRectangle(cornerRadius: unit * 1.2)
                    .fill(fill)
                    .frame(width: max(unit * 1.5, unit * 11 * level), height: unit * 7)
                    .offset(x: unit * 4.5, y: unit * 8.5)
                    .widgetAccentable()
            }
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

// MARK: - Views

private enum BatteryWidgetStyle {
    static func fill(_ row: BatteryWidgetRow) -> Color {
        if row.charging { return .green }
        if row.isLow { return .red }
        return Color(.label)
    }
}

private struct KeylineMark: View {
    let name: String
    let size: CGFloat
    var body: some View {
        Image("Keyline/\(name)").resizable().renderingMode(.template).scaledToFit()
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Glyph, "76%" (or a dash while unread), then the plug when charging and an alert mark when low. The
/// marks are shapes, not colours, so they survive the lock screen's monochrome and vibrant rendering.
private struct BatteryWidgetLevel: View {
    let row: BatteryWidgetRow
    var fontSize: CGFloat = 15
    var glyphSize: CGFloat = 22
    var showsGlyph = true

    var body: some View {
        HStack(spacing: 3) {
            if let percent = BatteryWidgetDisplay.glyphPercent(row) {
                if showsGlyph {
                    BatteryLevelGlyph(percent: percent, fill: BatteryWidgetStyle.fill(row), size: glyphSize)
                }
                Text(BatteryWidgetDisplay.levelText(row))
                    .font(.system(size: fontSize, weight: .semibold).monospacedDigit())
                    .foregroundStyle(row.isLow ? AnyShapeStyle(Color.red) : AnyShapeStyle(.primary))
                    .lineLimit(1).minimumScaleFactor(0.7)
                    // The level is what the widget is for: it keeps its width before the glyph or the label do.
                    .layoutPriority(2)
                if row.charging { KeylineMark(name: "plug", size: fontSize * 0.8).foregroundStyle(.green) }
                if row.isLow { KeylineMark(name: "circle-alert", size: fontSize * 0.8).foregroundStyle(.red) }
            } else {
                Text(BatteryWidgetDisplay.levelText(row))
                    .font(.system(size: fontSize, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }
}

/// The text shown where a state has no rows.
private struct BatteryWidgetEmpty: View {
    let display: BatteryWidgetDisplay
    var compact = false

    var body: some View {
        let text = display.state == .noDevices ? BatteryWidgetDisplay.noDevicesText : BatteryWidgetDisplay.notWrittenText
        VStack(spacing: 4) {
            KeylineMark(name: "battery", size: compact ? 16 : 24).foregroundStyle(.tertiary)
            Text(text)
                .font(.system(size: compact ? 10 : 12, weight: .medium))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2).minimumScaleFactor(0.7)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }
}

/// Home screen, small: every saved wearable as a row (family, level, "as of"). One tap target: Today.
struct BatteryWidgetSmallView: View {
    let display: BatteryWidgetDisplay

    var body: some View {
        Group {
            if display.rows.isEmpty {
                BatteryWidgetEmpty(display: display)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(BatteryWidgetDisplay.title.uppercased())
                        .font(.system(size: 10, weight: .semibold)).tracking(0.4)
                        .foregroundStyle(.secondary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                    ForEach(display.shownRows(.small)) { row in
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(row.label)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1).minimumScaleFactor(0.7)
                                Spacer(minLength: 0)
                                BatteryWidgetLevel(row: row, fontSize: 14, glyphSize: 18).layoutPriority(1)
                            }
                            Text(row.asOf ?? BatteryWidgetDisplay.notReadText)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1).minimumScaleFactor(0.7)
                        }
                        .opacity(row.isDimmed ? 0.55 : 1)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(row.spoken)
                    }
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .widgetURL(ScoresQuickLink.url(.today))
    }
}

/// Lock screen, rectangular: a line per device (family, reading time, level). A current reading shows
/// its time; a stale one shows "As of <time>". No battery glyph: the level is text.
struct BatteryWidgetRectangularView: View {
    let display: BatteryWidgetDisplay

    var body: some View {
        Group {
            if display.rows.isEmpty {
                BatteryWidgetEmpty(display: display, compact: true)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(display.shownRows(.rectangular)) { row in
                        HStack(spacing: 4) {
                            Text(row.label)
                                .font(.system(size: 12, weight: .semibold))
                                .lineLimit(1).minimumScaleFactor(0.6)
                            Spacer(minLength: 0)
                            if row.isDimmed, let asOf = row.asOf {
                                Text(asOf).font(.system(size: 9)).lineLimit(1).minimumScaleFactor(0.6)
                            } else if let time = row.readTime {
                                Text(time).font(.system(size: 9)).foregroundStyle(.secondary)
                                    .lineLimit(1).minimumScaleFactor(0.6)
                            }
                            // No glyph here: the time and the plug or alert mark need the room, and the level text carries the level.
                            BatteryWidgetLevel(row: row, fontSize: 13, glyphSize: 14, showsGlyph: false)
                        }
                        .opacity(row.isDimmed ? 0.6 : 1)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(row.spoken)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            }
        }
        .widgetURL(ScoresQuickLink.url(.today))
    }
}

/// Lock screen, circular: up to two devices, each "R 76%" (family initial and level, a dash while
/// unread). Charging is a plug, low an alert mark, stale is dimmed with its time under it.
struct BatteryWidgetCircularView: View {
    let display: BatteryWidgetDisplay

    var body: some View {
        Group {
            let rows = display.shownRows(.circular)
            if rows.isEmpty {
                BatteryWidgetEmpty(display: display, compact: true)
            } else {
                VStack(spacing: 2) {
                    ForEach(rows) { row in
                        VStack(spacing: 0) {
                            HStack(spacing: 2) {
                                Text(String(row.label.prefix(1)))
                                    .font(.system(size: 10, weight: .bold))
                                Text(BatteryWidgetDisplay.levelText(row))
                                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
                                    .lineLimit(1).minimumScaleFactor(0.5)
                                if row.charging { KeylineMark(name: "plug", size: 9) }
                                if row.isLow { KeylineMark(name: "circle-alert", size: 9) }
                            }
                            if row.isDimmed, let time = row.staleMark {
                                Text(time).font(.system(size: 7))
                                    .lineLimit(1).minimumScaleFactor(0.5)
                            }
                        }
                        .opacity(row.isDimmed ? 0.55 : 1)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(row.spoken)
                    }
                }
                .padding(.horizontal, 6)
            }
        }
        .widgetURL(ScoresQuickLink.url(.today))
    }
}
