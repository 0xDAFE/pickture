import Foundation
import Observation
import OSLog

/// Bounded LIFO queue for cell on-demand metadata hydration requests with cooperative task cancellation
/// and off-actor concurrent execution.
actor HydrationQueueActor {
    private var maxConcurrentWorkers: Int
    private var activeWorkers: Int = 0

    private struct PendingRequest {
        let id: String
        let token: UUID
        let highPriority: Bool
        let execute: @Sendable () async -> Void
        let cancel: @Sendable () -> Void
    }

    private var pendingQueue: [PendingRequest] = []
    private var activeTasks: [String: (token: UUID, task: Task<Void, Never>)] = [:]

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

    var pendingCount: Int {
        pendingQueue.count
    }

    var activeCount: Int {
        activeWorkers
    }

    func enqueue<T: Sendable>(
        id: String,
        highPriority: Bool = true,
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
                    highPriority: highPriority,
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
                if highPriority {
                    // LIFO: newest visible cell is placed at the front of the queue
                    pendingQueue.insert(request, at: 0)
                } else {
                    // FIFO back-of-queue for background hydration so visible cells preempt
                    pendingQueue.append(request)
                }
                pump()
            }
        } onCancel: {
            Task.detached { [weak self] in
                await self?.cancel(id: id, token: token)
            }
        }
    }

    func cancel(id: String) {
        if let idx = pendingQueue.firstIndex(where: { $0.id == id }) {
            let removed = pendingQueue.remove(at: idx)
            removed.cancel()
        }
        if let entry = activeTasks.removeValue(forKey: id) {
            entry.task.cancel()
        }
    }

    private func cancel(id: String, token: UUID) {
        if let idx = pendingQueue.firstIndex(where: { $0.id == id && $0.token == token }) {
            let removed = pendingQueue.remove(at: idx)
            removed.cancel()
        }
        if let entry = activeTasks[id], entry.token == token {
            activeTasks.removeValue(forKey: id)
            entry.task.cancel()
        }
    }

    func cancelAll() {
        for request in pendingQueue {
            request.cancel()
        }
        pendingQueue.removeAll()
        for (_, entry) in activeTasks {
            entry.task.cancel()
        }
        activeTasks.removeAll()
    }

    private func pump() {
        while activeWorkers < maxConcurrentWorkers && !pendingQueue.isEmpty {
            let next = pendingQueue.removeFirst()
            activeWorkers += 1
            let itemID = next.id
            let token = next.token
            let execute = next.execute
            let workerPriority: TaskPriority = next.highPriority ? .userInitiated : .utility

            // Launch detached so worker execution never inherits HydrationQueueActor isolation
            // under Swift 6.2 Approachable Concurrency (NonisolatedNonsendingByDefault).
            let workerTask = Task.detached(priority: workerPriority) { [weak self] in
                await execute()
                await self?.workerDidFinish(id: itemID, token: token)
            }
            activeTasks[itemID] = (token: token, task: workerTask)
        }
    }

    private func workerDidFinish(id: String, token: UUID) {
        activeWorkers = max(0, activeWorkers - 1)
        if activeTasks[id]?.token == token {
            activeTasks.removeValue(forKey: id)
        }
        pump()
    }
}

@MainActor
@Observable
final class MetadataSyncEngine {
    @ObservationIgnored
    private static let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.pickture", category: "sync")

    let syncStore: MetadataSyncStore

    // MARK: - In-Memory Caches & Sync State

    private(set) var metadataByItemID: [String: CurationMetadata] = [:]
    private(set) var syncStateByItemID: [String: SyncState] = [:]
    private(set) var baseSnapshotByItemID: [String: BaseSnapshot] = [:]
    private(set) var conflictsByItemID: [String: MetadataConflict] = [:]
    private(set) var currentItems: [MediaItem] = []

    // Incremental O(1) summary counters maintained alongside syncStateByItemID
    private(set) var pendingWritesCount: Int = 0
    private(set) var conflictedItemsCount: Int = 0
    private(set) var syncErrorItemsCount: Int = 0
    private(set) var loadingItemsCount: Int = 0

    @ObservationIgnored
    private(set) var flushingItemIDs: Set<String> = []

    private func setSyncState(_ newState: SyncState?, for itemID: String) {
        let oldState = syncStateByItemID[itemID]
        if oldState == newState { return }
        if let oldState {
            switch oldState {
            case .pendingWrite: pendingWritesCount = max(0, pendingWritesCount - 1)
            case .conflicted: conflictedItemsCount = max(0, conflictedItemsCount - 1)
            case .syncError: syncErrorItemsCount = max(0, syncErrorItemsCount - 1)
            case .loading: loadingItemsCount = max(0, loadingItemsCount - 1)
            case .synced: break
            }
        }
        if let newState {
            syncStateByItemID[itemID] = newState
            switch newState {
            case .pendingWrite: pendingWritesCount += 1
            case .conflicted: conflictedItemsCount += 1
            case .syncError: syncErrorItemsCount += 1
            case .loading: loadingItemsCount += 1
            case .synced: break
            }
        } else {
            syncStateByItemID.removeValue(forKey: itemID)
        }
    }

    private func clearAllSyncStates() {
        syncStateByItemID.removeAll()
        pendingWritesCount = 0
        conflictedItemsCount = 0
        syncErrorItemsCount = 0
        loadingItemsCount = 0
    }

    /// Returns `true` only when the item is awaiting initial sidecar hydration and is NOT currently
    /// being flushed to disk, preventing SwiftUI cells from triggering concurrent reads mid-write.
    func needsHydration(forItemID itemID: String) -> Bool {
        syncStateByItemID[itemID] == .loading && !flushingItemIDs.contains(itemID)
    }

    // MARK: - Flush Queue & Debounce Configuration

    var flushDebounceNanoseconds: UInt64 = 500_000_000
    var simulatedFlushDelayNanoseconds: UInt64 = 0
    private(set) var storageVolumeProfile: StorageVolumeProfile = .internalSSD
    private(set) var isHighSpeedLAN: Bool = false

    @ObservationIgnored
    let hydrationQueue: HydrationQueueActor

    @ObservationIgnored
    private(set) var inFlightHydrations: [String: Task<Void, Never>] = [:]

    var hydrationBatchDebounceNanoseconds: UInt64 = 300_000_000

    @ObservationIgnored
    private(set) var pendingHydrationBatch: [HydrationResult] = []

    @ObservationIgnored
    private var debouncedHydrationFlushTask: Task<Void, Never>? = nil

