// "Your week" card (#427, decision 106e): the last complete calendar week against the one before, at
// the top of Trends and, on the locale's first weekday, on Today.
//
// The template (rows, read and plan from `WeeklyReadCopy`) shows at once. With Apple Intelligence on,
// the read and the plan are then written on the iPhone off the render path (`.task(id:)` on the
// prompts, after a short wait), vetted, cached with their prompts, and cross-faded in. Model text is
// shown only while its prompt equals the current facts; the byline only while model text is shown.

import SwiftUI
import SwiftData
import OpenCircuitKit

struct WeeklyReadCard: View {
    /// Bumped by the parent when its data reloads (pull to refresh, a finished sync).
    var reloadToken: Int = 0

    @Environment(\.modelContext) private var modelContext
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("units.temperature") private var tempUnitRaw = TemperatureUnit.localeDefault.rawValue

    @State private var summary: WeeklyRead.Summary?
    @State private var loaded = false
    @State private var read: WeeklyReadText? = WeeklyReadCache.load(.read)
    @State private var plan: WeeklyReadText? = WeeklyReadCache.load(.plan)
    @State private var writing = false
    /// Demo screenshots only: pins the model state (`-OCDemoWeeklyReadState`).
    @State private var demoState: String?

    private var readFacts: SleepRecap.Facts? { summary.map(WeeklyRead.readFacts) }
    private var planFacts: [SleepRecap.Facts]? { summary.map(WeeklyRead.planFacts) }
    private var planPrompt: String? { planFacts.map(WeeklyReadModel.planPrompt) }
    private var modelAvailable: Bool {
        if demoState == "done" { return true }
        return SleepRecapModel.isAvailable
    }
    private var shownRead: String? { WeeklyReadCache.shown(read, prompt: readFacts?.prompt, modelAvailable: modelAvailable) }
    private var shownPlan: String? { WeeklyReadCache.shown(plan, prompt: planPrompt, modelAvailable: modelAvailable) }

    var body: some View {
        OCCard {
            header
            if !loaded {
                Text(WeeklyReadCopy.loading)
                    .font(.footnote).foregroundStyle(.secondary)
            } else if let summary {
                rows(summary)
                readPanel(summary)
                planSection(summary)
            } else {
                Text(WeeklyReadCopy.empty)
                    .font(.footnote).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: shownRead)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: shownPlan)
        .task(id: reloadToken) { await load() }
        .task(id: (readFacts?.prompt ?? "") + (planPrompt ?? "")) { await generate() }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            KeylineGlyph(.calendar, size: 15, relativeTo: .headline)
                .foregroundStyle(Theme.accent)
            Text(WeeklyReadCopy.title).font(.headline)
            Spacer(minLength: 8)
            if let summary {
                Text(WeeklyReadCopy.range(summary.weeks.this))
                    .font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func rows(_ s: WeeklyRead.Summary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(s.rows, id: \.metric) { c in
                WeeklyReadRow(comparison: c)
            }
        }
    }

    private func readPanel(_ s: WeeklyRead.Summary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(shownRead ?? WeeklyReadCopy.templateRead(s))
                .font(.callout)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.opacity)
            if WeeklyReadCopy.showsByline(read: shownRead, plan: nil) {
                Text(WeeklyReadCopy.byline)
                    .font(.caption2).foregroundStyle(.tertiary)
                    .transition(.opacity)
            } else if writing {
                Text(WeeklyReadCopy.writing)
                    .font(.caption2).foregroundStyle(.tertiary)
                    .transition(.opacity)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Theme.accent.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.accent.opacity(0.18), lineWidth: 1))
    }

    private func planSection(_ s: WeeklyRead.Summary) -> some View {
        let lines = shownPlan.map { $0.components(separatedBy: "\n") } ?? s.plan.map(WeeklyReadCopy.planLine)
        return VStack(alignment: .leading, spacing: 6) {
            Text(WeeklyReadCopy.nextWeek)
                .font(.subheadline.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle().fill(Theme.accent).frame(width: 5, height: 5)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                        .accessibilityHidden(true)
                    Text(line)
                        .font(.subheadline)
                        .fixedSize(horizontal: false, vertical: true)
                        .contentTransition(.opacity)
                }
                .accessibilityElement(children: .combine)
            }
            if !WeeklyReadCopy.showsByline(read: shownRead, plan: nil),
               WeeklyReadCopy.showsByline(read: nil, plan: shownPlan) {
                Text(WeeklyReadCopy.byline)
                    .font(.caption2).foregroundStyle(.tertiary)
            }
            Text(WeeklyReadCopy.footnote)
                .font(.caption2).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: Work

    private func load() async {
        #if DEBUG && targetEnvironment(simulator)
        if DemoData.isRequested { demoState = UserDefaults.standard.string(forKey: DemoData.weeklyReadStateKey) }
        // `empty`: the not-enough-data state over the seeded store, as a thin first fortnight shows it.
        if demoState == "empty" { summary = nil; loaded = true; return }
        #endif
        summary = await WeeklyReadLoader.load(container: modelContext.container, tempUnitRaw: tempUnitRaw)
        loaded = true
    }

    /// Writes the read and the plan for the current facts, off the render path. Facts change as the
    /// loads land, so it waits a moment first; a newer prompt cancels it.
    private func generate() async {
        guard let summary, let readFacts, let planFacts, let planPrompt else { return }
        #if DEBUG && targetEnvironment(simulator)
        if let state = demoState {
            // The simulator's model can't answer: pin a state, with canned text from the demo week.
            writing = state == "writing"
            if state == "done" {
                let canned = DemoData.weeklyReadCanned(summary)
                read = canned.read.map { WeeklyReadText(prompt: readFacts.prompt, text: $0) }
                plan = canned.plan.map { WeeklyReadText(prompt: planPrompt, text: $0) }
            } else {
                read = nil
                plan = nil
            }
            return
        }
        #endif
        guard SleepRecapModel.isAvailable else { return }
        guard read?.prompt != readFacts.prompt || plan?.prompt != planPrompt else { return }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        guard !Task.isCancelled else { return }
        writing = true
        defer { writing = false }
        let new = await WeeklyReadModel.texts(for: summary, cachedRead: read, cachedPlan: plan)
        guard !Task.isCancelled else { return }
        if let r = new.read { read = r; WeeklyReadCache.save(r, .read) }
        if let p = new.plan { plan = p; WeeklyReadCache.save(p, .plan) }
    }
}

/// One comparison row: metric, last week's value, the direction, the week before's value. Side by
/// side when it fits, stacked at large text sizes; VoiceOver reads it as one sentence.
struct WeeklyReadRow: View {
    let comparison: WeeklyRead.Comparison

    private var icon: KeylineIcon {
        switch comparison.direction {
        case .up: return .arrowUpRight
        case .down: return .arrowDownRight
        case .same: return .minus
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                name
                Spacer(minLength: 8)
                values
            }
            VStack(alignment: .leading, spacing: 2) {
                name
                values
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(WeeklyReadCopy.rowAccessibility(comparison))
    }

    private var name: some View {
        Text(WeeklyReadCopy.name(comparison.metric))
            .font(.subheadline).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var values: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(WeeklyReadCopy.value(comparison, thisWeek: true))
                .font(.subheadline.weight(.semibold)).monospacedDigit()
            KeylineGlyph(icon, size: 13, relativeTo: .subheadline)
                .foregroundStyle(.secondary)
            Text(WeeklyReadCopy.value(comparison, thisWeek: false))
                .font(.subheadline).monospacedDigit().foregroundStyle(.secondary)
        }
    }
}
