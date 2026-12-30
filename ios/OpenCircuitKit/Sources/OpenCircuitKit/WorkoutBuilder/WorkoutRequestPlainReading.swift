// What Swift reads from a typed request by itself (#504, decision 133l), from closed word lists in the
// app's six languages:
// - the equipment, always: the on-device model gave "chest day" a bench and "full body, 45 minutes" a
//   whole gym, so equipment counts only when the message names it;
// - the whole request, when the model refuses or times out ("30 min, dumbbells, skip shoulder" was
//   refused by the system's filter). It is strict about pain: a sore spot it can't place reads nothing.
//
// Never logged, stored or put in diagnostics, like the rest of the text box (131j).

import Foundation

extension WorkoutRequestReadingGlue {

    // MARK: Equipment

    // i18n: machine (matched against the message, never shown)
    private static let pullUpBarPhrases = [
        "pull up bar", "pullup bar", "chin up bar", "chinup bar", "klimmzugstange", "barra fija", "barra de dominadas",
        "barra fixa", "barra de pull up", "barre fixe", "barre de traction", "sbarra", "barra per trazioni", "barra trazioni",
    ]
    private static let exercisePhrases = ["bench press", "benchpress", "bench dip", "bankdruck", "band pull"]
    private static let gearNeedles: [(Gear, [String])] = [
        (.dumbbells, ["dumbbell", "dumbell", "dumb bell", "db ", "dbs ", "free weight", "kurzhantel", "hantel", "mancuerna",
                      "haltere", "manubri", "halter "]),
        (.barbell, ["barbell", "bar bell", "bar ", "free weight", "langhantel", "barra ", "barre ", "bilancier"]),
        (.kettlebell, ["kettlebell", "kettle bell", "kb ", "kugelhantel", "pesa rusa", "pesas rusas"]),
        (.bench, ["bench", "hantelbank", "bank ", "banco ", "banc ", "panca "]),
        (.bands, ["band ", "bands ", "resistance band", "widerstandsband", "fitnessband", "bander ", "banda ", "bandas ",
                  "bande ", "elastique", "elastic", "elastici", "gomas "]),
        (.cables, ["cable", "kabel", "polea", "poulie", "cavi ", "cavo ", "polia", "cabo ", "cabos "]),
        (.machines, ["machine", "maschine", "maquina", "macchin"]),
    ]
    private static let gymWords: Set<String> = [
        "gym", "fitnessstudio", "gimnasio", "palestra", "academia", "ginasio",
    ]
    private static let gymPhrases = ["salle de sport", "salle de muscu", "full equipment", "all equipment"]
    private static let notAWholeGym: Set<String> = ["home", "hotel", "garage", "college", "no", "without"]
    private static let bodyweightPhrases = [
        "bodyweight", "body weight", "korpergewicht", "eigengewicht", "peso corporal", "poids du corps", "corpo libero",
        "peso do corpo",
    ]
    private static let equipmentNouns = [
        "equipment", "gear", "weights", "gerat", "ausrustung", "equipo", "equipamiento", "material", "materiel",
        "equipement", "attrezz", "equipamento", "aparelho", "pesas", "pesi ", "poids", "gewicht",
    ]

    /// The equipment the message names; nil when it names none. The empty set = "no equipment".
    public static func namedGear(in message: String) -> Set<Gear>? {
        var m = " " + folded(message) + " "
        var out = Set<Gear>()
        for phrase in pullUpBarPhrases where m.contains(" " + phrase) {
            if !negated(m, at: m.range(of: " " + phrase)!) { out.insert(.pullUpBar) }
            m = m.replacingOccurrences(of: " " + phrase, with: " ")
        }
        // An exercise's name is not the equipment someone has ("bench press").
        for phrase in exercisePhrases { m = m.replacingOccurrences(of: " " + phrase, with: " ") }
        for (gear, needles) in gearNeedles {
            for needle in needles {
                guard let r = m.range(of: " " + needle) else { continue }
                if !negated(m, at: r) { out.insert(gear) }
                break
            }
        }
        let words = m.split(separator: " ").map(String.init)
        for (i, word) in words.enumerated() where gymWords.contains(word) {
            if i == 0 || !notAWholeGym.contains(words[i - 1]) { return Set(Gear.allCases) }
        }
        if gymPhrases.contains(where: { m.contains(" " + $0) }) { return Set(Gear.allCases) }
        if !out.isEmpty { return out }
        if bodyweightPhrases.contains(where: { m.contains(" " + $0) }) { return [] }
        for noun in equipmentNouns {
            if let r = m.range(of: " " + noun), negated(m, at: r, within: 2) { return [] }
        }
        return nil
    }

    private static func negated(_ m: String, at r: Range<String.Index>, within count: Int = 2) -> Bool {
        m[..<r.lowerBound].split(separator: " ").suffix(count).contains { negators.contains(String($0)) }
    }

    // MARK: The whole request, without the model

