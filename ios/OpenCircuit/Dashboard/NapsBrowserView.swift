// Every logged nap, grouped by day, in its own section (tester request via Reddit: naps should
// "show up separately under a different section" instead of only as a row buried inside each
// night's Sleep card detail — see `SleepCardView.napsRow`).
//
// This is a browser alongside that row, not a replacement for it: the Sleep card keeps today's
// quick glance + Add shortcut (unchanged), and this view is reachable from its own "NAPS" card on
// the Sleep tab, the same pattern `SleepNightsBrowserView` ("PAST NIGHTS") already uses. Editing
// and Add route through the SAME `onNap` closure / `NapEditView` sheet the Sleep card uses
// (ultimately `RingSession.applyNapEdit`), so there is exactly one nap-write path in the app.
//
// Naps are the ring's own feature (#215, #nap-parity): with the Helio Strap chosen, `onNap` is
// nil, so Add is hidden and every row is read-only — never offered and silently failing.
import SwiftUI
import SwiftData
import OpenCircuitKit

struct NapsBrowserView: View {
    @Query(sort: [SortDescriptor(\StoredNap.start, order: .reverse)])
    private var allNaps: [StoredNap]
    @Query(sort: [SortDescriptor(\StoredSleepSummary.night, order: .reverse)])
    private var allNights: [StoredSleepSummary]

    /// Runs a manual nap add/edit → success. Same contract as `SleepCardView.onNap`: nil hides
    /// Add and every row's edit affordance.
    var onNap: ((Date?, NapEdit.Window) async -> Bool)?

    @State private var napTarget: NapTarget?

    /// Decision 129: the strap naps still inside their hour (`HelioSettlingNaps`), observed so a sync that
    /// finds or saves one redraws the screen.
    @AppStorage(HelioSettlingNaps.key) private var settlingData = Data()

    init(onNap: ((Date?, NapEdit.Window) async -> Bool)? = nil) {
        self.onNap = onNap
    }

    private struct NapTarget: Identifiable {
        let id = UUID()
        let originalStart: Date?   // nil = add a new nap
        let initialStart: Date
        let initialEnd: Date
    }

    private struct DayGroup: Identifiable {
        let day: Date
        let naps: [StoredNap]
        var id: Date { day }
    }

    /// Grouped by the calendar day each nap's (possibly edited) window starts in, latest day first.
    private var groups: [DayGroup] {
        let cal = Calendar.current
        var byDay: [Date: [StoredNap]] = [:]
        for nap in allNaps {
            byDay[cal.startOfDay(for: nap.effectiveStart), default: []].append(nap)
        }
        return byDay.keys.sorted(by: >).map { DayGroup(day: $0, naps: byDay[$0] ?? []) }
    }

