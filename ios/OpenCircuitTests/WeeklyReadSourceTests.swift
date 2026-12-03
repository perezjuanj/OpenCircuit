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
}
