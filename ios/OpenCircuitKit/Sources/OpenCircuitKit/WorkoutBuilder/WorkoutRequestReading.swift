// The text box of the workout builder (#504, decision 131j). Apple's on-device model turns a typed
// message into the builder's buttons, nothing else: no exercise names, no numbers of its own, no advice.
// The model itself lives in the app (Foundation Models, iOS 26); this is the model-free glue around it,
// so the rules are tested with a stub: the prefix, the 200-character cap, "not stated" keeping the
// current value, minutes clamped to the buttons, one retry with a fresh session, and a 15 s timeout.
//
// The message, the reply and any error are never logged, stored or put in diagnostics.

import Foundation

/// What the model read from a message. nil (or empty for a list) = not stated.
public struct WorkoutRequestReading: Equatable, Sendable {
    public var minutes: Int?
    /// nil = not stated. The empty set = "no equipment" was stated.
    public var gear: Set<Gear>?
    public var focus: WorkoutFocus?
    /// A named muscle to lean into (decision 133f), carried with the focus.
    public var emphasis: WorkoutEmphasis?
    /// true = abs were named beside another focus (133m), carried with the focus.
    public var wantsCore: Bool?
    /// nil, empty or every area = not stated.
    public var skipped: Set<BodyArea>?
    public var effort: WorkoutEffort?

    public init(minutes: Int? = nil, gear: Set<Gear>? = nil, focus: WorkoutFocus? = nil,
                emphasis: WorkoutEmphasis? = nil, wantsCore: Bool? = nil, skipped: Set<BodyArea>? = nil,
                effort: WorkoutEffort? = nil) {
        self.minutes = minutes
        self.gear = gear
        self.focus = focus
        self.emphasis = emphasis
        self.wantsCore = wantsCore
        self.skipped = skipped
        self.effort = effort
    }

    /// `current` with every stated field replaced. Not stated keeps the current value; minutes are
    /// clamped to 15...90 on the 5-minute grid. A stated focus carries its emphasis (or none), so a
    /// leftover emphasis never rides into a different focus.
    public func applied(to current: WorkoutRequest) -> WorkoutRequest {
        var out = current
        if let minutes, minutes > 0 { out.minutes = WorkoutRequest.clampMinutes(minutes) }
        if let gear {
            // A bench alone is an addition to what the person has, not all of it ("chest day with a bench").
            out.gear = gear == [.bench] ? (current.gear ?? []).union(gear) : gear
        }
        if let focus {
            out.focus = focus
            out.emphasis = emphasis
            out.wantsCore = wantsCore
        } else if let emphasis {
            out.emphasis = emphasis
        }
        // Every area at once is a misreading ("I'm wiped, something light" came back so), never a wish.
        if let skipped, !skipped.isEmpty, skipped.count < BodyArea.allCases.count { out.skipped = skipped }
        if let effort { out.effort = effort }
        return out
    }

    /// Which fields were stated, for "set effort" bookkeeping in the screen.
    public var statesEffort: Bool { effort != nil }
}

extension WorkoutRequest {
    /// One of the five options, for "which ones did the person choose".
    public enum Field: CaseIterable, Hashable, Sendable {
        case minutes, gear, focus, skipped, effort
    }

    /// The options whose value differs between this request and `other`. The emphasis rides with the
    /// focus: they change and are kept together.
    public func changedFields(to other: WorkoutRequest) -> Set<Field> {
        var out: Set<Field> = []
        if minutes != other.minutes { out.insert(.minutes) }
        if gear != other.gear { out.insert(.gear) }
        if focus != other.focus || emphasis != other.emphasis || wantsCore != other.wantsCore { out.insert(.focus) }
        if skipped != other.skipped { out.insert(.skipped) }
        if effort != other.effort { out.insert(.effort) }
        return out
    }

