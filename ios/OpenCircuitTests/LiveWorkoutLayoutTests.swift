import SwiftUI
import XCTest
@testable import OpenCircuit

/// The live workout screen's layout rule (iPhone Duo landscape report, build 114).
///
/// `activeView` used to be one plain `VStack`, and a `VStack` whose children are taller than the
/// height proposed to it lays them out past the bottom edge instead of scrolling — so the Pause /
/// End row was drawn off-screen in landscape and there was no gesture that could reach it. These
/// host `LiveWorkoutScaffold` at real Duo viewport sizes and assert where the control bar lands.
@MainActor
final class LiveWorkoutLayoutTests: XCTestCase {

    /// Duo inner display 669x951 pt / 951x669 pt, outer display 466x678 pt / 678x466 pt, and a
    /// standard iPhone in landscape.
    private static let viewports: [(name: String, size: CGSize)] = [
        ("Duo inner portrait", CGSize(width: 669, height: 951)),
        ("Duo inner landscape", CGSize(width: 951, height: 669)),
        ("Duo outer portrait", CGSize(width: 466, height: 678)),
        ("Duo outer landscape", CGSize(width: 678, height: 466)),
        ("iPhone 15 Pro landscape", CGSize(width: 852, height: 393)),
    ]

    /// The readouts are deliberately taller than every landscape viewport here, which is what the
    /// real screen's 56 pt timer + heart-rate row + five zone bars + notes come to.
    private func scaffold(readoutHeight: CGFloat, onControls: @escaping (CGRect) -> Void) -> some View {
        LiveWorkoutScaffold {
            Color.clear.frame(height: readoutHeight)
            Spacer(minLength: 0)
            Color.clear.frame(height: 14)
        } controls: {
            GeometryReader { bar in
                Color.clear
                    .onAppear { onControls(bar.frame(in: .named("scaffold"))) }
                    .onChange(of: bar.frame(in: .named("scaffold"))) { _, new in onControls(new) }
            }
            .frame(height: 50)
            .padding()
        }
        .coordinateSpace(name: "scaffold")
    }

    private func controlsFrame(readoutHeight: CGFloat, in size: CGSize) -> CGRect {
        var frame = CGRect.null
        let host = UIHostingController(rootView: AnyView(
            scaffold(readoutHeight: readoutHeight) { frame = $0 }
                .frame(width: size.width, height: size.height)))
        // A hosting controller lays out (and fires `onAppear`) only once it is in a window.
        let window = UIWindow(frame: CGRect(origin: .zero, size: size))
        window.windowScene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        window.frame = CGRect(origin: .zero, size: size)
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        window.isHidden = true
        return frame
    }

    /// The regression itself: with readouts taller than the viewport, the control bar must still be
    /// inside it. Before the fix the bar's `maxY` ran past the bottom edge and nothing could scroll.
    func testTheControlsStayInsideEveryViewportWhenTheReadoutsAreTooTall() {
        for viewport in Self.viewports {
            let frame = controlsFrame(readoutHeight: 900, in: viewport.size)
            XCTAssertFalse(frame.isNull, "\(viewport.name): the control bar was never laid out")
            XCTAssertLessThanOrEqual(frame.maxY, viewport.size.height + 0.5,
                                     "\(viewport.name): the control bar is \(frame.maxY - viewport.size.height) pt below the bottom edge")
            XCTAssertGreaterThanOrEqual(frame.minY, -0.5,
                                        "\(viewport.name): the control bar is above the top edge")
        }
    }

    /// Portrait is untouched: when everything fits, the scaffold is still one stack, so the
    /// controls sit at the very bottom with the readouts' trailing `Spacer()` above them.
    func testWhenEverythingFitsTheControlsStillSitAtTheBottom() {
        for viewport in Self.viewports where viewport.size.height >= 600 {
            let frame = controlsFrame(readoutHeight: 120, in: viewport.size)
            // The bar is the 50 pt reader inside `.padding()` (16 pt each side), so it ends 16 pt up.
            XCTAssertEqual(frame.maxY, viewport.size.height - 16, accuracy: 1,
                           "\(viewport.name): a short readout block must still push the controls to the bottom")
        }
    }
}
