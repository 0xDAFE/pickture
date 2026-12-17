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
    @ObservationIgnored
    let thumbnailQueue: ThumbnailQueueActor
    @ObservationIgnored
    let heavyDecodeLimiter: HeavyDecodeLimiter
    private struct PersistenceTaskEntry {
        let token: UUID
        let task: Task<Void, Never>
    }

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

    private struct InFlightPreviewEntry {
        let token: UUID
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<CGImage?, Never>]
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

    @MainActor
    public func cancelAll() {
        _ = cancelAllInFlightAndPersistenceTasks()
        let queue = thumbnailQueue
        Task {
            await queue.cancelAll()
        }
    }

    private func cancelAllInFlightAndPersistenceTasks() -> [Task<Void, Never>] {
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
        DecodedImageCache.shared.clear()
        MetalDownsampler.clearCaches()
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
        return await decodeAndCache(data: cachedData, forKey: key, maxPixelSize: maxPixelSize)
    }

    func cachedPreviewImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 2048) async -> CGImage? {
        let key = previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        guard let cachedData = await cache.readData(forKey: key) else {
            return nil
        }
        return await decodeAndCache(data: cachedData, forKey: key, maxPixelSize: maxPixelSize)
    }

    func cachedFullRAWImage(for item: MediaItem) async -> CGImage? {
        let key = fullRAWCacheKey(for: item)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        guard let cachedData = await cache.readData(forKey: key) else {
            return nil
        }
        return await decodeAndCache(data: cachedData, forKey: key, maxPixelSize: nil)
    }

    private func decodeAndCache(data: Data, forKey key: String, maxPixelSize: Int?) async -> CGImage? {
        guard let image = await ImageDecoderActor.shared.decode(from: data, maxPixelSize: maxPixelSize) else {
            return nil
        }
        DecodedImageCache.shared.setImage(image, forKey: key)
        return image
    }

    private func resolveAndCacheImage(from extracted: PreviewExtractionResult, forKey key: String, maxPixelSize: Int) async -> CGImage? {
        if let img = extracted.image {
            DecodedImageCache.shared.setImage(img, forKey: key)
            return img
        }
        return await decodeAndCache(data: extracted.jpegData, forKey: key, maxPixelSize: maxPixelSize)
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

    private func queuedThumbnail(
        for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int, key: String
    ) async -> PreviewExtractionResult? {
        guard !Task.isCancelled else { return nil }
        let allowFallback = allowsRawFullDecodeFallback
        let diskCache = cache
        let previewKey = storageVolumeProfile == .networkShare && maxPixelSize <= 2048
            ? previewCacheKey(for: item, previewSource: previewSource)
            : nil

        return await thumbnailQueue.enqueue(id: key) {
            guard !Task.isCancelled else { return nil }
            // A filmstrip visit can populate the preview before the grid ever
            // requests a thumbnail. Keep this work inside the grid worker limit.
            if let previewKey {
                let thumbnail: CGImage?
                if let preview = DecodedImageCache.shared.image(forKey: previewKey) {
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
            return await PreviewLoader.extractThumbnail(
                for: item,
                previewSource: previewSource,
                maxPixelSize: maxPixelSize,
                allowFullDecodeFallback: allowFallback,
                useHeavyDecodeLimiter: true
            )
        }
    }

    func loadThumbnailImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 360) async -> CGImage? {
        let key = thumbnailCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
        }
        if let cachedData = await cache.readData(forKey: key),
           let decoded = await decodeAndCache(data: cachedData, forKey: key, maxPixelSize: maxPixelSize) {
            return decoded
        }
        let extracted = await queuedThumbnail(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize, key: key)
        guard let extracted, !Task.isCancelled else {
            return nil
        }
        let finalImage = await resolveAndCacheImage(from: extracted, forKey: key, maxPixelSize: maxPixelSize)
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
        let extracted = await queuedThumbnail(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize, key: key)
        guard let extracted, !Task.isCancelled else {
            return nil
        }
        let finalImage = await resolveAndCacheImage(from: extracted, forKey: key, maxPixelSize: maxPixelSize)
        await cache.storeData(extracted.jpegData, forKey: key, pixelWidth: finalImage?.width, pixelHeight: finalImage?.height)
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
        image: CGImage?
    ) {
        var map = inFlightMap(for: kind)
        guard let entry = map.removeValue(forKey: key), entry.token == token else { return }
        setInFlightMap(map, for: kind)
        for (_, continuation) in entry.waiters {
            continuation.resume(returning: image)
        }
    }

    private func awaitDeduplicatedLoad(
        in kind: InFlightLoadKind,
        forKey key: String,
        makeTask: (_ token: UUID) -> Task<Void, Never>
    ) async -> CGImage? {
        if let inMemory = DecodedImageCache.shared.image(forKey: key) {
            return inMemory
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
            await withCheckedContinuation { (continuation: CheckedContinuation<CGImage?, Never>) in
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
                    continuation.resume(returning: DecodedImageCache.shared.image(forKey: key))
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

    func loadPreviewImage(for item: MediaItem, previewSource: PreviewSource, maxPixelSize: Int = 2048) async -> CGImage? {
        let key = previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
        let diskCache = self.cache
        let limiter = self.heavyDecodeLimiter
        let allowFallback = self.allowsRawFullDecodeFallback
        return await awaitDeduplicatedLoad(in: .preview, forKey: key) { token in
            Task.detached(priority: .userInitiated) { [weak self, diskCache, limiter, item, previewSource, maxPixelSize, key, allowFallback, token] in
                var finalImage: CGImage? = DecodedImageCache.shared.image(forKey: key)
                if finalImage == nil, !Task.isCancelled {
                    if let cachedData = await diskCache.readData(forKey: key) {
                        if let decoded = await ImageDecoderActor.shared.decode(from: cachedData, maxPixelSize: maxPixelSize) {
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
                        } else if let decoded = await ImageDecoderActor.shared.decode(from: extracted.jpegData, maxPixelSize: maxPixelSize) {
                            DecodedImageCache.shared.setImage(decoded, forKey: key)
                            finalImage = decoded
                        }
                        if !extracted.jpegData.isEmpty {
                            let width = finalImage?.width
                            let height = finalImage?.height
                            await MainActor.run { [weak self] in
                                self?.persistExtractedDataAsync(data: extracted.jpegData, forKey: key, pixelWidth: width, pixelHeight: height)
                            }
                        }
                    }
                }
                let delivered = Task.isCancelled ? nil : finalImage
                await MainActor.run { [weak self] in
                    self?.completeInFlight(in: .preview, forKey: key, token: token, image: delivered)
                }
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
        _ = await resolveAndCacheImage(from: extracted, forKey: key, maxPixelSize: maxPixelSize)
        await cache.storeData(extracted.jpegData, forKey: key)
        await syncCacheMetrics()
        return extracted.jpegData
    }

    func loadFullRAW(for item: MediaItem) async -> CGImage? {
        let key = fullRAWCacheKey(for: item)
        let rawFile = item.mediaPair?.rawFile ?? item.primaryFile
        let diskCache = self.cache
        let rawLimiter = self.fullRAWLimiter
        let heavyLimiter = self.heavyDecodeLimiter
        return await awaitDeduplicatedLoad(in: .fullRAW, forKey: key) { token in
            Task.detached(priority: .userInitiated) { [weak self, diskCache, rawLimiter, heavyLimiter, rawFile, key, token] in
                var finalImage: CGImage? = DecodedImageCache.shared.image(forKey: key)
                if finalImage == nil, !Task.isCancelled {
                    if let cachedData = await diskCache.readData(forKey: key),
                       let decoded = await ImageDecoderActor.shared.decode(from: cachedData) {
                        DecodedImageCache.shared.setImage(decoded, forKey: key)
                        finalImage = decoded
                    }
                }
                if finalImage == nil, !Task.isCancelled {
                    let result = await rawLimiter.withPermitIfNotCancelled { () -> (image: CGImage, data: Data)? in
                        guard !Task.isCancelled else { return nil }
                        return await heavyLimiter.withPermitIfNotCancelled { () -> (image: CGImage, data: Data)? in
                            guard !Task.isCancelled else { return nil }
                            if let inMemory = DecodedImageCache.shared.image(forKey: key) {
                                return (image: inMemory, data: Data())
                            }
                            return await PreviewLoader.extractFullRAWAsync(from: rawFile.url)
                        }
                    }
                    if let result, !Task.isCancelled {
                        DecodedImageCache.shared.setImage(result.image, forKey: key)
                        finalImage = result.image
                        if !result.data.isEmpty {
                            await MainActor.run { [weak self] in
                                self?.persistExtractedDataAsync(
                                    data: result.data,
                                    forKey: key,
                                    pixelWidth: result.image.width,
                                    pixelHeight: result.image.height
                                )
                            }
                        }
                    }
                }
                let delivered = Task.isCancelled ? nil : finalImage
                await MainActor.run { [weak self] in
                    self?.completeInFlight(in: .fullRAW, forKey: key, token: token, image: delivered)
                }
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
