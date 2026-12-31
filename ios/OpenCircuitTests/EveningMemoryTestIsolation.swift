import Foundation
import XCTest
@testable import OpenCircuit

/// Decision 136l: every strap sync remembers its evening parts in `UserDefaults.standard`
/// (`HelioEveningMemory`). One app has one store, so in the app that is right; in this bundle every test
/// has its own store, and a part one test's sync remembered must not join another test's night. So the
/// memory is cleared before every test case. Registered once by the bundle's principal class
/// (`TestHostDefaults`).
final class EveningMemoryTestIsolation: NSObject, XCTestObservation {
    func testCaseWillStart(_ testCase: XCTestCase) {
        HelioEveningMemory.clear()
    }

    func testCaseDidFinish(_ testCase: XCTestCase) {
        HelioEveningMemory.clear()
    }
}
