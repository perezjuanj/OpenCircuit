import Foundation

/// Formatting for machine text (#397, decision 99d/99e): exports, CSV, diagnostics, breadcrumbs and
/// logs. Everything here is pinned to `en_US_POSIX` and the Gregorian calendar, so a file or log line
/// written on a German, Thai or Japanese phone is byte-identical to one written in the US.
///
/// On-screen text never comes through here: it follows the person's locale (`OnScreenFormat`,
/// FormatStyle, date templates). `ios/scripts/i18n_audit.py` checks both sides.
public enum MachineFormat {
    /// The one locale machine text is written in.
    public static let locale = Locale(identifier: "en_US_POSIX")

    /// The Gregorian calendar in `locale`, so "yyyy" is never a Buddhist or Japanese era year.
    public static var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.locale = locale
        return c
    }

    /// A fixed-pattern date formatter for machine text (`yyyy-MM-dd`, `MM-dd HH:mm`, …).
    public static func dateFormatter(_ format: String, timeZone: TimeZone? = nil) -> DateFormatter {
        let f = DateFormatter()
        f.locale = locale
        f.calendar = calendar
        if let timeZone { f.timeZone = timeZone }
        f.dateFormat = format
        return f
    }

    /// `value` with exactly `digits` decimals and a dot, never grouped: printf's "%.<digits>f".
    ///
    /// Deliberately WITHOUT a locale. `String(format:)` with no locale is locale-independent and is
    /// what the exports always wrote; `String(format:locale:)` with any real locale (POSIX included)
    /// may group thousands and rounds like a number formatter (3.45 → "3.4"), which would change
    /// exported bytes.
    public static func fixed(_ value: Double, digits: Int) -> String {
        String(format: "%.\(digits)f", value)
    }
}