    func setStorageVolumeProfile(_ profile: StorageVolumeProfile, isHighSpeedLAN: Bool = false) {
        self.storageVolumeProfile = profile
        self.isHighSpeedLAN = isHighSpeedLAN
        let workers = profile.effectiveSidecarHydrationWorkers(isHighSpeedLAN: isHighSpeedLAN)
        Task { [hydrationQueue] in
            await hydrationQueue.setMaxConcurrentWorkers(workers)
        }
    }

    var isSyncSuspended: Bool = false {
        didSet {
            if !isSyncSuspended {
                scheduleFlushPendingWrites()
            }
        }
    }

    private(set) var isFlushingPendingWrites: Bool = false

    @ObservationIgnored
    private var debouncedFlushTask: Task<Void, Never>? = nil

    @ObservationIgnored
    private var activeFlushTask: Task<Void, Never>? = nil

    @ObservationIgnored
    private var backgroundHydrationTask: Task<Void, Never>? = nil

    @ObservationIgnored
    private var pendingStoreTask: Task<Void, Never>? = nil

    func enqueueStoreOperation(_ operation: @escaping @Sendable () async -> Void) {
        let previous = pendingStoreTask
        pendingStoreTask = Task.detached(priority: .utility) {
            _ = await previous?.value
            await operation()
        }
    }

    func waitForPendingStoreWrites() async {
        await pendingStoreTask?.value
    }

    // MARK: - Integrations & Observation Callbacks

    @ObservationIgnored
    var itemsProvider: (() -> [MediaItem])?

    @ObservationIgnored
    var onStateChange: (() -> Void)?

    @ObservationIgnored
    var onSyncError: ((Error, MediaItem) -> Void)?

    @ObservationIgnored
    var onExifDiscovered: ((String, ExifMetadata) -> Void)?

    @ObservationIgnored
    var existingExifProvider: ((String) -> ExifMetadata?)?

    // MARK: - Initialization

    init(storeDirectoryURL: URL) {
        self.syncStore = MetadataSyncStore(storeDirectoryURL: storeDirectoryURL)
        self.hydrationQueue = HydrationQueueActor(maxConcurrentWorkers: StorageVolumeProfile.internalSSD.defaultSidecarHydrationWorkers)
    }

    init(syncStore: MetadataSyncStore) {
        self.syncStore = syncStore
        self.hydrationQueue = HydrationQueueActor(maxConcurrentWorkers: StorageVolumeProfile.internalSSD.defaultSidecarHydrationWorkers)
    }

    func resolvedItems(_ items: [MediaItem]? = nil) -> [MediaItem] {
        if let items { return items }
        if let fromProvider = itemsProvider?() { return fromProvider }
        return currentItems
    }

    // MARK: - Summary States (O(1))

    var syncSummaryState: SyncState {
        if conflictedItemsCount > 0 {
            return .conflicted
        }
        if syncErrorItemsCount > 0 {
            return .syncError
        }
        if loadingItemsCount > 0 {
            return .loading
        }
        if pendingWritesCount > 0 {
            return .pendingWrite
        }
        return .synced
    }

    var syncSummaryBadgeText: String {
        let conflicts = conflictedItemsCount
        if conflicts > 0 {
            return "\(conflicts) Conflict\(conflicts == 1 ? "" : "s")"
        }
        let errors = syncErrorItemsCount
        if errors > 0 {
            return "\(errors) Error\(errors == 1 ? "" : "s")"
        }
        let pending = pendingWritesCount
        if pending > 0 {
            return "\(pending) Pending"
        }
        return "Synced"
    }

    func conflictedItems(from items: [MediaItem]) -> [MediaItem] {
        items.filter { syncState(for: $0.id) == .conflicted }
    }

    var conflictedItems: [MediaItem] {
        conflictedItems(from: resolvedItems())
    }

    func activeConflictItem(selectedItemID: String?, from items: [MediaItem]) -> MediaItem? {
        let conflicted = conflictedItems(from: items)
        guard let selectedItemID else { return conflicted.first }
        return items.first { $0.id == selectedItemID } ?? conflicted.first
    }

    func activeConflictItem(selectedItemID: String?) -> MediaItem? {
        activeConflictItem(selectedItemID: selectedItemID, from: resolvedItems())
    }

    // MARK: - Curation Metadata, Sync State & Conflict Queries

    func curationMetadata(for itemID: String) -> CurationMetadata {
        if let local = metadataByItemID[itemID] {
            return local
        }
        if let persisted = syncStore.cachedRecord(for: itemID) {
            return persisted.metadata
        }
        return CurationMetadata()
    }

    func curationMetadata(for item: MediaItem) -> CurationMetadata {
        curationMetadata(for: item.id)
    }

    func syncState(for itemID: String) -> SyncState {
        if let state = syncStateByItemID[itemID] {
            return state
        }
        if let persisted = syncStore.cachedRecord(for: itemID) {
            return persisted.syncState
        }
        return .synced
    }

    func syncState(for item: MediaItem) -> SyncState {
        syncState(for: item.id)
    }

    func baseSnapshot(for itemID: String) -> BaseSnapshot? {
        if let local = baseSnapshotByItemID[itemID] {
            return local
        }
        return syncStore.cachedRecord(for: itemID)?.baseSnapshot
    }

    func baseSnapshot(for item: MediaItem) -> BaseSnapshot? {
        baseSnapshot(for: item.id)
    }

    func conflict(for itemID: String) -> MetadataConflict? {
        if let local = conflictsByItemID[itemID] {
            return local
        }
        return syncStore.cachedRecord(for: itemID)?.conflict
    }

    func conflict(for item: MediaItem) -> MetadataConflict? {
        conflict(for: item.id)
    }

    // MARK: - Optimistic Curation Staging

    func stagePendingMetadata(_ metadata: CurationMetadata, for item: MediaItem) {
        updateCurationMetadata(metadata, for: item)
    }

    func updateCurationMetadata(_ metadata: CurationMetadata, for item: MediaItem) {
        updateCurationMetadata(metadata, for: item.id)
    }

    func updateCurationMetadata(_ metadata: CurationMetadata, for itemID: String) {
        let base = baseSnapshot(for: itemID)
        metadataByItemID[itemID] = metadata
        setSyncState(.pendingWrite, for: itemID)
        conflictsByItemID.removeValue(forKey: itemID)
        enqueueStoreOperation { [syncStore] in
            await syncStore.stagePendingWrite(metadata, baseSnapshot: base, for: itemID)
        }
        onStateChange?()

        if !isSyncSuspended {
            scheduleFlushPendingWrites()
        }
    }

    // MARK: - Flush Queue & Sidecar Writes

