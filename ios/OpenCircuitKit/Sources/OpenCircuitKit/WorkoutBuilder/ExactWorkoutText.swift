// The exact path's text reader (#504, decision 135, 135a, 135l): plain Swift, no language model.
// It turns a typed or pasted message into a draft: the workout's name, the exercise entries in the
// order written, and for each entry the person's own words, sets, reps (single, a range, or per set),
// hold seconds, rest, weights (one for all sets or per set) and equipment words. Every number comes
// from the text; nothing is added, dropped, reordered or balanced. Keywords are understood in all six
// app languages. Anything with a number that wasn't understood is kept and reported (`unread`), never
// ignored.
//
// The message is parsed in memory and never logged, stored or put in diagnostics (decision 131j).

import Foundation

public enum ExactWorkoutText {

    /// The most a pasted workout may be (decision 135i). The model path keeps its own 200 (131j).
    public static let maxCharacters = 2000

    /// A weight as written: the value in the unit it was typed in, nil unit when none was written
    /// anywhere (the app resolves it to the display unit, never to a guessed number).
    public struct Weight: Equatable, Hashable, Sendable {
        public var value: Double
        public var unit: WeightUnit?

        public init(value: Double, unit: WeightUnit?) {
            self.value = value
            self.unit = unit
        }
    }

    /// One exercise entry, as written.
    public struct Entry: Equatable, Sendable {
        /// The person's words for the exercise (parentheticals with equipment words removed).
        public var text: String = ""
        /// Equipment words found in this entry: they only choose between name candidates (135f).
        public var equipment: Set<Gear> = []
        /// The same equipment, in the person's own words and order ("single dumbbell"), so an
        /// unmatched row can keep them on screen and the picker can rank by them (135g).
        public var equipmentWords: [String] = []
        /// The entry says bodyweight: no weight is asked for, whatever the matched gear tag says.
        public var bodyweight = false
        public var sets: Int?
        public var reps: Int?
        /// The top of a written range ("8-12"): the plan keeps the lower bound and says so.
        public var repsUpper: Int?
        /// Per-set reps ("10/8/6").
        public var perSetReps: [Int]?
        public var holdSeconds: Int?
        public var restSeconds: Int?
        /// One weight for every set.
        public var weight: Weight?
        /// A weight per set; nil where the text stated none ("set 3 at 60" alone).
        public var perSetWeights: [Weight?]?
        /// Number-bearing fragments that weren't understood: reported, never ignored (135l).
        public var unread: [String] = []

        public init() {}
    }

    /// The parsed message.
    public struct Draft: Equatable, Sendable {
        public var name: String?
        public var entries: [Entry] = []
        /// A rest stated for the whole workout; a row's own rest wins.
        public var restSeconds: Int?
        /// Set when the general rest was a range ("60-90 second rests"): the lower bound is used.
        public var restUpperSeconds: Int?
        /// "these 7 exercises": checked against what was read, never read as sets or reps.
        public var statedCount: Int?
        /// Number-bearing segments that did not become an entry.
        public var unread: [String] = []

        public init() {}
    }

    /// The path rule (135a): the exact path is taken when the message holds at least one entry.
    public static func isExact(_ message: String) -> Bool {
        !parse(message).entries.isEmpty
    }

    // MARK: - Keywords (all six app languages, folded; 135l)