    /// This request with `fields` taken from `theirs`: the options the person chose stay as they set
    /// them, even when a choice was changed and then changed back to where it was.
    public func keeping(_ fields: Set<Field>, from theirs: WorkoutRequest) -> WorkoutRequest {
        var out = self
        if fields.contains(.minutes) { out.minutes = theirs.minutes }
        if fields.contains(.gear) { out.gear = theirs.gear }
        if fields.contains(.focus) {
            out.focus = theirs.focus
            out.emphasis = theirs.emphasis
            out.wantsCore = theirs.wantsCore
        }
        if fields.contains(.skipped) { out.skipped = theirs.skipped }
        if fields.contains(.effort) { out.effort = theirs.effort }
        return out
    }

    /// This request, except that whatever the person changed while a message was being read
    /// (`asked` became `current`) stays as they set it: their later choice wins over a late answer.
    /// Compares end states only; a caller that saw each choice uses `keeping(_:from:)`.
    public func keeping(changesFrom asked: WorkoutRequest, to current: WorkoutRequest) -> WorkoutRequest {
        keeping(asked.changedFields(to: current), from: current)
    }
}

/// One attempt at reading a message. The app's Foundation Models reader opens a fresh session per call.
public protocol WorkoutRequestReader: Sendable {
    func read(prompt: String) async throws -> WorkoutRequestReading
}

public enum WorkoutRequestReadingGlue {
    /// Bare gym messages were refused by the system's safety filter 5 times in 10; labelled ones 0 in
    /// 10 (spike, 2026-12-29). Pinned by a test.
    public static let prefix = "Workout request from a gym app user: " // i18n: machine
    public static let maxCharacters = 200
    public static let timeout: Duration = .seconds(15)
    /// One retry, with a fresh session.
    public static let attempts = 2

    /// Instructions for the session. The model fills a form; it never advises and never chooses the
    /// focus (Swift maps the named muscles, decision 133g). Wording matters to the system's safety
    /// filter: the first wording here told the model to "copy the exact words" into each quote and
    /// was refused ("May contain sensitive content") on 6 of 6 short gym messages; a softer "the
    /// quote field holds the message words" still refused 3 of 6; saying nothing about quotes in the
    /// instructions and leaving them to each field's schema description: 0 of 6, and 0 refusals over
    /// the 60 dev messages (real-model probe, 2026-12-30, `reqprobe-focus/protoD`).
    // i18n: machine (model instructions stay English, like TodayBrief, 99d)
    public static let instructions = """
    Extract workout preferences from the person's message. Never guess: anything the message does \
    not say is notStated or an empty list. Naming a muscle or body part to TRAIN (legs, hamstrings, \
    chest, back, arms) is never a reason to list a body area to skip. List a body area to skip only \
    when the message says it hurts, or to avoid or protect it. When the message says NOT to do a \
    kind of exercise, put that kind in avoid.
    """

    /// The words the model may list as named-to-train or named-to-avoid (133g). Swift maps them to
    /// the focus and emphasis; the model never picks either directly.
    public enum TrainWord: String, CaseIterable, Sendable {
        case fullBody, upperBody, lowerBody, push, pull, core
        case chest, back, lats, shoulders, biceps, triceps, arms
        case legs, quads, hamstrings, glutes, calves, abs
    }

    /// Case-, diacritic- and punctuation-insensitive "the quote really is in the message". Entries
    /// that fail it are dropped: the model proves every listed word with the text it read (133g),
    /// which stops invented values on vague messages.
    public static func quoted(_ quote: String, in message: String) -> Bool {
        let q = folded(quote)
        guard !q.isEmpty else { return false }
        return folded(message).contains(q)
    }

    /// The quote must also NAME a broad area for the area words (fullBody, upperBody, lowerBody,
    /// legs, push, pull, core): their vocabulary is closed across the app's six languages, so Swift
    /// can check it, and the model otherwise classifies a vague message into an area it never named
    /// ("surprise me" came back fullBody with a passing quote). Muscle words stay unchecked: their
    /// slang is open (hammies, ischios, Po), and a wrong muscle only biases picks inside the focus.
    /// Matching is word-boundary-at-start on folded text, so "Beintag" and "piernas" match "bein"
    /// and "pierna", but "college" never matches "leg".
    public static func areaNamed(_ word: TrainWord, inQuote quote: String) -> Bool {
        guard let needles = areaNeedles[word] else { return true }
        let q = " " + folded(quote)
        return needles.contains { q.contains(" " + $0) }
    }

