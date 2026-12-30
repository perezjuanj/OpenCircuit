import SwiftUI
import OpenCircuitKit

/// Vibration + wake-up alarm settings for a Gen 3 ring.
///
/// Reached only from `DeviceInfoView`, and only while a Gen 3 is connected — the motor command is
/// confirmed on Gen 3 and nowhere else (`RingVibration.isSupported`), so the whole screen stays
/// hidden rather than offering controls that might do nothing on other models.
///
/// The copy here is deliberately blunt about what the alarm can and cannot promise. iOS gives an
/// app no way to run code at a wall-clock instant in the background, so the ring buzz is
/// best-effort and the notification is the guaranteed part. Telling the user that plainly is
/// cheaper than having them discover it by oversleeping.
struct RingVibrationView: View {
    var session: RingSession?

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    /// Not `@State`: the controller is a shared singleton whose state lives in UserDefaults, so
    /// there is nothing for SwiftUI to observe. `alarm` below is the editable copy the view drives.
    private var controller: RingAlarmController { .shared }
    @State private var alarm = RingAlarmController.shared.alarm
    @State private var alarmAuthState = RingAlarmController.shared.systemAlarmAuthState
    @State private var testMessage: String?
    @State private var testFailed = false
    @State private var alarmRefreshTick = 0

    private static let weekdaySymbols: [(index: Int, label: String)] = {
        let symbols = Calendar.current.shortWeekdaySymbols  // index 0 == Sunday == weekday 1
        return (1...7).map { ($0, symbols[$0 - 1]) }
    }()

