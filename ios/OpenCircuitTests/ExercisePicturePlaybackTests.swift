import XCTest
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// Decision 131b: the bundled animated WebP files must play through ImageIO
/// (`CGAnimateImageDataWithBlock`, iOS 13+, so inside the app's iOS 17 floor) as they are,
/// never converted. This runs in the app host, on the files the .app actually ships.
final class ExercisePicturePlaybackTests: XCTestCase {


    func testAnimatedWebPFramesAdvanceThroughImageIO() throws {
        let url = Bundle.main.bundleURL.appendingPathComponent("ExerciseLibrary/art/wger-1951-animation.webp")
        let data = try Data(contentsOf: url)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(data as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.webP.identifier)
        let count = CGImageSourceGetCount(source)
        XCTAssertGreaterThan(count, 1, "the animation decodes as a single frame")

        let seen = LockedFrames()
        let done = expectation(description: "five distinct frames delivered")
        let status = CGAnimateImageDataWithBlock(data as CFData, nil) { index, image, stop in
            if seen.add(index: index, image: image) >= 5 {
                stop.pointee = true
                done.fulfill()
            }
        }
        XCTAssertEqual(status, noErr)
        wait(for: [done], timeout: 10)
        let frames = seen.snapshot()
        XCTAssertGreaterThanOrEqual(Set(frames.map(\.index)).count, 5)
        // The pixels change between the first and a later frame: the picture really moves.
        XCTAssertNotEqual(frames.first?.digest, frames.last?.digest)
        print("ANIMATION-CHECK frames=\(count) delivered=\(frames.map(\.index))")
    }

    func testEveryBundledPictureDecodes() throws {
        let dir = Bundle.main.bundleURL.appendingPathComponent("ExerciseLibrary/art", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".webp") }
        XCTAssertEqual(files.count, 176)
        for name in files {
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(dir.appendingPathComponent(name) as CFURL, nil), name)
            XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil), name)
            if name.hasSuffix("-animation.webp") {
                XCTAssertGreaterThan(CGImageSourceGetCount(source), 1, name)
            }
        }
    }
}

private final class LockedFrames: @unchecked Sendable {
    struct Frame { let index: Int; let digest: Int }
    private let lock = NSLock()
    private var frames: [Frame] = []
    private var indices = Set<Int>()

    func add(index: Int, image: CGImage) -> Int {
        lock.lock(); defer { lock.unlock() }
        // A checksum over EVERY byte: `Data`'s own hash looks at a prefix only, and the top rows
        // of these pictures are transparent in every frame.
        var digest = 0
        if let bytes = image.dataProvider?.data as Data? {
            bytes.withUnsafeBytes { raw in
                for (offset, byte) in raw.enumerated() { digest = digest &* 31 &+ Int(byte) &+ offset & 0xff }
            }
        }
        if indices.insert(index).inserted { frames.append(Frame(index: index, digest: digest)) }
        return indices.count
    }

    func snapshot() -> [Frame] { lock.lock(); defer { lock.unlock() }; return frames }
}
