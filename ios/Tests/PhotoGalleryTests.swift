import ImageIO
import UIKit
import XCTest
@testable import NiceVideos

final class PhotoGalleryTests: XCTestCase {
    private func temporaryURL(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return directory.appendingPathComponent(name)
    }

    private func image(_ color: UIColor, size: CGSize = CGSize(width: 40, height: 20)) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }

    func testEXIFOrientationIsAppliedBeforeCalculatingWaterfallAspectRatio() throws {
        let url = try temporaryURL("rotated.jpg")
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        let landscape = image(.systemTeal, size: CGSize(width: 120, height: 60))
        CGImageDestinationAddImage(destination, try XCTUnwrap(landscape.cgImage),
                                  [kCGImagePropertyOrientation: 6] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(destination))

        let decoded = try PhotoImageDecoder.decode(url, maximumPixelSize: 64)
        XCTAssertLessThan(decoded.aspectRatio, 1, "A portrait EXIF orientation must not produce a landscape tile.")
        XCTAssertLessThanOrEqual(max(decoded.image.size.width, decoded.image.size.height), 64)
    }

    func testCachedThumbnailDoesNotHideExternalFileReplacementOrRemoval() async throws {
        let url = try temporaryURL("replace.png")
        let identity = UUID().uuidString
        try XCTUnwrap(image(.red).pngData()).write(to: url)
        let first = try await PhotoImagePipeline.shared.load(url: url, identity: identity,
                                                            maximumPixelSize: 80, cache: true)
        try XCTUnwrap(image(.blue).pngData()).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1234)], ofItemAtPath: url.path)
        let second = try await PhotoImagePipeline.shared.load(url: url, identity: identity,
                                                             maximumPixelSize: 80, cache: true)
        XCTAssertNotEqual(first.image.pngData(), second.image.pngData())

        try FileManager.default.removeItem(at: url)
        do {
            _ = try await PhotoImagePipeline.shared.load(url: url, identity: identity,
                                                        maximumPixelSize: 80, cache: true)
            XCTFail("A cached image must not make a removed local file appear available.")
        } catch is CancellationError {
            XCTFail("The test did not cancel its image request.")
        } catch { /* The file is gone even though its previous thumbnail was cached. */ }
    }

    func testCancelledRequestFinishesWithoutOpeningTheFile() async {
        let request = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await PhotoImagePipeline.shared.load(
                url: URL(fileURLWithPath: "/nonexistent/never-open-this-image.png"),
                identity: UUID().uuidString, maximumPixelSize: 800, cache: true)
        }
        do {
            _ = try await request.value
            XCTFail("A cancelled image request must not publish an image.")
        } catch is CancellationError {
            // Cancellation wins before file I/O or a queued decode can start.
        } catch {
            XCTFail("Expected cancellation rather than a file access error: \(error)")
        }
    }
}
