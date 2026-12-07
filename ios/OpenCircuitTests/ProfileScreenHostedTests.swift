import SwiftUI
import UIKit
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// The real Profile screen, hosted. Seeding the ft/in fields from the default
/// height lands in `commitHeight()`; an unchanged value must not write `userProfile.heightCm`, or
/// the "default height" flag would clear without the user entering anything.
@MainActor
final class ProfileScreenHostedTests: XCTestCase {
    private let keys = ["userProfile.heightCm", WeightResolver.Keys.manualKg, WeightResolver.Keys.manualSetAt,
                        "units.body"]
    private var saved: [String: Any] = [:]

    override func setUp() {
        super.setUp()
        let d = UserDefaults.standard
        for k in keys { if let v = d.object(forKey: k) { saved[k] = v } }
        keys.forEach { d.removeObject(forKey: $0) }
        d.set("imperial", forKey: "units.body")
    }

    override func tearDown() {
        let d = UserDefaults.standard
        keys.forEach { d.removeObject(forKey: $0) }
        for (k, v) in saved { d.set(v, forKey: k) }
        saved = [:]
        super.tearDown()
    }

    private func pump(_ seconds: TimeInterval = 0.6) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    private final class ProfileNavigation: ObservableObject {
        @Published var path = [0]
    }

    private struct ProfileHost: View {
        @ObservedObject var navigation: ProfileNavigation

        var body: some View {
            NavigationStack(path: $navigation.path) {
                Text("Settings")
                    .navigationDestination(for: Int.self) { _ in UserProfileSettingsView() }
            }
        }
    }

