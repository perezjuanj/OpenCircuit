import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397 (decision 99a/99e): on-screen numbers and dates follow the person's locale. Under en_US they
/// are exactly what master printed; under de_DE and es_ES they use those locales' conventions.
final class LocaleFormattingTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    private let de = Locale(identifier: "de_DE")
    private let es = Locale(identifier: "es_ES")
    /// 2023-11-14 22:13:20 UTC, a Tuesday.
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    private func day(_ template: String, _ locale: Locale) -> String {
        let f = OnScreenFormat.dateFormatter(template: template, locale: locale)
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: date)
    }

    func testOnScreenNumbersAreUnchangedInEnglishAndLocalElsewhere() {
        // en_US: the old "%.1f" output, rounding included, and never grouped.
        XCTAssertEqual(OnScreenFormat.fixed(3.25, digits: 1, locale: us), String(format: "%.1f", 3.25))
        XCTAssertEqual(OnScreenFormat.fixed(3.45, digits: 1, locale: us), "3.5")
        XCTAssertEqual(OnScreenFormat.fixed(1234.56, digits: 1, locale: us), "1234.6")
        XCTAssertEqual(OnScreenFormat.fixed(3.45, digits: 1, locale: de), "3,5")
        XCTAssertEqual(OnScreenFormat.fixed(3.45, digits: 1, locale: es), "3,5")
        XCTAssertEqual(OnScreenFormat.fixed(1234.56, digits: 1, locale: de), "1234,6")
        // A whole format: only the float conversion changes, words and integers don't.
        XCTAssertEqual(OnScreenFormat.string(format: "%d of %.1f km (%+.0f%%)", locale: us, 3, 12.25, 4.0),
                       String(format: "%d of %.1f km (%+.0f%%)", 3, 12.25, 4.0))
        XCTAssertEqual(OnScreenFormat.string(format: "%d of %.1f km (%+.0f%%)", locale: de, 3, 12.25, 4.0),
                       "3 of 12,2 km (+4%)")
        XCTAssertEqual(OnScreenFormat.string(format: "%@ %+.0f%@", locale: de, "HRV", 5.0, " ms"), "HRV +5 ms")
    }

    /// The catalog stores these in Xcode's positional form, and a translation may reorder them (S4).
    func testPositionalSpecifiersPickTheirArgument() {
        // The exact catalog values (en) for the sources' "%+.0f bpm vs your ~%.0f bpm baseline.",
        // "%dh %02dm" and "%@ %+.0f%@ vs your usual %.0f%@".
        XCTAssertEqual(OnScreenFormat.string(format: "%1$+.0f bpm vs your ~%2$.0f bpm baseline.", locale: us, 5.0, 61.0),
                       String(format: "%+.0f bpm vs your ~%.0f bpm baseline.", 5.0, 61.0))
        XCTAssertEqual(OnScreenFormat.string(format: "%1$dh %2$02dm", locale: us, 1, 5), "1h 05m")
        XCTAssertEqual(OnScreenFormat.string(format: "%1$dh %2$02dm", locale: de, 1, 5), "1h 05m")
        XCTAssertEqual(OnScreenFormat.string(format: "%1$@ %2$+.0f%3$@ vs your usual %4$.0f%5$@", locale: us,
                                             "Resting heart rate", 4.0, " bpm", 58.0, " bpm"),
                       "Resting heart rate +4 bpm vs your usual 58 bpm")
        // Reordered, as a translation might, and with German decimals.
        XCTAssertEqual(OnScreenFormat.string(format: "%2$02d min, %1$d h", locale: de, 1, 5), "05 min, 1 h")
        XCTAssertEqual(OnScreenFormat.string(format: "~%2$.1f, dann %1$+.1f", locale: de, 0.5, 36.25), "~36,2, dann +0,5")
        XCTAssertEqual(OnScreenFormat.string(format: "%3$@: %1$.1f %2$@", locale: es, 3.5, "km", "Distancia"),
                       "Distancia: 3,5 km")
    }

    func testUnitsFollowTheLocale() {
        XCTAssertEqual(UnitsFormatter.temperature(36.5, unit: .celsius, locale: us), "36.5 °C")
        XCTAssertEqual(UnitsFormatter.temperature(36.5, unit: .celsius, locale: de), "36,5 °C")
        XCTAssertEqual(UnitsFormatter.temperature(36.5, unit: .celsius, locale: es), "36,5 °C")
        XCTAssertEqual(UnitsFormatter.temperatureDelta(0.5, unit: .celsius, locale: us), "+0.5 °C")
        XCTAssertEqual(UnitsFormatter.temperatureDelta(0.5, unit: .celsius, locale: de), "+0,5 °C")
        XCTAssertEqual(UnitsFormatter.distance(3200, unit: .metric, locale: us), "3.2 km")
        XCTAssertEqual(UnitsFormatter.distance(3200, unit: .metric, locale: de), "3,2 km")
        // The default is the person's locale; on the en_US test host that is today's output.
        if Locale.current.identifier == "en_US" {
            XCTAssertEqual(UnitsFormatter.temperature(36.5, unit: .celsius), "36.5 °C")
        }
    }

    func testOnScreenDatesUseTemplates() {
        // en_US: byte-identical to the fixed formats the views used before.
        let fixed = DateFormatter()
        fixed.locale = us
        fixed.timeZone = TimeZone(identifier: "UTC")
        for (template, format) in [("MMMd", "MMM d"), ("EEEEMMMd", "EEEE, MMM d"), ("HHmm", "HH:mm")] {
            fixed.dateFormat = format
            XCTAssertEqual(day(template, us), fixed.string(from: date), template)
        }
        XCTAssertEqual(day("MMMd", us), "Nov 14")
        XCTAssertEqual(day("MMMd", de), "14. Nov.")
        XCTAssertEqual(day("MMMd", es), "14 nov")
        XCTAssertEqual(day("EEEEMMMd", de), "Dienstag, 14. Nov.")
    }

    /// Hand-rolled plurals became catalog variants with the same English.
    func testPluralsKeepTheirEnglish() {
        XCTAssertEqual(StageDuration.spoken(minutes: 1), "1 minute")
        XCTAssertEqual(StageDuration.spoken(minutes: 2), "2 minutes")
        XCTAssertEqual(StageDuration.spoken(minutes: 60), "1 hour")
        XCTAssertEqual(StageDuration.spoken(minutes: 121), "2 hours 1 minute")
        XCTAssertEqual(String(localized: "\(1) sessions ready to export."), "1 session ready to export.")
        XCTAssertEqual(String(localized: "\(3) sessions ready to export."), "3 sessions ready to export.")
        XCTAssertEqual(String(localized: "\(1) times buzzed"), "once")
        XCTAssertEqual(String(localized: "\(2) times buzzed"), "2 times")
        // The strap's pause count is a whole sentence now (#397, decision 101a).
        XCTAssertEqual(StrapWorkoutCopy.paused(1, for: "0:30"), "Paused 1 time for 0:30 in total; that time isn't counted.")
    }
}
