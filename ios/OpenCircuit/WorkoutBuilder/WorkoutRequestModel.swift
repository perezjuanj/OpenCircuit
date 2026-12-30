// The text box's model (#504, decision 131j): Apple's ON-DEVICE language model (Foundation Models,
// `SystemLanguageModel.default`) turns a typed message into the builder's buttons. Guided generation
// into a struct with exactly the request's fields plus "not stated" values; greedy sampling; a fresh
// session per attempt; one retry and a 15 s timeout (the Kit's `WorkoutRequestReadingGlue`). The
// server-side model is never used. The message, the reply and errors are never logged, stored or put
// in diagnostics (`WorkoutBuilderSourceTests` greps this file).
//
// Shown only when the model is available AND supports the app's language. Weak-linked: the app still
// runs on iOS 17.

import Foundation
import OpenCircuitKit
#if canImport(FoundationModels)
import FoundationModels
#endif

enum WorkoutRequestModel {
    /// The language the app's screens are in (not only the phone's region).
    static var appLocale: Locale { Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en") }

    /// The text box shows only when this is true.
    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            let model = SystemLanguageModel.default
            return model.isAvailable && model.supportsLocale(appLocale)
        }
        #endif
        return false
    }

    /// The live reader, or nil below iOS 26.
    static func reader() -> (any WorkoutRequestReader)? {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) { return OnDeviceRequestReader() }
        #endif
        return nil
    }
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
struct OnDeviceRequestReader: WorkoutRequestReader {

    @Generable enum GearChoice: String, CaseIterable {
        case notStated
        case dumbbells, barbell, kettlebell, bench, bands, pullUpBar, cables, machines
        case noEquipment, fullGym
    }
    @Generable enum FocusChoice: String, CaseIterable {
        case notStated, fullBody, upperBody, lowerBody, push, pull, core
    }
    @Generable enum AreaChoice: String, CaseIterable {
        case shoulder, knee, lowerBack, wrist, hip, neck, elbow, ankle
    }
    @Generable enum EffortChoice: String, CaseIterable {
        case notStated, easier, normal, harder
    }

    @Generable struct Form {
        @Guide(description: "Minutes the message states. 0 if it states none.", .range(0...240)) // i18n: machine
        var minutes: Int
        @Guide(description: "Only equipment the message names. notStated if it names none. noEquipment only if it says there is no equipment.") // i18n: machine
        var gear: [GearChoice]
        @Guide(description: "What to train, only if the message says so. Otherwise notStated. If it names both a broad area (upper/lower body) and a narrower push/pull/core word inside it, pick the narrower one.") // i18n: machine
        var focus: FocusChoice
        @Guide(description: "Body areas the message explicitly says to skip, protect, or that hurt. Wanting to TRAIN a muscle (legs, hamstrings, glutes, chest, back, shoulders, arms) is not a reason to list it or a nearby joint. Empty unless the message names pain or an area to avoid.") // i18n: machine
        var skipped: [AreaChoice]
        @Guide(description: "How hard, only if the message says so. Otherwise notStated.") // i18n: machine
        var effort: EffortChoice
    }

    func read(prompt: String) async throws -> WorkoutRequestReading {
        let model = SystemLanguageModel.default
        // A fresh session per attempt: a refused reply never sits in the retry's context.
        let session = LanguageModelSession(model: model, instructions: WorkoutRequestReadingGlue.instructions)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 200)
        let form = try await session.respond(to: prompt, generating: Form.self, options: options).content
        return Self.reading(form)
    }

    static func reading(_ form: Form) -> WorkoutRequestReading {
        var gear: Set<Gear>?
        // A vague message often came back with a gear pick it never named; "notStated" is its way out.
        let named = form.gear.filter { $0 != .notStated }
        if !named.isEmpty {
            if named.contains(.fullGym) {
                gear = Set(Gear.allCases)
            } else {
                gear = Set(named.compactMap { Gear(rawValue: $0.rawValue) })
            }
        }
        let focus: WorkoutFocus? = form.focus == .notStated ? nil : WorkoutFocus(rawValue: form.focus.rawValue)
        let effort: WorkoutEffort? = form.effort == .notStated ? nil : WorkoutEffort(rawValue: form.effort.rawValue)
        let skipped = Set(form.skipped.compactMap { BodyArea(rawValue: $0.rawValue) })
        return WorkoutRequestReading(minutes: form.minutes > 0 ? form.minutes : nil, gear: gear, focus: focus,
                                     skipped: skipped.isEmpty ? nil : skipped, effort: effort)
    }
}
#endif
