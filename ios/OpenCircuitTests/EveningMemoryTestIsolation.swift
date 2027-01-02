import Foundation
import XCTest
@testable import OpenCircuit

/// Decision 136l: every strap sync remembers its evening parts in `UserDefaults.standard`
/// (`HelioEveningMemory`), 136w keeps each judged night's answer there (`HelioEveningVerdicts`), and 136ad each
/// stored night's recorded zone (`HelioNightZones`). One app
/// has one store, so in the app that is right; in this bundle every test has its own store, and a part or an
/// answer one test kept must not reach another test's night. So both are cleared before every test case. Registered once by the bundle's principal class
/// (`TestHostDefaults`).
final class EveningMemoryTestIsolation: NSObject, XCTestObservation {
    func testCaseWillStart(_ testCase: XCTestCase) {
        HelioEveningMemory.clear()
        HelioEveningVerdicts.clear()
        HelioNightZones.clear()
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        HelioEveningMemory.clear()
        HelioEveningVerdicts.clear()
        HelioNightZones.clear()
    }
}
