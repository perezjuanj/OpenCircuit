import Darwin
import ImageIO
import OpenCircuitKit
import UIKit
import XCTest
@testable import OpenCircuit

/// List stills are decoded as thumbnails for a 56 pt tile at the screen scale and kept in a cache with
/// a cost limit; the exercise page keeps the full size (#504, decision 131b; review U1).
@MainActor
final class ExerciseStillMemoryTests: XCTestCase {
    private func footprint() -> Int64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int64(info.phys_footprint) : -1
    }

    /// Draws the image once into a 1 x 1 context, as showing it on screen would: ImageIO decodes the
    /// pixels then and keeps them with the image.
    private func show(_ image: CGImage) {
        let context = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        context?.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    private var ids: [String] { (ExerciseLibrary.readBundledBank()?.exercises ?? []).map(\.id) }

    func testThumbnailsAreSizedForTheTileAndThePageKeepsTheFullSize() async throws {
        let library = ExerciseLibrary()
        let id = try XCTUnwrap(ids.first)
        let pixels = try XCTUnwrap(ExerciseLibrary.thumbnailPixels(forTile: 56, scale: 3))
        XCTAssertEqual(pixels, 168)
        XCTAssertEqual(ExerciseLibrary.thumbnailPixels(forTile: 48, scale: 2), 112, "a smaller tile shares the 56 pt thumbnail")
        XCTAssertNil(ExerciseLibrary.thumbnailPixels(forTile: 260, scale: 3), "the exercise page keeps the full size")
        let thumbImage = await library.still(id, thumbnailPixels: pixels)
        let thumb = try XCTUnwrap(thumbImage?.cgImage)
        XCTAssertEqual(max(thumb.width, thumb.height), pixels)
        let fullImage = await library.still(id)
        let full = try XCTUnwrap(fullImage?.cgImage)
        XCTAssertEqual(full.width, 491)
        XCTAssertEqual(full.height, 614)
    }

    func testTheStillCacheHasACostLimit() {
        let library = ExerciseLibrary()
        XCTAssertGreaterThan(library.stillCacheCostLimit, 0, "an NSCache without a cost limit keeps every decoded still")
        XCTAssertLessThanOrEqual(library.stillCacheCostLimit, 32 * 1024 * 1024)
        // Every list thumbnail at 3x fits the budget, so scrolling a list doesn't evict and re-decode.
        XCTAssertGreaterThan(library.stillCacheCostLimit, 103 * 168 * 135 * 4)
    }

    /// All 103 stills, each shown once: as list thumbnails through the library (now), then decoded at
    /// full size and kept, as the cache did before (no thumbnail, no cost limit, the pixels decoded
    /// when the list drew them). Thumbnails first, so
    /// the full-size run can't reuse pages the thumbnails freed.
    func testMemoryForAllNinetyStills() async throws {
        let all = ids
        XCTAssertEqual(all.count, 103)
        let library = ExerciseLibrary()
        let pixels = try XCTUnwrap(ExerciseLibrary.thumbnailPixels(forTile: 56, scale: 3))
        let start = footprint()
        for id in all {
            let still = await library.still(id, thumbnailPixels: pixels)
            let image = try XCTUnwrap(still?.cgImage, id)
            show(image)
        }
        let afterThumbnails = footprint()

        var kept: [UIImage] = []
        for id in all {
            // The old path: the full 491 x 614 image, its pixels decoded and kept with it, as drawing
            // it on screen left it in the cache.
            let url = try XCTUnwrap(library.stillURL(id))
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(url as CFURL, nil))
            let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary), id)
            show(image)
            kept.append(UIImage(cgImage: image))
        }
        let afterFull = footprint()
        let thumbs = afterThumbnails - start
        let fullSize = afterFull - afterThumbnails
        print("STILL-MEMORY ids=\(all.count) scale=3 thumbnails=\(thumbs) bytes full-size=\(fullSize) bytes kept=\(kept.count)")
        // Recorded, not compared: ImageIO keeps a full-size still's pixels outside this count until
        // the image is drawn by the screen, so the full-size number here understates the old cost.
        // What holds: all 90 list thumbnails fit inside the cache's budget.
        XCTAssertLessThan(thumbs, Int64(ExerciseLibrary.stillCacheBudget))
    }
}
