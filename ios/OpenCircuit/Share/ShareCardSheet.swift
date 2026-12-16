// The share sheet's own screen (#464, decision 116a): a live preview of the card, a three-way layout picker
// and the system share button. The card is drawn from the SAME `TodayScores` the Today card shows.

import SwiftUI
import OpenCircuitKit

struct ShareCardSheet: View {
    let scores: TodayScores
    let date: Date
    @State private var layout: ShareCardLayout
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @State private var image: ShareCardImage?
    /// Called with every picture the sheet renders for sharing; the tests watch it.
    private let onRendered: ((ShareCardImage) -> Void)?

    init(scores: TodayScores, date: Date = Date(), layout: ShareCardLayout = .portrait,
         onRendered: ((ShareCardImage) -> Void)? = nil) {
        self.scores = scores
        self.date = date
        self.onRendered = onRendered
        _layout = State(initialValue: layout)
    }

    /// What the shared picture depends on. The preview is drawn live from the same three things, so the
    /// render is redone whenever any of them changes and the shared PNG is always the previewed picture.
    struct RenderKey: Equatable {
        let layout: ShareCardLayout
        let dark: Bool
        let content: ShareCardContent
    }

    var body: some View {
        NavigationStack {
            let content = ShareCardContent.make(scores, date: date)
            VStack(spacing: 16) {
                Picker("Layout", selection: $layout) {
                    ForEach(ShareCardLayout.allCases) { Text("\($0.title) \($0.ratio)").tag($0) }
                }
                .pickerStyle(.segmented)

                preview(content)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Text("Nothing leaves your phone unless you share it.")
                    .font(.footnote).foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)

                if let image {
                    ShareLink(item: image, preview: SharePreview(String(localized: "Today's scores"),
                                                                 image: Image(uiImage: UIImage(data: image.png) ?? UIImage()))) {
                        Label { Text("Share") } icon: { KeylineGlyph(.share, size: 18, relativeTo: .body) }
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                } else {
                    ProgressView().controlSize(.large)
                }
            }
            .padding()
            .navigationTitle("Share")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task(id: RenderKey(layout: layout, dark: colorScheme == .dark, content: content)) {
                image = nil   // never leave the previous picture shareable under a new preview
                guard let rendered = ShareCardImage.render(content, layout: layout, colorScheme: colorScheme) else { return }
                image = rendered
                onRendered?(rendered)
            }
        }
    }

    /// The card itself, scaled down to fit: what you see is the picture that gets shared.
    private func preview(_ content: ShareCardContent) -> some View {
        GeometryReader { geo in
            let size = layout.pixelSize
            let scale = min(geo.size.width / size.width, geo.size.height / size.height)
            ShareCardView(content: content, layout: layout, colorScheme: colorScheme)
                .frame(width: size.width, height: size.height)
                .scaleEffect(scale)
                .frame(width: size.width * scale, height: size.height * scale)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(.separator))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(String(localized: "Preview of the image"))
        }
    }
}
