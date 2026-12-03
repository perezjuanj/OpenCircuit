// The restyled historical daily-trend card — the "history" half of the hybrid charting decision.
// Dense multi-day rollups stay on Apple Swift Charts (crisp discrete points, free axis handling),
// but wrapped in the shared OpenCircuit card look: rounded surface, section-accent title, a soft
// gradient area fill under a smooth line, an optional dashed 7-day-average reference line, and a
// value pill. One card type, reused by the Trends / Sleep / Activity tabs so every graph matches.

import SwiftUI
import Charts

/// A single labeled daily-trend chart. `data` is (day, value) oldest→newest.
struct MetricChartCard: View {
    let title: String
    var unit: String = ""
    var color: Color = Theme.accent
    /// (day, value) oldest→newest. Unlabeled to match the section builders' `compactMap` literals.
    let data: [(Date, Double)]
    var avg: Double? = nil
    var formatAvg: (Double) -> String = { "\(Int($0.rounded()))" }
    /// When true, the y-axis is not forced through zero — better for tightly-clustered vitals
    /// (HR, SpO₂, temp) where a 0-based axis would flatten the signal.
    var clampsToData: Bool = true
    /// Days between x-axis labels: 1 labels every day with its weekday (the two-week charts); more
    /// labels every that many days with the date, for a long range such as Body age's 90 days (#426).
    var labelEveryDays: Int = 1

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// A long-range chart (`labelEveryDays` > 1) at the accessibility text sizes: fewer, roomier axis labels so
    /// none overlap or truncate (#426). Every other chart keeps its axes exactly as before.
    private var roomyLongRange: Bool { labelEveryDays > 1 && dynamicTypeSize.isAccessibilitySize }

    /// Three whole-number y labels (bottom, middle, top of the data's range) for `roomyLongRange`.
    private var roomyYTicks: [Double] {
        guard let lo = data.map(\.1).min(), let hi = data.map(\.1).max() else { return [] }
        let bottom = lo.rounded(.up), top = hi.rounded(.down)
        guard top > bottom else { return [lo.rounded()] }
        return Array(Set([bottom, ((bottom + top) / 2).rounded(), top])).sorted()
    }

    /// Day under the user's finger while scrubbing (nil when not touching). Drives the marker + pill.
    @State private var selectedDate: Date?

    private var yDomain: ClosedRange<Double>? {
        guard clampsToData, let lo = data.map(\.1).min(), let hi = data.map(\.1).max() else {
            return nil
        }
        if lo == hi { return (lo - 1)...(hi + 1) }
        let pad = (hi - lo) * 0.15
        return (lo - pad)...(hi + pad)
    }

    /// Baseline the area fills DOWN to: the visible floor for clamped vitals, else 0 (zero-based for
    /// steps/energy/distance/exercise). Prevents the fill-to-off-screen-zero that caused the bleed.
    private var areaFloor: Double { yDomain?.lowerBound ?? 0 }

    /// The plotted point nearest the scrubbed day — what the marker + value pill read out.
    private var selectedPoint: (Date, Double)? {
        guard let selectedDate else { return nil }
        return data.min {
            abs($0.0.timeIntervalSince(selectedDate)) < abs($1.0.timeIntervalSince(selectedDate))
        }
    }

