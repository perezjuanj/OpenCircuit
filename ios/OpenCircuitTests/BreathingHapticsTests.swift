import XCTest
@testable import OpenCircuit

final class BreathingHapticsTests: XCTestCase {
    private func gaps(_ taps: [BreathingTap]) -> [Double] { zip(taps.dropFirst(), taps).map { $0.at - $1.at } }

    /// Every tap of a session, walked the way the player walks them.
    private func session(_ pattern: BreathingPattern, length: TimeInterval) -> [BreathingTap] {
        var out: [BreathingTap] = [], last = -0.1
        while true {
            let tap = pattern.nextTap(after: last)
            guard tap.at < length else { return out }
            out.append(tap)
            last = tap.at
        }
    }

    func testBreathingInSpeedsUpAndGrows() {
        for pattern in BreathingPattern.all {
            for phase in pattern.phases where phase.kind == .inhale {
                let taps = phase.taps, g = gaps(taps)
                XCTAssertGreaterThan(taps.count, 10, pattern.id)
                XCTAssertTrue(zip(g.dropFirst(), g).allSatisfy { $0 < $1 }, pattern.id)
                XCTAssertTrue(zip(taps.dropFirst(), taps).allSatisfy { $0.intensity > $1.intensity }, pattern.id)
            }
        }
    }

    func testBreathingOutSlowsDownAndFades() {
        for pattern in BreathingPattern.all {
            for phase in pattern.phases where phase.kind == .exhale {
                let taps = phase.taps, g = gaps(taps)
                XCTAssertGreaterThan(taps.count, 4, pattern.id)
                XCTAssertTrue(zip(g.dropFirst(), g).allSatisfy { $0 > $1 }, pattern.id)
                XCTAssertTrue(zip(taps.dropFirst(), taps).allSatisfy { $0.intensity < $1.intensity }, pattern.id)
            }
        }
    }

    func testBreathingOutIsAlwaysSlowerThanBreathingIn() {
        for pattern in BreathingPattern.all {
            let slowestIn = pattern.phases.filter { $0.kind == .inhale }.flatMap { gaps($0.taps) }.max()!
            let fastestOut = pattern.phases.filter { $0.kind == .exhale }.flatMap { gaps($0.taps) }.min()!
            XCTAssertGreaterThan(fastestOut, slowestIn, pattern.id)
        }
    }

    func testAHoldIsOneFirmTap() {
        for kind in [BreathingPhaseKind.holdFull, .holdEmpty] {
            XCTAssertEqual(BreathingPhase(kind: kind, duration: 7).taps, [BreathingTap(at: 0, intensity: 1, kind: kind)])
        }
    }

    /// The taps follow the same clock as the circle: each is in the phase it belongs to, every phase
    /// opens with one, and no two are closer than the quickest breath-in gap.
    func testASessionsTapsMatchTheCircle() {
        for pattern in BreathingPattern.all {
            for length in BreathingLength.allCases {
                let taps = session(pattern, length: length.seconds)
                XCTAssertEqual(taps.first?.at, 0)
                var opened = Set<Int>()
                for tap in taps {
                    let pos = pattern.position(at: tap.at + 1e-6)
                    XCTAssertEqual(pos.kind, tap.kind, "\(pattern.id) at \(tap.at)")
                    if pos.progress < 1e-3 { opened.insert(pos.cycle * 8 + pos.phaseIndex) }
                    XCTAssertTrue((0...1).contains(tap.intensity))
                }
                let end = pattern.position(at: length.seconds - 1e-3)
                XCTAssertEqual(opened.count, end.cycle * pattern.phases.count + end.phaseIndex + 1, pattern.id)
                XCTAssertGreaterThanOrEqual(gaps(taps).min()!, BreathingPhase.inhaleGaps.last - 1e-6, pattern.id)
            }
        }
    }

    func testTheNextTapIsAlwaysLater() {
        for pattern in BreathingPattern.all {
            for step in 0..<3000 {
                let t = Double(step) * 0.1
                XCTAssertGreaterThan(pattern.nextTap(after: t).at, t)
            }
        }
    }
}
