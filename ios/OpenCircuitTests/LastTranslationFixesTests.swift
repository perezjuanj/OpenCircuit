import XCTest
@testable import OpenCircuit

/// #397 (#415 review S1 and N2, and the two English leftovers): the last German and Spanish fixes.
@MainActor
final class LastTranslationFixesTests: XCTestCase {
    private func value(_ key: String, _ lang: String) throws -> String {
        let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), "no \(lang).lproj")
        let b = try XCTUnwrap(Bundle(path: path))
        let v = b.localizedString(forKey: key, value: "\u{0}", table: nil)
        XCTAssertNotEqual(v, "\u{0}", "\(lang) has no value for \(key)")
        return v
    }

    /// The buzz count ("einmal", "una vez") is adverbial: it was placed in the clock-time slot
    /// ("Um einmal beim Wecker…", "Vibró a las una vez…").
    func testTheAlarmCountIsNotReadAsAClockTime() throws {
        for key in ["Buzzed %@ at the %@ alarm.",
                    "Buzzed %@ for the %@ alarm, about %@ min late — the ring wasn't heard from any sooner."] {
            let de = try value(key, "de"), es = try value(key, "es")
            XCTAssertFalse(de.contains("Um %1$@"), de)
            XCTAssertTrue(de.contains("um %2$@ %1$@ vibriert"), de)
            XCTAssertFalse(es.contains("las %1$@"), es)
            XCTAssertTrue(es.contains("vibró %1$@"), es)
            // The Spanish time ("7:00 a.m.") never ends the sentence, so no doubled full stop.
            XCTAssertFalse(es.hasSuffix("%2$@."), es)
        }
    }

    /// Decision 112c: the same roles in Brazilian Portuguese, Italian and French: the buzz count follows the
    /// verb, and the clock time is the alarm's.
    func testTheAlarmCountIsNotReadAsAClockTimeInPortugueseItalianAndFrench() throws {
        for key in ["Buzzed %@ at the %@ alarm.",
                    "Buzzed %@ for the %@ alarm, about %@ min late — the ring wasn't heard from any sooner."] {
            let pt = try value(key, "pt-BR"), it = try value(key, "it"), fr = try value(key, "fr")
            XCTAssertTrue(pt.hasPrefix("Vibrou %1$@ "), pt)
            XCTAssertTrue(pt.contains("das %2$@"), pt)
            XCTAssertTrue(it.hasPrefix("Ha vibrato %1$@ "), it)
            XCTAssertTrue(it.contains("delle %2$@"), it)
            XCTAssertTrue(fr.contains("vibré %1$@ "), fr)
            for (v, clock) in [(pt, "às %1$@"), (it, "alle %1$@"), (fr, "à %1$@")] { XCTAssertFalse(v.contains(clock), v) }
        }
    }

    func testASpanishClockTimeEndingTheSentenceIsNotFollowedByASecondFullStop() {
        XCTAssertEqual(HealthNotificationCenter.closingSentence("Frecuencia cardiaca alta detectada a las 4:16 p.m.."),
                       "Frecuencia cardiaca alta detectada a las 4:16 p.m.")
        XCTAssertEqual(HealthNotificationCenter.closingSentence("High heart rate detected at 4:16 PM."),
                       "High heart rate detected at 4:16 PM.")
        XCTAssertEqual(HealthNotificationCenter.closingSentence("Wait..."), "Wait...")
    }

    func testRecoveryHRVAndTheZoneVoiceOverWordsAreTranslated() throws {
        XCTAssertEqual(try value("Recovery HRV", "de"), "Erholungs-HRV")
        XCTAssertEqual(try value("Recovery HRV", "es"), "VFC de recuperación")
        XCTAssertEqual(try value("a11y.zoneRange.bpm", "de"), " Schläge pro Minute")
        XCTAssertEqual(try value("a11y.zoneRange.to", "es"), " a ")
        XCTAssertTrue(try value("Synced to Health: %@ samples, %@ Recovery HRV", "de").contains("Erholungs-HRV"))
        XCTAssertTrue(try value("Synced to Health: %@ Recovery HRV", "es").contains("VFC de recuperación"))
    }

    /// English is unchanged (the English sync lead and zone label are pinned in RecoveryHRVHealthTests and
    /// HeartRateZoneAppTests).
    func testEnglishIsUnchanged() throws {
        try XCTSkipUnless(Locale.preferredLanguages.first?.hasPrefix("en") ?? true, "asserts English; the host runs in another language")
        XCTAssertEqual(HealthKitWriter.recoveryHRVName, "Recovery HRV")
    }
}