    private static let areaNeedles: [TrainWord: [String]] = [
        .fullBody: ["full body", "fullbody", "whole body", "total body", "ganzkorper", "ganzer korper",
                    "ganzen korper", "todo el cuerpo", "cuerpo completo", "cuerpo entero", "tout le corps",
                    "corps entier", "corps complet", "tutto il corpo", "corpo intero", "allenamento completo",
                    "treino completo", "corpo inteiro", "corpo todo"],
        .upperBody: ["upper body", "upperbody", "oberkorper", "tren superior", "parte superior", "torso",
                     "haut du corps", "parte superiore", "parte de cima", "membros superiores", "superiores"],
        .lowerBody: ["lower body", "lowerbody", "unterkorper", "tren inferior", "parte inferior",
                     "bas du corps", "parte inferiore", "membros inferiores", "inferiores",
                     "leg", "bein", "pierna", "jambe", "gamba", "gambe", "perna"],
        .legs: ["leg", "bein", "pierna", "jambe", "gamba", "gambe", "perna"],
        .push: ["push", "press", "pressa", "druck", "drucken", "empuj", "empurr", "pousse", "developpe", "spint", "spingere"],
        .pull: ["pull", "zieh", "zug", "tiron", "tirar", "tirage", "tirer", "trazion", "traction", "traccion", "tirata", "puxa", "puxar", "jalon", "rema", "remo", "remad", "row", "ruder"],
        .core: ["core", "abs", "abdom", "addom", "bauch", "rumpf", "gainage", "plank", "obliqu", "crunch", "six pack", "sixpack"],
    ]

    static func folded(_ s: String) -> String {
        let f = s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        let parts = f.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return parts.joined(separator: " ")
    }

    /// Decision 133g taken to its end: Swift also READS the closed vocabulary straight from the
    /// message. The model kept returning empty lists for compact phrasings ("Brusttag", "du tirage",
    /// "giornata di spinta"), yet every one of those words is in the closed lists below, so the scan
    /// recognizes them deterministically and the model's verified words are unioned on top. Words
    /// inside a skip or avoid quote never count ("my shoulder's been bugging me" trains nothing),
    /// and a negator within the three words before a needle flips it to avoided ("nichts fürs
    /// Drücken", "pas de développé", "no pulling").
    public static func scanned(message: String, consumedQuotes: [String])
        -> (trained: Set<TrainWord>, avoided: Set<TrainWord>) {
        var m = " " + folded(message) + " "
        for quote in consumedQuotes {
            let q = folded(quote)
            if !q.isEmpty { m = m.replacingOccurrences(of: q, with: " ") }
        }
        var trained = Set<TrainWord>()
        var avoided = Set<TrainWord>()
        for (word, needles) in areaNeedles.merging(muscleNeedles, uniquingKeysWith: { a, _ in a }) {
            for needle in needles {
                guard let r = m.range(of: " " + needle) else { continue }
                let matchedWord = m[m.index(after: r.lowerBound)...].prefix { $0 != " " }
                // "back squat" names legs, not the back; pt "quadril" is the hip, not the quads.
                if word == .back {
                    let after = m[r.upperBound...].split(separator: " ").first.map(String.init) ?? ""
                    if after.hasPrefix("squat") || matchedWord.dropFirst(4).hasPrefix("squat") { continue }
                }
                if word == .quads, matchedWord.hasPrefix("quadril") { continue }
                // En "leg" must be the word itself: it "leggero" and fr "léger" are not leg days.
                // De "bein" likewise never fires on "beinahe"/"beinhaltet".
                if needle == "leg", !["leg", "legs"].contains(String(matchedWord)) { continue }
                if needle == "bein", matchedWord.hasPrefix("beinah") || matchedWord.hasPrefix("beinhalt") { continue }
                let before = m[..<r.lowerBound].split(separator: " ").suffix(3).map(String.init)
                if before.contains(where: negators.contains) {
                    avoided.insert(word)
                } else {
                    trained.insert(word)
                }
                break
            }
        }
        return (trained, avoided)
    }