    private func host(locale: Locale = .current, navigation: ProfileNavigation? = nil)
        -> (UIWindow, UIHostingController<AnyView>) {
        let root = navigation.map { AnyView(ProfileHost(navigation: $0)) }
            ?? AnyView(NavigationStack { UserProfileSettingsView() })
        let vc = UIHostingController(rootView: AnyView(root.environment(\.locale, locale)))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 1200))
        window.rootViewController = vc
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { window.windowScene = scene }
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()
        pump(1.5)
        vc.view.layoutIfNeeded()
        return (window, vc)
    }

    private func textFields(in view: UIView) -> [UITextField] {
        (view as? UITextField).map { [$0] } ?? view.subviews.flatMap { textFields(in: $0) }
    }

    func testSeedingFeetAndInchesFromTheDefaultHeightWritesNothing() {
        let (window, vc) = host()
        pump(1.0)
        let fields = textFields(in: vc.view).compactMap(\.placeholder)
        XCTAssertTrue(fields.contains("ft") && fields.contains("in"),
                      "the imperial height fields did not render (placeholders: \(fields))")
        XCTAssertNil(UserDefaults.standard.object(forKey: "userProfile.heightCm"),
                     "seeding the ft/in fields wrote the height")
        XCTAssertTrue(ProfileDefaultsStatus.current().height, "the height stopped reading as a default")
        withExtendedLifetime(window) {}
    }

    /// Control: a real edit through the same screen does write, so the assertion above can fail.
    func testATypedHeightChangeThroughTheScreenWrites() throws {
        let (window, vc) = host()
        let inches = try XCTUnwrap(textFields(in: vc.view).first { $0.placeholder == "in" },
                                   "no inches field")
        // 170 cm seeds as 5 ft 7 in; type 10 in.
        inches.becomeFirstResponder()
        inches.text = "10"
        inches.sendActions(for: .editingChanged)
        inches.sendActions(for: .editingDidEnd)
        inches.resignFirstResponder()
        pump(1.0)
        let written = UserDefaults.standard.object(forKey: "userProfile.heightCm") as? Double
        XCTAssertEqual(try XCTUnwrap(written, "a typed height did not reach userProfile.heightCm"),
                       (5 * 12 + 10) * 2.54, accuracy: 0.01)
        XCTAssertFalse(ProfileDefaultsStatus.current().height)
        withExtendedLifetime(window) {}
    }

    func testMetricWeightKeepsTypedDigitsAndCaretUntilFocusLeaves() throws {
        let defaults = UserDefaults.standard
        defaults.set("metric", forKey: "units.body")
        let (window, vc) = host(locale: Locale(identifier: "en_US"))
        defer { withExtendedLifetime(window) {} }
        let field = try XCTUnwrap(textFields(in: vc.view).first { $0.placeholder == "kg" })
        XCTAssertEqual(field.keyboardType, .decimalPad)
        XCTAssertTrue(field.becomeFirstResponder())
        pump(0.2)

        replaceAll(in: field, with: "6")
        field.insertText("2")
        pump(0.2)
        XCTAssertEqual(field.text, "62")

        field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.beginningOfDocument)
        field.insertText("1")
        pump(0.2)
        XCTAssertEqual(field.text, "162")
        let selection = try XCTUnwrap(field.selectedTextRange)
        XCTAssertEqual(field.offset(from: field.beginningOfDocument, to: selection.start), 1)
        XCTAssertNil(defaults.object(forKey: WeightResolver.Keys.manualKg))
        XCTAssertNil(defaults.object(forKey: WeightResolver.Keys.manualSetAt))

        field.resignFirstResponder()
        pump(0.3)
        XCTAssertEqual(defaults.double(forKey: WeightResolver.Keys.manualKg), 162)
        XCTAssertGreaterThan(defaults.double(forKey: WeightResolver.Keys.manualSetAt), 0)
        XCTAssertEqual(field.text, "162.0")
    }

    func testMetricWeightCommitsCommaDecimalWhenLeavingProfile() throws {
        let defaults = UserDefaults.standard
        defaults.set("metric", forKey: "units.body")
        let navigation = ProfileNavigation()
        let (window, vc) = host(locale: Locale(identifier: "de_DE"), navigation: navigation)
        defer { withExtendedLifetime(window) {} }
        let field = try XCTUnwrap(textFields(in: vc.view).first { $0.placeholder == "kg" })
        XCTAssertTrue(field.becomeFirstResponder())
        pump(0.2)
        replaceAll(in: field, with: "6")
        for character in "2,5" { field.insertText(String(character)) }
        pump(0.2)
        XCTAssertEqual(field.text, "62,5")
        XCTAssertNil(defaults.object(forKey: WeightResolver.Keys.manualKg))

        navigation.path.removeAll()
        let profileGone = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in field.window == nil }, object: nil
        )
        wait(for: [profileGone], timeout: 5)
        XCTAssertEqual(defaults.double(forKey: WeightResolver.Keys.manualKg), 62.5)
        XCTAssertGreaterThan(defaults.double(forKey: WeightResolver.Keys.manualSetAt), 0)
    }

    func testInvalidMetricWeightDraftLeavesSavedWeightAndTimestamp() throws {
        let defaults = UserDefaults.standard
        defaults.set("metric", forKey: "units.body")
        defaults.set(64.25, forKey: WeightResolver.Keys.manualKg)
        defaults.set(123.0, forKey: WeightResolver.Keys.manualSetAt)
        let (window, vc) = host(locale: Locale(identifier: "en_US"))
        defer { withExtendedLifetime(window) {} }
        let field = try XCTUnwrap(textFields(in: vc.view).first { $0.placeholder == "kg" })
        let initialText = field.text
        XCTAssertTrue(field.becomeFirstResponder())
        pump(0.2)

        replaceAll(in: field, with: "62.5.5")
        field.resignFirstResponder()
        pump(0.3)
        XCTAssertEqual(defaults.double(forKey: WeightResolver.Keys.manualKg), 64.25)
        XCTAssertEqual(defaults.double(forKey: WeightResolver.Keys.manualSetAt), 123)
        XCTAssertEqual(field.text, initialText)
    }

    /// Switching kg to lb mid-edit ends the kg edit. Its draft must not survive the switch, come back
    /// on the next switch to kg, and be saved over the lb weight entered in between when Profile closes.
    func testSwitchingToPoundsMidEditNeverLetsAStaleKgDraftOverwriteALaterPoundEntry() throws {
        let defaults = UserDefaults.standard
        defaults.set("metric", forKey: "units.body")
        defaults.set(80.5, forKey: WeightResolver.Keys.manualKg)
        let navigation = ProfileNavigation()
        let (window, vc) = host(locale: Locale(identifier: "en_US"), navigation: navigation)
        defer { withExtendedLifetime(window) {} }
        let kg = try XCTUnwrap(textFields(in: vc.view).first { $0.placeholder == "kg" })
        XCTAssertTrue(kg.becomeFirstResponder())
        pump(0.2)
        replaceAll(in: kg, with: "70")

        defaults.set("imperial", forKey: "units.body")
        pump(1.0)
        XCTAssertEqual(defaults.double(forKey: WeightResolver.Keys.manualKg), 70,
                       "the kg draft typed before the switch was not saved by it")
        let lb = try XCTUnwrap(textFields(in: vc.view).first { $0.placeholder == "lb" })
        XCTAssertEqual(lb.text, "154", "the lb field was not seeded from the saved kg draft")
        XCTAssertTrue(lb.becomeFirstResponder())
        pump(0.2)
        replaceAll(in: lb, with: "200")
        lb.resignFirstResponder()
        pump(0.4)
        let fromPounds = 200 / 2.2046226218
        XCTAssertEqual(defaults.double(forKey: WeightResolver.Keys.manualKg), fromPounds, accuracy: 0.001)

        defaults.set("metric", forKey: "units.body")
        pump(1.0)
        let kgAgain = try XCTUnwrap(textFields(in: vc.view).first { $0.placeholder == "kg" })
        XCTAssertEqual(kgAgain.text, "90.7", "the kg field brought back the stale draft")

        navigation.path.removeAll()
        let profileGone = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in kgAgain.window == nil }, object: nil
        )
        wait(for: [profileGone], timeout: 5)
        XCTAssertEqual(defaults.double(forKey: WeightResolver.Keys.manualKg), fromPounds, accuracy: 0.001,
                       "closing Profile replaced the lb entry")
    }

    func testMetricWeightParserRequiresTheWholeLocalizedNumber() {
        let en = Locale(identifier: "en_US")
        let de = Locale(identifier: "de_DE")
        XCTAssertEqual(UserProfileSettingsView.parseMetricWeight("1,234.5", locale: en), 1234.5)
        XCTAssertEqual(UserProfileSettingsView.parseMetricWeight("1.234,5", locale: de), 1234.5)
        XCTAssertNil(UserProfileSettingsView.parseMetricWeight("62,5", locale: en))
        XCTAssertNil(UserProfileSettingsView.parseMetricWeight("62 kg", locale: en))
        XCTAssertNil(UserProfileSettingsView.parseMetricWeight("", locale: de))
        // Parses, but is not a body weight, so a finished draft never saves it.
        for implausible in ["0", "-5", "0.5", "701", "1,234.5", "1e20"] {
            XCTAssertNil(UserProfileSettingsView.committableMetricWeight(implausible, locale: en), implausible)
        }
        XCTAssertEqual(UserProfileSettingsView.committableMetricWeight("1", locale: en), 1)
        XCTAssertEqual(UserProfileSettingsView.committableMetricWeight("700", locale: en), 700)
        XCTAssertEqual(UserProfileSettingsView.committableMetricWeight("62,5", locale: de), 62.5)
        XCTAssertNil(UserProfileSettingsView.committableMetricWeight("62,5", locale: en))
    }

    private func replaceAll(in field: UITextField, with text: String) {
        field.selectedTextRange = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument)
        field.insertText(text)
        pump(0.2)
    }

    // MARK: Strain sheet wiring

    private func strainLabels(ageIsDefault: Bool) -> [String] {
        AccessibilityTestSupport.enableAutomation()
        let vc = UIHostingController(rootView: AnyView(
            NavigationStack { StrainInfoSheet(reading: nil, ageIsDefault: ageIsDefault) }))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 1200))
        window.rootViewController = vc
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { window.windowScene = scene }
        window.makeKeyAndVisible()
        vc.view.layoutIfNeeded()
        pump(1.5)
        vc.view.layoutIfNeeded()
        let labels = AccessibilityTestSupport.labels(in: vc.view)
        withExtendedLifetime(window) {}
        return labels
    }

    /// The sheet shows the default-age note when the age is unset and hides it when set: the view
    /// wiring, not just the string constant.
    func testStrainSheetShowsTheDefaultAgeNoteOnlyWhenAgeIsUnset() {
        let unset = strainLabels(ageIsDefault: true)
        XCTAssertTrue(unset.contains { $0.contains("default age of 35") }, "note missing: \(unset)")
        let set = strainLabels(ageIsDefault: false)
        XCTAssertFalse(set.contains { $0.contains("default age of 35") }, "note shown with age set")
        XCTAssertFalse(set.isEmpty, "the sheet rendered nothing, so the absence proves nothing")
    }
}
