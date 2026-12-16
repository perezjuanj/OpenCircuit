// The three share-card sizes (#464, decision 116a). The image is rendered at exactly these pixel sizes.

import SwiftUI

enum ShareCardLayout: String, CaseIterable, Identifiable {
    case portrait, square, story

    var id: String { rawValue }

    /// The rendered image's size in pixels (the renderer's scale is 1, so points are pixels).
    var pixelSize: CGSize {
        switch self {
        case .portrait: return CGSize(width: 1080, height: 1350)
        case .square:   return CGSize(width: 1080, height: 1080)
        case .story:    return CGSize(width: 1080, height: 1920)
        }
    }

    var title: String {
        switch self {
        case .portrait: return String(localized: "Portrait")
        case .square:   return String(localized: "Square")
        case .story:    return String(localized: "Story")
        }
    }

    /// Aspect ratios are numerals, the same in every language.
    var ratio: String {
        switch self {
        case .portrait: return "4:5"
        case .square:   return "1:1"
        case .story:    return "9:16"
        }
    }

    /// Story stacks the dials in rows; the others set them side by side.
    var stacksDials: Bool { self == .story }
}
