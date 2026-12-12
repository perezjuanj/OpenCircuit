import SwiftUI

/// A Today row that is always in the `List` and collapses to nothing while `isShown` is false.
///
/// Why: Today is a SwiftUI `List`, and inserting or removing a row above the viewport makes the
/// list lose its place. On iOS 26 a 64 pt row inserted above moved a list scrolled to 1,400 pt
/// back to 746 pt, and a tester's recording showed Today snapping to the top mid-scroll while a
/// sync ran and live heart rate started. A row that only changes height leaves the scroll position
/// alone, so the cards that come and go (connection, Apple Health, profile prompt, live heart rate)
/// each sit in one of these rows instead of behind an `if` at the list level.
///
/// The `VStack` is the row: SwiftUI never splits it into list rows, whatever it holds, so the row's
/// identity never changes. The row's own insets are zero and the usual Today insets are applied as
/// padding to the content, so a hidden row is 0 pt tall (with the list's minimum row height at 0)
/// and a shown one looks exactly like the other Today rows. The list's minimum row height must be 0
/// for that (`.environment(\.defaultMinListRowHeight, 0)` on the List; set on the row it is ignored).
struct TodayCollapsibleRow<Content: View>: View {
    let isShown: Bool
    @ViewBuilder let content: () -> Content

    /// The insets every other Today row gets (`TodayRowStyle`).
    static var shownInsets: EdgeInsets { TodayRowStyle.insets }

    init(isShown: Bool, @ViewBuilder content: @escaping () -> Content) {
        self.isShown = isShown
        self.content = content
    }

    var body: some View {
        VStack(spacing: 0) {
            if isShown {
                content().padding(Self.shownInsets)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .listRowInsets(EdgeInsets())
        .listRowSeparator(.hidden)
        .listRowBackground(Color.clear)
    }
}

/// The look of every fixed Today row: no separator, no row background, the standard insets.
///
/// Today's list sets its minimum row height to 0 so a collapsed `TodayCollapsibleRow` takes no space
/// (the minimum can't be lowered for one row only). `minRowHeight` is the system minimum read
/// outside the list: the fixed rows keep it, so a short row (the date) is exactly as tall as before.
struct TodayRowStyle: ViewModifier {
    static let insets = EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16)
    let minRowHeight: CGFloat

    func body(content: Content) -> some View {
        content
            .frame(minHeight: max(minRowHeight - Self.insets.top - Self.insets.bottom, 0))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
            .listRowInsets(Self.insets)
    }
}
