// The strap's "no reading" steps byte (`ff`, ZEPP_PROTOCOL.md §6.5): parsed as nil `stepCount`,
// mapped to NO step sample, and summed as nothing — a charging break must not add 255-step
// minutes to the day (the tester-shaped fixture below). Every value here is synthetic.

import XCTest
@testable import ZeppKit

final class StepNoReadingTests: XCTestCase {

    private let start = date(1_790_632_800)

    private func parse(_ data: [UInt8]) throws -> ZeppParsedRecords {
        try ZeppRecordParser.parse(.activity, data: data, start: start)
    }

    /// One 8-byte activity minute (§6.5).
    private func minute(kind: UInt8 = 0x01, intensity: UInt8 = 0x08, steps: UInt8, hr: UInt8) -> [UInt8] {
        [kind, intensity, steps, hr, 0, 0, 0, 0]
    }

    func testSentinelStepsByteIsNoReading() throws {
        let parsed = try parse(minute(kind: ZeppActivityMinute.kindCharging, intensity: 0, steps: 0xFF, hr: 0xFF))
        guard case .activity(let m) = parsed.records else { return XCTFail() }
        XCTAssertEqual(m[0].steps, 0xFF)              // the raw byte is kept…
        XCTAssertNil(m[0].stepCount)                  // …but it is no reading,
        XCTAssertEqual(ZeppMetricMapping.samples(from: parsed), [])       // so nothing is emitted
        XCTAssertEqual(ZeppMetricMapping.stepMinutes(from: parsed), [])
    }

    func test254IsStillARealCount() throws {
        let parsed = try parse(minute(steps: 0xFE, hr: 0x00))
        guard case .activity(let m) = parsed.records else { return XCTFail() }
        XCTAssertEqual(m[0].stepCount, 254)
        let steps = ZeppMetricMapping.stepMinutes(from: parsed)
        XCTAssertEqual(steps.map(\.value), [254])
        XCTAssertEqual(steps.first?.start, start)
        XCTAssertEqual(steps.first?.end, start + 60)   // spans its own minute
    }

    func testZeroStepsIsARealStillMinuteWithNoSample() throws {
        let parsed = try parse(minute(steps: 0x00, hr: 62))
        guard case .activity(let m) = parsed.records else { return XCTFail() }
        XCTAssertEqual(m[0].stepCount, 0)   // 0 is a reading (unlike HR's `00`)…
        XCTAssertEqual(ZeppMetricMapping.stepMinutes(from: parsed), [])   // …just not a sample
    }

    func testHeartRateRuleIsUntouchedByTheStepsRule() throws {
        // Steps `ff` next to a real HR byte: the HR sample still lands. And a real step count next
        // to HR `ff`: the step sample still lands. The two sentinels are judged independently.
        let parsed = try parse(minute(steps: 0xFF, hr: 70) + minute(steps: 30, hr: 0xFF))
        let samples = ZeppMetricMapping.samples(from: parsed)
        XCTAssertEqual(samples.filter { $0.kind == .heartRate }.map(\.value), [70])
        XCTAssertEqual(samples.filter { $0.kind == .steps }.map(\.value), [30])
    }

    /// The tester's day shape: a walk, then ten consecutive `ff` minutes on the charger with no HR
    /// in the same minutes, then quiet worn minutes. The old mapping added 10 × 255 = 2,550 steps
    /// for the charging break; the day's total must be the walk alone.
    func testChargingBreakAddsNothingToTheDailyTotal() throws {
        var data = [UInt8]()
        var walkTotal = 0
        for i in 0..<30 {                                        // a real walk, 40–69 steps/min
            let steps = UInt8(40 + i)
            walkTotal += Int(steps)
            data += minute(steps: steps, hr: 110)
        }
        for _ in 0..<10 {                                        // on the charger: no steps, no HR
            data += minute(kind: ZeppActivityMinute.kindCharging, intensity: 0, steps: 0xFF, hr: 0xFF)
        }
        for _ in 0..<20 {                                        // worn and still
            data += minute(steps: 0, hr: 62)
        }
        let parsed = try parse(data)
        let stepMinutes = ZeppMetricMapping.stepMinutes(from: parsed)
        XCTAssertEqual(stepMinutes.count, 30)                    // only the walk minutes
        XCTAssertEqual(stepMinutes.reduce(0) { $0 + Int($1.value) }, walkTotal)
        XCTAssertFalse(stepMinutes.contains { $0.value == 255 }, "a sentinel minute became 255 steps")
        // The round's one-line summary (logs, HelioVerify) must name the real total too.
        XCTAssertTrue(ZeppRoundSummary.details(parsed.records).contains("\(walkTotal) steps"))
        XCTAssertFalse(ZeppRoundSummary.details(parsed.records).contains("\(walkTotal + 2_550) steps"))
        // The sentinel minutes still advance the round's clock like any other minute.
        XCTAssertEqual(parsed.lastRecordTime, start + 59 * 60)
    }
}
