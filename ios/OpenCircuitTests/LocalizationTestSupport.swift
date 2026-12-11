import Foundation
import XCTest

/// Shared reading of the source string catalogs for the #397 step 2 tests (decision 100).
enum CatalogSource {
    static let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    static let catalogs = [
        "OpenCircuit/Localizable.xcstrings",
        "OpenCircuit/InfoPlist.xcstrings",
        "OpenCircuit/AppShortcuts.xcstrings",
        "ScoresWidget/Localizable.xcstrings",
        "ScoresWidget/InfoPlist.xcstrings",
        "WorkoutWidget/Localizable.xcstrings",
        "WorkoutWidget/InfoPlist.xcstrings",
        "OpenCircuitKit/Sources/OpenCircuitKit/Resources/Localizable.xcstrings",
    ]
    /// The shipped translations and the CLDR plural categories Xcode emits for each (pt-BR, it and fr:
    /// decision 112a).
    static let languages = ["es", "de", "pt-BR", "it", "fr"]
    static let pluralCategories = ["es": ["one", "many", "other"], "de": ["one", "other"],
                                   "pt-BR": ["one", "many", "other"], "it": ["one", "many", "other"],
                                   "fr": ["one", "many", "other"]]

    static func strings(_ path: String) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: ios.appendingPathComponent(path))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any], path)
        return try XCTUnwrap(json["strings"] as? [String: [String: Any]], path)
    }

    /// One translatable text of an entry: the English source and, per language, the value.
    struct Text {
        let catalog: String
        let key: String
        /// "" for a plain value, the plural category, or "phrase N".
        let form: String
        let english: String
        let value: String?
        let state: String?
    }

    static func localization(_ entry: [String: Any], _ lang: String) -> [String: Any]? {
        (entry["localizations"] as? [String: Any])?[lang] as? [String: Any]
    }

    static func unit(_ any: Any?) -> (value: String?, state: String?) {
        let u = (any as? [String: Any])?["stringUnit"] as? [String: Any]
        return (u?["value"] as? String, u?["state"] as? String)
    }

    /// English for a form: the en catalog value when there is one, else the key itself.
    static func english(_ entry: [String: Any], key: String, form: String) -> String {
        guard let en = localization(entry, "en") else { return key }
        if let plural = (en["variations"] as? [String: Any])?["plural"] as? [String: Any] {
            return unit(plural[form]).value ?? unit(plural["other"]).value ?? key
        }
        return unit(en).value ?? key
    }

    /// True when `lang`'s localization of the entry has plural variants.
    static func isPlural(_ entry: [String: Any], _ lang: String) -> Bool {
        (localization(entry, lang)?["variations"] as? [String: Any])?["plural"] != nil
    }

    /// Every (catalog, key, form) text of one language; a missing translation has `value == nil`.
    static func texts(_ lang: String) throws -> [Text] {
        var out: [Text] = []
        for path in catalogs {
            for (key, entry) in try strings(path) {
                let loc = localization(entry, lang)
                if let set = loc?["stringSet"] as? [String: Any] {
                    let values = set["values"] as? [String] ?? []
                    for (i, v) in values.enumerated() {
                        out.append(Text(catalog: path, key: key, form: "phrase \(i)", english: key, value: v,
                                        state: set["state"] as? String))
                    }
                    if values.isEmpty {
                        out.append(Text(catalog: path, key: key, form: "phrase 0", english: key, value: nil, state: nil))
                    }
                } else if let plural = (loc?["variations"] as? [String: Any])?["plural"] as? [String: Any] {
                    for form in pluralCategories[lang] ?? [] {
                        let u = unit(plural[form])
                        out.append(Text(catalog: path, key: key, form: form,
                                        english: english(entry, key: key, form: form), value: u.value, state: u.state))
                    }
                    for extra in plural.keys where !(pluralCategories[lang] ?? []).contains(extra) {
                        out.append(Text(catalog: path, key: key, form: "unexpected plural \(extra)", english: key,
                                        value: nil, state: nil))
                    }
                } else if loc != nil, isPlural(entry, "en") {
                    // An English plural whose translation is one flat string ("%lld Tage" with no
                    // variants reads "1 Tage"): every other test would accept its single form (#414 S3).
                    out.append(Text(catalog: path, key: key, form: "flattened plural", english: key,
                                    value: nil, state: nil))
                } else {
                    let u = unit(loc)
                    out.append(Text(catalog: path, key: key, form: "", english: english(entry, key: key, form: ""),
                                    value: u.value, state: u.state))
                }
            }
        }
        return out
    }
}

/// printf-style specifiers as the catalogs use them (the Swift twin of the checks in
/// `docs/l10n-glossary.md` "Formats").
enum FormatSpecifiers {
    private static let strict = try! NSRegularExpression(
        pattern: #"%(?:([0-9]+)\$)?([-+0#']*[0-9]*(?:\.[0-9]+)?(?:hh|h|ll|l|q|z|t|j)?[@dDiuUxXoOfFeEgGcCsSp])"#)
    private static let percentThenLetter = try! NSRegularExpression(pattern: #"%\s?[A-Za-z@]"#)

    private static func matches(_ re: NSRegularExpression, _ s: String) -> [NSTextCheckingResult] {
        re.matches(in: s, range: NSRange(s.startIndex..., in: s))
    }

    /// A string is a format when it has an argument specifier or an escaped `%%`. A no-argument key
    /// keeps a bare `%` ("Incline % (optional, 0-15)") and is never run through format substitution.
    static func isFormat(_ s: String) -> Bool {
        s.contains("%%") || !matches(strict, s.replacingOccurrences(of: "%%", with: "")).isEmpty
    }

    /// The (argument index, specifier body) pairs, sorted; plain specifiers are numbered in order.
    /// `mixed` is true when positional and plain specifiers appear together.
    static func specifiers(_ s: String) -> (list: [String], mixed: Bool) {
        let t = s.replacingOccurrences(of: "%%", with: "")
        var auto = 0
        var kinds = Set<Bool>()
        var list: [String] = []
        for m in matches(strict, t) {
            let body = String(t[Range(m.range(at: 2), in: t)!])
            if let r = Range(m.range(at: 1), in: t) {
                list.append("\(t[r]):\(body)"); kinds.insert(true)
            } else {
                auto += 1; list.append("\(auto):\(body)"); kinds.insert(false)
            }
        }
        return (list.sorted(), kinds.count > 1)
    }

    /// Problems with `value` as a translation of `english` (empty when it is format-safe).
    static func problems(english: String, value: String) -> [String] {
        var out: [String] = []
        if isFormat(english) {
            let a = specifiers(english), b = specifiers(value)
            if b.mixed { out.append("mixes positional and plain specifiers") }
            if a.list != b.list { out.append("specifiers \(b.list) != English \(a.list)") }
            let unescaped = value.replacingOccurrences(of: "%%", with: "")
            let rest = strict.stringByReplacingMatches(in: unescaped, range: NSRange(unescaped.startIndex..., in: unescaped),
                                                       withTemplate: "")
            if rest.contains("%") { out.append("a literal % must be written %% in a format") }
        } else {
            if value.contains("%%") { out.append("%% in a no-argument string") }
            if !matches(percentThenLetter, value).isEmpty { out.append("% followed by a letter in a no-argument string") }
            if value.filter({ $0 == "%" }).count != english.filter({ $0 == "%" }).count {
                out.append("% count differs from English")
            }
        }
        return out
    }
}