    static let setsWords: Set<String> = ["set", "sets", "satz", "satze", "saetze", "serie", "series"]
    static let repsWords: Set<String> = ["rep", "reps", "repetition", "repetitions", "wiederholung",
                                         "wiederholungen", "wdh", "repeticion", "repeticiones",
                                         "ripetizione", "ripetizioni", "rip", "repeticao", "repeticoes"]
    static let restWords: Set<String> = ["rest", "rests", "pause", "pausen", "pausa", "pause",
                                         "descanso", "descansos", "repos", "riposo", "recupero"]
    static let secWords: Set<String> = ["s", "sec", "secs", "second", "seconds", "sek", "sekunde",
                                        "sekunden", "segundo", "segundos", "seg", "seconde", "secondes",
                                        "secondi", "secondo"]
    static let minWords: Set<String> = ["min", "mins", "minute", "minutes", "minuten", "minuto",
                                        "minutos", "minuti"]
    static let kgWords: Set<String> = ["kg", "kgs", "kilo", "kilos", "kilogramm", "kilogram", "kilograms"]
    static let lbWords: Set<String> = ["lb", "lbs", "pound", "pounds", "pfund", "libra", "libras",
                                       "livre", "livres", "libbra", "libbre"]
    /// Introduces a weight ("at 60 kg", "mit 40 kg", "con 60 kg", "à 60 kg", "a 60 kg", "com 60 kg").
    static let atWords: Set<String> = ["at", "with", "mit", "bei", "con", "avec", "com", "a"]
    /// Between a sets count and a reps count ("3 sets of 10", "3 Sätze à 10", "3 series de 10").
    static let ofWords: Set<String> = ["of", "de", "da", "di", "a", "x"]
    static let xWords: Set<String> = ["x"]
    static let perSideWords: [[String]] = [
        ["each"], ["each", "side"], ["each", "arm"], ["each", "hand"], ["each", "leg"],
        ["per", "hand"], ["per", "side"], ["per", "arm"], ["per", "leg"],
        ["pro", "hand"], ["pro", "seite"], ["pro", "arm"], ["pro", "bein"],
        ["je", "seite"], ["je", "hand"], ["je", "arm"],
        ["por", "lado"], ["por", "mano"], ["por", "mao"], ["por", "braco"], ["por", "perna"],
        ["cada", "lado"], ["cada", "mano"], ["cada", "mao"], ["cada", "brazo"], ["cada", "braco"],
        ["par", "cote"], ["par", "main"], ["par", "bras"], ["chaque", "cote"],
        ["per", "lato"], ["per", "mano"], ["per", "braccio"], ["ciascun", "lato"],
    ]
    static let bodyweightPhrases: [[String]] = [
        ["bodyweight"], ["body", "weight"], ["korpergewicht"], ["eigengewicht"], ["ohne", "gewicht"],
        ["peso", "corporal"], ["sin", "peso"], ["poids", "du", "corps"], ["au", "poids", "du", "corps"],
        ["corpo", "libero"], ["a", "corpo", "libero"], ["senza", "peso"], ["peso", "do", "corpo"],
        ["sem", "peso"],
    ]
    static let calledWords: Set<String> = ["called", "named", "titled", "namens", "genannt",
                                           "llamado", "llamada", "titulado", "titulada",
                                           "appele", "appelee", "nomme", "nommee", "intitule", "intitulee",
                                           "chiamato", "chiamata", "intitolato", "intitolata",
                                           "chamado", "chamada", "intitulado", "intitulada"]
    static let exercisesWords: Set<String> = ["exercise", "exercises", "ubung", "ubungen", "uebung",
                                              "uebungen", "ejercicio", "ejercicios", "exercice",
                                              "exercices", "esercizio", "esercizi", "exercicio",
                                              "exercicios"]
    /// Connectors between run-on entries ("crunch 3x16 and side plank...").
    static let connectorWords: Set<String> = ["and", "und", "y", "e", "et", "plus", "then", "dann",
                                              "puis", "poi", "luego", "depois", "entao"]
    /// "hold for 30 s", "halten für 30 s", "durante 30 s", "pendant 30 s", "per 30 s", "por 30 s".
    static let forWords: Set<String> = ["for", "fur", "durante", "pendant", "per", "por", "hold",
                                        "halten", "manten", "mantener", "tenir", "mantieni", "segura"]
    /// Known programming words the app does not support: reported, never silently dropped (135l).
    static let unsupportedWords: Set<String> = ["rpe", "tempo", "amrap", "emom", "superset", "supersets",
                                                "dropset", "dropsets", "rir", "1rm", "cluster"]
    /// "rest 60 s between sets" fillers, consumed with the rest clause.
    static let betweenWords: Set<String> = ["between", "zwischen", "entre", "tra", "fra"]
    static let betweenObjectWords: Set<String> = ["sets", "satzen", "saetzen", "series", "serie", "les",
                                                  "las", "los", "den", "as", "le"]

    static let gearWords: [String: Gear] = [
        "dumbbell": .dumbbells, "dumbbells": .dumbbells, "db": .dumbbells,
        "kurzhantel": .dumbbells, "kurzhanteln": .dumbbells,
        "mancuerna": .dumbbells, "mancuernas": .dumbbells,
        "haltere": .dumbbells, "halteres": .dumbbells,
        "manubrio": .dumbbells, "manubri": .dumbbells, "halter": .dumbbells,
        "barbell": .barbell, "bb": .barbell, "langhantel": .barbell, "barra": .barbell,
        "barre": .barbell, "bilanciere": .barbell,
        "kettlebell": .kettlebell, "kettlebells": .kettlebell, "kb": .kettlebell,
        "bench": .bench, "bank": .bench, "banco": .bench, "banc": .bench, "panca": .bench,
        "band": .bands, "bands": .bands, "banda": .bands, "bandas": .bands,
        "elastique": .bands, "elastiques": .bands, "elastico": .bands, "elasticos": .bands,
        "elastica": .bands, "faixa": .bands,
        "cable": .cables, "cables": .cables, "kabelzug": .cables, "kabel": .cables,
        "polea": .cables, "poleas": .cables, "poulie": .cables, "cavi": .cables, "cavo": .cables,
        "polia": .cables, "rope": .cables, "seil": .cables, "corde": .cables, "cuerda": .cables,
        "corda": .cables,
        "machine": .machines, "machines": .machines, "maschine": .machines, "maquina": .machines,
        "maquinas": .machines, "macchina": .machines,
    ]

    static let dashCharacters: Set<Character> = ["-", "–", "—", "−", "‒", "‑", "―"]
    static let xCharacters: Set<Character> = ["x", "×", "*"]
    static let quotePairs: [(Character, Character)] = [
        ("\"", "\""), ("'", "'"), ("\u{201C}", "\u{201D}"), ("\u{2018}", "\u{2019}"),
        ("\u{201E}", "\u{201C}"), ("\u{00AB}", "\u{00BB}"), ("\u{201A}", "\u{2018}"),
    ]

