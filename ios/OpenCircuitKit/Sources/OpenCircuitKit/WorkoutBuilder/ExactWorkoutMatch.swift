// Matching the written rows to the bank and building the plan (#504, decisions 135b, 135f-135h).
// Name first: the text's equipment only chooses between candidates; a gear tag never blocks a
// confident name match and never overrides what the text says. No confident match keeps the row with
// the person's own words and numbers under a bank-impossible id. Unstated values use the app's own
// defaults; a weight is never guessed; out-of-range values are clamped to the app's limit AND named in
// a notice, never quietly.

import Foundation

public enum ExactWorkoutMatch {

    /// What the exact path hands the editor.
    public struct Output: Equatable, Sendable {
        public var name: String?
        public var items: [WorkoutItem]
        public var notices: [Notice]
        /// Chatter around the list ("Let me know if you want changes!"): read, and nothing to warn about.
        public var chatter: [String] = []

        public init(name: String?, items: [WorkoutItem], notices: [Notice]) {
            self.name = name
            self.items = items
            self.notices = notices
        }
    }

    public enum ClampField: Equatable, Sendable { case sets, reps, hold, rest, weight }

    /// Everything the person should see about how their text was read. Rendered to words by the app.
    public enum Notice: Equatable, Sendable {
        /// A value outside the app's limits was clamped to the limit and is named here (135h).
        case clamped(row: String, field: ClampField, from: Double, to: Double)
        /// A written rep range: the plan keeps the lower bound.
        case repRange(row: String, lower: Int, upper: Int)
        /// The general rest was a range: rows without their own rest use the lower bound.
        case generalRestRange(lower: Int, upper: Int)
        /// A fragment with a number (or a known unsupported word) that wasn't understood.
        case unread(row: String, fragment: String)
        /// "these N exercises" and a different number were read.
        case countMismatch(stated: Int, built: Int)
        /// A per-set list longer or shorter than the row's sets.
        case perSetCountMismatch(row: String)
        /// "A1/A2" markers or the word superset: the app builds them as single exercises (review N2).
        case supersets
        /// "Day 1 … Day 2 …": more than one day, built as one workout (round 2).
        case multipleDays(days: Int)
        /// "1.000 kg": read as a thousands number; the decimal reading also exists (review N1).
        case ambiguousNumber(row: String, text: String)
        /// "3x10 60s" with no rest word: the seconds were read as the rest (round 3 row 1).
        case assumedRest(row: String, text: String)
    }

    /// The id prefix of a row kept as written: impossible in the bank, so run, log, history and export
    /// treat it as a named row without a picture (131l).
    public static let typedIdPrefix = "typed-"

    public static func typedId(for text: String) -> String {
        let full = normalize(text).split(separator: " ").joined(separator: "-")
        if full.isEmpty { return typedIdPrefix + "row" }
        guard full.count > 40 else { return typedIdPrefix + full }
        // Long texts sharing their first 40 characters stay distinct: a short stable hash.
        var hash: UInt64 = 5381
        for byte in full.utf8 { hash = hash &* 33 &+ UInt64(byte) }
        return typedIdPrefix + full.prefix(40) + "-" + String(format: "%06x", hash % 0x1000000)
    }

    // MARK: - Build (the draft -> WorkoutItems)

    /// Whether a leftover piece of text is chatter that needs no warning (135ac): words only, nothing
    /// about pain, skipping or effort, and nothing that could be an exercise the plan is missing
    /// (one or two bare words, or a line made mostly of words from exercise names).
    static func isChatter(_ fragment: String, bank: [Exercise]) -> Bool {
        guard ExactWorkoutText.isPlainLeadIn(fragment) else { return false }
        let words = ExactWorkoutText.words(of: fragment)
        let isSentence = fragment.trimmingCharacters(in: .whitespaces).last.map { "!?".contains($0) } ?? false
        if words.count <= 2 && !isSentence { return false }
        let query = tokens(fragment)
        let known = query.filter { q in bank.contains { languagesTokens($0).contains { $0.contains { same($0, q) } } } }
        return known.count * 2 < words.count
    }

