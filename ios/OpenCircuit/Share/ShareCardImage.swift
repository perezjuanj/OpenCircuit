// The share card as a PNG (#464, decision 116c): `ImageRenderer` at the layout's exact pixel size, handed
// to `ShareLink` as a `Transferable`. Nothing is written anywhere; the system share sheet (Save Image
// included) is the only way out, and only when the person taps it.

import SwiftUI
import UniformTypeIdentifiers
import CoreTransferable

struct ShareCardImage: Transferable {
    let png: Data
    let pixelSize: CGSize

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.png }
    }

    /// Renders on the main actor, the way `ImageRenderer` requires; nil only if the renderer yields nothing.
    @MainActor
    static func render(_ content: ShareCardContent, layout: ShareCardLayout, colorScheme: ColorScheme) -> ShareCardImage? {
        let renderer = ImageRenderer(content: ShareCardView(content: content, layout: layout, colorScheme: colorScheme))
        renderer.scale = 1
        renderer.isOpaque = true
        guard let image = renderer.uiImage, let png = image.pngData() else { return nil }
        return ShareCardImage(png: png, pixelSize: CGSize(width: image.size.width * image.scale,
                                                          height: image.size.height * image.scale))
    }
}
