import SwiftUI
import UIKit
import ImageIO
import XCTest
import OpenCircuitKit
@testable import OpenCircuit

/// The share card (#464, decision 116): the same states as the Today card, the three pixel sizes, nothing
/// beyond the three dials, and the one permission Save Image needs. SYNTHETIC inputs only.
final class ShareCardTests: XCTestCase {

    private var cal: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()
    private lazy var today = cal.date(from: DateComponents(year: 2026, month: 3, day: 10))!
    private lazy var noon = today.addingTimeInterval(12 * 3600)

    private func night(score: Int, stress: Int, asleep: Int = 437) -> TodayScores.Night {
        let wake = today.addingTimeInterval(6.5 * 3600)
        return .init(nightKey: cal.startOfDay(for: wake), inBedStart: wake.addingTimeInterval(-Double(asleep + 30) * 60),
                     inBedEnd: wake, sleepScore: score, stressScore: stress, asleepMin: asleep)
    }

    private func strain(_ value: Double?, minutes: Int) -> DailyStrain.Reading {
        DailyStrain.Reading(strain: value, coveredSeconds: minutes * 60, latestSampleAt: minutes > 0 ? noon : nil,
                            maxHR: 185, restingHR: 54)
    }

    private func scores(_ n: TodayScores.Night?, _ s: DailyStrain.Reading?, loaded: Bool = true) -> TodayScores {
        TodayScores.build(night: n, strain: s, trendsLoaded: loaded, now: noon, calendar: cal)
    }

    /// Every state the Today card can be in once it has settled.
    private var states: [TodayScores] {
        [scores(night(score: 81, stress: 40), strain(12.4, minutes: 600)),
         scores(night(score: 52, stress: 0), strain(nil, minutes: 4)),
         scores(night(score: 0, stress: 0), strain(nil, minutes: 0)),
         scores(nil, strain(nil, minutes: 30)),
         scores(night(score: 95, stress: 10), strain(3.1, minutes: 300)),
         scores(night(score: 95, stress: 10), nil)]
    }

    private func make(_ s: TodayScores) -> ShareCardContent { ShareCardContent.make(s, date: noon, locale: Locale(identifier: "en_US")) }

    // MARK: Same state as the card

    func testDialsMatchTheTodayCardForEveryState() {
        for s in states {
            let c = make(s)
            XCTAssertEqual(c.sleep.value, s.sleepFill == nil ? nil : TodayScoresCopy.sleepValue(s.sleep))
            XCTAssertEqual(c.recovery.value, s.recoveryFill == nil ? nil : TodayScoresCopy.recoveryValue(s.recovery))
            XCTAssertEqual(c.strain.value, s.strainFill == nil ? nil : TodayScoresCopy.strainValue(s.strain))
            XCTAssertEqual(c.sleep.fill, s.sleepFill)
            XCTAssertEqual(c.recovery.fill, s.recoveryFill)
            XCTAssertEqual(c.strain.fill, s.strainFill)
            XCTAssertEqual(c.recovery.status, TodayScoresCopy.recoveryStatus(s.recovery).trimmingCharacters(in: .whitespaces))
            XCTAssertEqual(c.strain.status, TodayScoresCopy.strainStatus(s.strain).trimmingCharacters(in: .whitespaces))
            XCTAssertEqual(c.recovery.dashed, s.recovery.isLowConfidence)
            XCTAssertEqual(c.sleep.label, TodayScoresCopy.sleepLabel)
            XCTAssertEqual(c.recovery.label, TodayScoresCopy.recoveryLabel)
            XCTAssertEqual(c.strain.label, TodayScoresCopy.strainLabel)
        }
    }

    /// The widget is a second reader of the same card model: card, widget and image cannot disagree.
    func testImageAgreesWithTheWidgetSnapshot() throws {
        for s in states {
            let snap = try XCTUnwrap(ScoresWidgetSnapshotBuilder.snapshot(s, at: noon))
            let c = make(s)
            XCTAssertEqual(c.sleep.value, snap.sleep.value)
            XCTAssertEqual(c.recovery.value, snap.recovery.value)
            XCTAssertEqual(c.strain.value, snap.strain.value)
            XCTAssertEqual(c.sleep.fill, snap.sleep.fill)
            XCTAssertEqual(c.recovery.fill, snap.recovery.fill)
            XCTAssertEqual(c.strain.fill, snap.strain.fill)
            XCTAssertEqual(c.recovery.status, snap.recovery.status.trimmingCharacters(in: .whitespaces))
            XCTAssertEqual(c.strain.status, snap.strain.status.trimmingCharacters(in: .whitespaces))
        }
    }

    func testAMissingValueIsAnEmptyDialWithAReasonNeverZero() {
        let c = make(scores(nil, strain(nil, minutes: 0)))
        for dial in c.dials {
            XCTAssertNil(dial.value, "\(dial.label)")
            XCTAssertNil(dial.fill, "\(dial.label)")
            XCTAssertFalse(dial.status.isEmpty, "\(dial.label) has no reason")
            XCTAssertNotEqual(dial.value, "0")
        }
        // A scored night with an unscored one beside it keeps the same rule.
        let partial = make(scores(night(score: 0, stress: 0), strain(nil, minutes: 4)))
        XCTAssertNil(partial.sleep.value)
        XCTAssertEqual(partial.sleep.status, TodayScoresCopy.sleepStatus(.noScore))
        XCTAssertEqual(partial.strain.status, TodayScoresCopy.strainStatus(.needsMinutes(soFar: 4)))
    }