    public static func build(_ draft: ExactWorkoutText.Draft, bank: [Exercise],
                             language: ExerciseLanguage, fallbackUnit: WeightUnit) -> Output {
        var notices: [Notice] = []
        var items: [WorkoutItem] = []
        // A unit written anywhere in the message covers unitless weights; only with none anywhere does
        // the display unit step in (the app's own default, never a guessed number).
        let messageUnit = draft.entries.compactMap { entry -> WeightUnit? in
            entry.weight?.unit ?? entry.perSetWeights?.compactMap { $0?.unit }.first
        }.first
        let unitFallback = messageUnit ?? fallbackUnit

        var usedGeneralRest = false
        let matches = draft.entries.map { match($0, bank: bank) }
        let hasRealRow = matches.contains { $0 != nil }
        for (entryIndex, entry) in draft.entries.enumerated() {
            let rowName = entry.text
            let exercise = matches[entryIndex]
            // A comma or sentence part that matches nothing and reads like prose is a notice in a
            // message with real rows (round 3, S1); a list line with an unknown exercise stays a row.
            if exercise == nil, !entry.listLine, hasRealRow, readsLikeProse(entry.text) {
                notices.append(.unread(row: "", fragment: proseFragment(entry)))
                continue
            }
            var seenFragments = Set<String>()
            for fragment in entry.unread where seenFragments.insert(fragment).inserted {
                notices.append(.unread(row: rowName, fragment: fragment))
            }
            for text in entry.ambiguousNumbers where seenFragments.insert(text).inserted {
                notices.append(.ambiguousNumber(row: rowName, text: text))
            }
            for text in entry.assumedRests where seenFragments.insert(text).inserted {
                notices.append(.assumedRest(row: rowName, text: text))
            }

            // Sets.
            var sets = entry.sets ?? entry.perSetReps?.count
            if sets == nil, let exercise {
                sets = WorkoutPlanner.prescription(exercise, effort: .normal, position: Int.max).sets
            }
            var finalSets = sets ?? 3
            if !WorkoutItem.setRange.contains(finalSets) {
                let clamped = min(max(finalSets, WorkoutItem.setRange.lowerBound), WorkoutItem.setRange.upperBound)
                notices.append(.clamped(row: rowName, field: .sets, from: Double(finalSets), to: Double(clamped)))
                finalSets = clamped
            }

            // Hold or reps.
            var hold: Int? = entry.holdSeconds
            var reps: Int? = nil
            var perSetReps = entry.perSetReps
            if hold == nil {
                if let written = entry.reps {
                    reps = written
                    if let upper = entry.repsUpper {
                        notices.append(.repRange(row: rowName, lower: written, upper: upper))
                    }
                } else if let perSetReps {
                    reps = perSetReps.last
                } else if let exercise {
                    let p = WorkoutPlanner.prescription(exercise, effort: .normal, position: Int.max)
                    reps = p.reps
                    hold = p.holdSeconds
                } else {
                    reps = 10
                }
            }
            if let h = hold, !WorkoutItem.holdRange.contains(h) {
                let clamped = min(max(h, WorkoutItem.holdRange.lowerBound), WorkoutItem.holdRange.upperBound)
                notices.append(.clamped(row: rowName, field: .hold, from: Double(h), to: Double(clamped)))
                hold = clamped
            }
            if hold != nil { reps = nil; perSetReps = nil }
            if let r = reps, !WorkoutItem.repRange.contains(r) {
                let clamped = min(max(r, WorkoutItem.repRange.lowerBound), WorkoutItem.repRange.upperBound)
                notices.append(.clamped(row: rowName, field: .reps, from: Double(r), to: Double(clamped)))
                reps = clamped
            }
            if var list = perSetReps {
                var changed = false
                for (i, r) in list.enumerated() where !WorkoutItem.repRange.contains(r) {
                    let clamped = min(max(r, WorkoutItem.repRange.lowerBound), WorkoutItem.repRange.upperBound)
                    notices.append(.clamped(row: rowName, field: .reps, from: Double(r), to: Double(clamped)))
                    list[i] = clamped
                    changed = true
                }
                if list.count != finalSets {
                    notices.append(.perSetCountMismatch(row: rowName))
                    if list.count > finalSets { list = Array(list.prefix(finalSets)); changed = true }
                }
                if changed || list != perSetReps { perSetReps = list }
                reps = list.last
            }

            // Rest: the row's own, else the general one, else the app's default for the exercise.
            var rest: Int
            if let own = entry.restSeconds {
                rest = own
            } else if let general = draft.restSeconds {
                rest = general
                usedGeneralRest = true
            } else if let exercise {
                rest = WorkoutPlanner.prescription(exercise, effort: .normal, position: Int.max).restSeconds
            } else {
                rest = 90
            }
            if !WorkoutItem.restRange.contains(rest) {
                let clamped = min(max(rest, WorkoutItem.restRange.lowerBound), WorkoutItem.restRange.upperBound)
                notices.append(.clamped(row: rowName, field: .rest, from: Double(rest), to: Double(clamped)))
                rest = clamped
            }

            // Weights: never guessed; clamped to the app's limit and named when over it.
            func stored(_ written: ExactWorkoutText.Weight?) -> WorkoutWeight? {
                guard let written, written.value > 0 else { return nil }
                let unit = written.unit ?? unitFallback
                var kg = unit.toKilograms(written.value)
                if kg > TypedValue.maxKilograms {
                    notices.append(.clamped(row: rowName, field: .weight, from: written.value,
                                            to: unit.fromKilograms(TypedValue.maxKilograms)))
                    kg = TypedValue.maxKilograms
                }
                return WorkoutWeight(kg: kg, unit: unit)
            }

            var weight = stored(entry.weight)
            var perSetWeights: [WorkoutWeight?]?
            if let written = entry.perSetWeights {
                var list = written.map(stored)
                if list.count != finalSets {
                    if list.count > finalSets {
                        notices.append(.perSetCountMismatch(row: rowName))
                        list = Array(list.prefix(finalSets))
                    } else {
                        list += Array(repeating: nil, count: finalSets - list.count)
                    }
                }
                perSetWeights = list
                weight = list.compactMap { $0 }.last ?? weight
            }

            // A written weight wins over a bodyweight word (both in one row is a contradiction; the
            // number is kept, so nothing the person typed is lost).
            let anyWeight = weight != nil || (perSetWeights?.contains { $0 != nil } ?? false)
            let bodyweight = entry.bodyweight && !anyWeight
            // An unmatched row keeps the person's whole words, equipment included ("One arm row
            // (single dumbbell)"), so the screen shows what they wrote and the picker can rank
            // closest matches by their equipment word too (135g).
            let writtenName = entry.equipmentWords.isEmpty
                ? rowName : rowName + " (" + entry.equipmentWords.joined(separator: " ") + ")" // i18n: machine
            var item = WorkoutItem(exerciseId: exercise?.id ?? typedId(for: rowName),
                                   savedName: exercise.map { $0.name(in: language) } ?? writtenName,
                                   sets: finalSets, reps: reps, holdSeconds: hold, restSeconds: rest,
                                   weight: bodyweight ? nil : weight)
            item.perSetReps = perSetReps
            // A per-set list with no weights left collapses to none, so the file stays version 1
            // and the editor keeps one weight field (review nit).
            let keptPerSet = bodyweight ? nil : perSetWeights
            item.perSetWeights = keptPerSet?.contains(where: { $0 != nil }) == true ? keptPerSet : nil
            item.bodyweight = bodyweight ? true : nil
            items.append(item)
        }

        if usedGeneralRest, let lower = draft.restSeconds, let upper = draft.restUpperSeconds {
            notices.append(.generalRestRange(lower: lower, upper: upper))
        }
        if let stated = draft.statedCount, stated != items.count {
            notices.append(.countMismatch(stated: stated, built: items.count))
        }
        if draft.supersets {
            notices.append(.supersets)
        }
        if draft.dayNumbers.count > 1 {
            notices.append(.multipleDays(days: draft.dayNumbers.count))
        }
        var seenDraftFragments = Set<String>()
        var chatter = draft.leadIn
        for fragment in draft.unread where seenDraftFragments.insert(fragment).inserted {
            if isChatter(fragment, bank: bank) {
                chatter.append(fragment)
            } else {
                notices.append(.unread(row: "", fragment: fragment))
            }
        }
        // Overlapping leftovers ("stack" inside "stack 8") merge into the longest (round 3, S2).
        let foldedFragments: [(index: Int, text: String)] = notices.enumerated().compactMap {
            guard case .unread(_, let f) = $0.element else { return nil }
            return ($0.offset, ExactWorkoutText.fold(f).lowercased().trimmingCharacters(in: .whitespaces))
        }
        var dropped = Set<Int>()
        for a in foldedFragments {
            for b in foldedFragments where a.index != b.index && !dropped.contains(b.index) {
                guard b.text.contains(a.text) else { continue }
                if b.text != a.text || a.index > b.index { dropped.insert(a.index); break }
            }
        }
        if !dropped.isEmpty {
            notices = notices.enumerated().filter { !dropped.contains($0.offset) }.map(\.element)
        }
        // Notices that change a row's numbers come first, then row leftovers, then loose text (S0):
        // the two the editor shows uncollapsed are the ones that affect weights, reps, sets or rest.
        func tier(_ notice: Notice) -> Int {
            switch notice {
            case .clamped, .repRange, .generalRestRange, .perSetCountMismatch, .ambiguousNumber,
                 .assumedRest, .countMismatch: return 0
            case .unread(let row, _): return row.isEmpty ? 2 : 1
            case .supersets, .multipleDays: return 2
            }
        }
        notices = notices.enumerated()
            .sorted { (tier($0.element), $0.offset) < (tier($1.element), $1.offset) }
            .map(\.element)
        var output = Output(name: draft.name, items: items, notices: notices)
        output.chatter = chatter
        return output
    }