    var body: some View {
        ViewportPinnedScrollView {
            VStack(alignment: .leading, spacing: Theme.sectionSpacing) {
                // The strap's (`onNap` is nil with it chosen); after a switch to the ring none is coming.
                let settling = onNap != nil ? [] : HelioSettlingNaps.shown(settlingData, stored: allNaps.map(\.shownWindow), now: Date())
                if !settling.isEmpty { SettlingNapsCard(windows: settling) }
                if allNaps.isEmpty {
                    if settling.isEmpty {
                        OCCard {
                            Text("No naps yet").font(.headline)
                            Text(emptyStateCaption)
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    summaryCard
                    ForEach(groups) { group in
                        dayCard(group)
                    }
                }
            }
            .padding(16)
        }
        .background(Theme.pageBackground)
        .navigationTitle("Naps")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if onNap != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { napTarget = addNapTarget() } label: {
                        KeylineGlyph(.plus, size: 18, relativeTo: .body)
                    }
                    .accessibilityLabel("Add nap")
                }
            }
        }
        .sheet(item: $napTarget) { t in
            NapEditView(
                originalStart: t.originalStart,
                initialStart: t.initialStart, initialEnd: t.initialEnd,
                night: nightInterval(near: t.initialStart),
                otherNaps: allNaps.filter { $0.start != t.originalStart }
                    .map { DateInterval(start: $0.start, end: max($0.end, $0.start.addingTimeInterval(1))) },
                onSave: { originalStart, window in
                    guard let onNap else { return false }
                    return await onNap(originalStart, window)
                })
        }
    }

    // MARK: Summary

    private var summaryCard: some View {
        let totalMin = allNaps.reduce(0) { $0 + $1.asleepMin }
        return OCCard(spacing: 4) {
            HStack(spacing: 6) {
                KeylineGlyph(.sun, size: 16).foregroundStyle(.yellow)
                Text("ALL NAPS").font(.caption.weight(.semibold)).tracking(1.0).foregroundStyle(.secondary)
                Spacer()
                Text("\(allNaps.count)").font(.caption.weight(.semibold)).monospacedDigit()
            }
            Text("\(totalMin / 60)h \(totalMin % 60)m total · est.")
                .font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
        }
    }

    // MARK: One day

    @ViewBuilder
    private func dayCard(_ group: DayGroup) -> some View {
        OCCard(spacing: 8) {
            Text(dayTitle(group.day)).font(.caption.weight(.semibold)).tracking(1.0).foregroundStyle(.secondary)
            ForEach(group.naps, id: \.start) { nap in
                napRow(nap)
                if nap.start != group.naps.last?.start { Divider() }
            }
        }
    }

    @ViewBuilder
    private func napRow(_ nap: StoredNap) -> some View {
        let tappable = onNap != nil
        let row = HStack(spacing: 6) {
            Text(napTimeLabel(nap)).font(.subheadline)
            if nap.isManuallyAdded {
                Text("added").font(.caption2).foregroundStyle(.secondary)
            } else if nap.isManuallyEdited {
                Text("edited").font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            if tappable {
                KeylineGlyph(.chevronRight, size: 12, relativeTo: .caption).foregroundStyle(.tertiary)
            }
        }
        if tappable {
            Button {
                napTarget = NapTarget(originalStart: nap.start,
                                      initialStart: nap.effectiveStart, initialEnd: nap.effectiveEnd)
            } label: { row }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit nap, \(napTimeLabel(nap))")
        } else {
            row
        }
    }

    private func dayTitle(_ day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return String(localized: "TODAY") }
        if cal.isDateInYesterday(day) { return String(localized: "YESTERDAY") }
        return day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day()).uppercased()
    }

    private func napTimeLabel(_ nap: StoredNap) -> String {
        String(localized: "\(nap.effectiveStart.formatted(date: .omitted, time: .shortened))–\(nap.effectiveEnd.formatted(date: .omitted, time: .shortened)) · \(String(nap.durationMin))m")
    }

    /// Returned as a whole key per branch (never a ternary fed into `Text`), so each reads as its
    /// own catalog entry and a translator sees the complete sentence, not two interpolated halves.
    ///
    /// The read-only branch is the one a Helio Strap wearer sees (`onNap` is nil only when the strap
    /// is the chosen device), and the strap detects naps of its own — `saveHelioNap` stores them as
    /// the same `StoredNap` rows the ring's go into — so it names the DEVICE rather than a ring the
    /// reader doesn't have. The editable branch is ring-only, so "your ring" is right there.
    private var emptyStateCaption: String {
        onNap != nil
            ? String(localized: "Naps your ring detects during the day will appear here, or add one yourself.")
            : String(localized: "Naps your device detects during the day will appear here.")
    }

    private func addNapTarget() -> NapTarget {
        let end = Date().addingTimeInterval(-3600)
        return NapTarget(originalStart: nil, initialStart: end.addingTimeInterval(-1800), initialEnd: end)
    }

    /// The main in-bed window closest to `date`, for nap-overlap validation (nil when no stored
    /// night is anywhere near it — a nap far from any synced night validates on its own merits).
    /// Matches by proximity rather than exact day key: a night's own key is the day it ENDED
    /// (`SleepNightKey`), so a nap taken the same calendar day it started could sit either side.
    private func nightInterval(near date: Date) -> DateInterval? {
        let candidates = allNights.filter { $0.inBedEnd > $0.inBedStart }
        guard let nearest = candidates.min(by: {
            abs($0.inBedStart.timeIntervalSince(date)) < abs($1.inBedStart.timeIntervalSince(date))
        }) else { return nil }
        guard abs(nearest.inBedStart.timeIntervalSince(date)) < 36 * 3600 else { return nil }
        return DateInterval(start: nearest.inBedStart, end: nearest.inBedEnd)
    }
}

/// Decision 129b: the strap naps found but not saved yet, above the saved ones and in none of their totals.
struct SettlingNapsCard: View {
    let windows: [DateInterval]

    var body: some View {
        OCCard(spacing: 8) {
            ForEach(windows, id: \.start) { SettlingNapRow(window: $0, font: .subheadline) }
            Text("Saved at the first sync an hour after you wake up, in case you fall back asleep.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// One settling nap: its times and length, marked as not final. The Naps screen and the Sleep card share it.
struct SettlingNapRow: View {
    let window: DateInterval
    let font: Font

    var body: some View {
        // Side by side, or one under the other when the text size leaves no room.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { parts }
            VStack(alignment: .leading, spacing: 2) { parts }
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private var parts: some View {
        Text(label).font(font)
        Text("not final yet").font(.caption2).foregroundStyle(.secondary)
    }

    private var label: String {
        String(localized: "\(window.start.formatted(date: .omitted, time: .shortened))–\(window.end.formatted(date: .omitted, time: .shortened)) · \(String(Int(window.duration / 60)))m")
    }
}

extension StoredNap {
    /// The window its row shows (the edited one when edited).
    var shownWindow: DateInterval { DateInterval(start: effectiveStart, end: max(effectiveEnd, effectiveStart)) }
}
