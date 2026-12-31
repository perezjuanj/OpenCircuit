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
        /// "1.000 kg": read as thousands; the decimal reading also exists, so it is said (review N1).
        public var ambiguousNumbers: [String] = []
        /// "3x10 60s" with no rest word: read as a rest and SAID (round 3 row 1).
        public var assumedRests: [String] = []
        /// Reads like an exercise line (round 3): its own list line or marker, or a clean
        /// name-beside-numbers parse with nothing left over. Routing uses it for unknown names.
        public var exerciseLike = false
        /// Born at a line start or behind a list marker (round 3, S1): a list line with an unknown
        /// exercise stays a row; a comma part reading like prose becomes a notice instead.
        public var listLine = false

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
        /// Words of the sentence that introduces the list, read and needing no warning (135ab).
        public var leadIn: [String] = []
        /// Number-bearing segments that did not become an entry.
        public var unread: [String] = []
        /// Day markers seen ("Day 1", "Tag 2"): more than one distinct day is said in a notice.
        public var dayNumbers: Set<Int> = []
        /// "5 rounds:" — rows that state no sets of their own take this count.
        public var roundsSets: Int?
        /// "A1/A2" markers or the word "superset": said once — the app builds single exercises.
        public var supersets = false

        public init() {}
    }

    /// The path rule (135a): the exact path is taken when the message holds at least one entry.
    /// Structure alone: entries with numbers exist. Routing must NOT use this — it cannot tell a
    /// description ("I did 5x5 yesterday") from a plan; `ExactWorkoutMatch.isExact(_:bank:)` can,
    /// and round 3 renamed this so no caller reaches for the wrong one again.
    static func hasEntries(_ message: String) -> Bool {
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
    /// Introduces a weight ("at 60 kg", "mit 40 kg", "con 60 kg", "à 60 kg", "a 60 kg", "da 12 kg").
    static let atWords: Set<String> = ["at", "with", "mit", "bei", "con", "avec", "com", "a", "da"]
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
        ["per", "lato"], ["per", "mano"], ["per", "braccio"], ["per", "gamba"], ["ciascun", "lato"],
        ["par", "jambe"], ["chaque", "jambe"], ["por", "pierna"],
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
    /// Connectors between run-on entries ("crunch 3x16 and side plank...", "then", "danach").
    static let connectorWords: Set<String> = ["and", "und", "y", "e", "et", "plus", "then", "dann",
                                              "danach", "puis", "ensuite", "poi", "dopo", "luego",
                                              "despues", "apres", "depois", "entao"]
    /// "hold for 30 s", "halten für 30 s", "durante 30 s", "pendant 30 s", "per 30 s", "por 30 s".
    static let forWords: Set<String> = ["for", "fur", "durante", "pendant", "per", "por", "hold",
                                        "halten", "manten", "mantener", "tenir", "mantieni", "segura"]
    /// Known programming words the app does not support: reported, never silently dropped (135l).
    static let unsupportedWords: Set<String> = ["rpe", "tempo", "amrap", "emom", "superset", "supersets",
                                                "dropset", "dropsets", "rir", "1rm", "cluster"]
    /// Reps words that are not a number ("4xmax", "3xAMRAP"): the sets count, and a notice for the word.
    static let unknownRepsWords: Set<String> = ["max", "amrap", "failure", "fallo", "fallos", "echec",
                                                "cedimento", "falha", "versagen", "maximo", "massimo"]
    /// "BW" and friends after an x ("3xBW"): bodyweight, not name junk.
    static let bodyweightShortWords: Set<String> = ["bw"]
    /// Articles that may sit between an at-word and its number ("with a 50 lb dumbbell").
    static let articleWords: Set<String> = ["a", "an", "the", "ein", "eine", "einem", "einer", "un",
                                            "una", "une", "uma", "um", "o", "la", "le", "les", "el"]
    /// "Day 1" / "Tag 2" / "Día 1" / "Jour 1" / "Giorno 2" / "Dia 1": a day marker, never a name word.
    static let dayWords: Set<String> = ["day", "tag", "dia", "jour", "giorno", "giornata", "woche",
                                        "week", "semana", "semaine", "settimana"]
    /// "5 rounds: ..." — the count becomes the sets of every row that states none.
    static let roundsWords: Set<String> = ["round", "rounds", "runde", "runden", "ronda", "rondas",
                                           "vuelta", "vueltas", "tour", "tours", "giro", "giri",
                                           "rodada", "rodadas", "circuit", "circuits"]
    /// Table header words, for a markdown table's columns (localized).
    static let headerExerciseWords: Set<String> = exercisesWords
    static let headerWeightWords: Set<String> = ["weight", "gewicht", "peso", "poids", "carga", "load"]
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
        /// "1.000": thousands in de/es/it/pt, a decimal in en — read as thousands, said in a notice.
        var ambiguousThousands = false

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
                // The first digit group, and one optional , or . group after it.
                var j = i
                while j < segment.endIndex, segment[j].isNumber { j = segment.index(after: j) }
                let g0 = String(segment[i..<j])
                var value = Double(g0)
                var text = g0
                var ambiguous = false
                if j < segment.endIndex, segment[j] == "." || segment[j] == ",",
                   segment.index(after: j) < segment.endIndex, segment[segment.index(after: j)].isNumber {
                    let sep = segment[j]
                    var k = segment.index(after: j)
                    var g1 = ""
                    while k < segment.endIndex, segment[k].isNumber { g1.append(segment[k]); k = segment.index(after: k) }
                    // Another separator right after ("135,155,175"): a LIST — this group stands alone.
                    let listContinues = k < segment.endIndex && (segment[k] == "." || segment[k] == ",")
                        && segment.index(after: k) < segment.endIndex && segment[segment.index(after: k)].isNumber
                    if g1.count == 3, !listContinues, let whole = Double(g0 + g1), whole <= 20_000 {
                        // "1,000 lb" and "1.000 kg" are thousands. Each form is also a valid decimal
                        // in SOME of the six languages, so the reading is always said (review N1).
                        value = whole
                        text = g0 + String(sep) + g1
                        ambiguous = true
                        i = k
                    } else if g1.count != 3, !listContinues {
                        // A decimal: "12,5" / "33.5".
                        value = Double(g0 + "." + g1)
                        text = g0 + String(sep) + g1
                        i = k
                    } else {
                        // A list member: emit just this group; the separator follows as punctuation.
                        i = j
                    }
                } else {
                    i = j
                }
                out.append(Tok(word: nil, number: value, punct: nil, text: text, ambiguousThousands: ambiguous))
                continue
            }
            if isWordChar(c) {
                var j = i
                while j < segment.endIndex, isWordChar(segment[j]) { j = segment.index(after: j) }
                let text = String(segment[i..<j])
                // "4xmax" / "3xBW": a word glued to the number's x splits into the x and the word.
                let folded = fold(text)
                if folded.count > 1, folded.hasPrefix("x"), out.last?.number != nil {
                    out.append(Tok(word: nil, number: nil, punct: "x", text: "x"))
                    let rest = String(text.dropFirst())
                    out.append(Tok(word: fold(rest), number: nil, punct: nil, text: rest))
                } else {
                    out.append(Tok(word: folded, number: nil, punct: nil, text: text))
                }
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

        // Physical lines, blanks kept: a blank line closes a name-plus-number-lines block.
        let rawLines = text.components(separatedBy: .newlines)

        // Virtual lines: markdown tables are read by their header; a line holding only a name
        // absorbs the number-only lines under it ("Bench Press\n3 sets x 10 reps\n80 lb").
        var virtualLines: [String] = []
        var lineIndex = 0
        while lineIndex < rawLines.count {
            let raw = rawLines[lineIndex].trimmingCharacters(in: .whitespaces)
            guard !raw.isEmpty else { lineIndex += 1; continue }

            if raw.hasPrefix("|"), raw.dropFirst().contains("|") {
                var tableLines: [String] = []
                var j = lineIndex
                while j < rawLines.count {
                    let candidate = rawLines[j].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix("|"), candidate.dropFirst().contains("|") else { break }
                    tableLines.append(candidate)
                    j += 1
                }
                if parseTable(tableLines, into: &draft) {
                    lineIndex = j
                    continue
                }
                // Not a labeled table: the pipes separate clauses like commas would.
                virtualLines.append(raw.replacingOccurrences(of: "|", with: ","))
                lineIndex += 1
                continue
            }

            if lineKind(raw) == .nameOnly {
                // Absorb the number-only lines right under the name, when the first one holds a
                // sets/reps clause; a blank line or the next worded line closes the block.
                var block = [stripListMarker(raw)]
                var j = lineIndex + 1
                var sawClause = false
                while j < rawLines.count {
                    let next = rawLines[j].trimmingCharacters(in: .whitespaces)
                    guard !next.isEmpty, lineKind(next) == .numbersOnly else { break }
                    if block.count == 1 {
                        guard numbersLineHasClause(next) else { break }
                        sawClause = true
                    }
                    block.append(stripListMarker(next))
                    j += 1
                }
                if sawClause {
                    virtualLines.append(block.joined(separator: " "))
                    lineIndex = j
                    continue
                }
            }
            virtualLines.append(raw)
            lineIndex += 1
        }

        // Segments: inside a virtual line, run-on numbered markers, then semicolons.
        var segments: [(text: String, lineStart: Bool, marker: Bool)] = []
        for (index, line) in virtualLines.enumerated() {
            var pieces = [line]
            // "Push day - bench press 4x8" / "Leg day: squats 3x10": the first line's short lead
            // before a colon or dash is the heading, never part of a row's name (review M4b).
            if index == 0, let (heading, rest) = headingSplit(line) {
                pieces = [heading, rest]
            }
            var first = index == 0
            for piece0 in pieces {
                for part in splitRunOnNumbering(piece0) {
                    for piece in part.split(separator: ";").map(String.init) {
                        let pieceTrim = piece.trimmingCharacters(in: .whitespaces)
                        let trimmed = stripListMarker(piece)
                        guard !trimmed.isEmpty else { continue }
                        segments.append((trimmed, first, trimmed != pieceTrim))
                        first = false
                    }
                }
            }
        }

        // Parse each segment. A segment with words that yields no row, fact, heading or notice is
        // reported whole: nothing typed may be lost in silence (the round-2 invariant).
        var sawEntry = false
        var leadIn = 0
        for (index, segment) in segments.enumerated() {
            let outcome = parseSegment(segment.text, isFirst: index == 0 && segment.lineStart && !sawEntry,
                                       marker: segment.marker, into: &draft)
            sawEntry = !draft.entries.isEmpty
            if outcome == .nothing, segment.text.rangeOfCharacter(from: .letters) != nil {
                draft.unread.append(segment.text)
            }
            if index == 0, !sawEntry { leadIn = draft.unread.count }
        }
        // The sentence that introduces the list ("Create a push workout with these 5 exercises:") asks
        // for nothing the list doesn't say, so its leftover words are no warning (135ab).
        // Only a sentence that says it is about a workout: a first line that is an exercise without
        // numbers still gets its warning.
        if leadIn > 0, !draft.entries.isEmpty, let opening = segments.first?.text,
           words(of: opening).contains(where: { genericTitleWords.contains($0) || exercisesWords.contains($0) }) {
            draft.leadIn = draft.unread.prefix(leadIn).filter(isPlainLeadIn)
            draft.unread.replaceSubrange(0..<leadIn, with: draft.unread.prefix(leadIn).filter { !isPlainLeadIn($0) })
        }

        // "5 rounds:" — rows that stated no sets of their own take the round count.
        if let rounds = draft.roundsSets, rounds >= 1 {
            for index in draft.entries.indices where draft.entries[index].sets == nil {
                draft.entries[index].sets = rounds
            }
        }
        return draft
    }

    // MARK: Lines

    enum LineKind { case nameOnly, numbersOnly, mixed, empty }

    /// How a line reads on its own: only a name, only numbers and their keywords, or both.
    static func lineKind(_ line: String) -> LineKind {
        let tokens = tokenize(stripListMarker(line))
        guard !tokens.isEmpty else { return .empty }
        var numbers = 0
        var nameWords = 0
        for tok in tokens {
            if tok.number != nil { numbers += 1; continue }
            guard let word = tok.word else { continue }
            if isKeywordWord(word) { continue }
            nameWords += 1
        }
        if numbers == 0 { return nameWords > 0 ? .nameOnly : .empty }
        return nameWords == 0 ? .numbersOnly : .mixed
    }

    /// Words the scanner knows; anything else is name material.
    private static func isKeywordWord(_ word: String) -> Bool {
        setsWords.contains(word) || repsWords.contains(word) || restWords.contains(word)
            || secWords.contains(word) || minWords.contains(word) || kgWords.contains(word)
            || lbWords.contains(word) || atWords.contains(word) || ofWords.contains(word)
            || connectorWords.contains(word) || betweenWords.contains(word)
            || betweenObjectWords.contains(word) || forWords.contains(word)
            || unsupportedWords.contains(word) || unknownRepsWords.contains(word)
            || bodyweightShortWords.contains(word) || articleWords.contains(word)
            || dayWords.contains(word) || roundsWords.contains(word)
            || perSideFirstWords.contains(word) || bodyweightFirstWords.contains(word)
            || perSideWords.contains(where: { $0.contains(word) })
            || bodyweightPhrases.contains(where: { $0.contains(word) })
    }

    /// Whether a number-only line carries a sets/reps/hold clause (not just "55 lb" or "Rest: 90s").
    static func numbersLineHasClause(_ line: String) -> Bool {
        let tokens = tokenize(stripListMarker(line))
        for (index, tok) in tokens.enumerated() {
            if let word = tok.word, setsWords.contains(word) || repsWords.contains(word) { return true }
            if tok.isX, index > 0, tokens[index - 1].int != nil { return true }
        }
        return false
    }

    /// Generic title words ("workout", "training", "plan"): alone they head a list without naming it.
    static let genericTitleWords: Set<String> = ["workout", "workouts", "training", "entrenamiento",
                                                 "entrainement", "seance", "allenamento", "treino",
                                                 "plan", "routine", "rutina", "session", "sesion",
                                                 "sessione", "sessao", "program", "programm",
                                                 "programa", "programme", "programma"]

    /// "12/leg", "10/arm": the word after a reps slash that means per side (round 3 row 6).
    static let perSideTailWords: Set<String> = ["side", "sides", "leg", "legs", "arm", "arms",
                                                "hand", "hands", "seite", "bein", "lado", "lados",
                                                "pierna", "piernas", "brazo", "mano", "cote",
                                                "jambe", "bras", "main", "lato", "gamba",
                                                "braccio", "perna", "braco", "mao"]

    /// Ordinal words for "first set 12 reps at 135" (round 3 row 8), folded, all six languages.
    static let ordinalWords: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
        "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10,
        "erste": 1, "erster": 1, "ersten": 1, "zweite": 2, "zweiter": 2, "zweiten": 2,
        "dritte": 3, "dritter": 3, "dritten": 3, "vierte": 4, "vierter": 4, "vierten": 4,
        "funfte": 5, "funfter": 5, "funften": 5,
        "primer": 1, "primero": 1, "primera": 1, "segundo": 2, "segunda": 2,
        "tercer": 3, "tercero": 3, "tercera": 3, "cuarto": 4, "cuarta": 4, "quinto": 5, "quinta": 5,
        "premier": 1, "premiere": 1, "deuxieme": 2, "troisieme": 3, "quatrieme": 4, "cinquieme": 5,
        "primo": 1, "prima": 1, "secondo": 2, "seconda": 2, "terzo": 3, "terza": 3,
        "primeiro": 1, "primeira": 1, "terceiro": 3, "terceira": 3,
    ]

    /// Warm-up and cool-down words: their lines become whole notices, never rows or names.
    static let warmCoolWords: Set<String> = ["warm", "warmup", "cool", "cooldown", "aufwarmen",
                                             "aufwarmung", "calentamiento", "echauffement",
                                             "riscaldamento", "aquecimento", "stretching",
                                             "dehnen", "estiramiento", "etirement", "alongamento"]

    /// "Push day - bench press 4x8" → ("Push day", "bench press 4x8"): a short lead (≤ 3 words,
    /// no numbers) before a colon or a spaced dash on the first line is the heading.
    static func headingSplit(_ line: String) -> (String, String)? {
        var boundary: String.Index?
        var separatorEnd: String.Index?
        var i = line.startIndex
        while i < line.endIndex {
            let c = line[i]
            if c == ":" {
                boundary = i
                separatorEnd = line.index(after: i)
                break
            }
            if dashCharacters.contains(c), i > line.startIndex,
               line[line.index(before: i)].isWhitespace,
               line.index(after: i) < line.endIndex, line[line.index(after: i)].isWhitespace {
                boundary = i
                separatorEnd = line.index(after: i)
                break
            }
            if c.isNumber { return nil }
            i = line.index(after: i)
        }
        guard let boundary, let separatorEnd else { return nil }
        let head = String(line[..<boundary]).trimmingCharacters(in: .whitespaces)
        let rest = String(line[separatorEnd...]).trimmingCharacters(in: .whitespaces)
        guard !head.isEmpty, !rest.isEmpty else { return nil }
        let headTokens = tokenize(head)
        let words = headTokens.compactMap(\.word)
        guard headTokens.allSatisfy({ $0.number == nil }), words.count >= 1, words.count <= 3 else { return nil }
        // Warm-up and cool-down leads are whole-segment notices, never the workout's name.
        guard !words.contains(where: { warmCoolWords.contains($0) }) else { return nil }
        // The rest must hold numbers AND its own name words; "Shoulder Press: 65/65/60 x 10" is one
        // exercise whose lead IS the name, never a heading.
        guard rest.rangeOfCharacter(from: .decimalDigits) != nil else { return nil }
        guard tokenize(rest).contains(where: { tok in
            tok.word.map { !isKeywordWord($0) && gearWords[$0] == nil } == true
        }) else { return nil }
        // Day markers are handled by the scanner, not here.
        guard !words.contains(where: { dayWords.contains($0) && words.count == 1 }) else { return nil }
        return (head, rest)
    }

    /// A markdown table with labeled Exercise/Sets/Reps/Weight/Rest columns: one entry per row.
    /// Returns false when the header isn't one, so the lines go through the normal scanner.
    static func parseTable(_ lines: [String], into draft: inout Draft) -> Bool {
        func cells(_ line: String) -> [String] {
            var s = Substring(line)
            if s.hasPrefix("|") { s = s.dropFirst() }
            if s.hasSuffix("|") { s = s.dropLast() }
            return s.split(separator: "|", omittingEmptySubsequences: false)
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        func isDivider(_ line: String) -> Bool {
            line.allSatisfy { "|-–—: ".contains($0) }
        }
        guard let headerLine = lines.first else { return false }
        enum Column { case name, sets, reps, weight, rest, ignore }
        let header = cells(headerLine).map { cell -> Column in
            let words = tokenize(cell).compactMap(\.word)
            if words.contains(where: { headerExerciseWords.contains($0) }) { return .name }
            if words.contains(where: { setsWords.contains($0) }) { return .sets }
            if words.contains(where: { repsWords.contains($0) }) { return .reps }
            if words.contains(where: { headerWeightWords.contains($0) }) { return .weight }
            if words.contains(where: { restWords.contains($0) }) { return .rest }
            return .ignore
        }
        guard header.contains(.name), header.contains(.sets) || header.contains(.reps) else { return false }
        // A column label the app can't read is said, and its values go to notices below.
        let headerCells = cells(headerLine)
        for (index, column) in header.enumerated() where column == .ignore {
            if headerCells.indices.contains(index), !headerCells[index].isEmpty {
                draft.unread.append(headerCells[index])
            }
        }

        for line in lines.dropFirst() where !isDivider(line) {
            var entry = Entry()
            var leftover: [String] = []
            for (index, cell) in cells(line).enumerated() where !cell.isEmpty {
                let column = index < header.count ? header[index] : .ignore
                let tokens = tokenize(cell)
                switch column {
                case .name:
                    entry.text = cell
                case .sets:
                    if let n = tokens.first?.int, tokens.count == 1 { entry.sets = n } else { leftover.append(cell) }
                case .reps:
                    if tokens.count == 1, let n = tokens.first?.int { entry.reps = n }
                    else if tokens.count == 3, tokens[1].isDash, let lower = tokens[0].int, let upper = tokens[2].int {
                        entry.reps = lower
                        entry.repsUpper = upper
                    } else { leftover.append(cell) }
                case .weight:
                    if let value = tokens.first?.number {
                        let unit: WeightUnit? = tokens.count > 1 ? tokens[1].word.flatMap {
                            kgWords.contains($0) ? WeightUnit.kg : lbWords.contains($0) ? .lb : nil
                        } : nil
                        if tokens.count <= 2 { entry.weight = Weight(value: value, unit: unit) } else { leftover.append(cell) }
                    } else if tokenize(cell).compactMap(\.word).contains(where: { bodyweightFirstWords.contains($0) || bodyweightShortWords.contains($0) }) {
                        entry.bodyweight = true
                    } else { leftover.append(cell) }
                case .rest:
                    let tokens = tokenize(cell)
                    if let first = tokens.first?.number, first >= 0, first <= 100_000 {
                        if tokens.count > 1, let w = tokens[1].word, minWords.contains(w) {
                            entry.restSeconds = Int((first * 60).rounded())
                        } else {
                            entry.restSeconds = Int(first.rounded())
                        }
                    } else { leftover.append(cell) }
                case .ignore:
                    leftover.append(cell)
                }
            }
            entry.unread.append(contentsOf: leftover)
            if !entry.text.isEmpty, entry.sets != nil || entry.reps != nil || entry.holdSeconds != nil {
                entry.listLine = true
                entry.exerciseLike = true
                draft.entries.append(entry)
            } else if !line.isEmpty {
                draft.unread.append(line)
            }
        }
        return true
    }

    private static func words(of text: String) -> [String] {
        WorkoutRequestReadingGlue.folded(text).split(separator: " ").map(String.init)
    }

    /// Words only: a number, a "no", a sore spot or something the app doesn't support stays said.
    private static func isPlainLeadIn(_ fragment: String) -> Bool {
        guard !fragment.contains(where: \.isNumber) else { return false }
        let padded = " " + words(of: fragment).joined(separator: " ") + " "
        return !words(of: fragment).contains { WorkoutRequestReadingGlue.negators.contains($0) || unsupportedWords.contains($0) }
            && !["avoid", "skip", "light", "easy", "heavy"].contains { padded.contains(" " + $0) }
            && !WorkoutRequestReadingGlue.sorenessNeedles.contains { padded.contains(" " + $0) }
    }

    /// "called "X"" in any language; returns the name and the whole phrase's range. All index work
    /// happens on the ORIGINAL string (review M4b): folding can change lengths, so its indices
    /// must never touch the original.
    static func calledName(in text: String) -> (String, Range<String.Index>)? {
        for word in calledWords {
            var search = text.startIndex
            while search < text.endIndex,
                  let wordRange = text.range(of: word, options: [.caseInsensitive, .diacriticInsensitive],
                                             range: search..<text.endIndex) {
                search = wordRange.upperBound
                // The word must stand alone.
                if wordRange.lowerBound > text.startIndex,
                   text[text.index(before: wordRange.lowerBound)].isLetter { continue }
                if wordRange.upperBound < text.endIndex, text[wordRange.upperBound].isLetter { continue }
                // Find an opening quote within a few characters.
                var i = wordRange.upperBound
                var hops = 0
                while i < text.endIndex, hops < 4 {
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
        /// "135x5, 155x5, 175x3": weight-by-reps groups; the group count is the sets.
        var weightReps: [(value: Double, reps: Int)] = []
        var weightRepsUnit: WeightUnit?
        var restRange: (Int, Int)?
        var statedCount: Int?
        var rounds: Int?
        var day: Int?
        var superset = false
        /// "first set 12 reps at 135": per-set reps by ordinal position (round 3 row 8).
        var ordinalReps: [(set: Int, reps: Int, text: String)] = []
        var hasClause = false
        var hasAnything: Bool {
            hasClause || entry.sets != nil || entry.reps != nil || entry.perSetReps != nil
                || entry.holdSeconds != nil
        }
    }

    /// What one segment produced; a `.nothing` segment with words becomes a notice whole.
    enum SegmentOutcome { case produced, nothing }

    /// Parses one segment: entries (also several, comma- or connector-joined), or intro facts
    /// (a count, a general rest, a heading).
    @discardableResult
    private static func parseSegment(_ segment: String, isFirst: Bool, marker: Bool,
                                     into draft: inout Draft) -> SegmentOutcome {
        let pieces = splitCommas(segment)
        var builder = Builder()
        var builders: [Builder] = []
        // Builders born in the FIRST comma piece sit at line level (round 3, S1): a list line with
        // an unknown exercise stays a row, a later comma piece reading like prose may not.
        var p0Count = Int.max

        func close() {
            if builder.hasAnything || !builder.nameTokens.isEmpty { builders.append(builder) }
            builder = Builder()
        }

        for (pieceIndex, piece) in pieces.enumerated() {
            if pieceIndex == 1 {
                p0Count = builders.count + ((builder.hasAnything || !builder.nameTokens.isEmpty) ? 1 : 0)
            }
            let tokens = tokenize(piece)
            guard !tokens.isEmpty else { continue }
            // A warm-up or cool-down piece is one whole notice (round 2): its numbers are easy
            // minutes, never rows, and its words never bury themselves in fragments.
            if let firstWord = tokens.first(where: { $0.word != nil })?.word,
               warmCoolWords.contains(firstWord) {
                close()
                draft.unread.append(piece.trimmingCharacters(in: .whitespaces))
                continue
            }
            // A piece that starts its own entry closes the one before: a name with numbers after it,
            // or a fresh "3 sets of 12" / "3x12" clause when the open entry is already named.
            if builder.hasAnything, pieceStartsAnEntry(tokens) { close() }
            else if builder.hasAnything, !builder.nameTokens.isEmpty, pieceStartsASetsClause(tokens) { close() }
            scan(tokens, into: &builder, closed: &builders)
        }
        close()

        var produced = false
        var madeRowOrFact = false
        let unreadBefore = draft.unread.count
        let entriesBefore = draft.entries.count
        for (bi, b) in builders.enumerated() {
            switch finish(b, isFirstSegment: isFirst && builders.count == 1,
                          listLine: marker || bi < p0Count, into: &draft) {
            case .row, .fact:
                produced = true
                madeRowOrFact = true
            case .unreadOnly:
                produced = true
            case .nothing:
                break
            }
        }
        // Partial fragments from a segment that built nothing bury the words around them: the whole
        // segment becomes the notice instead ("Warm up: 5 min easy bike", round 2).
        if !madeRowOrFact, draft.unread.count > unreadBefore {
            draft.unread.removeLast(draft.unread.count - unreadBefore)
            return .nothing
        }
        // An entry reads like an exercise line when its line carried a list marker or the whole
        // segment parsed clean, with nothing left over (round 3): routing trusts unknown names
        // only then.
        let clean = draft.unread.count == unreadBefore
        for k in entriesBefore..<draft.entries.count {
            draft.entries[k].exerciseLike = marker || clean
        }
        return produced ? .produced : .nothing
    }

    /// "3 sets of 15 squats" as a follow-on comma piece: a fresh entry, numbers before its name.
    /// A big number there ("155x5") is a weight group and stays with the open entry.
    private static func pieceStartsASetsClause(_ tokens: [Tok]) -> Bool {
        guard let first = tokens.first, let n = first.int, n >= 1, n <= 10 else { return false }
        guard tokens.count > 1 else { return false }
        if let word = tokens[1].word, setsWords.contains(word) { return true }
        if tokens[1].isX, tokens.count > 2, tokens[2].int != nil { return true }
        return false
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

    /// Whether a comma piece begins a new entry: words first, then numbers of its own. An at/of
    /// word BETWEEN name words ("rosca direta com barra 3x12") stays part of the name; before any
    /// name word it introduces a value for the open entry ("with 40 lb dumbbells").
    private static func pieceStartsAnEntry(_ tokens: [Tok]) -> Bool {
        var sawWord = false
        for tok in tokens {
            if let word = tok.word {
                if setsWords.contains(word) || repsWords.contains(word) || restWords.contains(word)
                    || secWords.contains(word) || minWords.contains(word)
                    || kgWords.contains(word) || lbWords.contains(word) || perSideFirstWords.contains(word)
                    || bodyweightFirstWords.contains(word) || connectorWords.contains(word)
                    || betweenWords.contains(word) || unsupportedWords.contains(word) {
                    return false
                }
                if atWords.contains(word) || ofWords.contains(word) {
                    if sawWord { continue }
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
                // Words after a named entry's numbers: the next entry's name (run-on). Leading
                // connectors ("then", "danach", "puis") are joiners, never name words.
                closed.append(b)
                b = Builder()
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
            // Terminal trailing words after a named entry: never dropped in silence (the round-2
            // invariant); they become a notice unless they are only joiners.
            let meaningful = pendingWords.contains { word in
                !ofWords.contains(word) && !connectorWords.contains(word) && !atWords.contains(word)
                    && !articleWords.contains(word)
            }
            if meaningful { b.entry.unread.append(pendingTexts.joined(separator: " ")) }
        }

        func word(_ offset: Int) -> String? { tokens.indices.contains(i + offset) ? tokens[i + offset].word : nil }
        func num(_ offset: Int) -> Double? { tokens.indices.contains(i + offset) ? tokens[i + offset].number : nil }
        func int(_ offset: Int) -> Int? { tokens.indices.contains(i + offset) ? tokens[i + offset].int : nil }
        func tok(_ offset: Int) -> Tok? { tokens.indices.contains(i + offset) ? tokens[i + offset] : nil }

        /// Sets the flat weight; an already-stated one is SAID, never silently replaced (round 2).
        func assignFlatWeight(_ value: Double, _ unit: WeightUnit?) {
            func say(_ old: Double, _ oldUnit: WeightUnit?) {
                let u = oldUnit.map { $0 == .kg ? " kg" : " lb" } ?? ""
                let whole = old == old.rounded() && abs(old) < 1e12
                b.entry.unread.append((whole ? String(Int(old)) : String(old)) + u)
            }
            if let (old, oldUnit) = b.flatWeight { say(old, oldUnit) }
            else if let old = b.unitlessFlat { say(old, nil) }
            if let unit {
                b.flatWeight = (value, unit)
                b.unitlessFlat = nil
            } else {
                b.unitlessFlat = value
                b.flatWeight = nil
            }
        }

        /// 10/8/6 from position `start` (the first number already read).
        func slashList(from start: Int) -> ([Int], Int)? {
            guard let first = tokens[start].int else { return nil }
            var values = [first]
            var j = start + 1
            while j + 1 < tokens.count, tokens[j].punct == "/" || tokens[j].punct == ",",
                  let v = tokens[j + 1].int {
                values.append(v)
                j += 2
            }
            return values.count >= 2 ? (values, j) : nil
        }

        /// 15/15/12.5 or 135,155,175: a number list for weights (decimals allowed).
        func slashNumberList(from start: Int) -> ([Double], Int)? {
            guard let first = tokens[start].number else { return nil }
            var values = [first]
            var j = start + 1
            while j + 1 < tokens.count, tokens[j].punct == "/" || tokens[j].punct == ",",
                  let v = tokens[j + 1].number {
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

        /// Consumes an each/per-hand phrase at `index`; returns the next index or nil. Longest
        /// phrase first, so "each leg" never leaves a stray "leg" behind (round 2, review).
        func perSidePhrase(at index: Int) -> Int? {
            for phrase in perSideWords.sorted(by: { $0.count > $1.count }) {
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
            for phrase in bodyweightPhrases.sorted(by: { $0.count > $1.count }) {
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

        /// The reps part after "N x": an int, a range, a slash list, or seconds/minutes (a hold).
        /// Pure: the caller flushes the pending name FIRST, then applies this (the flush closes
        /// run-on entries, so nothing may touch the entry before it).
        struct RepsPart {
            var reps: Int?
            var repsUpper: Int?
            var perSetReps: [Int]?
            var holdSeconds: Int?
            var next: Int
        }
        func repsPart(at start: Int) -> RepsPart? {
            guard tokens.indices.contains(start), let first = tokens[start].int else { return nil }
            // 30s / 45 sec / 1 min -> a hold (review N3: "3 x 1 min" is a 60 s hold, not 1 rep).
            if tokens.indices.contains(start + 1), let unit = tokens[start + 1].word, secWords.contains(unit) {
                var next = start + 2
                if tokens.indices.contains(next), let w = tokens[next].word, repsWords.contains(w) { next += 1 }
                return RepsPart(holdSeconds: first, next: next)
            }
            if tokens.indices.contains(start + 1), let unit = tokens[start + 1].word, minWords.contains(unit) {
                return RepsPart(holdSeconds: first * 60, next: start + 2)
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

            // Parenthetical: equipment, bodyweight or a bracketed weight ("(50 lb)", round 3) are
            // consumed; anything else stays in the name.
            if t.punct == "(" {
                var j = i + 1
                var inner: [Tok] = []
                while j < tokens.count, tokens[j].punct != ")" { inner.append(tokens[j]); j += 1 }
                let words = inner.compactMap(\.word)
                let gears = words.compactMap { gearWords[$0] }
                let saysBodyweight = phraseIn(words, bodyweightPhrases)
                if let value = inner.first?.number, value > 0, inner.count <= 2,
                   inner.count == 1 || inner[1].word.map({ kgWords.contains($0) || lbWords.contains($0) }) == true {
                    // "(50 lb)" after the numbers is the weight (round 3 row 6).
                    let unit: WeightUnit? = inner.count == 2 ? (kgWords.contains(inner[1].word ?? "") ? .kg : .lb) : nil
                    flushPendingIntoName()
                    assignFlatWeight(value, unit)
                    if inner[0].ambiguousThousands { b.entry.ambiguousNumbers.append(inner[0].text) }
                    b.hasClause = true
                } else if !gears.isEmpty || saysBodyweight || words.contains("single") {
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

            // "N sets ..." / "N x M" / "135x5" / "65/65/60 x 10" / weights, rests and counts.
            if t.number != nil {
                let n = t.int
                // "these 7 exercises" -> a count, never sets (135a).
                if let n, let w1 = word(1), exercisesWords.contains(w1) {
                    b.statedCount = n
                    i += 2
                    continue
                }
                // "5 rounds:" -> the sets of every row that states none (round 2).
                if let n, let w1 = word(1), roundsWords.contains(w1), n >= 1, n <= 20 {
                    b.rounds = n
                    b.hasClause = true
                    i += 2
                    continue
                }
                // "9 RPE" and friends: the number belongs to the unsupported word (review N4).
                if let w1 = word(1), unsupportedWords.contains(w1) {
                    var fragment = [t.text, tokens[i + 1].text]
                    var j = i + 2
                    if let n2 = tok(2), n2.number != nil { fragment.append(n2.text); j += 1 }
                    b.entry.unread.append(fragment.joined(separator: " "))
                    b.hasClause = true
                    i = j
                    continue
                }
                // "70%" / "@ 70%": a percentage is never a weight (round 3, N5); said like RPE.
                if tok(1)?.punct == "%" {
                    b.entry.unread.append(t.text + "%")
                    b.hasClause = true
                    i += 2
                    continue
                }
                // "135x5": a number too big for sets, or with a decimal, left of an x is a WEIGHT,
                // never "135 sets" (round 2; the app's sets stop at 10).
                if let value = t.number, let x = tok(1), x.isX, let reps = int(2),
                   value > 10 || value != value.rounded(), reps >= 1, reps <= 100,
                   word(2) == nil {
                    flushPendingIntoName()
                    b.weightReps.append((value, reps))
                    if t.ambiguousThousands { b.entry.ambiguousNumbers.append(t.text) }
                    b.hasClause = true
                    i += 3
                    if let unit = weightUnit(at: i) { b.weightRepsUnit = unit; i += 1 }
                    continue
                }
                // "135 lb x 10, 185 lb x 8": weight with its unit, then the reps (round 3 row 7).
                if let value = t.number, let unit = weightUnit(at: i + 1),
                   let x = tok(2), x.isX, let reps = int(3), reps >= 1, reps <= 100 {
                    flushPendingIntoName()
                    b.weightReps.append((value, reps))
                    if b.weightRepsUnit == nil { b.weightRepsUnit = unit }
                    if t.ambiguousThousands { b.entry.ambiguousNumbers.append(t.text) }
                    b.hasClause = true
                    i += 4
                    continue
                }
                // "65/65/60 x 10": per-set weights, then the reps (round 2).
                if let (values, next) = slashNumberList(from: i), values.count >= 2,
                   tokens.indices.contains(next), tokens[next].isX,
                   let part = repsPart(at: next + 1) {
                    flushPendingIntoName()
                    apply(part)
                    b.slashWeights = (values, weightUnit(at: part.next))
                    b.hasClause = true
                    i = part.next + (weightUnit(at: part.next) != nil ? 1 : 0)
                    continue
                }
                // "N x M-ish". A second sets clause in the same run-on ("… then 3x10 skull crushers")
                // closes the finished entry first; a NAMELESS one with a pending name ("3x8 … und
                // Kabelrudern 3x12") closes too — the pending words name the NEW clause (round 2).
                if let n, let x = tok(1), x.isX, let part = repsPart(at: i + 2) {
                    if b.hasAnything, b.nameTokens.isEmpty, !pendingTexts.isEmpty {
                        closed.append(b)
                        b = Builder()
                    }
                    flushPendingIntoName()
                    if b.hasAnything, !b.nameTokens.isEmpty,
                       b.entry.sets != nil || b.entry.reps != nil || b.entry.holdSeconds != nil {
                        closed.append(b)
                        b = Builder()
                    }
                    apply(part)
                    b.entry.sets = n
                    b.hasClause = true
                    i = part.next
                    // "3x5+": the plus means "or more", which the app cannot store; said, not lost.
                    if let plus = tok(0), plus.punct == "+" {
                        b.entry.unread.append((tokens[i - 1].text) + "+")
                        i += 1
                    }
                    // "3 × 12/leg": a per-side tail on the reps (round 3 row 6).
                    if let slash = tok(0), slash.punct == "/", let side = word(1),
                       perSideTailWords.contains(side) {
                        i += 2
                    }
                    continue
                }
                // "4xmax" / "3xAMRAP" / "3xBW": the sets count; the word is said or means bodyweight.
                if let n, let x = tok(1), x.isX, let w2 = word(2) {
                    if bodyweightShortWords.contains(w2) {
                        flushPendingIntoName()
                        b.entry.sets = n
                        b.entry.bodyweight = true
                        b.hasClause = true
                        i += 3
                        continue
                    }
                    if unknownRepsWords.contains(w2) || !isKeywordWord(w2) {
                        flushPendingIntoName()
                        b.entry.sets = n
                        b.entry.unread.append("x " + tokens[i + 2].text)
                        b.hasClause = true
                        i += 3
                        continue
                    }
                }
                // "N sets/series/Sätze …" (a second clause closes the finished entry first; a
                // nameless one with a pending name hands the name to the new clause).
                if let n, let w1 = word(1), setsWords.contains(w1) {
                    if b.hasAnything, b.nameTokens.isEmpty, !pendingTexts.isEmpty {
                        closed.append(b)
                        b = Builder()
                    }
                    flushPendingIntoName()
                    if b.hasAnything, !b.nameTokens.isEmpty,
                       b.entry.sets != nil || b.entry.reps != nil || b.entry.holdSeconds != nil {
                        closed.append(b)
                        b = Builder()
                    }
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
                // "M reps ..." (maybe "x N sets" after). Different reps already stated are said,
                // never silently replaced ("4 … x 6 Wdh": the 4 stays visible).
                if let n, let w1 = word(1), repsWords.contains(w1) {
                    flushPendingIntoName()
                    if let old = b.entry.reps, old != n {
                        b.entry.unread.append(String(old))
                    }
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
                // "3x10 60s" with no rest word around: read as the rest and SAID (round 3 row 1).
                if let (seconds, next, explicitUnit) = duration(at: i), explicitUnit,
                   b.entry.sets != nil, b.entry.reps != nil || b.entry.perSetReps != nil,
                   b.entry.restSeconds == nil, seconds >= 5, seconds <= 900,
                   !(tokens.indices.contains(next) && tokens[next].word.map {
                       restWords.contains($0) || forWords.contains($0)
                   } == true) {
                    flushPendingIntoName()
                    b.entry.restSeconds = seconds
                    b.entry.assumedRests.append(tokens[i..<min(next, tokens.count)].map(\.text)
                        .joined(separator: " "))
                    b.hasClause = true
                    i = next
                    continue
                }
                // A weight with its unit: "60 kg", "33.5 lb", "65/65/60 lb", "135,155,175 lb".
                if let (values, next) = slashNumberList(from: i), values.count >= 2, let unit = weightUnit(at: next) {
                    flushPendingIntoName()
                    b.slashWeights = (values, unit)
                    b.hasClause = true
                    i = next + 1
                    continue
                }
                if let value = t.number, let unit = weightUnit(at: i + 1) {
                    flushPendingIntoName()
                    assignFlatWeight(value, unit)
                    if t.ambiguousThousands { b.entry.ambiguousNumbers.append(t.text) }
                    b.hasClause = true
                    i += 2
                    if let after = perSidePhrase(at: i) { i = after }
                    continue
                }
                // A bare number after a full "sets x reps" clause is the weight (round 2): its unit
                // is the one the message used elsewhere, or the display unit — resolved at build.
                if let value = t.number, b.entry.sets != nil,
                   b.entry.reps != nil || b.entry.perSetReps != nil || b.entry.holdSeconds != nil,
                   b.flatWeight == nil, b.unitlessFlat == nil, b.slashWeights == nil,
                   b.perSet.isEmpty, b.weightReps.isEmpty, value >= 1 {
                    flushPendingIntoName()
                    b.unitlessFlat = value
                    if t.ambiguousThousands { b.entry.ambiguousNumbers.append(t.text) }
                    b.hasClause = true
                    i += 1
                    continue
                }
                // "25 burpees": a count right before a name is its reps (round 2); the next count
                // starts the next row ("25 burpees 15 situps").
                if let n, n >= 1, n <= 100, let w1 = word(1), tok(1)?.number == nil,
                   !isKeywordWord(w1) || bodyweightFirstWords.contains(w1),
                   b.entry.reps == nil || b.entry.sets != nil || !b.nameTokens.isEmpty || !pendingTexts.isEmpty {
                    flushPendingIntoName()
                    if b.hasAnything {
                        closed.append(b)
                        b = Builder()
                    }
                    b.entry.reps = n
                    b.hasClause = true
                    i += 1
                    continue
                }
                // A number nothing explained: report it with its neighbours, never guess (135l).
                var fragment = [t.text]
                if i > 0, let w = tokens[i - 1].word, !connectorWords.contains(w) {
                    fragment.insert(tokens[i - 1].text, at: 0)
                    // The word belongs to the notice now, not to a name too (one place each).
                    if pendingTexts.last == tokens[i - 1].text {
                        pendingTexts.removeLast()
                        pendingWords.removeLast()
                    }
                }
                var j = i + 1
                if let next = tok(1), next.word != nil, !isKeywordWord(next.word ?? "") {
                    fragment.append(next.text)
                    j += 1
                }
                b.entry.unread.append(fragment.joined(separator: " "))
                b.hasClause = true
                i = j
                continue
            }

            if let word = t.word {
                // "A1 / B2." superset markers (review N2): consumed, said once per message.
                if word.count == 1, "abcdef".contains(word), let n = int(1), n >= 1, n <= 9,
                   t.text == t.text.uppercased() || tok(2)?.punct == "." || tok(2)?.punct == ")" {
                    let afterMarker = tok(2)?.punct == "." || tok(2)?.punct == ")" ? 3 : 2
                    let nextWord = tokens.indices.contains(i + afterMarker) ? tokens[i + afterMarker].word : nil
                    if let nextWord, !setsWords.contains(nextWord), !repsWords.contains(nextWord) {
                        b.superset = true
                        i += afterMarker
                        continue
                    }
                }
                // "Day 1:" / "Tag 2" — a day marker, counted and said when there are several.
                if dayWords.contains(word), let n = int(1), n >= 1, n <= 31 {
                    b.day = n
                    i += 2
                    continue
                }
                // "superset:" and friends as words set the one notice; RPE/tempo stay fragments.
                if word == "superset" || word == "supersets" {
                    b.superset = true
                    i += 1
                    continue
                }
                // A bare gear word: name material while a name is forming ("rosca direta com barra",
                // "db flys"); only right after a weight or number is it trailing equipment alone
                // ("… with 40 lb dumbbells"). After anything else ("…, A2. Barbell row") it begins
                // the NEXT name, never the previous row's gear (review N2).
                if gearWords[word] != nil {
                    let prev = i > 0 ? tokens[i - 1] : nil
                    let prevIsWeighty = prev.map { p in
                        p.number != nil || (p.word.map { kgWords.contains($0) || lbWords.contains($0) } ?? false)
                    } ?? false
                    if b.hasAnything, pendingTexts.isEmpty, prevIsWeighty {
                        b.entry.equipment.insert(gearWords[word]!)
                        b.entry.equipmentWords.append(t.text)
                    } else {
                        pendingWords.append(word)
                        pendingTexts.append(t.text)
                    }
                    i += 1
                    continue
                }
                // "first set 12 reps at 135" (round 3 row 8): per-set reps and weight by position.
                if let ord = ordinalWords[word], tokens.indices.contains(i + 1),
                   let w1 = tokens[i + 1].word, setsWords.contains(w1) {
                    flushPendingIntoName()
                    b.hasClause = true
                    var j = i + 2
                    if tokens.indices.contains(j), let reps = tokens[j].int,
                       tokens.indices.contains(j + 1), let rw = tokens[j + 1].word,
                       repsWords.contains(rw) {
                        b.ordinalReps.append((set: ord, reps: reps, text: t.text))
                        j += 2
                    }
                    var vi = j
                    if tokens.indices.contains(vi), let aw = tokens[vi].word, atWords.contains(aw) {
                        vi += 1
                    } else if tokens.indices.contains(vi), tokens[vi].punct == "@" {
                        vi += 1
                    }
                    if vi > j, tokens.indices.contains(vi), let value = tokens[vi].number {
                        if tokens.indices.contains(vi + 1), tokens[vi + 1].punct == "%" {
                            b.entry.unread.append(tokens[vi].text + "%")
                            j = vi + 2
                        } else {
                            let unit = weightUnit(at: vi + 1)
                            b.perSet.append(PerSetClause(fromSet: ord, toSet: ord, value: value, unit: unit))
                            if tokens[vi].ambiguousThousands {
                                b.entry.ambiguousNumbers.append(tokens[vi].text)
                            }
                            j = vi + 1 + (unit != nil ? 1 : 0)
                        }
                    }
                    i = j
                    continue
                }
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

                // "at 60 kg" / "@" / "mit 40 kg" / "con 60" / "with a 50 lb dumbbell".
                if atWords.contains(word) || t.punct == "@" {
                    // An article may sit between ("with a 50 lb dumbbell").
                    var vi = i + 1
                    if tokens.indices.contains(vi), let article = tokens[vi].word, articleWords.contains(article),
                       tokens.indices.contains(vi + 1), tokens[vi + 1].number != nil {
                        vi += 1
                    }
                    // "@ 9 RPE": never a weight (review N4) — the number branch reports it.
                    let afterValue = tokens.indices.contains(vi + 1) ? tokens[vi + 1].word : nil
                    if let afterValue, unsupportedWords.contains(afterValue) {
                        i += 1
                        continue
                    }
                    if tokens.indices.contains(vi), let value = tokens[vi].number {
                        // "@ 70%": a percentage — the number branch makes the notice (round 3, N5).
                        if tokens.indices.contains(vi + 1), tokens[vi + 1].punct == "%" {
                            i += 1
                            continue
                        }
                        // Not a duration or count: "at 60 kg" vs "at 8 reps" (reps handled above on numbers).
                        let unit = weightUnit(at: vi + 1)
                        if let unit {
                            flushPendingIntoName()
                            assignFlatWeight(value, unit)
                            if tokens[vi].ambiguousThousands { b.entry.ambiguousNumbers.append(tokens[vi].text) }
                            b.hasClause = true
                            i = vi + 2
                            if let after = perSidePhrase(at: i) { i = after }
                            continue
                        }
                        if let (values, next) = slashNumberList(from: vi), values.count >= 2 {
                            let unit = weightUnit(at: next)
                            flushPendingIntoName()
                            b.slashWeights = (values, unit)
                            b.hasClause = true
                            i = next + (unit != nil ? 1 : 0)
                            continue
                        }
                        let next = vi + 1
                        let isDuration = tokens.indices.contains(next) && tokens[next].word.map {
                            secWords.contains($0) || minWords.contains($0) || repsWords.contains($0)
                                || setsWords.contains($0)
                        } == true
                        // "with 45-75 second rests": a range is never a weight; the number branch reads it.
                        let isRange = tokens.indices.contains(next) && tokens[next].isDash
                        if !isDuration && !isRange {
                            flushPendingIntoName()
                            assignFlatWeight(value, nil)
                            if tokens[vi].ambiguousThousands { b.entry.ambiguousNumbers.append(tokens[vi].text) }
                            b.hasClause = true
                            i = next
                            continue
                        }
                    }
                    // No number follows: the at word is name material ("Upper A", "press with
                    // handles" — round 3 row 9); the matcher's fillers drop it from the lookup.
                    if t.punct == nil {
                        pendingWords.append(word)
                        pendingTexts.append(t.text)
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
                // Words the app knows it does not support: reported once, with their numbers.
                if unsupportedWords.contains(word) {
                    var fragment = [t.text]
                    var j = i + 1
                    if let next = tok(1), next.number != nil || next.isDash {
                        fragment.append(next.text)
                        j += 1
                        if let n2 = tok(2), tok(1)?.isDash == true, n2.number != nil {
                            fragment.append(n2.text)
                            j += 1
                        }
                        // "tempo 3-1-1": the trailing dash-number pairs belong to the fragment too.
                        while tokens.indices.contains(j), tokens[j].isDash,
                              tokens.indices.contains(j + 1), tokens[j + 1].number != nil {
                            fragment.append(tokens[j + 1].text)
                            j += 2
                        }
                    }
                    b.entry.unread.append(fragment.joined(separator: " "))
                    b.hasClause = true
                    i = j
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

            if t.punct == "@" || t.punct == "+" {
                // "@ 65", "+25 lb": the number that follows is the weight ("+" adds to the bar or
                // the body; the app stores the number as written).
                if tokens.indices.contains(i + 1), let value = tokens[i + 1].number {
                    // "@ 9 RPE" is never a weight (review N4).
                    if let after = word(2), unsupportedWords.contains(after) {
                        i += 1
                        continue
                    }
                    // "@ 70%" is never a weight either (round 3, N5): the number branch says it.
                    if tokens.indices.contains(i + 2), tokens[i + 2].punct == "%" {
                        i += 1
                        continue
                    }
                    let unit = weightUnit(at: i + 2)
                    flushPendingIntoName()
                    if let unit {
                        assignFlatWeight(value, unit)
                        i += 3
                    } else {
                        assignFlatWeight(value, nil)
                        i += 2
                    }
                    if tokens[i - (unit != nil ? 2 : 1)].ambiguousThousands {
                        b.entry.ambiguousNumbers.append(tokens[i - (unit != nil ? 2 : 1)].text)
                    }
                    b.hasClause = true
                    continue
                }
            }

            // Punctuation: dashes, colons and the rest separate clauses.
            i += 1
        }
        // End of the piece: pending words are NOT trailing junk — they may be the next entry's
        // name ("…, Hammer Curl, 3 sets x 11 reps" as comma pieces), so the flush is the run-on
        // one. A name that then gets no numbers is said by `finish` (round 2), never dropped.
        flushPendingIntoName(terminal: false)
    }

    /// What one builder produced.
    enum FinishOutcome { case row, fact, unreadOnly, nothing }

    /// Builds the entry (or intro facts) out of one scanned builder. A builder that produced only
    /// partial fragments (or nothing) lets the caller report the whole segment instead.
    @discardableResult
    private static func finish(_ b: Builder, isFirstSegment: Bool, listLine: Bool,
                               into draft: inout Draft) -> FinishOutcome {
        var entry = b.entry
        let name = b.nameTokens.joined(separator: " ").trimmingCharacters(in: .whitespaces)
        entry.text = name

        var producedFact = false
        if let count = b.statedCount {
            draft.statedCount = draft.statedCount ?? count
            producedFact = true
        }
        if let rounds = b.rounds {
            draft.roundsSets = draft.roundsSets ?? rounds
            producedFact = true
        }
        if let day = b.day {
            draft.dayNumbers.insert(day)
            producedFact = true
        }
        if b.superset {
            draft.supersets = true
            producedFact = true
        }

        // "first set 12 reps, second set 10 reps": ordinal per-set reps; partial coverage is said,
        // set by set, never guessed (round 3 row 8).
        if !b.ordinalReps.isEmpty {
            let maxOrd = b.ordinalReps.map(\.set).max() ?? 0
            let n = max(entry.sets ?? 0, maxOrd)
            var slots = [Int?](repeating: nil, count: max(n, 0))
            for o in b.ordinalReps where o.set >= 1 && o.set <= slots.count { slots[o.set - 1] = o.reps }
            if !slots.isEmpty, slots.allSatisfy({ $0 != nil }) {
                entry.perSetReps = slots.map { $0! }
                if entry.sets == nil { entry.sets = slots.count }
            } else {
                for o in b.ordinalReps { entry.unread.append("\(o.text): \(o.reps)") }
            }
        }

        // Weights: slash lists, weight-by-reps groups and per-set clauses become per-set arrays.
        let statedSets = entry.sets ?? entry.perSetReps?.count
        if !b.weightReps.isEmpty {
            // "135x5, 155x5, 175x3": the group count is the sets; one group is a flat weight.
            if b.weightReps.count == 1 {
                entry.weight = Weight(value: b.weightReps[0].value, unit: b.weightRepsUnit)
                if entry.reps == nil { entry.reps = b.weightReps[0].reps }
            } else {
                entry.perSetWeights = b.weightReps.map { Weight(value: $0.value, unit: b.weightRepsUnit) }
                let reps = b.weightReps.map(\.reps)
                if reps.dropFirst().allSatisfy({ $0 == reps[0] }) {
                    entry.reps = entry.reps ?? reps[0]
                } else {
                    entry.perSetReps = reps
                }
                if entry.sets == nil { entry.sets = b.weightReps.count }
            }
        }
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
            // A flat weight beside per-set clauses would be dropped by them: said instead (round 3).
            if let (value, unit) = b.flatWeight {
                let whole = value == value.rounded() && abs(value) < 1e12
                let shown = whole ? String(Int(value)) : String(value)
                let u = unit == .kg ? " kg" : (unit == .lb ? " lb" : "")
                entry.unread.append(shown + u)
            } else if let value = b.unitlessFlat {
                let whole = value == value.rounded() && abs(value) < 1e12
                entry.unread.append(whole ? String(Int(value)) : String(value))
            }
        } else if b.weightReps.isEmpty, let (value, unit) = b.flatWeight {
            if value > 0 {
                entry.weight = Weight(value: value, unit: unit)
            } else {
                // "0 lb" is a number the person typed: said, never a silent zero-weight row.
                entry.unread.append("0" + (unit == .kg ? " kg" : " lb"))
            }
        } else if b.weightReps.isEmpty, b.slashWeights == nil, let value = b.unitlessFlat {
            if value > 0 {
                entry.weight = Weight(value: value, unit: nil)
            } else {
                entry.unread.append("0")
            }
        }
        // A flat weight beside a weight-by-reps ladder would be dropped by the ladder: said instead.
        if !b.weightReps.isEmpty, let (value, unit) = b.flatWeight {
            let u = unit == .kg ? " kg" : " lb"
            let whole = value == value.rounded() && abs(value) < 1e12
            entry.unread.append((whole ? String(Int(value)) : String(value)) + u)
        }
        if !b.weightReps.isEmpty, let value = b.unitlessFlat {
            let whole = value == value.rounded() && abs(value) < 1e12
            entry.unread.append(whole ? String(Int(value)) : String(value))
        }
        if entry.bodyweight, entry.weight == nil, entry.perSetWeights == nil {
            // Stated bodyweight: no weight at all.
        }

        let isEntry = !name.isEmpty
            && (entry.sets != nil || entry.reps != nil || entry.perSetReps != nil || entry.holdSeconds != nil)

        if isEntry {
            entry.listLine = listLine
            draft.entries.append(entry)
            if let range = b.restRange {
                // A range on a row is still a range: the general one, noted.
                draft.restSeconds = draft.restSeconds ?? range.0
                draft.restUpperSeconds = draft.restUpperSeconds ?? range.1
            }
            return .row
        }

        // Not an entry: intro facts.
        if let range = b.restRange {
            draft.restSeconds = draft.restSeconds ?? range.0
            draft.restUpperSeconds = draft.restUpperSeconds ?? range.1
            producedFact = true
        } else if let rest = entry.restSeconds {
            draft.restSeconds = draft.restSeconds ?? rest
            producedFact = true
        }
        // A weight on a builder that became no row would vanish silently: it is said instead
        // (the round-2 invariant; "… da 12 kg" split off its row by a stray word).
        if let weight = entry.weight {
            let unitText = weight.unit.map { $0 == .kg ? " kg" : " lb" } ?? ""
            let whole = weight.value == weight.value.rounded() && abs(weight.value) < 1e12
            let value = whole ? String(Int(weight.value)) : String(weight.value)
            entry.unread.append((name.isEmpty ? "" : name + " ") + value + unitText)
        }
        // Sets/reps/holds that built no row are leftovers BY CONSTRUCTION (round 2): a nameless
        // "3x8" (its name stolen by a heading or a cut) is said, never dropped.
        if entry.sets != nil || entry.reps != nil || entry.perSetReps != nil || entry.holdSeconds != nil {
            var bits: [String] = []
            if !name.isEmpty { bits.append(name) }
            switch (entry.sets, entry.reps) {
            case (let s?, let r?): bits.append("\(s)x\(r)")
            case (let s?, nil): bits.append("\(s) x ?")
            case (nil, let r?): bits.append("x\(r)")
            case (nil, nil): break
            }
            if let per = entry.perSetReps { bits.append(per.map(String.init).joined(separator: "/")) }
            if let hold = entry.holdSeconds { bits.append("\(hold) s") }
            entry.unread.append(bits.joined(separator: " "))
        }
        // A short first line with no numbers is the heading (135j): at most three words, so
        // assistant chatter ("Here is your workout") never becomes the title (round 2). A bare
        // generic word ("Workout:", "Training") heads the list without naming it.
        if isFirstSegment, draft.name == nil, !name.isEmpty, entry.sets == nil, entry.reps == nil,
           entry.holdSeconds == nil, entry.weight == nil, entry.unread.isEmpty, b.restRange == nil,
           entry.restSeconds == nil, draft.statedCount == nil, b.nameTokens.count <= 3 {
            let allGeneric = b.nameTokens.allSatisfy { genericTitleWords.contains(fold($0).lowercased()) }
            if allGeneric { return .fact }
            let trimmed = name.hasSuffix(":") ? String(name.dropLast()) : name
            if trimmed.count <= SavedWorkouts.nameLimit {
                draft.name = trimmed
                return .fact
            }
        }
        // Numbers that did not become an entry are reported, never silently dropped. A NAME that
        // got no numbers at all ("Hammer Curl" cut off mid-paste, "squats" after a day marker) is
        // said with them: every wordful piece lands somewhere visible (round 2).
        let hasNoNumbers = entry.sets == nil && entry.reps == nil && entry.perSetReps == nil
            && entry.holdSeconds == nil
        if !name.isEmpty, hasNoNumbers {
            entry.unread.insert(name, at: 0)
        }
        if !entry.unread.isEmpty {
            draft.unread.append(contentsOf: entry.unread)
            return producedFact ? .fact : .unreadOnly
        }
        return producedFact ? .fact : .nothing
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