    func scheduleFlushPendingWrites() {
        guard !isSyncSuspended else { return }
        debouncedFlushTask?.cancel()
        debouncedFlushTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if self.flushDebounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: self.flushDebounceNanoseconds)
            }
            guard !Task.isCancelled else { return }
            self.debouncedFlushTask = nil
            await self.flushPendingWrites()
        }
    }

    func flushPendingWrites() async {
        debouncedFlushTask?.cancel()
        debouncedFlushTask = nil
        while !Task.isCancelled {
            if let existing = activeFlushTask {
                await existing.value
            } else {
                let allItems = resolvedItems()
                let pendingCount = allItems.filter { syncState(for: $0.id) == .pendingWrite }.count
                guard pendingCount > 0 else { break }

                let task = Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isFlushingPendingWrites = true
                    defer {
                        self.isFlushingPendingWrites = false
                        self.activeFlushTask = nil
                    }
                    await self.performPendingWritesFlush()
                }
                activeFlushTask = task
                await withTaskCancellationHandler {
                    await task.value
                } onCancel: {
                    task.cancel()
                }
            }
            let remainingPending = resolvedItems().contains { syncState(for: $0.id) == .pendingWrite }
            if !remainingPending {
                break
            }
        }
    }

    func flushPendingWrites(in items: [MediaItem]) async {
        currentItems = items
        await flushPendingWrites()
    }

    private struct FlushTaskResult: Sendable {
        let item: MediaItem
        let pendingCuration: CurationMetadata
        let outcome: Result<FlushOutcome, Error>
    }

    private func performPendingWritesFlush() async {
        while !Task.isCancelled {
            let pending = resolvedItems().filter { syncState(for: $0.id) == .pendingWrite }
            guard !pending.isEmpty else { break }

            let maxWorkers = max(1, storageVolumeProfile.defaultSidecarWriteWorkers)

            if simulatedFlushDelayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: simulatedFlushDelayNanoseconds)
            }
            if Task.isCancelled { break }

            var startedItemIDs: Set<String> = []
            defer {
                for id in startedItemIDs {
                    flushingItemIDs.remove(id)
                }
            }

            await withTaskGroup(of: FlushTaskResult.self) { group in
                var inFlight = 0
                for item in pending {
                    if Task.isCancelled { break }
                    guard syncState(for: item.id) == .pendingWrite else { continue }

                    let pendingCuration = curationMetadata(for: item.id)
                    let base = baseSnapshot(for: item.id)

                    // Track flushing state BEFORE transitioning to .loading so cells do not
                    // launch concurrent hydration reads against the file being written.
                    flushingItemIDs.insert(item.id)
                    startedItemIDs.insert(item.id)
                    setSyncState(.loading, for: item.id)
                    onStateChange?()

                    if inFlight >= maxWorkers {
                        if let result = await group.next() {
                            inFlight -= 1
                            startedItemIDs.remove(result.item.id)
                            await self.applyFlushResult(result)
                        }
                    }

                    inFlight += 1
                    group.addTask {
                        do {
                            let outcome = try await Self.performDiskFlush(
                                item: item,
                                pendingCuration: pendingCuration,
                                base: base
                            )
                            return FlushTaskResult(item: item, pendingCuration: pendingCuration, outcome: .success(outcome))
                        } catch {
                            return FlushTaskResult(item: item, pendingCuration: pendingCuration, outcome: .failure(error))
                        }
                    }
                }

                while let result = await group.next() {
                    startedItemIDs.remove(result.item.id)
                    await self.applyFlushResult(result)
                }
            }
        }
    }

    private func applyFlushResult(_ result: FlushTaskResult) async {
        let item = result.item
        flushingItemIDs.remove(item.id)

        let currentState = syncStateByItemID[item.id]
        if currentState != .loading {
            // The user re-edited this item while the flush was in flight (e.g. 3★ -> 5★).
            // Always advance baseSnapshot on disk write success so the subsequent flush
            // compares against the bytes just written instead of triggering a false self-conflict.
            if case .success(.success(let newBase)) = result.outcome {
                baseSnapshotByItemID[item.id] = newBase
                if currentState == .pendingWrite, let latestLocal = metadataByItemID[item.id] {
                    await syncStore.stagePendingWrite(latestLocal, baseSnapshot: newBase, for: item.id)
                }
            }
            return
        }

        switch result.outcome {
        case .success(let outcome):
            switch outcome {
            case .conflict(let conflict):
                setSyncState(.conflicted, for: item.id)
                conflictsByItemID[item.id] = conflict
                await syncStore.recordConflict(conflict, for: item.id)

            case .success(let newBase):
                metadataByItemID[item.id] = newBase.metadata
                baseSnapshotByItemID[item.id] = newBase
                setSyncState(.synced, for: item.id)
                conflictsByItemID.removeValue(forKey: item.id)
                await syncStore.markSynced(for: item.id, baseSnapshot: newBase)
            }
            onStateChange?()

        case .failure(let error):
            let nsError = error as NSError
            let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            Self.logger.error("Flush error on \(item.displayFileName, privacy: .public): domain=\(nsError.domain, privacy: .public) code=\(nsError.code) underlying=\(underlying?.domain ?? "none", privacy: .public)(\(underlying?.code ?? -1)) desc=\(error.localizedDescription, privacy: .public)")

            setSyncState(.syncError, for: item.id)
            await syncStore.updateSyncState(.syncError, for: item.id)
            onSyncError?(error, item)
            onStateChange?()
        }
    }

    func flushPendingWrite(for itemID: String, in items: [MediaItem]) async throws {
        guard let item = items.first(where: { $0.id == itemID }) else { return }
        try await flushPendingWrite(for: item)
    }

    func flushPendingWrite(for itemID: String) async throws {
        guard let item = resolvedItems().first(where: { $0.id == itemID }) else { return }
        try await flushPendingWrite(for: item)
    }

    enum FlushOutcome: Sendable {
        case conflict(MetadataConflict)
        case success(BaseSnapshot)
    }

    @concurrent
    static func performDiskFlush(
        item: MediaItem,
        pendingCuration: CurationMetadata,
        base: BaseSnapshot?
    ) async throws -> FlushOutcome {
        let readURL = await SidecarCodec.resolveSidecarReadURL(for: item)
        var existingReadData: Data? = nil
        var diskCuration: CurationMetadata? = nil
        var diskDigest = ""

        if let readURL, let data = await SidecarCodec.readData(from: readURL) {
            existingReadData = data
            diskDigest = SidecarCodec.computeDigest(for: data)
            if let parsed = try? SidecarCodec.parse(data: data) {
                diskCuration = parsed.curation
            }
        }

        let remoteDigestChanged = (base?.fileDigest != diskDigest)

        let mergeEvaluation = XMPConflictEngine.evaluateThreeWay(
            itemID: item.id,
            base: base,
            local: pendingCuration,
            remote: diskCuration,
            remoteDigestChanged: remoteDigestChanged
        )

        let curationToWrite: CurationMetadata

        switch mergeEvaluation {
        case .conflict(let conflict):
            return .conflict(conflict)

        case .cleanMerge(let mergedCuration):
            if diskCuration == nil && pendingCuration == base?.metadata {
                return .success(BaseSnapshot(metadata: CurationMetadata(), fileDigest: ""))
            }
            curationToWrite = mergedCuration

        case .noChange:
            curationToWrite = pendingCuration
        }

        let writeResult = try await SidecarCodec.writeWithResult(
            curation: curationToWrite,
            for: item,
            prefetchedReadURL: readURL,
            prefetchedReadData: existingReadData
        )

        if let writtenData = writeResult.primaryWrittenData {
            let newDigest = SidecarCodec.computeDigest(for: writtenData)
            let newBase = BaseSnapshot(metadata: curationToWrite, fileDigest: newDigest, modificationDate: Date())
            return .success(newBase)
        } else {
            let fallbackBase = BaseSnapshot(metadata: curationToWrite, fileDigest: "")
            return .success(fallbackBase)
        }
    }

    func flushPendingWrite(for item: MediaItem) async throws {
        let pendingCuration = curationMetadata(for: item.id)
        let base = baseSnapshot(for: item.id)

        flushingItemIDs.insert(item.id)
        defer { flushingItemIDs.remove(item.id) }
        setSyncState(.loading, for: item.id)
        onStateChange?()

        do {
            let outcome = try await Self.performDiskFlush(
                item: item,
                pendingCuration: pendingCuration,
                base: base
            )
            await applyFlushResult(FlushTaskResult(item: item, pendingCuration: pendingCuration, outcome: .success(outcome)))
        } catch {
            await applyFlushResult(FlushTaskResult(item: item, pendingCuration: pendingCuration, outcome: .failure(error)))
            throw error
        }
    }

    // MARK: - Conflict Resolution

    @concurrent
    static func writeAndCreateSnapshot(curation: CurationMetadata, for item: MediaItem) async throws -> BaseSnapshot {
        let writeResult = try await SidecarCodec.writeWithResult(
            curation: curation,
            for: item,
            prefetchedReadURL: nil,
            prefetchedReadData: nil
        )
        let writtenData = writeResult.primaryWrittenData ?? Data()
        let digest = SidecarCodec.computeDigest(for: writtenData)
        return BaseSnapshot(metadata: curation, fileDigest: digest, modificationDate: Date())
    }

    @concurrent
    static func readRemoteSnapshot(for item: MediaItem, resolvedMetadata: CurationMetadata) async -> BaseSnapshot {
        let readURL = await SidecarCodec.resolveSidecarReadURL(for: item)
        let diskData: Data
        if let readURL, let data = await SidecarCodec.readData(from: readURL) {
            diskData = data
        } else {
            diskData = Data()
        }
        let digest = SidecarCodec.computeDigest(for: diskData)
        return BaseSnapshot(metadata: resolvedMetadata, fileDigest: digest, modificationDate: nil)
    }

    func resolveConflict(for item: MediaItem, strategy: ConflictResolutionStrategy) async throws {
        guard let conflict = conflict(for: item.id) else { return }

        let resolvedMetadata: CurationMetadata
        let newBase: BaseSnapshot

        switch strategy {
        case .useRemote:
            resolvedMetadata = conflict.remote
            newBase = await Self.readRemoteSnapshot(for: item, resolvedMetadata: resolvedMetadata)

        case .useLocal:
            resolvedMetadata = conflict.local
            newBase = try await Self.writeAndCreateSnapshot(curation: resolvedMetadata, for: item)

        case .cherryPick(let custom):
            resolvedMetadata = custom
            newBase = try await Self.writeAndCreateSnapshot(curation: resolvedMetadata, for: item)
        }

        metadataByItemID[item.id] = resolvedMetadata
        setSyncState(.synced, for: item.id)
        baseSnapshotByItemID[item.id] = newBase
        conflictsByItemID.removeValue(forKey: item.id)
        await syncStore.resolveConflict(for: item.id, resolvedMetadata: resolvedMetadata, newBaseSnapshot: newBase)
        onStateChange?()
    }

    func resolveConflict(for itemID: String, in items: [MediaItem], strategy: ConflictResolutionStrategy) async throws {
        guard let item = items.first(where: { $0.id == itemID }) else { return }
        try await resolveConflict(for: item, strategy: strategy)
    }

    func resolveAllConflicts(in items: [MediaItem], strategy: ConflictResolutionStrategy) async throws {
        let conflicted = conflictedItems(from: items)
        for item in conflicted {
            try await resolveConflict(for: item, strategy: strategy)
        }
    }

    func resolveAllConflicts(strategy: ConflictResolutionStrategy) async throws {
        try await resolveAllConflicts(in: resolvedItems(), strategy: strategy)
    }

    func resolveAllConflictsWithLocal(in items: [MediaItem]? = nil) async throws {
        try await resolveAllConflicts(in: resolvedItems(items), strategy: .useLocal)
    }

    func resolveAllConflictsWithRemote(in items: [MediaItem]? = nil) async throws {
        try await resolveAllConflicts(in: resolvedItems(items), strategy: .useRemote)
    }

    // MARK: - Retry Failed Writes

    func retryFailedWrites(in items: [MediaItem]? = nil) async {
        let allItems = resolvedItems(items)
        let failedItems = allItems.filter { syncState(for: $0.id) == .syncError }
        guard !failedItems.isEmpty else { return }

        var batchUpdates: [(itemID: String, syncState: SyncState, conflict: MetadataConflict?)] = []
        batchUpdates.reserveCapacity(failedItems.count)
        for item in failedItems {
            setSyncState(.pendingWrite, for: item.id)
            batchUpdates.append((itemID: item.id, syncState: .pendingWrite, conflict: nil))
        }
        await syncStore.updateSyncStateBatch(batchUpdates)
        onStateChange?()
        await flushPendingWrites()
    }

    // MARK: - Sidecar Hydration

    func initializeMetadata(for items: [MediaItem], isLazy: Bool = false) {
        currentItems = items
        guard !items.isEmpty else {
            onStateChange?()
            return
        }

        if metadataByItemID.capacity < items.count {
            metadataByItemID.reserveCapacity(items.count)
            syncStateByItemID.reserveCapacity(items.count)
            baseSnapshotByItemID.reserveCapacity(items.count)
        }

        let persistedRecords = syncStore.allCachedRecords()
        var dirIndexCache: [URL: [String: URL]?] = [:]
        var deletedSidecarUpdates: [(itemID: String, snapshot: BaseSnapshot, exif: ExifMetadata?)] = []
        let defaultMetadata = CurationMetadata()
        let emptySnapshot = BaseSnapshot(metadata: defaultMetadata, fileDigest: "")

        for item in items {
            let dir = item.directoryURL
            let dirIndex: [String: URL]?
            if let cached = dirIndexCache[dir] {
                dirIndex = cached
            } else {
                let snapshot = DirectoryListingCache.shared.lowercasedIndexSnapshot(for: dir)
                dirIndexCache.updateValue(snapshot, forKey: dir)
                dirIndex = snapshot
            }

            let hasListing = (dirIndex != nil)
            let resolvedSidecar: URL?
            if let direct = item.sidecarURL {
                resolvedSidecar = direct
            } else if let dirIndex {
                resolvedSidecar = SidecarCodec.resolveSidecarReadURL(for: item, in: dirIndex)
            } else {
                resolvedSidecar = nil
            }
            let confirmedNoSidecar = hasListing && resolvedSidecar == nil

            let persisted = persistedRecords[item.id]

            if let persisted {
                if let persistedExif = persisted.exif {
                    onExifDiscovered?(item.id, persistedExif)
                }

                if persisted.syncState == .pendingWrite || persisted.syncState == .syncError {
                    metadataByItemID[item.id] = persisted.metadata
                    setSyncState(persisted.syncState, for: item.id)
                    baseSnapshotByItemID[item.id] = persisted.baseSnapshot
                } else if persisted.syncState == .conflicted, let conflict = persisted.conflict {
                    metadataByItemID[item.id] = persisted.metadata
                    setSyncState(.conflicted, for: item.id)
                    conflictsByItemID[item.id] = conflict
                    baseSnapshotByItemID[item.id] = persisted.baseSnapshot
                } else if confirmedNoSidecar && (persisted.baseSnapshot?.fileDigest.isEmpty == false) {
                    // Previously had an on-disk sidecar that has been deleted externally (Bug 1)
                    metadataByItemID[item.id] = defaultMetadata
                    setSyncState(.synced, for: item.id)
                    baseSnapshotByItemID[item.id] = emptySnapshot
                    deletedSidecarUpdates.append((itemID: item.id, snapshot: emptySnapshot, exif: nil))
                } else {
                    metadataByItemID[item.id] = persisted.metadata
                    setSyncState(.synced, for: item.id)
                    baseSnapshotByItemID[item.id] = persisted.baseSnapshot
                }
            } else {
                if confirmedNoSidecar {
                    // Pre-emptive in-memory resolution for items confirmed without sidecars (ADR-0013).
                    // Strictly in-memory: 0 empty SQLite rows written to avoid WAL bloat & launch slowdown.
                    metadataByItemID[item.id] = defaultMetadata
                    setSyncState(.synced, for: item.id)
                    baseSnapshotByItemID[item.id] = emptySnapshot
                } else {
                    setSyncState(.loading, for: item.id)
                    metadataByItemID[item.id] = defaultMetadata
                    baseSnapshotByItemID[item.id] = nil
                }
            }
        }

        if !deletedSidecarUpdates.isEmpty {
            let updates = deletedSidecarUpdates
            enqueueStoreOperation { [syncStore] in
                await syncStore.recordBaseSnapshotBatch(updates)
            }
        }

        onStateChange?()
        if !isLazy {
            startBackgroundSidecarHydration(for: items)
        }
    }

    enum HydrationOutcome: Sendable {
        case sidecar(curation: CurationMetadata, exif: ExifMetadata?, digest: String, modDate: Date?)
        case none
    }

    @concurrent
    static func readSidecarData(for item: MediaItem) async -> HydrationOutcome {
        let sidecarURL: URL?
        if let direct = item.sidecarURL {
            sidecarURL = direct
        } else {
            sidecarURL = await SidecarCodec.resolveSidecarReadURL(for: item)
        }
        guard let sidecarURL else {
            return .none
        }
        guard let data = await SidecarCodec.readData(from: sidecarURL) else {
            return .none
        }

        let digest = SidecarCodec.computeDigest(for: data)
        if let parsed = try? SidecarCodec.parse(data: data) {
            return .sidecar(curation: parsed.curation, exif: parsed.exif, digest: digest, modDate: nil)
        }
        return .sidecar(curation: CurationMetadata(), exif: nil, digest: digest, modDate: nil)
    }



    struct LocalItemSyncState: Sendable {
        var syncState: SyncState?
        var metadata: CurationMetadata?
        var baseSnapshot: BaseSnapshot?
        var conflict: MetadataConflict?
    }

    struct HydrationResult: Sendable {
        let itemID: String
        let metadata: CurationMetadata
        let syncState: SyncState
        let baseSnapshot: BaseSnapshot?
        let conflict: MetadataConflict?
        let discoveredExif: ExifMetadata?
    }

    @concurrent
    static func processHydration(
        for item: MediaItem,
        syncStore: MetadataSyncStore,
        existingExif: ExifMetadata?,
        localState: LocalItemSyncState?,
        persistSyncedSnapshotToStore: Bool = true
    ) async -> HydrationResult? {
        guard !Task.isCancelled else { return nil }
        let outcome = await readSidecarData(for: item)
        guard !Task.isCancelled else { return nil }

        let persisted = syncStore.cachedRecord(for: item.id)

        switch outcome {
        case .sidecar(let diskCuration, let diskExif, let diskDigest, let diskModDate):
            let baseExif = existingExif ?? persisted?.exif
            let discoveredExif: ExifMetadata?
            if let diskExif, !diskExif.isEmpty {
                if let baseExif {
                    discoveredExif = diskExif.supplementing(with: baseExif)
                } else {
                    discoveredExif = diskExif
                }
            } else if let baseExif {
                discoveredExif = baseExif
            } else {
                discoveredExif = nil
            }

            let isPendingOrError = localState?.syncState == .pendingWrite ||
                localState?.syncState == .syncError ||
                persisted?.syncState == .pendingWrite ||
                persisted?.syncState == .syncError

            if isPendingOrError {
                let local = localState?.metadata ?? persisted?.metadata ?? CurationMetadata()
                let syncState = localState?.syncState ?? persisted?.syncState ?? .pendingWrite
                let base = localState?.baseSnapshot ?? persisted?.baseSnapshot

                if let base {
                    let remoteChanged = diskDigest != base.fileDigest
                    let threeWay = XMPConflictEngine.evaluateThreeWay(
                        itemID: item.id,
                        base: base,
                        local: local,
                        remote: diskCuration,
                        remoteDigestChanged: remoteChanged
                    )
                    switch threeWay {
                    case .conflict(let conflict):
                        await syncStore.recordConflict(conflict, for: item.id)
                        return HydrationResult(
                            itemID: item.id,
                            metadata: local,
                            syncState: .conflicted,
                            baseSnapshot: base,
                            conflict: conflict,
                            discoveredExif: discoveredExif
                        )
                    case .cleanMerge(let merged):
                        await syncStore.stagePendingWrite(merged, baseSnapshot: base, for: item.id)
                        return HydrationResult(
                            itemID: item.id,
                            metadata: merged,
                            syncState: syncState,
                            baseSnapshot: base,
                            conflict: nil,
                            discoveredExif: discoveredExif
                        )
                    case .noChange:
                        return HydrationResult(
                            itemID: item.id,
                            metadata: local,
                            syncState: syncState,
                            baseSnapshot: base,
                            conflict: nil,
                            discoveredExif: discoveredExif
                        )
                    }
                } else {
                    let threeWay = XMPConflictEngine.evaluateThreeWay(
                        itemID: item.id,
                        base: nil,
                        local: local,
                        remote: diskCuration,
                        remoteDigestChanged: true
                    )
                    switch threeWay {
                    case .conflict(let conflict):
                        await syncStore.recordConflict(conflict, for: item.id)
                        return HydrationResult(
                            itemID: item.id,
                            metadata: local,
                            syncState: .conflicted,
                            baseSnapshot: nil,
                            conflict: conflict,
                            discoveredExif: discoveredExif
                        )
                    case .cleanMerge(let merged):
                        let newBase = BaseSnapshot(metadata: diskCuration, fileDigest: diskDigest, modificationDate: diskModDate)
                        await syncStore.stagePendingWrite(merged, baseSnapshot: newBase, for: item.id)
                        return HydrationResult(
                            itemID: item.id,
                            metadata: merged,
                            syncState: syncState,
                            baseSnapshot: newBase,
                            conflict: nil,
                            discoveredExif: discoveredExif
                        )
                    case .noChange:
                        return HydrationResult(
                            itemID: item.id,
                            metadata: local,
                            syncState: syncState,
                            baseSnapshot: nil,
                            conflict: nil,
                            discoveredExif: discoveredExif
                        )
                    }
                }
            } else if let persisted, persisted.syncState == .conflicted, let conflict = persisted.conflict {
                return HydrationResult(
                    itemID: item.id,
                    metadata: persisted.metadata,
                    syncState: .conflicted,
                    baseSnapshot: persisted.baseSnapshot,
                    conflict: conflict,
                    discoveredExif: discoveredExif
                )
            } else {
                let snapshot = BaseSnapshot(metadata: diskCuration, fileDigest: diskDigest, modificationDate: diskModDate)
                if persistSyncedSnapshotToStore {
                    await syncStore.recordBaseSnapshot(snapshot, exif: existingExif ?? diskExif, for: item.id)
                }
                return HydrationResult(
                    itemID: item.id,
                    metadata: diskCuration,
                    syncState: .synced,
                    baseSnapshot: snapshot,
                    conflict: nil,
                    discoveredExif: discoveredExif
                )
            }

        case .none:
            let isPendingOrError = localState?.syncState == .pendingWrite ||
                localState?.syncState == .syncError ||
                persisted?.syncState == .pendingWrite ||
                persisted?.syncState == .syncError

            if isPendingOrError {
                let local = localState?.metadata ?? persisted?.metadata ?? CurationMetadata()
                let syncState = localState?.syncState ?? persisted?.syncState ?? .pendingWrite
                let base = localState?.baseSnapshot ?? persisted?.baseSnapshot
                return HydrationResult(
                    itemID: item.id,
                    metadata: local,
                    syncState: syncState,
                    baseSnapshot: base,
                    conflict: nil,
                    discoveredExif: nil
                )
            } else if let persisted, persisted.syncState == .conflicted, let conflict = persisted.conflict {
                return HydrationResult(
                    itemID: item.id,
                    metadata: persisted.metadata,
                    syncState: .conflicted,
                    baseSnapshot: persisted.baseSnapshot,
                    conflict: conflict,
                    discoveredExif: nil
                )
            } else {
                let emptySnapshot = BaseSnapshot(metadata: CurationMetadata(), fileDigest: "")
                if persisted != nil && (persisted?.baseSnapshot?.fileDigest.isEmpty == false) {
                    await syncStore.recordBaseSnapshot(emptySnapshot, exif: existingExif, for: item.id)
                }
                return HydrationResult(
                    itemID: item.id,
                    metadata: CurationMetadata(),
                    syncState: .synced,
                    baseSnapshot: emptySnapshot,
                    conflict: nil,
                    discoveredExif: nil
                )
            }
        }
    }

    private func localItemState(for itemID: String) -> (existingExif: ExifMetadata?, localState: LocalItemSyncState?) {
        let exif = existingExifProvider?(itemID)
        let state = LocalItemSyncState(
            syncState: syncStateByItemID[itemID],
            metadata: metadataByItemID[itemID],
            baseSnapshot: baseSnapshotByItemID[itemID],
            conflict: conflictsByItemID[itemID]
        )
        return (exif, state)
    }

    func recordBatchHydrationResult(_ result: HydrationResult) {
        pendingHydrationBatch.append(result)
        if debouncedHydrationFlushTask == nil {
            let delay = self.hydrationBatchDebounceNanoseconds
            debouncedHydrationFlushTask = Task { [weak self] in
                if delay > 0 {
                    try? await Task.sleep(nanoseconds: delay)
                }
                guard !Task.isCancelled, let self else { return }
                await MainActor.run {
                    self.debouncedHydrationFlushTask = nil
                    self.flushHydrationBatch()
                }
            }
        }
    }

    func flushHydrationBatch() {
        debouncedHydrationFlushTask?.cancel()
        debouncedHydrationFlushTask = nil
        guard !pendingHydrationBatch.isEmpty else { return }
        let batch = pendingHydrationBatch
        pendingHydrationBatch.removeAll()

        for result in batch {
            applyHydrationResult(result, refreshCounts: false)
        }
        onStateChange?()
    }

    func applyHydrationResult(_ result: HydrationResult, refreshCounts: Bool = true) {
        if syncStateByItemID[result.itemID] == .pendingWrite && result.syncState == .synced {
            if let base = result.baseSnapshot {
                baseSnapshotByItemID[result.itemID] = base
            }
        } else if flushingItemIDs.contains(result.itemID) {
            // Never overwrite an active write flush's state with a stale hydration read.
            return
        } else {
            metadataByItemID[result.itemID] = result.metadata
            setSyncState(result.syncState, for: result.itemID)
            if let base = result.baseSnapshot {
                baseSnapshotByItemID[result.itemID] = base
            }
            if let conflict = result.conflict {
                conflictsByItemID[result.itemID] = conflict
            } else {
                conflictsByItemID.removeValue(forKey: result.itemID)
            }
        }

        if let exif = result.discoveredExif {
            onExifDiscovered?(result.itemID, exif)
        }

        if refreshCounts {
            onStateChange?()
        }
    }

    func hydrateMetadata(for item: MediaItem, refreshCounts: Bool = true) async {
        guard !Task.isCancelled else { return }

        // Guard against write-flush overloading of SyncState.loading
        if flushingItemIDs.contains(item.id) {
            return
        }

        // Fast path 1: If already in pendingHydrationBatch, extract and apply immediately
        if let idx = pendingHydrationBatch.firstIndex(where: { $0.itemID == item.id }) {
            let result = pendingHydrationBatch.remove(at: idx)
            applyHydrationResult(result, refreshCounts: refreshCounts)
            return
        }

        if let existing = inFlightHydrations[item.id] {
            await existing.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.inFlightHydrations.removeValue(forKey: item.id) }

            let (existingExif, localState) = self.localItemState(for: item.id)
            let store = self.syncStore

            let result = await self.hydrationQueue.enqueue(id: item.id, highPriority: true) { () -> HydrationResult? in
                guard !Task.isCancelled else { return nil }
                return await Self.processHydration(
                    for: item,
                    syncStore: store,
                    existingExif: existingExif,
                    localState: localState
                )
            }

            guard !Task.isCancelled, let result else { return }

            if let idx = self.pendingHydrationBatch.firstIndex(where: { $0.itemID == item.id }) {
                self.pendingHydrationBatch.remove(at: idx)
            }

            self.applyHydrationResult(result, refreshCounts: refreshCounts)
        }

        inFlightHydrations[item.id] = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    func startBackgroundSidecarHydration(for items: [MediaItem]? = nil) {
        let previousTask = backgroundHydrationTask
        let queue = self.hydrationQueue
        let store = self.syncStore

        backgroundHydrationTask = Task.detached(priority: .utility) { [weak self, queue, store] in
            _ = await previousTask?.value
            guard !Task.isCancelled, let self else { return }

            let (workItems, maxWorkers) = await MainActor.run { () -> ([(item: MediaItem, existingExif: ExifMetadata?, localState: LocalItemSyncState?)], Int) in
                let all = self.resolvedItems(items)
                var dirIndexCache: [URL: [String: URL]?] = [:]
                var prepared: [(item: MediaItem, existingExif: ExifMetadata?, localState: LocalItemSyncState?)] = []
                prepared.reserveCapacity(all.count)

                for item in all {
                    if self.flushingItemIDs.contains(item.id) {
                        continue
                    }
                    let dir = item.directoryURL
                    let dirIndex: [String: URL]?
                    if let cached = dirIndexCache[dir] {
                        dirIndex = cached
                    } else {
                        let snapshot = DirectoryListingCache.shared.lowercasedIndexSnapshot(for: dir)
                        dirIndexCache[dir] = snapshot
                        dirIndex = snapshot
                    }
                    let hasListing = (dirIndex != nil)
                    let resolvedSidecar: URL?
                    if let direct = item.sidecarURL {
                        resolvedSidecar = direct
                    } else if let dirIndex {
                        resolvedSidecar = SidecarCodec.resolveSidecarReadURL(for: item, in: dirIndex)
                    } else {
                        resolvedSidecar = nil
                    }
                    let confirmedNoSidecar = hasListing && resolvedSidecar == nil
                    if confirmedNoSidecar {
                        continue
                    }
                    let (exif, localState) = self.localItemState(for: item.id)
                    prepared.append((item: item, existingExif: exif, localState: localState))
                }
                let limit = max(1, self.storageVolumeProfile.effectiveSidecarHydrationWorkers(isHighSpeedLAN: self.isHighSpeedLAN))
                return (prepared, limit)
            }
            guard !workItems.isEmpty, !Task.isCancelled else { return }

            var snapshotsToPersist: [(itemID: String, snapshot: BaseSnapshot, exif: ExifMetadata?)] = []
            let persistChunkSize = 64

            await withTaskGroup(of: (HydrationResult, Bool)?.self) { group in
                var index = 0
                let total = workItems.count

                func addNext(to group: inout TaskGroup<(HydrationResult, Bool)?>) {
                    guard index < total, !Task.isCancelled else { return }
                    let entry = workItems[index]
                    index += 1
                    group.addTask {
                        guard !Task.isCancelled else { return nil }
                        // Deduplicate against on-demand cell hydrations & active flushes
                        let shouldSkip = await MainActor.run {
                            self.inFlightHydrations[entry.item.id] != nil || self.flushingItemIDs.contains(entry.item.id)
                        }
                        if shouldSkip { return nil }

                        let result = await queue.enqueue(id: entry.item.id, highPriority: false) { () -> HydrationResult? in
                            guard !Task.isCancelled else { return nil }
                            return await Self.processHydration(
                                for: entry.item,
                                syncStore: store,
                                existingExif: entry.existingExif,
                                localState: entry.localState,
                                persistSyncedSnapshotToStore: false
                            )
                        }
                        guard let result else { return nil }
                        let needsStorePersist = result.syncState == .synced && (result.baseSnapshot?.fileDigest.isEmpty == false)
                        return (result, needsStorePersist)
                    }
                }

                while index < total && index < maxWorkers {
                    addNext(to: &group)
                }

                for await maybePair in group {
                    if let (result, needsPersist) = maybePair {
                        if needsPersist, let snap = result.baseSnapshot {
                            snapshotsToPersist.append((itemID: result.itemID, snapshot: snap, exif: result.discoveredExif))
                            if snapshotsToPersist.count >= persistChunkSize {
                                let chunk = snapshotsToPersist
                                snapshotsToPersist.removeAll(keepingCapacity: true)
                                await store.recordBaseSnapshotBatch(chunk)
                            }
                        }
                        await MainActor.run {
                            self.recordBatchHydrationResult(result)
                        }
                    }
                    addNext(to: &group)
                }
            }

            if !snapshotsToPersist.isEmpty && !Task.isCancelled {
                await store.recordBaseSnapshotBatch(snapshotsToPersist)
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                let hadPending = !self.pendingHydrationBatch.isEmpty
                self.flushHydrationBatch()
                if !hadPending {
                    self.onStateChange?()
                }
            }
        }
    }


    func waitForBackgroundHydration() async {
        await backgroundHydrationTask?.value
    }

    // MARK: - Lifecycle & Clean Closure

    func cancelTasks() {
        debouncedFlushTask?.cancel()
        debouncedFlushTask = nil
        backgroundHydrationTask?.cancel()
        backgroundHydrationTask = nil
        debouncedHydrationFlushTask?.cancel()
        debouncedHydrationFlushTask = nil
        pendingHydrationBatch.removeAll()
        for (_, task) in inFlightHydrations {
            task.cancel()
        }
        inFlightHydrations.removeAll()
        Task.detached { [hydrationQueue] in
            await hydrationQueue.cancelAll()
        }
    }

    /// Cancels all active background hydration/flush tasks and resets all per-folder in-memory state
    /// and O(1) counters cleanly without touching durable SQLite records.
    func resetSessionState() {
        cancelTasks()
        activeFlushTask?.cancel()
        activeFlushTask = nil
        isFlushingPendingWrites = false
        flushingItemIDs.removeAll()
        currentItems.removeAll()
        metadataByItemID.removeAll()
        clearAllSyncStates()
        baseSnapshotByItemID.removeAll()
        conflictsByItemID.removeAll()
        onStateChange?()
    }

    func reset() {
        resetSessionState()
    }

    @concurrent
    private static func readSidecarOutcomesBatch(
        for items: [MediaItem],
        maxWorkers: Int
    ) async -> [(itemID: String, outcome: HydrationOutcome)] {
        guard !items.isEmpty else { return [] }
        let workerCap = max(1, maxWorkers)
        var results: [(itemID: String, outcome: HydrationOutcome)] = []
        results.reserveCapacity(items.count)

        await withTaskGroup(of: (String, HydrationOutcome).self) { group in
            var index = 0
            let total = items.count

            while index < total && index < workerCap {
                let item = items[index]
                index += 1
                group.addTask {
                    let outcome = await Self.readSidecarData(for: item)
                    return (item.id, outcome)
                }
            }

            for await pair in group {
                results.append((itemID: pair.0, outcome: pair.1))
                if index < total && !Task.isCancelled {
                    let item = items[index]
                    index += 1
                    group.addTask {
                        let outcome = await Self.readSidecarData(for: item)
                        return (item.id, outcome)
                    }
                }
            }
        }
        return results
    }

    func resetMetadataSyncStore() async {
        await waitForPendingStoreWrites()
        cancelTasks()
        activeFlushTask?.cancel()
        activeFlushTask = nil
        isFlushingPendingWrites = false
        flushingItemIDs.removeAll()

        await syncStore.reset()
        metadataByItemID.removeAll()
        clearAllSyncStates()
        baseSnapshotByItemID.removeAll()
        conflictsByItemID.removeAll()

        let itemsSnapshot = currentItems
        let maxWorkers = storageVolumeProfile.effectiveSidecarHydrationWorkers(isHighSpeedLAN: isHighSpeedLAN)

        var dirIndexCache: [URL: [String: URL]?] = [:]
        var itemsToRead: [MediaItem] = []
        let defaultMetadata = CurationMetadata()
        let emptySnapshot = BaseSnapshot(metadata: defaultMetadata, fileDigest: "")
        for item in itemsSnapshot {
            let dir = item.directoryURL
            let dirIndex: [String: URL]?
            if let cached = dirIndexCache[dir] {
                dirIndex = cached
            } else {
                let snapshot = DirectoryListingCache.shared.lowercasedIndexSnapshot(for: dir)
                dirIndexCache.updateValue(snapshot, forKey: dir)
                dirIndex = snapshot
            }
            let hasListing = (dirIndex != nil)
            let resolvedSidecar: URL?
            if let direct = item.sidecarURL {
                resolvedSidecar = direct
            } else if let dirIndex {
                resolvedSidecar = SidecarCodec.resolveSidecarReadURL(for: item, in: dirIndex)
            } else {
                resolvedSidecar = nil
            }
            if hasListing && resolvedSidecar == nil {
                metadataByItemID[item.id] = defaultMetadata
                setSyncState(.synced, for: item.id)
                baseSnapshotByItemID[item.id] = emptySnapshot
            } else {
                itemsToRead.append(item)
            }
        }

        if !itemsToRead.isEmpty {
            let outcomes = await Self.readSidecarOutcomesBatch(for: itemsToRead, maxWorkers: maxWorkers)
            for (itemID, outcome) in outcomes {
                switch outcome {
                case .sidecar(let curation, _, let digest, let modDate):
                    metadataByItemID[itemID] = curation
                    setSyncState(.synced, for: itemID)
                    baseSnapshotByItemID[itemID] = BaseSnapshot(metadata: curation, fileDigest: digest, modificationDate: modDate)
                case .none:
                    metadataByItemID[itemID] = CurationMetadata()
                    setSyncState(.synced, for: itemID)
                    baseSnapshotByItemID[itemID] = BaseSnapshot(metadata: CurationMetadata(), fileDigest: "")
                }
            }
        }
        onStateChange?()
    }

    @discardableResult
    func close(
        timeoutNanoseconds: UInt64 = 2_500_000_000,
        force: Bool = false,
        items: [MediaItem]? = nil
    ) async -> CloseFolderResult {
        debouncedFlushTask?.cancel()
        debouncedFlushTask = nil

        let allItems = resolvedItems(items)
        let pending = allItems.filter { syncState(for: $0.id) == .pendingWrite }

        if pending.isEmpty {
            await waitForPendingStoreWrites()
            reset()
            return .success
        }

        if force {
            await waitForPendingStoreWrites()
            reset()
            return .closedWithPendingJournaled
        }

        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await self.flushPendingWrites()
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            }
            _ = await group.next()
            group.cancelAll()
        }

        await waitForPendingStoreWrites()

        let remainingPending = resolvedItems(items).filter { syncState(for: $0.id) == .pendingWrite }.count
        if remainingPending == 0 {
            reset()
            return .success
        } else {
            return .pendingWritesRemaining(remainingPending)
        }
    }
}