    static let negators: Set<String> = [
        "no", "not", "dont", "without", "nothing", "none", "never", "avoid", "skip",
        "kein", "keine", "keinen", "nicht", "nichts", "ohne",
        "sin", "nada", "evita", "evitar", "evito",
        "pas", "sans", "aucun", "aucune", "rien", "eviter", "evitez",
        "senza", "niente", "evitare",
        "sem", "nao",
    ]

    /// The muscle words' closed vocabulary (folded, matched at a word start). Deliberately without
    /// the words that collide with everyday talk ("curl" would catch leg curls, "po" would catch
    /// "position"), and "back"/"espalda"/"dos" rely on the pain words landing in skip quotes first.
    private static let muscleNeedles: [TrainWord: [String]] = [
        .chest: ["chest", "pec", "brust", "pecho", "poitrine", "pectora", "petto", "pettoral", "peito", "peitoral"],
        .back: ["back", "rucken", "espalda", "dorsal", "dos", "lat ", "lats", "schiena", "costas"],
        .shoulders: ["shoulder", "delt", "schulter", "hombro", "epaule", "spalle", "spalla", "ombro", "deltoid", "deltoide"],
        .biceps: ["bicep", "bizeps", "bicipit"],
        .triceps: ["tricep", "trizeps", "tricipit"],
        .arms: ["arm", "arme", "brazo", "bras", "braccia", "braccio", "braco"],
        .quads: ["quad", "cuadricep", "quadricep", "quadricip"],
        .hamstrings: ["hamstring", "hammie", "beinbeuger", "kniesehne", "isquio", "ischio", "femoral", "posterior de coxa", "posteriores"],
        .glutes: ["glute", "gluteo", "glutei", "gesass", "fessier", "nadega"],
        .calves: ["calf", "calves", "wade", "waden", "pantorrilla", "mollet", "polpacc", "panturrilha"],
        .abs: ["oblique", "obliqu", "sixpack", "six pack"],
    ]

    /// The focus and emphasis for what the message named (133g). `avoided` subtracts: "upper body,
    /// no pulling" is a push day. Nothing named = nil, never a guess.
    public static func focusAndEmphasis(trained: Set<TrainWord>, avoided: Set<TrainWord>)
        -> (focus: WorkoutFocus?, emphasis: WorkoutEmphasis?) {
        let pushWords: Set<TrainWord> = [.push, .chest, .shoulders, .triceps]
        let pullWords: Set<TrainWord> = [.pull, .back, .lats, .biceps]
        let lowerWords: Set<TrainWord> = [.lowerBody, .legs, .quads, .hamstrings, .glutes, .calves]
        let coreWords: Set<TrainWord> = [.core, .abs]
        let upperWords: Set<TrainWord> = [.upperBody, .arms]
        let s = trained.subtracting(avoided)
        let pushHit = !s.isDisjoint(with: pushWords)
        let pullHit = !s.isDisjoint(with: pullWords)
        let lowerHit = !s.isDisjoint(with: lowerWords)
        let upperHit = pushHit || pullHit || !s.isDisjoint(with: upperWords)
        var focus: WorkoutFocus?
        if s.contains(.fullBody) {
            focus = .fullBody
        } else if upperHit && lowerHit {
            focus = .fullBody
        } else if lowerHit {
            focus = .lowerBody
        } else if s.contains(.push) && !s.contains(.pull) {
            focus = .push
        } else if s.contains(.pull) && !s.contains(.push) {
            focus = .pull
        } else if s.contains(.arms) || (pushHit && pullHit) {
            focus = .upperBody
        } else if pushHit {
            focus = .push
        } else if pullHit {
            focus = .pull
        } else if upperHit {
            focus = .upperBody
        } else if !s.isDisjoint(with: coreWords) {
            focus = .core
        }
        // "No pulling" turns an upper day into push; "no legs" turns full body into upper.
        let avoidPush = !avoided.isDisjoint(with: pushWords)
        let avoidPull = !avoided.isDisjoint(with: pullWords)
        let avoidLower = !avoided.isDisjoint(with: lowerWords)
        let avoidUpper = !avoided.isDisjoint(with: upperWords) || (avoidPush && avoidPull)
        switch focus {
        case .upperBody where avoidPull && !avoidPush: focus = .push
        case .upperBody where avoidPush && !avoidPull: focus = .pull
        case .fullBody where avoidLower && !avoidUpper: focus = .upperBody
        case .fullBody where avoidUpper && !avoidLower: focus = .lowerBody
        default: break
        }
        // One named muscle inside the focus becomes the emphasis; two or more stay a plain day.
        var candidates = Set<WorkoutEmphasis>()
        for word in s {
            switch word {
            case .chest: candidates.insert(.chest)
            case .back, .lats: candidates.insert(.back)
            case .shoulders: candidates.insert(.shoulders)
            case .biceps: candidates.insert(.biceps)
            case .triceps: candidates.insert(.triceps)
            case .arms: candidates.insert(.arms)
            case .quads: candidates.insert(.quads)
            case .hamstrings: candidates.insert(.hamstrings)
            case .glutes: candidates.insert(.glutes)
            default: break
            }
        }
        let emphasis = focus == .core ? nil : (candidates.count == 1 ? candidates.first : nil)
        return (focus, emphasis)
    }

