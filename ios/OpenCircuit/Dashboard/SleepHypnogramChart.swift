// The night's stages over time — the hypnogram the Zepp app draws for the Helio Strap, and the one
// "Past nights" (#216) already drew — shared by the Sleep card and the night browser so the two can't
// drift apart.
//
// One row per stage (Awake on top, Deep at the bottom), each segment a block in its stage colour, a
// thin step line joining consecutive segments, and the night's first and last clock times under the
// axis. Tapping a block reads it out above the chart — its stage, its clock span and its length (the
// "what was I doing at 3 am" question the stacked bar can't answer) — and the readout STAYS until the
// next tap. A tap, not `chartXSelection`'s drag: that selection clears the moment the finger lifts,
// and its drag competes with the Sleep tab's vertical scroll and "Past nights"' swipe between nights,
// so on a phone it read as "nothing happens" (tester report, 2026-10-03).
//
// Honesty rules, unchanged from the browser's private chart this replaces:
//   - only stored/live segments are drawn; a night without a timeline never gets one invented here
//     (callers show their totals instead);
//   - a segment the wearer entered (`provenance != .measured`) is drawn faded, and the caller says so.
//   - ring sample gaps are marked on a separate layer so the estimated stages stay readable.
// Stage colours are the Sleep card's own (Deep indigo, Light teal, REM purple, Awake orange).

import SwiftUI
import Charts
import OpenCircuitKit

struct SleepHypnogramChart: View {
    let segments: [SleepSegment]
    var height: CGFloat = 150
    var showsRingCoverage = false
    var epochCoverage: SleepEpochCoverage?

    /// Where the last tap landed on the time axis; nil = nothing picked. Tapping the picked block, or
    /// outside every block, clears it.
    @State private var selectedTime: Date?

    enum Row: String, CaseIterable {
        case awake = "Awake", rem = "REM", light = "Light", deep = "Deep"
        /// The row's on-screen name: the chart's category axis and the readout (#397).
        var title: String {
            switch self {
            case .awake: return String(localized: "Awake")
            case .rem:   return String(localized: "REM")
            case .light: return String(localized: "Light")
            case .deep:  return String(localized: "Deep")
            }
        }
        var color: Color {
            switch self {
            case .awake: return .orange
            case .rem:   return .purple
            case .light: return .teal
            case .deep:  return .indigo
            }
        }
    }

    static func row(_ s: SleepStage) -> Row? {
        switch s {
        case .awake:      return .awake
        case .asleepREM:  return .rem
        case .asleepCore: return .light
        case .asleepDeep: return .deep
        case .inBed:      return nil
        }
    }

    /// The drawable segments, in time order. `.inBed` has no row and is left out.
    static func plotted(_ segments: [SleepSegment]) -> [SleepSegment] {
        segments.filter { row($0.stage) != nil && $0.end > $0.start }.sorted { $0.start < $1.start }
    }

    /// The segment under `time`, or nil between segments / outside the night. A time exactly on a
    /// boundary belongs to the segment that STARTS there.
    static func segment(at time: Date, in plotted: [SleepSegment]) -> SleepSegment? {
        plotted.last { $0.start <= time && time < $0.end }
    }

    /// What a tap at `tapped` leaves selected: the tapped time when it lands on a block other than
    /// the one already picked; nil when it lands on the picked block again (toggle off) or on no block.
    static func nextSelection(tapped: Date, current: Date?, in plotted: [SleepSegment]) -> Date? {
        guard let hit = segment(at: tapped, in: plotted) else { return nil }
        if let current, segment(at: current, in: plotted) == hit { return nil }
        return tapped
    }

    /// The step lines: one per change of row between two segments that touch (a gap of up to 5 min,
    /// the staging's epoch rounding). Segments further apart aren't joined — nothing was recorded
    /// between them, and a line would claim a transition nobody saw.
    static func transitions(_ plotted: [SleepSegment]) -> [(time: Date, from: Row, to: Row)] {
        zip(plotted, plotted.dropFirst()).compactMap { a, b in
            guard let from = row(a.stage), let to = row(b.stage), from != to,
                  b.start.timeIntervalSince(a.end) <= 300 else { return nil }
            return (b.start, from, to)
        }
    }

    /// Clip the original evidence to the stages on screen, including after a manual trim or extension.
    /// A night saved without coverage (every night from before it was recorded, demo nights) makes no
    /// claim either way, as before: no gaps and no note. The note is only for a night whose coverage
    /// was saved but doesn't reach the whole timeline on screen (e.g. an edit extended the night).
    static func visibleCoverage(_ coverage: SleepEpochCoverage?, in plotted: [SleepSegment])
        -> (gaps: [Range<Date>], hasUnknown: Bool) {
        guard let first = plotted.first?.start, let last = plotted.map(\.end).max(),
              let coverage else { return ([], false) }
        let gaps = coverage.gaps.compactMap { gap -> Range<Date>? in
            let start = max(gap.lowerBound, first), end = min(gap.upperBound, last)
            return start < end ? start ..< end : nil
        }
        return (gaps, first < coverage.observedSpan.lowerBound || last > coverage.observedSpan.upperBound)
    }

