// The text box's model (#504, decisions 131j and 133g): Apple's ON-DEVICE language model
// (Foundation Models, `SystemLanguageModel.default`) lists what a typed message NAMES -- muscles or
// areas to train, kinds to avoid, areas to protect -- each with a quote from the message. Swift
// drops every entry whose quote is not in the message, then maps the rest to the builder's buttons
// (`WorkoutRequestReadingGlue.focusAndEmphasis`), so the model never chooses the focus and a vague
// message changes nothing. Greedy sampling; a fresh session per attempt; one retry and a 15 s
// timeout (the Kit's `WorkoutRequestReadingGlue`). The server-side model is never used. The message,
// the reply and errors are never logged, stored or put in diagnostics (`WorkoutBuilderSourceTests`
// greps this file).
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
    @Generable enum AreaWord: String, CaseIterable {
        case fullBody, upperBody, lowerBody, legs, push, pull, core
    }
    @Generable enum MuscleWord: String, CaseIterable {
        case chest, back, lats, shoulders, biceps, triceps, arms
        case quads, hamstrings, glutes, calves, abs
    }
    @Generable enum AreaChoice: String, CaseIterable {
        case shoulder, knee, lowerBack, wrist, hip, neck, elbow, ankle
    }
    @Generable enum EffortChoice: String, CaseIterable {
        case notStated, easier, normal, harder
    }

    /// A named thing plus the message words that name it. Swift checks the quote (decision 133g).
    @Generable struct AreaPick {
        @Guide(description: "One broad area or kind of training the message names.") // i18n: machine
        var name: AreaWord
        @Guide(description: "The exact words of the message that name it.") // i18n: machine
        var quote: String
    }
    @Generable struct MusclePick {
        @Guide(description: "One muscle or body part the message names.") // i18n: machine
        var name: MuscleWord
        @Guide(description: "The exact words of the message that name it.") // i18n: machine
        var quote: String
    }
    @Generable struct AvoidPick {
        @Guide(description: "One kind of exercise or body part the message says not to do.") // i18n: machine
        var name: AvoidWord
        @Guide(description: "The exact words of the message that say so.") // i18n: machine
        var quote: String
    }
    @Generable enum AvoidWord: String, CaseIterable {
        case upperBody, lowerBody, legs, push, pull, core
        case chest, back, lats, shoulders, biceps, triceps, arms
        case quads, hamstrings, glutes, calves, abs
    }
    @Generable struct SkipPick {
        @Guide(description: "A body area the message says hurts, or to avoid or protect.") // i18n: machine
        var area: AreaChoice
        @Guide(description: "The exact words of the message that say so.") // i18n: machine
        var quote: String
    }

    @Generable struct Form {
        @Guide(description: "Minutes the message states. 0 if it states none.", .range(0...240)) // i18n: machine
        var minutes: Int
        @Guide(description: "Only equipment the message names. notStated if it names none. noEquipment only if it says there is no equipment.", .maximumCount(9)) // i18n: machine
        var gear: [GearChoice]
        @Guide(description: "Broad areas or kinds of training the message asks for: full body, upper body, lower body, legs, push, pull, core. List each named one (upper body AND push when the message names both), each with its quote. Empty if it names none.", .maximumCount(4)) // i18n: machine
        var areas: [AreaPick]
        @Guide(description: "Every single muscle or body part the message names to train (chest AND shoulders when it names both), each with its quote. Empty if it names none.", .maximumCount(6)) // i18n: machine
        var muscles: [MusclePick]
        @Guide(description: "Kinds of exercise or body parts the message says NOT to do (no pulling, skip legs), each with its quote. Empty otherwise.", .maximumCount(4)) // i18n: machine
        var avoid: [AvoidPick]
        @Guide(description: "Body areas the message says hurt, or to avoid or protect, each with its quote. Wanting to TRAIN a muscle is never one. Empty unless the message names pain or an area to avoid.", .maximumCount(8)) // i18n: machine
        var skipped: [SkipPick]
        @Guide(description: "How hard, only if the message says so. Otherwise notStated.") // i18n: machine
        var effort: EffortChoice
    }

    func read(prompt: String) async throws -> WorkoutRequestReading {
        let model = SystemLanguageModel.default
        // A fresh session per attempt: a refused reply never sits in the retry's context.
        let session = LanguageModelSession(model: model, instructions: WorkoutRequestReadingGlue.instructions)
        let options = GenerationOptions(samplingMode: .greedy, maximumResponseTokens: 256)
        let form = try await session.respond(to: prompt, generating: Form.self, options: options).content
        return Self.reading(form, prompt: prompt)
    }

    /// The reading, with every quoted entry checked against the message (the prompt minus the
    /// fixed prefix): the model never adds what the person didn't write.
    static func reading(_ form: Form, prompt: String) -> WorkoutRequestReading {
        let message = prompt.hasPrefix(WorkoutRequestReadingGlue.prefix)
            ? String(prompt.dropFirst(WorkoutRequestReadingGlue.prefix.count)) : prompt
        // The model still names equipment the message doesn't ("chest day" came back with a bench), so
        // Swift reads it from the message (133l). The field stays: it keeps equipment out of the others.
        let gear = WorkoutRequestReadingGlue.namedGear(in: message)
        func words<P>(_ picks: [P], name: (P) -> String, quote: (P) -> String) -> Set<WorkoutRequestReadingGlue.TrainWord> {
            Set(picks.compactMap { pick in
                guard WorkoutRequestReadingGlue.quoted(quote(pick), in: message) else { return nil }
                return WorkoutRequestReadingGlue.TrainWord(rawValue: name(pick))
            })
        }
        let modelTrained = words(form.areas, name: \.name.rawValue, quote: \.quote)
            .filter { word in
                form.areas.contains { $0.name.rawValue == word.rawValue
                    && WorkoutRequestReadingGlue.areaNamed(word, inQuote: $0.quote) }
            }
            .union(words(form.muscles, name: \.name.rawValue, quote: \.quote))
        let modelAvoided = words(form.avoid, name: \.name.rawValue, quote: \.quote)
        let skipQuotes = form.skipped.filter { WorkoutRequestReadingGlue.quoted($0.quote, in: message) }.map(\.quote)
        let avoidQuotes = form.avoid.filter { WorkoutRequestReadingGlue.quoted($0.quote, in: message) }.map(\.quote)
        // The model's verified words plus Swift's own scan of the closed vocabulary (133g): the scan
        // catches the compact phrasings the model drops, and its negation check turns "no pulling"
        // into an avoided side.
        let scan = WorkoutRequestReadingGlue.scanned(message: message, consumedQuotes: skipQuotes + avoidQuotes)
        let trained = modelTrained.union(scan.trained.subtracting(scan.avoided))
        let avoided = modelAvoided.union(scan.avoided)
        let (focus, emphasis) = WorkoutRequestReadingGlue.focusAndEmphasis(trained: trained, avoided: avoided)
        let effort: WorkoutEffort? = form.effort == .notStated ? nil : WorkoutEffort(rawValue: form.effort.rawValue)
        let skipped = Set(form.skipped.compactMap { pick -> BodyArea? in
            guard WorkoutRequestReadingGlue.quoted(pick.quote, in: message) else { return nil }
            return BodyArea(rawValue: pick.area.rawValue)
        })
        return WorkoutRequestReading(minutes: form.minutes > 0 ? form.minutes : nil, gear: gear, focus: focus,
                                     emphasis: emphasis,
                                     wantsCore: WorkoutRequestReadingGlue.namesCore(trained: trained, avoided: avoided, focus: focus),
                                     skipped: skipped.isEmpty ? nil : skipped, effort: effort)
    }
}
#endif
