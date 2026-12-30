// The bundled exercise bank and its pictures (#504, decisions 131a and 131b). `ExerciseLibrary/` is a
// folder reference in the app bundle: `bank.json` plus `art/<id>-still.webp` and
// `art/<id>-animation.webp`, byte-identical to the source collection at one commit, next to their
// CC BY-SA 4.0 licence and credit. Decoded once, off the main actor.

import Foundation
import ImageIO
import OpenCircuitKit
import SwiftUI
import UIKit

@MainActor
final class ExerciseLibrary: ObservableObject {
    static let shared = ExerciseLibrary()

    enum State: Equatable {
        case loading
        case ready
        case missing
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var bank: ExerciseBank?
    private(set) var byId: [String: Exercise] = [:]
    private var loadTask: Task<Void, Never>?

    let folder: URL

    init(folder: URL = Bundle.main.bundleURL.appendingPathComponent("ExerciseLibrary", isDirectory: true)) {
        self.folder = folder
    }

    /// A library over a given bank (tests and demo screens); pictures still come from `folder`.
    init(preloaded bank: ExerciseBank,
         folder: URL = Bundle.main.bundleURL.appendingPathComponent("ExerciseLibrary", isDirectory: true)) {
        self.folder = folder
        self.bank = bank
        self.byId = bank.byId
        self.state = .ready
    }

    /// The bundled bank, read now on the calling thread (tests and demo screens only).
    nonisolated static func readBundledBank() -> ExerciseBank? {
        let url = Bundle.main.bundleURL.appendingPathComponent("ExerciseLibrary/bank.json")
        return (try? Data(contentsOf: url)).flatMap { try? ExerciseBank.decode($0) }
    }

    var exercises: [Exercise] { bank?.exercises ?? [] }

    /// The app's language for names and steps; English when the bank lacks it.
    var language: ExerciseLanguage { ExerciseLanguage.forLocale(Locale.current) }

    /// Decodes the bank once, off the main actor. Safe to call often.
    func load() {
        guard bank == nil, loadTask == nil else { return }
        let url = folder.appendingPathComponent("bank.json")
        loadTask = Task { [weak self] in
            let decoded = await Task.detached(priority: .userInitiated) { () -> ExerciseBank? in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? ExerciseBank.decode(data)
            }.value
            guard let self else { return }
            self.bank = decoded
            self.byId = decoded?.byId ?? [:]
            self.state = decoded == nil ? .missing : .ready
            self.loadTask = nil
        }
    }

    /// Waits for the first load (tests and demo screens).
    func loaded() async {
        load()
        await loadTask?.value
    }

    func exercise(_ id: String) -> Exercise? { byId[id] }

    /// The row's name: the bank's in the app's language, else the name saved with the row.
    func name(of item: WorkoutItem) -> String {
        byId[item.exerciseId]?.name(in: language) ?? item.savedName
    }

    func name(ofId id: String) -> String { byId[id]?.name(in: language) ?? id }

    func stillURL(_ id: String) -> URL? {
        let url = folder.appendingPathComponent("art/\(id)-still.webp")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func animationURL(_ id: String) -> URL? {
        let url = folder.appendingPathComponent("art/\(id)-animation.webp")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: Stills, cached

    /// List stills are decoded as thumbnails for this size at the screen scale (a 56 pt tile), not at
    /// the files' full 491 x 614 pixels. A tile up to `thumbnailLimit` points uses one.
    static let thumbnailPoints: CGFloat = 56
    static let thumbnailLimit: CGFloat = 64
    /// The cache's budget in bytes of decoded pixels: every list thumbnail at 3x (about 90 KB each, so
    /// about 8 MB for all 90) plus a few full-size page stills (about 1.2 MB each).
    static let stillCacheBudget = 16 * 1024 * 1024

    private let stills: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.totalCostLimit = ExerciseLibrary.stillCacheBudget
        return cache
    }()

    /// The cache's cost limit as set (tests).
    var stillCacheCostLimit: Int { stills.totalCostLimit }

    /// The pixel size of the thumbnail for a tile of `points` at `scale`, or nil for the full size.
    nonisolated static func thumbnailPixels(forTile points: CGFloat, scale: CGFloat) -> Int? {
        guard points <= thumbnailLimit else { return nil }
        return Int((max(points, thumbnailPoints) * max(scale, 1)).rounded(.up))
    }

    /// The still, decoded off the main actor and cached: a thumbnail whose longer side is
    /// `thumbnailPixels` for lists, the full size (the exercise page) when nil.
    func still(_ id: String, thumbnailPixels: Int? = nil) async -> UIImage? {
        let key = "\(id)@\(thumbnailPixels.map(String.init) ?? "full")" as NSString
        if let cached = stills.object(forKey: key) { return cached }
        guard let url = stillURL(id) else { return nil }
        let decoded = await Task.detached(priority: .utility) { () -> (UIImage, Int)? in
            guard let cg = Self.decodeStill(url, thumbnailPixels: thumbnailPixels) else { return nil }
            return (UIImage(cgImage: cg), cg.bytesPerRow * cg.height)
        }.value
        guard let (image, cost) = decoded else { return nil }
        stills.setObject(image, forKey: key, cost: cost)
        return image
    }

    nonisolated static func decodeStill(_ url: URL, thumbnailPixels: Int?) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        guard let pixels = thumbnailPixels else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}

/// A list thumbnail: the still only (decision 131b), on a soft tile that reads in light and dark.
struct ExerciseStill: View {
    let exerciseId: String
    var size: CGFloat = 56
    @ObservedObject private var library = ExerciseLibrary.shared
    @Environment(\.displayScale) private var displayScale
    @State private var image: UIImage?
    @State private var looked = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous).fill(ExercisePictureStyle.tile)
            if let image {
                Image(uiImage: image).resizable().scaledToFit().padding(2)
            } else if looked {
                KeylineGlyph(.dumbbell, size: size * 0.4, relativeTo: .body).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityElement()
        .accessibilityLabel(image == nil ? WorkoutBuilderCopy.pictureMissing : WorkoutBuilderCopy.pictureLabel)
        .task(id: exerciseId) {
            image = await library.still(exerciseId,
                                        thumbnailPixels: ExerciseLibrary.thumbnailPixels(forTile: size, scale: displayScale))
            looked = true
        }
    }
}

enum ExercisePictureStyle {
    /// The pictures have transparent backgrounds: a light tile in both appearances keeps the grey body
    /// and its coloured muscles readable on a black page too.
    static let tile = Color(uiColor: UIColor { trait in
        trait.userInterfaceStyle == .dark ? UIColor(white: 0.86, alpha: 1) : UIColor(white: 0.95, alpha: 1)
    })
}

/// Only one moving picture at a time (decision 131b): starting one stops the others.
@MainActor
final class ExerciseAnimationGate {
    static let shared = ExerciseAnimationGate()
    private(set) var owner: UUID?
    private var stops: [UUID: () -> Void] = [:]

