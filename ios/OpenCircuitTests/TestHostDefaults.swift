import Foundation
import XCTest
@testable import OpenCircuit

/// The test bundle's principal class (`NSPrincipalClass`, project.yml): XCTest creates it once, before
/// any test runs.
///
/// Decision 114j(3): every step ingest reconciles the day keys first, against the zone recorded in
/// `LocalStore.dayKeyDefaults()` and the body-age history in `LocalStore.dayKeyBodyAgeHistory()`.
/// Without this, every suite that ingests steps would write the host app's `UserDefaults.standard` and
/// its real `BodyAgeHistory.json`. Here they get a throwaway suite and a file in the temporary
/// directory, both emptied at bundle start. A test that needs its own installs and restores them.
@objc(OCTestHostDefaults)
final class TestHostDefaults: NSObject {
    static let suiteName = "OpenCircuitTests.dayKeys"
    static let historyURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("OpenCircuitTests.dayKeys", isDirectory: true)
        .appendingPathComponent(BodyAgeHistoryStore.fileName)

    override init() {
        super.init()
        UserDefaults().removePersistentDomain(forName: Self.suiteName)
        try? FileManager.default.removeItem(at: Self.historyURL)
        let defaults = UserDefaults(suiteName: Self.suiteName)!
        let history = BodyAgeHistoryStore(url: Self.historyURL)
        MainActor.assumeIsolated {
            LocalStore.dayKeyDefaults = { defaults }
            LocalStore.dayKeyBodyAgeHistory = { history }
        }
        // Decision 136l: no test sees another test's remembered evening parts.
        XCTestObservationCenter.shared.addTestObserver(EveningMemoryTestIsolation())
    }
}
