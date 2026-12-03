import XCTest
@testable import OpenCircuit

/// "Your week" (#427): the model files never log a prompt, a reply or a model error, never name the
/// server-side model, and reach the model only through the shared on-device writer.
/// (`SleepRecapSourceTests.testNoAppSourceNamesTheServerModel` already scans every app source,
/// these files included, for `PrivateCloudCompute`.)
final class WeeklyReadSourceTests: XCTestCase {

    private func code(_ relative: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("OpenCircuit/" + relative)
        return try String(contentsOf: url, encoding: .utf8)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    func testTheWeeklyReadFilesNeverLogAndNeverNameTheServerModel() throws {
        for file in ["Trends/WeeklyReadModel.swift", "Trends/WeeklyReadCard.swift", "Trends/WeeklyReadCopy.swift"] {
            let c = try code(file)
            for banned in ["print(", "Logger", "os_log", "NSLog", "debugPrint", "dump(", "PrivateCloudCompute"] {
                XCTAssertFalse(c.contains(banned), "\(file) must not use \(banned)")
            }
        }
    }

    func testTheModelIsReachedOnlyThroughTheOnDeviceWriter() throws {
        let model = try code("Trends/WeeklyReadModel.swift")
        XCTAssertTrue(model.contains("SleepRecapModel.writeLine"))
        XCTAssertFalse(model.contains("LanguageModelSession"), "no second, unreviewed model call site")
        let writer = try code("SleepRecapRow.swift")
        XCTAssertTrue(writer.contains("SystemLanguageModel.default"))
        XCTAssertTrue(writer.contains("temperature: 0.3"))
    }

    /// 106d "a fresh session per attempt": the shared writer creates its `LanguageModelSession` INSIDE
    /// the attempt loop, so a rejected reply never sits in the retry's context.
    func testEachAttemptGetsAFreshSession() throws {
        let writer = try code("SleepRecapRow.swift")
        let loop = try XCTUnwrap(writer.range(of: "for _ in 0..<attempts {"), "the attempt loop")
        let session = try XCTUnwrap(writer.range(of: "LanguageModelSession(model:"), "the session")
        XCTAssertGreaterThan(session.lowerBound, loop.upperBound, "the session must be created inside the loop")
        XCTAssertEqual(writer.components(separatedBy: "LanguageModelSession(").count - 1, 1, "one creation site")
        // Inside the loop's own body: no closing brace at the loop's indentation in between.
        guard session.lowerBound > loop.upperBound else { return }
        let between = writer[loop.upperBound..<session.lowerBound]
        XCTAssertFalse(between.contains("\n        }\n"), "the session is created after the loop body ended")
    }

    /// 106d/106g: the byline is drawn only under model text, and only through the pure
    /// `WeeklyReadCopy.showsByline` rule: under the model read, and under a model plan only when the read
    /// above it is not model text (one byline per card). Every `Text(WeeklyReadCopy.byline)` in the card
    /// sits directly under one of these two guards, so the view can't bypass the tested rule.
    func testTheBylineIsDrawnOnlyBehindTheShowsBylineRule() throws {
        let lines = try code("Trends/WeeklyReadCard.swift")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        let sites = lines.indices.filter { lines[$0].contains("Text(WeeklyReadCopy.byline)") }
        XCTAssertEqual(sites.count, 2, "one byline under the read, one under a model plan")
        let readGuard = "if WeeklyReadCopy.showsByline(read: shownRead, plan: nil) {"
        let planGuard = ["if !WeeklyReadCopy.showsByline(read: shownRead, plan: nil),",
                         "WeeklyReadCopy.showsByline(read: nil, plan: shownPlan) {"]
        guard sites.count == 2, sites[0] >= 1, sites[1] >= 2 else { return }
        XCTAssertEqual(lines[sites[0] - 1], readGuard, "the read's byline is guarded by the rule")
        XCTAssertEqual(Array(lines[(sites[1] - 2)..<sites[1]]), planGuard, "the plan's byline is guarded by the rule")
    }
}