    /// Every token is a stop, filler or tiny word: "last week was" reads like prose, "good mornings"
    /// does not (round 3, S1).
    static func readsLikeProse(_ text: String) -> Bool {
        let words = ExactWorkoutText.fold(text).lowercased()
            .split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !words.isEmpty else { return true }
        return words.allSatisfy { proseWords.contains($0) || fillerWords.contains($0) || $0.count <= 2 }
    }

    /// The whole dropped part, numbers included, so the notice carries everything it said.
    static func proseFragment(_ entry: ExactWorkoutText.Entry) -> String {
        func shown(_ v: Double) -> String { v == v.rounded() ? String(Int(v)) : String(v) }
        func suffix(_ unit: WeightUnit?) -> String {
            switch unit { case .kg: return " kg"; case .lb: return " lb"; case nil: return "" }
        }
        var parts: [String] = [entry.text]
        if let s = entry.sets, let r = entry.reps { parts.append("\(s)x\(r)") }
        else if let s = entry.sets { parts.append("\(s)") }
        else if let r = entry.reps { parts.append("\(r)") }
        if let upper = entry.repsUpper { parts.append("\(upper)") }
        if let list = entry.perSetReps { parts.append(list.map(String.init).joined(separator: "/")) }
        if let w = entry.weight { parts.append(shown(w.value) + suffix(w.unit)) }
        for w in entry.perSetWeights ?? [] where w != nil {
            parts.append(shown(w!.value) + suffix(w!.unit))
        }
        if let rest = entry.restSeconds { parts.append("\(rest)s") }
        if let hold = entry.holdSeconds { parts.append("\(hold)s") }
        parts.append(contentsOf: entry.unread)
        parts.append(contentsOf: entry.ambiguousNumbers)
        parts.append(contentsOf: entry.assumedRests)
        return parts.joined(separator: " ")
    }

