import CoreGraphics
import Foundation
import Observation
import os
import OSLog

private actor ExifProgressBatcher {
    private var pending: [(itemID: String, exif: ExifMetadata)] = []
    private var latestCount: Int = 0
    private var lastFlushInstant: ContinuousClock.Instant = .now
    private let batchThreshold: Int
    private let flushInterval: Duration

    init(batchThreshold: Int, flushIntervalNanoseconds: UInt64) {
        self.batchThreshold = max(1, batchThreshold)
        self.flushInterval = .nanoseconds(Int64(min(flushIntervalNanoseconds, UInt64(Int64.max))))
    }

    func append(
        count: Int,
        itemID: String,
        exif: ExifMetadata
    ) -> (batch: [(itemID: String, exif: ExifMetadata)], count: Int)? {
        pending.append((itemID, exif))
        latestCount = count
        let now = ContinuousClock.now
        if pending.count >= batchThreshold || (now - lastFlushInstant) >= flushInterval {
            let drained = pending
            pending.removeAll(keepingCapacity: true)
            lastFlushInstant = now
            return (drained, latestCount)
        }
        return nil
    }

    func drainRemaining() -> (batch: [(itemID: String, exif: ExifMetadata)], count: Int)? {
        guard !pending.isEmpty else { return nil }
        let drained = pending
        pending.removeAll()
        return (drained, latestCount)
    }
}

private nonisolated enum TeardownTaskKey: Hashable, Sendable {
    case navigationIdle
    case prefetchDispatch
    case backgroundExif
    case exifSortDebounce
    case aspectRatioWarmup
}