    /// Whether abs were named to train beside another focus (133m); nil when not.
    public static func namesCore(trained: Set<TrainWord>, avoided: Set<TrainWord>, focus: WorkoutFocus?) -> Bool? {
        guard let focus, focus != .core else { return nil }
        return trained.subtracting(avoided).isDisjoint(with: [.core, .abs]) ? nil : true
    }

    /// The text a person may type: at most 200 characters.
    public static func capped(_ message: String) -> String { String(message.prefix(maxCharacters)) }

    /// The prompt for `message`: the prefix, then the capped message.
    public static func prompt(for message: String) -> String {
        prefix + capped(message).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public enum Failure: Error, Equatable, Sendable {
        case empty
        /// Refused, failed, timed out or unsupported, and nothing Swift can read by itself either: the
        /// screen shows one line and the buttons stay.
        case couldNotRead
    }

    /// Reads `message`, at most two attempts within one 15 s budget; then what Swift reads alone (133l).
    public static func read(_ message: String, with reader: some WorkoutRequestReader,
                            timeout: Duration = timeout) async -> Result<WorkoutRequestReading, Failure> {
        let text = capped(message).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return .failure(.empty) }
        let prompt = prefix + text
        let gate = OnceGate<WorkoutRequestReading?>()
        let outcome: WorkoutRequestReading? = await withCheckedContinuation { continuation in
            gate.arm(continuation)
            let work = Task {
                for _ in 0..<attempts {
                    if Task.isCancelled { break }
                    // Never logged: the error can quote the message.
                    if let reading = try? await reader.read(prompt: prompt) { gate.finish(reading); return }
                }
                gate.finish(nil)
            }
            Task {
                try? await Task.sleep(for: timeout)
                work.cancel()
                gate.finish(nil)
            }
        }
        guard let outcome = outcome ?? plainReading(of: text) else { return .failure(.couldNotRead) }
        return .success(outcome)
    }
}

/// Resumes a continuation once: the first of the reply and the timeout wins, so a reader that ignores
/// cancellation can't hold the screen past the timeout.
private final class OnceGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Never>?
    private var pending: Value?
    private var done = false

    func arm(_ continuation: CheckedContinuation<Value, Never>) {
        lock.lock(); defer { lock.unlock() }
        if done, let pending { continuation.resume(returning: pending); self.pending = nil; return }
        self.continuation = continuation
    }

    func finish(_ value: Value) {
        lock.lock(); defer { lock.unlock() }
        guard !done else { return }
        done = true
        if let continuation { continuation.resume(returning: value); self.continuation = nil } else { pending = value }
    }
}
