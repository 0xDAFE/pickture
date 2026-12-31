import CoreGraphics
import Foundation
import ImageIO
import Observation

actor ThumbnailQueueActor {
    static let shared = ThumbnailQueueActor(maxConcurrentWorkers: 4)

    private var maxConcurrentWorkers: Int
    private var activeWorkers: Int = 0

    private struct PendingRequest {
        let id: String
        let token: UUID
        let execute: @Sendable () async -> Void
        let cancel: @Sendable () -> Void
    }

    private struct ActiveTask {
        let token: UUID
        let task: Task<Void, Never>
    }

    private var pendingQueue: [PendingRequest] = []
    private var activeTasks: [String: ActiveTask] = [:]

    var pendingCount: Int {
        pendingQueue.count
    }

    init(maxConcurrentWorkers: Int = 4) {
        self.maxConcurrentWorkers = max(1, maxConcurrentWorkers)
    }

    func setMaxConcurrentWorkers(_ count: Int) {
        self.maxConcurrentWorkers = max(1, count)
        pump()
    }

    var currentMaxWorkers: Int {
        maxConcurrentWorkers
    }

    func enqueue<T: Sendable>(
        id: String,
        operation: @escaping @Sendable () async -> T?
    ) async -> T? {
        guard !Task.isCancelled else { return nil }

        cancel(id: id)
        let token = UUID()

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                let request = PendingRequest(
                    id: id,
                    token: token,
                    execute: {
                        if Task.isCancelled {
                            continuation.resume(returning: nil)
                            return
                        }
                        let result = await operation()
                        continuation.resume(returning: Task.isCancelled ? nil : result)
                    },
                    cancel: {
                        continuation.resume(returning: nil)
                    }
                )
                // LIFO: newest visible cell is placed at the front of the queue
                pendingQueue.insert(request, at: 0)
                pump()
            }
        } onCancel: {
            Task {
                await self.cancel(id: id, token: token)
            }
        }
    }

    func cancel(id: String) {
        if let idx = pendingQueue.firstIndex(where: { $0.id == id }) {
            let removed = pendingQueue.remove(at: idx)
            removed.cancel()
        }
        if let active = activeTasks.removeValue(forKey: id) {
            active.task.cancel()
        }
    }

    func cancel(id: String, token: UUID) {
        if let idx = pendingQueue.firstIndex(where: { $0.id == id && $0.token == token }) {
            let removed = pendingQueue.remove(at: idx)
            removed.cancel()
        }
        if let active = activeTasks[id], active.token == token {
            activeTasks.removeValue(forKey: id)
            active.task.cancel()
        }
    }

    func cancelAll() {
        let pending = pendingQueue
        pendingQueue.removeAll()
        for request in pending {
            request.cancel()
        }
        let active = activeTasks
        activeTasks.removeAll()
        for (_, entry) in active {
            entry.task.cancel()
        }
    }

    private func workerDidFinish(id: String, token: UUID) {
        activeWorkers = max(0, activeWorkers - 1)
        if activeTasks[id]?.token == token {
            activeTasks.removeValue(forKey: id)
        }
        pump()
    }

    private func pump() {
        while activeWorkers < maxConcurrentWorkers && !pendingQueue.isEmpty {
            let next = pendingQueue.removeFirst()
            activeWorkers += 1
            let itemID = next.id
            let token = next.token
            let execute = next.execute

            // Launch worker detached from ThumbnailQueueActor so synchronous I/O and decoding
            // run truly in parallel across workers without serializing on this actor.
            let workerTask = Task.detached(priority: .userInitiated) {
                await execute()
                await self.workerDidFinish(id: itemID, token: token)
            }
            activeTasks[itemID] = ActiveTask(token: token, task: workerTask)
        }
    }
}

/// Coordinates thumbnail and preview image generation, LIFO concurrency scheduling,
/// decode limiting, and evictable caching behind a deep module seam.
@MainActor
@Observable
final class MediaPipeline {
    @ObservationIgnored
    let cache: MediaCache
    nonisolated let decodedCache: DecodedImageCache
    @ObservationIgnored private var cameraIndex = CameraJPEGIndex()
    private var cacheOnlyPrefetch = false
    @ObservationIgnored
    let thumbnailQueue: ThumbnailQueueActor
    @ObservationIgnored
    let heavyDecodeLimiter: HeavyDecodeLimiter
    private struct PersistenceTaskEntry {
        let token: UUID
        let task: Task<Void, Never>
    }

