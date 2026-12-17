import Darwin
import Foundation

@main
struct Bench {
    // Wall timestamps align with the relay. Use uptime for elapsed intervals.
    static func measure<T>(_ stage: String, _ body: () async throws -> T) async rethrows -> T {
        let wall = Date().timeIntervalSince1970
        let start = ProcessInfo.processInfo.systemUptime
        let result = try await body()
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        print("stage", stage, wall, Date().timeIntervalSince1970, elapsed)
        fflush(nil)
        return result
    }

    static func check(_ condition: Bool, _ detail: String) {
        print(condition ? "ok" : "FAILED", detail)
    }

    static func main() async throws {
        let args = CommandLine.arguments
        let base = URL(fileURLWithPath: args[1], isDirectory: true)
        let cache = URL(fileURLWithPath: args[2], isDirectory: true)
        let mode = args[3]
        #if os(iOS)
        let profile = StorageVolumeProfile.networkShare
        #else
        let profile = await measure("profile") {
            await StorageVolumeDetector.detectProfileAsync(for: base)
        }
        #endif
        print("profile", profile, "workers", profile.defaultThumbnailWorkers,
              "heavy", profile.defaultHeavyDecodePermits, "cacheBytes", DecodedImageCache.defaultTotalCostLimitBytes)
        guard profile == .networkShare else { throw CocoaError(.fileReadUnsupportedScheme) }
        let pipe = MediaPipeline(cacheDirectoryURL: cache)
        await pipe.applyStorageVolumeProfile(profile)
        let items = try await measure("discover") {
            try await MediaDiscovery.discoverItemsAsync(in: base, mode: .immediate, storageRootURL: cache)
        }
        let pairs = items.filter(\.isMediaPair).count
        check(items.count == 44 && pairs == 4, "\(items.count) items, \(pairs) pairs")
        let sidecars = await measure("sidecars") {
            items.compactMap { SidecarCodec.resolveSidecarReadURLCached(for: $0) }
        }
        check(sidecars.count == 6, "\(sidecars.count) sidecars")
        func named(_ name: String) throws -> MediaItem {
            guard let item = items.first(where: { $0.baseName == name }) else {
                throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: name])
            }
            return item
        }
        let raw = try named("raw03")
        if mode == "seed" {
            let data = await measure("preview") {
                await pipe.loadPreviewImageData(for: raw, previewSource: .preferRAW)
            }
            check(data?.isEmpty == false, "preview bytes \(data?.count ?? 0)")
        } else if mode == "grid" {
            let image = await measure("returnGrid") {
                await pipe.loadThumbnailImage(for: raw, previewSource: .preferRAW)
            }
            check(image?.width == 360, "returnGrid width \(image?.width ?? 0)")
        } else {
            let sample = try ["raw00", "still00", "clip00", "pair00"].map(named)
            for item in sample {
                let image = await measure(item.baseName) {
                    await pipe.loadThumbnailImage(for: item, previewSource: .preferRaster)
                }
                let edge = max(image?.width ?? 0, image?.height ?? 0)
                check((1...360).contains(edge), "\(item.baseName) edge \(edge)")
            }
            #if os(iOS)
            let burst = items.filter { !sample.contains($0) }
            #else
            let burst = try ["raw01", "still01", "clip01", "raw02", "still02", "pair01"].map(named)
            #endif
            for phase in ["burst", "warm"] {
                let sizes = await measure(phase) {
                    await withTaskGroup(of: Int.self) { group in
                        for item in burst {
                            group.addTask {
                                let image = await pipe.loadThumbnailImage(for: item, previewSource: .preferRaster)
                                return max(image?.width ?? 0, image?.height ?? 0)
                            }
                        }
                        var edges: [Int] = []
                        for await edge in group { edges.append(edge) }
                        return edges
                    }
                }
                check(sizes.allSatisfy { (1...360).contains($0) },
                      "\(phase) count \(sizes.count) edges \(sizes.min() ?? 0)...\(sizes.max() ?? 0)")
            }
            let preview = await measure("rawPreview") {
                await pipe.loadPreviewImage(for: raw, previewSource: .preferRAW)
            }
            check(preview?.width == 1920, "preview width \(preview?.width ?? 0)")
            let data = await measure("readXMP") {
                await SidecarCodec.readDataAsync(from: base.appendingPathComponent("raw00.xmp"))
            }
            check(data?.isEmpty == false, "XMP bytes \(data?.count ?? 0)")
            #if os(macOS)
            let edit = try named("still07")
            for stage in ["writeXMP", "repeatXMP"] {
                let written = try await measure(stage) {
                    try await SidecarCodec.write(curation: CurationMetadata(starRating: 4), for: edit)
                }
                check(written.count == (stage == "writeXMP" ? 1 : 0), "\(stage) writes \(written.count)")
            }
            #endif
        }
        await pipe.flushIndexImmediately()
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        print("peakRSS", usage.ru_maxrss)
    }
}
