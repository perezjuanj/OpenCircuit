import SwiftUI
import SwiftData
import OpenCircuitKit

// Women's health — period logging, cycle calendar + prediction (#78).
//
// Gated behind `userProfile.womensHealthEnabled` (settings toggle) so users
// who don't want this feature never see it. All cycle predictions are labeled
// as ESTIMATES and come with a medical-disclaimer footer.
//
// Temperature corroboration consumes `StoredSleepSummary.skinTempC` via
// `SkinTempBaseline` — it never adds a new temperature write path. (#78 scope).

// MARK: - Symptoms catalog

enum PeriodSymptom: String, CaseIterable, Identifiable {
    case cramping      = "Cramping"
    case bloating      = "Bloating"
    case headache      = "Headache"
    case moodChanges   = "Mood changes"
    case backPain      = "Back pain"
    case breastTender  = "Breast tenderness"
    case fatigue       = "Fatigue"
    case acne          = "Acne"
    var id: String { rawValue }
}

// MARK: - Main calendar view

struct CycleCalendarView: View {
    @Environment(\.modelContext) private var modelContext

    /// All logged period entries, sorted by start.
    @Query(sort: \StoredPeriodEntry.start, order: .forward)
    private var entries: [StoredPeriodEntry]

    /// Trailing sleep summaries for skin-temp corroboration — bounded query.
    @Query(sort: \StoredSleepSummary.night, order: .reverse)
    private var sleepSummaries: [StoredSleepSummary]

    @State private var displayedMonth: Date = Calendar.current.startOfDay(for: Date())
    @State private var showLogSheet = false
    @State private var editingEntry: StoredPeriodEntry? = nil

    private let cal = Calendar.current

    // MARK: Prediction inputs

    /// Convert stored period entries to `CyclePredictor.PeriodEntry` values.
    private var predictorEntries: [CyclePredictor.PeriodEntry] {
        entries.map { CyclePredictor.PeriodEntry(start: $0.start, end: $0.end) }
    }

    /// Nightly skin-temp deviations from the trailing sleep summaries.
    /// Consumes the canonical `skinTempC` values + the 30-night rolling
    /// baseline from `SkinTempBaseline` — no new temperature write. (#78)
    private var skinTempDeviations: [(night: Date, offsetC: Double)] {
        Self.skinTempDeviations(sleepSummaries, log: LocalStore.ownershipLog())
    }

    /// Each night's offset from its OWN device's earlier nights (decision 29: a ring's finger and a
    /// strap's arm temperature are never one baseline). Exactly the single-baseline result with an
    /// empty log, since every night is then the ring's.
    static func skinTempDeviations(_ summaries: [StoredSleepSummary], log: DeviceOwnershipLog) -> [(night: Date, offsetC: Double)] {
        let valid = summaries.filter { $0.skinTempC > 0 }
        let device = { (row: StoredSleepSummary) in log.owner(ofNightFrom: row.inBedStart, to: row.inBedEnd) }
        let nights = valid.map { (temp: SkinTempBaseline.NightlyTemp(night: $0.night, celsius: $0.skinTempC), device: device($0)) }
        guard nights.count >= SkinTempBaseline.minBaselineNights else { return [] }
        return nights.compactMap { n in
            // Exclude tonight from the prior nights used to build its own baseline.
            let prior = nights.filter { $0.temp.night < n.temp.night && $0.device == n.device }.map(\.temp)
            guard let base = SkinTempBaseline.baseline(priorNights: prior) else { return nil }
            return (night: n.temp.night, offsetC: SkinTempBaseline.offset(tonight: n.temp.celsius, baseline: base))
        }
    }

    /// The current cycle prediction (nil < 2 logged cycles).
    private var prediction: CyclePredictor.CyclePrediction? {
        CyclePredictor.predict(from: predictorEntries, skinTempDeviations: skinTempDeviations)
    }

    // MARK: Calendar grid helpers

    private var monthStart: Date {
        cal.date(from: cal.dateComponents([.year, .month], from: displayedMonth))!
    }

    private var monthTitle: String {
        monthStart.formatted(.dateTime.year().month(.wide))
    }

