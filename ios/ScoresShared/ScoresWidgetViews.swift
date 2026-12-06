// What the Today scores widget draws (#398), from a stored snapshot and the time it is drawn at.
//
// SHARED SOURCE (app + `ScoresWidget` extension): the extension renders these on the home and lock
// screens; the app compiles them only for its DEBUG widget preview screen. Pure drawing: the numbers
// and words come from the snapshot as the app wrote them, and the only decision made here is how old
// the snapshot is (`ScoresWidgetFreshness`).

import SwiftUI
import WidgetKit

// MARK: - Display model

struct ScoresWidgetDial: Equatable, Identifiable {
    enum Kind: String, CaseIterable { case sleep, recovery, strain }

    let kind: Kind
    let label: String
    /// The centre text: the snapshot's value, else the card's dash. Never a 0 for a missing value.
    let value: String
    let fill: Double?
    let status: String
    let tint: ScoresWidgetSnapshot.Tint
    let dashed: Bool
    let spoken: String
    /// Drawn dimmed: the value is today's but older than `ScoresWidgetFreshness.staleAfter`. Set only
    /// by `ScoresWidgetDisplay.make` from `ScoresWidgetDisplay.isDimmed`, so no view decides it.
    var isDimmed = false

    var id: Kind { kind }
    var isMissing: Bool { value == TodayScoresWords.missing }

    var route: ScoresQuickLink.Route {
        switch kind {
        case .sleep:    return .sleep
        case .recovery: return .recovery
        case .strain:   return .strain
        }
    }
}

struct ScoresWidgetDisplay: Equatable {
    let dials: [ScoresWidgetDial]
    let freshness: ScoresWidgetFreshness
    /// "As of 9:41" for a stale snapshot; nil otherwise.
    let asOf: String?

    static let notUpdatedToday = String(localized: "Open to update")
    static let neverWritten = String(localized: "Open the app")

    /// A stale snapshot is drawn dimmed on every size. The home-screen widgets and the rectangular
    /// lock-screen widget also show `asOf`.
    var isDimmed: Bool { freshness == .stale }

    func dial(_ kind: ScoresWidgetDial.Kind) -> ScoresWidgetDial {
        dials.first { $0.kind == kind } ?? dials[0]
    }

    static func make(_ snapshot: ScoresWidgetSnapshot?, now: Date, calendar: Calendar = .current,
                     locale: Locale = .current) -> ScoresWidgetDisplay {
        let freshness = ScoresWidgetFreshness.of(writtenAt: snapshot?.writtenAt, now: now, calendar: calendar)
        guard let snapshot, freshness == .current || freshness == .stale else {
            let reason = freshness == .none ? neverWritten : notUpdatedToday
            return ScoresWidgetDisplay(dials: ScoresWidgetDial.Kind.allCases.map { empty($0, reason: reason) },
                                       freshness: freshness, asOf: nil)
        }
        var asOf: String?
        if freshness == .stale {
            var style = Date.FormatStyle(date: .omitted, time: .shortened)
            style.calendar = calendar
            style.timeZone = calendar.timeZone
            style.locale = locale
            asOf = String(localized: "As of \(snapshot.writtenAt.formatted(style))")
        }
        let dials = [dial(.sleep, snapshot.sleep, asOf: asOf), dial(.recovery, snapshot.recovery, asOf: asOf),
                     dial(.strain, snapshot.strain, asOf: asOf)]
        let display = ScoresWidgetDisplay(dials: dials, freshness: freshness, asOf: asOf)
        return ScoresWidgetDisplay(dials: dials.map { var d = $0; d.isDimmed = display.isDimmed; return d },
                                   freshness: freshness, asOf: asOf)
    }

    /// Widget-specific labels let translations use short forms ("BELAST.", "RECUP.") and keep the
    /// full words on the Today card. `WidgetLabelFitTests` checks the localized label widths.
    static func label(_ kind: ScoresWidgetDial.Kind) -> String {
        switch kind {
        case .sleep:    return String(localized: "widgetDial.sleep", defaultValue: "SLEEP", comment: "Widget dial label; short, the small widget's column is narrow")
        case .recovery: return String(localized: "widgetDial.recovery", defaultValue: "RECOVERY", comment: "Widget dial label; short, the small widget's column is narrow")
        case .strain:   return String(localized: "widgetDial.strain", defaultValue: "STRAIN", comment: "Widget dial label; short, the small widget's column is narrow")
        }
    }

    private static func dial(_ kind: ScoresWidgetDial.Kind, _ d: ScoresWidgetSnapshot.Dial,
                             asOf: String?) -> ScoresWidgetDial {
        ScoresWidgetDial(kind: kind, label: label(kind), value: d.value ?? TodayScoresWords.missing,
                         fill: d.value == nil ? nil : d.fill, status: d.status, tint: d.tint,
                         dashed: d.dashed, spoken: asOf.map { "\(d.spoken) \($0)." } ?? d.spoken)
    }