    /// Prose words beyond the stop list: tense, feel and calendar words in the six languages.
    static let proseWords: Set<String> = {
        var out = nameStopWords
        out.formUnion(["was", "were", "is", "are", "be", "been", "felt", "feel", "feels", "easy",
                       "hard", "heavy", "light", "want", "wants", "wanted", "need", "needs", "hurt",
                       "hurts", "last", "next", "week", "weeks", "again", "something", "anything",
                       "nothing", "practice", "maybe", "about",
                       "war", "waren", "ist", "sind", "leicht", "schwer", "letzte", "woche",
                       "nachste", "wieder", "etwas",
                       "fue", "era", "fui", "estaba", "facil", "dificil", "pesado", "ligero",
                       "semana", "pasada", "quiero", "algo",
                       "etait", "etais", "facile", "dur", "lourd", "leger", "semaine", "derniere",
                       "veux", "quelque",
                       "stato", "difficile", "pesante", "leggero", "settimana", "scorsa", "voglio",
                       "qualcosa",
                       "foi", "estava", "leve", "passada", "quero", "alguma"])
        return out
    }()

    // MARK: - Matching one entry (135f)

    public static func match(_ entry: ExactWorkoutText.Entry, bank: [Exercise]) -> Exercise? {
        guard let exercise = matchByName(entry, bank: bank) else { return nil }
        // The name found the version with other equipment ("DB RDL", "incline bench press (dumbbells)"
        // are the barbell ones by their short name): take the same movement with the written equipment,
        // or keep the row as written. Never the other one without a word (135aa). A bench or a pull-up
        // bar is not a weight. "Barbell lunge" is not the bodyweight lunge either.
        let places: Set<Gear> = [.bench, .pullUpBar]
        let written = Set(tokens(entry.text).compactMap { gearToken($0) }).union(entry.equipment).subtracting(places)
        let own = Set(exercise.gear).subtracting(places)
        guard !written.isEmpty, own.isDisjoint(with: written) else { return exercise }
        func movement(_ e: Exercise) -> Set<String> { Set(tokens(e.name(in: .en)).filter { gearToken($0) == nil }) }
        let siblings = bank.filter { !Set($0.gear).isDisjoint(with: written) && movement($0) == movement(exercise) }
        return siblings.count == 1 ? siblings[0] : nil
    }