    /// All dates shown in the 6-row grid (padding before month-start with prior-month days).
    private var gridDates: [Date] {
        let firstWeekday = cal.component(.weekday, from: monthStart)  // 1 = Sun
        let offset = firstWeekday - 1   // days to prepend from prior month
        return (-offset ..< 42 - offset).compactMap {
            cal.date(byAdding: .day, value: $0, to: monthStart)
        }
    }

    // MARK: Day classification

    private func isCurrentMonth(_ date: Date) -> Bool {
        cal.component(.month, from: date) == cal.component(.month, from: monthStart)
            && cal.component(.year, from: date) == cal.component(.year, from: monthStart)
    }

    private func isToday(_ date: Date) -> Bool { cal.isDateInToday(date) }

    private func isLoggedPeriod(_ date: Date) -> Bool {
        CyclePredictor.isLoggedPeriodDay(date, entries: predictorEntries, calendar: cal)
    }

    private func isPredictedPeriod(_ date: Date) -> Bool {
        guard let p = prediction else { return false }
        return CyclePredictor.isInPredictedPeriod(date, prediction: p, calendar: cal)
    }

    private func isFertile(_ date: Date) -> Bool {
        guard let p = prediction else { return false }
        return CyclePredictor.isInFertileWindow(date, prediction: p, calendar: cal)
    }

    private func isOvulation(_ date: Date) -> Bool {
        guard let p = prediction else { return false }
        return CyclePredictor.isOvulationDay(date, prediction: p, calendar: cal)
    }

    // MARK: Day tile coloring

    private func tileFill(_ date: Date) -> Color {
        if isLoggedPeriod(date) { return Color.red.opacity(0.75) }
        if isPredictedPeriod(date) { return Color.orange.opacity(0.25) }
        if isOvulation(date) { return Color.green.opacity(0.35) }
        if isFertile(date) { return Color.green.opacity(0.15) }
        return Color.clear
    }

    private func tileTextColor(_ date: Date) -> Color {
        if !isCurrentMonth(date) { return Color(uiColor: .tertiaryLabel) }
        if isToday(date) { return .white }
        if isLoggedPeriod(date) { return .white }
        return .primary
    }

    /// A day's cycle state as (spoken description, non-colour glyph), or nil for a plain day. Same
    /// first-match priority as `tileFill` so the tile fill, the glyph, and the VoiceOver label always
    /// agree even when a day matches several predicates (e.g. an ovulation day inside the fertile
    /// window). Glyphs are shape-distinct so the four states read in greyscale / with colour filters:
    /// drops = period (fill=logged, outline=predicted), diamond = ovulation peak, dot = fertile.
    private func dayState(_ date: Date) -> (desc: String, glyph: String)? {
        if isLoggedPeriod(date) { return (String(localized: "Logged period"), "drop.fill") }
        if isPredictedPeriod(date) { return (String(localized: "Predicted period"), "drop") }
        if isOvulation(date) { return (String(localized: "Ovulation estimate"), "diamond.fill") }
        if isFertile(date) { return (String(localized: "Fertile"), "circle.fill") }
        return nil
    }

    /// VoiceOver label for a day tile: full date (was just the bare day number) + Today + cycle state.
    private func dayAccessibilityLabel(_ date: Date, state: (desc: String, glyph: String)?) -> String {
        var parts = [date.formatted(.dateTime.weekday(.wide).month(.wide).day())]
        if isToday(date) { parts.append(String(localized: "Today")) }
        if let s = state { parts.append(s.desc) }
        return parts.joined(separator: ", ")
    }

