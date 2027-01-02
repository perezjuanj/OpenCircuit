import Foundation
import XCTest

/// Source rules for the workout builder (#504, decision 131) that a runtime test can't see:
/// where the card sits on the Activity tab (131n), that the typed message is never logged or kept and
/// never leaves the device (131j), that nothing here reaches Apple Health or the workout recorders,
/// and the words the copy must never use (131g, 131o).
final class WorkoutBuilderSourceTests: XCTestCase {
    private var ios: URL {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
    }

    private func read(_ path: String) throws -> String {
        try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
    }

    private func builderSources() throws -> [(String, String)] {
        let dir = ios.appendingPathComponent("OpenCircuit/WorkoutBuilder")
        let names = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".swift") }.sorted()
        XCTAssertGreaterThanOrEqual(names.count, 9, "the builder's files moved: \(names)")
        return try names.map { ($0, try String(contentsOf: dir.appendingPathComponent($0), encoding: .utf8)) }
    }

    /// Code only: line comments dropped, so a rule can be explained in a comment.
    private func code(_ source: String) -> String {
        source.split(separator: "\n", omittingEmptySubsequences: false).map { line -> Substring in
            guard let r = line.range(of: "//") else { return line }
            return line[..<r.lowerBound]
        }.joined(separator: "\n")
    }

    // MARK: 131n

    func testTheCardSitsDirectlyAboveTheWorkoutCardsOnEitherDeviceAndLayout() throws {
        let source = try read("OpenCircuit/ContentView.swift")
        let tabStart = try XCTUnwrap(source.range(of: "private var activityTab: some View {"))
        let tab = String(source[tabStart.upperBound...].prefix(4000))
        let card = try XCTUnwrap(tab.range(of: "MyWorkoutsCard(recoveryNeedsImprovement:"), "the card is on the Activity tab")
        let ringCard = try XCTUnwrap(tab.range(of: "if ringActive { workoutCard }"))
        let strapCard = try XCTUnwrap(tab.range(of: "StrapWorkoutCard(recorder:"))
        XCTAssertLessThan(card.lowerBound, ringCard.lowerBound)
        XCTAssertLessThan(card.lowerBound, strapCard.lowerBound)
        // Between the card and the WORKOUT cards: only comments and the closing brace.
        let between = code(String(tab[card.upperBound..<ringCard.lowerBound]))
        XCTAssertEqual(between.filter { !$0.isWhitespace }, "todayScores?.recovery.result?.tier==.needsImprovement)}",
                       "nothing may sit between the card and the WORKOUT card")
        // Its only condition is "no workout records": not the layout, not the device.
        let before = code(String(tab[..<card.lowerBound]))
        let gate = try XCTUnwrap(before.split(separator: "\n").last { $0.contains("if ") })
        XCTAssertEqual(gate.trimmingCharacters(in: .whitespaces), "if !workoutIsRecording && !strapWorkouts.isRecording {")
        XCTAssertFalse(String(tab.prefix(upTo: card.lowerBound)).contains("if isWide"))
    }

    // MARK: 131j

    func testTheTypedMessageIsNeverLoggedStoredOrSentAway() throws {
        let banned = ["print(", "debugPrint(", "dump(", "Logger", "os_log", "NSLog", "Breadcrumb", "Diagnostics",
                      "OSSignposter", "PrivateCloudCompute", "privateCloud", "URLSession", "UserDefaults", "AppStorage"]
        for (name, source) in try builderSources() where ["WorkoutRequestModel.swift", "MyWorkoutsCard.swift"].contains(name) {
            let body = code(source)
            for word in banned {
                XCTAssertFalse(body.contains(word), "\(name) uses \(word)")
            }
        }
        for (name, source) in try builderSources() {
            let body = code(source)
            for word in ["print(", "Logger(", "os_log", "NSLog", "PrivateCloudCompute", "URLSession"] {
                XCTAssertFalse(body.contains(word), "\(name) uses \(word)")
            }
        }
        let kit = try read("OpenCircuitKit/Sources/OpenCircuitKit/WorkoutBuilder/WorkoutRequestReading.swift")
        for word in ["print(", "Logger", "os_log", "NSLog", "UserDefaults", "write("] {
            XCTAssertFalse(code(kit).contains(word), "the request glue uses \(word)")
        }
        // 135k: the exact path's parser and matcher read the message in memory and nothing else.
        for file in ["ExactWorkoutText.swift", "ExactWorkoutMatch.swift"] {
            let source = code(try read("OpenCircuitKit/Sources/OpenCircuitKit/WorkoutBuilder/\(file)"))
            for word in ["print(", "Logger", "os_log", "NSLog", "UserDefaults", "write(", "URLSession",
                         "Diagnostics", "Breadcrumb", "FileManager"] {
                XCTAssertFalse(source.contains(word), "\(file) uses \(word)")
            }
        }
    }

    func testEachReadUsesAFreshGreedySession() throws {
        let source = code(try read("OpenCircuit/WorkoutBuilder/WorkoutRequestModel.swift"))
        let read = try XCTUnwrap(source.range(of: "func read(prompt: String)"))
        let body = String(source[read.upperBound...].prefix(1200))
        XCTAssertTrue(body.contains("LanguageModelSession("), "a fresh session inside read(prompt:)")
        XCTAssertTrue(body.contains(".greedy"), "greedy sampling")
        XCTAssertEqual(source.components(separatedBy: "LanguageModelSession(").count - 1, 1,
                       "no session is kept anywhere else")
    }

    // MARK: The title

    /// The title heads the screen, above the plan, and only the person's own typing pins it.
    func testTheTitleHeadsTheEditor() throws {
        let source = code(try read("OpenCircuit/WorkoutBuilder/WorkoutEditorView.swift"))
        let header = try XCTUnwrap(source.range(of: "if showsPlan { header }"))
        let plan = try XCTUnwrap(source.range(of: "planSection"))
        XCTAssertLessThan(header.lowerBound, plan.lowerBound)
        XCTAssertFalse(source.contains(".onChange(of: model.name)"), "a title set by the model isn't an edit")
        XCTAssertFalse(source.contains(".background(.bar)"), "no glass behind the Save button")
    }

    // MARK: Scope of part 1

    func testNothingHereTouchesHealthOrTheRecorders() throws {
        for (name, source) in try builderSources() {
            let body = code(source)
            for word in ["import HealthKit", "HKHealthStore", "HealthKitWriter", "WorkoutSessionManager",
                         "StrapWorkoutRecorder", "import CoreBluetooth", "ModelContext", "@Model"] {
                XCTAssertFalse(body.contains(word), "\(name) uses \(word)")
            }
            XCTAssertFalse(body.contains("\"play"), "\(name): part 1 shows no play button")
        }
    }

    // MARK: Words (131g, 131o)

    /// F1: the Sources & Methods paragraph says OpenCircuit chose the exercise names, in every language.
    func testSourcesBodySaysOpenCircuitChoseTheNames() throws {
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: ios.appendingPathComponent("OpenCircuit/Localizable.xcstrings"))) as? [String: Any]
        let strings = try XCTUnwrap(catalog?["strings"] as? [String: Any])
        let copy = try read("OpenCircuit/WorkoutBuilder/WorkoutBuilderCopy.swift")
        let marker = "static let sourcesBody = String(localized: \""
        let tail = try XCTUnwrap(copy.components(separatedBy: marker).dropFirst().first)
        let key = try XCTUnwrap(tail.components(separatedBy: "\")").first)
        XCTAssertTrue(key.contains("OpenCircuit chose the exercise names"))
        XCTAssertFalse(key.contains("unchanged at one commit"))
        let locs = try XCTUnwrap((strings[key] as? [String: Any])?["localizations"] as? [String: Any], "sourcesBody is in the catalog")
        let expected = ["de": "Übungsnamen ausgewählt", "es": "eligió los nombres", "fr": "a choisi les noms",
                        "it": "ha scelto i nomi", "pt-BR": "escolheu os nomes"]
        for (lang, phrase) in expected {
            let value = ((locs[lang] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String ?? ""
            XCTAssertTrue(value.contains(phrase), "\(lang): \(value)")
        }
    }

    func testTheCopyNeverMakesHealthClaims() throws {
        let catalog = try JSONSerialization.jsonObject(with: Data(contentsOf: ios.appendingPathComponent("OpenCircuit/Localizable.xcstrings"))) as? [String: Any]
        let strings = try XCTUnwrap(catalog?["strings"] as? [String: Any])
        let copy = try read("OpenCircuit/WorkoutBuilder/WorkoutBuilderCopy.swift")
        // Every key this file looks up (the literal after `String(localized: "`).
        let keys = copy.components(separatedBy: "String(localized: \"").dropFirst().compactMap { part -> String? in
            var key = ""
            var escaped = false
            for c in part {
                if escaped { key.append(c); escaped = false; continue }
                if c == "\\" { escaped = true; key.append(c); continue }
                if c == "\"" { return key }
                key.append(c)
            }
            return nil
        }
        XCTAssertGreaterThan(keys.count, 60)
        let banned = try NSRegularExpression(pattern: "\\bsafe|safety|rehab|reha\\b|injur|pain[- ]?free|painless|science|scientific|"
            + "therap|heal\\b|schmerzfrei|sans douleur|senza dolore|sin dolor|sem dor|wissenschaft|científic|scientifi|"
            + "verletzung|lesión|blessure|infortun|lesão|—", options: [.caseInsensitive])
        var checked = 0
        for key in keys {
            guard let entry = strings[key] as? [String: Any] else { continue }
            var texts = [key]
            if let locs = entry["localizations"] as? [String: Any] {
                for case let loc as [String: Any] in locs.values {
                    if let unit = loc["stringUnit"] as? [String: Any], let value = unit["value"] as? String { texts.append(value) }
                }
            }
            for text in texts {
                checked += 1
                let hit = banned.firstMatch(in: text, range: NSRange(text.startIndex..., in: text))
                XCTAssertNil(hit, "banned word in \"\(text)\"")
            }
        }
        XCTAssertGreaterThan(checked, keys.count, "the catalog holds the builder's keys")
    }
}
