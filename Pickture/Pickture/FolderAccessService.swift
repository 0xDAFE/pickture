import Foundation

@MainActor
final class FolderAccessService {
    private let recentFoldersFileURL: URL
    private let maxRecentFoldersCount = 15
    private var activeSecurityScopedURL: URL?
    private var activeFolderURL: URL?
    private var accessGeneration: Int = 0

    init(storageRootURL: URL) {
        self.recentFoldersFileURL = storageRootURL
            .standardizedFileURL
            .appendingPathComponent("recent-folders.json")
    }

    func loadRecentFolders() -> [RecentFolder] {
        Self.loadRecentFolders(from: recentFoldersFileURL)
    }

    @discardableResult
    func beginAccessingAndRecordFolder(at url: URL) throws -> (resolvedURL: URL, recentFolders: [RecentFolder]) {
        stopAccessingCurrentFolder()
        accessGeneration &+= 1

        // Preserve the original security-scoped URL instance so its sandbox token is never stripped
        let didStartScope = url.startAccessingSecurityScopedResource()
        if didStartScope {
            activeSecurityScopedURL = url
        }
        activeFolderURL = url

        let list = try Self.recordFolderEntry(
            for: url,
            recentFoldersFileURL: recentFoldersFileURL,
            maxRecentFoldersCount: maxRecentFoldersCount
        )
        return (url, list)
    }

    /// Asynchronously activates security-scoped access and persists the recent folder bookmark
    /// off `@MainActor` and off Swift's cooperative thread pool via `BlockingIOExecutor`.
    @discardableResult
    func beginAccessingAndRecordFolderAsync(at url: URL) async throws -> (resolvedURL: URL, recentFolders: [RecentFolder]) {
        try Task.checkCancellation()
        stopAccessingCurrentFolder()
        accessGeneration &+= 1
        let myGeneration = accessGeneration

        let didStartScope = url.startAccessingSecurityScopedResource()
        if didStartScope {
            activeSecurityScopedURL = url
        }
        activeFolderURL = url

        let fileURL = self.recentFoldersFileURL
        let maxCount = self.maxRecentFoldersCount
        do {
            let list = try await BlockingIOExecutor.run(qos: .userInitiated) {
                try Self.recordFolderEntry(
                    for: url,
                    recentFoldersFileURL: fileURL,
                    maxRecentFoldersCount: maxCount
                )
            }
            if Task.isCancelled || accessGeneration != myGeneration {
                if accessGeneration == myGeneration {
                    stopAccessingCurrentFolder()
                }
                throw CancellationError()
            }
            return (url, list)
        } catch {
            if accessGeneration == myGeneration {
                stopAccessingCurrentFolder()
            }
            throw error
        }
    }

    func resolveAndAccess(recentFolder: RecentFolder) throws -> (resolvedURL: URL, recentFolders: [RecentFolder]) {
        let resolvedURL = Self.resolveURL(from: recentFolder)
        return try beginAccessingAndRecordFolder(at: resolvedURL)
    }

    /// Asynchronously resolves a security-scoped recent-folder bookmark (which may contact/mount
    /// a remote SMB volume) off `@MainActor` via `BlockingIOExecutor`, then records access.
    func resolveAndAccessAsync(recentFolder: RecentFolder) async throws -> (resolvedURL: URL, recentFolders: [RecentFolder]) {
        try Task.checkCancellation()
        let resolvedURL = try await BlockingIOExecutor.run(qos: .userInitiated) { () throws -> URL in
            Self.resolveURL(from: recentFolder)
        }
        try Task.checkCancellation()
        return try await beginAccessingAndRecordFolderAsync(at: resolvedURL)
    }

    func removeRecentFolder(id: String) -> [RecentFolder] {
        let list = loadRecentFolders().filter { $0.id != id }
        try? persistRecentFolders(list)
        return list
    }

    var isAccessingFolder: Bool {
        activeFolderURL != nil
    }

    func stopAccessingCurrentFolder() {
        accessGeneration &+= 1
        if let activeSecurityScopedURL {
            activeSecurityScopedURL.stopAccessingSecurityScopedResource()
            self.activeSecurityScopedURL = nil
        }
        self.activeFolderURL = nil
    }

    private func persistRecentFolders(_ folders: [RecentFolder]) throws {
        try Self.persistRecentFolders(folders, to: recentFoldersFileURL)
    }

    private nonisolated static func loadRecentFolders(from fileURL: URL) -> [RecentFolder] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([RecentFolder].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.lastOpenedAt > $1.lastOpenedAt }
    }

    private nonisolated static func persistRecentFolders(_ folders: [RecentFolder], to fileURL: URL) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try JSONEncoder().encode(folders)
        try data.write(to: fileURL, options: .atomic)
    }

    private nonisolated static func recordFolderEntry(
        for url: URL,
        recentFoldersFileURL: URL,
        maxRecentFoldersCount: Int
    ) throws -> [RecentFolder] {
        let bookmark = Self.makeBookmarkData(for: url)
        let canonicalPath = url.standardizedFileURL.path
        let entry = RecentFolder(
            id: canonicalPath,
            name: url.lastPathComponent,
            displayPath: canonicalPath,
            bookmarkData: bookmark,
            lastOpenedAt: Date()
        )

        var list = Self.loadRecentFolders(from: recentFoldersFileURL).filter { $0.id != entry.id }
        list.insert(entry, at: 0)
        if list.count > maxRecentFoldersCount {
            list = Array(list.prefix(maxRecentFoldersCount))
        }
        try Self.persistRecentFolders(list, to: recentFoldersFileURL)
        return list
    }

    private nonisolated static var bookmarkCreationOptionCandidates: [URL.BookmarkCreationOptions] {
        #if os(macOS)
        return [[.withSecurityScope], []]
        #else
        return [[]]
        #endif
    }

    private nonisolated static var bookmarkResolutionOptionCandidates: [URL.BookmarkResolutionOptions] {
        #if os(macOS)
        return [[.withSecurityScope], []]
        #else
        return [[]]
        #endif
    }

    private nonisolated static func makeBookmarkData(for url: URL) -> Data {
        for options in bookmarkCreationOptionCandidates {
            if let data = try? url.bookmarkData(
                options: options,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                return data
            }
        }
        return Data(url.standardizedFileURL.path.utf8)
    }

    private nonisolated static func resolveURL(from recentFolder: RecentFolder) -> URL {
        for options in bookmarkResolutionOptionCandidates {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: recentFolder.bookmarkData,
                options: options,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                return url
            }
        }
        return URL(fileURLWithPath: recentFolder.displayPath)
    }
}