    private static let scrubDateFormat = Date.FormatStyle.dateTime.weekday(.abbreviated).month().day()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title.uppercased())
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                // While scrubbing, the pill reads the touched day's value (Apple-Health style);
                // otherwise it shows the 7-day average. Keeping the readout in the header avoids
                // clipping a floating annotation on these short cards.
                if let sel = selectedPoint {
                    HStack(spacing: 4) {
                        Text(sel.0, format: Self.scrubDateFormat)
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text(unit.isEmpty ? formatAvg(sel.1) : "\(formatAvg(sel.1)) \(unit)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(color)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(color.opacity(0.12)))
                } else if let a = avg {
                    HStack(spacing: 4) {
                        Text("7d avg")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Text(unit.isEmpty ? formatAvg(a) : "\(formatAvg(a)) \(unit)")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(color)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(color.opacity(0.12)))
                }
            }

            if data.isEmpty {
                Text("No data in the last 2 weeks")
                    .font(.caption).foregroundStyle(.tertiary)
                    .frame(height: 84, alignment: .center)
                    .frame(maxWidth: .infinity)
            } else {
                chart
                    .frame(height: roomyLongRange ? 180 : 92)
            }
        }
        .ocCardSurface()
    }

    @ViewBuilder
    private var chart: some View {
        Chart {
            if let a = avg {
                RuleMark(y: .value("avg", a))
                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .foregroundStyle(color.opacity(0.35))
            }
            ForEach(data, id: \.0) { point in
                // Anchor the area's baseline to the VISIBLE floor (the clamped y-domain lower bound),
                // not the default y=0 — which, with a non-zero-based domain, sits far below the plot
                // and makes the fill spill past the axis. `.chartPlotStyle { clipped }` below is the
                // belt-and-suspenders clip so nothing renders outside the plot rect regardless.
                AreaMark(
                    x: .value("Day", point.0, unit: .day),
                    yStart: .value(title, areaFloor),
                    yEnd: .value(title, point.1)
                )
                .interpolationMethod(.catmullRom)
                .foregroundStyle(
                    .linearGradient(
                        colors: [color.opacity(0.28), color.opacity(0.02)],
                        startPoint: .top, endPoint: .bottom
                    )
                )
                LineMark(
                    x: .value("Day", point.0, unit: .day),
                    y: .value(title, point.1)
                )
                .interpolationMethod(.catmullRom)
                .lineStyle(StrokeStyle(lineWidth: 2.5, lineCap: .round))
                .foregroundStyle(color)
                PointMark(
                    x: .value("Day", point.0, unit: .day),
                    y: .value(title, point.1)
                )
                .symbolSize(18)
                .foregroundStyle(color)
            }

            // Scrub marker: a rule + emphasized dot at the day under the finger. The value itself is
            // read out in the card header (see body) so nothing floats off the top of a short chart.
            if let sel = selectedPoint {
                RuleMark(x: .value("Day", sel.0, unit: .day))
                    .lineStyle(StrokeStyle(lineWidth: 1))
                    .foregroundStyle(color.opacity(0.35))
                PointMark(x: .value("Day", sel.0, unit: .day), y: .value(title, sel.1))
                    .symbolSize(90)
                    .foregroundStyle(color)
            }
        }
        .chartXSelection(value: $selectedDate)
        .modifier(OptionalYDomain(domain: yDomain))
        // Clip every mark to the plot rect (plus `PlotClip.room`) so the area fill can't bleed past
        // the axes and out of the card (the reported gradient-bleed bug). The room matters: a series
        // that sits on the axis maximum (Goals Closed at 4 of 4, Goal Attainment at 100 %) gets an
        // automatic y-axis ending exactly there, and a hard clip at the plot edge shaved the line,
        // its dots and the curve's overshoot flat along the top.
        .chartPlotStyle { plot in plot.clipShape(PlotClip()) }
        .chartXAxis {
            if roomyLongRange {
                AxisMarks(values: .stride(by: .day, count: 45)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                        .font(.caption2)
                }
            } else if labelEveryDays > 1 {
                AxisMarks(values: .stride(by: .day, count: labelEveryDays)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                        .font(.caption2)
                }
            } else {
                AxisMarks(values: .stride(by: .day)) { _ in
                    AxisValueLabel(format: .dateTime.weekday(.narrow))
                        .font(.caption2)
                }
            }
        }
        .chartYAxis {
            if roomyLongRange {
                AxisMarks(position: .leading, values: roomyYTicks) { _ in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                    AxisValueLabel().font(.caption2)
                }
            } else {
                AxisMarks(position: .leading) { _ in
                    AxisGridLine().foregroundStyle(.secondary.opacity(0.12))
                    AxisValueLabel().font(.caption2)
                }
            }
        }
    }
}

/// The plot rect with a little room on every side, so a line drawn at the axis extreme is not cut
/// flat. The bottom gets less: the area fill's gradient is nearly clear there, and the axis labels sit
/// right below it.
private struct PlotClip: Shape {
    static let room: CGFloat = 6
    static let bottomRoom: CGFloat = 3

    func path(in rect: CGRect) -> Path {
        Path(CGRect(x: rect.minX - Self.room, y: rect.minY - Self.room,
                    width: rect.width + 2 * Self.room,
                    height: rect.height + Self.room + Self.bottomRoom))
    }
}

/// Applies a y-scale domain only when one is provided (Swift Charts has no "optional domain" API).
private struct OptionalYDomain: ViewModifier {
    let domain: ClosedRange<Double>?
    func body(content: Content) -> some View {
        if let domain {
            content.chartYScale(domain: domain)
        } else {
            content
        }
    }
}