    // MARK: Body

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                calendarSection
                predictionSection
                loggedPeriodsSection
                disclaimerFooter
                HealthSourcesButton(topic: .cycle)
            }
            .padding()
        }
        .background(Color(.systemGroupedBackground))
        .navigationTitle("Cycle Calendar")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editingEntry = nil
                    showLogSheet = true
                } label: {
                    Label("Log Period", systemImage: "plus")
                }
            }
        }
        .sheet(isPresented: $showLogSheet) {
            // Capture the original start so editing can RELOCATE the row (not duplicate it) if
            // the user changes the start date, and reset the HK watermark on a clinical change.
            let originalStart = editingEntry?.start
            PeriodLogSheet(editing: editingEntry) { start, end, flow, symptoms, notes in
                let store = LocalStore(modelContext)
                try? store.savePeriodEntry(
                    start: start, end: end, flowLevelRaw: flow.rawValue,
                    symptoms: symptoms.map(\.rawValue), notes: notes,
                    originalStart: originalStart)
            }
        }
    }

    // MARK: Calendar section

    private var calendarSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Month nav header
            HStack {
                Button {
                    displayedMonth = cal.date(byAdding: .month, value: -1, to: displayedMonth)!
                } label: {
                    Image(systemName: "chevron.left")
                }
                .accessibilityLabel("Previous month")
                Spacer()
                Text(monthTitle).font(.headline)
                Spacer()
                Button {
                    displayedMonth = cal.date(byAdding: .month, value: 1, to: displayedMonth)!
                } label: {
                    Image(systemName: "chevron.right")
                }
                .accessibilityLabel("Next month")
            }

            // Day-of-week header
            let weekdaySymbols = cal.veryShortWeekdaySymbols
            HStack(spacing: 0) {
                ForEach(weekdaySymbols, id: \.self) { sym in
                    Text(sym)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }

            // Day grid — 6 rows × 7 columns
            let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 7)
            LazyVGrid(columns: columns, spacing: 4) {
                ForEach(Array(gridDates.enumerated()), id: \.offset) { _, date in
                    dayTile(date)
                }
            }

            legendRow
        }
        .ocCardSurface()
    }

    private func dayTile(_ date: Date) -> some View {
        let dayNum = cal.component(.day, from: date)
        let fill = tileFill(date)
        let textColor = tileTextColor(date)
        let state = dayState(date)

        return ZStack {
            // Today gets a solid circle
            if isToday(date) {
                Circle().fill(Color.accentColor)
            } else if fill != .clear {
                Circle().fill(fill)
            }
            // Predicted period gets an orange ring outline
            if isPredictedPeriod(date) && !isLoggedPeriod(date) {
                Circle().stroke(Color.orange.opacity(0.7), lineWidth: 1.5)
            }
            // Ovulation day gets a green ring outline
            if isOvulation(date) && !isLoggedPeriod(date) {
                Circle().stroke(Color.green.opacity(0.8), lineWidth: 1.5)
            }
            Text("\(dayNum)")
                .font(.system(size: 14, weight: isToday(date) ? .bold : .regular))
                .foregroundStyle(textColor)
        }
        .frame(width: 36, height: 36)
        // Non-colour cue: a small shape badge per state so the four states are distinguishable in
        // greyscale / under a colour-blindness filter, not by hue alone.
        .overlay(alignment: .bottomTrailing) {
            if let glyph = state?.glyph {
                Image(systemName: glyph)
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(isLoggedPeriod(date) ? Color.white : Color.primary)
                    .padding(1)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(dayAccessibilityLabel(date, state: state))
    }

    private var legendRow: some View {
        HStack(spacing: 12) {
            legendItem(color: .red.opacity(0.75), glyph: "drop.fill", label: String(localized: "Period"))
            legendItem(color: .orange.opacity(0.25), glyph: "drop", label: String(localized: "Predicted"), outlined: .orange)
            legendItem(color: .green.opacity(0.15), glyph: "circle.fill", label: String(localized: "Fertile"))
            legendItem(color: .green.opacity(0.35), glyph: "diamond.fill", label: String(localized: "Ovulation est."))
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func legendItem(color: Color, glyph: String, label: String,
                             outlined: Color? = nil) -> some View {
        HStack(spacing: 4) {
            // Swatch carries the SAME shape glyph as the tiles, so the key works without colour too.
            ZStack {
                Circle().fill(color).frame(width: 14, height: 14)
                if let outline = outlined {
                    Circle().stroke(outline.opacity(0.8), lineWidth: 1).frame(width: 14, height: 14)
                }
                Image(systemName: glyph).font(.system(size: 8, weight: .bold)).foregroundStyle(.primary)
            }
            Text(label)
        }
    }

    // MARK: Prediction section

    @ViewBuilder
    private var predictionSection: some View {
        if let p = prediction {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "chart.xyaxis.line").foregroundStyle(.purple)
                    Text("CYCLE PREDICTION")
                        .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                }

                predictionRow(String(localized: "Next period"),
                              value: p.nextPeriodStart.formatted(.dateTime.month().day()),
                              note: String(localized: "~\(String(Int(p.avgCycleLengthDays.rounded())))-day avg cycle"))

                predictionRow(String(localized: "Fertile window"),
                              value: fertileWindowLabel(p),
                              note: String(localized: "estimate only"))

                predictionRow(String(localized: "Ovulation est."),
                              value: p.ovulationEstimate.formatted(.dateTime.month().day()),
                              note: String(localized: "estimate only"))

                if p.tempCorroborated {
                    HStack(spacing: 6) {
                        Image(systemName: "thermometer.medium").foregroundStyle(.orange)
                        Text("Skin-temp data shows a rise near the predicted ovulation window (soft signal only — not a confirmation).")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8)
                        .fill(Color.orange.opacity(0.1)))
                }

                // One whole sentence per count (#397, decision 101a); N other than 1 reads as the
                // plural in every shipped language.
                (predictorEntries.count == 1
                    ? Text("Based on \(Int(p.avgCycleLengthDays.rounded()))-day average from 1 logged period.")
                    : Text("Based on \(Int(p.avgCycleLengthDays.rounded()))-day average from \(predictorEntries.count) logged periods."))
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .ocCardSurface()
        } else {
            noPredictionCard
        }
    }

    private var noPredictionCard: some View {
        HStack(spacing: 8) {
            Image(systemName: "calendar.badge.plus").foregroundStyle(.secondary)
            Text("Log at least 2 periods to see cycle predictions.")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .ocCardSurface()
    }

    private func predictionRow(_ label: String, value: String, note: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.subheadline)
            Spacer()
            VStack(alignment: .trailing, spacing: 2) {
                Text(value).font(.subheadline.weight(.semibold))
                Text(note).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private func fertileWindowLabel(_ p: CyclePredictor.CyclePrediction) -> String {
        let fmt = OnScreenFormat.dateFormatter(template: "MMMd")   // en_US: "MMM d" (#397)
        return "\(fmt.string(from: p.fertileWindowStart))–\(fmt.string(from: p.fertileWindowEnd))"
    }

    // MARK: Logged periods section

    @ViewBuilder
    private var loggedPeriodsSection: some View {
        if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text("LOGGED PERIODS")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)

                ForEach(entries.reversed()) { entry in
                    periodRow(entry)
                }
            }
            .ocCardSurface()
        }
    }

    private func periodRow(_ entry: StoredPeriodEntry) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle().fill(Color.red.opacity(0.7)).frame(width: 8, height: 8)
                    Text(entry.start.formatted(.dateTime.month().day().year()))
                        .font(.subheadline.weight(.medium))
                    if let end = entry.end {
                        Text("–")
                        Text(end.formatted(.dateTime.month().day()))
                            .font(.subheadline)
                    } else {
                        // An open period has to LOOK open. It used to render exactly like a
                        // finished one, so a tester never realised there was anything left to do
                        // — the only way to end a period was the "Log end date" toggle buried
                        // inside the Edit sheet, and they reported not being able to find it.
                        Text("In progress")
                            .font(.caption2)
                            .foregroundStyle(Color.red.opacity(0.9))
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Capsule().fill(Color.red.opacity(0.15)))
                    }
                }
                HStack(spacing: 8) {
                    Text(entry.flowLabel)
                        .font(.caption).foregroundStyle(.secondary)
                    if !entry.symptoms.isEmpty {
                        Text(entry.symptoms.prefix(3).joined(separator: ", "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                if entry.end == nil { openPeriodNote(entry) }
            }
            Spacer()
            // One tap to end an in-progress period TODAY — the overwhelmingly common case, which
            // otherwise cost a sheet, a toggle and a date picker. Ending on some other day is
            // still the Edit button next to this one.
            // ⚠️ ONCE THE CAP HAS BITTEN, "End today" IS THE WRONG DEFAULT. An explicit end is
            // deliberately uncapped, so on a period started 20 days ago and never ended, tapping
            // "End today" would assert all 20 days — reversing the very bound the row just said had
            // stopped it, in the one state where the wearer is most likely to tap without reading.
            // Offer the honest default instead: end on the last day actually mirrored. Any other
            // day, longer or shorter, is still one tap away in Edit. (Adversarial review of this
            // change; `openPeriodHasReachedAutoExtendCap` is the same predicate the note uses.)
            if entry.end == nil {
                let capped = CyclePredictor.openPeriodHasReachedAutoExtendCap(start: entry.start,
                                                                              today: Date())
                let lastMirrored = CyclePredictor.periodMirrorLastDay(
                    start: entry.start, end: nil, today: Date(),
                    alreadyCoveredDays: entry.hkSampleUUIDs.count)
                Button(capped ? String(localized: "End \(lastMirrored.formatted(.dateTime.month().day()))")
                              : String(localized: "End today")) {
                    endPeriod(entry, on: capped ? lastMirrored : Date())
                }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .tint(Theme.accent)
            }
            // Edit button
            Button {
                editingEntry = entry
                showLogSheet = true
            } label: {
                Image(systemName: "pencil").foregroundStyle(.secondary)
            }
            .accessibilityLabel("Edit period")
            // Delete button — also removes the previously-written Apple Health sample(s) so a
            // deleted period doesn't leave an orphaned menstrual-flow entry in Health.
            Button(role: .destructive) {
                let store = LocalStore(modelContext)
                let staleUUIDs = (try? store.deletePeriodEntry(start: entry.start)) ?? []
                if !staleUUIDs.isEmpty {
                    Task { await HealthKitWriter().deleteMenstrualFlowSamples(uuidStrings: staleUUIDs) }
                }
            } label: {
                Image(systemName: "trash").foregroundStyle(.red.opacity(0.8))
            }
            .accessibilityLabel("Delete period")
        }
        .padding(.vertical, 2)
    }

    /// Say in plain words what happens to an unended period, because the previous behaviour
    /// (extending it silently, forever) is exactly what surprised a tester: they saw the in-app
    /// display stay correct while Apple Health kept receiving period days.
    @ViewBuilder
    private func openPeriodNote(_ entry: StoredPeriodEntry) -> some View {
        let capped = CyclePredictor.openPeriodHasReachedAutoExtendCap(start: entry.start,
                                                                      today: Date())
        Text(capped
             ? String(localized: "Stopped adding days after \(String(CyclePredictor.maxAutoExtendPeriodDays)) days. Use the End button, or Edit to set a different last day.")
             : String(localized: "Adds a day at a time until you end it, for up to \(String(CyclePredictor.maxAutoExtendPeriodDays)) days."))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    /// End an in-progress period today. Routed through the same `savePeriodEntry` the Edit sheet
    /// uses, so the clinical-change path — and with it the Apple Health re-write that trims the
    /// mirror to the stated end — behaves identically however the end date was set.
    private func endPeriod(_ entry: StoredPeriodEntry, on day: Date) {
        // A period cannot end before it began: if the row was somehow started in the future, end
        // it on its own start day rather than writing an inverted range.
        let end = max(cal.startOfDay(for: day), cal.startOfDay(for: entry.start))
        let store = LocalStore(modelContext)
        try? store.savePeriodEntry(start: entry.start, end: end,
                                   flowLevelRaw: entry.flowLevelRaw,
                                   symptoms: entry.symptoms, notes: entry.notes,
                                   originalStart: entry.start)
    }

    // MARK: Disclaimer footer

    private var disclaimerFooter: some View {
        Text("Cycle predictions are statistical estimates only. OpenCircuit is not a medical device. Do not use these estimates for contraception or medical decisions. If you have concerns about your menstrual health, consult a qualified healthcare professional.")
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 4)
    }
}

