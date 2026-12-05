import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// Decision 105j: asking for the birthday and sex on Today, in onboarding and from the Body age tile.
/// SYNTHETIC dates; every test uses its own suite.
@MainActor
final class ProfilePromptTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suite = "ProfilePromptTests"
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

    private var isEnglish: Bool { (Bundle.main.preferredLocalizations.first ?? "en").hasPrefix("en") }

    // MARK: Today card

    func testTheCardShowsUntilBothAreSet() {
        XCTAssertTrue(ProfilePrompt.showsTodayCard(defaults), "a fresh install")
        defaults.set(BiologicalSex.female.rawValue, forKey: ProfileDefaultsStatus.sexKey)
        XCTAssertTrue(ProfilePrompt.showsTodayCard(defaults), "the birthday is still missing")
        ProfileAge.setBirthDate(cal.date(from: DateComponents(year: 1990, month: 6, day: 15))!, defaults)
        XCTAssertFalse(ProfilePrompt.showsTodayCard(defaults))
        XCTAssertTrue(ProfilePrompt.isComplete(defaults))
    }

    func testATypedAgeFromAnEarlierVersionStillAsksForTheBirthday() {
        defaults.set(41, forKey: ProfileAge.legacyAgeKey)
        defaults.set(BiologicalSex.male.rawValue, forKey: ProfileDefaultsStatus.sexKey)
        XCTAssertTrue(ProfilePrompt.showsTodayCard(defaults), "a typed age never goes up on its own")
        XCTAssertFalse(ProfilePrompt.hasBirthday(defaults))
    }

    func testNotNowHidesTheCardForGood() {
        ProfilePrompt.dismiss(defaults)
        XCTAssertFalse(ProfilePrompt.showsTodayCard(defaults))
        XCTAssertFalse(ProfilePrompt.isComplete(defaults), "dismissing sets nothing")
        XCTAssertNil(defaults.object(forKey: ProfileAge.birthDateKey))
        XCTAssertNil(defaults.object(forKey: ProfileDefaultsStatus.sexKey))
    }

    func testTheSexCountsAsSetExactlyWhenProfileSaysSo() {
        XCTAssertEqual(ProfilePrompt.hasSex(defaults), !ProfileDefaultsStatus.current(defaults: defaults).sex)
        defaults.set(BiologicalSex.male.rawValue, forKey: ProfileDefaultsStatus.sexKey)
        XCTAssertEqual(ProfilePrompt.hasSex(defaults), !ProfileDefaultsStatus.current(defaults: defaults).sex)
        XCTAssertEqual(ProfilePrompt.storedSex(defaults), .male)
    }

    // MARK: Draft (sheet and onboarding)

    func testAnUntouchedDraftStoresNothing() {
        let draft = ProfilePromptDraft.current(defaults)
        XCTAssertFalse(draft.birthdayChosen)
        XCTAssertNil(draft.sex)
        XCTAssertFalse(draft.hasAnything, "Save stays disabled")
        draft.save(defaults)
        XCTAssertNil(defaults.object(forKey: ProfileAge.birthDateKey), "the wheel's start is not a birthday")
        XCTAssertNil(defaults.object(forKey: ProfileDefaultsStatus.sexKey), "male is not picked by default")
    }

    func testOnlyWhatWasPickedIsStored() {
        var draft = ProfilePromptDraft.current(defaults)
        draft.sex = .female
        draft.save(defaults)
        XCTAssertEqual(defaults.string(forKey: ProfileDefaultsStatus.sexKey), "female")
        XCTAssertNil(defaults.object(forKey: ProfileAge.birthDateKey))

        draft.birthDate = cal.date(from: DateComponents(year: 1984, month: 11, day: 3))!
        draft.birthdayChosen = true
        draft.save(defaults)
        XCTAssertEqual(defaults.string(forKey: ProfileAge.birthDateKey), "1984-11-03")
    }

    func testTheDraftOpensOnWhatIsStored() {
        defaults.set("1990-06-15", forKey: ProfileAge.birthDateKey)
        defaults.set(BiologicalSex.female.rawValue, forKey: ProfileDefaultsStatus.sexKey)
        let draft = ProfilePromptDraft.current(defaults)
        XCTAssertTrue(draft.birthdayChosen)
        XCTAssertEqual(draft.sex, .female)
        XCTAssertEqual(cal.dateComponents([.year, .month, .day], from: draft.birthDate),
                       DateComponents(year: 1990, month: 6, day: 15))
    }

    // MARK: Onboarding

    func testAboutYouComesRightBeforeTheLastStep() {
        XCTAssertEqual(OnboardingViewModel.Step.allCases.suffix(2), [.aboutYou, .legal])
        XCTAssertEqual(OnboardingFlow.Page.allCases.suffix(2), [.aboutYou, .finish])
        XCTAssertEqual(OnboardingViewModel.Step(.aboutYou), .aboutYou)
        let flow = OnboardingFlow(installed: .unread)
        XCTAssertEqual(flow.secondary(on: .aboutYou, pick: .ringConn), .skip, "skippable like every step")
    }

    func testContinueOnAboutYouStoresThePicks() {
        let model = OnboardingViewModel(initialStep: .aboutYou)
        model.aboutYou = ProfilePromptDraft.current(defaults)
        model.aboutYou.sex = .male
        model.saveAboutYou(defaults)
        XCTAssertEqual(defaults.string(forKey: ProfileDefaultsStatus.sexKey), "male")
        XCTAssertNil(defaults.object(forKey: ProfileAge.birthDateKey), "the wheel was not turned")
    }

    func testContinueAdvancesFromAboutYouToTheLastStep() {
        let model = OnboardingViewModel(initialStep: .aboutYou)
        XCTAssertTrue(model.canAdvance, "nothing on About you is required")
        model.advance()
        XCTAssertEqual(model.step, .legal)
    }

    // MARK: Copy

    func testTheCardTitleNamesWhatIsMissing() throws {
        try XCTSkipUnless(isEnglish)
        XCTAssertEqual(ProfilePromptCopy.cardTitle(missingBirthday: true, missingSex: true), "Add your birthday and sex")
        XCTAssertEqual(ProfilePromptCopy.cardTitle(missingBirthday: true, missingSex: false), "Add your birthday")
        XCTAssertEqual(ProfilePromptCopy.cardTitle(missingBirthday: false, missingSex: true), "Add your sex")
        XCTAssertTrue(ProfilePromptCopy.legacyAge(41).contains("41"))
    }
}