    func start(_ id: UUID, stop: @escaping () -> Void) {
        for (other, stopOther) in stops where other != id { stopOther() }
        stops = [id: stop]
        owner = id
    }

    func end(_ id: UUID) {
        stops[id] = nil
        if owner == id { owner = nil }
    }
}

/// The exercise page's picture: the animation while on screen, the still with Reduce Motion, when the
/// exercise has no animation (the holds), or when the file is missing.
struct ExerciseAnimation: View {
    let exerciseId: String
    /// The still's side, for the exercises without an animation: the run screen asks for a smaller
    /// one than the exercise page, so the picture never spills over the name under it.
    var stillSize: CGFloat = 260
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var library = ExerciseLibrary.shared
    /// False while a scroll view has moved the picture out of its visible area: the animation stops
    /// there and starts again when the picture comes back (decision 131b).
    @State private var onScreen = true

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(ExercisePictureStyle.tile)
            if !reduceMotion, let url = library.animationURL(exerciseId) {
                AnimatedWebPView(url: url, isOnScreen: onScreen)
                    .padding(8)
                    .accessibilityLabel(WorkoutBuilderCopy.animationLabel)
            } else {
                ExerciseStill(exerciseId: exerciseId, size: stillSize)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 420)
        .onGeometryChange(for: Bool.self) { proxy in
            Self.isVisible(size: proxy.size, scrollViewBounds: proxy.bounds(of: .scrollView))
        } action: { visible in
            onScreen = visible
        }
        .accessibilityElement(children: .combine)
    }

    /// Visible unless the enclosing scroll view's visible bounds (in the picture's own coordinates)
    /// miss the picture entirely. Outside a scroll view it counts as visible.
    nonisolated static func isVisible(size: CGSize, scrollViewBounds: CGRect?) -> Bool {
        guard let visible = scrollViewBounds else { return true }
        return visible.intersects(CGRect(origin: .zero, size: size))
    }
}

/// Plays an animated WebP with ImageIO (`CGAnimateImageDataWithBlock`, iOS 13+), the files as shipped.
/// Starts on appear, stops on disappear, stops while scrolled off screen, and stops when another
/// animation starts.
struct AnimatedWebPView: UIViewRepresentable {
    let url: URL
    var isOnScreen = true

    func makeUIView(context: Context) -> AnimatedWebPImageView {
        let view = AnimatedWebPImageView()
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.isOnScreen = isOnScreen
        view.url = url
        return view
    }

    func updateUIView(_ view: AnimatedWebPImageView, context: Context) {
        if view.isOnScreen != isOnScreen { view.isOnScreen = isOnScreen }
        if view.url != url { view.url = url }
    }

    static func dismantleUIView(_ view: AnimatedWebPImageView, coordinator: ()) {
        view.stop()
    }
}

final class AnimatedWebPImageView: UIImageView {
    var url: URL? { didSet { if oldValue != url { restart() } } }
    /// Set by the SwiftUI side from the scroll position: off screen stops, back on screen restarts.
    var isOnScreen = true {
        didSet {
            guard oldValue != isOnScreen else { return }
            if isOnScreen { restart() } else { stop() }
        }
    }
    private let token = UUID()
    private var stopFlag: StopFlag?

    /// An animation is running (tests).
    var isPlaying: Bool { stopFlag != nil }

    final class StopFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
        func set() { lock.lock(); value = true; lock.unlock() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() } else { restart() }
    }

    func restart() {
        stop()
        guard window != nil, isOnScreen, let url, let data = try? Data(contentsOf: url) else { return }
        // The first frame at once, so the view is never blank while the animation starts.
        if image == nil, let source = CGImageSourceCreateWithData(data as CFData, nil),
           let first = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            image = UIImage(cgImage: first)
        }
        let flag = StopFlag()
        stopFlag = flag
        let token = self.token
        MainActor.assumeIsolated {
            ExerciseAnimationGate.shared.start(token) { [weak self] in self?.stop() }
        }
        CGAnimateImageDataWithBlock(data as CFData, nil) { [weak self] _, frame, stop in
            if flag.isSet || self == nil { stop.pointee = true; return }
            self?.image = UIImage(cgImage: frame)
        }
    }

    func stop() {
        stopFlag?.set()
        stopFlag = nil
        let token = self.token
        MainActor.assumeIsolated { ExerciseAnimationGate.shared.end(token) }
    }
}