/// Thread-safe teardown coordinator invoked from `CullingSession.deinit`.
///
/// - Note: Concurrency Safety Invariant: Marked `@unchecked Sendable` because `State` holds
///   weak reference `prefetchCoordinator` alongside Sendable handles, all serialized by
///   `OSAllocatedUnfairLock`.
private nonisolated final class SessionTeardownBox: @unchecked Sendable {
    private struct State: @unchecked Sendable {
        var tasks: [TeardownTaskKey: Task<Void, Never>] = [:]
        var exclusiveOpenTask: Task<Void, Error>?
        var trackedFolderURLs: [URL] = []
        var memoryPressureObserver: MemoryPressureObserver?
        var fullRAWEvictionObserverID: UUID?
        weak var prefetchCoordinator: PrefetchCoordinator?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func setPrefetchCoordinator(_ coordinator: PrefetchCoordinator) {
        state.withLock { $0.prefetchCoordinator = coordinator }
    }

    func setTask(_ task: Task<Void, Never>?, forKey key: TeardownTaskKey) {
        state.withLock { state in
            if let task {
                state.tasks[key] = task
            } else {
                state.tasks.removeValue(forKey: key)
            }
        }
    }

    func setExclusiveOpenTask(_ task: Task<Void, Error>?) {
        state.withLock { $0.exclusiveOpenTask = task }
    }

    func setTrackedFolderURLs(_ urls: [URL?]) {
        let nonNil = urls.compactMap { $0 }
        state.withLock { $0.trackedFolderURLs = nonNil }
    }

    func setMemoryPressureObserver(_ observer: MemoryPressureObserver?) {
        state.withLock { $0.memoryPressureObserver = observer }
    }

    func setFullRAWEvictionObserverID(_ id: UUID?) {
        state.withLock { $0.fullRAWEvictionObserverID = id }
    }

    func teardown(decodedCache: DecodedImageCache) {
        let snapshot = state.withLock { state -> (
            tasks: [Task<Void, Never>],
            openTask: Task<Void, Error>?,
            urls: [URL],
            memoryObserver: MemoryPressureObserver?,
            evictionObserverID: UUID?,
            coordinator: PrefetchCoordinator?
        ) in
            let tasksToCancel = Array(state.tasks.values)
            state.tasks.removeAll()
            let openTask = state.exclusiveOpenTask
            state.exclusiveOpenTask = nil
            let urlsToClear = state.trackedFolderURLs
            state.trackedFolderURLs.removeAll()
            let memoryObserver = state.memoryPressureObserver
            state.memoryPressureObserver = nil
            let evictionObserverID = state.fullRAWEvictionObserverID
            state.fullRAWEvictionObserverID = nil
            let coordinator = state.prefetchCoordinator
            state.prefetchCoordinator = nil
            return (tasksToCancel, openTask, urlsToClear, memoryObserver, evictionObserverID, coordinator)
        }

        snapshot.openTask?.cancel()
        for task in snapshot.tasks {
            task.cancel()
        }
        _ = snapshot.memoryObserver
        if let evictionObserverID = snapshot.evictionObserverID {
            decodedCache.removeFullRAWEvictionObserver(evictionObserverID)
        }
        for url in snapshot.urls {
            DirectoryListingCache.shared.clear(under: url)
        }
        if let coordinator = snapshot.coordinator {
            Task {
                await coordinator.cancelAll()
            }
        }
    }
}

@MainActor
@Observable
final class CullingSession: CullingInteractionTarget {
    @ObservationIgnored
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.pickture", category: "sync")
    @ObservationIgnored
    private static let aspectRatioEpsilon: CGFloat = 0.001
    let storageRootURL: URL
    private let folderAccessService: FolderAccessService
    let mediaPipeline: MediaPipeline
    var imageCache: DecodedImageCache { mediaPipeline.decodedCache }
    var mediaCache: MediaCache { mediaPipeline.cache }
    let metadataSyncEngine: MetadataSyncEngine
    var metadataSyncStore: MetadataSyncStore { metadataSyncEngine.syncStore }
    let interactionController: CullingInteractionController
    let prefetchCoordinator: PrefetchCoordinator
    private(set) var currentFolderURL: URL? {
        didSet {
            syncTrackedFolderURLs()
        }
    }
    private(set) var items: [MediaItem] = [] {
        didSet {
            recomputeCullingSequence(force: true)
            refreshDerivedCounts()
            triggerPrefetch()
        }
    }
    private(set) var recentFolders: [RecentFolder] = []
    var mediaCacheTotalBytes: Int64 {
        mediaPipeline.totalCachedBytes
    }
    var cacheSizeLimitBytes: Int64 {
        mediaPipeline.cacheSizeLimitBytes
    }
    private(set) var cacheGeneration: Int = 0
    // The visible bitmap is display state. NSCache can evict its reference
    // between the decoder returning and SwiftUI reading the next frame.
    private var displayedFullRAW: (itemID: String, bitmap: DecodedImageCache.DisplayImage)?
    private(set) var loadingFullRAWItemIDs: Set<String> = []
    private(set) var loadedFullRAWItemIDs: Set<String> = []
    @ObservationIgnored
    private var loadedFullRAWCacheKeys: [String: String] = [:]

    var cacheSizeLimitMegabytes: Double {
        get {
            Double(cacheSizeLimitBytes) / (1_024.0 * 1_024.0)
        }
        set {
            setUserConfiguredCacheSizeLimitBytes(Int64(newValue * 1_024.0 * 1_024.0))
        }
    }

    var isRecursiveSubfolderMode: Bool {
        get {
            subfolderMode == .recursive
        }
        set {
            let targetMode: SubfolderMode = newValue ? .recursive : .immediate
            guard subfolderMode != targetMode else { return }
            subfolderMode = targetMode
            Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    try await self.rediscoverItemsForSubfolderModeChange()
                } catch {
                    self.lastErrorMessage = "Failed to switch subfolder mode: \(error.localizedDescription)"
                }
            }
        }
    }

    private(set) var cullingSequence: CullingSequence = CullingSequence()
    var visibleItems: [MediaItem] {
        cullingSequence.items
    }
    var visibleMediaPairCount: Int {
        cullingSequence.visibleMediaPairCount
    }
    var visibleVideoCount: Int {
        cullingSequence.visibleVideoCount
    }
    private(set) var conflictedItemsCount: Int = 0
    private(set) var pendingWritesCount: Int = 0

    var selectedItemID: String? {
        didSet {
            guard selectedItemID != oldValue else { return }
            displayedFullRAW = nil
            completedFilmstripPreviewKey = nil
            triggerPrefetch()
        }
    }
    var lastErrorMessage: String?
    var filterCriteria: FilterCriteria = FilterCriteria() {
        didSet {
            recomputeCullingSequence(force: true)
            refreshDerivedCounts()
            triggerPrefetch()
        }
    }
    var sortOption: SortOption = SortOption(field: .fileName, order: .ascending) {
        didSet {
            recomputeCullingSequence(force: true)
            refreshDerivedCounts()
            triggerPrefetch()
        }
    }
    var isPhotoFocusModeEnabled = false
    var isSearchFieldFocused: Bool = false {
        didSet {
            if isSearchFieldFocused { isPhotoFocusModeEnabled = false }
        }
    }
    @ObservationIgnored
    private var exifByItemID: [String: ExifMetadata] = [:]
    @ObservationIgnored
    private var headerSupplementedItemIDs: Set<String> = []
    @ObservationIgnored
    private var cameraModelSet: Set<String> = []
    @ObservationIgnored
    private var lensModelSet: Set<String> = []
    private(set) var availableCameraModels: [String] = []
    private(set) var availableLensModels: [String] = []
    @ObservationIgnored
    private var thumbnailAspectRatios: [String: CGFloat] = [:]
    @ObservationIgnored
    private var itemsAreCanonicallySortedByFileNameAscending: Bool = false
    @ObservationIgnored
    private(set) var cullingSequenceRecomputeCount: Int = 0
    @ObservationIgnored
    private(set) var thumbnailAspectRatioMutationCount: Int = 0
    @ObservationIgnored
    private(set) var exifProgressFlushCount: Int = 0
    @ObservationIgnored
    var exifBatchFlushThreshold: Int = 50
    @ObservationIgnored
    var exifBatchFlushIntervalNanoseconds: UInt64 = 200_000_000
    var isFlushingPendingWrites: Bool {
        metadataSyncEngine.isFlushingPendingWrites
    }
    private(set) var isDiscovering: Bool = false
    private(set) var openFolderProgress: Double? = nil
    var isLazySidecarHydrationEnabled: Bool = false
    private(set) var isExifPreloading: Bool = false
    private(set) var indexedExifCount: Int = 0
    private(set) var totalExifTargetCount: Int = 0
    private(set) var isCullingNavigating: Bool = false
    @ObservationIgnored
    private var navigationIdleTask: Task<Void, Never>? = nil
    private(set) var storageVolumeProfile: StorageVolumeProfile = .internalSSD
    var isHighSpeedLANOverrideEnabled: Bool = false {
        didSet {
            applyActiveVolumeProfile()
            guard storageVolumeProfile == .networkShare, isHighSpeedLANOverrideEnabled != oldValue else { return }
            if isHighSpeedLANOverrideEnabled {
                if !items.isEmpty && !isDiscovering {
                    startBackgroundExifPreloading(for: items)
                }
            } else {
                backgroundExifTask?.cancel()
                backgroundExifTask = nil
                isExifPreloading = false
            }
        }
    }
    @ObservationIgnored
    private var backgroundExifTask: Task<Void, Never>? = nil
    @ObservationIgnored
    private var exifSortDebounceTask: Task<Void, Never>? = nil
    @ObservationIgnored
    private var hasPendingExifSequenceRecompute: Bool = false
    @ObservationIgnored
    private var aspectRatioWarmupTask: Task<Void, Never>? = nil
    @ObservationIgnored
    private var prefetchDispatchTask: Task<Void, Never>? = nil
    @ObservationIgnored
    private var activeFolderOpenTask: Task<Void, Error>? = nil
    @ObservationIgnored
    private var folderOpenGeneration: UInt64 = 0
    @ObservationIgnored
    private var exclusiveOperationGeneration: UInt64 = 0
    @ObservationIgnored
    private var pendingOpeningFolderURL: URL? = nil {
        didSet {
            syncTrackedFolderURLs()
        }
    }
    @ObservationIgnored
    private let teardownBox = SessionTeardownBox()
    var flushDebounceNanoseconds: UInt64 {
        get { metadataSyncEngine.flushDebounceNanoseconds }
        set { metadataSyncEngine.flushDebounceNanoseconds = newValue }
    }
    var isAccessingFolder: Bool {
        folderAccessService.isAccessingFolder
    }
    /// Testing hook to simulate slow I/O or network file sync during session flush.
    var simulatedFlushDelayNanoseconds: UInt64 {
        get { metadataSyncEngine.simulatedFlushDelayNanoseconds }
        set { metadataSyncEngine.simulatedFlushDelayNanoseconds = newValue }
    }
    var isSyncSuspended: Bool {
        get { metadataSyncEngine.isSyncSuspended }
        set { metadataSyncEngine.isSyncSuspended = newValue }
    }
    var isConflictSheetPresented: Bool = false
    var isResetSyncStoreAlertPresented: Bool = false
    var activeConflictItemID: String?
    var subfolderMode: SubfolderMode = .immediate
    // An explicit source choice survives folder changes. Automatic keeps the
    // Grid cheap while Filmstrip picks a larger camera preview.
    var previewPreference: PreviewSource = .automatic {
        didSet {
            if previewSource == .preferRaster, selectedItem?.isMediaPair == true {
                displayedFullRAW = nil
            }
            triggerPrefetch()
        }
    }
    var previewSource: PreviewSource {
        get { previewPreference == .automatic ? storageVolumeProfile.defaultPreviewSource : previewPreference }
        set { previewPreference = newValue }
    }
    var thumbnailSource: PreviewSource {
        previewPreference == .automatic ? .preferRaster : previewPreference
    }
    var isBorderTapNavigationEnabled: Bool = true
    var viewMode: ViewMode = .grid {
        didSet {
            guard viewMode != oldValue else { return }
            if viewMode == .grid {
                completedFilmstripPreviewKey = nil
                displayedFullRAW = nil
                isPhotoFocusModeEnabled = false
                clearZoomLock()
                cancelPendingPrefetch()
            } else {
                triggerPrefetch()
            }
        }
    }
    /// A nil preference lets the touch workspace choose the drawer edge as it resizes.
    var filmstripDockOverride: FilmstripDockPosition?
    var filmstripDockPosition: FilmstripDockPosition {
        get { filmstripDockOverride ?? .bottom }
        set { filmstripDockOverride = newValue }
    }
    var isAutoAdvanceEnabled: Bool = false
    var isSwipeModeEnabled: Bool = false
    private(set) var zoomLockState: ZoomLockState? = nil

    var isZoomLocked: Bool {
        zoomLockState != nil && (zoomLockState?.scale ?? 1.0) > 1.0
    }

    func setZoomLock(scale: CGFloat, normalizedAnchor: CGPoint) {
        guard let item = selectedItem, item.kind == .photo else {
            clearZoomLock()
            return
        }
        zoomLockState = ZoomLockState(scale: scale, normalizedAnchor: normalizedAnchor)
    }

    func clearZoomLock() {
        zoomLockState = nil
    }

    func selectItemDirectly(id: String) {
        clearZoomLock()
        selectedItemID = id
    }

    var shortcutProfileKind: ShortcutProfileKind {
        get { interactionController.shortcutProfileKind }
        set { interactionController.shortcutProfileKind = newValue }
    }

    var customShortcutMappings: [String: SessionCommand] {
        get { interactionController.customShortcutMappings }
        set { interactionController.customShortcutMappings = newValue }
    }

    var swipeRightAction: CurationAction {
        get { interactionController.swipeRightAction }
        set { interactionController.swipeRightAction = newValue }
    }

    var swipeLeftAction: CurationAction {
        get { interactionController.swipeLeftAction }
        set { interactionController.swipeLeftAction = newValue }
    }

    var swipeHistory: [SwipeRecord] {
        interactionController.swipeHistory
    }

    var canUndoSwipe: Bool {
        interactionController.canUndoSwipe
    }

    var activeShortcutProfile: ShortcutProfile {
        interactionController.activeShortcutProfile
    }

    var selectedItem: MediaItem? {
        let sequence = cullingSequence
        if let id = selectedItemID,
           let index = sequence.index(for: id),
           index < sequence.items.count {
            return sequence.items[index]
        }
        return sequence.items.first
    }

    func setViewMode(_ mode: ViewMode) {
        if mode == .grid || viewMode != mode {
            clearZoomLock()
        }
        viewMode = mode
    }

    func toggleViewMode() {
        clearZoomLock()
        viewMode = (viewMode == .grid) ? .filmstrip : .grid
    }

    func setFilmstripDockPosition(_ position: FilmstripDockPosition) {
        filmstripDockPosition = position
    }

    func setShortcutProfileKind(_ kind: ShortcutProfileKind) {
        interactionController.setShortcutProfileKind(kind)
    }

    func setCustomShortcut(key: String, command: SessionCommand) {
        interactionController.setCustomShortcut(key: key, command: command)
    }

    func toggleAutoAdvance() {
        isAutoAdvanceEnabled.toggle()
    }

    func setAutoAdvance(_ enabled: Bool) {
        isAutoAdvanceEnabled = enabled
    }

    func togglePreviewSource() {
        if previewSource == .preferRaster {
            previewPreference = storageVolumeProfile == .networkShare ? .automatic : .preferRAW
        } else {
            previewPreference = storageVolumeProfile == .networkShare ? .preferRaster : .automatic
        }
    }

    func setPreviewSource(_ source: PreviewSource) {
        previewSource = source
    }

    func toggleBorderTapNavigation() {
        isBorderTapNavigationEnabled.toggle()
    }

    func toggleSwipeMode() {
        isSwipeModeEnabled.toggle()
    }

    func setSwipeMode(_ enabled: Bool) {
        isSwipeModeEnabled = enabled
    }

    func setSwipeRightAction(_ action: CurationAction) {
        interactionController.setSwipeRightAction(action)
    }

    func setSwipeLeftAction(_ action: CurationAction) {
        interactionController.setSwipeLeftAction(action)
    }

    func borderTapZoneWidth(for containerWidth: CGFloat) -> CGFloat {
        CullingLayoutCalculator.borderTapZoneWidth(for: containerWidth)
    }

    func filmstripThumbnailSize(
        aspectRatio: CGFloat,
        dockPosition: FilmstripDockPosition,
        mediaKind: MediaKind? = nil
    ) -> CGSize {
        CullingLayoutCalculator.filmstripThumbnailSize(
            aspectRatio: aspectRatio,
            dockPosition: dockPosition,
            mediaKind: mediaKind ?? .photo
        )
    }

    func fallbackAspectRatio(for kind: MediaKind) -> CGFloat {
        CullingLayoutCalculator.fallbackAspectRatio(for: kind)
    }

    func fallbackAspectRatio(for item: MediaItem) -> CGFloat {
        fallbackAspectRatio(for: item.kind)
    }

    func aspectRatioKey(for itemID: String, previewSource: PreviewSource) -> String {
        "\(itemID)#\(previewSource.rawValue)"
    }

    func aspectRatioKey(for item: MediaItem, previewSource: PreviewSource) -> String {
        aspectRatioKey(for: item.id, previewSource: previewSource)
    }

    func thumbnailAspectRatio(for item: MediaItem, previewSource: PreviewSource? = nil) -> CGFloat {
        let source = previewSource ?? self.thumbnailSource
        let key = aspectRatioKey(for: item, previewSource: source)
        if let cachedRatio = thumbnailAspectRatios[key] {
            return cachedRatio
        }
        if let legacyRatio = thumbnailAspectRatios[item.id] {
            return legacyRatio
        }
        return fallbackAspectRatio(for: item)
    }

    @discardableResult
    private func storeAspectRatioIfChanged(_ ratio: CGFloat, forKey key: String) -> Bool {
        if let existing = thumbnailAspectRatios[key], abs(existing - ratio) <= Self.aspectRatioEpsilon {
            return false
        }
        thumbnailAspectRatios[key] = ratio
        thumbnailAspectRatioMutationCount += 1
        return true
    }

    func recordThumbnailAspectRatio(
        _ ratio: CGFloat,
        for item: MediaItem,
        previewSource: PreviewSource? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil
    ) {
        guard !ratio.isNaN && !ratio.isInfinite && ratio > 0 else { return }
        let source = previewSource ?? self.thumbnailSource
        let key = aspectRatioKey(for: item, previewSource: source)
        storeAspectRatioIfChanged(ratio, forKey: key)
        if source == self.thumbnailSource {
            storeAspectRatioIfChanged(ratio, forKey: item.id)
        }

        if let width = pixelWidth, let height = pixelHeight, width > 0, height > 0 {
            let cacheKey = mediaPipeline.thumbnailCacheKey(for: item, previewSource: source)
            Task { [cache = mediaPipeline.cache] in
                await cache.recordDimensions(key: cacheKey, pixelWidth: width, pixelHeight: height)
            }
        }
    }

    func recordThumbnailAspectRatio(_ ratio: CGFloat, for itemID: String) {
        guard !ratio.isNaN && !ratio.isInfinite && ratio > 0 else { return }
        storeAspectRatioIfChanged(ratio, forKey: itemID)
        let key = aspectRatioKey(for: itemID, previewSource: self.thumbnailSource)
        storeAspectRatioIfChanged(ratio, forKey: key)
    }

    @discardableResult
    func warmThumbnailAspectRatios(for targetItems: [MediaItem]) -> Task<Void, Never>? {
        guard !targetItems.isEmpty else { return nil }
        let pipeline = self.mediaPipeline
        let generation = self.folderOpenGeneration
        var keysToQuery: [String] = []
        var itemSourceToKey: [(itemID: String, source: PreviewSource, cacheKey: String)] = []
        for item in targetItems {
            if item.isMediaPair {
                let rasterKey = pipeline.thumbnailCacheKey(for: item, previewSource: .preferRaster)
                let rawKey = pipeline.thumbnailCacheKey(for: item, previewSource: .preferRAW)
                keysToQuery.append(rasterKey)
                keysToQuery.append(rawKey)
                itemSourceToKey.append((item.id, .preferRaster, rasterKey))
                itemSourceToKey.append((item.id, .preferRAW, rawKey))
            } else {
                let key = pipeline.thumbnailCacheKey(for: item, previewSource: .preferRaster)
                keysToQuery.append(key)
                itemSourceToKey.append((item.id, .preferRaster, key))
                itemSourceToKey.append((item.id, .preferRAW, key))
            }
        }

        aspectRatioWarmupTask?.cancel()
        let task = Task.detached(priority: .userInitiated) { [weak self, pipeline, keysToQuery, itemSourceToKey, generation] in
            let cachedRatios = await pipeline.cache.batchAspectRatios(keys: keysToQuery)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.folderOpenGeneration == generation else { return }
                self.aspectRatioWarmupTask = nil
                self.teardownBox.setTask(nil, forKey: .aspectRatioWarmup)
                guard !cachedRatios.isEmpty else { return }
                for mapping in itemSourceToKey {
                    if let ratio = cachedRatios[mapping.cacheKey] {
                        let memoryKey = self.aspectRatioKey(for: mapping.itemID, previewSource: mapping.source)
                        self.storeAspectRatioIfChanged(ratio, forKey: memoryKey)
                        if mapping.source == self.thumbnailSource {
                            self.storeAspectRatioIfChanged(ratio, forKey: mapping.itemID)
                        }
                    }
                }
            }
        }
        aspectRatioWarmupTask = task
        teardownBox.setTask(task, forKey: .aspectRatioWarmup)
        return task
    }

    func filmstripThumbnailSize(for item: MediaItem, dockPosition: FilmstripDockPosition? = nil) -> CGSize {
        let position = dockPosition ?? self.filmstripDockPosition
        let ratio = thumbnailAspectRatio(for: item)
        return filmstripThumbnailSize(aspectRatio: ratio, dockPosition: position, mediaKind: item.kind)
    }

    // MARK: - Grid Cell Layout Metrics (Frameless Floating Canvas & Uniform Baseline Shelf)

    /// Fixed height for the metadata deck (Row 1: filename, Row 2: interactive curation toolbar).
    /// Pinned height guarantees that across any row of the grid, filenames and toolbars align to an exact pixel-matched horizontal line.
    var gridMetadataDeckHeight: CGFloat {
        CullingLayoutCalculator.defaultGridMetadataDeckHeight
    }

    /// Returns the uniform Image Stage height for a given column width in the adaptive grid.
    /// The standard 4:3 stage ceiling provides balanced vertical headroom for both landscape
    /// and portrait media without layout explosion.
    func gridStageHeight(for columnWidth: CGFloat) -> CGFloat {
        CullingLayoutCalculator.gridStageHeight(for: columnWidth)
    }

    /// Computes the exact silhouette size of a media item floating inside the bounded Image Stage,
    /// preserving its true uncropped aspect ratio while resting on the uniform baseline shelf.
    func gridItemSilhouetteSize(
        aspectRatio: CGFloat,
        stageWidth: CGFloat,
        stageHeight: CGFloat,
        mediaKind: MediaKind? = nil
    ) -> CGSize {
        CullingLayoutCalculator.gridItemSilhouetteSize(
            aspectRatio: aspectRatio,
            stageWidth: stageWidth,
            stageHeight: stageHeight,
            mediaKind: mediaKind ?? .photo
        )
    }

    /// Convenience method to compute the silhouette size for a MediaItem given the column width.
    func gridItemSilhouetteSize(for item: MediaItem, columnWidth: CGFloat) -> CGSize {
        let ratio = thumbnailAspectRatio(for: item)
        return CullingLayoutCalculator.gridItemSilhouetteSize(
            aspectRatio: ratio,
            columnWidth: columnWidth,
            mediaKind: item.kind
        )
    }

    @discardableResult
    func handleBorderTap(at location: CGPoint, in containerSize: CGSize) -> Bool {
        guard isBorderTapNavigationEnabled else { return false }
        guard let direction = CullingLayoutCalculator.borderTapDirection(at: location, in: containerSize) else {
            return false
        }
        switch direction {
        case .previous:
            selectPreviousItem()
            return true
        case .next:
            selectNextItem()
            return true
        }
    }

    var currentSequenceIndex: Int? {
        let items = cullingSequence.items
        guard !items.isEmpty else { return nil }
        if let currentID = selectedItemID,
           let currentIndex = cullingSequence.index(for: currentID) {
            return currentIndex
        }
        return 0
    }

    var canSelectNextItem: Bool {
        guard let currentIndex = currentSequenceIndex else { return false }
        return currentIndex + 1 < cullingSequence.items.count
    }

    var canSelectPreviousItem: Bool {
        guard let currentIndex = currentSequenceIndex else { return false }
        return currentIndex > 0
    }

    func selectNextItem() {
        let items = cullingSequence.items
        guard let currentIndex = currentSequenceIndex else { return }
        if currentIndex + 1 < items.count {
            let nextItem = items[currentIndex + 1]
            selectedItemID = nextItem.id
            if nextItem.kind == .video {
                clearZoomLock()
            }
        }
    }

    func selectPreviousItem() {
        let items = cullingSequence.items
        guard let currentIndex = currentSequenceIndex else { return }
        if currentIndex > 0 {
            let prevItem = items[currentIndex - 1]
            selectedItemID = prevItem.id
            if prevItem.kind == .video {
                clearZoomLock()
            }
        }
    }

    func selectFirstItem() {
        if let first = cullingSequence.items.first {
            selectedItemID = first.id
            clearZoomLock()
        }
    }

    func selectLastItem() {
        if let last = cullingSequence.items.last {
            selectedItemID = last.id
            clearZoomLock()
        }
    }

    @discardableResult
    func executeCommand(_ command: SessionCommand) -> Bool {
        interactionController.executeCommand(command)
    }

    @discardableResult
    func handleShortcutKey(_ rawKey: String) -> Bool {
        interactionController.handleShortcutKey(rawKey)
    }

    func applyCurationAction(_ action: CurationAction, to item: MediaItem, shouldAutoAdvance: Bool = true) {
        var current = curationMetadata(for: item)
        switch action {
        case .starRating(let rating):
            current.starRating = rating
        case .pickFlag(let flag):
            current.pickFlag = flag
        case .colorLabel(let label):
            current.colorLabel = label
        case .compound(let star, let flag, let label):
            if let star { current.starRating = star }
            if let flag { current.pickFlag = flag }
            if let label { current.colorLabel = label }
        }
        updateCurationMetadata(current, for: item)
        if shouldAutoAdvance && isAutoAdvanceEnabled && (selectedItemID == nil || selectedItemID == item.id) {
            selectNextItem()
        }
    }

    @discardableResult
    func executeSwipe(_ direction: SwipeDirection) -> Bool {
        interactionController.executeSwipe(direction)
    }

    @discardableResult
    func executeSwipe(_ direction: SwipeDirection, for item: MediaItem) -> Bool {
        interactionController.executeSwipe(direction, for: item)
    }

    @discardableResult
    func undoLastSwipe() -> Bool {
        interactionController.undoLastSwipe()
    }

    func restoreSwipeState(for itemID: String, metadata: CurationMetadata) -> Bool {
        let item: MediaItem?
        if let index = cullingSequence.index(for: itemID), index < cullingSequence.items.count {
            item = cullingSequence.items[index]
        } else {
            item = items.first(where: { $0.id == itemID })
        }
        guard let item else { return false }
        updateCurationMetadata(metadata, for: item)
        selectedItemID = itemID
        return true
    }

    var formattedCacheUsage: String {
        ByteCountFormatter.string(fromByteCount: mediaCacheTotalBytes, countStyle: .file)
    }

    var formattedCacheLimit: String {
        ByteCountFormatter.string(fromByteCount: cacheSizeLimitBytes, countStyle: .file)
    }

    init(
        storageRootURL: URL? = nil,
        cacheDirectoryURL: URL? = nil,
        subfolderMode: SubfolderMode = .immediate,
        decodedCache: DecodedImageCache = .shared
    ) {
        let resolvedStorageRoot: URL
        let resolvedCacheDir: URL
        if let storageRootURL {
            resolvedStorageRoot = storageRootURL.standardizedFileURL
            resolvedCacheDir = (cacheDirectoryURL ?? resolvedStorageRoot.appendingPathComponent("MediaCache", isDirectory: true)).standardizedFileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            resolvedStorageRoot = appSupport.appendingPathComponent("Pickture", isDirectory: true).standardizedFileURL
            let cachesRoot = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            resolvedCacheDir = (cacheDirectoryURL ?? cachesRoot.appendingPathComponent("PicktureMediaCache", isDirectory: true)).standardizedFileURL
        }
        self.subfolderMode = subfolderMode
        self.storageRootURL = resolvedStorageRoot
        self.folderAccessService = FolderAccessService(storageRootURL: resolvedStorageRoot)
        self.mediaPipeline = MediaPipeline(cacheDirectoryURL: resolvedCacheDir, decodedCache: decodedCache)
        let pipeline = self.mediaPipeline
        self.prefetchCoordinator = PrefetchCoordinator(
            cacheCapacityProvider: {
                decodedCache.countLimit
            },
            isItemCached: { [weak pipeline] item, source in
                guard let pipeline else { return false }
                let key = pipeline.previewCacheKey(for: item, previewSource: source)
                return decodedCache.image(forKey: key) != nil
            },
            previewFetcher: { [weak pipeline] item, source in
                guard let pipeline else { return }
                await pipeline.prefetchPreview(for: item, previewSource: source)
            }
        )
        let syncStoreURL = resolvedStorageRoot.appendingPathComponent("MetadataSyncStore", isDirectory: true)
        self.metadataSyncEngine = MetadataSyncEngine(storeDirectoryURL: syncStoreURL)
        self.interactionController = CullingInteractionController()
        self.recentFolders = self.folderAccessService.loadRecentFolders()
        self.setupMetadataSyncEngineBindings()
        self.interactionController.target = self
        self.teardownBox.setPrefetchCoordinator(self.prefetchCoordinator)
        let evictionObserverID = decodedCache.addFullRAWEvictionObserver { [weak self] evictedKey in
            Task { @MainActor [weak self] in
                self?.handleFullRAWCacheEviction(forKey: evictedKey)
            }
        }
        self.teardownBox.setFullRAWEvictionObserverID(evictionObserverID)
        let pressureObserver = MemoryPressureObserver { [weak self] in
            Task { @MainActor [weak self] in
                self?.purgeTransientMemory()
            }
        }
        self.teardownBox.setMemoryPressureObserver(pressureObserver)
    }

    deinit {
        teardownBox.teardown(decodedCache: mediaPipeline.decodedCache)
    }

    private func syncTrackedFolderURLs() {
        teardownBox.setTrackedFolderURLs([currentFolderURL, pendingOpeningFolderURL])
    }

    /// Purges transient in-memory pixel/GPU/aspect-ratio/full-RAW caches on memory warnings or backgrounding.
    public func purgeTransientMemory(includingDisplayedImage: Bool = false) {
        if includingDisplayedImage { displayedFullRAW = nil }
        mediaPipeline.decodedCache.clear()
        MetalDownsampler.clearCaches()
        if !loadedFullRAWItemIDs.isEmpty {
            loadedFullRAWItemIDs.removeAll()
        }
        loadedFullRAWCacheKeys.removeAll()
        if !thumbnailAspectRatios.isEmpty {
            thumbnailAspectRatios.removeAll()
        }
        if currentFolderURL == nil && pendingOpeningFolderURL == nil {
            exifByItemID.removeAll()
            headerSupplementedItemIDs.removeAll()
        }
    }

    func notifyGridScrollingActivity() {
        markNavigationActivity()
    }

    private func markNavigationActivity() {
        if !isCullingNavigating {
            isCullingNavigating = true
        }
        navigationIdleTask?.cancel()
        let task = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled else { return }
            self?.isCullingNavigating = false
            self?.navigationIdleTask = nil
            self?.teardownBox.setTask(nil, forKey: .navigationIdle)
        }
        navigationIdleTask = task
        teardownBox.setTask(task, forKey: .navigationIdle)
    }

    private func cancelPendingPrefetch() {
        prefetchDispatchTask?.cancel()
        prefetchDispatchTask = nil
        teardownBox.setTask(nil, forKey: .prefetchDispatch)
        let coordinator = prefetchCoordinator
        Task {
            await coordinator.cancelAll()
        }
    }

    private func triggerPrefetch() {
        guard viewMode == .filmstrip else {
            if prefetchDispatchTask != nil {
                cancelPendingPrefetch()
            }
            return
        }
        guard let id = selectedItemID else { return }
        let currentVisible = visibleItems
        let currentIndex = cullingSequence.index(for: id)
        let currentSource = previewSource
        let coordinator = prefetchCoordinator

        // Flag active culling navigation to pause background EXIF extraction
        markNavigationActivity()

        prefetchDispatchTask?.cancel()
        let task = Task {
            guard !Task.isCancelled else { return }
            await coordinator.navigate(
                selectedID: id,
                visibleItems: currentVisible,
                previewSource: currentSource,
                selectedIndex: currentIndex
            )
        }
        prefetchDispatchTask = task
        teardownBox.setTask(task, forKey: .prefetchDispatch)
    }

    func toggleHighSpeedLANOverride() {
        isHighSpeedLANOverrideEnabled.toggle()
    }

    func setHighSpeedLANOverride(_ enabled: Bool) {
        isHighSpeedLANOverrideEnabled = enabled
    }

    func setStorageVolumeProfile(_ profile: StorageVolumeProfile) {
        self.storageVolumeProfile = profile
        applyActiveVolumeProfile()
    }

    private func applyActiveVolumeProfile() {
        let profile = storageVolumeProfile
        let highSpeed = isHighSpeedLANOverrideEnabled
        let pipeline = mediaPipeline
        let coordinator = prefetchCoordinator
        metadataSyncEngine.setStorageVolumeProfile(profile, isHighSpeedLAN: highSpeed)
        Task {
            await pipeline.applyStorageVolumeProfile(profile, isHighSpeedLAN: highSpeed)
            await coordinator.applyStorageVolumeProfile(profile, isHighSpeedLAN: highSpeed)
        }
    }

    private func applyActiveVolumeProfileAsync() async {
        let profile = storageVolumeProfile
        let highSpeed = isHighSpeedLANOverrideEnabled
        metadataSyncEngine.setStorageVolumeProfile(profile, isHighSpeedLAN: highSpeed)
        await mediaPipeline.applyStorageVolumeProfile(profile, isHighSpeedLAN: highSpeed)
        await prefetchCoordinator.applyStorageVolumeProfile(profile, isHighSpeedLAN: highSpeed)
    }

    private func setupMetadataSyncEngineBindings() {
        metadataSyncEngine.setStorageVolumeProfile(storageVolumeProfile, isHighSpeedLAN: isHighSpeedLANOverrideEnabled)
        metadataSyncEngine.itemsProvider = { [weak self] in
            self?.items ?? []
        }
        metadataSyncEngine.onStateChange = { [weak self] in
            self?.refreshDerivedCounts()
        }
        metadataSyncEngine.onSyncError = { [weak self] error, item in
            self?.recordSyncError(error, fallback: "Sync error on \(item.displayFileName): \(error.localizedDescription)")
        }
        metadataSyncEngine.existingExifProvider = { [weak self] itemID in
            self?.exifByItemID[itemID]
        }
        metadataSyncEngine.onExifDiscovered = { [weak self] itemID, exif in
            guard let self else { return }
            let previous = self.exifByItemID[itemID]
            let merged: ExifMetadata
            if let previous {
                merged = exif.supplementing(with: previous)
            } else {
                merged = exif
            }
            self.exifByItemID[itemID] = merged
            let replacedCamera = previous?.cameraModel != nil && previous?.cameraModel != merged.cameraModel
            let replacedLens = previous?.lensModel != nil && previous?.lensModel != merged.lensModel
            if replacedCamera || replacedLens {
                self.rebuildExifFacets()
            } else {
                self.registerExifFacets(from: merged)
            }
        }
    }

    func thumbnailCacheKey(for item: MediaItem, maxPixelSize: Int = 360) -> String {
        mediaPipeline.thumbnailCacheKey(for: item, previewSource: thumbnailSource, maxPixelSize: maxPixelSize)
    }

    func isThumbnailCached(for item: MediaItem, maxPixelSize: Int = 360) async -> Bool {
        await mediaPipeline.isThumbnailCached(for: item, previewSource: thumbnailSource, maxPixelSize: maxPixelSize)
    }

    func inMemoryThumbnailImage(for item: MediaItem, maxPixelSize: Int = 360) -> CGImage? {
        mediaPipeline.inMemoryThumbnailImage(for: item, previewSource: thumbnailSource, maxPixelSize: maxPixelSize)
    }

    func cachedThumbnailImage(for item: MediaItem, maxPixelSize: Int = 360) async -> CGImage? {
        await mediaPipeline.cachedThumbnailImage(for: item, previewSource: thumbnailSource, maxPixelSize: maxPixelSize)
    }

    func setCacheSizeLimitBytes(_ limitBytes: Int64) async {
        await mediaPipeline.setCacheSizeLimitBytes(limitBytes)
    }

    func setUserConfiguredCacheSizeLimitBytes(_ limitBytes: Int64) {
        mediaPipeline.setUserConfiguredCacheSizeLimitBytes(limitBytes)
    }

    func clearMediaCache() async {
        mediaPipeline.decodedCache.clear()
        thumbnailAspectRatios.removeAll()
        displayedFullRAW = nil
        loadedFullRAWItemIDs.removeAll()
        loadedFullRAWCacheKeys.removeAll()
        loadingFullRAWItemIDs.removeAll()
        completedFilmstripPreviewKey = nil
        self.cacheGeneration &+= 1
        await mediaPipeline.clearCache()
    }

    /// Flushes the thumbnail cache index immediately to disk.
    /// Called on session close, background transition, or application termination.
    func flushMediaCacheIndex() async {
        await mediaPipeline.flushIndexImmediately()
    }

    /// Resets the persistent SQLite MetadataSyncStore and re-hydrates in-memory state.
    func resetMetadataSyncStore() async {
        backgroundExifTask?.cancel()
        _ = await backgroundExifTask?.value
        backgroundExifTask = nil
        isExifPreloading = false
        indexedExifCount = 0
        totalExifTargetCount = 0
        exifByItemID.removeAll()
        headerSupplementedItemIDs.removeAll()
        clearExifFacets()
        await metadataSyncEngine.resetMetadataSyncStore()
        refreshDerivedCounts()
        recomputeCullingSequence(force: true)
    }

    /// Waits for any background SQLite point writes to complete.
    func waitForPendingStoreWrites() async {
        await metadataSyncEngine.waitForPendingStoreWrites()
    }

    func setStarRating(_ rating: StarRating, for item: MediaItem) {
        applyCurationAction(.starRating(rating), to: item)
    }

    func setPickFlag(_ flag: PickFlag, for item: MediaItem) {
        applyCurationAction(.pickFlag(flag), to: item)
    }

    func setColorLabel(_ label: ColorLabel, for item: MediaItem) {
        applyCurationAction(.colorLabel(label), to: item)
    }

    func updateCurationMetadata(_ metadata: CurationMetadata, for item: MediaItem) {
        metadataSyncEngine.updateCurationMetadata(metadata, for: item)
        refreshDerivedCounts()
        if filterCriteria.isActive || sortOption.field == .starRating {
            recomputeCullingSequence()
        }
    }

    func stagePendingMetadata(_ metadata: CurationMetadata, for item: MediaItem) {
        metadataSyncEngine.stagePendingMetadata(metadata, for: item)
        refreshDerivedCounts()
        if filterCriteria.isActive || sortOption.field == .starRating {
            recomputeCullingSequence()
        }
    }

    func curationMetadata(for item: MediaItem) -> CurationMetadata {
        metadataSyncEngine.curationMetadata(for: item)
    }

    func syncState(for item: MediaItem) -> SyncState {
        metadataSyncEngine.syncState(for: item)
    }

    func needsHydration(for item: MediaItem) -> Bool {
        metadataSyncEngine.needsHydration(forItemID: item.id)
    }

    func baseSnapshot(for item: MediaItem) -> BaseSnapshot? {
        metadataSyncEngine.baseSnapshot(for: item)
    }

    func conflict(for item: MediaItem) -> MetadataConflict? {
        metadataSyncEngine.conflict(for: item)
    }

    func exifMetadata(forItemID itemID: String) -> ExifMetadata {
        exifByItemID[itemID] ?? metadataSyncStore.cachedRecord(for: itemID)?.exif ?? ExifMetadata()
    }

    func exifMetadata(for item: MediaItem) -> ExifMetadata {
        exifMetadata(forItemID: item.id)
    }

    /// Preloads EXIF metadata for all current items in the culling session adhering to storageVolumeProfile.
    func preloadExifMetadataForCurrentItems() {
        startBackgroundExifPreloading(for: self.items)
    }

    /// Preloads EXIF metadata in the background off the MainActor.
    /// Runs via Task.detached at .utility priority so network-bound header reads over NAS/SMB
    /// do not inherit @MainActor isolation or block UI event processing.
    /// Updates are batched (~200ms / 50 items) per ADR-0011 to avoid MainActor hop storms.
    func startBackgroundExifPreloading(for targetItems: [MediaItem]) {
        backgroundExifTask?.cancel()
        backgroundExifTask = nil

        // On throttled network shares (SMB/NAS without High-Speed LAN override), skip automatic
        // eager EXIF preloading so slow links are not saturated competing with initial thumbnails.
        if storageVolumeProfile == .networkShare && !isHighSpeedLANOverrideEnabled {
            isExifPreloading = false
            indexedExifCount = 0
            totalExifTargetCount = 0
            return
        }

        var alreadyPopulatedExifs: [ExifMetadata] = []
        let itemsToLoad = targetItems.filter { item in
            guard item.kind != .video else { return false }
            if headerSupplementedItemIDs.contains(item.id) { return false }
            let existing = exifMetadata(for: item)
            if existing.cameraModel != nil && existing.lensModel != nil && existing.dateTimeOriginal != nil && !existing.isoSpeedRatings.isEmpty && existing.focalLength != nil {
                headerSupplementedItemIDs.insert(item.id)
                exifByItemID[item.id] = existing
                alreadyPopulatedExifs.append(existing)
                return false
            }
            return true
        }
        if !alreadyPopulatedExifs.isEmpty {
            registerExifFacets(from: alreadyPopulatedExifs)
        }
        guard !itemsToLoad.isEmpty else {
            isExifPreloading = false
            indexedExifCount = 0
            totalExifTargetCount = 0
            return
        }

        isExifPreloading = true
        totalExifTargetCount = itemsToLoad.count
        indexedExifCount = 0

        let volumeProfile = self.storageVolumeProfile
        let isHighSpeedLAN = self.isHighSpeedLANOverrideEnabled
        let generation = self.folderOpenGeneration
        let batcher = ExifProgressBatcher(
            batchThreshold: exifBatchFlushThreshold,
            flushIntervalNanoseconds: exifBatchFlushIntervalNanoseconds
        )

        let exifTask = Task.detached(priority: .utility) { [weak self] in
            _ = await ExifHeaderExtractor.extractBatch(
                for: itemsToLoad,
                volumeProfile: volumeProfile,
                isHighSpeedLAN: isHighSpeedLAN,
                isPaused: { [weak self] in
                    await MainActor.run { [weak self] in
                        self?.isCullingNavigating ?? false
                    }
                },
                onProgress: { [weak self] count, itemID, exif in
                    if let flushed = await batcher.append(count: count, itemID: itemID, exif: exif) {
                        await MainActor.run { [weak self] in
                            self?.applyExifPreloadBatch(
                                flushed.batch,
                                processedCount: flushed.count,
                                generation: generation
                            )
                        }
                    }
                }
            )
            guard !Task.isCancelled else { return }
            let remaining = await batcher.drainRemaining()
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled, self.folderOpenGeneration == generation else { return }
                if let remaining {
                    self.applyExifPreloadBatch(
                        remaining.batch,
                        processedCount: remaining.count,
                        generation: generation
                    )
                }
                self.exifSortDebounceTask?.cancel()
                self.exifSortDebounceTask = nil
                self.teardownBox.setTask(nil, forKey: .exifSortDebounce)
                if self.hasPendingExifSequenceRecompute {
                    self.hasPendingExifSequenceRecompute = false
                    self.recomputeCullingSequence(force: true)
                    self.refreshDerivedCounts()
                }
                self.isExifPreloading = false
                self.backgroundExifTask = nil
                self.teardownBox.setTask(nil, forKey: .backgroundExif)
            }
        }
        backgroundExifTask = exifTask
        teardownBox.setTask(exifTask, forKey: .backgroundExif)
    }

    private func applyExifPreloadBatch(
        _ batch: [(itemID: String, exif: ExifMetadata)],
        processedCount: Int,
        generation: UInt64
    ) {
        guard folderOpenGeneration == generation, !Task.isCancelled else { return }
        exifProgressFlushCount += 1
        indexedExifCount = processedCount

        var mergedExifs: [ExifMetadata] = []
        mergedExifs.reserveCapacity(batch.count)
        var storeBatch: [(itemID: String, exif: ExifMetadata)] = []
        storeBatch.reserveCapacity(batch.count)

        for (itemID, headerExif) in batch {
            let existing = exifMetadata(forItemID: itemID)
            let merged = existing.supplementing(with: headerExif)
            headerSupplementedItemIDs.insert(itemID)
            exifByItemID[itemID] = merged
            mergedExifs.append(merged)
            storeBatch.append((itemID: itemID, exif: merged))
        }

        registerExifFacets(from: mergedExifs)

        if !storeBatch.isEmpty {
            let entries = storeBatch
            metadataSyncEngine.enqueueStoreOperation { [metadataSyncStore] in
                await metadataSyncStore.recordExifBatch(entries)
            }
        }

        let needsSequenceUpdate = sortOption.field == .captureDate
            || filterCriteria.isCameraModelActive
            || filterCriteria.isLensModelActive
        if needsSequenceUpdate {
            let batchAffectsSequence = batch.contains { entry in
                if sortOption.field == .captureDate && entry.exif.dateTimeOriginal != nil {
                    return true
                }
                if filterCriteria.isCameraModelActive && entry.exif.cameraModel != nil {
                    return true
                }
                if filterCriteria.isLensModelActive && entry.exif.lensModel != nil {
                    return true
                }
                return false
            }
            if batchAffectsSequence {
                hasPendingExifSequenceRecompute = true
                if exifSortDebounceTask == nil {
                    let debounceTask = Task { @MainActor [weak self] in
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        guard let self, !Task.isCancelled, self.folderOpenGeneration == generation else { return }
                        self.exifSortDebounceTask = nil
                        self.teardownBox.setTask(nil, forKey: .exifSortDebounce)
                        if self.hasPendingExifSequenceRecompute {
                            self.hasPendingExifSequenceRecompute = false
                            self.recomputeCullingSequence(force: true)
                            self.refreshDerivedCounts()
                        }
                    }
                    exifSortDebounceTask = debounceTask
                    teardownBox.setTask(debounceTask, forKey: .exifSortDebounce)
                }
            }
        }
    }

    func waitForBackgroundExifPreloading() async {
        _ = await backgroundExifTask?.value
    }

    func captureDate(for item: MediaItem) -> Date? {
        exifMetadata(for: item).dateTimeOriginal
    }

    func captureTimestamp(for item: MediaItem) -> CaptureTimestamp? {
        exifMetadata(for: item).captureTimestamp
    }

    nonisolated static func fileNameAscendingComparator(_ lhs: MediaItem, _ rhs: MediaItem) -> Bool {
        let comp = lhs.primaryFile.fileName.localizedStandardCompare(rhs.primaryFile.fileName)
        if comp != .orderedSame {
            return comp == .orderedAscending
        }
        return lhs.id < rhs.id
    }

    func recomputeCullingSequence(force: Bool = false) {
        hasPendingExifSequenceRecompute = false
        if !force && !filterCriteria.isActive && sortOption.field != .starRating && cullingSequence.items.count == items.count {
            return
        }

        cullingSequenceRecomputeCount += 1

        let preparedFilter = filterCriteria.prepared()
        let filtered: [MediaItem]
        if preparedFilter.isActive {
            let needsCuration = preparedFilter.isStarRatingActive
                || preparedFilter.isPickFlagActive
                || preparedFilter.isColorLabelActive
            let needsExif = preparedFilter.isCameraModelActive || preparedFilter.isLensModelActive
            let needsSync = preparedFilter.isSyncStateActive

            filtered = items.filter { item in
                let curation = needsCuration ? curationMetadata(for: item) : CurationMetadata()
                let exif: ExifMetadata? = needsExif ? exifMetadata(for: item) : nil
                let sync = needsSync ? syncState(for: item) : .synced
                return preparedFilter.matches(item: item, metadata: curation, exif: exif, syncState: sync)
            }
        } else {
            filtered = items
        }

        let sorted: [MediaItem]
        if sortOption.field == .fileName && sortOption.order == .ascending && itemsAreCanonicallySortedByFileNameAscending {
            sorted = filtered
        } else {
            sorted = filtered.sorted { itemA, itemB in
                switch sortOption.field {
                case .fileName:
                    let comp = itemA.primaryFile.fileName.localizedStandardCompare(itemB.primaryFile.fileName)
                    if comp != .orderedSame {
                        return sortOption.order == .ascending ? (comp == .orderedAscending) : (comp == .orderedDescending)
                    }
                    return itemA.id < itemB.id

                case .captureDate:
                    let dateA = captureDate(for: itemA)
                    let dateB = captureDate(for: itemB)
                    switch (dateA, dateB) {
                    case let (dA?, dB?):
                        if dA != dB {
                            return sortOption.order == .ascending ? (dA < dB) : (dA > dB)
                        }
                    case (_?, nil):
                        return true
                    case (nil, _?):
                        return false
                    case (nil, nil):
                        break
                    }
                    let comp = itemA.primaryFile.fileName.localizedStandardCompare(itemB.primaryFile.fileName)
                    return sortOption.order == .ascending ? (comp == .orderedAscending) : (comp == .orderedDescending)

                case .starRating:
                    let ratingA = curationMetadata(for: itemA).starRating.value
                    let ratingB = curationMetadata(for: itemB).starRating.value
                    if ratingA != ratingB {
                        return sortOption.order == .ascending ? (ratingA < ratingB) : (ratingA > ratingB)
                    }
                    let comp = itemA.primaryFile.fileName.localizedStandardCompare(itemB.primaryFile.fileName)
                    return sortOption.order == .ascending ? (comp == .orderedAscending) : (comp == .orderedDescending)
                }
            }
        }

        if sorted != cullingSequence.items {
            cullingSequence = CullingSequence(items: sorted)
        }
    }

    func refreshDerivedCounts() {
        let pending = metadataSyncEngine.pendingWritesCount
        if pendingWritesCount != pending {
            pendingWritesCount = pending
        }
        let conflicts = metadataSyncEngine.conflictedItemsCount
        if conflictedItemsCount != conflicts {
            conflictedItemsCount = conflicts
        }
    }

    private func registerExifFacets(from exif: ExifMetadata) {
        if let model = exif.cameraModel, !model.isEmpty, cameraModelSet.insert(model).inserted {
            availableCameraModels = cameraModelSet.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        if let lens = exif.lensModel, !lens.isEmpty, lensModelSet.insert(lens).inserted {
            availableLensModels = lensModelSet.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
    }

    private func registerExifFacets(from exifs: [ExifMetadata]) {
        var camerasChanged = false
        var lensesChanged = false
        for exif in exifs {
            if let model = exif.cameraModel, !model.isEmpty, cameraModelSet.insert(model).inserted {
                camerasChanged = true
            }
            if let lens = exif.lensModel, !lens.isEmpty, lensModelSet.insert(lens).inserted {
                lensesChanged = true
            }
        }
        if camerasChanged {
            availableCameraModels = cameraModelSet.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        if lensesChanged {
            availableLensModels = lensModelSet.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
    }

    private func rebuildExifFacets() {
        cameraModelSet.removeAll(keepingCapacity: true)
        lensModelSet.removeAll(keepingCapacity: true)
        for exif in exifByItemID.values {
            if let model = exif.cameraModel, !model.isEmpty {
                cameraModelSet.insert(model)
            }
            if let lens = exif.lensModel, !lens.isEmpty {
                lensModelSet.insert(lens)
            }
        }
        let sortedCameras = cameraModelSet.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if availableCameraModels != sortedCameras {
            availableCameraModels = sortedCameras
        }
        let sortedLenses = lensModelSet.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        if availableLensModels != sortedLenses {
            availableLensModels = sortedLenses
        }
    }

    private func clearExifFacets() {
        cameraModelSet.removeAll()
        lensModelSet.removeAll()
        if !availableCameraModels.isEmpty {
            availableCameraModels = []
        }
        if !availableLensModels.isEmpty {
            availableLensModels = []
        }
    }

    func setFilterCriteria(_ criteria: FilterCriteria) {
        filterCriteria = criteria
    }

    func resetFilters() {
        filterCriteria.reset()
    }

    func setSortOption(_ option: SortOption) {
        sortOption = option
    }

    func setSortField(_ field: SortField) {
        if sortOption.field == field {
            sortOption.order = (sortOption.order == .ascending) ? .descending : .ascending
        } else {
            sortOption.field = field
            sortOption.order = .ascending
        }
    }

    func setSortOrder(_ order: SortOrder) {
        sortOption.order = order
    }

    var conflictedItems: [MediaItem] {
        metadataSyncEngine.conflictedItems(from: items)
    }

    var activeConflictItem: MediaItem? {
        metadataSyncEngine.activeConflictItem(selectedItemID: activeConflictItemID, from: items)
    }

    var syncSummaryState: SyncState {
        metadataSyncEngine.syncSummaryState
    }

    var syncErrorItemsCount: Int {
        metadataSyncEngine.syncErrorItemsCount
    }

    var syncSummaryBadgeText: String {
        metadataSyncEngine.syncSummaryBadgeText
    }

    func recordSyncError(_ error: Error, fallback: String? = nil) {
        let fallbackText = fallback ?? error.localizedDescription
        lastErrorMessage = SidecarCodec.userFacingErrorMessage(for: error, fallback: fallbackText)
    }

    func flushPendingWrites() async {
        await metadataSyncEngine.flushPendingWrites()
    }

    func retryFailedWrites() async {
        lastErrorMessage = nil
        await metadataSyncEngine.retryFailedWrites(in: items)
        refreshDerivedCounts()
    }

    @discardableResult
    func closeFolder(
        force: Bool = false,
        timeoutNanoseconds: UInt64 = 2_500_000_000
    ) async -> CloseFolderResult {
        guard currentFolderURL != nil else {
            cleanCloseSession()
            await mediaPipeline.flushIndexImmediately()
            return .success
        }

        let result = await metadataSyncEngine.close(
            timeoutNanoseconds: timeoutNanoseconds,
            force: force,
            items: items
        )
        if result == .success || result == .closedWithPendingJournaled {
            cleanCloseSession()
            await mediaPipeline.flushIndexImmediately()
        }
        return result
    }

    @discardableResult
    private func resetStateForFolderTransition(
        clearDirectoryCache: Bool = true,
        clearSelection: Bool = true,
        clearItems: Bool = false
    ) -> UInt64 {
        folderOpenGeneration &+= 1
        let generation = folderOpenGeneration

        mediaPipeline.cancelAll()
        cancelPendingPrefetch()
        metadataSyncEngine.resetSessionState()
        interactionController.clearSwipeHistory()
        backgroundExifTask?.cancel()
        backgroundExifTask = nil
        teardownBox.setTask(nil, forKey: .backgroundExif)
        exifSortDebounceTask?.cancel()
        exifSortDebounceTask = nil
        teardownBox.setTask(nil, forKey: .exifSortDebounce)
        hasPendingExifSequenceRecompute = false
        aspectRatioWarmupTask?.cancel()
        aspectRatioWarmupTask = nil
        teardownBox.setTask(nil, forKey: .aspectRatioWarmup)
        isExifPreloading = false
        indexedExifCount = 0
        totalExifTargetCount = 0
        isCullingNavigating = false
        navigationIdleTask?.cancel()
        navigationIdleTask = nil
        teardownBox.setTask(nil, forKey: .navigationIdle)
        if clearDirectoryCache {
            if let outgoingFolderURL = currentFolderURL {
                DirectoryListingCache.shared.clear(under: outgoingFolderURL)
            }
            if let pendingURL = pendingOpeningFolderURL {
                DirectoryListingCache.shared.clear(under: pendingURL)
            }
        }
        pendingOpeningFolderURL = nil
        if clearSelection {
            selectedItemID = nil
            clearZoomLock()
        }
        if !thumbnailAspectRatios.isEmpty {
            thumbnailAspectRatios.removeAll()
        }
        activeConflictItemID = nil
        isConflictSheetPresented = false
        displayedFullRAW = nil
        loadedFullRAWItemIDs.removeAll()
        loadedFullRAWCacheKeys.removeAll()
        loadingFullRAWItemIDs.removeAll()
        exifByItemID.removeAll()
        headerSupplementedItemIDs.removeAll()
        clearExifFacets()
        if clearItems && !items.isEmpty {
            itemsAreCanonicallySortedByFileNameAscending = true
            items.removeAll()
        }
        refreshDerivedCounts()
        return generation
    }

    private func runExclusiveFolderOperation(_ operation: @escaping @MainActor (UInt64) async throws -> Void) async throws {
        activeFolderOpenTask?.cancel()
        exclusiveOperationGeneration &+= 1
        let opGeneration = exclusiveOperationGeneration
        let task = Task<Void, Error> { @MainActor in
            try await operation(opGeneration)
        }
        activeFolderOpenTask = task
        teardownBox.setExclusiveOpenTask(task)
        defer {
            if activeFolderOpenTask == task {
                activeFolderOpenTask = nil
                teardownBox.setExclusiveOpenTask(nil)
            }
        }
        try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func cleanCloseSession() {
        exclusiveOperationGeneration &+= 1
        activeFolderOpenTask?.cancel()
        activeFolderOpenTask = nil
        teardownBox.setExclusiveOpenTask(nil)
        resetStateForFolderTransition(clearDirectoryCache: true, clearSelection: true, clearItems: false)
        Task { @concurrent [mediaPipeline] in
            await mediaPipeline.flushIndexImmediately()
        }
        isDiscovering = false
        openFolderProgress = nil
        folderAccessService.stopAccessingCurrentFolder()
        currentFolderURL = nil
        itemsAreCanonicallySortedByFileNameAscending = false
        if !items.isEmpty {
            items.removeAll()
        }
        lastErrorMessage = nil
        filterCriteria.reset()
        sortOption = SortOption(field: .fileName, order: .ascending)
        isSearchFieldFocused = false
        isPhotoFocusModeEnabled = false
        refreshDerivedCounts()
    }

    func flushPendingWrite(for itemID: String) async throws {
        try await metadataSyncEngine.flushPendingWrite(for: itemID, in: items)
    }

    func resolveConflict(for item: MediaItem, strategy: ConflictResolutionStrategy) async throws {
        try await metadataSyncEngine.resolveConflict(for: item, strategy: strategy)
        refreshDerivedCounts()
    }

    func resolveAllConflicts(strategy: ConflictResolutionStrategy) async throws {
        try await metadataSyncEngine.resolveAllConflicts(in: items, strategy: strategy)
        refreshDerivedCounts()
    }

    func resolveAllConflictsWithLocal() async throws {
        try await metadataSyncEngine.resolveAllConflictsWithLocal(in: items)
        refreshDerivedCounts()
    }

    func resolveAllConflictsWithRemote() async throws {
        try await metadataSyncEngine.resolveAllConflictsWithRemote(in: items)
        refreshDerivedCounts()
    }

    func scheduleFlushPendingWrites() {
        metadataSyncEngine.scheduleFlushPendingWrites()
    }

    /// Refreshes the active folder by re-discovering items off `@MainActor` and off Swift's
    /// cooperative thread pool via `MediaDiscovery.discoverItemsAsync`.
    func refreshFolder() async throws {
        try await runExclusiveFolderOperation { [weak self] _ in
            guard let self else { return }
            guard let currentFolderURL = self.currentFolderURL else { return }
            let rootURL = currentFolderURL.standardizedFileURL
            let mode = self.subfolderMode
            let storeURL = self.storageRootURL
            let preservedSelectedID = self.selectedItemID
            let generation = self.folderOpenGeneration

            self.cancelPendingPrefetch()
            self.backgroundExifTask?.cancel()
            self.backgroundExifTask = nil
            self.teardownBox.setTask(nil, forKey: .backgroundExif)
            self.isExifPreloading = false
            DirectoryListingCache.shared.clear(under: rootURL)

            do {
                _ = await self.metadataSyncStore.loadActiveFolderRecords(under: rootURL)
                let discoveredItems = try await MediaDiscovery.discoverItemsAsync(
                    in: rootURL,
                    mode: mode,
                    storageRootURL: storeURL
                )
                let sortedItems = await Task.detached(priority: .userInitiated) {
                    discoveredItems.sorted(by: Self.fileNameAscendingComparator)
                }.value
                guard !Task.isCancelled,
                      self.folderOpenGeneration == generation,
                      self.currentFolderURL == currentFolderURL,
                      self.subfolderMode == mode else {
                    return
                }

                self.resetStateForFolderTransition(clearDirectoryCache: false, clearSelection: false, clearItems: false)
                self.initializeMetadata(for: sortedItems)
                self.itemsAreCanonicallySortedByFileNameAscending = true
                self.items = sortedItems
                if let preservedSelectedID, self.cullingSequence.index(for: preservedSelectedID) != nil {
                    self.selectedItemID = preservedSelectedID
                } else {
                    self.selectedItemID = nil
                    self.clearZoomLock()
                }
                if !self.isSyncSuspended {
                    await self.flushPendingWrites()
                }
                self.warmThumbnailAspectRatios(for: self.items)
                self.startBackgroundExifPreloading(for: self.items)
            } catch {
                if !(error is CancellationError) {
                    self.lastErrorMessage = error.localizedDescription
                }
                throw error
            }
        }
    }

    // A cold strip and its canvas otherwise race to download the same RAW.
    // Cached cells remain visible while the selected preview has the link.
    private var completedFilmstripPreviewKey: String?

    var deferFilmstripDownloads: Bool {
        guard viewMode == .filmstrip, storageVolumeProfile == .networkShare,
              !isHighSpeedLANOverrideEnabled, let item = selectedItem, item.supportsAdaptivePreview,
              previewRepresentation(for: item) != .fullRAW else { return false }
        return completedFilmstripPreviewKey != previewCacheKey(for: item)
    }

    func loadFilmstripPreview(for item: MediaItem, onIntermediate: (CGImage) -> Void = { _ in }) async -> CGImage? {
        let source = previewSource
        let key = previewCacheKey(for: item)
        defer {
            if !Task.isCancelled, selectedItem?.id == item.id, completedFilmstripPreviewKey != key {
                completedFilmstripPreviewKey = key
            }
        }
        if let image = inMemoryPreviewImage(for: item) { return image }
        if storageVolumeProfile == .networkShare, item.supportsAdaptivePreview {
            if let cached = await mediaPipeline.cachedPreviewImage(for: item, previewSource: source) { return cached }
            guard !Task.isCancelled else { return nil }
            if let small = await mediaPipeline.intermediatePreview(for: item, previewSource: source), !Task.isCancelled {
                onIntermediate(small)
            }
        }
        guard !Task.isCancelled else { return nil }
        return await mediaPipeline.loadPreviewImage(for: item, previewSource: source)
    }

    func loadThumbnailImage(for item: MediaItem, maxPixelSize: Int = 360) async -> CGImage? {
        if deferFilmstripDownloads {
            return await cachedThumbnailImage(for: item, maxPixelSize: maxPixelSize)
        }
        let source = thumbnailSource
        let image = await mediaPipeline.loadThumbnailImage(for: item, previewSource: source, maxPixelSize: maxPixelSize)
        if let image {
            recordThumbnailAspectRatio(image.aspectRatio, for: item, previewSource: source)
        }
        return image
    }

    func loadThumbnailData(for item: MediaItem, maxPixelSize: Int = 360) async -> Data? {
        let source = thumbnailSource
        let data = await mediaPipeline.loadThumbnailData(for: item, previewSource: source, maxPixelSize: maxPixelSize)
        if let data, let image = await ImageDecoderActor.shared.decode(from: data, maxPixelSize: maxPixelSize) {
            recordThumbnailAspectRatio(image.aspectRatio, for: item, previewSource: source)
        }
        return data
    }

    func previewCacheKey(for item: MediaItem, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) -> String {
        mediaPipeline.previewCacheKey(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
    }

    func inMemoryPreviewImage(for item: MediaItem, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) -> CGImage? {
        mediaPipeline.inMemoryPreviewImage(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
    }

    func inMemoryFullRAWImage(for item: MediaItem) -> CGImage? {
        if let displayedFullRAW, displayedFullRAW.itemID == item.id {
            return displayedFullRAW.bitmap.image
        }
        // Observe cache changes even though the cache itself is not observable.
        _ = loadedFullRAWItemIDs.contains(item.id)
        return mediaPipeline.inMemoryFullRAWImage(for: item)
    }

    func cachedPreviewImage(for item: MediaItem, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) async -> CGImage? {
        await mediaPipeline.cachedPreviewImage(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
    }

    func cachedFullRAWImage(for item: MediaItem) async -> CGImage? {
        await mediaPipeline.cachedFullRAWImage(for: item)
    }

    func loadPreviewImage(for item: MediaItem, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) async -> CGImage? {
        await mediaPipeline.loadPreviewImage(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
    }

    func loadPreviewImageData(for item: MediaItem, maxPixelSize: Int = MediaPipeline.filmstripPreviewSize) async -> Data? {
        await mediaPipeline.loadPreviewImageData(for: item, previewSource: previewSource, maxPixelSize: maxPixelSize)
    }

    func isLoadingFullRAW(for item: MediaItem) -> Bool {
        loadingFullRAWItemIDs.contains(item.id)
    }

    func isFullRAWLoaded(for item: MediaItem) -> Bool {
        return inMemoryFullRAWImage(for: item) != nil
    }

    func canDisplayFullRAW(for item: MediaItem) -> Bool {
        item.hasRAWFile && (!item.isMediaPair || previewSource != .preferRaster)
    }

    func previewRepresentation(for item: MediaItem) -> PreviewRepresentation {
        if item.isStandaloneJPEG && storageVolumeProfile == .networkShare && previewSource == .automatic {
            return .cameraPreview
        }
        if item.preferredFile(for: previewSource).formatKind == .raster {
            return .raster
        }
        if isFullRAWLoaded(for: item) { return .fullRAW }
        return item.isMediaPair && previewSource == .automatic ? .cameraPreview : .rawPreview
    }

    private func handleFullRAWCacheEviction(forKey key: String) {
        guard mediaPipeline.decodedCache.image(forKey: key) == nil else { return }
        let matchingIDs = loadedFullRAWCacheKeys.compactMap { entry in
            entry.value == key ? entry.key : nil
        }
        for id in matchingIDs {
            loadedFullRAWItemIDs.remove(id)
            loadedFullRAWCacheKeys.removeValue(forKey: id)
        }
    }

    private func pruneEvictedFullRAWIDs() {
        guard !loadedFullRAWItemIDs.isEmpty else { return }
        var evictedIDs: [String] = []
        for id in loadedFullRAWItemIDs {
            if let key = loadedFullRAWCacheKeys[id] {
                if mediaPipeline.decodedCache.image(forKey: key) == nil {
                    evictedIDs.append(id)
                }
            } else {
                evictedIDs.append(id)
            }
        }
        for id in evictedIDs {
            loadedFullRAWItemIDs.remove(id)
            loadedFullRAWCacheKeys.removeValue(forKey: id)
        }
    }

    func holdFullRAWForDisplay(_ image: CGImage, for item: MediaItem) {
        guard displayedFullRAW?.bitmap.image !== image else { return }
        holdFullRAWForDisplay(imageCache.holdForDisplay(image), for: item)
    }

    private func holdFullRAWForDisplay(_ bitmap: DecodedImageCache.DisplayImage, for item: MediaItem) {
        guard viewMode == .filmstrip, selectedItem?.id == item.id,
              canDisplayFullRAW(for: item) else { return }
        displayedFullRAW = (item.id, bitmap)
    }

    func loadFullRAW(
        for item: MediaItem, onFailure: (FullRAWFailure) -> Void = { _ in }
    ) async -> CGImage? {
        pruneEvictedFullRAWIDs()
        let folder = folderOpenGeneration
        let generation = cacheGeneration
        let image: CGImage
        if let existing = inMemoryFullRAWImage(for: item) {
            image = existing
            holdFullRAWForDisplay(image, for: item)
        } else {
            loadingFullRAWItemIDs.insert(item.id)
            defer { loadingFullRAWItemIDs.remove(item.id) }
            guard let result = await mediaPipeline.fullRAWResult(for: item),
                  !Task.isCancelled, folder == folderOpenGeneration, generation == cacheGeneration else { return nil }
            switch result {
            case .success(let decoded):
                image = decoded.image
                holdFullRAWForDisplay(decoded, for: item)
            case .failure(let error):
                onFailure(error)
                return nil
            }
        }

        loadedFullRAWCacheKeys[item.id] = mediaPipeline.fullRAWCacheKey(for: item)
        loadedFullRAWItemIDs.insert(item.id)
        return image
    }


    func cancelThumbnail(for item: MediaItem, maxPixelSize: Int = 360) {
        mediaPipeline.cancelThumbnail(for: item, previewSource: thumbnailSource, maxPixelSize: maxPixelSize)
    }

    func openFolder(at url: URL, lazySidecars: Bool? = nil) throws {
        activeFolderOpenTask?.cancel()
        activeFolderOpenTask = nil
        teardownBox.setExclusiveOpenTask(nil)
        exclusiveOperationGeneration &+= 1
        if let lazySidecars {
            self.isLazySidecarHydrationEnabled = lazySidecars
        }
        do {
            let (resolvedURL, updatedRecents) = try folderAccessService.beginAccessingAndRecordFolder(at: url)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.standardizedFileURL.path, isDirectory: &isDir), isDir.boolValue else {
                folderAccessService.stopAccessingCurrentFolder()
                throw CocoaError(.fileReadNoSuchFile)
            }
            try applyOpenedFolder(resolvedURL: resolvedURL, updatedRecents: updatedRecents)
        } catch {
            self.lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    func reopenRecentFolder(_ recentFolder: RecentFolder, lazySidecars: Bool? = nil) throws {
        activeFolderOpenTask?.cancel()
        activeFolderOpenTask = nil
        teardownBox.setExclusiveOpenTask(nil)
        exclusiveOperationGeneration &+= 1
        if let lazySidecars {
            self.isLazySidecarHydrationEnabled = lazySidecars
        }
        do {
            let (resolvedURL, updatedRecents) = try folderAccessService.resolveAndAccess(recentFolder: recentFolder)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: resolvedURL.standardizedFileURL.path, isDirectory: &isDir), isDir.boolValue else {
                folderAccessService.stopAccessingCurrentFolder()
                throw CocoaError(.fileReadNoSuchFile)
            }
            try applyOpenedFolder(resolvedURL: resolvedURL, updatedRecents: updatedRecents)
        } catch {
            self.lastErrorMessage = error.localizedDescription
            throw error
        }
    }

    func reopenRecentFolderAsync(_ recentFolder: RecentFolder, lazySidecars: Bool = true) async throws {
        try await runExclusiveFolderOperation { [weak self] opGeneration in
            guard let self else { return }
            let (resolvedURL, updatedRecents) = try await self.folderAccessService.resolveAndAccessAsync(recentFolder: recentFolder)
            try await self.openResolvedFolderWithCleanup(
                resolvedURL: resolvedURL,
                updatedRecents: updatedRecents,
                lazySidecars: lazySidecars,
                opGeneration: opGeneration
            )
        }
    }

    func openFolderAsync(at url: URL, lazySidecars: Bool = true) async throws {
        try await runExclusiveFolderOperation { [weak self] opGeneration in
            guard let self else { return }
            let (resolvedURL, updatedRecents) = try await self.folderAccessService.beginAccessingAndRecordFolderAsync(at: url)
            try await self.openResolvedFolderWithCleanup(
                resolvedURL: resolvedURL,
                updatedRecents: updatedRecents,
                lazySidecars: lazySidecars,
                opGeneration: opGeneration
            )
        }
    }

    private func openResolvedFolderWithCleanup(
        resolvedURL: URL,
        updatedRecents: [RecentFolder],
        lazySidecars: Bool,
        opGeneration: UInt64
    ) async throws {
        do {
            try Task.checkCancellation()
            try await openResolvedFolderAsync(
                resolvedURL: resolvedURL,
                updatedRecents: updatedRecents,
                lazySidecars: lazySidecars,
                opGeneration: opGeneration
            )
        } catch is CancellationError {
            cleanupCancelledOrFailedOpen(resolvedURL: resolvedURL, opGeneration: opGeneration)
        } catch {
            cleanupCancelledOrFailedOpen(resolvedURL: resolvedURL, opGeneration: opGeneration)
            throw error
        }
    }

    private func cleanupCancelledOrFailedOpen(resolvedURL: URL, opGeneration: UInt64) {
        let standardized = resolvedURL.standardizedFileURL
        if exclusiveOperationGeneration == opGeneration {
            DirectoryListingCache.shared.clear(under: resolvedURL)
            if pendingOpeningFolderURL?.standardizedFileURL == standardized {
                pendingOpeningFolderURL = nil
            }
            folderAccessService.stopAccessingCurrentFolder()
            if currentFolderURL?.standardizedFileURL == standardized {
                resetStateForFolderTransition(clearDirectoryCache: true, clearSelection: true, clearItems: true)
                currentFolderURL = nil
                itemsAreCanonicallySortedByFileNameAscending = false
            } else if currentFolderURL != nil && items.isEmpty {
                currentFolderURL = nil
            }
        } else if currentFolderURL?.standardizedFileURL != standardized
                    && pendingOpeningFolderURL?.standardizedFileURL != standardized {
            DirectoryListingCache.shared.clear(under: resolvedURL)
        }
    }

    private func openResolvedFolderAsync(
        resolvedURL: URL,
        updatedRecents: [RecentFolder],
        lazySidecars: Bool,
        opGeneration: UInt64
    ) async throws {
        if pendingWritesCount > 0 {
            await flushPendingWrites()
        }
        guard exclusiveOperationGeneration == opGeneration, !Task.isCancelled else {
            throw CancellationError()
        }
        let generation = resetStateForFolderTransition(clearDirectoryCache: true, clearSelection: true, clearItems: true)
        pendingOpeningFolderURL = resolvedURL
        DirectoryListingCache.shared.clear(under: resolvedURL)
        _ = await metadataSyncStore.loadActiveFolderRecords(under: resolvedURL)
        guard exclusiveOperationGeneration == opGeneration, !Task.isCancelled else {
            throw CancellationError()
        }
        self.isLazySidecarHydrationEnabled = lazySidecars
        self.isDiscovering = true
        self.openFolderProgress = 0.0
        defer {
            if self.folderOpenGeneration == generation {
                self.isDiscovering = false
                self.openFolderProgress = nil
                if self.pendingOpeningFolderURL?.standardizedFileURL == resolvedURL.standardizedFileURL {
                    self.pendingOpeningFolderURL = nil
                }
            }
        }

        var accumulatedItems: [MediaItem] = []
        var pendingMetadataBatch: [MediaItem] = []
        var lastPublishedTime = Date.distantPast
        var hasSetCurrentFolder = false
        var hasUnpublishedItems = false

        let detectedProfile = await StorageVolumeDetector.detectProfileAsync(for: resolvedURL)
        guard self.folderOpenGeneration == generation, !Task.isCancelled else {
            throw CancellationError()
        }
        self.storageVolumeProfile = detectedProfile
        await applyActiveVolumeProfileAsync()

        let stream = MediaDiscovery.streamDiscoveredItems(
            from: resolvedURL,
            mode: subfolderMode,
            storageRootURL: storageRootURL
        )

        do {
            for try await batch in stream {
                guard self.folderOpenGeneration == generation, !Task.isCancelled else {
                    throw CancellationError()
                }
                if !hasSetCurrentFolder {
                    self.recentFolders = updatedRecents
                    self.currentFolderURL = resolvedURL
                    self.pendingOpeningFolderURL = nil
                    hasSetCurrentFolder = true
                }
                accumulatedItems.append(contentsOf: batch.items)
                pendingMetadataBatch.append(contentsOf: batch.items)
                hasUnpublishedItems = true

                let now = Date()
                if now.timeIntervalSince(lastPublishedTime) >= 0.25 {
                    lastPublishedTime = now
                    let snapshot = accumulatedItems
                    let sortedSnapshot = await Task.detached(priority: .userInitiated) {
                        snapshot.sorted(by: Self.fileNameAscendingComparator)
                    }.value
                    guard self.folderOpenGeneration == generation, !Task.isCancelled else {
                        throw CancellationError()
                    }
                    if !pendingMetadataBatch.isEmpty {
                        self.initializeMetadata(for: pendingMetadataBatch)
                        pendingMetadataBatch.removeAll()
                    }
                    self.itemsAreCanonicallySortedByFileNameAscending = true
                    self.items = sortedSnapshot
                    hasUnpublishedItems = false
                    self.openFolderProgress = batch.progress
                    await Task.yield()
                }
            }
        } catch {
            if error is CancellationError || Task.isCancelled || self.folderOpenGeneration != generation {
                throw CancellationError()
            }
            if self.folderOpenGeneration == generation {
                self.lastErrorMessage = error.localizedDescription
            }
            throw error
        }

        guard self.folderOpenGeneration == generation, !Task.isCancelled else {
            throw CancellationError()
        }

        if !hasSetCurrentFolder {
            self.recentFolders = updatedRecents
            self.currentFolderURL = resolvedURL
            self.pendingOpeningFolderURL = nil
        }

        if !pendingMetadataBatch.isEmpty {
            self.initializeMetadata(for: pendingMetadataBatch)
            pendingMetadataBatch.removeAll()
        }
        if hasUnpublishedItems || accumulatedItems.count != self.items.count {
            let snapshot = accumulatedItems
            let sortedSnapshot = await Task.detached(priority: .userInitiated) {
                snapshot.sorted(by: Self.fileNameAscendingComparator)
            }.value
            guard self.folderOpenGeneration == generation, !Task.isCancelled else {
                throw CancellationError()
            }
            self.itemsAreCanonicallySortedByFileNameAscending = true
            self.items = sortedSnapshot
        }
        self.openFolderProgress = 1.0
        self.refreshDerivedCounts()

        self.lastErrorMessage = nil
        if !isSyncSuspended {
            scheduleFlushPendingWrites()
        }
        warmThumbnailAspectRatios(for: self.items)
        startBackgroundExifPreloading(for: self.items)
    }

    func removeRecentFolder(_ recentFolder: RecentFolder) {
        self.recentFolders = folderAccessService.removeRecentFolder(id: recentFolder.id)
    }

    private func applyOpenedFolder(resolvedURL: URL, updatedRecents: [RecentFolder]) throws {
        clearZoomLock()
        self.isDiscovering = true
        defer { self.isDiscovering = false }
        do {
            self.storageVolumeProfile = StorageVolumeDetector.detectProfile(for: resolvedURL)
            applyActiveVolumeProfile()
            if let outgoingFolderURL = self.currentFolderURL {
                DirectoryListingCache.shared.clear(under: outgoingFolderURL)
            }
            DirectoryListingCache.shared.clear(under: resolvedURL)
            let discoveredItems = try discoverItems(in: resolvedURL.standardizedFileURL, mode: subfolderMode)
                .sorted(by: Self.fileNameAscendingComparator)
            resetStateForFolderTransition(clearDirectoryCache: false, clearSelection: true, clearItems: false)
            self.recentFolders = updatedRecents
            self.currentFolderURL = resolvedURL
            initializeMetadata(for: discoveredItems)
            self.itemsAreCanonicallySortedByFileNameAscending = true
            self.items = discoveredItems
            warmThumbnailAspectRatios(for: self.items)
            self.lastErrorMessage = nil
            if !isSyncSuspended {
                scheduleFlushPendingWrites()
            }
            startBackgroundExifPreloading(for: self.items)
        } catch {
            DirectoryListingCache.shared.clear(under: resolvedURL)
            folderAccessService.stopAccessingCurrentFolder()
            throw error
        }
    }

    /// Sets the subfolder mode and re-discovers items asynchronously off `@MainActor`
    /// and off Swift's cooperative thread pool via `MediaDiscovery.discoverItemsAsync`.
    func setSubfolderMode(_ mode: SubfolderMode) async throws {
        self.subfolderMode = mode
        try await rediscoverItemsForSubfolderModeChange()
    }

    private func rediscoverItemsForSubfolderModeChange() async throws {
        try await runExclusiveFolderOperation { [weak self] _ in
            guard let self else { return }
            guard let currentFolderURL = self.currentFolderURL else { return }
            let rootURL = currentFolderURL.standardizedFileURL
            let mode = self.subfolderMode
            let storeURL = self.storageRootURL
            let preservedSelectedID = self.selectedItemID
            var activeGeneration = self.folderOpenGeneration

            self.cancelPendingPrefetch()
            self.backgroundExifTask?.cancel()
            self.backgroundExifTask = nil
            self.teardownBox.setTask(nil, forKey: .backgroundExif)
            self.isExifPreloading = false
            DirectoryListingCache.shared.clear(under: rootURL)

            self.isDiscovering = true
            defer {
                if self.folderOpenGeneration == activeGeneration {
                    self.isDiscovering = false
                }
            }
            do {
                _ = await self.metadataSyncStore.loadActiveFolderRecords(under: rootURL)
                let discoveredItems = try await MediaDiscovery.discoverItemsAsync(
                    in: rootURL,
                    mode: mode,
                    storageRootURL: storeURL
                )
                let sortedItems = await Task.detached(priority: .userInitiated) {
                    discoveredItems.sorted(by: Self.fileNameAscendingComparator)
                }.value
                guard !Task.isCancelled,
                      self.folderOpenGeneration == activeGeneration,
                      self.subfolderMode == mode,
                      self.currentFolderURL == currentFolderURL else {
                    return
                }

                activeGeneration = self.resetStateForFolderTransition(clearDirectoryCache: false, clearSelection: false, clearItems: false)
                self.initializeMetadata(for: sortedItems)
                self.itemsAreCanonicallySortedByFileNameAscending = true
                self.items = sortedItems
                if let preservedSelectedID, self.cullingSequence.index(for: preservedSelectedID) != nil {
                    self.selectedItemID = preservedSelectedID
                } else {
                    self.selectedItemID = nil
                    self.clearZoomLock()
                }
                if !self.isSyncSuspended {
                    self.scheduleFlushPendingWrites()
                }
                self.warmThumbnailAspectRatios(for: self.items)
                self.startBackgroundExifPreloading(for: self.items)
            } catch {
                if !(error is CancellationError) {
                    self.lastErrorMessage = error.localizedDescription
                }
                throw error
            }
        }
    }

    func initializeMetadata(for items: [MediaItem]) {
        metadataSyncEngine.initializeMetadata(for: items, isLazy: isLazySidecarHydrationEnabled)
        refreshDerivedCounts()
    }

    func hydrateMetadata(for item: MediaItem, refreshCounts: Bool = true) async {
        await metadataSyncEngine.hydrateMetadata(for: item, refreshCounts: refreshCounts)
    }

    func startBackgroundSidecarHydration() {
        metadataSyncEngine.startBackgroundSidecarHydration(for: items)
    }

    func waitForBackgroundHydration() async {
        await metadataSyncEngine.waitForBackgroundHydration()
    }

    func toggleSubfolderMode() async throws {
        let next: SubfolderMode = (subfolderMode == .immediate) ? .recursive : .immediate
        try await setSubfolderMode(next)
    }

    func discoverItems(in rootURL: URL, mode: SubfolderMode) throws -> [MediaItem] {
        try MediaDiscovery.discoverItems(in: rootURL, mode: mode, storageRootURL: storageRootURL)
    }

    typealias DiscoveredBatch = MediaDiscovery.DiscoveredBatch

    nonisolated static func discoverItems(
        inSingleDirectory directoryURL: URL,
        rootURL: URL,
        fileManager: FileManager = FileManager()
    ) throws -> [MediaItem] {
        try MediaDiscovery.discoverItems(
            inSingleDirectory: directoryURL,
            rootURL: rootURL,
            fileManager: fileManager
        )
    }

    nonisolated static func discoverItems(
        in rootURL: URL,
        mode: SubfolderMode,
        storageRootURL: URL,
        fileManager: FileManager = FileManager()
    ) throws -> [MediaItem] {
        try MediaDiscovery.discoverItems(
            in: rootURL,
            mode: mode,
            storageRootURL: storageRootURL,
            fileManager: fileManager
        )
    }

    nonisolated static func mediaItemSortComparator(lhs: MediaItem, rhs: MediaItem) -> Bool {
        MediaDiscovery.mediaItemSortComparator(lhs: lhs, rhs: rhs)
    }

    nonisolated static func streamDiscoveredItems(
        from rootURL: URL,
        mode: SubfolderMode,
        storageRootURL: URL,
        fileManagerFactory: (@Sendable () -> FileManager)? = nil
    ) -> AsyncThrowingStream<DiscoveredBatch, Error> {
        MediaDiscovery.streamDiscoveredItems(
            from: rootURL,
            mode: mode,
            storageRootURL: storageRootURL,
            fileManagerFactory: fileManagerFactory
        )
    }
}
