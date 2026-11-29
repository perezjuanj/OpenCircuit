import XCTest
@testable import OpenCircuit
import OpenCircuitKit

/// #397 step 2 (N-a): the production exports under a FormatStyle-hostile setup.
///
/// `HostileLocale` swaps `+[NSLocale currentLocale]`, which Swift's `Locale.current` and FormatStyle's
/// default do not follow, so a column moved to `x.formatted(...)` would still read like POSIX on an
/// en_US test host for small values. These rows therefore put a value of 1000 or more in EVERY numeric
/// column (fractional where the column is a Double): any FormatStyle or NumberFormatter groups it
/// ("1,234.5679", or "1.234,5679" in German), which adds a field to the CSV line or breaks the POSIX
/// number shape. Each line must have exactly its header's field count, and each numeric field must be
/// a plain POSIX number.
final class MachineTextFormatStyleTests: XCTestCase {
    /// 2026-03-05 12:34:56 UTC.
    private let date = Date(timeIntervalSince1970: 1_772_714_096)
    private let posixNumber = try! NSRegularExpression(pattern: #"^-?[0-9]+(\.[0-9]+)?$"#)

    private func isPOSIXNumber(_ s: String) -> Bool {
        posixNumber.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    /// Splits a CSV body and checks every data line against its header: same field count, and the named
    /// numeric columns are plain POSIX numbers.
    private func assertPOSIX(_ csv: String, numeric: [String], file: StaticString = #filePath, line: UInt = #line) {
        let lines = csv.components(separatedBy: "\n")
        XCTAssertGreaterThan(lines.count, 1, "no data line", file: file, line: line)
        let header = lines[0].components(separatedBy: ",")
        for row in lines.dropFirst() {
            let fields = row.components(separatedBy: ",")
            XCTAssertEqual(fields.count, header.count, "a grouped number split a field: \(row)", file: file, line: line)
            guard fields.count == header.count else { continue }
            for name in numeric {
                guard let i = header.firstIndex(of: name) else {
                    XCTFail("no column \(name) in \(lines[0])", file: file, line: line); continue
                }
                XCTAssertTrue(isPOSIXNumber(fields[i]), "\(name) = \(fields[i]) is not a POSIX number", file: file, line: line)
            }
        }
    }

    func testTheSleepCSVKeepsEveryNumberPOSIXAtFourDigits() {
        let night = Calendar(identifier: .gregorian).startOfDay(for: date)
        let row = ExportEngine.SleepRow(night: night, asleepMin: 1420, deepMin: 1080, lightMin: 1240, remMin: 1100,
                                        awakeMin: 1030, efficiency: 1234.56789, skinTempC: 1234.5,
                                        sleepScore: 1081, stressScore: 1030, feelScore: 1001,
                                        hrDeep: 1050, hrLight: 1055, hrRem: 1058, hrAwake: 1062, movementLevels: [1, 2])
        let csv = HostileLocale.run { ExportEngine.sleepCSV([row]) }
        assertPOSIX(csv, numeric: ["asleepMin", "deepMin", "lightMin", "remMin", "awakeMin", "efficiency", "skinTempC",
                                   "sleepScore", "stressScore", "feelScore", "hrDeep", "hrLight", "hrRem", "hrAwake"])
        XCTAssertTrue(csv.contains(",1234.5679,"), csv)
        XCTAssertTrue(csv.contains(",1234.50,"), csv)
    }

    func testTheSamplesDailyStepsNapsAndTemperatureCSVsKeepEveryNumberPOSIX() {
        let end = date.addingTimeInterval(60)
        let samples = HostileLocale.run {
            ExportEngine.samplesCSV([.init(kind: "heartRate", start: date, end: end, value: 1234.5)])
        }
        assertPOSIX(samples, numeric: ["value"])
        let daily = HostileLocale.run { ExportEngine.dailyCSV([.init(day: date, steps: 12345)]) }
        assertPOSIX(daily, numeric: ["steps"])
        XCTAssertTrue(daily.hasSuffix(",12345"), daily)
        let steps = HostileLocale.run { ExportEngine.stepSamplesCSV([.init(start: date, end: end, delta: 1234)]) }
        assertPOSIX(steps, numeric: ["delta"])
        let naps = HostileLocale.run {
            ExportEngine.napsCSV([.init(start: date, end: end, asleepMin: 1234, isLongNap: true)])
        }
        assertPOSIX(naps, numeric: ["asleepMin"])
        let temperature = HostileLocale.run {
            ExportEngine.daytimeTemperatureCSV([.init(time: date, celsius: 1234.567)])
        }
        assertPOSIX(temperature, numeric: ["celsius"])
        XCTAssertTrue(temperature.hasSuffix(",1234.57"), temperature)
    }
}
