// PeriodLogIntent.swift — "Log Period" and "End Period" for Siri, Shortcuts, Spotlight and the
// Action button, so a period day reaches the cycle log without opening the app and its sheet.
//
// Same shape as the headache intents (Headache/HeadacheLogIntent.swift), and for the same reasons:
//   • APP target only, never `Shared/`: the widget extension has no access to the SwiftData store,
//     so a copy there could only write into an empty store nobody sees.
//   • `openAppWhenRun == false`: the system runs the intent in the app's own process, against the
//     real store, without showing UI.
//   • No Apple Health write here. The row is saved through `LocalStore.savePeriodEntry`, the same
//     write path as the in-app sheet, with `healthWritten == false`; the app's existing
//     `HealthKitWriter.flushMenstrualFlow` mirrors it on the next activation or sync.
//
// One difference from the headache intents, on purpose: these REQUIRE an unlocked phone
// (`authenticationPolicy = .requiresAuthentication`, set explicitly: the SDK's default measured
// `.alwaysAllowed`). A headache log only repeats what the speaker said, but these confirmations say
// whether a period is already logged or in progress, which is cycle data that someone holding a
// locked phone shouldn't be able to read back.
//
// What each run does to the stored periods is `PeriodQuickLogRule`'s decision (Kit, unit-tested);
// this file only applies it.

import AppIntents
import Foundation
import OpenCircuitKit
import SwiftData

// MARK: - The shared write path

enum PeriodQuickLog {

    /// `PeriodLogSheet.FlowLevel`'s raw value used when the user didn't state a flow: the same
    /// default the in-app sheet preselects and `StoredPeriodEntry.flowLevelRaw` declares. The
    /// confirmation says so, so the default never passes as something the user said.
    static let defaultFlowLevelRaw = 2

    /// Apply "Log Period" for `now`. `flowLevelRaw` is nil when the user didn't state a flow: a new
    /// period then gets the default, and an existing period keeps its flow (a quick log never
    /// overwrites a flow the user picked with one they didn't).
    @MainActor
    @discardableResult
    static func logToday(flowLevelRaw: Int?, now: Date = Date(), store: LocalStore,
                         calendar: Calendar = .current) throws -> PeriodQuickLogRule.LogDecision {
        let rows = try store.allPeriodEntries()
        let decision = PeriodQuickLogRule.logDecision(now: now, entries: rows.map(\.predictorEntry),
                                                      calendar: calendar)
        switch decision {
        case .start(let day):
            try store.savePeriodEntry(start: day, end: nil,
                                      flowLevelRaw: flowLevelRaw ?? defaultFlowLevelRaw,
                                      symptoms: [], notes: "")
        case .alreadyLogged(let start):
            // Only a newly stated, different flow changes anything; everything else is passed back
            // verbatim because `savePeriodEntry` assigns every field on an upsert.
            if let flowLevelRaw, let row = rows.first(where: { $0.start == start }),
               row.flowLevelRaw != flowLevelRaw {
                try store.savePeriodEntry(start: row.start, end: row.end, flowLevelRaw: flowLevelRaw,
                                          symptoms: row.symptoms, notes: row.notes)
            }
        case .extend(let start, let toDay):
            if let row = rows.first(where: { $0.start == start }) {
                try store.savePeriodEntry(start: row.start, end: toDay,
                                          flowLevelRaw: flowLevelRaw ?? row.flowLevelRaw,
                                          symptoms: row.symptoms, notes: row.notes)
            }
        }
        revealCycleLog()
        return decision
    }

    /// Apply "End Period" for `now`.
    @MainActor
    @discardableResult
    static func endToday(now: Date = Date(), store: LocalStore,
                         calendar: Calendar = .current) throws -> PeriodQuickLogRule.EndDecision {
        let rows = try store.allPeriodEntries()
        let decision = PeriodQuickLogRule.endDecision(now: now, entries: rows.map(\.predictorEntry),
                                                      calendar: calendar)
        if case .end(let start, let onDay) = decision,
           let row = rows.first(where: { $0.start == start }) {
            try store.savePeriodEntry(start: row.start, end: onDay, flowLevelRaw: row.flowLevelRaw,
                                      symptoms: row.symptoms, notes: row.notes)
            revealCycleLog()
        }
        return decision
    }

    /// Turn the cycle feature's settings toggle ON once a shortcut has stored a period. With it off,
    /// the Cycle Calendar card isn't drawn, so the row would sit where the user can't see, edit or
    /// delete it. Same reasoning as `HeadacheQuickLog.revealLog`: it only reveals the user's own log.
    private static func revealCycleLog() {
        UserDefaults.standard.set(true, forKey: HeadacheEngine.womensHealthEnabledKey)
    }
}

