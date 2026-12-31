import CoreGraphics
import Foundation
import ImageIO

/// A background actor running on the cooperative thread pool that executes
/// ImageIO and CoreGraphics JPEG, HEIC, and thumbnail decompression off `@MainActor`.
///
/// Decompressing large raster images (2048px previews or full 24MP+ RAW previews)
/// takes tens to hundreds of milliseconds of CPU time. Moving decompression to
/// `ImageDecoderActor` ensures that the main runloop is never blocked by pixel rasterization.
///
/// Cooperative cancellation is respected at suspension points and intermediate decode checks:
/// if the calling `Task` is cancelled (e.g. a SwiftUI view scrolls out of viewport or navigates away),
/// decoding immediately aborts and returns `nil`.
actor ImageDecoderActor {
    static let shared = ImageDecoderActor()

    @concurrent
    nonisolated func decodeCameraJPEG(
        _ data: Data, limit: Int, orientation: CGImagePropertyOrientation
    ) async -> RAWPreviewExtraction? {
        guard !Task.isCancelled else { return nil }
        let decoded = RAWPreviewExtractor.decodeJPEG(data: data, maxPixelSize: limit, fallbackOrientation: orientation)
        return Task.isCancelled ? nil : decoded
    }

    @concurrent
    nonisolated func decodeCachedFullRAW(_ data: Data, cache: DecodedImageCache) async throws -> DecodedImageCache.DisplayImage? {
        try autoreleasepool {
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, options) else { return nil }
            return try PreviewLoader.decodeFullSize(source: source, cache: cache, isCancelled: { Task.isCancelled })
        }
    }

    /// Decompresses an image from raw data off `@MainActor`, respecting cooperative cancellation.
    ///
    /// Marked `@concurrent nonisolated` so parallel callers do not serialize behind the actor's
    /// mailbox or retain compressed `Data` buffers in queued suspensions.
    ///
    /// - Parameters:
    ///   - data: Encoded image data (JPEG, HEIC, PNG, etc.).
    ///   - maxPixelSize: Longest requested edge. Omit for full-resolution decoding.
    /// - Returns: The decompressed `CGImage`, or `nil` if decoding failed or the task was cancelled.
    @concurrent
    nonisolated func decode(from data: Data, maxPixelSize: Int? = nil) async -> CGImage? {
        guard !Task.isCancelled else { return nil }

        return autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
                  CGImageSourceGetCount(source) > 0 else {
                return nil
            }

            guard !Task.isCancelled else { return nil }

            var options: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]

            // A small compressed JPEG may still contain a full-size embedded RAW preview.
            if let maxPixelSize {
                options[kCGImageSourceThumbnailMaxPixelSize] = max(1, maxPixelSize)
            }

            let image: CGImage?
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                image = thumbnail
            } else if maxPixelSize == nil, !Task.isCancelled {
                let fallbackOptions: [CFString: Any] = [
                    kCGImageSourceShouldCache: false,
                    kCGImageSourceShouldCacheImmediately: true
                ]
                image = CGImageSourceCreateImageAtIndex(source, 0, fallbackOptions as CFDictionary)
            } else {
                image = nil
            }

            guard !Task.isCancelled, let decodedImage = image else {
                return nil
            }

            return decodedImage
        }
    }
}
