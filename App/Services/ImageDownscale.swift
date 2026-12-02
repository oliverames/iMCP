import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Scales an image down in memory with ImageIO, so a full-size camera photo or a large screenshot fits in a tool result.
/// Nothing opens a window, writes a file, or starts another program.
enum ImageDownscale {
    /// The longest edge, in pixels, that tools return unless asked for the original.
    static let defaultMaxDimension = 2048
    static let maximumMaxDimension = 8192
    /// An image that already fits and is no bigger than this comes back untouched.
    static let keepBytes = 4 * 1024 * 1024

    struct Result: Equatable {
        var data: Data
        var mimeType: String
        var width: Int
        var height: Int
        var originalWidth: Int
        var originalHeight: Int
        var originalBytes: Int
        /// Whether the pixels were reduced (as opposed to returned as they were, or only re-encoded).
        var resized: Bool
    }

    /// The image with its longest edge at most `maxDimension`, as JPEG or, for a PNG that stays small, PNG.
    ///
    /// A PNG, JPEG, GIF, or WebP that already fits comes back as it is. HEIC, HEIF, and TIFF are always
    /// re-encoded as JPEG unless `reencodeUnsupported` is false and they fit. Orientation recorded in the file is applied.
    /// Returns `nil` when ImageIO can't read the data.
    static func scaled(
        _ data: Data,
        maxDimension: Int,
        mimeType: String?,
        reencodeUnsupported: Bool = true
    ) -> Result? {
        guard
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetCount(source) > 0,
            let full = CGImageSourceCreateImageAtIndex(source, 0, nil)
        else { return nil }
        let width = full.width
        let height = full.height
        let mime = mimeType?.lowercased()
        let passThrough = ["image/png", "image/jpeg", "image/gif", "image/webp"].contains(mime ?? "")
        if max(width, height) <= maxDimension, data.count <= keepBytes, passThrough || !reencodeUnsupported,
            let mime
        {
            return Result(
                data: data,
                mimeType: mime,
                width: width,
                height: height,
                originalWidth: width,
                originalHeight: height,
                originalBytes: data.count,
                resized: false
            )
        }
        var image = full
        if max(width, height) > maxDimension {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            ]
            guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                return nil
            }
            image = thumbnail
        }
        var encoded: Data?
        var outMime = "image/jpeg"
        if mime == "image/png", let png = encode(image, as: .png, quality: nil), png.count <= keepBytes {
            encoded = png
            outMime = "image/png"
        }
        guard let output = encoded ?? encode(image, as: .jpeg, quality: 0.85) else { return nil }
        return Result(
            data: output,
            mimeType: outMime,
            width: image.width,
            height: image.height,
            originalWidth: width,
            originalHeight: height,
            originalBytes: data.count,
            resized: image.width != width || image.height != height
        )
    }

    private static func encode(_ image: CGImage, as type: UTType, quality: Double?) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = quality.map { [kCGImageDestinationLossyCompressionQuality: $0] } ?? [:]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// A short sentence for a tool result saying what was done to the image.
    static func summary(_ result: Result) -> String {
        "Returned \(result.width)x\(result.height), \(result.data.count) bytes, from the original \(result.originalWidth)x\(result.originalHeight), \(result.originalBytes) bytes. Pass original: true for the original bytes."
    }
}