    private static let sorenessNeedles = [
        "hurt", "sore", "pain", "ache", "aching", "injur", "bad ", "bugging", "tight", "tweaked", "sensitive", "protect",
        "careful", "easy on", "weh", "schmerz", "verletz", "schon", "duele", "dolor", "lesion", "molest", "cuidar",
        "mal ", "douleur", "bless", "menager", "male ", "dolore", "infortun", "fastidio", "doi", "doendo", "dor ",
        "lesao", "machuc", "poupar",
    ]
    private static let areaWords: [(BodyArea, [String])] = [
        (.shoulder, ["shoulder", "schulter", "hombro", "epaule", "spalla", "spalle", "ombro"]),
        (.knee, ["knee", "knie", "rodilla", "genou", "ginocchi", "joelho"]),
        (.lowerBack, ["back", "rucken", "espalda", "lumbar", "dos ", "schiena", "lombar", "costas"]),
        (.wrist, ["wrist", "handgelenk", "muneca", "poignet", "polso", "polsi", "pulso", "punho"]),
        (.hip, ["hip ", "hips ", "hufte", "cadera", "hanche", "anca ", "anche ", "quadril"]),
        (.neck, ["neck", "nacken", "cuello", "nuque", "cou ", "collo ", "pescoco"]),
        (.elbow, ["elbow", "ellbogen", "ellenbogen", "codo", "coude", "gomito", "gomiti", "cotovelo"]),
        (.ankle, ["ankle", "knochel", "sprunggelenk", "tobillo", "cheville", "caviglia", "caviglie", "tornozelo"]),
    ]
    /// Nobody trains these, so naming one always means "look after it" (except in "knee raises").
    private static let joints: Set<BodyArea> = [.knee, .wrist, .elbow, .ankle, .neck]
    private static let clauseWords: Set<String> = ["and", "but", "und", "aber", "y", "pero", "et", "mais", "e", "ma", "mas"]

    /// The request as far as the closed word lists go; nil when they find nothing, or when something
    /// hurts and the message doesn't say what in words listed here.
    public static func plainReading(of message: String) -> WorkoutRequestReading? {
        var skipped = Set<BodyArea>()
        var consumed: [String] = []
        for clause in clauses(message) {
            let c = " " + clause + " "
            let sore = sorenessNeedles.contains { c.contains(" " + $0) }
            let refused = clause.split(separator: " ").contains { negators.contains(String($0)) }
            var found = Set<BodyArea>()
            for (area, needles) in areaWords {
                guard let needle = needles.first(where: { c.contains(" " + $0) }), let r = c.range(of: " " + needle) else { continue }
                let after = c[r.upperBound...].split(separator: " ").prefix(2)
                let isExercise = after.contains { $0.hasPrefix("raise") || $0.hasPrefix("thrust") || $0.hasPrefix("press") }
                if sore || (refused && !isExercise) || (joints.contains(area) && !isExercise) { found.insert(area) }
            }
            if sore && found.isEmpty { return nil }
            if !found.isEmpty {
                skipped.formUnion(found)
                consumed.append(clause)
            }
        }
        let scan = scanned(message: message, consumedQuotes: consumed)
        let (focus, emphasis) = focusAndEmphasis(trained: scan.trained.subtracting(scan.avoided), avoided: scan.avoided)
        let gear = namedGear(in: message)
        let minutes = namedMinutes(in: message)
        guard focus != nil || gear != nil || minutes != nil || !skipped.isEmpty else { return nil }
        return WorkoutRequestReading(minutes: minutes, gear: gear, focus: focus, emphasis: emphasis,
                                     wantsCore: namesCore(trained: scan.trained, avoided: scan.avoided, focus: focus),
                                     skipped: skipped.isEmpty ? nil : skipped)
    }

    /// The message cut at punctuation and at "and"/"but", each part folded.
    private static func clauses(_ message: String) -> [String] {
        message.components(separatedBy: CharacterSet(charactersIn: ",.;:!?\n()")).flatMap { part -> [String] in
            var out: [[String]] = [[]]
            for word in folded(part).split(separator: " ").map(String.init) {
                if clauseWords.contains(word) { out.append([]) } else { out[out.count - 1].append(word) }
            }
            return out.filter { !$0.isEmpty }.map { $0.joined(separator: " ") }
        }
    }

    /// "30 min", "45 minutes", "20 Minuten", "1 hour".
    static func namedMinutes(in message: String) -> Int? {
        let words = folded(message).split(separator: " ").map(String.init)
        for (i, word) in words.enumerated() {
            let digits = word.prefix { $0.isNumber }
            guard let n = Int(digits), (1...240).contains(n) else { continue }
            let unit = digits.count < word.count ? String(word.dropFirst(digits.count)) : (i + 1 < words.count ? words[i + 1] : "")
            if unit.hasPrefix("min") { return n }
            if n <= 3, ["h", "hour", "hours", "stunde", "stunden", "hora", "horas", "heure", "heures", "ora", "ore"].contains(unit) {
                return n * 60
            }
        }
        return nil
    }
}
