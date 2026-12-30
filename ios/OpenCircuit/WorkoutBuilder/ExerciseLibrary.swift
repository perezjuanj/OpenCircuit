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

    private let stills = NSCache<NSString, UIImage>()

    /// The still, decoded off the main actor and cached.
    func still(_ id: String) async -> UIImage? {
        if let cached = stills.object(forKey: id as NSString) { return cached }
        guard let url = stillURL(id) else { return nil }
        let image = await Task.detached(priority: .utility) { () -> UIImage? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
            return UIImage(cgImage: cg)
        }.value
        if let image { stills.setObject(image, forKey: id as NSString) }
        return image
    }
}

/// A list thumbnail: the still only (decision 131b), on a soft tile that reads in light and dark.
struct ExerciseStill: View {
    let exerciseId: String
    var size: CGFloat = 56
    @ObservedObject private var library = ExerciseLibrary.shared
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
            image = await library.still(exerciseId)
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var library = ExerciseLibrary.shared

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 20, style: .continuous).fill(ExercisePictureStyle.tile)
            if !reduceMotion, let url = library.animationURL(exerciseId) {
                AnimatedWebPView(url: url)
                    .padding(8)
                    .accessibilityLabel(WorkoutBuilderCopy.animationLabel)
            } else {
                ExerciseStill(exerciseId: exerciseId, size: 260)
            }
        }
        .aspectRatio(1, contentMode: .fit)
        .frame(maxWidth: 420)
        .accessibilityElement(children: .combine)
    }
}

/// Plays an animated WebP with ImageIO (`CGAnimateImageDataWithBlock`, iOS 13+), the files as shipped.
/// Starts on appear, stops on disappear, and stops when another animation starts.
struct AnimatedWebPView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> AnimatedWebPImageView {
        let view = AnimatedWebPImageView()
        view.contentMode = .scaleAspectFit
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        view.url = url
        return view
    }

    func updateUIView(_ view: AnimatedWebPImageView, context: Context) {
        if view.url != url { view.url = url }
    }

    static func dismantleUIView(_ view: AnimatedWebPImageView, coordinator: ()) {
        view.stop()
    }
}

final class AnimatedWebPImageView: UIImageView {
    var url: URL? { didSet { if oldValue != url { restart() } } }
    private let token = UUID()
    private var stopFlag: StopFlag?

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
        guard window != nil, let url, let data = try? Data(contentsOf: url) else { return }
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
