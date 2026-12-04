import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Decision 105i: the profile age comes from the birthday, so it goes up on the birthday by itself,
/// and every age reader goes through `ProfileAge`. SYNTHETIC dates.
@MainActor
final class ProfileAgeTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "ProfileAgeTests"
    private let cal = ProfileAge.calendar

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

    private func at(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        cal.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }

    // MARK: Pure

    func testParseAcceptsOnlyRealCalendarDates() {
        XCTAssertEqual(ProfileAge.parse("1990-04-17"), DateComponents(year: 1990, month: 4, day: 17))
        XCTAssertEqual(ProfileAge.parse("2000-02-29"), DateComponents(year: 2000, month: 2, day: 29))
        for bad in ["", "35", "1990-4-17", "1990-02-30", "1991-02-29", "1990-13-01", "abcd-ef-gh", "1990-04-17T00:00"] {
            XCTAssertNil(ProfileAge.parse(bad), bad)
        }
        XCTAssertEqual(ProfileAge.format(DateComponents(year: 987, month: 1, day: 2)), "0987-01-02")
    }

    func testTheAgeGoesUpOnTheBirthdayNotBefore() {
        let birth = DateComponents(year: 1990, month: 6, day: 15)
        XCTAssertEqual(ProfileAge.age(birth: birth, at: at(2026, 6, 14, 23)), 35)
        XCTAssertEqual(ProfileAge.age(birth: birth, at: at(2026, 6, 15, 0)), 36)
        XCTAssertEqual(ProfileAge.age(birth: birth, at: at(2027, 6, 14)), 36)
        XCTAssertEqual(ProfileAge.age(birth: birth, at: at(2027, 6, 15)), 37)
    }

    func testALeapDayBirthdayTurnsOverOnTheFirstOfMarchInOtherYears() {
        let birth = DateComponents(year: 2000, month: 2, day: 29)
        XCTAssertEqual(ProfileAge.age(birth: birth, at: at(2027, 2, 28)), 26)
        XCTAssertEqual(ProfileAge.age(birth: birth, at: at(2027, 3, 1)), 27)
        XCTAssertEqual(ProfileAge.age(birth: birth, at: at(2028, 2, 29)), 28)
    }

    func testTheStoredBirthdayIsTheLocalDateWhateverTheTimeZone() {
        var tokyo = Calendar(identifier: .gregorian); tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        var la = Calendar(identifier: .gregorian); la.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        let lateEvening = la.date(from: DateComponents(year: 1990, month: 6, day: 15, hour: 23))!
        XCTAssertEqual(ProfileAge.format(date: lateEvening, calendar: la), "1990-06-15")
        // The stored string is a date, so reading it in another zone gives the same birthday.
        let birth = ProfileAge.parse("1990-06-15")!
        XCTAssertEqual(ProfileAge.age(birth: birth, at: tokyo.date(from: DateComponents(year: 2026, month: 6, day: 15, hour: 1))!,
                                      calendar: tokyo), 36)
        XCTAssertEqual(ProfileAge.age(birth: birth, at: la.date(from: DateComponents(year: 2026, month: 6, day: 14, hour: 23))!,
                                      calendar: la), 35)
    }

    // MARK: Resolving

    func testNothingSetIsNilAndTheEverydayAgeIsThePlaceholder() {
        XCTAssertNil(ProfileAge.resolved(defaults))
        XCTAssertEqual(ProfileAge.current(defaults), ProfileAge.placeholder)
        XCTAssertFalse(ProfileAge.isSet(defaults))
        XCTAssertFalse(ProfileAge.needsBirthday(defaults))
        XCTAssertNil(defaults.object(forKey: ProfileAge.birthDateKey), "reading writes nothing")
        XCTAssertNil(defaults.object(forKey: ProfileAge.legacyAgeKey), "reading writes nothing")
    }

    func testATypedAgeFromAnEarlierBuildKeepsWorkingUntilABirthdayIsAdded() {
        defaults.set(41, forKey: ProfileAge.legacyAgeKey)
        XCTAssertEqual(ProfileAge.resolved(defaults), 41)
        XCTAssertEqual(ProfileAge.current(defaults), 41)
        XCTAssertTrue(ProfileAge.isSet(defaults))
        XCTAssertTrue(ProfileAge.needsBirthday(defaults), "Profile asks for the birthday")
        defaults.set("1990-06-15", forKey: ProfileAge.birthDateKey)
        XCTAssertEqual(ProfileAge.current(defaults, now: at(2026, 12, 4)), 36, "the birthday wins")
        XCTAssertFalse(ProfileAge.needsBirthday(defaults))
    }

    func testADamagedBirthdayFallsBackAndIsNotSet() {
        defaults.set("garbage", forKey: ProfileAge.birthDateKey)
        XCTAssertNil(ProfileAge.resolved(defaults))
        XCTAssertFalse(ProfileAge.isSet(defaults))
        defaults.set(52, forKey: ProfileAge.legacyAgeKey)
        XCTAssertEqual(ProfileAge.resolved(defaults), 52)
    }

    func testSavingTheBirthdayStoresTheLocalDate() {
        let picked = cal.date(from: DateComponents(year: 1984, month: 11, day: 3, hour: 0, minute: 0))!
        ProfileAge.setBirthDate(picked, defaults)
        XCTAssertEqual(defaults.string(forKey: ProfileAge.birthDateKey), "1984-11-03")
        XCTAssertEqual(ProfileAge.birthDate(defaults).map { cal.dateComponents([.year, .month, .day], from: $0) },
                       DateComponents(year: 1984, month: 11, day: 3))
    }

    func testThePickerOpensNearTheTypedAgeAndStaysInRange() {
        let now = at(2026, 12, 4)
        let range = ProfileAge.pickerRange(now: now)
        XCTAssertEqual(cal.component(.year, from: range.upperBound), 2013)
        XCTAssertEqual(cal.component(.year, from: range.lowerBound), 1906)
        XCTAssertEqual(cal.component(.year, from: ProfileAge.pickerStart(defaults, now: now)), 1991, "35 years ago")
        defaults.set(52, forKey: ProfileAge.legacyAgeKey)
        XCTAssertEqual(cal.component(.year, from: ProfileAge.pickerStart(defaults, now: now)), 1974)
        defaults.set(200, forKey: ProfileAge.legacyAgeKey)
        XCTAssertEqual(ProfileAge.pickerStart(defaults, now: now), range.lowerBound)
        defaults.set("1990-06-15", forKey: ProfileAge.birthDateKey)
        XCTAssertEqual(cal.dateComponents([.year, .month, .day], from: ProfileAge.pickerStart(defaults, now: now)),
                       DateComponents(year: 1990, month: 6, day: 15))
    }

    // MARK: Every reader

    func testEveryAgeReaderUsesTheBirthday() {
        defaults.set(30, forKey: ProfileAge.legacyAgeKey)
        let born = cal.date(byAdding: .year, value: -50, to: cal.startOfDay(for: Date()))!
        ProfileAge.setBirthDate(born, defaults)
        XCTAssertEqual(HealthKitWriter.storedUserProfile(defaults).age, 50, "calories, zones, Strain, workouts")
        XCTAssertEqual(VO2MaxInputs.userSetAge(defaults), 50)
        XCTAssertEqual(BodyAgeLoader.profileFromDefaults(defaults).age, 50)
        XCTAssertFalse(ProfileDefaultsStatus.current(defaults: defaults).age)
    }

    func testABirthdayAloneCountsAsASetAge() {
        ProfileAge.setBirthDate(at(1990, 6, 15), defaults)
        XCTAssertFalse(ProfileDefaultsStatus.current(defaults: defaults).age)
        XCTAssertNotNil(VO2MaxInputs.userSetAge(defaults))
        XCTAssertNotNil(BodyAgeLoader.profileFromDefaults(defaults).age)
    }

    /// Nothing outside `ProfileAge` reads the typed age, so a frozen age can't come back through a new
    /// reader. `@AppStorage(ProfileAge.legacyAgeKey)` lines are allowed: views keep them only to redraw.
    func testNoAppSourceReadsTheTypedAgeDirectly() throws {
        let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("OpenCircuit")
        let files = try XCTUnwrap(FileManager.default.enumerator(at: app, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" && $0.lastPathComponent != "ProfileAge.swift" }
        XCTAssertGreaterThan(files.count, 50)
        var hits: [String] = []
        for file in files {
            let lines = try String(contentsOf: file, encoding: .utf8).components(separatedBy: "\n")
            for (i, line) in lines.enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                if code.hasPrefix("//") { continue }
                if code.contains("\"userProfile.age\"") ||
                    (code.contains("ProfileAge.legacyAgeKey") && !code.hasPrefix("@AppStorage(ProfileAge.legacyAgeKey)")) {
                    hits.append("\(file.lastPathComponent):\(i + 1)")
                }
            }
        }
        XCTAssertEqual(hits, [], "read the age through ProfileAge")
    }
}