    func testPlaceholderStatesAreNotReady() {
        XCTAssertFalse(ShareCardContent.isReady(scores(night(score: 80, stress: 0), nil, loaded: false)))
        let pending = TodayScores.build(night: night(score: 80, stress: 0), strain: strain(5, minutes: 600),
                                        trendsLoaded: true, vitalsPending: true, now: noon, calendar: cal)
        XCTAssertFalse(ShareCardContent.isReady(pending))
        for s in states { XCTAssertTrue(ShareCardContent.isReady(s)) }
    }

    // MARK: Nothing beyond the three dials

    func testTheImageCarriesNothingBeyondTheThreeDials() {
        let s = scores(night(score: 81, stress: 40, asleep: 437), strain(12.4, minutes: 600))
        let c = make(s)
        XCTAssertEqual(c.dials.count, 3)
        // Every string drawn: the date, the app name, the footer and each dial's label, value and reason.
        let drawn = [c.dateText, ShareCardContent.appName, ShareCardContent.footer]
            + c.dials.flatMap { [$0.label, $0.value ?? "", $0.status] }
        let joined = drawn.joined(separator: "|")
        XCTAssertFalse(joined.contains("54"), "resting heart rate leaked: \(joined)")
        XCTAssertFalse(joined.contains("185"), "max heart rate leaked: \(joined)")
        XCTAssertFalse(joined.lowercased().contains("bpm"))
        XCTAssertEqual(c.sleep.status, "", "the time asleep is a time, not a dial")
        XCTAssertFalse(joined.contains("7h"), joined)
        XCTAssertEqual(ShareCardContent.appName, "OpenCircuit")
    }

    func testTheFooterIsTheDecisionsSentence() {
        XCTAssertEqual(ShareCardContent.footer, "Estimates, not medical advice")
    }

    // MARK: Pixel sizes

    func testLayoutPixelSizes() {
        XCTAssertEqual(ShareCardLayout.portrait.pixelSize, CGSize(width: 1080, height: 1350))
        XCTAssertEqual(ShareCardLayout.square.pixelSize, CGSize(width: 1080, height: 1080))
        XCTAssertEqual(ShareCardLayout.story.pixelSize, CGSize(width: 1080, height: 1920))
        XCTAssertEqual(ShareCardLayout.allCases.map(\.ratio), ["4:5", "1:1", "9:16"])
    }

    @MainActor
    func testRenderedPNGHasTheExactPixelSizeForEveryLayoutAndScheme() throws {
        let c = make(states[0])
        for layout in ShareCardLayout.allCases {
            for scheme in [ColorScheme.light, .dark] {
                let image = try XCTUnwrap(ShareCardImage.render(c, layout: layout, colorScheme: scheme))
                let src = try XCTUnwrap(CGImageSourceCreateWithData(image.png as CFData, nil))
                let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
                XCTAssertEqual(props[kCGImagePropertyPixelWidth] as? Int, Int(layout.pixelSize.width), "\(layout)")
                XCTAssertEqual(props[kCGImagePropertyPixelHeight] as? Int, Int(layout.pixelSize.height), "\(layout)")
                XCTAssertEqual(image.pixelSize, layout.pixelSize)
                XCTAssertEqual(image.png.prefix(4), Data([0x89, 0x50, 0x4E, 0x47]), "not a PNG")
            }
        }
    }

    // MARK: The one permission

    func testBuiltPlistDeclaresTheAddOnlyPhotosPermissionAndNoOtherPhotosKey() throws {
        let info = try XCTUnwrap(Bundle.main.infoDictionary)
        let text = try XCTUnwrap(info["NSPhotoLibraryAddUsageDescription"] as? String)
        XCTAssertFalse(text.trimmingCharacters(in: .whitespaces).isEmpty)
        XCTAssertNil(info["NSPhotoLibraryUsageDescription"], "decision 116d: no read permission")
    }

    func testPhotosPermissionSentenceIsLocalisedInEveryShippedLanguage() throws {
        let english = try XCTUnwrap(Bundle.main.infoDictionary?["NSPhotoLibraryAddUsageDescription"] as? String)
        for lang in ["de", "es", "fr", "it", "pt-BR"] {
            let path = try XCTUnwrap(Bundle.main.path(forResource: lang, ofType: "lproj"), lang)
            let bundle = try XCTUnwrap(Bundle(path: path))
            let value = bundle.localizedString(forKey: "NSPhotoLibraryAddUsageDescription", value: "MISSING", table: "InfoPlist")
            XCTAssertNotEqual(value, "MISSING", lang)
            XCTAssertNotEqual(value, english, "\(lang) is still English")
            XCTAssertFalse(value.isEmpty)
        }
    }
}