    var body: some View {
        let plotted = Self.plotted(segments)
        let steps = Self.transitions(plotted)
        let blocks = plotted.compactMap { seg in Self.row(seg.stage).map { (seg: seg, row: $0) } }
        let picked = selectedTime.flatMap { Self.segment(at: $0, in: plotted) }
        let visible = Self.visibleCoverage(epochCoverage, in: plotted)
        VStack(alignment: .leading, spacing: 6) {
            readout(picked, plotted: plotted)
            Chart {
                ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                    RuleMark(x: .value("Time", step.time),
                             yStart: .value("Stage", step.from.title),
                             yEnd: .value("Stage", step.to.title))
                        .foregroundStyle(Color.secondary.opacity(0.35))
                        .lineStyle(StrokeStyle(lineWidth: 1))
                }
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    RectangleMark(xStart: .value("Start", block.seg.start), xEnd: .value("End", block.seg.end),
                                  y: .value("Stage", block.row.title), height: .ratio(0.8))
                        .foregroundStyle(block.row.color.opacity(opacity(block.seg, picked: picked)))
                        .cornerRadius(2)
                }
                if showsRingCoverage {
                    ForEach(visible.gaps, id: \.lowerBound) { gap in
                        RectangleMark(xStart: .value("Gap start", gap.lowerBound),
                                      xEnd: .value("Gap end", gap.upperBound))
                            .foregroundStyle(Color.primary.opacity(0.10))
                        let middle = gap.lowerBound.addingTimeInterval(gap.upperBound.timeIntervalSince(gap.lowerBound) / 2)
                        RuleMark(x: .value("Gap", middle))
                            .foregroundStyle(Color.primary.opacity(0.65))
                            .lineStyle(StrokeStyle(lineWidth: 2))
                    }
                }
                if picked != nil, let selectedTime {
                    RuleMark(x: .value("Selected", selectedTime))
                        .foregroundStyle(Color.primary.opacity(0.25))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                }
            }
            .chartYScale(domain: Row.allCases.map(\.title))
            .chartXAxis {
                AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                    AxisGridLine()
                    AxisValueLabel(format: .dateTime.hour())
                }
            }
            .chartOverlay { proxy in
                GeometryReader { geo in
                    Rectangle().fill(.clear).contentShape(Rectangle())
                        .onTapGesture { location in
                            guard let plotFrame = proxy.plotFrame else { return }
                            let x = location.x - geo[plotFrame].origin.x
                            guard let time: Date = proxy.value(atX: x) else { return }
                            selectedTime = Self.nextSelection(tapped: time, current: selectedTime, in: plotted)
                        }
                }
            }
            .frame(height: height)
            .accessibilityElement()
            .accessibilityLabel(Self.summary(plotted))
            if let first = plotted.first?.start, let last = plotted.last?.end {
                HStack {
                    Text(first.formatted(date: .omitted, time: .shortened))
                    Spacer()
                    Text(last.formatted(date: .omitted, time: .shortened))
                }
                .font(.caption2).foregroundStyle(.secondary).monospacedDigit()
                .accessibilityHidden(true)
            }
            if showsRingCoverage, !visible.gaps.isEmpty {
                DisclosureGroup("Lines mark missing ring samples") {
                    Text("Ring sleep stages are estimates.")
                    ForEach(visible.gaps, id: \.lowerBound) { gap in
                        let start = gap.lowerBound.formatted(date: .omitted, time: .shortened)
                        let end = gap.upperBound.formatted(date: .omitted, time: .shortened)
                        Text("\(start) to \(end)").monospacedDigit()
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if showsRingCoverage, visible.hasUnknown {
                Text("Ring sample coverage is unavailable for some or all of this timeline.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Faded when wearer-entered; while a segment is picked, the others dim so it stands out.
    private func opacity(_ seg: SleepSegment, picked: SleepSegment?) -> Double {
        let base = seg.provenance == .measured ? 1.0 : 0.4
        guard let picked else { return base }
        return seg == picked ? base : base * 0.35
    }

    /// One line above the chart: the picked segment, or a hint that the chart can be scrubbed.
    @ViewBuilder
    private func readout(_ picked: SleepSegment?, plotted: [SleepSegment]) -> some View {
        if let picked, let row = Self.row(picked.stage) {
            HStack(spacing: 6) {
                Circle().fill(row.color).frame(width: 8, height: 8)
                Text(row.title).font(.caption.weight(.semibold))
                Text(Self.span(picked)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                if picked.provenance != .measured {
                    Text("· entered by you").font(.caption).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
        } else if !plotted.isEmpty {
            Text("Tap a block to see its times")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    /// "2:14 – 2:51 AM · 37m".
    static func span(_ seg: SleepSegment) -> String {
        let minutes = Int((seg.end.timeIntervalSince(seg.start) / 60).rounded())
        let length = StageDuration.label(minutes: minutes)
        return "\(seg.start.formatted(date: .omitted, time: .shortened)) – \(seg.end.formatted(date: .omitted, time: .shortened)) · \(length)"
    }

    static func summary(_ segs: [SleepSegment]) -> String {
        guard let first = segs.first?.start, let last = segs.last?.end else { return String(localized: "No stages") }
        let awakenings = segs.filter { $0.stage == .awake }.count
        return String(localized: "Sleep stages from \(first.formatted(date: .omitted, time: .shortened)) to \(last.formatted(date: .omitted, time: .shortened)), \(String(awakenings)) awake periods")
    }
}
