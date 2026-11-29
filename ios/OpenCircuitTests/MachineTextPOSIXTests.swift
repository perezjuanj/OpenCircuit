import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397 (decision 99d/99e): machine text (exports, CSV, diagnostics, breadcrumbs) is pinned to
/// `en_US_POSIX` and the Gregorian calendar, so it is byte-identical on a German phone with a
/// Buddhist calendar. Each check sets the hostile locale up explicitly and proves the machine output
/// differs from it and equals the POSIX one.
final class MachineTextPOSIXTests: XCTestCase {
    private let utc = TimeZone(identifier: "UTC")!
    /// 2026-03-05 12:34:56 UTC.
    private let date = Date(timeIntervalSince1970: 1_772_714_096)
    private let hostile = Locale(identifier: "de_DE@calendar=buddhist")

    private func hostileFormatter(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = hostile
        f.calendar = Calendar(identifier: .buddhist)
        f.timeZone = utc
        f.dateFormat = format
        return f
    }

    func testTheMachineFormatterIsPinnedToPOSIXAndGregorian() {
        XCTAssertEqual(MachineFormat.locale.identifier, "en_US_POSIX")
        XCTAssertEqual(MachineFormat.calendar.identifier, .gregorian)
        let f = MachineFormat.dateFormatter("yyyy-MM-dd", timeZone: utc)
        XCTAssertEqual(f.locale.identifier, "en_US_POSIX")
        XCTAssertEqual(f.calendar.identifier, .gregorian)
    }

    func testMachineDatesIgnoreAGermanBuddhistPhone() {
        for (format, expected) in [("yyyy-MM-dd", "2026-03-05"), ("yyyy-MM-dd HH:mm", "2026-03-05 12:34"),
                                   ("MM-dd HH:mm", "03-05 12:34"), ("MM-dd", "03-05"), ("HH:mm", "12:34")] {
            XCTAssertEqual(MachineFormat.dateFormatter(format, timeZone: utc).string(from: date), expected, format)
        }
        // The pin matters: the same pattern in the hostile locale is a different year.
        XCTAssertEqual(hostileFormatter("yyyy-MM-dd").string(from: date), "2569-03-05")
    }

    func testMachineNumbersKeepADotAndNoGrouping() {
        XCTAssertEqual(MachineFormat.fixed(1234.5, digits: 2), "1234.50")
        XCTAssertEqual(MachineFormat.fixed(0.91254, digits: 4), "0.9125")
        XCTAssertEqual(MachineFormat.fixed(36.0, digits: 0), "36")
        // printf, not a number formatter: no grouping, and printf's rounding (a locale-aware format
        // would print "3.4" here, and "1,234.50" above even in en_US).
        XCTAssertEqual(MachineFormat.fixed(3.45, digits: 1), "3.5")
        XCTAssertEqual(MachineFormat.fixed(3.45, digits: 1), String(format: "%.1f", 3.45))
        XCTAssertNotEqual(String(format: "%.2f", locale: hostile, 1234.5), MachineFormat.fixed(1234.5, digits: 2),
                          "the hostile locale differs")
    }

    /// The sleep CSV (exports) writes dot decimals and ISO days, whatever the phone's locale.
    func testTheSleepCSVIsPOSIX() {
        let night = Calendar.current.startOfDay(for: date)
        let row = ExportEngine.SleepRow(night: night, asleepMin: 420, deepMin: 80, lightMin: 240, remMin: 100,
                                        awakeMin: 30, efficiency: 0.91254, skinTempC: 33.104,
                                        sleepScore: 81, stressScore: 30, feelScore: 0,
                                        hrDeep: 50, hrLight: 55, hrRem: 58, hrAwake: 62, movementLevels: [1, 2])
        let csv = ExportEngine.sleepCSV([row])
        let line = csv.components(separatedBy: "\n")[1]
        XCTAssertTrue(line.hasPrefix(MachineFormat.dateFormatter("yyyy-MM-dd").string(from: night) + ","), line)
        XCTAssertTrue(line.contains(",0.9125,"), line)
        XCTAssertTrue(line.contains(",33.10,"), line)
        XCTAssertEqual(ExportEngine.dayStamp(date), MachineFormat.dateFormatter("yyyy-MM-dd").string(from: date))
    }

