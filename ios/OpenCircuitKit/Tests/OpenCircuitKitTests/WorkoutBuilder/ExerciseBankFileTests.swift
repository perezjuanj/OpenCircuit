import XCTest
@testable import OpenCircuitKit

/// Decision 131a: the shipped bank file, decoded as the app decodes it.
final class ExerciseBankFileTests: XCTestCase {
    private let bank = WorkoutBuilderFixture.bank

    func testUniqueIdsAndCount() {
        XCTAssertEqual(bank.exercises.count, 103)
        XCTAssertEqual(Set(bank.exercises.map(\.id)).count, 103)
    }

    func testSourcePinnedToTheCommit() {
        XCTAssertEqual(bank.commit, "2e71b32c9f78c1c9302772638204fbfafae1e86c")
        XCTAssertEqual(bank.source, "https://github.com/yupipi93/open-exercises-3d")
        XCTAssertEqual(bank.license, "CC-BY-SA-4.0")
    }

    /// Unknown values would fail decoding; this also pins the raw vocabulary.
    func testOnlyKnownSlotGearAndAreaValues() throws {
        let raw = try XCTUnwrap(JSONSerialization.jsonObject(with: WorkoutBuilderFixture.bankData) as? [String: Any])
        let list = try XCTUnwrap(raw["exercises"] as? [[String: Any]])
        let slots = Set(ExerciseSlot.allCases.map(\.rawValue))
        let gear = Set(Gear.allCases.map(\.rawValue))
        let areas = Set(BodyArea.allCases.map(\.rawValue))
        for e in list {
            XCTAssertTrue(slots.contains(e["slot"] as? String ?? ""), "\(e["id"]!)")
            XCTAssertTrue(Set(e["gear"] as? [String] ?? ["?"]).isSubset(of: gear), "\(e["id"]!)")
            XCTAssertTrue(Set(e["skipFor"] as? [String] ?? ["?"]).isSubset(of: areas), "\(e["id"]!)")
            XCTAssertTrue(["standard", "harder"].contains(e["level"] as? String ?? ""), "\(e["id"]!)")
            XCTAssertTrue(["compound", "isolation"].contains(e["kind"] as? String ?? ""), "\(e["id"]!)")
        }
        // Every slot has at least one exercise.
        XCTAssertEqual(Set(bank.exercises.map(\.slot)), Set(ExerciseSlot.allCases))
    }

    func testEveryIdHasAStillAndAllButTheFourHoldsAnAnimation() {
        let art = WorkoutBuilderFixture.libraryURL.appendingPathComponent("art")
        let fm = FileManager.default
        var animated = 0
        for e in bank.exercises {
            XCTAssertTrue(fm.fileExists(atPath: art.appendingPathComponent(e.stillFileName).path), e.id)
            let animation = art.appendingPathComponent("\(e.id)-animation.webp").path
            XCTAssertEqual(fm.fileExists(atPath: animation), e.hold == nil, e.id)
            XCTAssertEqual(e.animated, e.hold == nil, e.id)
            if e.animated { animated += 1 }
        }
        XCTAssertEqual(bank.exercises.filter { $0.hold != nil }.count, 4)
        XCTAssertEqual(animated, 99)
        let files = (try? fm.contentsOfDirectory(atPath: art.path)) ?? []
        XCTAssertEqual(files.count, 202, "art/ holds the staged files and nothing else")
    }

    func testAllSixLanguagesHaveTheSameNumberOfSteps() {
        for e in bank.exercises {
            let counts = ExerciseLanguage.allCases.map { e.steps[$0.rawValue]?.count ?? 0 }
            XCTAssertEqual(Set(counts).count, 1, "\(e.id): \(counts)")
            XCTAssertGreaterThan(counts[0], 0, e.id)
        }
    }

    func testEveryExerciseIsNamedInEveryLanguage() {
        for e in bank.exercises {
            for lang in ExerciseLanguage.allCases where lang != .en {
                let name = e.names[lang.rawValue] ?? ""
                XCTAssertFalse(name.trimmingCharacters(in: .whitespaces).isEmpty, "\(e.id) \(lang)")
            }
        }
    }

    func testLanguageFallbackIsEnglish() throws {
        let e = try XCTUnwrap(bank.exercises.first)
        XCTAssertEqual(ExerciseLanguage.forLocale(Locale(identifier: "pt_BR")), .pt)
        XCTAssertEqual(ExerciseLanguage.forLocale(Locale(identifier: "ja_JP")), .en)
        XCTAssertEqual(e.name(in: .en), e.name)
        XCTAssertEqual(e.steps(in: .en), e.steps["en"])
    }

    /// 131o: none of these words anywhere in the names or steps, in any language.
    func testNoSafetyOrRehabWordsInNamesOrSteps() {
        let banned = ["\\bsafe", "\\brehab", "injury-friendly", "pain-free", "pain free", "\\bsicher",
                      "\\bseguros?\\b", "\\bseguras?\\b", "\\bseguridad", "\\bsegurança", "\\bsûre?s?\\b",
                      "\\bsécurité", "\\bsicur", "\\breha", "rééducation", "riabilita"]
        for e in bank.exercises {
            let text = ([e.name] + Array(e.names.values) + e.steps.values.flatMap { $0 }).joined(separator: " ").lowercased()
            for pattern in banned {
                XCTAssertNil(text.range(of: pattern, options: .regularExpression), "\(e.id) matches \(pattern)")
            }
        }
    }

