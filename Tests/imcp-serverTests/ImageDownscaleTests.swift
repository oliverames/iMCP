import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest

final class ImageDownscaleTests: XCTestCase {
    /// An encoded picture of random rows (every `noiseEvery`-th row) between flat ones, as large as a real photo.
    private func makeImage(width: Int, height: Int, type: UTType, noiseEvery: Int = 1) throws -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var generator = SystemRandomNumberGenerator()
        for y in stride(from: 0, to: height, by: noiseEvery) {
            for x in 0 ..< width * 4 { pixels[y * width * 4 + x] = UInt8.random(in: 0 ... 255, using: &generator) }
        }
        let image: CGImage = try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(
                CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
                )
            )
            return try XCTUnwrap(context.makeImage())
        }
        let output = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        )
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    func testAFullSizeJPEGPhotoIsScaledToTheDefaultEdge() throws {
        let photo = try makeImage(width: 4000, height: 3000, type: .jpeg)
        XCTAssertGreaterThan(photo.count, 3_000_000)
        let result = try XCTUnwrap(
            ImageDownscale.scaled(photo, maxDimension: ImageDownscale.defaultMaxDimension, mimeType: "image/jpeg")
        )
        XCTAssertEqual(result.mimeType, "image/jpeg")
        XCTAssertEqual(max(result.width, result.height), 2048)
        XCTAssertEqual(result.width, 2048)
        XCTAssertEqual(result.height, 1536)
        XCTAssertEqual(result.originalWidth, 4000)
        XCTAssertEqual(result.originalBytes, photo.count)
        XCTAssertTrue(result.resized)
        XCTAssertLessThan(result.data.count, photo.count / 2)
    }

    func testATwelveMegapixelHEICComesBackAsJPEG() throws {
        let heic = try makeImage(width: 4000, height: 3000, type: .heic)
        let result = try XCTUnwrap(ImageDownscale.scaled(heic, maxDimension: 2048, mimeType: "image/heic"))
        XCTAssertEqual(result.mimeType, "image/jpeg")
        XCTAssertEqual(result.data.prefix(3), Data([0xFF, 0xD8, 0xFF]))
        XCTAssertEqual(result.width, 2048)
    }

    func testAFiveKPNGScreenshotIsScaledAndStaysUnderTheKeepSize() throws {
        let png = try makeImage(width: 5120, height: 2880, type: .png, noiseEvery: 4)
        XCTAssertGreaterThan(png.count, 8 * 1024 * 1024)
        let result = try XCTUnwrap(ImageDownscale.scaled(png, maxDimension: 2048, mimeType: "image/png"))
        XCTAssertEqual(result.width, 2048)
        XCTAssertEqual(result.height, 1152)
        XCTAssertLessThanOrEqual(result.data.count, ImageDownscale.keepBytes)
        XCTAssertTrue(["image/png", "image/jpeg"].contains(result.mimeType))
    }

    func testASmallImageAndMaxDimensionAreHonoured() throws {
        let small = try makeImage(width: 800, height: 600, type: .png, noiseEvery: 8)
        let untouched = try XCTUnwrap(ImageDownscale.scaled(small, maxDimension: 2048, mimeType: "image/png"))
        XCTAssertEqual(untouched.data, small)
        XCTAssertFalse(untouched.resized)
        let smaller = try XCTUnwrap(ImageDownscale.scaled(small, maxDimension: 400, mimeType: "image/png"))
        XCTAssertEqual(smaller.width, 400)
        XCTAssertEqual(smaller.height, 300)
    }

    func testDataThatIsNotAnImageIsRefused() {
        XCTAssertNil(ImageDownscale.scaled(Data("not an image".utf8), maxDimension: 2048, mimeType: "image/png"))
    }
}
