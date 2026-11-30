import Foundation

/// On-screen number and date formatting (#397, decision 99e). It follows the person's locale, so
/// German reads "3,5" and "14. Nov.", while an en_US phone reads exactly what it always has.
/// Machine text (exports, diagnostics, breadcrumbs) uses `MachineFormat` instead.
public enum OnScreenFormat {
    /// `String(format:)` with the locale's decimal separator, and nothing else changed.
    ///
    /// `String(format:locale:)` is NOT a drop-in replacement: with a real locale it groups thousands
    /// ("1,234.6") and rounds like a number formatter (3.45 → "3.4" where printf gives "3.5"), so
    /// English output would change. Here each conversion is printed exactly as before (printf, no
    /// locale) and only a floating-point conversion's "." becomes `locale.decimalSeparator`. Positional
    /// specifiers (`%1$d`, `%2$+.0f`, `%3$@`) pick their argument, so a translation may reorder them.
    public static func string(format: String, locale: Locale = .current, _ args: CVarArg...) -> String {
        string(format: format, locale: locale, arguments: args)
    }

    public static func string(format: String, locale: Locale = .current, arguments args: [CVarArg]) -> String {
        let separator = locale.decimalSeparator ?? "."
        var out = ""
        var next = 0
        var i = format.startIndex
        while i < format.endIndex {
            guard format[i] == "%" else {
                out.append(format[i])
                i = format.index(after: i)
                continue
            }
            // Positional form (`%2$.0f`, what Xcode writes into the catalog and translators may reorder):
            // the digits before `$` pick the argument, and the spec is printed without them.
            var j = format.index(after: i)
            var position: Int?
            var k = j
            while k < format.endIndex, format[k].isASCII, format[k].isNumber { k = format.index(after: k) }
            if k > j, k < format.endIndex, format[k] == "$", let n = Int(format[j..<k]), n > 0 {
                position = n
                j = format.index(after: k)
            }
            let flagsStart = j
            while j < format.endIndex, "-+ #0123456789.hlqLzjt".contains(format[j]) {
                j = format.index(after: j)
            }
            guard j < format.endIndex else { out += format[i...]; break }
            let spec = "%" + String(format[flagsStart...j])
            let conversion = format[j]
            let index = position.map { $0 - 1 } ?? next
            if conversion == "%" {
                out += "%"
            } else if index < args.count {
                let piece = String(format: spec, args[index])
                if position == nil { next += 1 }
                out += "fFeEgGaA".contains(conversion) && separator != "."
                    ? piece.replacingOccurrences(of: ".", with: separator) : piece
            } else {
                out += String(format[i...j])
            }
            i = format.index(after: j)
        }
        return out
    }

    /// `value` with exactly `digits` decimals in `locale`, ungrouped: what `"%.<digits>f"` printed
    /// before (same rounding), with the locale's decimal separator. en_US: 3.45 → "3.5" at 1 digit.
    public static func fixed(_ value: Double, digits: Int, locale: Locale = .current) -> String {
        string(format: "%.\(digits)f", locale: locale, value)
    }

    /// A date formatter from a template (`"MMMd"`, `"EEEEMMMd"`), never a fixed `dateFormat`, so the
    /// order, punctuation and month names follow `locale`. en_US: "MMMd" → "Nov 14".
    public static func dateFormatter(template: String, locale: Locale = .current) -> DateFormatter {
        let f = DateFormatter()
        f.locale = locale
        f.setLocalizedDateFormatFromTemplate(template)
        return f
    }

    /// The language the app's copy is shown in, as a locale for joining words ("A or B" / "A oder B").
    /// Not `.current`: that is the region's format, so an English phone set to a German region would
    /// read "A oder B" inside an English sentence.
    public static var languageLocale: Locale {
        Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")
    }
}
