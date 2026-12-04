import XCTest
@testable import OpenCircuit

/// review-237 S1 (#232): the Profile age row must not present the `@AppStorage` placeholder (35) as
/// an age the user entered — the VO₂ max estimate skips until a real age is stored, and tells the
/// user to set it in Profile. Decision 105i: the row now shows the age worked out from the birthday.
@MainActor
final class ProfileAgeRowTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "ProfileAgeRowTests"

    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    func testRowReadsNotSetBeforeAnyWriteAndTheRealAgeAfter() {
        // Never written: the 35 every number uses meanwhile is a placeholder.
        XCTAssertEqual(UserProfileSettingsView.ageRowValue(defaults: defaults), UserProfileSettingsView.notSet)
        XCTAssertEqual(UserProfileSettingsView.birthdayRowValue(defaults: defaults), UserProfileSettingsView.notSet)
        // Reading the rows must not write a key (display only).
        XCTAssertNil(defaults.object(forKey: ProfileAge.legacyAgeKey))
        XCTAssertNil(defaults.object(forKey: ProfileAge.birthDateKey))

        // A typed age from an earlier build still shows, 35 included.
        defaults.set(35, forKey: ProfileAge.legacyAgeKey)
        XCTAssertEqual(UserProfileSettingsView.ageRowValue(defaults: defaults), "35")
        defaults.set(41, forKey: ProfileAge.legacyAgeKey)
        XCTAssertEqual(UserProfileSettingsView.ageRowValue(defaults: defaults), "41")
    }

    func testTheRowShowsTheAgeFromTheBirthdayAndItGoesUpOnTheBirthday() {
        defaults.set(41, forKey: ProfileAge.legacyAgeKey)
        defaults.set("1990-06-15", forKey: ProfileAge.birthDateKey)
        let cal = ProfileAge.calendar
        let dayBefore = cal.date(from: DateComponents(year: 2026, month: 6, day: 14, hour: 12))!
        let birthday = cal.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 0, minute: 1))!
        XCTAssertEqual(UserProfileSettingsView.ageRowValue(defaults: defaults, now: dayBefore), "35",
                       "the birthday wins over the typed age")
        XCTAssertEqual(UserProfileSettingsView.ageRowValue(defaults: defaults, now: birthday), "36")
        XCTAssertNotEqual(UserProfileSettingsView.birthdayRowValue(defaults: defaults), UserProfileSettingsView.notSet)
    }
}