    /// Skip shoulder: every exercise that lists shoulders among its worked muscles, primary or
    /// secondary, is filtered out when the person skips the shoulder.
    func testEveryShoulderWorkingExerciseSkipsForShoulder() {
        var tagged = 0
        for e in bank.exercises where (e.muscles.primary + e.muscles.secondary).contains(.shoulders) {
            XCTAssertTrue(e.skipFor.contains(.shoulder), "\(e.id) works the shoulders but doesn't skip for shoulder")
            tagged += 1
        }
        XCTAssertGreaterThan(tagged, 0)
        for id in ["wger-1084", "wger-81", "gw-cable-face-pull", "wger-203", "everkinetic-946"] {
            XCTAssertEqual(WorkoutBuilderFixture.byId[id]?.skipFor.contains(.shoulder), true, id)
        }
    }

    /// What is left with only dumbbells and the shoulder skipped, per focus: the different allowed
    /// moves in the focus's slots, and the rows a 40-minute normal workout gets. Printed for the record.
    func testDumbbellsWithShoulderSkippedStillBuildsEveryFocus() {
        for focus in WorkoutFocus.allCases {
            let request = WorkoutRequest(minutes: 40, gear: [.dumbbells], focus: focus, skipped: [.shoulder])
            let slots = Set(WorkoutPlanner.slots(for: focus))
            let moves = WorkoutPlanner.filter(bank.exercises, request).filter { slots.contains($0.slot) }
            let rows: Int
            if case .workout(let items) = WorkoutPlanner.build(request, bank: bank.exercises,
                                                               history: RotationHistory(), seed: 1) {
                rows = items.count
            } else {
                rows = 0
            }
            print("SHOULDER-SKIP focus=\(focus.rawValue) moves=\(moves.count) families=\(Set(moves.map(\.family)).count) rows40=\(rows)")
            XCTAssertGreaterThan(rows, 0, "\(focus)")
        }
    }

    /// French addresses the reader with "vous", like the rest of the app; Spanish is the app's
    /// neutral Latin American Spanish (docs/l10n-glossary.md).
    func testFrenchSaysVousAndSpanishIsLatinAmerican() {
        let tu = "\\b(tu|ton|ta|tes|toi|te)\\b|\\bt’|\\bt'|-toi\\b"
        let spainOnly = "\\b(coger|coge|cógelo|tumba|túmbate|gemelos|suelo|vale|usted|vosotros|ordenador|móvil|pesa rusa)\\b"
        for e in bank.exercises {
            for step in e.steps["fr"] ?? [] {
                XCTAssertNil(step.range(of: tu, options: [.regularExpression, .caseInsensitive]), "\(e.id) fr: \(step)")
            }
            for text in (e.steps["es"] ?? []) + [e.names["es"] ?? ""] {
                XCTAssertNil(text.range(of: spainOnly, options: [.regularExpression, .caseInsensitive]), "\(e.id) es: \(text)")
            }
        }
    }

    /// Italian wrong-meaning errors found in review stay fixed: overhand is "presa prona", underhand
    /// "presa supina", the pull-up bar is "barra", a gym bench is "panca".
    func testItalianGripAndGearWords() throws {
        let it = { (id: String) in WorkoutBuilderFixture.byId[id]?.steps["it"] ?? [] }
        XCTAssertTrue(try XCTUnwrap(it("wger-1652").first).contains("presa prona"))
        XCTAssertTrue(try XCTUnwrap(it("everkinetic-1012").first).contains("presa supina"))
        XCTAssertFalse(it("wger-152")[2].contains("bilanciere"))
        let all = bank.exercises.flatMap { $0.steps["it"] ?? [] }.joined(separator: " ")
        for wrong in ["presa sopra la testa", "presa subdola", "panchina", "ispicchi", "affondamento", "contrahi", " i bracci "] {
            XCTAssertFalse(all.contains(wrong), wrong)
        }
    }

    /// No step ends a list with "repeat for the desired number of repetitions", in any language; a
    /// side switch such a line carried stays.
    func testNoRepeatForTheDesiredNumberLines() throws {
        let phrases = ["en": "desired number", "de": "gewünschte", "es": "desead", "fr": "souhaité",
                       "it": "desiderat", "pt": "desejad"]
        for e in bank.exercises {
            for (lang, phrase) in phrases {
                for step in e.steps[lang] ?? [] {
                    XCTAssertFalse(step.lowercased().contains(phrase), "\(e.id) \(lang): \(step)")
                }
            }
        }
        XCTAssertEqual(WorkoutBuilderFixture.byId["wger-1736"]?.steps["en"]?.last, "Then switch sides.")
        XCTAssertEqual(WorkoutBuilderFixture.byId["everkinetic-167"]?.steps["en"]?.last, "Then switch to the other arm.")
    }

    func testWeightRowsFollowTheGear() throws {
        let squat = try XCTUnwrap(WorkoutBuilderFixture.byId["wger-1951"])
        let goblet = try XCTUnwrap(WorkoutBuilderFixture.byId["wger-203"])
        let band = try XCTUnwrap(WorkoutBuilderFixture.byId["everkinetic-1012"])
        XCTAssertFalse(squat.takesWeight)
        XCTAssertTrue(goblet.takesWeight)
        XCTAssertFalse(band.takesWeight)
    }
}
