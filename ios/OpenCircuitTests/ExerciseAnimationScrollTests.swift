import OpenCircuitKit
import SwiftUI
import UIKit
import XCTest
@testable import OpenCircuit

/// The exercise page's animation stops when it scrolls off screen inside the page and starts again
/// when it comes back (#504, decision 131b; review U2).
@MainActor
final class ExerciseAnimationScrollTests: XCTestCase {
    private func find<T: UIView>(_ type: T.Type, in view: UIView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }

    private func spin(_ seconds: TimeInterval = 0.4) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    func testVisibilityRule() {
        let size = CGSize(width: 300, height: 300)
        XCTAssertTrue(ExerciseAnimation.isVisible(size: size, scrollViewBounds: nil))
        XCTAssertTrue(ExerciseAnimation.isVisible(size: size, scrollViewBounds: CGRect(x: 0, y: 250, width: 300, height: 500)))
        XCTAssertFalse(ExerciseAnimation.isVisible(size: size, scrollViewBounds: CGRect(x: 0, y: 320, width: 300, height: 500)))
        XCTAssertFalse(ExerciseAnimation.isVisible(size: size, scrollViewBounds: CGRect(x: 0, y: -900, width: 300, height: 500)))
    }

    func testAnimationStopsOffScreenInsideThePageAndResumes() async throws {
        await ExerciseLibrary.shared.loaded()
        let id = "wger-1951"
        XCTAssertNotNil(ExerciseLibrary.shared.animationURL(id))
        let vc = UIHostingController(rootView: NavigationStack { ExercisePageView(exerciseId: id) })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 420))
        if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene { window.windowScene = scene }
        window.rootViewController = vc
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        vc.view.layoutIfNeeded()
        spin(0.8)

        let picture = try XCTUnwrap(find(AnimatedWebPImageView.self, in: vc.view), "the page shows the animation")
        XCTAssertTrue(picture.isPlaying, "plays while on screen")
        let scroll = try XCTUnwrap(find(UIScrollView.self, in: vc.view))
        let bottom = max(scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom, 0)
        XCTAssertGreaterThan(bottom, picture.bounds.height + 40, "the page must scroll the picture out of view")

        scroll.setContentOffset(CGPoint(x: 0, y: bottom), animated: false)
        vc.view.layoutIfNeeded()
        spin()
        XCTAssertFalse(picture.isOnScreen, "the page knows the picture left the screen")
        XCTAssertFalse(picture.isPlaying, "stops while scrolled off screen")

        scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false)
        vc.view.layoutIfNeeded()
        spin()
        XCTAssertTrue(picture.isOnScreen)
        XCTAssertTrue(picture.isPlaying, "starts again when it comes back")
    }
}