    static func fold(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive],
                  locale: Locale(identifier: "en_US_POSIX"))
    }

    // MARK: - Tokens

    struct Tok: Equatable {
        var word: String?      // folded
        var number: Double?
        var punct: Character?
        var text: String       // as written

        var isDash: Bool { punct.map { dashCharacters.contains($0) } ?? false }
        var isX: Bool {
            if let punct { return xCharacters.contains(punct) }
            if let word { return xWords.contains(word) }
            return false
        }
        var int: Int? {
            guard let number, number.rounded() == number, number >= 0, number <= 1_000_000 else { return nil }
            return Int(number)
        }
    }

    static func tokenize(_ segment: String) -> [Tok] {
        var out: [Tok] = []
        var i = segment.startIndex
        func isWordChar(_ c: Character) -> Bool { c.isLetter }
        while i < segment.endIndex {
            let c = segment[i]
            if c.isWhitespace { i = segment.index(after: i); continue }
            if c.isNumber {
                var j = i
                var sawSeparator = false
                while j < segment.endIndex {
                    let d = segment[j]
                    if d.isNumber { j = segment.index(after: j); continue }
                    if (d == "." || d == ","), !sawSeparator, segment.index(after: j) < segment.endIndex,
                       segment[segment.index(after: j)].isNumber {
                        sawSeparator = true
                        j = segment.index(after: j)
                        continue
                    }
                    break
                }
                let text = String(segment[i..<j])
                let value = Double(text.replacingOccurrences(of: ",", with: "."))
                out.append(Tok(word: nil, number: value, punct: nil, text: text))
                i = j
                continue
            }
            if isWordChar(c) {
                var j = i
                while j < segment.endIndex, isWordChar(segment[j]) { j = segment.index(after: j) }
                let text = String(segment[i..<j])
                out.append(Tok(word: fold(text), number: nil, punct: nil, text: text))
                i = j
                continue
            }
            out.append(Tok(word: nil, number: nil, punct: c, text: String(c)))
            i = segment.index(after: i)
        }
        return out
    }

    // MARK: - Parse

    public static func parse(_ message: String) -> Draft {
        var draft = Draft()
        var text = message

        // The name: "called/named 'X'" in any of the six languages, straight, curly or angle quotes.
        if let (name, range) = calledName(in: text) {
            draft.name = name
            text.removeSubrange(range)
        }

        // Segments: lines first; inside a line, run-on numbered markers, then semicolons.
        var segments: [(text: String, lineStart: Bool)] = []
        let lines = text.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline).map(String.init)
        for line in lines {
            var first = true
            for part in splitRunOnNumbering(line) {
                for piece in part.split(separator: ";").map(String.init) {
                    let trimmed = stripListMarker(piece)
                    guard !trimmed.isEmpty else { continue }
                    segments.append((trimmed, first))
                    first = false
                }
            }
        }

        // Parse each segment; comma pieces attach to the entry they belong to.
        var sawEntry = false
        for (index, segment) in segments.enumerated() {
            parseSegment(segment.text, isFirst: index == 0 && segment.lineStart && !sawEntry, into: &draft)
            sawEntry = !draft.entries.isEmpty
        }

        // A heading is only a name when something was built under it.
        if draft.entries.isEmpty { draft.name = draft.name ?? nil }
        return draft
    }

    /// "called "X"" in any language; returns the name and the whole phrase's range.
    static func calledName(in text: String) -> (String, Range<String.Index>)? {
        let tokens = tokenize(text)
        _ = tokens
        let folded = fold(text)
        for word in calledWords {
            var search = folded.startIndex
            while let wordRange = folded.range(of: word, range: search..<folded.endIndex) {
                search = wordRange.upperBound
                // The word must stand alone.
                if wordRange.lowerBound > folded.startIndex,
                   folded[folded.index(before: wordRange.lowerBound)].isLetter { continue }
                if wordRange.upperBound < folded.endIndex, folded[wordRange.upperBound].isLetter { continue }
                // Find an opening quote within a few characters.
                var i = wordRange.upperBound
                var hops = 0
                while i < folded.endIndex, hops < 4 {
                    let c = text[i]
                    if let pair = quotePairs.first(where: { $0.0 == c }) {
                        let nameStart = text.index(after: i)
                        guard let close = text[nameStart...].firstIndex(where: { $0 == pair.1 }) else { break }
                        let name = String(text[nameStart..<close]).trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty, name.count <= SavedWorkouts.nameLimit else { break }
                        return (name, wordRange.lowerBound..<text.index(after: close))
                    }
                    if c.isLetter || c.isNumber { break }
                    i = text.index(after: i)
                    hops += 1
                }
            }
        }
        return nil
    }

    /// Splits a run-on line at "1. … 2. … 3. …" markers (a paste that lost its line breaks). Markers
    /// must count up from 1, so "33.5 lb" or "set 3." never splits anything.
    static func splitRunOnNumbering(_ line: String) -> [String] {
        struct Marker { let start: String.Index; let contentStart: String.Index; let value: Int }
        var markers: [Marker] = []
        var i = line.startIndex
        var previousWasSpace = true
        while i < line.endIndex {
            let c = line[i]
            if c.isNumber, previousWasSpace {
                var j = i
                while j < line.endIndex, line[j].isNumber { j = line.index(after: j) }
                if j < line.endIndex, line[j] == "." || line[j] == ")",
                   line.index(after: j) < line.endIndex, line[line.index(after: j)].isWhitespace,
                   let value = Int(line[i..<j]), value >= 1, value <= 99 {
                    var k = line.index(after: j)
                    while k < line.endIndex, line[k].isWhitespace { k = line.index(after: k) }
                    if k < line.endIndex, line[k].isLetter {
                        markers.append(Marker(start: i, contentStart: k, value: value))
                    }
                }
                previousWasSpace = false
                i = j
                continue
            }
            previousWasSpace = c.isWhitespace || c == ":" || dashCharacters.contains(c)
            i = line.index(after: i)
        }
        // The longest run counting up from 1.
        var run: [Marker] = []
        for marker in markers {
            if marker.value == 1 { if run.count < 2 { run = [marker] } }
            else if let last = run.last, marker.value == last.value + 1, run.first?.value == 1 {
                run.append(marker)
            }
        }
        guard run.count >= 2, let first = run.first else { return [line] }
        var parts: [String] = []
        let head = String(line[line.startIndex..<first.start])
        if !head.trimmingCharacters(in: .whitespaces).isEmpty { parts.append(head) }
        for (n, marker) in run.enumerated() {
            let end = n + 1 < run.count ? run[n + 1].start : line.endIndex
            parts.append(String(line[marker.contentStart..<end]))
        }
        return parts
    }

    /// Leading "1.", "2)", "-", "–", "•", "*", "·" of a list line.
    static func stripListMarker(_ piece: String) -> String {
        var s = Substring(piece.trimmingCharacters(in: .whitespaces))
        if let first = s.first, dashCharacters.contains(first) || first == "•" || first == "*" || first == "·" {
            s = s.dropFirst()
        } else {
            var digits = 0
            var i = s.startIndex
            while i < s.endIndex, s[i].isNumber, digits <= 2 { digits += 1; i = s.index(after: i) }
            if digits > 0, digits <= 2, i < s.endIndex, s[i] == "." || s[i] == ")" {
                let after = s.index(after: i)
                if after >= s.endIndex || s[after].isWhitespace { s = s[(after < s.endIndex ? after : s.endIndex)...] }
            }
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    // MARK: - One segment

    private struct PerSetClause {
        let fromSet: Int
        let toSet: Int
        let value: Double
        var unit: WeightUnit?
    }

    private struct Builder {
        var nameTokens: [String] = []
        var entry = Entry()
        var perSet: [PerSetClause] = []
        var slashWeights: ([Double], WeightUnit?)?
        var flatWeight: (Double, WeightUnit)?
        var unitlessFlat: Double?
        var restRange: (Int, Int)?
        var statedCount: Int?
        var hasClause = false
        var hasAnything: Bool {
            hasClause || entry.sets != nil || entry.reps != nil || entry.perSetReps != nil
                || entry.holdSeconds != nil
        }
    }

    /// Parses one segment: entries (also several, comma- or connector-joined), or intro facts
    /// (a count, a general rest, a heading).
    private static func parseSegment(_ segment: String, isFirst: Bool, into draft: inout Draft) {
        let pieces = splitCommas(segment)
        var builder = Builder()
        var builders: [Builder] = []

        func close() {
            if builder.hasAnything || !builder.nameTokens.isEmpty { builders.append(builder) }
            builder = Builder()
        }

        for piece in pieces {
            let tokens = tokenize(piece)
            guard !tokens.isEmpty else { continue }
            // A piece that starts its own entry (a name and numbers) closes the one before.
            if builder.hasAnything, pieceStartsAnEntry(tokens) { close() }
            scan(tokens, into: &builder, closed: &builders)
        }
        close()

        for b in builders {
            finish(b, isFirstSegment: isFirst && builders.count == 1, into: &draft)
        }
    }

    /// Split on commas, except between two digits ("12,5 kg" is a decimal, not two pieces).
    static func splitCommas(_ s: String) -> [String] {
        var parts: [String] = []
        var current = ""
        for (index, c) in s.enumerated() {
            if c == "," {
                let next = s.index(s.startIndex, offsetBy: index + 1)
                let prevIsDigit = current.last?.isNumber ?? false
                let nextIsDigit = next < s.endIndex && s[next].isNumber
                if prevIsDigit && nextIsDigit {
                    current.append(c)
                } else {
                    parts.append(current)
                    current = ""
                }
            } else {
                current.append(c)
            }
        }
        parts.append(current)
        return parts.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    /// Whether a comma piece begins a new entry: words first, then numbers of its own.
    private static func pieceStartsAnEntry(_ tokens: [Tok]) -> Bool {
        var sawWord = false
        for tok in tokens {
            if let word = tok.word {
                if setsWords.contains(word) || repsWords.contains(word) || restWords.contains(word)
                    || atWords.contains(word) || secWords.contains(word) || minWords.contains(word)
                    || kgWords.contains(word) || lbWords.contains(word) || perSideFirstWords.contains(word)
                    || bodyweightFirstWords.contains(word) || connectorWords.contains(word)
                    || betweenWords.contains(word) || unsupportedWords.contains(word) {
                    return false
                }
                if tok.isX && !sawWord { return false }
                sawWord = true
                continue
            }
            if tok.number != nil { return sawWord }
            if tok.isDash || tok.punct == "(" || tok.punct == ")" { continue }
            if tok.isX { continue }
        }
        return false
    }

    private static let perSideFirstWords: Set<String> = Set(perSideWords.map(\.[0]))
    private static let bodyweightFirstWords: Set<String> = Set(bodyweightPhrases.map(\.[0]))

    // The clause scanner: walks the tokens once, consuming what it knows. A second exercise inside
    // one piece ("crunch 3x16 and side plank 3 x 40 sec") closes the open builder into `closed`.
    private static func scan(_ tokens: [Tok], into b: inout Builder, closed: inout [Builder]) {
        var i = 0
        var pendingWords: [String] = []        // words not yet assigned (name, or the next entry's name)
        var pendingTexts: [String] = []

        func flushPendingIntoName(terminal: Bool = false) {
            defer {
                pendingWords = []
                pendingTexts = []
            }
            guard !pendingTexts.isEmpty else { return }
            let hasNumbers = b.hasClause || b.entry.sets != nil || b.entry.reps != nil
                || b.entry.perSetReps != nil || b.entry.holdSeconds != nil
            if !hasNumbers {
                b.nameTokens.append(contentsOf: pendingTexts)
                return
            }
            if b.nameTokens.isEmpty {
                // The name came after the numbers ("3 sets of 10 squats"): leading of/and words drop.
                var texts = pendingTexts
                var words = pendingWords
                while let w = words.first,
                      ofWords.contains(w) || connectorWords.contains(w) || atWords.contains(w) {
                    words.removeFirst()
                    texts.removeFirst()
                }
                b.nameTokens.append(contentsOf: texts)
                return
            }
            if !terminal {
                // Words after a named entry's numbers: the next entry's name (run-on).
                closed.append(b)
                b = Builder()
                b.nameTokens.append(contentsOf: pendingTexts)
            }
            // Terminal trailing words after a named entry carry no numbers: nothing to keep.
        }

        func word(_ offset: Int) -> String? { tokens.indices.contains(i + offset) ? tokens[i + offset].word : nil }
        func num(_ offset: Int) -> Double? { tokens.indices.contains(i + offset) ? tokens[i + offset].number : nil }
        func int(_ offset: Int) -> Int? { tokens.indices.contains(i + offset) ? tokens[i + offset].int : nil }
        func tok(_ offset: Int) -> Tok? { tokens.indices.contains(i + offset) ? tokens[i + offset] : nil }

        /// 10/8/6 from position `start` (the first number already read).
        func slashList(from start: Int) -> ([Int], Int)? {
            guard let first = tokens[start].int else { return nil }
            var values = [first]
            var j = start + 1
            while j + 1 < tokens.count, tokens[j].punct == "/", let v = tokens[j + 1].int {
                values.append(v)
                j += 2
            }
            return values.count >= 2 ? (values, j) : nil
        }

        /// A duration starting at `start`: (seconds, next index, explicitly seconds/minutes).
        func duration(at start: Int) -> (seconds: Int, next: Int, explicitUnit: Bool)? {
            guard tokens.indices.contains(start), let first = tokens[start].number,
                  first.isFinite, first >= 0, first <= 100_000 else { return nil }
            // m:ss
            if tokens.indices.contains(start + 2), tokens[start + 1].punct == ":",
               let s = tokens[start + 2].int, first.rounded() == first {
                return (Int(first) * 60 + s, start + 3, true)
            }
            if tokens.indices.contains(start + 1), let unit = tokens[start + 1].word {
                if secWords.contains(unit) { return (Int(first.rounded()), start + 2, true) }
                if minWords.contains(unit) { return (Int((first * 60).rounded()), start + 2, true) }
            }
            return (Int(first.rounded()), start + 1, false)
        }

        func weightUnit(at index: Int) -> WeightUnit? {
            guard tokens.indices.contains(index), let word = tokens[index].word else { return nil }
            if kgWords.contains(word) { return .kg }
            if lbWords.contains(word) { return .lb }
            return nil
        }

        /// Consumes an each/per-hand phrase at `index`; returns the next index or nil.
        func perSidePhrase(at index: Int) -> Int? {
            for phrase in perSideWords {
                var j = index
                var matched = true
                for part in phrase {
                    guard tokens.indices.contains(j), tokens[j].word == part else { matched = false; break }
                    j += 1
                }
                if matched { return j }
            }
            return nil
        }

        func bodyweightPhrase(at index: Int) -> Int? {
            for phrase in bodyweightPhrases {
                var j = index
                var matched = true
                for part in phrase {
                    guard tokens.indices.contains(j), tokens[j].word == part else { matched = false; break }
                    j += 1
                }
                if matched { return j }
            }
            return nil
        }

        /// The reps part after "N x": an int, a range, a slash list, or seconds (a hold). Pure: the
        /// caller flushes the pending name FIRST, then applies this (the flush closes run-on entries,
        /// so nothing may touch the entry before it).
        struct RepsPart {
            var reps: Int?
            var repsUpper: Int?
            var perSetReps: [Int]?
            var holdSeconds: Int?
            var next: Int
        }
        func repsPart(at start: Int) -> RepsPart? {
            guard tokens.indices.contains(start), let first = tokens[start].int else { return nil }
            // 30s / 45 sec -> a hold.
            if tokens.indices.contains(start + 1), let unit = tokens[start + 1].word, secWords.contains(unit) {
                var next = start + 2
                if tokens.indices.contains(next), let w = tokens[next].word, repsWords.contains(w) { next += 1 }
                return RepsPart(holdSeconds: first, next: next)
            }
            // 8-12
            if tokens.indices.contains(start + 2), tokens[start + 1].isDash, let upper = tokens[start + 2].int {
                var next = start + 3
                if tokens.indices.contains(next), let w = tokens[next].word, repsWords.contains(w) { next += 1 }
                return RepsPart(reps: first, repsUpper: upper, next: next)
            }
            // 10/8/6
            if let (values, next) = slashList(from: start) {
                var after = next
                if tokens.indices.contains(after), let w = tokens[after].word, repsWords.contains(w) { after += 1 }
                return RepsPart(perSetReps: values, next: after)
            }
            var next = start + 1
            if tokens.indices.contains(next), let w = tokens[next].word, repsWords.contains(w) { next += 1 }
            return RepsPart(reps: first, next: next)
        }
        func apply(_ part: RepsPart) {
            if let r = part.reps { b.entry.reps = r }
            if let u = part.repsUpper { b.entry.repsUpper = u }
            if let p = part.perSetReps { b.entry.perSetReps = p }
            if let h = part.holdSeconds { b.entry.holdSeconds = h }
        }

        while i < tokens.count {
            let t = tokens[i]

            // Parenthetical: equipment or bodyweight words are consumed; anything else stays in the name.
            if t.punct == "(" {
                var j = i + 1
                var inner: [Tok] = []
                while j < tokens.count, tokens[j].punct != ")" { inner.append(tokens[j]); j += 1 }
                let words = inner.compactMap(\.word)
                let gears = words.compactMap { gearWords[$0] }
                let saysBodyweight = phraseIn(words, bodyweightPhrases)
                if !gears.isEmpty || saysBodyweight || words.contains("single") {
                    b.entry.equipment.formUnion(gears)
                    b.entry.equipmentWords.append(contentsOf: inner.filter { $0.number == nil }.map(\.text))
                    if saysBodyweight { b.entry.bodyweight = true }
                    if inner.contains(where: { $0.number != nil }) {
                        b.entry.unread.append(inner.map(\.text).joined(separator: " "))
                    }
                } else {
                    pendingTexts.append(contentsOf: inner.map(\.text))
                }
                i = min(j + 1, tokens.count)
                continue
            }

            // "set 1-2 at 65 lb" / "sets 2-3 at 65" / "Satz 3 mit 35 kg": a per-set weight clause.
            if let word = t.word, setsWords.contains(word), let from = int(1), from >= 1, from <= 10 {
                var j = i + 2
                var to = from
                if tokens.indices.contains(j), tokens[j].isDash, let upper = tokens[j + 1 >= tokens.count ? j : j + 1].int {
                    to = upper
                    j += 2
                }
                if tokens.indices.contains(j), let at = tokens[j].word, atWords.contains(at) || at == "" { j += 1 }
                if tokens.indices.contains(j), let value = tokens[j].number {
                    let unit = weightUnit(at: j + 1)
                    flushPendingIntoName()
                    b.perSet.append(PerSetClause(fromSet: from, toSet: max(from, to), value: value, unit: unit))
                    b.hasClause = true
                    i = j + 1 + (unit != nil ? 1 : 0)
                    continue
                }
            }

            // "N sets ..." or "N Sätze à M ..." or "N x M" or "N sets of M <name>".
            if let n = t.int {
                // "these 7 exercises" -> a count, never sets (135a).
                if let w1 = word(1), exercisesWords.contains(w1) {
                    b.statedCount = n
                    i += 2
                    continue
                }
                // "N x M-ish"
                if let x = tok(1), x.isX, let part = repsPart(at: i + 2) {
                    flushPendingIntoName()
                    apply(part)
                    b.entry.sets = n
                    b.hasClause = true
                    i = part.next
                    continue
                }
                // "N sets/series/Sätze …"
                if let w1 = word(1), setsWords.contains(w1) {
                    flushPendingIntoName()
                    b.entry.sets = n
                    b.hasClause = true
                    var j = i + 2
                    if tokens.indices.contains(j), let of = tokens[j].word, ofWords.contains(of),
                       tokens.indices.contains(j + 1), tokens[j + 1].number != nil,
                       let part = repsPart(at: j + 1) {
                        apply(part)
                        j = part.next
                    } else if tokens.indices.contains(j), tokens[j].isX,
                              let part = repsPart(at: j + 1) {
                        apply(part)
                        j = part.next
                    }
                    i = j
                    continue
                }
                // "M reps ..." (maybe "x N sets" after).
                if let w1 = word(1), repsWords.contains(w1) {
                    flushPendingIntoName()
                    b.entry.reps = n
                    b.hasClause = true
                    var j = i + 2
                    if tokens.indices.contains(j), tokens[j].isX, tokens.indices.contains(j + 1),
                       let setsN = tokens[j + 1].int, tokens.indices.contains(j + 2),
                       let w = tokens[j + 2].word, setsWords.contains(w) {
                        b.entry.sets = setsN
                        j += 3
                    }
                    i = j
                    continue
                }
                // A rest: "90s rest", "1:30 rest", "2 min rest", "60-90 second rests".
                if let (seconds, next, explicitUnit) = duration(at: i) {
                    // A range "60-90 second rests".
                    if tokens.indices.contains(next), tokens[next].isDash,
                       let (upper, afterUpper, _) = duration(at: next + 1),
                       tokens.indices.contains(afterUpper), let w = tokens[afterUpper].word,
                       secWords.contains(w) || restWords.contains(w) {
                        var j = afterUpper
                        if secWords.contains(tokens[j].word ?? "") { j += 1 }
                        if tokens.indices.contains(j), restWords.contains(tokens[j].word ?? "") { j += 1 }
                        flushPendingIntoName()
                        b.restRange = (seconds, upper)
                        b.hasClause = true
                        i = j
                        continue
                    }
                    if tokens.indices.contains(next), let w = tokens[next].word, restWords.contains(w),
                       explicitUnit || seconds >= 15 {
                        flushPendingIntoName()
                        b.entry.restSeconds = seconds
                        b.hasClause = true
                        i = next + 1
                        continue
                    }
                }
                // A weight with its unit: "60 kg", "33.5 lb", "65/65/60 lb".
                if let (values, next) = slashList(from: i), let unit = weightUnit(at: next) {
                    flushPendingIntoName()
                    b.slashWeights = (values.map(Double.init), unit)
                    b.hasClause = true
                    i = next + 1
                    continue
                }
                if let value = t.number, let unit = weightUnit(at: i + 1) {
                    flushPendingIntoName()
                    b.flatWeight = (value, unit)
                    b.hasClause = true
                    i += 2
                    if let after = perSidePhrase(at: i) { i = after }
                    continue
                }
                // A number nothing explained: report it with its neighbours, never guess (135l).
                var fragment = [t.text]
                if i > 0, let w = tokens[i - 1].word, !connectorWords.contains(w) { fragment.insert(tokens[i - 1].text, at: 0) }
                if let next = tok(1), next.word != nil { fragment.append(next.text) }
                b.entry.unread.append(fragment.joined(separator: " "))
                b.hasClause = true
                i += 1
                continue
            }

            if let word = t.word {
                // "rest 90s" / "Pause 90 s" / "descanso de 90 s" / "rest: 1:30".
                if restWords.contains(word) {
                    var j = i + 1
                    while tokens.indices.contains(j), let w = tokens[j].word, ofWords.contains(w) { j += 1 }
                    while tokens.indices.contains(j), tokens[j].punct == ":" , tokens.indices.contains(j+1),
                          tokens[j + 1].number == nil { j += 1 }
                    if tokens.indices.contains(j), tokens[j].punct == ":" { j += 1 }
                    if tokens.indices.contains(j), tokens[j].number != nil,
                       let (seconds, next, _) = duration(at: j) {
                        flushPendingIntoName()
                        // A range after the word: "rest 60-90 s".
                        if tokens.indices.contains(next), tokens[next].isDash,
                           let (upper, afterUpper, _) = duration(at: next + 1) {
                            b.restRange = (seconds, upper)
                            i = afterUpper
                        } else {
                            b.entry.restSeconds = seconds
                            i = next
                        }
                        b.hasClause = true
                        // "between sets" fillers.
                        while tokens.indices.contains(i), let w = tokens[i].word,
                              betweenWords.contains(w) || betweenObjectWords.contains(w) { i += 1 }
                        continue
                    }
                    // "90s rest" was handled on the number; a bare "rest" word is consumed.
                    i += 1
                    continue
                }

                // "at 60 kg" / "@" / "mit 40 kg" / "con 60" (unit may be elsewhere).
                if atWords.contains(word) || t.punct == "@" {
                    if tokens.indices.contains(i + 1), let value = tokens[i + 1].number {
                        // Not a duration or count: "at 60 kg" vs "at 8 reps" (reps handled above on numbers).
                        let unit = weightUnit(at: i + 2)
                        if let unit {
                            flushPendingIntoName()
                            b.flatWeight = (value, unit)
                            b.hasClause = true
                            i += 3
                            if let after = perSidePhrase(at: i) { i = after }
                            continue
                        }
                        if let (values, next) = slashList(from: i + 1) {
                            let unit = weightUnit(at: next)
                            flushPendingIntoName()
                            b.slashWeights = (values.map(Double.init), unit)
                            b.hasClause = true
                            i = next + (unit != nil ? 1 : 0)
                            continue
                        }
                        let next = i + 2
                        let isDuration = tokens.indices.contains(next) && tokens[next].word.map {
                            secWords.contains($0) || minWords.contains($0) || repsWords.contains($0)
                                || setsWords.contains($0)
                        } == true
                        // "with 45-75 second rests": a range is never a weight; the number branch reads it.
                        let isRange = tokens.indices.contains(next) && tokens[next].isDash
                        if !isDuration && !isRange {
                            flushPendingIntoName()
                            b.unitlessFlat = value
                            b.hasClause = true
                            i = next
                            continue
                        }
                    }
                    i += 1
                    continue
                }

                // "@" arrives as punct.
                // Bodyweight phrases.
                if let after = bodyweightPhrase(at: i) {
                    flushPendingIntoName()
                    b.entry.bodyweight = true
                    b.hasClause = true
                    i = after
                    continue
                }
                if let after = perSidePhrase(at: i) {
                    i = after
                    continue
                }
                // "hold for 30 s" / "für 30 Sek".
                if forWords.contains(word), tokens.indices.contains(i + 1), tokens[i + 1].number != nil,
                   let (seconds, next, explicitUnit) = duration(at: i + 1), explicitUnit {
                    flushPendingIntoName()
                    b.entry.holdSeconds = seconds
                    b.hasClause = true
                    i = next
                    continue
                }
                // Words the app knows it does not support: reported.
                if unsupportedWords.contains(word) {
                    var fragment = [t.text]
                    if let next = tok(1), next.number != nil || next.isDash { fragment.append(next.text) }
                    if let n2 = tok(2), tok(1)?.isDash == true, n2.number != nil { fragment.append(n2.text) }
                    b.entry.unread.append(fragment.joined(separator: " "))
                    b.hasClause = true
                    i += 1
                    continue
                }
                if connectorWords.contains(word), b.hasClause {
                    i += 1
                    continue
                }
                // A plain word: name material (this entry's, or the next one's).
                pendingWords.append(word)
                pendingTexts.append(t.text)
                i += 1
                continue
            }

            if t.punct == "@" {
                // Same as an at-word: let the number branch pick the value up next.
                if tokens.indices.contains(i + 1), let value = tokens[i + 1].number {
                    let unit = weightUnit(at: i + 2)
                    flushPendingIntoName()
                    if let unit {
                        b.flatWeight = (value, unit)
                        i += 3
                    } else {
                        b.unitlessFlat = value
                        i += 2
                    }
                    b.hasClause = true
                    continue
                }
            }

            // Punctuation: dashes, colons and the rest separate clauses.
            i += 1
        }
        flushPendingIntoName(terminal: true)
    }

    /// Builds the entry (or intro facts) out of one scanned builder.
    private static func finish(_ b: Builder, isFirstSegment: Bool, into draft: inout Draft) {
        var entry = b.entry
        let name = b.nameTokens.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        entry.text = name

        if let count = b.statedCount {
            draft.statedCount = draft.statedCount ?? count
        }

        // Weights: slash lists and per-set clauses become per-set arrays sized by the sets.
        let statedSets = entry.sets ?? entry.perSetReps?.count
        if let (values, unit) = b.slashWeights {
            if values.count == 1 {
                entry.weight = Weight(value: values[0], unit: unit)
            } else {
                entry.perSetWeights = values.map { Weight(value: $0, unit: unit) }
                if entry.sets == nil { entry.sets = values.count }
            }
        }
        if !b.perSet.isEmpty {
            let highest = b.perSet.map(\.toSet).max() ?? 0
            let count = max(statedSets ?? 0, highest)
            var weights: [Weight?] = Array(repeating: nil, count: count)
            // A clause with no unit takes the unit stated elsewhere in the entry.
            let entryUnit = b.perSet.compactMap(\.unit).first ?? b.flatWeight?.1 ?? b.slashWeights?.1
            for clause in b.perSet {
                for set in clause.fromSet...clause.toSet where set >= 1 && set <= count {
                    weights[set - 1] = Weight(value: clause.value, unit: clause.unit ?? entryUnit)
                }
            }
            entry.perSetWeights = weights
            if entry.sets == nil { entry.sets = count }
        } else if let (value, unit) = b.flatWeight {
            entry.weight = Weight(value: value, unit: unit)
        } else if let value = b.unitlessFlat {
            entry.weight = Weight(value: value, unit: nil)
        }
        if entry.bodyweight, entry.weight == nil, entry.perSetWeights == nil {
            // Stated bodyweight: no weight at all.
        }

        let isEntry = !name.isEmpty
            && (entry.sets != nil || entry.reps != nil || entry.perSetReps != nil || entry.holdSeconds != nil)

        if isEntry {
            draft.entries.append(entry)
            if let range = b.restRange {
                // A range on a row is still a range: the general one, noted.
                draft.restSeconds = draft.restSeconds ?? range.0
                draft.restUpperSeconds = draft.restUpperSeconds ?? range.1
            }
            return
        }

        // Not an entry: intro facts.
        if let range = b.restRange {
            draft.restSeconds = draft.restSeconds ?? range.0
            draft.restUpperSeconds = draft.restUpperSeconds ?? range.1
        } else if let rest = entry.restSeconds {
            draft.restSeconds = draft.restSeconds ?? rest
        }
        // A short first line with no numbers is the heading (135j).
        if isFirstSegment, draft.name == nil, !name.isEmpty, entry.sets == nil, entry.reps == nil,
           entry.holdSeconds == nil, entry.weight == nil, entry.unread.isEmpty, b.restRange == nil,
           entry.restSeconds == nil, draft.statedCount == nil {
            let trimmed = name.hasSuffix(":") ? String(name.dropLast()) : name
            if trimmed.count <= SavedWorkouts.nameLimit { draft.name = trimmed }
            return
        }
        // Numbers that did not become an entry are reported, never silently dropped.
        if !entry.unread.isEmpty {
            draft.unread.append(contentsOf: entry.unread)
        }
    }

    static func phraseIn(_ words: [String], _ phrases: [[String]]) -> Bool {
        for phrase in phrases {
            if phrase.count <= words.count {
                for start in 0...(words.count - phrase.count) {
                    if Array(words[start..<start + phrase.count]) == phrase { return true }
                }
            }
        }
        return false
    }
}