// MARK: - Period log sheet

struct PeriodLogSheet: View {
    @Environment(\.dismiss) private var dismiss

    /// Existing entry being edited, nil for a new entry.
    let editing: StoredPeriodEntry?
    /// Called on save with (start, end?, flowLevel, symptoms, notes).
    let onSave: (Date, Date?, FlowLevel, Set<PeriodSymptom>, String) throws -> Void

    @State private var startDate: Date
    @State private var hasEndDate: Bool
    @State private var endDate: Date
    @State private var flowLevel: FlowLevel
    @State private var selectedSymptoms: Set<PeriodSymptom>
    @State private var notes: String
    @State private var saveError: String? = nil

    /// App-facing flow level (mirrors StoredPeriodEntry.flowLevelRaw).
    enum FlowLevel: Int, CaseIterable {
        case light = 1, medium = 2, heavy = 3
        var label: String {
            switch self {
            case .light:  return String(localized: "Light")
            case .medium: return String(localized: "Medium")
            case .heavy:  return String(localized: "Heavy")
            }
        }
    }

    init(editing: StoredPeriodEntry?,
         onSave: @escaping (Date, Date?, FlowLevel, Set<PeriodSymptom>, String) throws -> Void) {
        self.editing = editing
        self.onSave = onSave

        let start = editing?.start ?? Calendar.current.startOfDay(for: Date())
        let end   = editing?.end
        let flow  = FlowLevel(rawValue: editing?.flowLevelRaw ?? 2) ?? .medium
        let syms  = Set(
            (editing?.symptoms ?? []).compactMap { PeriodSymptom(rawValue: $0) }
        )
        _startDate       = State(initialValue: start)
        _hasEndDate      = State(initialValue: end != nil)
        _endDate         = State(initialValue: end ?? start.addingTimeInterval(4 * 86_400))
        _flowLevel       = State(initialValue: flow)
        _selectedSymptoms = State(initialValue: syms)
        _notes           = State(initialValue: editing?.notes ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    DatePicker("Start date", selection: $startDate,
                               displayedComponents: .date)
                    Toggle("Log end date", isOn: $hasEndDate)
                    if hasEndDate {
                        DatePicker("End date", selection: $endDate,
                                   in: startDate...,
                                   displayedComponents: .date)
                    }
                } header: {
                    Text("Period")
                } footer: {
                    // The behaviour a tester was surprised by: without an end date the app keeps
                    // adding days on its own. Say so where the toggle actually is, not only on
                    // the row outside.
                    Text(hasEndDate
                         ? String(localized: "Apple Health gets one entry per day, from the start through the end date.")
                         : String(localized: "Without an end date this period keeps adding a day at a time — to Apple Health too — for up to \(String(CyclePredictor.maxAutoExtendPeriodDays)) days, then stops. You can end it any time."))
                }

                Section("Flow") {
                    Picker("Flow level", selection: $flowLevel) {
                        ForEach(FlowLevel.allCases, id: \.rawValue) { fl in
                            Text(fl.label).tag(fl)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Symptoms") {
                    ForEach(PeriodSymptom.allCases) { sym in
                        Toggle(sym.rawValue, isOn: Binding(
                            get: { selectedSymptoms.contains(sym) },
                            set: { on in
                                if on { selectedSymptoms.insert(sym) }
                                else  { selectedSymptoms.remove(sym) }
                            }
                        ))
                    }
                }

                Section("Notes") {
                    TextField("Optional notes", text: $notes, axis: .vertical)
                        .lineLimit(3...)
                }

                if let err = saveError {
                    Section {
                        Text(err).foregroundStyle(.red).font(.caption)
                    }
                }
            }
            .navigationTitle(editing == nil ? String(localized: "Log Period") : String(localized: "Edit Period"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                }
            }
        }
    }

    private func save() {
        do {
            let end = hasEndDate ? endDate : nil
            try onSave(startDate, end, flowLevel, selectedSymptoms, notes)
            dismiss()
        } catch {
            saveError = error.localizedDescription
        }
    }
}