extension StoredPeriodEntry {
    /// The row as the Kit's date-only entry.
    var predictorEntry: CyclePredictor.PeriodEntry {
        CyclePredictor.PeriodEntry(start: start, end: end)
    }
}

// MARK: - Intent plumbing

/// The flow choices an intent can carry. Raw values are `StoredPeriodEntry.flowLevelRaw`'s, and the
/// labels match the sheet's `PeriodLogSheet.FlowLevel` (pinned by `PeriodLogIntentTests`).
enum PeriodFlowChoice: String, AppEnum {
    case light
    case medium
    case heavy

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Flow"
    static let caseDisplayRepresentations: [PeriodFlowChoice: DisplayRepresentation] = [
        .light: "Light",
        .medium: "Medium",
        .heavy: "Heavy",
    ]

    var flowLevelRaw: Int {
        switch self {
        case .light:  return 1
        case .medium: return 2
        case .heavy:  return 3
        }
    }
}

/// Confirmation wording. Each case is a whole sentence; the flow line is a separate sentence with
/// the flow label after a colon, so no translation has to inflect a word slotted into a sentence.
enum PeriodQuickLogCopy {
    static func day(_ date: Date) -> String {
        date.formatted(date: .abbreviated, time: .omitted)
    }

    static func flowLabel(_ raw: Int) -> String {
        (PeriodLogSheet.FlowLevel(rawValue: raw) ?? .medium).label
    }

    static func logDialog(_ decision: PeriodQuickLogRule.LogDecision, statedFlowRaw: Int?) -> String {
        let main: String
        switch decision {
        case .start(let d):
            main = String(localized: "Logged the start of your period on \(day(d)).")
        case .alreadyLogged(let start):
            main = String(localized: "Your period from \(day(start)) is already logged.")
        case .extend(let start, _):
            main = String(localized: "Added today to your period from \(day(start)).")
        }
        let flow: String
        if let statedFlowRaw {
            flow = String(localized: "Flow: \(flowLabel(statedFlowRaw)).")
        } else if case .start = decision {
            flow = String(localized: "Flow: \(flowLabel(PeriodQuickLog.defaultFlowLevelRaw)) (the default). You can change it in OpenCircuit.")
        } else {
            return main
        }
        return main + " " + flow
    }

    static func endDialog(_ decision: PeriodQuickLogRule.EndDecision) -> String {
        switch decision {
        case .end(let start, let onDay):
            return String(localized: "Your period from \(day(start)) now ends on \(day(onDay)).")
        case .alreadyEnded:
            return String(localized: "Your period already ends today.")
        case .openTooLong(let start):
            return String(localized: "Your period from \(day(start)) started too long ago to end from here. Set its last day in OpenCircuit.")
        case .nothingToEnd:
            return String(localized: "There’s no period in progress to end.")
        }
    }
}

// MARK: - Log Period

/// Record that today is a period day: starts a period, or continues the one in progress.
struct LogPeriodIntent: AppIntent {
    static let title: LocalizedStringResource = "Log Period"
    static let description = IntentDescription(
        "Records today as a period day in your OpenCircuit cycle log. Starts a new period, or continues the one you already logged.",
        categoryName: "Cycle Tracking",
        searchKeywords: ["period", "menstruation", "cycle", "flow", "log"])

    static let openAppWhenRun = false
    /// Unlock first: the reply says whether a period is already logged (see the file header).
    static let authenticationPolicy = IntentAuthenticationPolicy.requiresAuthentication

    @Parameter(title: "Flow",
               description: "Optional. Leave this empty to use Medium for a new period, or keep the flow already logged.")
    var flow: PeriodFlowChoice?

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = try quickLogStore()
        let decision = try PeriodQuickLog.logToday(flowLevelRaw: flow?.flowLevelRaw, store: store)
        return .result(dialog: IntentDialog(stringLiteral:
            PeriodQuickLogCopy.logDialog(decision, statedFlowRaw: flow?.flowLevelRaw)))
    }
}

// MARK: - End Period

/// Record today as the last day of the period in progress.
struct EndPeriodIntent: AppIntent {
    static let title: LocalizedStringResource = "End Period"
    static let description = IntentDescription(
        "Sets today as the last day of the period in progress in your OpenCircuit cycle log.",
        categoryName: "Cycle Tracking",
        searchKeywords: ["period", "menstruation", "cycle", "end", "ended"])

    static let openAppWhenRun = false
    /// Unlock first: the reply says whether a period is in progress (see the file header).
    static let authenticationPolicy = IntentAuthenticationPolicy.requiresAuthentication

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let store = try quickLogStore()
        let decision = try PeriodQuickLog.endToday(store: store)
        return .result(dialog: IntentDialog(stringLiteral: PeriodQuickLogCopy.endDialog(decision)))
    }
}