    private static func empty(_ kind: ScoresWidgetDial.Kind, reason: String) -> ScoresWidgetDial {
        let tint: ScoresWidgetSnapshot.Tint = kind == .sleep ? .sleep : kind == .strain ? .strain : .recoveryNone
        let name = kind == .sleep ? String(localized: "Sleep score") : kind == .recovery ? String(localized: "Recovery") : String(localized: "Strain")
        return ScoresWidgetDial(kind: kind, label: label(kind), value: TodayScoresWords.missing, fill: nil,
                                status: reason, tint: tint, dashed: false,
                                spoken: reason == neverWritten
                                    ? String(localized: "\(name) unavailable. Open OpenCircuit to see today's scores.")
                                    : String(localized: "\(name) unavailable. Not updated today. Open OpenCircuit to update."))
    }
}

// MARK: - Colours

/// The card's colours: Sleep is `Theme.sleep`, Strain `Theme.energy`, Recovery its tier colour (or
/// `Theme.readiness` when there is none). A test resolves these against `Theme` in light and dark.
enum ScoresWidgetPalette {
    static func color(_ tint: ScoresWidgetSnapshot.Tint) -> Color {
        switch tint {
        case .sleep:                    return adaptive((0.42, 0.33, 0.85), (0.62, 0.55, 0.99))
        case .strain:                   return adaptive((0.83, 0.39, 0.08), (0.99, 0.60, 0.30))
        case .recoveryNone:             return adaptive((0.28, 0.34, 0.86), (0.48, 0.55, 1.00))
        case .recoveryExcellent:        return .green
        case .recoveryGood:             return .teal
        case .recoveryNeedsImprovement: return .orange
        }
    }

    private static func adaptive(_ light: (CGFloat, CGFloat, CGFloat), _ dark: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(uiColor: UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0, green: c.1, blue: c.2, alpha: 1)
        })
    }
}

// MARK: - Views

/// One dial: the ring, the value inside it.
struct ScoresWidgetRing: View {
    let dial: ScoresWidgetDial
    let lineWidth: CGFloat
    var showsLabelInside = false