    /// The strap workout's append-only sample file (a machine file read back by the app).
    func testTheStrapSampleLineIsPOSIX() {
        let line = StrapWorkoutSampleLine.encode(HRSample(bpm: 142, start: date.addingTimeInterval(-1), end: date))
        XCTAssertEqual(line, "1772714096.000,142\n")
        XCTAssertEqual(StrapWorkoutSampleLine.decode(line).first?.bpm, 142)
    }

    /// Breadcrumb and diagnostics formatters must not take the phone's locale: their sources route
    /// every fixed pattern through `MachineFormat`. (The audit script enforces the same rule.)
    func testMachineFilesHaveNoUnpinnedDateFormat() throws {
        let ios = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let files = ["OpenCircuit/Diagnostics/DiagnosticsReport.swift",
                     "OpenCircuit/Store/LocalStore.swift",
                     "OpenCircuit/Store/LocalStore+Helio.swift",
                     "OpenCircuit/Store/LocalStore+HelioNightScore.swift",
                     "OpenCircuit/Observability/ActivityLogView.swift",
                     "OpenCircuitKit/Sources/OpenCircuitKit/ExportEngine.swift",
                     "OpenCircuitKit/Sources/OpenCircuitKit/Diagnostics/EpochArchiveDiagnostics.swift"]
        for path in files {
            let text = try String(contentsOf: ios.appendingPathComponent(path), encoding: .utf8)
            XCTAssertFalse(text.contains(".dateFormat ="), "\(path) sets a dateFormat outside MachineFormat")
            XCTAssertTrue(text.contains("MachineFormat."), "\(path) no longer uses MachineFormat")
        }
    }

    // MARK: Production paths under a hostile process locale (N2)

    /// The guard really is hostile: an unpinned formatter writes a Buddhist year under it.
    func testTheHostileLocaleReachesUnpinnedFormatters() {
        let year = HostileLocale.run { () -> String in
            let f = DateFormatter(); f.timeZone = utc; f.dateFormat = "yyyy"; return f.string(from: date)
        }
        XCTAssertEqual(year, "2569")
    }

    /// The sleep export: POSIX day, dot decimals and no grouping, even for a value of 1000 or more.
    func testTheSleepCSVIsPOSIXUnderAHostileLocale() {
        let night = Calendar(identifier: .gregorian).startOfDay(for: date)
        let row = ExportEngine.SleepRow(night: night, asleepMin: 420, deepMin: 80, lightMin: 240, remMin: 100,
                                        awakeMin: 30, efficiency: 0.91254, skinTempC: 1234.5,
                                        sleepScore: 81, stressScore: 30, feelScore: 0,
                                        hrDeep: 50, hrLight: 55, hrRem: 58, hrAwake: 62, movementLevels: [1, 2])
        let line = HostileLocale.run { ExportEngine.sleepCSV([row]).components(separatedBy: "\n")[1] }
        XCTAssertTrue(line.hasPrefix(MachineFormat.dateFormatter("yyyy-MM-dd").string(from: night) + ","), line)
        XCTAssertTrue(line.contains(",0.9125,"), line)
        XCTAssertTrue(line.contains(",1234.50,"), line)
        XCTAssertFalse(line.contains("2569"), line)
    }

    /// The strap's diagnostics bundle header timestamp.
    @MainActor func testTheDiagnosticsTimestampIsPOSIXUnderAHostileLocale() {
        let report = HostileLocale.run {
            DiagnosticsReport.buildForStrap(firmware: "1.0", hardware: "A", focusDefaults: UserDefaults(suiteName: "oc.test.posix")!,
                                            timeZone: utc, now: date)
        }
        XCTAssertTrue(report.contains("Generated: 2026-03-05 12:34 (\(utc.identifier))"), String(report.prefix(200)))
    }

    /// The history-frame capture report's "Generated:" line.
    func testTheFrameCaptureReportIsPOSIXUnderAHostileLocale() {
        let capture = HistoryFrameCapture()
        let report = HostileLocale.run { capture.report(firmware: FirmwareInfo(), generatedAt: date) }
        XCTAssertTrue(report.contains("Generated: 2026-03-05T12:34:56Z"), String(report.prefix(300)))
    }
}
