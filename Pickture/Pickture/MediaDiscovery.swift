import Foundation
import os

/// Encapsulates directory traversal, cache folder skipping, and MediaPair matching
/// behind a deep module seam.
nonisolated enum MediaDiscovery {

    struct DiscoveredBatch: Sendable {
        let items: [MediaItem]
        let progress: Double
    }

    /// Discovers media items across a directory tree according to the specified SubfolderMode
    /// using a single-pass traversal (listing each directory at most once).
    static func discoverItems(
        in rootURL: URL,
        mode: SubfolderMode,
        storageRootURL: URL,
        fileManager: FileManager = FileManager()
    ) throws -> [MediaItem] {
        let standardizedRoot = rootURL.standardizedFileURL
        guard mode == .recursive else {
            let items = try discoverItems(
                inSingleDirectory: standardizedRoot,
                rootURL: standardizedRoot,
                fileManager: fileManager
            )
            return items.sorted(by: Self.mediaItemSortComparator)
        }

        let storagePathPrefix = storageRootURL.standardizedFileURL.path
        var pendingDirs: [URL] = [standardizedRoot]
        var cursor = 0
        var allItems: [MediaItem] = []

        while cursor < pendingDirs.count {
            let directoryURL = pendingDirs[cursor]
            cursor += 1
            try autoreleasepool {
                let scanned = try scanSingleDirectory(
                    directoryURL,
                    rootURL: standardizedRoot,
                    storagePathPrefix: storagePathPrefix,
                    fileManager: fileManager
                )
                allItems.append(contentsOf: scanned.items)
                if !scanned.subdirectories.isEmpty {
                    pendingDirs.append(contentsOf: scanned.subdirectories)
                }
            }
        }

        return allItems.sorted(by: Self.mediaItemSortComparator)
    }

    /// Asynchronously discovers media items off `@MainActor` and off Swift's cooperative thread pool.
    @concurrent
    static func discoverItemsAsync(
        in rootURL: URL,
        mode: SubfolderMode,
        storageRootURL: URL
    ) async throws -> [MediaItem] {
        try await BlockingIOExecutor.run(qos: .userInitiated) {
            try discoverItems(
                in: rootURL,
                mode: mode,
                storageRootURL: storageRootURL,
                fileManager: FileManager()
            )
        }
    }

    /// Discovers media items strictly within a single directory, pairing RAW + raster files sharing a common basename.
    static func discoverItems(
        inSingleDirectory directoryURL: URL,
        rootURL: URL,
        fileManager: FileManager = FileManager()
    ) throws -> [MediaItem] {
        try scanSingleDirectory(
            directoryURL,
            rootURL: rootURL,
            storagePathPrefix: nil,
            fileManager: fileManager
        ).items
    }

    /// Performs a single `contentsOfDirectory` listing, caches it in `DirectoryListingCache`,
    /// pairs media items in the directory, and optionally returns non-ignored subdirectories
    /// for single-pass recursive traversal.
    private static func scanSingleDirectory(
        _ directoryURL: URL,
        rootURL: URL,
        storagePathPrefix: String?,
        fileManager: FileManager
    ) throws -> (items: [MediaItem], subdirectories: [URL]) {
        // Package detection can trigger several SMB round trips per file.
        // Only a directory we might descend into needs that check.
        let contents = try fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        DirectoryListingCache.shared.setContents(contents, for: directoryURL)

        var mediaFiles: [MediaFile] = []
        var sidecarsByLowerBase: [String: URL] = [:]
        var exactBasenameSidecars: Set<String> = []
        var subdirectories: [URL] = []

        for fileURL in contents {
            let values = try? fileURL.resourceValues(forKeys: [.isDirectoryKey])
            if values?.isDirectory == true {
                if let storagePathPrefix {
                    let standardized = fileURL.standardizedFileURL
                    let isStoragePath = standardized.path == storagePathPrefix
                        || standardized.path.hasPrefix(storagePathPrefix + "/")
                    if !isStoragePath, !Self.isIgnoredNonMediaDirectory(name: standardized.lastPathComponent),
                       (try? fileURL.resourceValues(forKeys: [.isPackageKey]).isPackage) != true {
                        subdirectories.append(standardized)
                    }
                }
                continue
            }
            let ext = fileURL.pathExtension.lowercased()
            if ext == "xmp" {
                let urlWithoutXmp = fileURL.deletingPathExtension()
                let nameWithoutXmp = urlWithoutXmp.lastPathComponent
                let innerExt = urlWithoutXmp.pathExtension.lowercased()
                let isDarktableFormat = !innerExt.isEmpty && MediaFormatKind.classify(fileExtension: innerExt) != nil

                if isDarktableFormat {
                    let fileKey = nameWithoutXmp.lowercased()
                    let doubleBase = urlWithoutXmp.deletingPathExtension().lastPathComponent.lowercased()
                    sidecarsByLowerBase[fileKey] = fileURL.standardizedFileURL
                    // Only populate doubleBase fallback if not already claimed by an exact <basename>.xmp
                    if !exactBasenameSidecars.contains(doubleBase) && sidecarsByLowerBase[doubleBase] == nil {
                        sidecarsByLowerBase[doubleBase] = fileURL.standardizedFileURL
                    }
                } else {
                    let baseLower = nameWithoutXmp.lowercased()
                    sidecarsByLowerBase[baseLower] = fileURL.standardizedFileURL
                    exactBasenameSidecars.insert(baseLower)
                }
                continue
            }
            guard let formatKind = MediaFormatKind.classify(fileExtension: ext) else {
                continue
            }
            mediaFiles.append(MediaFile(url: fileURL, formatKind: formatKind))
        }

        if subdirectories.count > 1 {
            subdirectories.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        }

        let items = Self.pairDirectoryMediaFiles(
            mediaFiles,
            sidecarsByLowerBase: sidecarsByLowerBase,
            directoryURL: directoryURL,
            rootURL: rootURL
        )
        return (items: items, subdirectories: subdirectories)
    }

    /// Deterministic comparator for MediaItems: primary sort by baseName, secondary by relative directory path, fallback to ID.
    static func mediaItemSortComparator(lhs: MediaItem, rhs: MediaItem) -> Bool {
        let cmp = lhs.baseName.localizedStandardCompare(rhs.baseName)
        if cmp != .orderedSame {
            return cmp == .orderedAscending
        }
        let dirCmp = lhs.relativeDirectoryPath.localizedStandardCompare(rhs.relativeDirectoryPath)
        if dirCmp != .orderedSame {
            return dirCmp == .orderedAscending
        }
        return lhs.id < rhs.id
    }

    /// Returns true if a directory name matches known non-media cache directories that must be skipped.
    static func isIgnoredNonMediaDirectory(name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasSuffix(".lrdata") || lower.hasSuffix(".lrcat") {
            return true
        }
        if lower == "captureone" || lower.hasPrefix("captureone") {
            return true
        }
        if lower == "@eadir" || lower.contains("@eadir") {
            return true
        }
        if lower == ".trashes" || lower == ".spotlight-v100" || lower == ".fseventsd" || lower == ".temporaryitems" {
            return true
        }
        return false
    }

    /// Collects candidate directories according to SubfolderMode, skipping internal storage and non-media cache bundles.
    static func collectDirectories(
        from rootURL: URL,
        mode: SubfolderMode,
        storageRootURL: URL,
        fileManager: FileManager = FileManager()
    ) throws -> [URL] {
        let standardizedRoot = rootURL.standardizedFileURL
        guard mode == .recursive else {
            return [standardizedRoot]
        }

        var directories: [URL] = [standardizedRoot]
        let storagePathPrefix = storageRootURL.standardizedFileURL.path

        if let enumerator = fileManager.enumerator(
            at: standardizedRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            for case let url as URL in enumerator {
                autoreleasepool {
                    // Query prefetched property cache on the enumerator's original URL before standardizing
                    let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
                    guard values?.isDirectory == true else {
                        return
                    }
                    let standardized = url.standardizedFileURL
                    let isStoragePath = standardized.path == storagePathPrefix || standardized.path.hasPrefix(storagePathPrefix + "/")
                    if isStoragePath || Self.isIgnoredNonMediaDirectory(name: standardized.lastPathComponent) {
                        enumerator.skipDescendants()
                        return
                    }
                    directories.append(standardized)
                }
            }
        }

        return directories.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    /// Streams discovered items asynchronously in single-pass directory batches.
    /// All blocking FileManager traversal runs via `BlockingIOExecutor` off `@MainActor`
    /// and off Swift Concurrency's cooperative thread pool, yielding results immediately
    /// per directory without traversing the subtree twice.
    static func streamDiscoveredItems(
        from rootURL: URL,
        mode: SubfolderMode,
        storageRootURL: URL,
        fileManagerFactory: (@Sendable () -> FileManager)? = nil
    ) -> AsyncThrowingStream<DiscoveredBatch, Error> {
        AsyncThrowingStream { continuation in
            let cancelled = OSAllocatedUnfairLock(initialState: false)
            let task = Task.detached(priority: .userInitiated) {
                do {
                    try await BlockingIOExecutor.run(qos: .userInitiated) {
                        let fm = fileManagerFactory?() ?? FileManager()
                        let standardizedRoot = rootURL.standardizedFileURL
                        var isDir: ObjCBool = false
                        guard fm.fileExists(atPath: standardizedRoot.path, isDirectory: &isDir), isDir.boolValue else {
                            throw CocoaError(.fileReadNoSuchFile)
                        }

                        let storagePathPrefix = (mode == .recursive) ? storageRootURL.standardizedFileURL.path : nil
                        var pendingDirs: [URL] = [standardizedRoot]
                        var cursor = 0
                        var processedDirs = 0
                        var lastProgress = 0.0

                        while cursor < pendingDirs.count {
                            if cancelled.withLock({ $0 }) { break }
                            let dirURL = pendingDirs[cursor]
                            cursor += 1
                            try autoreleasepool {
                                let scanned = try scanSingleDirectory(
                                    dirURL,
                                    rootURL: standardizedRoot,
                                    storagePathPrefix: storagePathPrefix,
                                    fileManager: fm
                                )
                                if !scanned.subdirectories.isEmpty {
                                    pendingDirs.append(contentsOf: scanned.subdirectories)
                                }
                                processedDirs += 1
                                let isDone = cursor >= pendingDirs.count
                                let progress: Double
                                if isDone {
                                    progress = 1.0
                                } else {
                                    let raw = Double(processedDirs) / Double(max(pendingDirs.count, 1))
                                    progress = min(0.99, max(lastProgress, raw))
                                }
                                lastProgress = progress
                                continuation.yield(DiscoveredBatch(items: scanned.items, progress: progress))
                            }
                        }
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                cancelled.withLock { $0 = true }
                task.cancel()
            }
        }
    }

    /// Pairs RAW + raster files sharing a common basename within a single directory,
    /// isolating video files as standalone items and preserving any additional unpaired files.
    static func pairDirectoryMediaFiles(
        _ files: [MediaFile],
        sidecarsByLowerBase: [String: URL],
        directoryURL: URL,
        rootURL: URL
    ) -> [MediaItem] {
        var mediaFilesByLowerBase: [String: [MediaFile]] = [:]
        var result: [MediaItem] = []

        let relativeDir: String = {
            let rootPath = rootURL.standardizedFileURL.path
            let dirPath = directoryURL.standardizedFileURL.path
            if dirPath == rootPath {
                return ""
            } else if dirPath.hasPrefix(rootPath + "/") {
                return String(dirPath.dropFirst(rootPath.count + 1))
            }
            return directoryURL.lastPathComponent
        }()

        func resolveSidecarURL(for item: MediaItem, lowerBase: String) -> URL? {
            if let sidecar = sidecarsByLowerBase[lowerBase] {
                return sidecar
            }
            let primaryFileNameKey = item.primaryFile.fileName.lowercased()
            if let sidecar = sidecarsByLowerBase[primaryFileNameKey] {
                return sidecar
            }
            if let rawFile = item.mediaPair?.rawFile {
                let rawFileNameKey = rawFile.fileName.lowercased()
                if let sidecar = sidecarsByLowerBase[rawFileNameKey] {
                    return sidecar
                }
            }
            return nil
        }

        func makeItem(
            id: String,
            baseName: String,
            kind: MediaKind,
            primaryFile: MediaFile,
            mediaPair: MediaPair?
        ) -> MediaItem {
            let lowerBase = baseName.lowercased()
            let prototype = MediaItem(
                id: id,
                baseName: baseName,
                directoryURL: directoryURL,
                relativeDirectoryPath: relativeDir,
                kind: kind,
                primaryFile: primaryFile,
                mediaPair: mediaPair,
                sidecarURL: nil
            )
            let sidecarURL = resolveSidecarURL(for: prototype, lowerBase: lowerBase)
            return MediaItem(
                id: id,
                baseName: baseName,
                directoryURL: directoryURL,
                relativeDirectoryPath: relativeDir,
                kind: kind,
                primaryFile: primaryFile,
                mediaPair: mediaPair,
                sidecarURL: sidecarURL
            )
        }

        for file in files {
            if file.formatKind == .video {
                result.append(
                    makeItem(
                        id: file.id,
                        baseName: file.baseName,
                        kind: .video,
                        primaryFile: file,
                        mediaPair: nil
                    )
                )
            } else {
                mediaFilesByLowerBase[file.baseName.lowercased(), default: []].append(file)
            }
        }

        for (lowerBase, candidates) in mediaFilesByLowerBase {
            let raws = candidates
                .filter { $0.formatKind == .raw }
                .sorted { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }
            let rasters = candidates
                .filter { $0.formatKind == .raster }
                .sorted {
                    let lhsPriority = MediaFormatKind.rasterPriority(fileExtension: $0.fileExtension)
                    let rhsPriority = MediaFormatKind.rasterPriority(fileExtension: $1.fileExtension)
                    if lhsPriority != rhsPriority { return lhsPriority < rhsPriority }
                    return $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending
                }

            if let primaryRaw = raws.first, let primaryRaster = rasters.first {
                let pair = MediaPair(rawFile: primaryRaw, rasterFile: primaryRaster)
                let itemID = "\(directoryURL.path)#pair:\(lowerBase)"
                result.append(
                    makeItem(
                        id: itemID,
                        baseName: primaryRaw.baseName,
                        kind: .photo,
                        primaryFile: primaryRaster,
                        mediaPair: pair
                    )
                )

                // Preserve any additional unpaired files sharing the same basename in this directory
                let remainingFiles = Array(raws.dropFirst()) + Array(rasters.dropFirst())
                for extraFile in remainingFiles.sorted(by: { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }) {
                    result.append(
                        makeItem(
                            id: extraFile.id,
                            baseName: extraFile.baseName,
                            kind: .photo,
                            primaryFile: extraFile,
                            mediaPair: nil
                        )
                    )
                }
            } else {
                for single in candidates.sorted(by: { $0.fileName.localizedStandardCompare($1.fileName) == .orderedAscending }) {
                    result.append(
                        makeItem(
                            id: single.id,
                            baseName: single.baseName,
                            kind: .photo,
                            primaryFile: single,
                            mediaPair: nil
                        )
                    )
                }
            }
        }

        return result.sorted { lhs, rhs in
            let cmp = lhs.baseName.localizedStandardCompare(rhs.baseName)
            if cmp != .orderedSame {
                return cmp == .orderedAscending
            }
            return lhs.id < rhs.id
        }
    }
}