    /// When iOS redacts a locked screen, the arc would still give the score away: draw the track only.
    @Environment(\.redactionReasons) private var redaction

    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.primary.opacity(0.14),
                        style: StrokeStyle(lineWidth: lineWidth, lineCap: .round,
                                           dash: dial.dashed ? [2, lineWidth * 0.55] : []))
            if let fill = dial.fill, fill > 0, !redaction.contains(.privacy) {
                Circle()
                    .trim(from: 0, to: min(fill, 1))
                    .stroke(ScoresWidgetPalette.color(dial.tint),
                            style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .opacity(dial.dashed ? 0.7 : 1)
                    .widgetAccentable()
            }
            VStack(spacing: 0) {
                Text(dial.value)
                    .font(.system(size: 100, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .minimumScaleFactor(0.05)
                    .lineLimit(1)
                    .foregroundStyle(dial.isMissing ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                    // Health scores: iOS may redact them while the phone is locked.
                    .privacySensitive()
                if showsLabelInside {
                    Text(dial.label.prefix(1) + dial.label.dropFirst().lowercased())
                        .font(.system(size: 9, weight: .medium))
                        .lineLimit(1).minimumScaleFactor(0.6)
                        .foregroundStyle(.secondary)
                }
            }
            // With the label inside, keep the text within the square the circle inscribes (side
            // ≈ 0.71 × the diameter), or the label's ends run into the ring.
            .padding(showsLabelInside ? lineWidth * 2.4 : lineWidth * 1.3)
        }
        .padding(lineWidth / 2)
        .opacity(dial.isDimmed ? 0.55 : 1)
    }
}

/// A dial with its label and status underneath, as one column of the card.
private struct ScoresWidgetColumn: View {
    let dial: ScoresWidgetDial
    let ringSize: CGFloat

    var body: some View {
        VStack(spacing: 4) {
            ScoresWidgetRing(dial: dial, lineWidth: 6)
                .frame(width: ringSize, height: ringSize)
            Text(dial.label)
                .font(.system(size: 11, weight: .semibold)).tracking(0.4)
                .foregroundStyle(.secondary)
                .lineLimit(1).minimumScaleFactor(0.7).allowsTightening(true)
            Text(dial.status)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .lineLimit(2).minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
                // Time asleep and the like: redactable while locked, as the value is.
                .privacySensitive()
        }
        .frame(minWidth: 0, maxWidth: .infinity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(dial.spoken)
    }
}

/// One line under the dials: the disclaimer, led by the "As of" time when the snapshot is stale
/// (#398 keeps the "not medical advice" wording on the widget). The small widget is too narrow for
/// the full line next to the time, so it uses the short form. The timestamp is also part of each
/// dial's spoken label.
private struct ScoresWidgetFooterLine: View {
    let display: ScoresWidgetDisplay
    var short = false
    static let height: CGFloat = 13

    var body: some View {
        let text = Text(short ? TodayScoresWords.footerShort : TodayScoresWords.footer)
        Group {
            if let asOf = display.asOf {
                Text(asOf).fontWeight(.semibold) + Text(" · ") + text
            } else {
                text
            }
        }
        .font(.system(size: 9))
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        // The smallest small widget fits "As of <time> · Not medical advice" only scaled down; it
        // must shrink, never cut the disclaimer off.
        .lineLimit(1).minimumScaleFactor(short ? 0.55 : 0.7)
        .frame(maxWidth: .infinity)
    }
}

/// Home screen, small: three dials and the disclaimer line. A small widget has one tap target (the system
/// allows no per-dial links at this size), so the whole widget opens Today.
struct ScoresWidgetSmallView: View {
    let display: ScoresWidgetDisplay

    var body: some View {
        GeometryReader { geometry in
            let spacing: CGFloat = 4
            let rowSpacing = spacing * 2
            let footerHeight = ScoresWidgetFooterLine.height
            let ringSize = min(40, max(0, (geometry.size.height - rowSpacing - spacing - footerHeight) / 3))

            VStack(spacing: spacing) {
                ForEach(display.dials) { dial in
                    HStack(spacing: 8) {
                        ScoresWidgetRing(dial: dial, lineWidth: 3.5)
                            .frame(width: ringSize, height: ringSize)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(dial.label)
                                .font(.system(size: 10, weight: .semibold)).tracking(0.4)
                                .lineLimit(1).minimumScaleFactor(0.8)
                            Text(dial.status)
                                .font(.system(size: 10))
                                .lineLimit(2).minimumScaleFactor(0.75)
                                .privacySensitive()
                        }
                        .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(dial.spoken)
                }
                ScoresWidgetFooterLine(display: display, short: true)
            }
            .frame(maxWidth: 132)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .widgetURL(ScoresQuickLink.url(.today))
    }
}

/// Home screen, medium: each dial opens its own screen, and the disclaimer line opens the sources.
struct ScoresWidgetMediumView: View {
    let display: ScoresWidgetDisplay

    var body: some View {
        GeometryReader { geometry in
            // Use the same ring size in every column, even when one status takes two lines.
            let textHeight: CGFloat = 45 + 8 + ScoresWidgetFooterLine.height
            let ringSize = min(76, max(0, geometry.size.height - textHeight))

            VStack(spacing: 8) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(display.dials) { dial in
                        Link(destination: ScoresQuickLink.url(dial.route)) {
                            ScoresWidgetColumn(dial: dial, ringSize: ringSize)
                        }
                    }
                }
                Link(destination: ScoresQuickLink.url(.sources)) {
                    ScoresWidgetFooterLine(display: display)
                }
                .accessibilityHint("Opens how these numbers are worked out")
            }
            .frame(maxHeight: .infinity)
        }
        // A Link draws its label in the accent colour; the dials keep the card's own colours instead
        // (blue labels and dashes were hard to read on the dark widget background).
        .foregroundStyle(.primary)
        .tint(.primary)
        .widgetURL(ScoresQuickLink.url(.today))
    }
}

/// Lock screen, rectangular: the three dials in a row, labels under them, and the "As of" time when
/// the snapshot is stale (the lock screen's tinted mode may flatten the dimming). Opens Today.
struct ScoresWidgetRectangularView: View {
    let display: ScoresWidgetDisplay

    var body: some View {
        let ring: CGFloat = display.asOf == nil ? 44 : 36
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                ForEach(display.dials) { dial in
                    VStack(spacing: 1) {
                        ScoresWidgetRing(dial: dial, lineWidth: 3.5)
                            .frame(width: ring, height: ring)
                        Text(dial.label)
                            .font(.system(size: 8, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.6)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(dial.spoken)
                }
            }
            if let asOf = display.asOf {
                Text(asOf)
                    .font(.system(size: 9, weight: .semibold))
                    .lineLimit(1).minimumScaleFactor(0.7)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityHint("On-device estimates, not medical advice. Opens Today")
        .widgetURL(ScoresQuickLink.url(.today))
    }
}

/// Lock screen, circular: one score, opening its own screen.
struct ScoresWidgetCircularView: View {
    let dial: ScoresWidgetDial

    var body: some View {
        ScoresWidgetRing(dial: dial, lineWidth: 4.5, showsLabelInside: true)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(dial.spoken)
            .accessibilityHint("On-device estimate, not medical advice")
            .widgetURL(ScoresQuickLink.url(dial.route))
    }
}