    nonisolated static let filmstripPreviewSize = 2048
    private static let maxPendingPersistenceTasks = 24
    #if os(iOS)
    private static let fullRAWMaxConcurrent = 1
    #else
    private static let fullRAWMaxConcurrent = 2
    #endif

    @ObservationIgnored
    private var activePersistenceTasks: [String: PersistenceTaskEntry] = [:]
    @ObservationIgnored
    private var persistenceOrder: [String] = []
    @ObservationIgnored
    private let persistenceLimiter = HeavyDecodeLimiter(maxConcurrent: 4)
    @ObservationIgnored
    private let fullRAWLimiter = HeavyDecodeLimiter(maxConcurrent: MediaPipeline.fullRAWMaxConcurrent)

    // nil denotes cancellation or a missing preview. Propagate a Full RAW
    // refusal to every waiter without storing a shared "last error".
    typealias ImageResult = Result<DecodedImageCache.DisplayImage, FullRAWFailure>

    private struct InFlightPreviewEntry {
        let token: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<ImageResult?, Never>]
    }

    @ObservationIgnored
    private var inFlightPreviewTasks: [String: InFlightPreviewEntry] = [:]
    @ObservationIgnored
    private var inFlightFullRAWTasks: [String: InFlightPreviewEntry] = [:]

    @ObservationIgnored
    private(set) var storageVolumeProfile: StorageVolumeProfile = .internalSSD

    private var allowsRawFullDecodeFallback: Bool {
        storageVolumeProfile != .networkShare
    }

    private(set) var totalCachedBytes: Int64 = 0
    private(set) var cacheSizeLimitBytes: Int64 = MediaCache.defaultQuotaBytes

    init(
        cacheDirectoryURL: URL,
        initialLimitBytes: Int64 = MediaCache.defaultQuotaBytes,
        maxConcurrentThumbnailWorkers: Int = 4,
        heavyDecodeLimiter: HeavyDecodeLimiter = HeavyDecodeLimiter.shared,
        decodedCache: DecodedImageCache = .shared
    ) {
        let cache = MediaCache(cacheDirectoryURL: cacheDirectoryURL, initialLimitBytes: initialLimitBytes)
        self.cache = cache
        self.decodedCache = decodedCache
        self.thumbnailQueue = ThumbnailQueueActor(maxConcurrentWorkers: maxConcurrentThumbnailWorkers)
        self.heavyDecodeLimiter = heavyDecodeLimiter
        self.totalCachedBytes = 0
        self.cacheSizeLimitBytes = initialLimitBytes
        Task { [weak self, cache] in
            let metrics = await cache.metrics()
            await MainActor.run { [weak self] in
                self?.totalCachedBytes = metrics.totalBytes
                self?.cacheSizeLimitBytes = metrics.limitBytes
            }
        }
    }

    func syncCacheMetrics() async {
        let metrics = await cache.metrics()
        self.totalCachedBytes = metrics.totalBytes
        self.cacheSizeLimitBytes = metrics.limitBytes
    }

    func setCacheSizeLimitBytes(_ bytes: Int64) async {
        self.cacheSizeLimitBytes = bytes
        await cache.setCacheSizeLimitBytes(bytes)
        await syncCacheMetrics()
    }

    func setUserConfiguredCacheSizeLimitBytes(_ limitBytes: Int64) {
        let clamped = min(
            MediaCache.maxUserQuotaBytes,
            max(MediaCache.minUserQuotaBytes, limitBytes)
        )
        self.cacheSizeLimitBytes = clamped
        Task { [weak self] in
            await self?.setCacheSizeLimitBytes(clamped)
        }
    }

    func applyStorageVolumeProfile(_ profile: StorageVolumeProfile, isHighSpeedLAN: Bool = false) async {
        self.storageVolumeProfile = profile
        cacheOnlyPrefetch = profile == .networkShare && !isHighSpeedLAN
        let thumbWorkers = profile.effectiveThumbnailWorkers(isHighSpeedLAN: isHighSpeedLAN)
        let heavyPermits = profile.effectiveHeavyDecodes(isHighSpeedLAN: isHighSpeedLAN)
        await thumbnailQueue.setMaxConcurrentWorkers(thumbWorkers)
        await heavyDecodeLimiter.setMaxConcurrent(heavyPermits)
    }

    @MainActor
    public func cancelAll() {
        _ = cancelAllInFlightAndPersistenceTasks()
        let queue = thumbnailQueue
        Task {
            await queue.cancelAll()
        }
    }

    private func cancelAllInFlightAndPersistenceTasks() -> [Task<Void, Never>] {
        cameraIndex = CameraJPEGIndex()
        let previewEntries = inFlightPreviewTasks
        inFlightPreviewTasks.removeAll()
        for (_, entry) in previewEntries {
            entry.task.cancel()
            for (_, continuation) in entry.waiters {
                continuation.resume(returning: nil)
            }
        }

        let fullRAWEntries = inFlightFullRAWTasks
        inFlightFullRAWTasks.removeAll()
        for (_, entry) in fullRAWEntries {
            entry.task.cancel()
            for (_, continuation) in entry.waiters {
                continuation.resume(returning: nil)
            }
        }

        let persistenceTasks = Array(activePersistenceTasks.values.map(\.task))
        activePersistenceTasks.removeAll()
        persistenceOrder.removeAll()
        for task in persistenceTasks {
            task.cancel()
        }
        return persistenceTasks
    }

    func clearCache() async {
        let cancelledPersistenceTasks = cancelAllInFlightAndPersistenceTasks()
        await thumbnailQueue.cancelAll()
        for task in cancelledPersistenceTasks {
            _ = await task.value
        }
        decodedCache.clear()
        MetalDownsampler.clearCaches()
        await cache.clear()
        self.totalCachedBytes = 0
    }

    func flushIndexImmediately() async {
        // Include preview writes already scheduled when the workspace closes.
        let pending = activePersistenceTasks.values.map(\.task)
        for task in pending { await task.value }
        await cache.flushIndexImmediately()
    }

    // In-flight work belongs to the request. Cache entries belong to the file
    // that decoded successfully, which can be the other half of a MediaPair.
    private nonisolated struct ImageRequest: Sendable {
        enum Kind { case thumbnail, preview }

        let item: MediaItem
        let source: PreviewSource
        let maxPixelSize: Int
        let kind: Kind

        func cacheKey(for result: PreviewExtractionResult? = nil) -> String {
            let actual: PreviewSource
            if item.isMediaPair {
                actual = result?.fallbackSource ?? source
            } else if item.isStandaloneJPEG && source == .automatic {
                actual = .automatic
            } else {
                actual = .preferRaster
            }
            let file = item.preferredFile(for: actual)
            // A camera preview may come from either member of a pair or from a
            // standalone JPEG's MPF HD entry. It must never satisfy an explicit
            // RAW or Raster request.
            let cameraVersion = kind == .thumbnail ? "camera-v2" : "camera-v1"
            if actual == .automatic, let pair = item.mediaPair {
                return "\(pair.rawFile.id)#\(pair.rasterFile.id)#\(kind)#\(cameraVersion)#\(maxPixelSize)"
            }
            if actual == .automatic, item.isStandaloneJPEG {
                return "\(file.id)#\(kind)#\(cameraVersion)#\(maxPixelSize)"
            }
            let pair = item.isMediaPair ? "#pair-v2" : ""
            // Old paired, DNG, and standalone JPEG previews may contain only the EXIF thumbnail.
            // Bump thumbnails so cached letterboxed EXIF thumbnails (e.g. Sony 160x120) are regenerated.
            let version = item.supportsAdaptivePreview ? "v4" : "v3"
            let qualifier = kind == .preview ? "#preview#\(version)" : "#thumb-v2"
            return "\(file.id)\(pair)\(qualifier)#\(actual.rawValue)#\(maxPixelSize)"
        }
    }

    nonisolated func thumbnailCacheKey(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) -> String {
        ImageRequest(item: item, source: previewSource, maxPixelSize: maxPixelSize, kind: .thumbnail).cacheKey()
    }

    nonisolated func previewCacheKey(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) -> String {
        ImageRequest(item: item, source: previewSource, maxPixelSize: maxPixelSize, kind: .preview).cacheKey()
    }

    nonisolated func fullRAWCacheKey(for item: MediaItem) -> String {
        let rawFile = item.mediaPair?.rawFile ?? item.primaryFile
        return "\(rawFile.id)#fullraw#native-v3#preferRAW"
    }

    func isThumbnailCached(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> Bool {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        return await cache.contains(key: key)
    }

    func inMemoryThumbnailImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) -> CGImage? {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        return decodedCache.image(forKey: key)
    }

    func inMemoryPreviewImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) -> CGImage? {
        let key = previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        return decodedCache.image(forKey: key)
    }

    func inMemoryFullRAWImage(for item: MediaItem) -> CGImage? {
        let key = fullRAWCacheKey(for: item)
        return decodedCache.image(forKey: key)
    }

    func cachedThumbnailImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> CGImage? {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let inMemory = decodedCache.image(forKey: key) {
            return inMemory
        }
        guard let cachedData = await cache.readData(forKey: key) else {
            return nil
        }
        return await decodedCache.decodeAndCache(data: cachedData, forKey: key, maxPixelSize: maxPixelSize)
    }

    func cachedPreviewImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) async -> CGImage? {
        let key = previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let inMemory = decodedCache.image(forKey: key) {
            return inMemory
        }
        guard let cachedData = await cache.readData(forKey: key) else {
            return nil
        }
        return await decodedCache.decodeAndCache(data: cachedData, forKey: key, maxPixelSize: maxPixelSize)
    }

    @concurrent
    private nonisolated static func readFullRAW(
        key: String, disk: MediaCache, decoded: DecodedImageCache
    ) async throws -> DecodedImageCache.DisplayImage? {
        if let image = decoded.image(forKey: key) { return decoded.holdForDisplay(image) }
        guard let data = await disk.readData(forKey: key), !Task.isCancelled else { return nil }
        return try await ImageDecoderActor.shared.decodeCachedFullRAW(data, cache: decoded)
    }

    func cachedFullRAWImage(for item: MediaItem) async -> CGImage? {
        let key = fullRAWCacheKey(for: item)
        return try? await fullRAWLimiter.withPermitIfNotCancelled { [cache, decodedCache] in
            guard let bitmap = try await Self.readFullRAW(key: key, disk: cache, decoded: decodedCache),
                  !Task.isCancelled else { return nil }
            decodedCache.setImage(bitmap.image, forKey: key)
            return bitmap.image
        }
    }

    private func persistExtractedDataAsync(data: Data, forKey key: String, pixelWidth: Int? = nil, pixelHeight: Int? = nil) {
        let diskCache = self.cache
        let limiter = self.persistenceLimiter
        if let existing = activePersistenceTasks.removeValue(forKey: key) {
            existing.task.cancel()
            persistenceOrder.removeAll { $0 == key }
        }
        while activePersistenceTasks.count >= Self.maxPendingPersistenceTasks, !persistenceOrder.isEmpty {
            let evictedKey = persistenceOrder.removeFirst()
            activePersistenceTasks.removeValue(forKey: evictedKey)?.task.cancel()
        }

        let token = UUID()
        let task = Task.detached(priority: .userInitiated) { [weak self, diskCache, limiter, key, data, pixelWidth, pixelHeight, token] in
            var latestMetrics: (totalBytes: Int64, limitBytes: Int64, count: Int)?
            if !Task.isCancelled {
                await limiter.withPermitIfNotCancelled {
                    guard !Task.isCancelled else { return }
                    await diskCache.storeData(data, forKey: key, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
                }
                if !Task.isCancelled {
                    latestMetrics = await diskCache.metrics()
                }
            }
            await MainActor.run { [weak self, latestMetrics] in
                guard let self else { return }
                if let latestMetrics {
                    self.totalCachedBytes = latestMetrics.totalBytes
                    self.cacheSizeLimitBytes = latestMetrics.limitBytes
                }
                if self.activePersistenceTasks[key]?.token == token {
                    self.activePersistenceTasks.removeValue(forKey: key)
                    self.persistenceOrder.removeAll { $0 == key }
                }
            }
        }
        activePersistenceTasks[key] = PersistenceTaskEntry(token: token, task: task)
        persistenceOrder.append(key)
    }

    private func queuedThumbnail(for request: ImageRequest, key: String) async -> PreviewExtractionResult? {
        guard !Task.isCancelled else { return nil }
        let allowFallback = allowsRawFullDecodeFallback
        let index = allowFallback ? nil : cameraIndex
        let diskCache = cache
        let maxPixelSize = request.maxPixelSize
        let previewKey = storageVolumeProfile == .networkShare && maxPixelSize <= Self.filmstripPreviewSize
            ? previewCacheKey(for: request.item, previewSource: request.source)
            : nil

        return await thumbnailQueue.enqueue(id: key) { [decodedCache] in
            guard !Task.isCancelled else { return nil }
            // A filmstrip visit can populate the preview before the grid ever
            // requests a thumbnail. Keep this work inside the grid worker limit.
            if let previewKey {
                let thumbnail: CGImage?
                if let preview = decodedCache.image(forKey: previewKey) {
                    thumbnail = MetalDownsampler.downsample(cgImage: preview, maxPixelSize: maxPixelSize)
                } else if let bytes = await diskCache.readData(forKey: previewKey) {
                    thumbnail = await ImageDecoderActor.shared.decode(from: bytes, maxPixelSize: maxPixelSize)
                } else {
                    thumbnail = nil
                }
                guard !Task.isCancelled else { return nil }
                if let thumbnail, let data = PreviewLoader.encodeToJPEG(cgImage: thumbnail) {
                    return PreviewExtractionResult(image: thumbnail, jpegData: data, strategy: .cachedPreview)
                }
            }
            let result = await PreviewLoader.extractThumbnail(
                for: request.item,
                previewSource: request.source,
                cameraIndex: index,
                maxPixelSize: maxPixelSize,
                cache: decodedCache,
                allowFullDecodeFallback: allowFallback,
                useHeavyDecodeLimiter: true
            )
            if let previewKey, let embedded = result?.embedded, result?.fallbackSource == nil,
               maxPixelSize <= EmbeddedJPEG.gridEdge, !Task.isCancelled {
                let key = embedded.cacheKey(for: previewKey)
                // Only re-encode when orientation lives in the outer container.
                let bytes: Data?
                if let orientation = embedded.orientation, orientation != .up {
                    bytes = await ImageDecoderActor.shared.decodeCameraJPEG(
                        embedded.data, limit: Self.filmstripPreviewSize, orientation: orientation
                    )?.jpegData
                } else {
                    bytes = embedded.data
                }
                if let bytes, !Task.isCancelled { await diskCache.storeData(bytes, forKey: key) }
            }
            return result
        }
    }

    func loadThumbnailImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> CGImage? {
        let request = ImageRequest(item: item, source: previewSource, maxPixelSize: maxPixelSize, kind: .thumbnail)
        let key = request.cacheKey()
        if let inMemory = decodedCache.image(forKey: key) {
            return inMemory
        }
        if let cachedData = await cache.readData(forKey: key),
           let decoded = await decodedCache.decodeAndCache(data: cachedData, forKey: key, maxPixelSize: maxPixelSize) {
            return decoded
        }
        let extracted = await queuedThumbnail(for: request, key: key)
        guard let extracted, !Task.isCancelled else {
            return nil
        }
        let storageKey = request.cacheKey(for: extracted)
        let finalImage = await decodedCache.resolveAndCacheImage(from: extracted, forKey: storageKey, maxPixelSize: maxPixelSize)
        persistExtractedDataAsync(
            data: extracted.jpegData, forKey: storageKey, pixelWidth: finalImage?.width, pixelHeight: finalImage?.height
        )
        return finalImage
    }

    func loadThumbnailData(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> Data? {
        let request = ImageRequest(item: item, source: previewSource, maxPixelSize: maxPixelSize, kind: .thumbnail)
        let key = request.cacheKey()
        if let cached = await cache.readData(forKey: key) {
            return cached
        }
        let extracted = await queuedThumbnail(for: request, key: key)
        guard let extracted, !Task.isCancelled else {
            return nil
        }
        let storageKey = request.cacheKey(for: extracted)
        let finalImage = await decodedCache.resolveAndCacheImage(from: extracted, forKey: storageKey, maxPixelSize: maxPixelSize)
        await cache.storeData(extracted.jpegData, forKey: storageKey, pixelWidth: finalImage?.width, pixelHeight: finalImage?.height)
        await syncCacheMetrics()
        return extracted.jpegData
    }

    private enum InFlightLoadKind: Sendable {
        case preview
        case fullRAW
    }

    private func inFlightMap(for kind: InFlightLoadKind) -> [String: InFlightPreviewEntry] {
        switch kind {
        case .preview: return inFlightPreviewTasks
        case .fullRAW: return inFlightFullRAWTasks
        }
    }

    private func setInFlightMap(_ map: [String: InFlightPreviewEntry], for kind: InFlightLoadKind) {
        switch kind {
        case .preview: inFlightPreviewTasks = map
        case .fullRAW: inFlightFullRAWTasks = map
        }
    }

    private func cancelWaiter(
        in kind: InFlightLoadKind,
        forKey key: String,
        token: UUID,
        waiterID: UUID
    ) {
        var map = inFlightMap(for: kind)
        guard var entry = map[key], entry.token == token else { return }
        if let continuation = entry.waiters.removeValue(forKey: waiterID) {
            continuation.resume(returning: nil)
        }
        if entry.waiters.isEmpty {
            map.removeValue(forKey: key)
            setInFlightMap(map, for: kind)
            entry.task.cancel()
        } else {
            map[key] = entry
            setInFlightMap(map, for: kind)
        }
    }

    private func completeInFlight(
        in kind: InFlightLoadKind,
        forKey key: String,
        token: UUID,
        result: ImageResult?
    ) {
        var map = inFlightMap(for: kind)
        guard let entry = map.removeValue(forKey: key), entry.token == token else { return }
        setInFlightMap(map, for: kind)
        for (_, continuation) in entry.waiters {
            continuation.resume(returning: result)
        }
    }

    private func awaitDeduplicatedLoad(
        in kind: InFlightLoadKind,
        forKey key: String,
        makeTask: (_ token: UUID) -> Task<Void, Never>
    ) async -> ImageResult? {
        if let inMemory = decodedCache.image(forKey: key) {
            return .success(decodedCache.holdForDisplay(inMemory))
        }
        guard !Task.isCancelled else { return nil }
        let waiterID = UUID()
        let entryToken: UUID
        var map = inFlightMap(for: kind)
        if let existing = map[key] {
            entryToken = existing.token
        } else {
            let token = UUID()
            let task = makeTask(token)
            map[key] = InFlightPreviewEntry(token: token, task: task, waiters: [:])
            setInFlightMap(map, for: kind)
            entryToken = token
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ImageResult?, Never>) in
                var currentMap = self.inFlightMap(for: kind)
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    if let entry = currentMap[key], entry.token == entryToken, entry.waiters.isEmpty {
                        currentMap.removeValue(forKey: key)
                        self.setInFlightMap(currentMap, for: kind)
                        entry.task.cancel()
                    }
                    return
                }
                guard var entry = currentMap[key], entry.token == entryToken else {
                    continuation.resume(returning: decodedCache.image(forKey: key).map { .success(decodedCache.holdForDisplay($0)) })
                    return
                }
                entry.waiters[waiterID] = continuation
                currentMap[key] = entry
                self.setInFlightMap(currentMap, for: kind)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(in: kind, forKey: key, token: entryToken, waiterID: waiterID)
            }
        }
    }

    /// Temporary images never satisfy the final preview cache key.
    func intermediatePreview(for item: MediaItem, previewSource: PreviewSource) async -> CGImage? {
        guard storageVolumeProfile == .networkShare, item.supportsAdaptivePreview, !Task.isCancelled else { return nil }
        if previewSource == .automatic, let url = item.cameraJPEGFile?.url {
            guard cacheOnlyPrefetch else { return nil }
            return await heavyDecodeLimiter.withPermitIfNotCancelled { [cameraIndex] in
                guard let header = await cameraIndex.header(for: item), !Task.isCancelled else { return nil }
                return await header.temporaryImage(url)
            }
        }
        let key = EmbeddedJPEG.intermediateKey(for: previewCacheKey(for: item, previewSource: previewSource))
        guard let bytes = await cache.readData(forKey: key), !Task.isCancelled else { return nil }
        return await ImageDecoderActor.shared.decode(from: bytes, maxPixelSize: 1280)
    }

    func prefetchPreview(for item: MediaItem, previewSource: PreviewSource) async {
        // A blocking read already in progress cannot yield the only SMB permit.
        // Warm from disk on slow shares. Even fast LANs should not prefetch
        // whole JPEGs when the user explicitly selects Raster.
        if cacheOnlyPrefetch || (storageVolumeProfile == .networkShare && item.cameraJPEGFile != nil && previewSource == .preferRaster) {
            _ = await cachedPreviewImage(for: item, previewSource: previewSource)
            return
        }
        _ = await loadPreviewImage(for: item, previewSource: previewSource)
    }

    func loadPreviewImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) async -> CGImage? {
        let request = ImageRequest(item: item, source: previewSource, maxPixelSize: maxPixelSize, kind: .preview)
        let key = request.cacheKey()
        let diskCache = self.cache
        let decodedCache = self.decodedCache
        let limiter = self.heavyDecodeLimiter
        let allowFallback = self.allowsRawFullDecodeFallback
        let index = allowFallback ? nil : cameraIndex
        let result = await awaitDeduplicatedLoad(in: .preview, forKey: key) { token in
            Task.detached(priority: .userInitiated) { [weak self, diskCache, limiter, request, key, allowFallback, token] in
                var finalImage: CGImage? = decodedCache.image(forKey: key)
                if finalImage == nil, !Task.isCancelled, let cachedData = await diskCache.readData(forKey: key) {
                    finalImage = await decodedCache.decodeAndCache(data: cachedData, forKey: key, maxPixelSize: request.maxPixelSize)
                }
                if finalImage == nil, !Task.isCancelled {
                    let extracted = await limiter.withPermitIfNotCancelled { () -> PreviewExtractionResult? in
                        guard !Task.isCancelled else { return nil }
                        // Post-permit RAM cache re-check avoids duplicate SMB downloads
                        if let inMemory = decodedCache.image(forKey: key) {
                            return PreviewExtractionResult(image: inMemory, jpegData: Data(), strategy: .embeddedPreview)
                        }
                        // Pass useHeavyDecodeLimiter: false because we already hold the permit
                        return await PreviewLoader.extractThumbnail(
                            for: request.item,
                            previewSource: request.source,
                            cameraIndex: index,
                            maxPixelSize: request.maxPixelSize,
                            cache: decodedCache,
                            allowFullDecodeFallback: allowFallback,
                            useHeavyDecodeLimiter: false
                        )
                    }
                    if let extracted, !Task.isCancelled {
                        let storageKey = request.cacheKey(for: extracted)
                        finalImage = await decodedCache.resolveAndCacheImage(
                            from: extracted, forKey: storageKey, maxPixelSize: request.maxPixelSize
                        )
                        if !extracted.jpegData.isEmpty {
                            let width = finalImage?.width
                            let height = finalImage?.height
                            await MainActor.run { [weak self] in
                                self?.persistExtractedDataAsync(data: extracted.jpegData, forKey: storageKey, pixelWidth: width, pixelHeight: height)
                            }
                        }
                    }
                }
                let delivered = finalImage.map { ImageResult.success(decodedCache.holdForDisplay($0)) }
                await self?.completeInFlight(
                    in: .preview, forKey: key, token: token, result: Task.isCancelled ? nil : delivered
                )
            }
        }
        return try? result?.get().image
    }

    func loadPreviewImageData(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) async -> Data? {
        let request = ImageRequest(item: item, source: previewSource, maxPixelSize: maxPixelSize, kind: .preview)
        let key = request.cacheKey()
        if let cached = await cache.readData(forKey: key) {
            return cached
        }
        guard !Task.isCancelled else { return nil }
        let allowFallback = allowsRawFullDecodeFallback
        let index = allowFallback ? nil : cameraIndex
        let extracted = await self.heavyDecodeLimiter.withPermitIfNotCancelled { [decodedCache] () -> PreviewExtractionResult? in
            guard !Task.isCancelled else { return nil }
            // Pass useHeavyDecodeLimiter: false because we already hold the permit
            return await PreviewLoader.extractThumbnail(
                for: item,
                previewSource: previewSource,
                cameraIndex: index,
                maxPixelSize: maxPixelSize,
                cache: decodedCache,
                allowFullDecodeFallback: allowFallback,
                useHeavyDecodeLimiter: false
            )
        }
        guard let extracted, !Task.isCancelled else {
            return nil
        }
        let storageKey = request.cacheKey(for: extracted)
        _ = await decodedCache.resolveAndCacheImage(from: extracted, forKey: storageKey, maxPixelSize: maxPixelSize)
        await cache.storeData(extracted.jpegData, forKey: storageKey)
        await syncCacheMetrics()
        return extracted.jpegData
    }

    func loadFullRAW(for item: MediaItem) async -> CGImage? {
        try? await fullRAWResult(for: item)?.get().image
    }

    func fullRAWResult(for item: MediaItem) async -> ImageResult? {
        let key = fullRAWCacheKey(for: item)
        let rawFile = item.mediaPair?.rawFile ?? item.primaryFile
        let diskCache = cache
        let decoded = decodedCache
        let rawLimiter = fullRAWLimiter
        let heavyLimiter = heavyDecodeLimiter
        return await awaitDeduplicatedLoad(in: .fullRAW, forKey: key) { token in
            Task { @concurrent [weak self] in
                let result: ImageResult?
                do {
                    let loaded = try await rawLimiter.withPermitIfNotCancelled { () -> PreviewLoader.FullRAW? in
                        if let bitmap = try await Self.readFullRAW(key: key, disk: diskCache, decoded: decoded) {
                            return PreviewLoader.FullRAW(bitmap: bitmap, data: nil)
                        }
                        return try await heavyLimiter.withPermitIfNotCancelled {
                            try await PreviewLoader.extractFullRAWAsync(from: rawFile.url, cache: decoded)
                        }
                    }
                    if let loaded, !Task.isCancelled {
                        decoded.setImage(loaded.image, forKey: key)
                        if let data = loaded.data {
                            await self?.persistExtractedDataAsync(
                                data: data, forKey: key, pixelWidth: loaded.image.width, pixelHeight: loaded.image.height
                            )
                        }
                        result = .success(loaded.bitmap)
                    } else {
                        result = .failure(.unavailable)
                    }
                } catch {
                    result = .failure(error as? FullRAWFailure ?? .unavailable)
                }
                await self?.completeInFlight(in: .fullRAW, forKey: key, token: token, result: Task.isCancelled ? nil : result)
            }
        }
    }

    func cancelThumbnail(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        activePersistenceTasks.removeValue(forKey: key)?.task.cancel()
        persistenceOrder.removeAll { $0 == key }
        let queue = thumbnailQueue
        Task {
            await queue.cancel(id: key)
        }
    }

    func cancelThumbnailImmediately(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        activePersistenceTasks.removeValue(forKey: key)?.task.cancel()
        persistenceOrder.removeAll { $0 == key }
        await thumbnailQueue.cancel(id: key)
    }
}

private extension DecodedImageCache {
    func decodeAndCache(data: Data, forKey key: String, maxPixelSize: Int?) async -> CGImage? {
        guard let image = await ImageDecoderActor.shared.decode(from: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        setImage(image, forKey: key)
        return image
    }

    func resolveAndCacheImage(from extracted: PreviewExtractionResult, forKey key: String, maxPixelSize: Int) async -> CGImage? {
        if let img = extracted.image {
            setImage(img, forKey: key)
            return img
        }
        return await decodeAndCache(data: extracted.jpegData, forKey: key, maxPixelSize: maxPixelSize)
    }
}
