import CoreGraphics
import Foundation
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
    @ObservationIgnored
    let thumbnailQueue: ThumbnailQueueActor
    @ObservationIgnored
    let heavyDecodeLimiter: HeavyDecodeLimiter
    @ObservationIgnored
    private var activePersistenceTasks: [String: Task<Void, Never>] = [:]

    private struct InFlightPreviewEntry {
        let token: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>]
    }

    @ObservationIgnored
    private var inFlightPreviewTasks: [String: InFlightPreviewEntry] = [:]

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
        heavyDecodeLimiter: HeavyDecodeLimiter = HeavyDecodeLimiter.shared
    ) {
        let cache = MediaCache(cacheDirectoryURL: cacheDirectoryURL, initialLimitBytes: initialLimitBytes)
        self.cache = cache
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
        let thumbWorkers = profile.effectiveThumbnailWorkers(isHighSpeedLAN: isHighSpeedLAN)
        let heavyPermits = profile.effectiveHeavyDecodes(isHighSpeedLAN: isHighSpeedLAN)
        await thumbnailQueue.setMaxConcurrentWorkers(thumbWorkers)
        await heavyDecodeLimiter.setMaxConcurrent(heavyPermits)
    }

    func clearCache() async {
        DecodedImageCache.shared.clear()
        await cache.clear()
        self.totalCachedBytes = 0
    }

    func flushIndexImmediately() async {
        await cache.flushIndexImmediately()
    }

    nonisolated func thumbnailCacheKey(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) -> String {
        let file = item.preferredFile(for: previewSource)
        return "\(file.id)#\(previewSource.rawValue)#\(maxPixelSize)"
    }

    nonisolated func previewCacheKey(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 2048) -> String {
        let file = item.preferredFile(for: previewSource)
        return "\(file.id)#preview#\(previewSource.rawValue)#\(maxPixelSize)"
    }

    nonisolated func fullRAWCacheKey(for item: MediaItem) -> String {
        let rawFile = item.mediaPair?.rawFile ?? item.primaryFile
        return "\(rawFile.id)#fullraw#preferRAW"
    }

    func isThumbnailCached(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> Bool {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        return await cache.contains(key: key)
    }

    func inMemoryThumbnailImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) -> CGImage? {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        return DecodedImageCache.shared.image(forKey: key)
    }

    func inMemoryPreviewImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 2048) -> CGImage? {
        let key = previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        return DecodedImageCache.shared.image(forKey: key)
    }

    func inMemoryFullRAWImage(for item: MediaItem) -> CGImage? {
        let key = fullRAWCacheKey(for: item)
        return DecodedImageCache.shared.image(forKey: key)
    }

    func cachedThumbnailImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> CGImage? {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        guard let cachedData = await cache.readData(forKey: key) else {
            return nil
        }
        return await decodeAndCache(data: cachedData, forKey: key)
    }

    func cachedPreviewImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 2048) async -> CGImage? {
        let key = previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        guard let cachedData = await cache.readData(forKey: key) else {
            return nil
        }
        return await decodeAndCache(data: cachedData, forKey: key)
    }

    func cachedFullRAWImage(for item: MediaItem) async -> CGImage? {
        let key = fullRAWCacheKey(for: item)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        guard let cachedData = await cache.readData(forKey: key) else {
            return nil
        }
        return await decodeAndCache(data: cachedData, forKey: key)
    }

    private func decodeAndCache(data: Data, forKey key: String) async -> CGImage? {
        guard let image = await ImageDecoderActor.shared.decode(from: data) else {
            return nil
        }
        DecodedImageCache.shared.setImage(image, forKey: key)
        return image
    }

    private func resolveAndCacheImage(from extracted: PreviewExtractionResult, forKey key: String) async -> CGImage? {
        if let img = extracted.image {
            DecodedImageCache.shared.setImage(img, forKey: key)
            return img
        }
        return await decodeAndCache(data: extracted.jpegData, forKey: key)
    }

    private func persistExtractedDataAsync(data: Data, forKey key: String, pixelWidth: Int? = nil, pixelHeight: Int? = nil) {
        let diskCache = self.cache
        activePersistenceTasks[key]?.cancel()
        let task = Task.detached(priority: .userInitiated) { [weak self, diskCache, key, data, pixelWidth, pixelHeight] in
            guard !Task.isCancelled else { return }
            await diskCache.storeData(data, forKey: key, pixelWidth: pixelWidth, pixelHeight: pixelHeight)
            guard !Task.isCancelled else { return }
            let metrics = await diskCache.metrics()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.totalCachedBytes = metrics.totalBytes
                self.cacheSizeLimitBytes = metrics.limitBytes
                self.activePersistenceTasks.removeValue(forKey: key)
            }
        }
        activePersistenceTasks[key] = task
    }

    func loadThumbnailImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> CGImage? {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        if let cachedData = await cache.readData(forKey: key),
           let decoded = await decodeAndCache(data: cachedData, forKey: key) {
            return decoded
        }
        guard !Task.isCancelled else { return nil }
        let queue = thumbnailQueue
        let allowFallback = allowsRawFullDecodeFallback
        let extracted = await queue.enqueue(id: key) { () -> PreviewExtractionResult? in
            guard !Task.isCancelled else { return nil }
            return await PreviewLoader.extractThumbnail(
                for: item,
                previewSource: previewSource,
                maxPixelSize: maxPixelSize,
                allowFullDecodeFallback: allowFallback,
                useHeavyDecodeLimiter: true
            )
        }
        guard let extracted, !Task.isCancelled else {
            return nil
        }
        let finalImage = await resolveAndCacheImage(from: extracted, forKey: key)
        if let finalImage {
            persistExtractedDataAsync(data: extracted.jpegData, forKey: key, pixelWidth: finalImage.width, pixelHeight: finalImage.height)
        } else {
            persistExtractedDataAsync(data: extracted.jpegData, forKey: key)
        }
        return finalImage
    }

    func loadThumbnailData(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> Data? {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let cached = await cache.readData(forKey: key) {
            return cached
        }
        guard !Task.isCancelled else { return nil }
        let queue = thumbnailQueue
        let allowFallback = allowsRawFullDecodeFallback
        let extracted = await queue.enqueue(id: key) { () -> PreviewExtractionResult? in
            guard !Task.isCancelled else { return nil }
            return await PreviewLoader.extractThumbnail(
                for: item,
                previewSource: previewSource,
                maxPixelSize: maxPixelSize,
                allowFullDecodeFallback: allowFallback,
                useHeavyDecodeLimiter: true
            )
        }
        guard let extracted, !Task.isCancelled else {
            return nil
        }
        let finalImage = await resolveAndCacheImage(from: extracted, forKey: key)
        await cache.storeData(extracted.jpegData, forKey: key, pixelWidth: finalImage?.width, pixelHeight: finalImage?.height)
        await syncCacheMetrics()
        return extracted.jpegData
    }

    private func cancelPreviewWaiter(forKey key: String, token: UUID, waiterID: UUID) {
        guard var entry = inFlightPreviewTasks[key], entry.token == token else { return }
        if let continuation = entry.waiters.removeValue(forKey: waiterID) {
            continuation.resume(returning: nil)
        }
        if entry.waiters.isEmpty {
            inFlightPreviewTasks.removeValue(forKey: key)
            entry.task.cancel()
        } else {
            inFlightPreviewTasks[key] = entry
        }
    }

    private func completeInFlightPreview(forKey key: String, token: UUID, image: CGImage?) {
        guard let entry = inFlightPreviewTasks[key], entry.token == token else { return }
        inFlightPreviewTasks.removeValue(forKey: key)
        for (_, continuation) in entry.waiters {
            continuation.resume(returning: image)
        }
    }

    func loadPreviewImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 2048) async -> CGImage? {
        let key = previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        guard !Task.isCancelled else { return nil }
        let waiterID = UUID()
        let entryToken: UUID
        if let existing = inFlightPreviewTasks[key] {
            entryToken = existing.token
        } else {
            let token = UUID()
            let diskCache = self.cache
            let limiter = self.heavyDecodeLimiter
            let allowFallback = self.allowsRawFullDecodeFallback
            let task = Task.detached(priority: .userInitiated) { [weak self, diskCache, limiter, item, previewSource, maxPixelSize, key, allowFallback, token] in
                var finalImage: CGImage? = DecodedImageCache.shared.image(forKey: key)
                if finalImage == nil, !Task.isCancelled {
                    if let cachedData = await diskCache.readData(forKey: key) {
                        if let decoded = await ImageDecoderActor.shared.decode(from: cachedData) {
                            DecodedImageCache.shared.setImage(decoded, forKey: key)
                            finalImage = decoded
                        }
                    }
                }
                if finalImage == nil, !Task.isCancelled {
                    let extracted = await limiter.withPermitIfNotCancelled { () -> PreviewExtractionResult? in
                        guard !Task.isCancelled else { return nil }
                        // Post-permit RAM cache re-check avoids duplicate SMB downloads
                        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
                            return PreviewExtractionResult(image: inMemory, jpegData: Data(), strategy: .embeddedPreview)
                        }
                        // Pass useHeavyDecodeLimiter: false because we already hold the permit
                        return await PreviewLoader.extractThumbnail(
                            for: item,
                            previewSource: previewSource,
                            maxPixelSize: maxPixelSize,
                            allowFullDecodeFallback: allowFallback,
                            useHeavyDecodeLimiter: false
                        )
                    }
                    if let extracted, !Task.isCancelled {
                        if let img = extracted.image {
                            DecodedImageCache.shared.setImage(img, forKey: key)
                            finalImage = img
                        } else if let decoded = await ImageDecoderActor.shared.decode(from: extracted.jpegData) {
                            DecodedImageCache.shared.setImage(decoded, forKey: key)
                            finalImage = decoded
                        }
                        if !extracted.jpegData.isEmpty {
                            await MainActor.run { [weak self] in
                                self?.persistExtractedDataAsync(data: extracted.jpegData, forKey: key)
                            }
                        }
                    }
                }
                let delivered = Task.isCancelled ? nil : finalImage
                await MainActor.run { [weak self] in
                    self?.completeInFlightPreview(forKey: key, token: token, image: delivered)
                }
            }
            inFlightPreviewTasks[key] = InFlightPreviewEntry(token: token, task: task, waiters: [:])
            entryToken = token
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    if let entry = self.inFlightPreviewTasks[key], entry.token == entryToken, entry.waiters.isEmpty {
                        self.inFlightPreviewTasks.removeValue(forKey: key)
                        entry.task.cancel()
                    }
                    return
                }
                guard var entry = self.inFlightPreviewTasks[key], entry.token == entryToken else {
                    continuation.resume(returning: DecodedImageCache.shared.image(forKey: key))
                    return
                }
                entry.waiters[waiterID] = continuation
                self.inFlightPreviewTasks[key] = entry
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelPreviewWaiter(forKey: key, token: entryToken, waiterID: waiterID)
            }
        }
    }

    func loadPreviewImageData(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 2048) async -> Data? {
        let key = previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let cached = await cache.readData(forKey: key) {
            return cached
        }
        guard !Task.isCancelled else { return nil }
        let allowFallback = allowsRawFullDecodeFallback
        let extracted = await self.heavyDecodeLimiter.withPermitIfNotCancelled { () -> PreviewExtractionResult? in
            guard !Task.isCancelled else { return nil }
            // Pass useHeavyDecodeLimiter: false because we already hold the permit
            return await PreviewLoader.extractThumbnail(
                for: item,
                previewSource: previewSource,
                maxPixelSize: maxPixelSize,
                allowFullDecodeFallback: allowFallback,
                useHeavyDecodeLimiter: false
            )
        }
        guard let extracted, !Task.isCancelled else {
            return nil
        }
        _ = await resolveAndCacheImage(from: extracted, forKey: key)
        await cache.storeData(extracted.jpegData, forKey: key)
        await syncCacheMetrics()
        return extracted.jpegData
    }

    func loadFullRAW(for item: MediaItem) async -> CGImage? {
        let key = fullRAWCacheKey(for: item)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        if let cachedData = await cache.readData(forKey: key),
           let decoded = await decodeAndCache(data: cachedData, forKey: key) {
            return decoded
        }
        guard !Task.isCancelled else { return nil }
        let rawFile = item.mediaPair?.rawFile ?? item.primaryFile
        let result = await self.heavyDecodeLimiter.withPermitIfNotCancelled { () -> (image: CGImage, data: Data)? in
            guard !Task.isCancelled else { return nil }
            return await PreviewLoader.extractFullRAWAsync(from: rawFile.url)
        }
        guard let result, !Task.isCancelled else { return nil }
        DecodedImageCache.shared.setImage(result.image, forKey: key)
        persistExtractedDataAsync(data: result.data, forKey: key)
        return result.image
    }

    func cancelThumbnail(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        activePersistenceTasks[key]?.cancel()
        activePersistenceTasks.removeValue(forKey: key)
        let queue = thumbnailQueue
        Task {
            await queue.cancel(id: key)
        }
    }

    func cancelThumbnailImmediately(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        activePersistenceTasks[key]?.cancel()
        activePersistenceTasks.removeValue(forKey: key)
        await thumbnailQueue.cancel(id: key)
    }
}