    private static func matchByName(_ entry: ExactWorkoutText.Entry, bank: [Exercise]) -> Exercise? {
        let query = tokens(entry.text)
        guard !query.isEmpty else { return nil }
        let byId = Dictionary(bank.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let entryHasWeight = entry.weight != nil
            || entry.perSetWeights?.contains(where: { $0 != nil }) == true

        // A bare "squat(s)" (any language): the everyday meaning is the barbell back squat; only a
        // stated bodyweight makes it the bodyweight squat. Explainable both ways, never a coin toss.
        if query.count == 1, let only = query.first, squatFamilyWords.contains(where: { same($0, only) }) {
            if let exercise = byId[entry.bodyweight ? "wger-1951" : "everkinetic-485"] {
                return exercise
            }
        }

        // The alias table next: common shorthand, keys normalised like the lookup (review M2), a
        // plural matching like its singular (review M3). The text's equipment may veto an alias (a
        // parenthetical that names other gear falls through to the candidates).
        if let id = aliasId(for: entry.text), let exercise = byId[id] {
            if entry.equipment.isEmpty || !exercise.gear.isDisjoint(with: entry.equipment) {
                return exercise
            }
        }

        // "DB RDL": when no name or whole alias fits, the gear word narrows and the alias fires on
        // the rest (round 3 row 6). The gear came from the written name, so it never blocks (135f).
        func aliasMinusGear() -> Exercise? {
            // A bench is part of many names ("incline bench press"), so it never says which weight is
            // meant: it stays in the name, and only the other equipment decides.
            func names(_ token: String) -> Gear? { gearToken(token).flatMap { $0 == .bench ? nil : $0 } }
            let written = Set(query.compactMap(names)).union(entry.equipment.subtracting([.bench]))
            let nonGear = query.filter { names($0) == nil }
            guard !written.isEmpty, !nonGear.isEmpty,
                  let id = aliasId(for: nonGear.joined(separator: " "))
                    ?? aliasId(for: nonGear.filter { gearToken($0) == nil }.joined(separator: " ")),
                  let exercise = byId[id] else { return nil }
            return exercise
        }

        var candidates = bank.filter { exercise in
            languagesTokens(exercise).contains { names in
                query.allSatisfy { q in names.contains { same($0, q) } }
            }
        }
        if candidates.count > 1, !entry.equipment.isEmpty {
            let filtered = candidates.filter { !$0.gear.isDisjoint(with: entry.equipment) }
            // The hint only narrows; it never empties (a tag never blocks a name match).
            if !filtered.isEmpty { candidates = filtered }
        }
        if candidates.count == 1 { return candidates[0] }
        guard candidates.count > 1 else { return aliasMinusGear() }
        // Extra words beyond the query decide: an equipment word the text hinted costs nothing.
        func score(_ exercise: Exercise) -> Int {
            languagesTokens(exercise).map { names in
                names.filter { name in !query.contains(where: { same(name, $0) }) }
                    .reduce(0) { total, extra in
                        if let gear = gearToken(extra), entry.equipment.contains(gear) { return total }
                        return total + 1
                    }
            }.min() ?? Int.max
        }
        let scored = candidates.map { (score($0), $0) }.sorted { $0.0 < $1.0 }
        guard let best = scored.first, scored.count > 1 else { return scored.first?.1 }
        if scored[1].0 > best.0 { return best.1 }
        // A tie: a stated weight prefers the one geared variant ("Kniebeugen 5x5 mit 100 kg" is the
        // barbell squat). Otherwise it stays unmatched with the candidates a tap away (review M1).
        if entryHasWeight {
            let tied = scored.prefix(while: { $0.0 == best.0 }).map(\.1)
            let geared = tied.filter { !$0.gear.isEmpty }
            if geared.count == 1 { return geared[0] }
        }
        return aliasMinusGear()
    }

    /// Bare squat words across the six languages, for the weighted/bodyweight split.
    static let squatFamilyWords: Set<String> = ["squat", "squats", "kniebeuge", "kniebeugen",
                                                "sentadilla", "sentadillas", "agachamento",
                                                "agachamentos"]

    /// The alias id for a text: keys normalised exactly like the lookup, and a plural falls back
    /// to its singular ("deadlifts" matches like "deadlift").
    static func aliasId(for text: String) -> String? {
        let norm = normalize(text)
        if let id = normalizedAliases[norm] { return id }
        let singular = norm.split(separator: " ").map { token -> String in
            var s = String(token)
            if s.count >= 3, s.hasSuffix("s"), !s.hasSuffix("ss") { s.removeLast() }
            return s
        }.joined(separator: " ")
        guard singular != norm else { return nil }
        return normalizedAliases[singular]
    }

    /// `aliases` with every key normalised (review M2: "curl de biceps" must fire even though
    /// normalising drops "de").
    static let normalizedAliases: [String: String] = {
        var out: [String: String] = [:]
        for (key, id) in aliases {
            let norm = normalize(key)
            out[norm] = out[norm] ?? id
        }
        return out
    }()

    /// The closest exercises to a kept-as-written row, best first: shared words (the last word of the
    /// query weighs double, it is usually the movement), then the text's equipment, then fewer extra
    /// words. For the unmatched-row picker (135g).
    public static func closest(to text: String, bank: [Exercise], language: ExerciseLanguage,
                               limit: Int = 8) -> [Exercise] {
        var entry = ExactWorkoutText.Entry()
        entry.text = text
        // Pull the equipment words out the same way the parser does.
        let parsed = ExactWorkoutText.parse(text + " 1x1")
        let equipment = parsed.entries.first?.equipment ?? []
        let cleaned = parsed.entries.first?.text ?? text
        let query = tokens(cleaned)
        guard !query.isEmpty else { return [] }
        let head = query.last
        func rank(_ exercise: Exercise) -> (Double, Int) {
            var bestShared = 0.0
            var fewestExtra = Int.max
            for names in languagesTokens(exercise) {
                var shared = 0.0
                for q in query where names.contains(where: { same($0, q) }) {
                    shared += (q == head ? 2 : 1)
                }
                let extra = names.filter { name in !query.contains(where: { same(name, $0) }) }
                    .reduce(0) { total, extraToken in
                        if let gear = gearToken(extraToken), equipment.contains(gear) { return total }
                        return total + 1
                    }
                if shared > bestShared || (shared == bestShared && extra < fewestExtra) {
                    bestShared = shared
                    fewestExtra = extra
                }
            }
            if !equipment.isEmpty, !exercise.gear.isDisjoint(with: equipment) { bestShared += 0.5 }
            return (bestShared, fewestExtra)
        }
        return bank.map { ($0, rank($0)) }
            .filter { $0.1.0 > 0 }
            .sorted {
                if $0.1.0 != $1.1.0 { return $0.1.0 > $1.1.0 }
                return $0.1.1 < $1.1.1
            }
            .prefix(limit).map(\.0)
    }

    /// The person picked `exercise` for a kept-as-written row: their sets, reps, weights and rest stay
    /// exactly as they wrote them; only the exercise changes (135g; unlike `WorkoutPlanner.swapped`).
    public static func pick(_ item: WorkoutItem, exercise: Exercise, language: ExerciseLanguage) -> WorkoutItem {
        var out = item
        out.exerciseId = exercise.id
        out.savedName = exercise.name(in: language)
        return out
    }

    // MARK: - Names

    static func normalize(_ text: String) -> String {
        tokens(text).joined(separator: " ")
    }

    /// Folded, dashes and punctuation to spaces, filler words dropped, gym shorthand expanded
    /// ("db" reads as "dumbbell"). The folding is the typed-request readers' own
    /// `WorkoutRequestReadingGlue.folded` (steer 2026-12-30: reuse it, never a copy), so bank
    /// names and typed names normalise identically on both paths.
    static func tokens(_ text: String) -> [String] {
        WorkoutRequestReadingGlue.folded(text).split(separator: " ").map(String.init)
            .filter { !fillerWords.contains($0) }
            .map { shorthand[$0] ?? $0 }
    }

    /// Gym shorthand that reads as the full word in names ("incline db press").
    static let shorthand: [String: String] = ["db": "dumbbell", "bb": "barbell", "kb": "kettlebell"]

    /// Two name words are the same when they match exactly or up to a plural/ending
    /// (press/presses, kniebeuge/kniebeugen, liegestutz/liegestutze, curl/curls, fly/flys).
    static func same(_ a: String, _ b: String) -> Bool {
        if a == b { return true }
        // A plain plural "s" already counts from three letters ("ups" vs "up", "flys" vs "fly").
        if a.count >= 3, a.hasSuffix("s"), !a.hasSuffix("ss"), String(a.dropLast()) == b { return true }
        if b.count >= 3, b.hasSuffix("s"), !b.hasSuffix("ss"), String(b.dropLast()) == a { return true }
        guard a.count > 3, b.count > 3 else { return false }
        for suffix in ["es", "s", "en", "n", "e"] {
            if a.hasSuffix(suffix), String(a.dropLast(suffix.count)) == b { return true }
            if b.hasSuffix(suffix), String(b.dropLast(suffix.count)) == a { return true }
        }
        return false
    }

    // MARK: - Which path (135a, round 2)

    /// Whether a message is a WRITTEN LIST for the exact path. Structure first (at least one entry
    /// with numbers), then the round-2 rule: at least one entry's name must hold a word the bank
    /// or the alias table knows, beyond bare body areas and generic titles — otherwise
    /// "I did 5x5 yesterday" or "4 exercises, 3 sets each, chest and back" would stop being the
    /// descriptions they are. An empty bank falls back to structure alone (nothing to check against).
    public static func isExact(_ message: String, bank: [Exercise]) -> Bool {
        let draft = ExactWorkoutText.parse(message)
        guard !draft.entries.isEmpty else { return false }
        guard !bank.isEmpty else { return true }
        var vocabulary = Set<String>()
        for exercise in bank {
            for names in languagesTokens(exercise) { vocabulary.formUnion(names) }
        }
        for key in normalizedAliases.keys { vocabulary.formUnion(key.split(separator: " ").map(String.init)) }
        vocabulary.subtract(nameStopWords)
        // Articles, prepositions and two-letter bits never make a name an exercise (round 3, x15).
        vocabulary.subtract(fillerWords)
        vocabulary = vocabulary.filter { $0.count >= 3 }
        return draft.entries.contains { entry in
            let toks = tokens(entry.text)
            let hasVocab = toks.contains { token in
                !nameStopWords.contains(token) && !fillerWords.contains(token)
                    && vocabulary.contains { same($0, token) }
            }
            if hasVocab { return true }
            // An unknown name still reads as an exercise when the entry is fully structured
            // ("Zottman carry 3x10 at 20 lb"): kept-as-written rows must stay on the exact path.
            // "I did 5x5" and "Do 10 more minutes" have no real name word, so they stay descriptions.
            let strong = entry.sets != nil
                && (entry.reps != nil || entry.perSetReps != nil || entry.holdSeconds != nil
                    || entry.weight != nil || entry.perSetWeights != nil)
            let hasRealWord = toks.contains { !nameStopWords.contains($0) && $0.count >= 3 }
            return strong && hasRealWord && entry.exerciseLike
        }
    }

    /// Words that never make a name an exercise on their own: bare body areas in the six languages,
    /// generic titles and day words.
    static let nameStopWords: Set<String> = {
        var out: Set<String> = [
            "chest", "back", "shoulder", "shoulders", "arm", "arms", "leg", "legs", "core", "abs",
            "body", "upper", "lower", "full", "push", "pull",
            "brust", "rucken", "schulter", "schultern", "beine", "bein", "bauch", "korper",
            "pecho", "espalda", "hombro", "hombros", "brazo", "brazos", "pierna", "piernas", "cuerpo",
            "poitrine", "dos", "epaule", "epaules", "bras", "jambe", "jambes", "corps",
            "petto", "schiena", "spalla", "spalle", "braccio", "braccia", "gamba", "gambe", "corpo",
            "peito", "costas", "ombro", "ombros", "braco", "bracos", "perna", "pernas",
            "did", "does", "doing", "more", "less", "time", "yesterday", "today", "i", "we",
            "will", "want", "wants", "wanted", "quiero", "veux", "voglio", "quero",
        ]
        out.formUnion(ExactWorkoutText.genericTitleWords)
        out.formUnion(ExactWorkoutText.dayWords)
        return out
    }()

    static let fillerWords: Set<String> = ["the", "a", "an", "with", "to", "on", "mit", "der", "die",
                                           "das", "ein", "eine", "am", "an", "im", "con", "el", "la",
                                           "los", "las", "un", "una", "en", "de", "del", "avec", "le",
                                           "les", "au", "aux", "du", "des", "alla", "alle", "ai", "agli",
                                           "il", "lo", "gli", "sur", "da", "di", "com", "o", "os", "as",
                                           "um", "uma", "no", "na", "nos", "nas", "sin", "senza", "sem",
                                           "do", "dos", "at", "bei", "einer", "einem", "einen",
                                           "den", "dem", "des", "fur"]

    static func gearToken(_ token: String) -> Gear? { ExactWorkoutText.gearWords[token] }

    /// The exercise's name words per language (each language one set).
    static func languagesTokens(_ exercise: Exercise) -> [[String]] {
        var out: [[String]] = [tokens(exercise.name)]
        for language in ExerciseLanguage.allCases where language != .en {
            let name = exercise.name(in: language)
            if name != exercise.name { out.append(tokens(name)) }
        }
        return out
    }

    // MARK: - Aliases (common gym shorthand -> a bank id; skipped when the bank lacks the id)

    /// Keys are normalized (`normalize`). The table never overrides a parenthetical that names other
    /// equipment (see `match`). Ids the bank may gain later (one-arm row, russian twist) are listed so
    /// they match the moment the bank carries them.
    static let aliases: [String: String] = [
        // en
        "bench press": "wger-73",
        "flat bench press": "wger-73",
        "incline bench press": "wger-538",
        "incline press": "wger-538",
        "back squat": "everkinetic-485",
        "front squat": "wger-257",
        "deadlift": "wger-184",
        "romanian deadlift": "wger-507",
        "rdl": "wger-507",
        "sumo deadlift": "wger-1088",
        "tricep pushdown": "wger-1900",
        "triceps pushdown": "wger-1900",
        "pushdown": "wger-1900",
        "cable pushdown": "wger-1900",
        "rope pushdown": "wger-1900",
        "tricep extension": "wger-1336",
        "triceps extension": "wger-1336",
        "skullcrusher": "wger-246",
        "skullcrushers": "wger-246",
        "skull crusher": "wger-246",
        "skull crushers": "wger-246",
        "ohp": "wger-1893",
        "overhead press": "wger-1893",
        "military press": "wger-1893",
        "lat pulldown": "gw-neutral-pulldown-upright",
        "pulldown": "gw-neutral-pulldown-upright",
        "pull up": "wger-475",
        "pullup": "wger-475",
        "pull ups": "wger-475",
        "pullups": "wger-475",
        "chin up": "wger-152",
        "chinup": "wger-152",
        "push up": "wger-1551",
        "pushup": "wger-1551",
        "push ups": "wger-1551",
        "pushups": "wger-1551",
        "curl": "wger-92",
        "curls": "wger-92",
        "bicep curl": "wger-92",
        "biceps curl": "wger-92",
        "bicep curls": "wger-92",
        "lateral raise": "wger-348",
        "side raise": "wger-348",
        "lateral raises": "wger-348",
        "lunge": "wger-999",
        "lunges": "wger-999",
        "face pull": "gw-cable-face-pull",
        "face pulls": "gw-cable-face-pull",
        "row": "wger-81",
        "bent over row": "wger-83",
        "bent over rows": "wger-83",
        "hip thrust": "wger-1642",
        "leg curl": "wger-365",
        "calf raise": "wger-1243",
        "calf raises": "wger-1243",
        "russian twist": "wger-1193",
        "russian twists": "wger-1193",
        "shoulder press": "wger-567",
        "cable fly": "wger-323",
        "cable flys": "wger-323",
        "cable flies": "wger-323",
        "fly": "wger-238",
        "flys": "wger-238",
        "flies": "wger-238",
        "ez bar curl": "wger-91",
        "ez curl": "wger-91",
        "bench": "wger-73",
        "one arm row": "wger-1186",
        "single arm row": "wger-1186",
        "one arm dumbbell row": "wger-1186",
        "single arm dumbbell row": "wger-1186",
        "one arm bent over row": "wger-1186",
        "shrug": "wger-572",
        "shrugs": "wger-572",
        // de (bare squat words are handled by the weighted squat rule, not the table)
        "kreuzheben": "wger-184",
        "rumanisches kreuzheben": "wger-507",
        "klimmzug": "wger-475",
        "klimmzuge": "wger-475",
        "liegestutz": "wger-1551",
        "liegestutze": "wger-1551",
        "schulterdrucken": "wger-1893",
        "seitheben": "wger-348",
        "ausfallschritt": "wger-999",
        "ausfallschritte": "wger-999",
        "rudern": "wger-81",
        "vorgebeugtes rudern": "wger-83",
        "trizepsdrucken": "wger-1900",
        "bizepscurl": "wger-92",
        "bizepscurls": "wger-92",
        // es
        "peso muerto": "wger-184",
        "peso muerto rumano": "wger-507",
        "dominada": "wger-475",
        "dominadas": "wger-475",
        "flexion": "wger-1551",
        "flexiones": "wger-1551",
        "press militar": "wger-1893",
        "elevaciones laterales": "wger-348",
        "zancada": "wger-999",
        "zancadas": "wger-999",
        "remo": "wger-81",
        "curl de biceps": "wger-92",
        "extension de triceps": "wger-1900",
        "plancha": "wger-458",
        // fr
        "developpe couche": "wger-73",
        "souleve de terre": "wger-184",
        "souleve de terre roumain": "wger-507",
        "traction": "wger-475",
        "tractions": "wger-475",
        "pompe": "wger-1551",
        "pompes": "wger-1551",
        "developpe militaire": "wger-1893",
        "elevations laterales": "wger-348",
        "fente": "wger-999",
        "fentes": "wger-999",
        "rowing": "wger-81",
        "curl biceps": "wger-92",
        "planche": "wger-458",
        "gainage": "wger-458",
        // it
        "panca piana": "wger-73",
        "stacco": "wger-184",
        "stacco da terra": "wger-184",
        "stacco rumeno": "wger-507",
        "trazioni": "wger-475",
        "flessioni": "wger-1551",
        "lento avanti": "wger-1893",
        "alzate laterali": "wger-348",
        "affondo": "wger-999",
        "affondi": "wger-999",
        "rematore": "wger-81",
        // pt
        "levantamento terra": "wger-184",
        "barra fixa": "wger-475",
        "flexao": "wger-1551",
        "flexao de braco": "wger-1551",
        "desenvolvimento": "wger-1893",
        "elevacao lateral": "wger-348",
        "avanco": "wger-999",
        "remada": "wger-81",
        "remada curvada": "wger-83",
        "rosca direta": "wger-92",
        "rosca": "wger-92",
        "prancha": "wger-458",
        "triceps corda": "wger-1900",
        "supino": "wger-73",
        "supino reto": "wger-73",
    ]
}