    var body: some View {
        List {
            alertsSection
            alarmSection
            if alarm.isEnabled {
                repeatSection
                if alarm.wakeMode != .alarm || alarmAuthState != .authorized {
                    patternSection
                }
                reliabilitySection
            }
            testSection
        }
        .navigationTitle("Vibration")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            syncFromController()
        }
        .onChange(of: scenePhase) { _, phase in
            guard phase == .active else { return }
            syncFromController()
        }
        .onReceive(NotificationCenter.default.publisher(for: RingAlarmController.stateDidChangeNotification)) { _ in
            syncFromController()
        }
        .onChange(of: alarm) { _, newValue in
            guard newValue != controller.alarm else { return }
            controller.alarm = newValue
            alarmAuthState = controller.systemAlarmAuthState
            session?.recheckRingAlarm()
        }
    }

    private func syncFromController() {
        let latest = controller.alarm
        if latest != alarm {
            alarm = latest
        }
        alarmAuthState = controller.systemAlarmAuthState
        alarmRefreshTick += 1
    }

    // MARK: - App alerts

    private var alertsSection: some View {
        Section {
            Toggle(isOn: Binding(get: { controller.buzzAlertsEnabled },
                                 set: { controller.buzzAlertsEnabled = $0 })) {
                Label("Buzz for app alerts", systemImage: "bell.and.waves.left.and.right")
            }
        } header: {
            Text("Notifications")
        } footer: {
            Text("Adds a buzz on the ring whenever OpenCircuit sends you a notification — move and wear reminders, bedtime, and health alerts. It follows the settings those already have, including quiet hours, so it can't produce a buzz you weren't going to get a notification for. Skipped while the ring is charging or busy syncing.")
        }
    }

    // MARK: - Alarm

    private var alarmSection: some View {
        Section {
            Toggle(isOn: $alarm.isEnabled) {
                Label("Wake-up alarm", systemImage: "alarm")
            }
            let _ = alarmRefreshTick
            if let pending = controller.pendingPhoneAlarmAt {
                VStack(alignment: .leading, spacing: 8) {
                    Label {
                        Text("Phone alarm at \(pending.formatted(date: .omitted, time: .shortened))")
                    } icon: {
                        Image(systemName: "alarm.waves.left.and.right")
                            .foregroundStyle(.orange)
                    }
                    .font(.subheadline)
                    Button(role: .destructive) {
                        controller.cancelPendingPhoneAlarm()
                        alarmRefreshTick += 1
                    } label: {
                        Text("I'm awake — cancel")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
            }
            if alarm.isEnabled {
                if alarmAuthState == .authorized {
                    wakeModePicker
                    if alarm.wakeMode == .both {
                        Picker(selection: $alarm.alarmDelayMinutes) {
                            Text("At same time").tag(0)
                            ForEach([1, 2, 3, 5, 10], id: \.self) { minutes in
                                Text("\(String(minutes)) min").tag(minutes)
                            }
                        } label: {
                            Text("Alarm after buzz")
                        }
                    }
                } else if alarmAuthState == .notDetermined {
                    VStack(alignment: .leading, spacing: 4) {
                        Button {
                            Task {
                                _ = await controller.requestSystemAlarmAuthorization()
                                alarmAuthState = controller.systemAlarmAuthState
                                alarmRefreshTick += 1
                            }
                        } label: {
                            Label("Allow iPhone alarms", systemImage: "alarm")
                        }
                        Text("Optional: unlock Alarm and Both modes on iOS 26+.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                } else if alarmAuthState == .denied {
                    Text("iPhone alarms are off in Settings — using ring buzz and backup alert.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Toggle("Smart wake window",
                       isOn: Binding(
                        get: { alarm.clampedSmartWindowMinutes > 0 },
                        set: { enabled in
                            alarm.smartWindowMinutes = enabled
                                ? (alarm.clampedSmartWindowMinutes > 0 ? alarm.clampedSmartWindowMinutes : 30)
                                : 0
                        }
                       ))
                if alarm.clampedSmartWindowMinutes > 0 {
                    DatePicker("From",
                               selection: Binding(get: { smartStartDate }, set: { setSmartStartDate($0) }),
                               displayedComponents: .hourAndMinute)
                    DatePicker("To",
                               selection: Binding(get: { alarmDate }, set: { setSmartEndDate($0) }),
                               displayedComponents: .hourAndMinute)
                    smartWindowPresetRow
                } else {
                    DatePicker("Time",
                               selection: Binding(get: { alarmDate }, set: { setAlarmDate($0) }),
                               displayedComponents: .hourAndMinute)
                }
                // Shortcuts' Set Wake Alarm (#260, decision 52g): "Once" for a one-shot, "Set by
                // Shortcuts" while the alarm still holds what it set.
                if let note = ShortcutRingAlarmStore().note(alarm: alarm, oneShot: controller.oneShotOccurrence) {
                    Text(note).font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Alarm")
        } footer: {
            if alarm.isEnabled, let range = smartWindowRangeText {
                Text("Wakes you when you move between \(range).")
            } else if alarm.isEnabled, let next = controller.nextFireDate() {
                Text("Next alarm \(next.formatted(date: .abbreviated, time: .shortened)).")
            } else {
                Text("The ring buzzes to wake you without making a sound — useful if someone else is asleep next to you.")
            }
        }
    }

    @ViewBuilder
    private var wakeModePicker: some View {
        let picker = Picker(selection: $alarm.wakeMode) {
            Text("Buzz").tag(RingWakeMode.buzz)
            Text("Alarm").tag(RingWakeMode.alarm)
            Text("Both").tag(RingWakeMode.both)
        } label: {
            Text("Wake mode")
        }
        if dynamicTypeSize.isAccessibilitySize {
            picker.pickerStyle(.menu)
        } else {
            picker.pickerStyle(.segmented)
        }
    }

    @ViewBuilder
    private var smartWindowPresetRow: some View {
        let presets = [15, 30, 45, 60]
        if dynamicTypeSize.isAccessibilitySize {
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 6) {
                ForEach(presets, id: \.self) { minutes in
                    smartWindowPresetButton(minutes)
                }
            }
            .padding(.vertical, 2)
        } else {
            HStack(spacing: 6) {
                ForEach(presets, id: \.self) { minutes in
                    smartWindowPresetButton(minutes)
                }
            }
            .padding(.vertical, 2)
        }
    }

    private func smartWindowPresetButton(_ minutes: Int) -> some View {
        let selected = alarm.clampedSmartWindowMinutes == minutes
        return Button {
            alarm.smartWindowMinutes = minutes
        } label: {
            Text("\(String(minutes)) min")
                .font(.caption.weight(.medium))
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
    }

    private var repeatSection: some View {
        Section {
            if dynamicTypeSize.isAccessibilitySize {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 6) {
                    ForEach(Self.weekdaySymbols, id: \.index) { day in
                        weekdayButton(day)
                    }
                }
                .padding(.vertical, 2)
            } else {
                HStack(spacing: 6) {
                    ForEach(Self.weekdaySymbols, id: \.index) { day in
                        weekdayButton(day)
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text("Repeat")
        } footer: {
            Text(alarm.weekdays.isEmpty
                 ? String(localized: "Every day. Tap days to limit it to some of them.")
                 : String(localized: "Tap to add or remove days. Clear them all for every day."))
        }
    }

    private func weekdayButton(_ day: (index: Int, label: String)) -> some View {
        let on = alarm.repeats(onWeekday: day.index)
        return Button {
            toggle(weekday: day.index)
        } label: {
            Text(day.label)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(maxWidth: .infinity, minHeight: 34)
                .background(on ? Color.accentColor.opacity(0.18) : Color.clear)
                .foregroundStyle(on ? Color.accentColor : Color.secondary)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(day.label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var patternSection: some View {
        Section {
            Picker("Pattern", selection: $alarm.pattern) {
                ForEach(VibrationPattern.allCases, id: \.self) { pattern in
                    Text(pattern.displayName).tag(pattern)
                }
            }
            Stepper(value: $alarm.burstCount, in: 1...10) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Repeat buzz")
                        Text("\(alarm.burstCount)×").foregroundStyle(.secondary)
                    }
                } else {
                    HStack {
                        Text("Repeat buzz")
                        Spacer()
                        Text("\(alarm.burstCount)×").foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            Text("How it buzzes")
        } footer: {
            Text(alarm.pattern.displayDetail
                 + String(localized: " Repeating it a few times, a few seconds apart, makes it harder to sleep through."))
        }
    }

    // MARK: - The honest part

    private var reliabilitySection: some View {
        let _ = alarmRefreshTick
        let forceBackup = controller.requiresBackupNotification(for: alarm)
        return Section {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: Binding(
                    get: { forceBackup || alarm.backupNotification },
                    set: { alarm.backupNotification = $0 }
                )) {
                    Label("Backup alert", systemImage: "bell.badge")
                }
                .disabled(forceBackup)
                if forceBackup {
                    Text("Kept on because an iPhone alarm isn't confirmed.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if let outcome = controller.lastOutcome, let at = controller.lastOutcomeAt {
                VStack(alignment: .leading, spacing: 3) {
                    Text(outcome).font(.caption)
                    Text(at.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }
            if let sensor = controller.smartSensorSummary {
                Text(verbatim: sensor)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Reliability")
        } footer: {
            // Say this plainly. The mechanism genuinely cannot guarantee the buzz, and a user who
            // finds that out by oversleeping is worse off than one who reads it here.
            Text("The ring buzz is best-effort. iPhone apps can't run at an exact time in the background, so OpenCircuit buzzes the ring at the first moment it hears from it at or after your alarm — usually within a minute or two, and not at all if the ring is charging, disconnected, or you've swiped the app closed. The backup alert is a normal iPhone notification scheduled by iOS itself, so it always arrives. Leave it on unless you have another alarm you trust.")
        }
    }

    private var testSection: some View {
        Section {
            Button {
                let failure = controller.testBuzz(session: session)
                testFailed = failure != nil
                testMessage = failure ?? String(localized: "Sent. You should feel the ring buzz now.")
            } label: {
                Label("Buzz Ring Now", systemImage: "waveform")
            }
            .disabled(session?.ready != true)
            if let testMessage {
                Text(testMessage)
                    .font(.caption)
                    .foregroundStyle(testFailed ? Color.orange : Color.secondary)
            }
        } footer: {
            Text("The ring confirms it received the command, but it can't tell us the motor actually ran — if you don't feel anything, the ring is the place to check.")
        }
    }

    // MARK: - Binding helpers

    private var alarmDate: Date {
        Calendar.current.date(bySettingHour: alarm.hour, minute: alarm.minute, second: 0,
                              of: Date()) ?? Date()
    }

    private var smartWindowRangeText: String? {
        let minutes = alarm.clampedSmartWindowMinutes
        guard minutes > 0 else { return nil }
        return "\(smartStartDate.formatted(date: .omitted, time: .shortened)) – \(alarmDate.formatted(date: .omitted, time: .shortened))"
    }

    private var smartStartDate: Date {
        let start = alarm.smartWindowStartComponents
        return Calendar.current.date(bySettingHour: start.hour, minute: start.minute, second: 0,
                                     of: Date()) ?? Date()
    }

    private func setAlarmDate(_ date: Date) {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        alarm.hour = parts.hour ?? alarm.hour
        alarm.minute = parts.minute ?? alarm.minute
    }

    private func setSmartStartDate(_ date: Date) {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        guard let h = parts.hour, let m = parts.minute else { return }
        alarm.setSmartWindowStart(hour: h, minute: m)
    }

    private func setSmartEndDate(_ date: Date) {
        let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
        guard let h = parts.hour, let m = parts.minute else { return }
        alarm.setSmartWindowEnd(hour: h, minute: m)
    }

    /// Toggling the last remaining day gives EVERY day, not an alarm that never fires — an empty
    /// set means daily (`RingAlarm.repeats(onWeekday:)`), and silently arming a seven-day alarm is
    /// friendlier than leaving an enabled alarm that can never go off.
    private func toggle(weekday: Int) {
        var days = alarm.weekdays
        if days.isEmpty {
            // Currently "every day" — the first tap means "only this day".
            days = [weekday]
        } else if days.contains(weekday) {
            days.remove(weekday)
        } else {
            days.insert(weekday)
        }
        if days.count == 7 { days = [] }
        alarm.weekdays = days
    }
}
