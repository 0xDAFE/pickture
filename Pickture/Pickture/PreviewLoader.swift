import AVFoundation
import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated enum PreviewExtractionStrategy: String, Sendable {
    case embeddedPreview
    case cachedPreview
    case fullDecodeFallback
    case videoFrameGenerator
}

nonisolated struct PreviewExtractionResult: Sendable {
    let image: CGImage?
    let jpegData: Data
    let strategy: PreviewExtractionStrategy
    var fallbackSource: PreviewSource?
    var embedded: EmbeddedJPEG?

    var isThumbnailOnly: Bool {
        guard strategy == .embeddedPreview, let image else { return false }
        return max(image.width, image.height) <= EmbeddedJPEG.gridEdge
    }

    init(image: CGImage? = nil, jpegData: Data, strategy: PreviewExtractionStrategy) {
        self.image = image
        self.jpegData = jpegData
        self.strategy = strategy
    }
}

actor HeavyDecodeLimiter {
    static let shared = HeavyDecodeLimiter(maxConcurrent: 2)

    private(set) var maxConcurrent: Int
    private var activeCount: Int = 0
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Error>)] = []

    init(maxConcurrent: Int = 2) {
        self.maxConcurrent = max(1, maxConcurrent)
    }

    func setMaxConcurrent(_ newLimit: Int) {
        self.maxConcurrent = max(1, newLimit)
        pumpWaiters()
    }

    var currentActiveCount: Int {
        activeCount
    }

    var currentPermits: Int {
        maxConcurrent
    }

    var pendingWaitersCount: Int {
        waiters.count
    }

    /// Executes `operation` outside `HeavyDecodeLimiter`'s serial actor isolation so
    /// up to `maxConcurrent` operations run truly in parallel. Throws `CancellationError`
    /// if cancelled before acquiring a permit, without corrupting `activeCount`.
    @concurrent
    nonisolated func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        do {
            let result = try await operation()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    /// Executes `operation` outside actor isolation only if a permit was acquired without cancellation.
    @concurrent
    nonisolated func withPermitIfNotCancelled<T: Sendable>(_ operation: @Sendable () async throws -> T?) async rethrows -> T? {
        do {
            try await acquire()
        } catch is CancellationError {
            return nil
        } catch {
            return nil
        }
        do {
            let result = try await operation()
            await release()
            return result
        } catch {
            await release()
            throw error
        }
    }

    /// Attempts to acquire a decode permit, throwing `CancellationError` if cancelled before acquiring.
    func acquire() async throws {
        try Task.checkCancellation()
        if activeCount < maxConcurrent {
            activeCount += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append((id: id, continuation: continuation))
            }
        } onCancel: {
            Task { [weak self] in
                await self?.cancelWaiter(id: id)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let waiter = waiters.remove(at: idx)
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    func release() {
        activeCount = max(0, activeCount - 1)
        pumpWaiters()
    }

    private func pumpWaiters() {
        while activeCount < maxConcurrent && !waiters.isEmpty {
            activeCount += 1
            let next = waiters.removeFirst()
            // Permit transfers directly to the resumed waiter; activeCount stays constant.
            next.continuation.resume()
        }
    }
}

nonisolated enum PreviewLoader {

    @concurrent
    static func extractThumbnail(
        for item: MediaItem,
        previewSource: PreviewSource,
        cameraIndex: CameraJPEGIndex? = nil,
        maxPixelSize: Int = 360,
        cache: DecodedImageCache = .shared,
        allowFullDecodeFallback: Bool = true,
        useHeavyDecodeLimiter: Bool = true
    ) async -> PreviewExtractionResult? {
        guard !Task.isCancelled else { return nil }
        switch item.kind {
        case .photo:
            if let cameraIndex, let url = item.cameraJPEGFile?.url,
               (previewSource == .automatic || (previewSource == .preferRaster && maxPixelSize <= EmbeddedJPEG.gridEdge)),
               let header = await cameraIndex.header(for: item) {
                let result = maxPixelSize <= EmbeddedJPEG.gridEdge
                    ? await header.grid(limit: maxPixelSize)
                    : await header.filmstrip(url, limit: maxPixelSize)
                if let result { return result }
            }
            guard !Task.isCancelled else { return nil }
            // A small embedded image can serve a thumbnail request. It cannot
            // stand in for a finished Filmstrip preview, even after a source switch.
            let needsPreview = item.hasRAWFile && (maxPixelSize >= MediaPipeline.filmstripPreviewSize
                || (!allowFullDecodeFallback && maxPixelSize >= 1024))
            func extract(_ source: PreviewSource) async -> PreviewExtractionResult? {
                let preferPrimaryRaster = source == .preferRaster && (item.isMediaPair || item.isStandaloneJPEG)
                // Once a standalone JPEG misses CameraJPEG HD on a network share,
                // skip the EXIF thumbnail probe and decode the main JPEG directly.
                let skipStandaloneEXIF = item.isStandaloneJPEG && !allowFullDecodeFallback && maxPixelSize >= 1024
                return await extractImageThumbnailAsync(
                    from: item.preferredFile(for: source).url,
                    maxPixelSize: maxPixelSize,
                    cache: cache,
                    preferPrimaryRaster: preferPrimaryRaster || skipStandaloneEXIF,
                    allowFullDecodeFallback: allowFullDecodeFallback,
                    useHeavyDecodeLimiter: useHeavyDecodeLimiter
                )
            }
            if let result = await extract(previewSource) {
                return needsPreview && result.isThumbnailOnly ? nil : result
            }
            // Automatic has already checked the paired JPEG. Only explicit
            // choices use the alternate file, under its own cache identity.
            guard !Task.isCancelled, item.isMediaPair, previewSource != .automatic else { return nil }
            let alternate: PreviewSource = previewSource == .preferRaster ? .preferRAW : .preferRaster
            guard var result = await extract(alternate), !(needsPreview && result.isThumbnailOnly) else { return nil }
            result.fallbackSource = alternate
            return result

        case .video:
            return await extractVideoThumbnail(
                from: item.primaryFile.url,
                maxPixelSize: maxPixelSize,
                useHeavyDecodeLimiter: useHeavyDecodeLimiter
            )
        }
    }

    private static func extractEmbeddedPreview(
        from source: CGImageSource?,
        url: URL,
        isRaw: Bool,
        maxPixelSize: Int,
        isCancelled: () -> Bool = { false }
    ) -> PreviewExtractionResult? {
        guard !isCancelled() else { return nil }
        if isRaw {
            if let headerJPEG = extractEmbeddedJPEGFromHeaderPrefix(
                containerSource: source,
                at: url,
                maxPixelSize: maxPixelSize,
                isCancelled: isCancelled
            ) {
                guard !isCancelled() else { return nil }
                let decoded = decodeCGImage(from: headerJPEG)
                return PreviewExtractionResult(image: decoded, jpegData: headerJPEG, strategy: .embeddedPreview)
            }
        }
        guard !isCancelled(), let source, CGImageSourceGetCount(source) > 0 else { return nil }

        return autoreleasepool {
            let referenceAspectRatio: CGFloat? = isRaw ? nil : sourceAspectRatio(from: source)
            let sizedEmbeddedOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let embeddedCGImage = CGImageSourceCreateThumbnailAtIndex(source, 0, sizedEmbeddedOptions as CFDictionary) {
                guard !isCancelled() else { return nil }
                let unbarred = referenceAspectRatio.map { CameraJPEG.removingBlackBars(embeddedCGImage, aspectRatio: $0) } ?? embeddedCGImage
                let scaled = downsampleIfNeeded(cgImage: unbarred, maxPixelSize: maxPixelSize)
                if let jpegData = encodeToJPEG(cgImage: scaled) {
                    return PreviewExtractionResult(image: scaled, jpegData: jpegData, strategy: .embeddedPreview)
                }
            }

            guard !isCancelled() else { return nil }

            let unsizedEmbeddedOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            if let embeddedCGImage = CGImageSourceCreateThumbnailAtIndex(source, 0, unsizedEmbeddedOptions as CFDictionary) {
                guard !isCancelled() else { return nil }
                let unbarred = referenceAspectRatio.map { CameraJPEG.removingBlackBars(embeddedCGImage, aspectRatio: $0) } ?? embeddedCGImage
                let scaled = downsampleIfNeeded(cgImage: unbarred, maxPixelSize: maxPixelSize)
                if let jpegData = encodeToJPEG(cgImage: scaled) {
                    return PreviewExtractionResult(image: scaled, jpegData: jpegData, strategy: .embeddedPreview)
                }
            }

            return nil
        }
    }

    private static func sourceAspectRatio(from source: CGImageSource) -> CGFloat? {
        let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any] else {
            return nil
        }
        let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.doubleValue ?? 0
        let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.doubleValue ?? 0
        guard width > 0, height > 0 else { return nil }
        return CGFloat(width / height)
    }

    static func extractImageThumbnail(from url: URL, maxPixelSize: Int = 360) -> PreviewExtractionResult? {
        let isRaw = MediaFormatKind.classify(fileExtension: url.pathExtension) == .raw
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary)

        if let embedded = extractEmbeddedPreview(from: source, url: url, isRaw: isRaw, maxPixelSize: maxPixelSize) {
            return embedded
        }

        if let fallback = extractFullDecodeFallback(from: url, isRaw: isRaw, maxPixelSize: maxPixelSize) {
            return fallback
        }

        return nil
    }

    @concurrent
    static func extractImageThumbnailAsync(
        from url: URL,
        maxPixelSize: Int = 360,
        cache: DecodedImageCache = .shared,
        preferPrimaryRaster: Bool = false,
        allowFullDecodeFallback: Bool = true,
        useHeavyDecodeLimiter: Bool = true
    ) async -> PreviewExtractionResult? {
        guard !Task.isCancelled else { return nil }
        let isRaw = MediaFormatKind.classify(fileExtension: url.pathExtension) == .raw
        if isRaw {
            if let rawExtraction = await RAWPreviewExtractor.extractEmbeddedPreview(
                from: url, maxPixelSize: maxPixelSize, preferNetworkPreview: !allowFullDecodeFallback
            ) {
                var result = PreviewExtractionResult(
                    image: rawExtraction.cgImage,
                    jpegData: rawExtraction.jpegData,
                    strategy: .embeddedPreview
                )
                result.embedded = rawExtraction.embedded
                return result
            }
            guard !Task.isCancelled else { return nil }
        }

        let runEmbedded: @Sendable () async -> PreviewExtractionResult? = {
            guard !Task.isCancelled else { return nil }
            return await BlockingIOExecutor.runCancellable(qos: .userInitiated) { isCancelled in
                guard !isCancelled() else { return nil }
                return autoreleasepool {
                    let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
                    let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary)
                    guard !isCancelled() else { return nil }
                    return extractEmbeddedPreview(
                        from: source,
                        url: url,
                        isRaw: isRaw,
                        maxPixelSize: maxPixelSize,
                        isCancelled: isCancelled
                    )
                }
            }
        }

        // The Raster toggle requests the paired photo itself. Skip the EXIF
        // thumbnail probe and let ImageIO decode the main image at display size.
        let embedded: PreviewExtractionResult?
        if !isRaw && preferPrimaryRaster && maxPixelSize >= 1024 {
            embedded = nil
        } else if isRaw && useHeavyDecodeLimiter {
            embedded = await HeavyDecodeLimiter.shared.withPermitIfNotCancelled {
                await runEmbedded()
            }
        } else {
            embedded = await runEmbedded()
        }
        // Camera JPEGs may expose only a tiny EXIF thumbnail. Keep it as a
        // fallback while requesting a Filmstrip-sized raster decode.
        if let embedded {
            guard !isRaw, maxPixelSize >= 1024,
                  let image = embedded.image, max(image.width, image.height) < 1024 else {
                return embedded
            }
        }

        guard !Task.isCancelled else { return nil }

        // ADR-0005: Never automatically stream and demosaic full 40-80 MB RAW files
        // over remote connections unless the user explicitly invokes Load Full RAW.
        if isRaw && !allowFullDecodeFallback {
            return nil
        }

        let runFallback: @Sendable () async -> PreviewExtractionResult? = {
            guard !Task.isCancelled else { return nil }
            return await BlockingIOExecutor.runCancellable(qos: .userInitiated) { isCancelled in
                guard !isCancelled() else { return nil }
                return extractFullDecodeFallback(
                    from: url,
                    isRaw: isRaw,
                    maxPixelSize: maxPixelSize,
                    cache: cache,
                    isCancelled: isCancelled
                )
            }
        }

        let fallback: PreviewExtractionResult?
        if useHeavyDecodeLimiter {
            fallback = await HeavyDecodeLimiter.shared.withPermitIfNotCancelled {
                await runFallback()
            }
        } else {
            fallback = await runFallback()
        }
        return Task.isCancelled ? nil : (fallback ?? embedded)
    }

    private static func extractFullDecodeFallback(
        from url: URL,
        isRaw: Bool,
        maxPixelSize: Int,
        cache: DecodedImageCache = .shared,
        isCancelled: () -> Bool = { false }
    ) -> PreviewExtractionResult? {
        guard !isCancelled() else { return nil }
        // Even a bounded ImageIO thumbnail request may demosaic the entire RAW.
        let native = isRaw ? CIRAWFilter(imageURL: url)?.nativeSize : nil
        func attempt(tiffHint: Bool) throws -> PreviewExtractionResult? {
            var options: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if tiffHint { options[kCGImageSourceTypeIdentifierHint] = UTType.tiff.identifier }
            guard !isCancelled(), let source = CGImageSourceCreateWithURL(url as CFURL, options as CFDictionary),
                  CGImageSourceGetCount(source) > 0 else { return nil }
            func thumbnail() -> CGImage? {
                let settings: [CFString: Any] = [
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]
                return CGImageSourceCreateThumbnailAtIndex(source, 0, settings as CFDictionary)
            }
            if !isRaw, let image = thumbnail(), let data = encodeToJPEG(cgImage: image) {
                return PreviewExtractionResult(image: image, jpegData: data, strategy: .fullDecodeFallback)
            }
            let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            let width = max(Int(native?.width ?? 0), props?[kCGImagePropertyPixelWidth] as? Int ?? 0)
            let height = max(Int(native?.height ?? 0), props?[kCGImagePropertyPixelHeight] as? Int ?? 0)
            guard width > 0, height > 0 else { return nil }
            let bitmap = try cache.withFullRAWBudget(width: width, height: height, demosaicing: isRaw) {
                guard !isCancelled() else { return nil }
                if isRaw, let image = thumbnail() { return image }
                return decodeFullImageAndDownsample(
                    source: source, url: url, maxPixelSize: maxPixelSize, isCancelled: isCancelled
                )
            }
            guard let bitmap, !isCancelled(), let data = encodeToJPEG(cgImage: bitmap.image) else { return nil }
            return PreviewExtractionResult(image: bitmap.image, jpegData: data, strategy: .fullDecodeFallback)
        }
        return try? autoreleasepool {
            if let result = try attempt(tiffHint: false) { return result }
            return isRaw ? try attempt(tiffHint: true) : nil
        }
    }

    private static func decodeFullImageAndDownsample(
        source: CGImageSource,
        url: URL,
        maxPixelSize: Int,
        isCancelled: () -> Bool
    ) -> CGImage? {
        // Scope fullCGImage inside autoreleasepool so the full-resolution bitmap is released
        // immediately after downsampling/orientation and never stays alive during JPEG encoding.
        autoreleasepool {
            guard !isCancelled() else { return nil }
            let fullOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true
            ]
            guard let fullCGImage = CGImageSourceCreateImageAtIndex(source, 0, fullOptions as CFDictionary) else {
                return nil
            }
            guard !isCancelled() else { return nil }
            let containerOrientation = extractContainerOrientation(from: source, url: url)
            let scaled = downsampleIfNeeded(cgImage: fullCGImage, maxPixelSize: maxPixelSize)
            if let containerOrientation, containerOrientation != .up {
                return applyOrientation(cgImage: scaled, orientation: containerOrientation)
            }
            return scaled
        }
    }

    private static func extractEmbeddedJPEGFromHeaderPrefix(
        containerSource: CGImageSource? = nil,
        at url: URL,
        initialHeaderBytes: Int = 1_048_576,
        maxHeaderBytes: Int = 3_670_016,
        maxPixelSize: Int,
        isCancelled: () -> Bool = { false }
    ) -> Data? {
        guard !isCancelled() else { return nil }
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer { try? handle.close() }
        guard var prefixData = try? handle.read(upToCount: initialHeaderBytes), prefixData.count > 4 else {
            return nil
        }
        guard !isCancelled() else { return nil }

        let soi = Data([0xFF, 0xD8, 0xFF])
        let eoi = Data([0xFF, 0xD9])

        // Adaptively scale prefix buffer up to 3.5 MB when an SOI marker indicates a larger embedded preview
        if prefixData.range(of: soi) != nil && prefixData.count < maxHeaderBytes {
            var needsExpansion = false
            var searchStart = prefixData.startIndex
            while let soiRange = prefixData.range(of: soi, in: searchStart..<prefixData.endIndex) {
                if prefixData.range(of: eoi, in: soiRange.upperBound..<prefixData.endIndex) == nil {
                    needsExpansion = true
                    break
                }
                searchStart = soiRange.upperBound
            }

            if needsExpansion {
                guard !isCancelled() else { return nil }
                let remainingBytes = maxHeaderBytes - prefixData.count
                if let moreData = try? handle.read(upToCount: remainingBytes), !moreData.isEmpty {
                    prefixData.append(moreData)
                }
            }
        }
        guard !isCancelled() else { return nil }

        // 1. Direct in-memory container probe (e.g. IFD0/SubIFD preview in DNG/TIFF header)
        let containerOrientation = extractContainerOrientation(from: containerSource, prefixData: prefixData, url: url)
        let noCacheSourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]

        if let directJPEG: Data = autoreleasepool(invoking: {
            guard !isCancelled() else { return nil }
            guard let directSource = CGImageSourceCreateWithData(prefixData as CFData, noCacheSourceOptions as CFDictionary),
                  CGImageSourceGetCount(directSource) > 0 else {
                return nil
            }
            let directHasOwnOrientation: Bool = {
                if let props = CGImageSourceCopyPropertiesAtIndex(directSource, 0, noCacheSourceOptions as CFDictionary) as? [CFString: Any],
                   let num = props[kCGImagePropertyOrientation] as? NSNumber,
                   let ori = CGImagePropertyOrientation(rawValue: num.uint32Value) {
                    return ori != .up
                }
                return false
            }()
            let embeddedOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let embeddedCGImage = CGImageSourceCreateThumbnailAtIndex(directSource, 0, embeddedOptions as CFDictionary) {
                guard !isCancelled() else { return nil }
                if let jpeg = orientAndEncodeJPEG(
                    cgImage: embeddedCGImage,
                    hasOwnOrientation: directHasOwnOrientation,
                    containerOrientation: containerOrientation,
                    maxPixelSize: maxPixelSize
                ) {
                    return jpeg
                }
            }

            guard !isCancelled() else { return nil }
            let unsizedOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceCreateThumbnailFromImageAlways: false,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            if let embeddedCGImage = CGImageSourceCreateThumbnailAtIndex(directSource, 0, unsizedOptions as CFDictionary) {
                guard !isCancelled() else { return nil }
                if let jpeg = orientAndEncodeJPEG(
                    cgImage: embeddedCGImage,
                    hasOwnOrientation: directHasOwnOrientation,
                    containerOrientation: containerOrientation,
                    maxPixelSize: maxPixelSize
                ) {
                    return jpeg
                }
            }
            return nil
        }) {
            return directJPEG
        }

        guard !isCancelled() else { return nil }

        // 2. Scan for embedded JPEG SOI streams [0xFF, 0xD8, 0xFF]
        let options: [CFString: Any] = [
            kCGImageSourceShouldCache: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]

        var searchStart = prefixData.startIndex
        var attempts = 0
        var bestImage: CGImage?
        var bestHasOwnOrientation = false

        while attempts < 4, !isCancelled(), let startRange = prefixData.range(of: soi, in: searchStart..<prefixData.endIndex) {
            attempts += 1
            autoreleasepool {
                let slice = prefixData.subdata(in: startRange.lowerBound..<prefixData.endIndex)
                if let source = CGImageSourceCreateWithData(slice as CFData, noCacheSourceOptions as CFDictionary),
                   let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                    let sliceHasOwnOrientation: Bool = {
                        if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, noCacheSourceOptions as CFDictionary) as? [CFString: Any],
                           let num = props[kCGImagePropertyOrientation] as? NSNumber,
                           let ori = CGImagePropertyOrientation(rawValue: num.uint32Value) {
                            return ori != .up
                        }
                        return false
                    }()
                    if let currentBest = bestImage {
                        if cgImage.width * cgImage.height > currentBest.width * currentBest.height {
                            bestImage = cgImage
                            bestHasOwnOrientation = sliceHasOwnOrientation
                        }
                    } else {
                        bestImage = cgImage
                        bestHasOwnOrientation = sliceHasOwnOrientation
                    }
                }
            }
            searchStart = startRange.upperBound
        }

        guard !isCancelled(), let bestImage else {
            return nil
        }
        return orientAndEncodeJPEG(
            cgImage: bestImage,
            hasOwnOrientation: bestHasOwnOrientation,
            containerOrientation: containerOrientation,
            maxPixelSize: maxPixelSize
        )
    }

    private static func orientAndEncodeJPEG(
        cgImage: CGImage,
        hasOwnOrientation: Bool,
        containerOrientation: CGImagePropertyOrientation?,
        maxPixelSize: Int
    ) -> Data? {
        let scaled = downsampleIfNeeded(cgImage: cgImage, maxPixelSize: maxPixelSize)
        var oriented = scaled
        if !hasOwnOrientation, let containerOrientation, containerOrientation != .up {
            oriented = applyOrientation(cgImage: scaled, orientation: containerOrientation)
        }
        return encodeToJPEG(cgImage: oriented)
    }

    private static func downsampleIfNeeded(cgImage: CGImage, maxPixelSize: Int) -> CGImage {
        MetalDownsampler.downsample(cgImage: cgImage, maxPixelSize: maxPixelSize)
    }

    @concurrent
    static func extractVideoThumbnail(
        from url: URL,
        maxPixelSize: Int = 360,
        useHeavyDecodeLimiter: Bool = true
    ) async -> PreviewExtractionResult? {
        guard !Task.isCancelled else { return nil }
        let extractFrame: @Sendable () async -> PreviewExtractionResult? = {
            guard !Task.isCancelled else { return nil }
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)

            let time = CMTime(seconds: 0.0, preferredTimescale: 600)
            do {
                let (cgImage, _) = try await generator.image(at: time)
                guard !Task.isCancelled else { return nil }
                guard let jpegData = encodeToJPEG(cgImage: cgImage) else {
                    return nil
                }
                return PreviewExtractionResult(image: cgImage, jpegData: jpegData, strategy: .videoFrameGenerator)
            } catch {
                return nil
            }
        }

        if useHeavyDecodeLimiter {
            return await HeavyDecodeLimiter.shared.withPermitIfNotCancelled {
                await extractFrame()
            }
        } else {
            return await extractFrame()
        }
    }

    static func decodeCGImage(from data: Data) -> CGImage? {
        autoreleasepool {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary),
                  CGImageSourceGetCount(source) > 0 else {
                return nil
            }
            let options: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true
            ]
            if let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return thumbnail
            }
            let fallbackOptions: [CFString: Any] = [
                kCGImageSourceShouldCache: false,
                kCGImageSourceShouldCacheImmediately: true
            ]
            return CGImageSourceCreateImageAtIndex(source, 0, fallbackOptions as CFDictionary)
        }
    }

    static func applyOrientation(cgImage: CGImage, orientation: CGImagePropertyOrientation) -> CGImage {
        guard orientation != .up else { return cgImage }
        let w = CGFloat(cgImage.width)
        let h = CGFloat(cgImage.height)
        let isSwapped = (orientation == .leftMirrored || orientation == .right || orientation == .rightMirrored || orientation == .left)
        let targetWidth = Int(isSwapped ? h : w)
        let targetHeight = Int(isSwapped ? w : h)

        let colorSpace = cgImage.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetWidth,
            height: targetHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: cgImage.opaqueOrPremultipliedAlphaInfo.rawValue
        ) else { return cgImage }

        var transform = CGAffineTransform.identity
        switch orientation {
        case .up:
            break
        case .upMirrored: // Flip horizontal
            transform = transform.translatedBy(x: w, y: 0).scaledBy(x: -1, y: 1)
        case .down: // 180 deg
            transform = transform.translatedBy(x: w, y: h).scaledBy(x: -1, y: -1)
        case .downMirrored: // Flip vertical
            transform = transform.translatedBy(x: 0, y: h).scaledBy(x: 1, y: -1)
        case .leftMirrored: // Transpose
            transform = transform.translatedBy(x: h, y: w).rotated(by: -.pi / 2).scaledBy(x: 1, y: -1)
        case .right: // Rotate 90 CW
            transform = transform.translatedBy(x: 0, y: w).rotated(by: -.pi / 2)
        case .rightMirrored: // Transverse
            transform = transform.rotated(by: -.pi / 2).scaledBy(x: -1, y: 1)
        case .left: // Rotate 270 CW (90 CCW)
            transform = transform.translatedBy(x: h, y: 0).rotated(by: .pi / 2)
        @unknown default:
            break
        }

        ctx.concatenate(transform)
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? cgImage
    }

    static func applyOrientation(cgImage: CGImage, orientation: UInt32) -> CGImage {
        guard let propOrientation = CGImagePropertyOrientation(rawValue: orientation) else {
            return cgImage
        }
        return applyOrientation(cgImage: cgImage, orientation: propOrientation)
    }

    static func extractTIFFOrientation(from data: Data) -> CGImagePropertyOrientation? {
        guard data.count >= 8 else { return nil }
        let isLittleEndian: Bool
        if data[0] == 0x49 && data[1] == 0x49 {
            isLittleEndian = true
        } else if data[0] == 0x4D && data[1] == 0x4D {
            isLittleEndian = false
        } else {
            return nil
        }

        func readU16(_ offset: Int) -> UInt16? {
            guard offset + 2 <= data.count else { return nil }
            let b0 = UInt16(data[offset])
            let b1 = UInt16(data[offset + 1])
            return isLittleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1)
        }

        func readU32(_ offset: Int) -> UInt32? {
            guard offset + 4 <= data.count else { return nil }
            let b0 = UInt32(data[offset])
            let b1 = UInt32(data[offset + 1])
            let b2 = UInt32(data[offset + 2])
            let b3 = UInt32(data[offset + 3])
            return isLittleEndian ? (b0 | (b1 << 8) | (b2 << 16) | (b3 << 24)) :
                                    ((b0 << 24) | (b1 << 16) | (b2 << 8) | b3)
        }

        guard let ifd0Offset = readU32(4) else { return nil }
        let ifdStart = Int(ifd0Offset)
        guard let entryCount = readU16(ifdStart) else { return nil }

        var current = ifdStart + 2
        for _ in 0..<entryCount {
            guard current + 12 <= data.count else { break }
            guard let tag = readU16(current) else { break }
            if tag == 274 { // Tag 274 (0x0112): Orientation
                guard let type = readU16(current + 2) else { break }
                if type == 3 {
                    if let val = readU16(current + 8),
                       let ori = CGImagePropertyOrientation(rawValue: UInt32(val)) {
                        return ori
                    }
                } else if type == 4 {
                    if let val = readU32(current + 8),
                       let ori = CGImagePropertyOrientation(rawValue: val) {
                        return ori
                    }
                }
            }
            current += 12
        }
        return nil
    }

    static func extractContainerOrientation(from source: CGImageSource?, prefixData: Data? = nil, url: URL? = nil) -> CGImagePropertyOrientation? {
        if let prefixData, let val = extractTIFFOrientation(from: prefixData) {
            return val
        }
        if let source, CGImageSourceGetCount(source) > 0,
           let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let num = props[kCGImagePropertyOrientation] as? NSNumber,
               let ori = CGImagePropertyOrientation(rawValue: num.uint32Value) {
                return ori
            }
            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
               let num = tiff[kCGImagePropertyTIFFOrientation] as? NSNumber,
               let ori = CGImagePropertyOrientation(rawValue: num.uint32Value) {
                return ori
            }
        }
        if prefixData == nil, let url, let handle = try? FileHandle(forReadingFrom: url) {
            defer { try? handle.close() }
            if let header = try? handle.read(upToCount: 65536),
               let val = extractTIFFOrientation(from: header) {
                return val
            }
        }
        if let url {
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            if let imgSource = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary),
               CGImageSourceGetCount(imgSource) > 0,
               let props = CGImageSourceCopyPropertiesAtIndex(imgSource, 0, nil) as? [CFString: Any] {
                if let num = props[kCGImagePropertyOrientation] as? NSNumber,
                   let ori = CGImagePropertyOrientation(rawValue: num.uint32Value) {
                    return ori
                }
                if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
                   let num = tiff[kCGImagePropertyTIFFOrientation] as? NSNumber,
                   let ori = CGImagePropertyOrientation(rawValue: num.uint32Value) {
                    return ori
                }
            }
        }
        return nil
    }

    static func encodeToJPEG(cgImage: CGImage, quality: Double = 0.82) -> Data? {
        autoreleasepool {
            let mutableData = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                mutableData as CFMutableData,
                UTType.jpeg.identifier as CFString,
                1,
                nil
            ) else {
                return nil
            }
            let props: [CFString: Any] = [
                kCGImageDestinationLossyCompressionQuality: quality
            ]
            CGImageDestinationAddImage(destination, cgImage, props as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                return nil
            }
            return mutableData as Data
        }
    }

    nonisolated struct FullRAW: Sendable {
        let bitmap: DecodedImageCache.DisplayImage
        let data: Data?
        var image: CGImage { bitmap.image }
    }

    @concurrent
    static func extractFullRAWAsync(
        from url: URL, cache: DecodedImageCache = .shared
    ) async throws -> FullRAW? {
        let result: Result<FullRAW?, Error>? = await BlockingIOExecutor.runCancellable(qos: .userInitiated) { isCancelled in
            Result { try extractFullRAW(from: url, cache: cache, isCancelled: isCancelled) }
        }
        return try result?.get()
    }

    private static let rawContext = CIContext(options: [.cacheIntermediates: false])

    static func extractFullRAW(
        from url: URL, cache: DecodedImageCache = .shared, isCancelled: () -> Bool = { false }
    ) throws -> FullRAW? {
        guard !isCancelled() else { return nil }
        let oriented: DecodedImageCache.DisplayImage? = try autoreleasepool {
            // ImageIO can return the embedded JPEG even for a full-image
            // request on iOS. Core Image applies the RAW orientation itself.
            let options = [kCGImageSourceShouldCache: false] as CFDictionary
            guard let source = CGImageSourceCreateWithURL(url as CFURL, options),
                  let identifier = CGImageSourceGetType(source),
                  let type = UTType(identifier as String) else { return nil }
            if type.conforms(to: .rawImage), let raw = CIRAWFilter(imageURL: url) {
                raw.scaleFactor = 1
                let size = raw.nativeSize
                return try cache.withFullRAWBudget(width: Int(size.width), height: Int(size.height), demosaicing: true) {
                    guard !isCancelled(), let output = raw.outputImage else { return nil }
                    let extent = output.extent
                    guard (extent.width == size.width && extent.height == size.height)
                       || (extent.width == size.height && extent.height == size.width) else { return nil }
                    return rawContext.createCGImage(output, from: extent, format: .RGB10,
                                                    colorSpace: CGColorSpace(name: CGColorSpace.displayP3))
                }
            }
            // Some RAW containers are reported as TIFF or JPEG by ImageIO.
            guard MediaFormatKind.classify(fileExtension: url.pathExtension) == .raster,
                  type.conforms(to: .image), !type.conforms(to: .rawImage) else { return nil }
            return try decodeFullSize(source: source, cache: cache, isCancelled: isCancelled)
        }
        guard let oriented, !isCancelled() else { return nil }
        let encoded = encodeToHEIC(cgImage: oriented.image)
        guard !isCancelled() else { return nil }
        return FullRAW(bitmap: oriented, data: encoded?.data)
    }

    static func decodeFullSize(
        source: CGImageSource, cache: DecodedImageCache, isCancelled: () -> Bool
    ) throws -> DecodedImageCache.DisplayImage? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return try cache.withFullRAWBudget(width: width, height: height, demosaicing: false) {
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            guard !isCancelled(), let image = CGImageSourceCreateImageAtIndex(source, 0, options),
                  image.width == width, image.height == height, !isCancelled() else { return nil }
            if let orientation = props[kCGImagePropertyOrientation] as? UInt32 {
                return applyOrientation(cgImage: image, orientation: orientation)
            }
            return image
        }
    }

    static func encodeToHEIC(cgImage: CGImage, quality: Double = 0.88) -> (data: Data, format: String)? {
        autoreleasepool {
            if cgImage.bitsPerComponent >= 10, let space = cgImage.colorSpace,
               let data = try? rawContext.heif10Representation(
                   of: CIImage(cgImage: cgImage), colorSpace: space,
                   options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): quality]
               ) {
                return (data, "heic")
            }
            let cfData = NSMutableData()
            if let destination = CGImageDestinationCreateWithData(cfData, UTType.heic.identifier as CFString, 1, nil) {
                let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
                CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
                if CGImageDestinationFinalize(destination) {
                    return (data: cfData as Data, format: "heic")
                }
            }
            // Fallback to JPEG
            cfData.length = 0
            if let destination = CGImageDestinationCreateWithData(cfData, UTType.jpeg.identifier as CFString, 1, nil) {
                let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
                CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
                if CGImageDestinationFinalize(destination) {
                    return (data: cfData as Data, format: "jpeg")
                }
            }
            return nil
        }
    }
}


extension CGImage {
    nonisolated var aspectRatio: CGFloat {
        CGFloat(width) / CGFloat(max(1, height))
    }

    nonisolated var hasAlpha: Bool {
        switch alphaInfo {
        case .none, .noneSkipLast, .noneSkipFirst:
            return false
        default:
            return true
        }
    }

    nonisolated var opaqueOrPremultipliedAlphaInfo: CGImageAlphaInfo {
        hasAlpha ? .premultipliedLast : .noneSkipLast
    }
}

