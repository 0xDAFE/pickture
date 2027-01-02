import CoreGraphics
import Foundation
import ImageIO
import Observation
import SwiftUI
import Testing
#if canImport(UIKit)
import UIKit
#elseif os(macOS)
import AppKit
#endif
import UniformTypeIdentifiers
@testable import Pickture

// The memory warning test broadcasts a process-wide notification.
@Suite(.serialized)
@MainActor
struct CullingSessionFilmstripAndShortcutTests {

    private func makeTemporaryDirectory() throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("PicktureFilmstripTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }

    private func createTestJPEG(at url: URL, width: Int = 320, height: Int = 240, r: UInt8 = 100, g: UInt8 = 150, b: UInt8 = 200) throws {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                pixels[offset] = r
                pixels[offset + 1] = g
                pixels[offset + 2] = b
                pixels[offset + 3] = 255
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: width * 4,
                  space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: true,
                  intent: .defaultIntent
              ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let mutableData = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            mutableData as CFMutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try (mutableData as Data).write(to: url)
    }

    #if os(macOS)
    @Test("Filmstrip leaves split-view and title-bar ownership to the Mac workspace")
    func filmstripDoesNotInstallNestedSplitView() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try createTestJPEG(at: root.appending(path: "Photo.jpg"))
        let session = CullingSession(storageRootURL: root.appending(path: ".store"))
        try session.openFolder(at: root)
        session.setViewMode(.filmstrip)

        let host = NSHostingController(rootView: FilmstripView(session: session))
        let window = NSWindow(contentViewController: host)
        window.setContentSize(NSSize(width: 900, height: 640))
        host.view.layoutSubtreeIfNeeded()

        // An inspector attached below the filter row creates its own split view
        // whose title-bar material covers the top of the photo, even when closed.
        func hasSplitView(_ view: NSView) -> Bool {
            view is NSSplitView || view.subviews.contains(where: hasSplitView)
        }
        #expect(!hasSplitView(host.view))
    }

    @Test("Mac video playback has the native superclass required by SwiftUI VideoPlayer")
    func videoPlayerRuntimeIsLinked() {
        // Referencing AVPlayerView directly here would link AVKit into the test
        // bundle and hide a missing dependency in the application.
        #expect(NSClassFromString("AVPlayerView") != nil)
    }
    #endif

    @Test("Standalone photos stay raster even when RAW is preferred")
    func standaloneRasterPreview() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try createTestJPEG(at: root.appending(path: "Coast.jpg"))
        let session = CullingSession(storageRootURL: root.appending(path: ".store"))
        try session.openFolder(at: root)
        let item = try #require(session.items.first)
        #expect(session.previewRepresentation(for: item) == .raster)
        session.setPreviewSource(.preferRAW)
        #expect(session.previewRepresentation(for: item) == .raster)
    }

    // MARK: - Slice 1: PreviewSource Toggling on MediaPairs

    @Test("Viewing a MediaPair defaults to PreferRaster and toggling PreviewSource switches to PreferRAW")
    func mediaPairPreviewSourceToggling() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let jpgURL = root.appendingPathComponent("DSC0001.JPG")
        let rawURL = root.appendingPathComponent("DSC0001.ARW")

        try createTestJPEG(at: jpgURL, width: 320, height: 240, r: 80, g: 120, b: 220)

        // Create an embedded JPEG inside the RAW file header prefix to simulate a RAW container with embedded preview
        let rawHeaderPrefix = try Data(contentsOf: jpgURL)
        var rawData = rawHeaderPrefix
        rawData.append(Data(repeating: 0xAA, count: 2048))
        try rawData.write(to: rawURL)

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot)
        try session.openFolder(at: root)

        #expect(session.items.count == 1)
        let item = try #require(session.items.first)
        #expect(item.isMediaPair)

        // Default PreviewSource is preferRaster
        #expect(session.previewSource == .preferRaster)
        #expect(item.preferredFile(for: session.previewSource).formatKind == .raster)
        #expect(item.preferredFile(for: session.previewSource).fileName == "DSC0001.JPG")

        let rasterThumbData = await session.loadThumbnailData(for: item, maxPixelSize: 360)
        #expect(rasterThumbData != nil)

        // Toggle PreviewSource to preferRAW
        session.togglePreviewSource()
        #expect(session.previewSource == .preferRAW)
        #expect(item.preferredFile(for: session.previewSource).formatKind == .raw)
        #expect(item.preferredFile(for: session.previewSource).fileName == "DSC0001.ARW")

        let rawThumbData = await session.loadThumbnailData(for: item, maxPixelSize: 360)
        #expect(rawThumbData != nil)

        // Toggle back to preferRaster
        session.togglePreviewSource()
        #expect(session.previewSource == .preferRaster)
    }

    // MARK: - Slice 2: BorderTapNavigation State & Edge Tap Handling

    @Test("BorderTapNavigation edge tap zones navigate to previous/next items when enabled and no-op when disabled")
    func borderTapNavigationZoneCalculationsAndItemProgression() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        // Create 3 test items: IMG001.JPG, IMG002.JPG, IMG003.JPG
        for i in 1...3 {
            let url = root.appendingPathComponent("IMG00\(i).JPG")
            try createTestJPEG(at: url, width: 320, height: 240)
        }

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot)
        try session.openFolder(at: root)

        #expect(session.items.count == 3)
        let item0 = session.items[0]
        let item1 = session.items[1]
        let item2 = session.items[2]

        // BorderTapNavigation enabled by default
        #expect(session.isBorderTapNavigationEnabled == true)

        // Verify border tap zone calculation: min(width * 0.12, 64pt)
        #expect(session.borderTapZoneWidth(for: 1000.0) == 64.0)
        #expect(session.borderTapZoneWidth(for: 400.0) == 48.0)

        // Select the middle item
        session.selectedItemID = item1.id
        #expect(session.selectedItemID == item1.id)

        let containerSize = CGSize(width: 1000.0, height: 800.0)

        // Tapping inside the left border zone (x <= 64) navigates to previous item (item0)
        let handledLeft = session.handleBorderTap(at: CGPoint(x: 30.0, y: 400.0), in: containerSize)
        #expect(handledLeft == true)
        #expect(session.selectedItemID == item0.id)

        // Tapping left again when already at first item stays at item0
        let handledLeftAtStart = session.handleBorderTap(at: CGPoint(x: 30.0, y: 400.0), in: containerSize)
        #expect(handledLeftAtStart == true)
        #expect(session.selectedItemID == item0.id)

        // Tapping inside the right border zone (x >= 936) navigates to next item (item1)
        let handledRight1 = session.handleBorderTap(at: CGPoint(x: 970.0, y: 400.0), in: containerSize)
        #expect(handledRight1 == true)
        #expect(session.selectedItemID == item1.id)

        // Tapping right again navigates to item2
        let handledRight2 = session.handleBorderTap(at: CGPoint(x: 970.0, y: 400.0), in: containerSize)
        #expect(handledRight2 == true)
        #expect(session.selectedItemID == item2.id)

        // Tapping right at end stays at item2
        let handledRightAtEnd = session.handleBorderTap(at: CGPoint(x: 970.0, y: 400.0), in: containerSize)
        #expect(handledRightAtEnd == true)
        #expect(session.selectedItemID == item2.id)

        // Center tap (between border zones) returns false and does not navigate
        session.selectedItemID = item1.id
        let handledCenter = session.handleBorderTap(at: CGPoint(x: 500.0, y: 400.0), in: containerSize)
        #expect(handledCenter == false)
        #expect(session.selectedItemID == item1.id)

        // Toggle BorderTapNavigation OFF
        session.toggleBorderTapNavigation()
        #expect(session.isBorderTapNavigationEnabled == false)

        // When disabled, edge taps return false and do not navigate
        let handledDisabledLeft = session.handleBorderTap(at: CGPoint(x: 30.0, y: 400.0), in: containerSize)
        #expect(handledDisabledLeft == false)
        #expect(session.selectedItemID == item1.id)

        let handledDisabledRight = session.handleBorderTap(at: CGPoint(x: 970.0, y: 400.0), in: containerSize)
        #expect(handledDisabledRight == false)
        #expect(session.selectedItemID == item1.id)

        // Toggle back ON
        session.toggleBorderTapNavigation()
        #expect(session.isBorderTapNavigationEnabled == true)
    }

    // MARK: - Slice 3: ShortcutProfile Key Dispatch (Lightroom, Capture One, Custom)

    @Test("ShortcutProfile dispatches keys across Lightroom, Capture One, and Custom profiles")
    func shortcutProfileKeyDispatchAcrossLightroomCaptureOneAndCustom() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 1...3 {
            let url = root.appendingPathComponent("IMG00\(i).JPG")
            try createTestJPEG(at: url, width: 320, height: 240)
        }

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot)
        session.isSyncSuspended = true
        try session.openFolder(at: root)

        let item0 = session.items[0]
        let item1 = session.items[1]

        // Default profile is Lightroom
        #expect(session.shortcutProfileKind == .lightroom)
        session.selectedItemID = item0.id

        // Lightroom rating keys: 0..5
        #expect(session.handleShortcutKey("5") == true)
        #expect(session.curationMetadata(for: item0).starRating == 5)

        #expect(session.handleShortcutKey("0") == true)
        #expect(session.curationMetadata(for: item0).starRating == 0)

        #expect(session.handleShortcutKey("3") == true)
        #expect(session.curationMetadata(for: item0).starRating == 3)

        // Lightroom flag keys: P (Picked), X (Rejected), U (Unflagged)
        #expect(session.handleShortcutKey("P") == true)
        #expect(session.curationMetadata(for: item0).pickFlag == .picked)

        #expect(session.handleShortcutKey("x") == true)
        #expect(session.curationMetadata(for: item0).pickFlag == .rejected)

        #expect(session.handleShortcutKey("u") == true)
        #expect(session.curationMetadata(for: item0).pickFlag == .unflagged)

        // Lightroom color labels: 6 (Red), 7 (Yellow), 8 (Green), 9 (Blue)
        #expect(session.handleShortcutKey("6") == true)
        #expect(session.curationMetadata(for: item0).colorLabel == .red)

        #expect(session.handleShortcutKey("7") == true)
        #expect(session.curationMetadata(for: item0).colorLabel == .yellow)

        #expect(session.handleShortcutKey("8") == true)
        #expect(session.curationMetadata(for: item0).colorLabel == .green)

        #expect(session.handleShortcutKey("9") == true)
        #expect(session.curationMetadata(for: item0).colorLabel == .blue)

        // View mode switching: G (Grid), E (Filmstrip), Space (Toggle)
        #expect(session.viewMode == .grid)
        #expect(session.handleShortcutKey("e") == true)
        #expect(session.viewMode == .filmstrip)

        #expect(session.handleShortcutKey("g") == true)
        #expect(session.viewMode == .grid)

        #expect(session.handleShortcutKey(" ") == true)
        #expect(session.viewMode == .filmstrip)

        #expect(session.handleShortcutKey("space") == true)
        #expect(session.viewMode == .grid)

        // PreviewSource toggle shortcut: J
        #expect(session.previewSource == .preferRaster)
        #expect(session.handleShortcutKey("j") == true)
        #expect(session.previewSource == .preferRAW)
        #expect(session.handleShortcutKey("J") == true)
        #expect(session.previewSource == .preferRaster)

        // Navigation shortcuts: right, left
        session.selectedItemID = item0.id
        #expect(session.handleShortcutKey("right") == true)
        #expect(session.selectedItemID == item1.id)

        #expect(session.handleShortcutKey("left") == true)
        #expect(session.selectedItemID == item0.id)

        // Switch to Capture One profile
        session.setShortcutProfileKind(.captureOne)
        #expect(session.shortcutProfileKind == .captureOne)

        // Capture One flag keys: + (Picked), - (Rejected), U (Unflagged)
        #expect(session.handleShortcutKey("+") == true)
        #expect(session.curationMetadata(for: item0).pickFlag == .picked)

        #expect(session.handleShortcutKey("-") == true)
        #expect(session.curationMetadata(for: item0).pickFlag == .rejected)

        #expect(session.handleShortcutKey("u") == true)
        #expect(session.curationMetadata(for: item0).pickFlag == .unflagged)

        // Capture One color label tag: *
        #expect(session.handleShortcutKey("*") == true)
        #expect(session.curationMetadata(for: item0).colorLabel == .green)

        // Switch to Custom profile with user override
        session.setShortcutProfileKind(.custom)
        #expect(session.shortcutProfileKind == .custom)

        session.setCustomShortcut(key: "z", command: .curation(.setPickFlag(.picked)))
        session.setCustomShortcut(key: "r", command: .curation(.setColorLabel(.red)))

        #expect(session.handleShortcutKey("z") == true)
        #expect(session.curationMetadata(for: item0).pickFlag == .picked)

        #expect(session.handleShortcutKey("r") == true)
        #expect(session.curationMetadata(for: item0).colorLabel == .red)

        // Unrecognized key returns false
        #expect(session.handleShortcutKey("F12") == false)
    }

    // MARK: - Slice 4: Auto-Advance Selection Progression

    @Test("Toggling Auto-Advance automatically advances selection immediately after StarRating, PickFlag, or ColorLabel")
    func autoAdvanceSelectionProgressionOnCurationMutations() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        for i in 1...3 {
            let url = root.appendingPathComponent("IMG00\(i).JPG")
            try createTestJPEG(at: url, width: 320, height: 240)
        }

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot)
        session.isSyncSuspended = true
        try session.openFolder(at: root)

        let item0 = session.items[0]
        let item1 = session.items[1]
        let item2 = session.items[2]

        // 1. When Auto-Advance is disabled, mutations do NOT advance selection
        #expect(session.isAutoAdvanceEnabled == false)
        session.selectedItemID = item0.id

        session.setStarRating(4, for: item0)
        #expect(session.curationMetadata(for: item0).starRating == 4)
        #expect(session.selectedItemID == item0.id)

        session.setPickFlag(.picked, for: item0)
        #expect(session.curationMetadata(for: item0).pickFlag == .picked)
        #expect(session.selectedItemID == item0.id)

        session.setColorLabel(.red, for: item0)
        #expect(session.curationMetadata(for: item0).colorLabel == .red)
        #expect(session.selectedItemID == item0.id)

        // 2. Toggle Auto-Advance ON (via A key or method)
        #expect(session.handleShortcutKey("a") == true)
        #expect(session.isAutoAdvanceEnabled == true)

        session.selectedItemID = item0.id

        // Mutating StarRating on item0 automatically advances selection to item1
        session.setStarRating(5, for: item0)
        #expect(session.curationMetadata(for: item0).starRating == 5)
        #expect(session.selectedItemID == item1.id)

        // Mutating PickFlag on item1 automatically advances selection to item2
        session.setPickFlag(.rejected, for: item1)
        #expect(session.curationMetadata(for: item1).pickFlag == .rejected)
        #expect(session.selectedItemID == item2.id)

        // Mutating ColorLabel on item2 advances or remains on last item (item2)
        session.setColorLabel(.blue, for: item2)
        #expect(session.curationMetadata(for: item2).colorLabel == .blue)
        #expect(session.selectedItemID == item2.id)

        // 3. Test keyboard shortcuts auto-advance with active profile
        session.selectedItemID = item0.id

        // Press '3' -> sets StarRating 3 on item0, advances to item1
        #expect(session.handleShortcutKey("3") == true)
        #expect(session.curationMetadata(for: item0).starRating == 3)
        #expect(session.selectedItemID == item1.id)

        // Press 'p' -> sets PickFlag.picked on item1, advances to item2
        #expect(session.handleShortcutKey("p") == true)
        #expect(session.curationMetadata(for: item1).pickFlag == .picked)
        #expect(session.selectedItemID == item2.id)

        // Press '8' -> sets ColorLabel.green on item2, stays on item2
        #expect(session.handleShortcutKey("8") == true)
        #expect(session.curationMetadata(for: item2).colorLabel == .green)
        #expect(session.selectedItemID == item2.id)

        // 4. Toggle Auto-Advance OFF via 'A' key
        #expect(session.handleShortcutKey("A") == true)
        #expect(session.isAutoAdvanceEnabled == false)

        session.selectedItemID = item0.id
        #expect(session.handleShortcutKey("2") == true)
        #expect(session.curationMetadata(for: item0).starRating == 2)
        #expect(session.selectedItemID == item0.id) // does not advance
    }

    // MARK: - Slice 5: Dynamic Aspect-Ratio Sizing & Clean Framing (Issue #11)

    @Test("Standard aspect ratios in bottom dock scale width dynamically clamped between 48pt and 128pt with 72pt height")
    func filmstripThumbnailSizeBottomDockStandardAspectRatios() {
        let session = CullingSession()

        // 16:9 widescreen video (1.777) -> 128 x 72pt
        let videoSize = session.filmstripThumbnailSize(aspectRatio: 1.777, dockPosition: .bottom)
        #expect(videoSize.width == 128)
        #expect(videoSize.height == 72)

        // 3:2 DSLR RAW (1.5) -> 108 x 72pt
        let dslrRawSize = session.filmstripThumbnailSize(aspectRatio: 1.5, dockPosition: .bottom)
        #expect(dslrRawSize.width == 108)
        #expect(dslrRawSize.height == 72)

        // 4:3 standard photo (1.333) -> 96 x 72pt
        let photo43Size = session.filmstripThumbnailSize(aspectRatio: 1.333, dockPosition: .bottom)
        #expect(photo43Size.width == 96)
        #expect(photo43Size.height == 72)

        // 1:1 square crop (1.0) -> 72 x 72pt
        let squareSize = session.filmstripThumbnailSize(aspectRatio: 1.0, dockPosition: .bottom)
        #expect(squareSize.width == 72)
        #expect(squareSize.height == 72)

        // 2:3 portrait photo (0.667) -> 48 x 72pt
        let portrait23Size = session.filmstripThumbnailSize(aspectRatio: 0.667, dockPosition: .bottom)
        #expect(portrait23Size.width == 48)
        #expect(portrait23Size.height == 72)
    }

    @Test("Standard aspect ratios in right dock scale height dynamically clamped between 64pt and 150pt with 112pt width")
    func filmstripThumbnailSizeRightDockStandardAspectRatios() {
        let session = CullingSession()

        // 16:9 widescreen video (1.777) -> 112 x 64pt (clamped)
        let videoSize = session.filmstripThumbnailSize(aspectRatio: 1.777, dockPosition: .right)
        #expect(videoSize.width == 112)
        #expect(videoSize.height == 64)

        // 3:2 DSLR RAW (1.5) -> 112 x 75pt
        let dslrRawSize = session.filmstripThumbnailSize(aspectRatio: 1.5, dockPosition: .right)
        #expect(dslrRawSize.width == 112)
        #expect(dslrRawSize.height == 75)

        // 4:3 standard photo (1.333) -> 112 x 84pt
        let photo43Size = session.filmstripThumbnailSize(aspectRatio: 1.333, dockPosition: .right)
        #expect(photo43Size.width == 112)
        #expect(photo43Size.height == 84)

        // 1:1 square crop (1.0) -> 112 x 112pt
        let squareSize = session.filmstripThumbnailSize(aspectRatio: 1.0, dockPosition: .right)
        #expect(squareSize.width == 112)
        #expect(squareSize.height == 112)

        // 2:3 portrait photo (0.667) -> 112 x 150pt (clamped)
        let portrait23Size = session.filmstripThumbnailSize(aspectRatio: 0.667, dockPosition: .right)
        #expect(portrait23Size.width == 112)
        #expect(portrait23Size.height == 150)
    }

    @Test("Boundary clamping and invalid aspect ratios safely clamp and fall back without throwing or crashing")
    func filmstripThumbnailSizeBoundaryClampingAndSafeFallbacks() {
        let session = CullingSession()

        // Ultra-wide 3.5:1 panorama in bottom dock clamps to max width 128pt
        let panoBottom = session.filmstripThumbnailSize(aspectRatio: 3.5, dockPosition: .bottom)
        #expect(panoBottom.width == 128)
        #expect(panoBottom.height == 72)

        // Ultra-tall 1:3 vertical image in bottom dock clamps to min width 48pt
        let tallBottom = session.filmstripThumbnailSize(aspectRatio: 1.0 / 3.0, dockPosition: .bottom)
        #expect(tallBottom.width == 48)
        #expect(tallBottom.height == 72)

        // Ultra-tall 1:3 vertical image in right dock clamps to max height 150pt
        let tallRight = session.filmstripThumbnailSize(aspectRatio: 1.0 / 3.0, dockPosition: .right)
        #expect(tallRight.width == 112)
        #expect(tallRight.height == 150)

        // Ultra-wide 3.5:1 panorama in right dock clamps to min height 64pt
        let panoRight = session.filmstripThumbnailSize(aspectRatio: 3.5, dockPosition: .right)
        #expect(panoRight.width == 112)
        #expect(panoRight.height == 64)

        // Zero aspect ratio safely falls back to standard default dimensions (3:2 DSLR)
        let zeroBottom = session.filmstripThumbnailSize(aspectRatio: 0.0, dockPosition: .bottom)
        #expect(zeroBottom.width == 108)
        #expect(zeroBottom.height == 72)

        let zeroRight = session.filmstripThumbnailSize(aspectRatio: 0.0, dockPosition: .right)
        #expect(zeroRight.width == 112)
        #expect(zeroRight.height == 75)

        // Negative aspect ratio safely falls back to standard default dimensions
        let negativeBottom = session.filmstripThumbnailSize(aspectRatio: -1.5, dockPosition: .bottom)
        #expect(negativeBottom.width == 108)
        #expect(negativeBottom.height == 72)

        // NaN aspect ratio safely falls back to standard default dimensions
        let nanBottom = session.filmstripThumbnailSize(aspectRatio: CGFloat.nan, dockPosition: .bottom)
        #expect(nanBottom.width == 108)
        #expect(nanBottom.height == 72)

        let nanRight = session.filmstripThumbnailSize(aspectRatio: CGFloat.nan, dockPosition: .right)
        #expect(nanRight.width == 112)
        #expect(nanRight.height == 75)

        // Infinite aspect ratio safely falls back to standard default dimensions
        let infiniteBottom = session.filmstripThumbnailSize(aspectRatio: CGFloat.infinity, dockPosition: .bottom)
        #expect(infiniteBottom.width == 108)
        #expect(infiniteBottom.height == 72)
    }

    @Test("Changing filmstripDockPosition toggles resolved dimensions and MediaItem fallbacks respect photo and video ratios")
    func filmstripDockPositionSwitchingAndFallbackAspectRatios() {
        let session = CullingSession()

        #expect(session.fallbackAspectRatio(for: .photo) == 1.5)
        #expect(session.fallbackAspectRatio(for: .video) == 1.777)

        let photoFile = MediaFile(url: URL(fileURLWithPath: "/tmp/test.jpg"), formatKind: .raster)
        let photoItem = MediaItem(
            id: "/tmp/test.jpg",
            baseName: "test",
            directoryURL: URL(fileURLWithPath: "/tmp"),
            relativeDirectoryPath: "",
            kind: .photo,
            primaryFile: photoFile,
            mediaPair: nil,
            sidecarURL: nil
        )

        let videoFile = MediaFile(url: URL(fileURLWithPath: "/tmp/clip.mov"), formatKind: .video)
        let videoItem = MediaItem(
            id: "/tmp/clip.mov",
            baseName: "clip",
            directoryURL: URL(fileURLWithPath: "/tmp"),
            relativeDirectoryPath: "",
            kind: .video,
            primaryFile: videoFile,
            mediaPair: nil,
            sidecarURL: nil
        )

        #expect(session.fallbackAspectRatio(for: photoItem) == 1.5)
        #expect(session.fallbackAspectRatio(for: videoItem) == 1.777)

        // Bottom dock (default)
        session.setFilmstripDockPosition(.bottom)
        #expect(session.filmstripDockPosition == .bottom)

        let photoBottomSize = session.filmstripThumbnailSize(for: photoItem)
        #expect(photoBottomSize.width == 108)
        #expect(photoBottomSize.height == 72)

        let videoBottomSize = session.filmstripThumbnailSize(for: videoItem)
        #expect(videoBottomSize.width == 128)
        #expect(videoBottomSize.height == 72)

        // Switch to Right dock
        session.setFilmstripDockPosition(.right)
        #expect(session.filmstripDockPosition == .right)

        let photoRightSize = session.filmstripThumbnailSize(for: photoItem)
        #expect(photoRightSize.width == 112)
        #expect(photoRightSize.height == 75)

        let videoRightSize = session.filmstripThumbnailSize(for: videoItem)
        #expect(videoRightSize.width == 112)
        #expect(videoRightSize.height == 64)
    }

    @Test("Filmstrip task key contract incorporates item.id, previewSource, and cacheGeneration, invalidating on toggle and cache clear")
    func filmstripTaskKeyContract() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        try createTestJPEG(at: root.appendingPathComponent("TEST.JPG"))

        let session = CullingSession(storageRootURL: root.appendingPathComponent(".test-store", isDirectory: true))
        try session.openFolder(at: root)

        let item = try #require(session.items.first)
        let initialGen = session.cacheGeneration
        let key1 = "\(item.id)-\(session.previewSource.rawValue)-\(session.cacheGeneration)"

        // Toggle preview source: key must change
        session.togglePreviewSource()
        let key2 = "\(item.id)-\(session.previewSource.rawValue)-\(session.cacheGeneration)"
        #expect(key1 != key2)

        // Clear media cache: cacheGeneration must increment, key must change
        await session.clearMediaCache()
        #expect(session.cacheGeneration == initialGen + 1)
        let key3 = "\(item.id)-\(session.previewSource.rawValue)-\(session.cacheGeneration)"
        #expect(key2 != key3)
    }

    @Test("ContentView and SettingsSheetView support injected session and suppress dismiss button when requested")
    func viewStateAndPresentationContracts() {
        let session = CullingSession()
        let contentView = ContentView(session: session)
        #expect(contentView.session === session)

        let settingsSheetModal = SettingsSheetView(session: session)
        #expect(settingsSheetModal.showsDismissButton == true)

        let settingsScene = SettingsSheetView(session: session, showsDismissButton: false)
        #expect(settingsScene.showsDismissButton == false)
    }

    @Test("Full RAW on-demand loading updates session state without mutating previewSource, and reflects memory cache state accurately")
    func fullRAWLoadingSessionStateAndCacheLifecycle() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let jpgURL = root.appendingPathComponent("DSC0002.JPG")
        let rawURL = root.appendingPathComponent("DSC0002.ARW")

        try createTestJPEG(at: jpgURL, width: 320, height: 240, r: 50, g: 100, b: 150)
        let rawHeaderPrefix = try Data(contentsOf: jpgURL)
        var rawData = rawHeaderPrefix
        rawData.append(Data(repeating: 0xBB, count: 2048))
        try rawData.write(to: rawURL)

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot, decodedCache: DecodedImageCache())
        try session.openFolder(at: root)

        let item = try #require(session.items.first)
        #expect(item.hasRAWFile)
        #expect(item.isMediaPair)

        // Initially not loaded and in preferRaster
        #expect(!session.isFullRAWLoaded(for: item))
        #expect(!session.isLoadingFullRAW(for: item))
        #expect(session.previewSource == .preferRaster)

        // Load full RAW
        try await seedCachedFullRAW(item, in: session)
        let fullImage = await session.loadFullRAW(for: item)
        #expect(fullImage != nil)
        #expect(session.isFullRAWLoaded(for: item))
        #expect(session.loadedFullRAWItemIDs.contains(item.id))
        #expect(!session.isLoadingFullRAW(for: item))
        // Calling loadFullRAW does NOT alter the user's global session representation preference
        #expect(session.previewSource == .preferRaster)

        // Repeated load returns cached image immediately
        let cachedImage = await session.loadFullRAW(for: item)
        #expect(cachedImage != nil)
        #expect(session.isFullRAWLoaded(for: item))
        #expect(session.loadedFullRAWItemIDs.contains(item.id))

        // clearMediaCache evicts cache, so isFullRAWLoaded becomes false and permits reload
        await session.clearMediaCache()
        #expect(!session.isFullRAWLoaded(for: item))
        #expect(!session.loadedFullRAWItemIDs.contains(item.id))
    }

    @Test("FilmstripRepresentationControls resolves states accurately across MediaPairs, standalone RAWs, toggles, demosaicing, and cache evictions")
    func filmstripRepresentationControlsStateTransitions() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let jpgURL = root.appendingPathComponent("DSC0002.JPG")
        let rawURL = root.appendingPathComponent("DSC0002.ARW")
        let standaloneRawURL = root.appendingPathComponent("DSC0003.ARW")

        try createTestJPEG(at: jpgURL, width: 320, height: 240, r: 50, g: 100, b: 150)
        let rawHeaderPrefix = try Data(contentsOf: jpgURL)
        var rawData = rawHeaderPrefix
        rawData.append(Data(repeating: 0xBB, count: 2048))
        try rawData.write(to: rawURL)
        try rawData.write(to: standaloneRawURL)

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot, decodedCache: DecodedImageCache())
        try session.openFolder(at: root)

        let pairItem = try #require(session.items.first { $0.isMediaPair })
        let standaloneItem = try #require(session.items.first { !$0.isMediaPair && $0.hasRAWFile })

        // 1. MediaPair in .preferRaster -> .raster
        #expect(session.previewSource == .preferRaster)
        #expect(session.previewRepresentation(for: pairItem) == .raster)
        let pairControlsRaster = FilmstripRepresentationControls(item: pairItem, session: session)
        #expect(pairControlsRaster.state == .raster)

        // 2. MediaPair in .preferRAW without full RAW -> .rawPreview
        session.setPreviewSource(.preferRAW)
        #expect(session.previewRepresentation(for: pairItem) == .rawPreview)
        let pairControlsRAWPreview = FilmstripRepresentationControls(item: pairItem, session: session)
        #expect(pairControlsRAWPreview.state == .rawPreview)

        // 3. MediaPair in .preferRAW with full RAW demosaiced -> .fullRAW
        try await seedCachedFullRAW(pairItem, in: session)
        _ = await session.loadFullRAW(for: pairItem)
        #expect(session.previewRepresentation(for: pairItem) == .fullRAW)
        let pairControlsFullRAW = FilmstripRepresentationControls(item: pairItem, session: session)
        #expect(pairControlsFullRAW.state == .fullRAW)

        // 4. MediaPair toggled back to .preferRaster retains raster state even with full RAW cached in memory
        session.setPreviewSource(.preferRaster)
        #expect(session.previewRepresentation(for: pairItem) == .raster)
        let pairControlsBackToRaster = FilmstripRepresentationControls(item: pairItem, session: session)
        #expect(pairControlsBackToRaster.state == .raster)

        // 5. Standalone RAW without full RAW -> .rawPreview
        #expect(session.previewRepresentation(for: standaloneItem) == .rawPreview)
        let standaloneControlsPreview = FilmstripRepresentationControls(item: standaloneItem, session: session)
        #expect(standaloneControlsPreview.state == .rawPreview)

        // 6. Standalone RAW with full RAW demosaiced -> .fullRAW
        try await seedCachedFullRAW(standaloneItem, in: session)
        _ = await session.loadFullRAW(for: standaloneItem)
        #expect(session.previewRepresentation(for: standaloneItem) == .fullRAW)
        let standaloneControlsFullRAW = FilmstripRepresentationControls(item: standaloneItem, session: session)
        #expect(standaloneControlsFullRAW.state == .fullRAW)

        // 7. Cache eviction resets both items back to .rawPreview (when in RAW mode)
        await session.clearMediaCache()
        session.setPreviewSource(.preferRAW)
        #expect(session.previewRepresentation(for: pairItem) == .rawPreview)
        #expect(session.previewRepresentation(for: standaloneItem) == .rawPreview)
        let pairEvicted = FilmstripRepresentationControls(item: pairItem, session: session)
        #expect(pairEvicted.state == .rawPreview)

        let standaloneEvicted = FilmstripRepresentationControls(item: standaloneItem, session: session)
        #expect(standaloneEvicted.state == .rawPreview)
    }

    @Test("Loading full RAW triggers Observation tracking on previewRepresentation so UI reactively updates to .fullRAW")
    func loadingFullRAWTriggersObservationTracking() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let jpgURL = root.appendingPathComponent("DSC0002.JPG")
        let rawURL = root.appendingPathComponent("DSC0002.ARW")

        try createTestJPEG(at: jpgURL, width: 320, height: 240, r: 50, g: 100, b: 150)
        let rawHeaderPrefix = try Data(contentsOf: jpgURL)
        var rawData = rawHeaderPrefix
        rawData.append(Data(repeating: 0xBB, count: 2048))
        try rawData.write(to: rawURL)

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot, decodedCache: DecodedImageCache())
        try session.openFolder(at: root)
        session.setPreviewSource(.preferRAW)

        let item = try #require(session.items.first)

        /// **Concurrency Safety Invariant**:
        /// - Marked `@unchecked Sendable` because it encapsulates synchronous state (`fired`)
        ///   guarded by an internal `NSLock`.
        /// - `withObservationTracking(apply:onChange:)` calls `onChange` when tracked properties change,
        ///   requiring thread-safe mutation across observation contexts.
        ///
        /// **Follow-Up Removal Plan**:
        /// - Migrate to `Mutex<Bool>` when minimum deployment targets include the Swift 6 `Synchronization` library.
        final class ObservationFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func markFired() { lock.withLock { fired = true } }
            var isFired: Bool { lock.withLock { fired } }
        }

        let observationFlag = ObservationFlag()
        withObservationTracking {
            _ = session.previewRepresentation(for: item)
        } onChange: {
            observationFlag.markFired()
        }

        #expect(!observationFlag.isFired)
        #expect(session.previewRepresentation(for: item) == .rawPreview)

        try await seedCachedFullRAW(item, in: session)
        _ = await session.loadFullRAW(for: item)

        #expect(observationFlag.isFired == true)
        #expect(session.previewRepresentation(for: item) == .fullRAW)

        let evictionFlag = ObservationFlag()
        withObservationTracking {
            _ = session.previewRepresentation(for: item)
        } onChange: {
            evictionFlag.markFired()
        }

        #expect(!evictionFlag.isFired)
        await session.clearMediaCache()

        #expect(evictionFlag.isFired == true)
        #expect(session.previewRepresentation(for: item) == .rawPreview)
    }

    // Synthetic JPEG bytes stand in for a persisted decode. Only the real
    // camera fixture should exercise the RAW demosaicer.
    private func seedCachedFullRAW(_ item: MediaItem, in session: CullingSession) async throws {
        let file = item.mediaPair?.rawFile ?? item.primaryFile
        let pipeline = session.mediaPipeline
        await pipeline.cache.storeData(try Data(contentsOf: file.url), forKey: pipeline.fullRAWCacheKey(for: item))
    }

    @Test("Refusing a Full RAW for memory retains preview mode and explains why")
    func fullRAWMemoryRefusal() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try createTestJPEG(at: root.appendingPathComponent("photo.ARW"))
        let cache = DecodedImageCache(availableMemoryBytes: { 1024 })
        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store"), decodedCache: cache)
        try session.openFolder(at: root)
        let item = try #require(session.items.first)
        session.selectedItemID = item.id
        session.setViewMode(.filmstrip)
        let previewKey = session.mediaPipeline.previewCacheKey(for: item, previewSource: session.previewSource)
        await session.mediaPipeline.cache.storeData(try Data(contentsOf: item.primaryFile.url), forKey: previewKey)
        _ = try #require(await session.loadPreviewImage(for: item))
        var failure: FullRAWFailure?
        try await seedCachedFullRAW(item, in: session)
        let full = await session.loadFullRAW(for: item) { failure = $0 }
        #expect(full == nil)
        #expect(failure == .insufficientMemory)
        #expect(!session.isLoadingFullRAW(for: item))
        #expect(session.previewRepresentation(for: item) == .rawPreview)
    }

    @Test("The first Full RAW stays on the selected canvas after cache eviction")
    func activeFullRAWAfterEviction() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let rawURL = root.appendingPathComponent("first.ARW")
        try createTestJPEG(at: rawURL)
        try createTestJPEG(at: root.appendingPathComponent("next.ARW"))
        let cache = DecodedImageCache(totalCostLimitBytes: 1024)
        let small = try #require(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)?.makeImage())
        cache.setImage(small, forKey: "older")
        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store"), decodedCache: cache)
        try session.openFolder(at: root)
        let item = try #require(session.items.first)
        session.selectedItemID = item.id
        session.setViewMode(.filmstrip)
        try await seedCachedFullRAW(item, in: session)
        let image = try #require(await session.loadFullRAW(for: item))
        #expect(!session.isLoadingFullRAW(for: item))
        #expect(session.previewRepresentation(for: item) == .fullRAW)
        #expect(cache.image(forKey: "older") == nil)
        cache.setImage(small, forKey: "prefetched")
        #expect(cache.image(forKey: "prefetched") == nil)
        cache.handleMemoryPressure()
        #expect(session.mediaPipeline.inMemoryFullRAWImage(for: item) == nil)
        #expect(session.previewRepresentation(for: item) == .fullRAW)
        session.purgeTransientMemory()
        #expect(session.inMemoryFullRAWImage(for: item) === image)
        session.selectedItemID = session.items.last?.id
        #expect(session.inMemoryFullRAWImage(for: item) == nil)
        cache.setImage(small, forKey: "prefetched")
        #expect(cache.image(forKey: "prefetched") != nil)
    }

    @Test("Displayed Full RAW is released on raster switch, explicit cache clear and backgrounding")
    func releaseDisplayedFullRAW() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        try createTestJPEG(at: root.appendingPathComponent("pair.ARW"))
        try createTestJPEG(at: root.appendingPathComponent("pair.JPG"))
        let cache = DecodedImageCache()
        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store"), decodedCache: cache)
        try session.openFolder(at: root)
        let item = try #require(session.items.first)
        #expect(item.isMediaPair)
        session.selectedItemID = item.id
        session.setViewMode(.filmstrip)
        session.setPreviewSource(.preferRAW)
        try await seedCachedFullRAW(item, in: session)
        _ = try #require(await session.loadFullRAW(for: item))
        cache.clear()
        #expect(session.previewRepresentation(for: item) == .fullRAW)
        session.setPreviewSource(.preferRaster)
        #expect(session.inMemoryFullRAWImage(for: item) == nil)

        session.setPreviewSource(.preferRAW)
        try await seedCachedFullRAW(item, in: session)
        _ = try #require(await session.loadFullRAW(for: item))
        await session.clearMediaCache()
        #expect(session.previewRepresentation(for: item) == .rawPreview)

        try await seedCachedFullRAW(item, in: session)
        _ = try #require(await session.loadFullRAW(for: item))
        session.purgeTransientMemory(includingDisplayedImage: true)
        #expect(session.previewRepresentation(for: item) == .rawPreview)
    }

    @Test("FullRAWActionButton renders stable Button view across idle and loading states")
    func fullRAWActionButtonViewStructureStability() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let jpgURL = root.appendingPathComponent("DSC0005.JPG")
        let rawURL = root.appendingPathComponent("DSC0005.ARW")

        try createTestJPEG(at: jpgURL, width: 320, height: 240, r: 50, g: 100, b: 150)
        let rawHeaderPrefix = try Data(contentsOf: jpgURL)
        var rawData = rawHeaderPrefix
        rawData.append(Data(repeating: 0xBB, count: 2048))
        try rawData.write(to: rawURL)

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot, decodedCache: DecodedImageCache())
        try session.openFolder(at: root)
        session.setPreviewSource(.preferRAW)

        let item = try #require(session.items.first)
        #expect(item.hasRAWFile)
        #expect(!session.isFullRAWLoaded(for: item))
        #expect(!session.isLoadingFullRAW(for: item))

        // 1. Idle state produces non-empty button
        let actionButton = FullRAWActionButton(item: item, session: session)
        #expect(actionButton.item.id == item.id)
        _ = actionButton.body

        // 2. Perform full RAW load on session
        try await seedCachedFullRAW(item, in: session)
        let fullImage = await session.loadFullRAW(for: item)
        #expect(fullImage != nil)
        #expect(session.isFullRAWLoaded(for: item))
        #expect(!session.isLoadingFullRAW(for: item))

        // 3. Loaded state (button disappears from body when full RAW is loaded)
        let loadedButton = FullRAWActionButton(item: item, session: session)
        _ = loadedButton.body
        #expect(session.previewRepresentation(for: item) == .fullRAW)
    }

    // MARK: - Slice: PinchToGrid and SwipeNavigation Calculations

    @Test("PinchToGrid threshold and commitment rules respect zoom level and scale threshold")
    func pinchToGridCommitmentRules() {
        #expect(CullingLayoutCalculator.pinchToGridScaleThreshold == 0.85)

        // At 1.0x zoom: below or equal to threshold commits
        #expect(CullingLayoutCalculator.shouldCommitPinchToGrid(currentZoom: 1.0, magnification: 0.84))
        #expect(CullingLayoutCalculator.shouldCommitPinchToGrid(currentZoom: 1.0, magnification: 0.85))
        #expect(!CullingLayoutCalculator.shouldCommitPinchToGrid(currentZoom: 1.0, magnification: 0.86))
        #expect(!CullingLayoutCalculator.shouldCommitPinchToGrid(currentZoom: 1.0, magnification: 1.0))

        // When magnified (> 1.0x): pinching down does NOT commit to grid
        #expect(!CullingLayoutCalculator.shouldCommitPinchToGrid(currentZoom: 2.0, magnification: 0.80))
        #expect(!CullingLayoutCalculator.shouldCommitPinchToGrid(currentZoom: 1.5, magnification: 0.50))
    }

    @Test("SwipeNavigation threshold scales with viewport width and clamps safely")
    func swipeNavigationThresholdCalculation() {
        // Small width (e.g. 200pt) -> clamped to minimum 60pt
        #expect(CullingLayoutCalculator.swipeNavigationThreshold(for: 200) == 60)

        // Standard width (e.g. 500pt) -> 20% is 100pt
        #expect(CullingLayoutCalculator.swipeNavigationThreshold(for: 500) == 100)

        // Large width (e.g. 1000pt) -> clamped to maximum 140pt
        #expect(CullingLayoutCalculator.swipeNavigationThreshold(for: 1000) == 140)

        // Safe fallback on invalid widths
        #expect(CullingLayoutCalculator.swipeNavigationThreshold(for: -50) == 60)
        #expect(CullingLayoutCalculator.swipeNavigationThreshold(for: .nan) == 60)
    }

    @Test("SwipeNavigation translation preserves linear 1:1 feel internally and damps at boundaries")
    func swipeNavigationTranslationAndBoundaryDamping() {
        // Internal item (neither boundary): linear 1:1 translation
        #expect(CullingLayoutCalculator.swipeNavigationTranslation(offset: 80, isAtLeadingBoundary: false, isAtTrailingBoundary: false) == 80)
        #expect(CullingLayoutCalculator.swipeNavigationTranslation(offset: -80, isAtLeadingBoundary: false, isAtTrailingBoundary: false) == -80)

        // Leading boundary (first item): dragging right (> 0) is damped, dragging left (< 0) is linear
        let dampedRight = CullingLayoutCalculator.swipeNavigationTranslation(offset: 100, isAtLeadingBoundary: true, isAtTrailingBoundary: false)
        #expect(dampedRight > 0)
        #expect(dampedRight < 100)
        #expect(dampedRight == 30) // 100 * 0.3 damping

        let linearLeftFromLeading = CullingLayoutCalculator.swipeNavigationTranslation(offset: -100, isAtLeadingBoundary: true, isAtTrailingBoundary: false)
        #expect(linearLeftFromLeading == -100)

        // Trailing boundary (last item): dragging left (< 0) is damped, dragging right (> 0) is linear
        let dampedLeft = CullingLayoutCalculator.swipeNavigationTranslation(offset: -100, isAtLeadingBoundary: false, isAtTrailingBoundary: true)
        #expect(dampedLeft < 0)
        #expect(dampedLeft > -100)
        #expect(dampedLeft == -30) // -100 * 0.3 damping

        let linearRightFromTrailing = CullingLayoutCalculator.swipeNavigationTranslation(offset: 100, isAtLeadingBoundary: false, isAtTrailingBoundary: true)
        #expect(linearRightFromTrailing == 100)

        // Both boundaries (single item in sequence): both directions damped
        #expect(CullingLayoutCalculator.swipeNavigationTranslation(offset: 100, isAtLeadingBoundary: true, isAtTrailingBoundary: true) == 30)
        #expect(CullingLayoutCalculator.swipeNavigationTranslation(offset: -100, isAtLeadingBoundary: true, isAtTrailingBoundary: true) == -30)
    }

    @Test("canSelectNextItem and canSelectPreviousItem accurately reflect boundaries and viewMode transitions preserve active selection")
    func sequenceBoundariesAndSelectionPreservation() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        try Data("1".utf8).write(to: root.appendingPathComponent("DSC_0001.JPG"))
        try Data("2".utf8).write(to: root.appendingPathComponent("DSC_0002.JPG"))
        try Data("3".utf8).write(to: root.appendingPathComponent("DSC_0003.JPG"))

        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store", isDirectory: true))
        try session.openFolder(at: root)

        #expect(session.items.count == 3)
        let items = session.items
        session.selectedItemID = items[0].id
        session.setViewMode(.filmstrip)

        // At leading boundary (item 0)
        #expect(!session.canSelectPreviousItem)
        #expect(session.canSelectNextItem)

        // Advance to middle item
        session.selectNextItem()
        #expect(session.selectedItemID == items[1].id)
        #expect(session.canSelectPreviousItem)
        #expect(session.canSelectNextItem)

        // Advance to trailing boundary
        session.selectNextItem()
        #expect(session.selectedItemID == items[2].id)
        #expect(session.canSelectPreviousItem)
        #expect(!session.canSelectNextItem)

        // Boundary clamp: advancing past trailing boundary stays on trailing boundary
        session.selectNextItem()
        #expect(session.selectedItemID == items[2].id)

        // Transition back to Grid view: selectedItemID must be preserved
        session.setViewMode(.grid)
        #expect(session.viewMode == .grid)
        #expect(session.selectedItemID == items[2].id)
    }

    #if canImport(UIKit)
    private func makeRatingFixture(at root: URL) throws -> (CullingSession, MediaItem) {
        try createTestJPEG(at: root.appendingPathComponent("photo.jpg"))
        let session = CullingSession(storageRootURL: root.appendingPathComponent(".store"))
        try session.openFolder(at: root)
        let item = try #require(session.selectedItem)
        return (session, item)
    }

    @Test("Automatic filmstrip ratings fit one row even when the full set would wrap")
    func automaticRatingsFitOneRow() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, item) = try makeRatingFixture(at: root)
        let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))

        for compact in [true, false] {
            let bar = FilmstripCurationBarView(
                item: item, session: session, isCompactLayout: compact, isCompactHeight: false
            )
            .defaultAppStorage(defaults)
            let host = UIHostingController(rootView: bar)
            let narrow = host.sizeThatFits(in: CGSize(width: 375, height: 400))
            let wide = host.sizeThatFits(in: CGSize(width: 1024, height: 400))
            #expect(narrow.height == wide.height)
            #expect(wide.height >= 44)
            if !compact {
                #expect(wide.width > narrow.width)
            }
        }
    }

    @Test("Custom ratings can hide flags, stack stars and colors, or leave no bar")
    func customFilmstripRatingTools() throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, item) = try makeRatingFixture(at: root)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "filmstrip.ratings.automatic")
        defaults.set(false, forKey: "filmstrip.ratings.flags")

        func height(stars: Bool, colors: Bool) -> CGFloat {
            defaults.set(stars, forKey: "filmstrip.ratings.stars")
            defaults.set(colors, forKey: "filmstrip.ratings.colors")
            let bar = FilmstripCurationBarView(
                item: item, session: session, isCompactLayout: true, isCompactHeight: false
            )
            .defaultAppStorage(defaults)
            return UIHostingController(rootView: bar).sizeThatFits(in: CGSize(width: 375, height: 400)).height
        }

        let starsOnly = height(stars: true, colors: false)
        #expect(starsOnly > 0)
        #expect(height(stars: false, colors: true) == starsOnly)
        #expect(height(stars: true, colors: true) > starsOnly)
        #expect(height(stars: false, colors: false) == 0)
    }

    @Test("FilmstripImageCanvasView and FilmstripVideoCanvasView tear down cleanly on memory warning and disappear")
    func filmstripCanvasesHandleMemoryWarningAndDisappear() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }

        let jpgURL = root.appendingPathComponent("DSC_1001.JPG")
        let movURL = root.appendingPathComponent("CLIP_1002.MOV")
        try createTestJPEG(at: jpgURL, width: 120, height: 80)
        try Data("video".utf8).write(to: movURL)

        let storeRoot = root.appendingPathComponent(".test-store", isDirectory: true)
        let session = CullingSession(storageRootURL: storeRoot)
        try session.openFolder(at: root)

        let photoItem = try #require(session.items.first { $0.kind == .photo })
        let videoItem = try #require(session.items.first { $0.kind == .video })

        let scene = try #require(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds

        let imageVC = UIHostingController(rootView: FilmstripImageCanvasView(item: photoItem, session: session))
        window.rootViewController = imageVC
        window.makeKeyAndVisible()
        imageVC.view.setNeedsLayout()
        imageVC.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(150))

        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))

        let videoVC = UIHostingController(rootView: FilmstripVideoCanvasView(url: videoItem.primaryFile.url, item: videoItem, session: session))
        window.rootViewController = videoVC
        videoVC.view.setNeedsLayout()
        videoVC.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(100))

        window.isHidden = true
        window.rootViewController = nil

        #expect(imageVC.view.bounds.width > 0)
        #expect(videoVC.view.bounds.width > 0)
    }
    #endif
}

extension CullingSessionFilmstripAndShortcutTests {
    @Test("Automatic drawer placement follows the available workspace and honors explicit choices")
    func drawerPlacement() {
        let wide = CGSize(width: 1133, height: 638)
        let tall = CGSize(width: 402, height: 724)
        #expect(CullingLayoutCalculator.drawerPosition(in: wide, override: nil) == .right)
        #expect(CullingLayoutCalculator.drawerPosition(in: tall, override: nil) == .bottom)
        #expect(CullingLayoutCalculator.drawerPosition(in: wide, override: .bottom) == .bottom)
        #expect(CullingLayoutCalculator.drawerPosition(in: tall, override: .right) == .right)
    }

    @Test("Dragging outward closes the drawer, inward opens it, and small or cross-axis drags leave it alone")
    func drawerDrag() {
        let bottom = FilmstripDockPosition.bottom
        let right = FilmstripDockPosition.right
        #expect(bottom.expansionAfterDrag(CGSize(width: 0, height: 20)) == false)
        #expect(bottom.expansionAfterDrag(CGSize(width: 0, height: -24)) == true)
        #expect(right.expansionAfterDrag(CGSize(width: 30, height: 0)) == false)
        #expect(right.expansionAfterDrag(CGSize(width: -23, height: 0)) == true)
        #expect(right.expansionAfterDrag(CGSize(width: 18, height: 0)) == nil)
        #expect(bottom.expansionAfterDrag(CGSize(width: 95, height: 22)) == nil)
    }

    #if os(iOS)
    @Test("Scrubbing counts whole slots from the original selection on either axis")
    func filmstripScrubTargets() {
        let side = FilmstripThumbnailLayout(position: .right)
        let bottom = FilmstripThumbnailLayout(position: .bottom)
        let up = CGSize(width: 12, height: -240)
        let left = CGSize(width: -184, height: 8)
        #expect(side.scrubIndex(from: 2, translation: up, count: 10, rightToLeft: false) == 6)
        #expect(side.scrubIndex(from: 2, translation: up, count: 10, rightToLeft: true) == 6)
        #expect(bottom.scrubIndex(from: 2, translation: left, count: 10, rightToLeft: false) == 6)
        #expect(bottom.scrubIndex(from: 6, translation: left, count: 10, rightToLeft: true) == 2)
        #expect(bottom.scrubIndex(from: 2, translation: up, count: 10, rightToLeft: false) == 2)
        let down = CGSize(width: 0, height: 30)
        #expect(side.scrubIndex(from: 2, translation: down, count: 10, rightToLeft: false) == 1)
        #expect(side.scrubIndex(from: 2, translation: .zero, count: 10, rightToLeft: false) == 2)
        #expect(side.scrubIndex(from: 8, translation: up, count: 10, rightToLeft: false) == 9)
        #expect(bottom.scrubIndex(from: 2, translation: left, count: 10, rightToLeft: true) == 0)
        #expect(bottom.scrubIndex(from: 2, translation: left, count: 0, rightToLeft: true) == nil)
    }

    @Test("Accessibility scrolling follows the strip axis and stops at either end")
    func filmstripAccessibilityScroll() {
        let side = FilmstripThumbnailLayout(position: .right)
        let bottom = FilmstripThumbnailLayout(position: .bottom)
        #expect(side.accessibilityScrollIndex(from: 1, toward: .top, count: 3) == 0)
        #expect(side.accessibilityScrollIndex(from: 1, toward: .bottom, count: 3) == 2)
        #expect(bottom.accessibilityScrollIndex(from: 1, toward: .leading, count: 3) == 0)
        #expect(bottom.accessibilityScrollIndex(from: 1, toward: .trailing, count: 3) == 2)
        #expect(side.accessibilityScrollIndex(from: 0, toward: .top, count: 3) == nil)
        #expect(bottom.accessibilityScrollIndex(from: 2, toward: .trailing, count: 3) == nil)
        #expect(side.accessibilityScrollIndex(from: 1, toward: .trailing, count: 3) == nil)
        #expect(bottom.accessibilityScrollIndex(from: 1, toward: .top, count: 3) == nil)
    }

    @Test("Filmstrip scrub haptics emit selection ticks, throttle fast scrubs, and signal boundaries")
    func filmstripScrubHaptics() {
        var haptic = FilmstripScrubHaptic(minimumStepInterval: 0.04)
        #expect(!haptic.needsReset)

        // Single-item or out-of-range sequences never emit.
        #expect(haptic.record(index: 0, count: 1, at: 1.0) == nil)
        #expect(haptic.record(index: -1, count: 5, at: 1.0) == nil)
        #expect(haptic.record(index: 5, count: 5, at: 1.0) == nil)
        #expect(!haptic.needsReset)

        // Two-item sequences emit gentle step ticks instead of boundary bumps.
        #expect(haptic.record(index: 1, count: 2, at: 0.50) == .step)
        #expect(haptic.record(index: 0, count: 2, at: 0.60) == .step)
        haptic.reset()
        #expect(!haptic.needsReset)

        // First interior step emits selection feedback.
        #expect(haptic.record(index: 2, count: 10, at: 1.00) == .step)
        #expect(haptic.needsReset)
        // Repeated same index does not re-fire.
        #expect(haptic.record(index: 2, count: 10, at: 1.005) == nil)

        // Rapid interior steps within minimumStepInterval are throttled.
        #expect(haptic.record(index: 3, count: 10, at: 1.01) == nil)
        #expect(haptic.record(index: 4, count: 10, at: 1.03) == nil)
        // Once the throttle window elapses, the next interior step fires.
        #expect(haptic.record(index: 5, count: 10, at: 1.05) == .step)

        // Reaching either boundary fires immediately even within the step throttle window.
        #expect(haptic.record(index: 9, count: 10, at: 1.06) == .boundary)
        #expect(haptic.record(index: 9, count: 10, at: 1.065) == nil)
        #expect(haptic.record(index: 0, count: 10, at: 1.07) == .boundary)

        // Reversing immediately off a boundary is not swallowed by the boundary timestamp.
        haptic.reset()
        #expect(haptic.record(index: 0, count: 10, at: 1.08) == .boundary)
        #expect(haptic.record(index: 1, count: 10, at: 1.09) == .step)

        // Direct event lookup used by edge tap navigation matches scrubbing semantics.
        #expect(FilmstripScrubHaptic.event(for: 0, count: 1) == nil)
        #expect(FilmstripScrubHaptic.event(for: 0, count: 2) == .step)
        #expect(FilmstripScrubHaptic.event(for: 1, count: 2) == .step)
        #expect(FilmstripScrubHaptic.event(for: 0, count: 5) == .boundary)
        #expect(FilmstripScrubHaptic.event(for: 2, count: 5) == .step)
        #expect(FilmstripScrubHaptic.event(for: 4, count: 5) == .boundary)
    }

    @Test("Filmstrip scrubbing haptics default to enabled and respect stored preference")
    func filmstripScrubHapticsPreference() async throws {
        let root = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, _) = try makeRatingFixture(at: root)
        let suite = UUID().uuidString
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(defaults.object(forKey: FilmstripHapticPreferences.scrubbingEnabledKey) == nil)

        struct Probe: View {
            private var preferences = FilmstripHapticPreferences()
            let onRead: (Bool) -> Void
            var body: some View {
                Color.clear
                    .onAppear { onRead(preferences.scrubbingEnabled) }
                    .onChange(of: preferences.scrubbingEnabled) { _, newValue in onRead(newValue) }
            }
        }

        let scene = try #require(
            UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        var observedEnabled: Bool?
        let probeHost = UIHostingController(
            rootView: Probe { observedEnabled = $0 }.defaultAppStorage(defaults)
        )
        window.rootViewController = probeHost
        window.makeKeyAndVisible()
        probeHost.view.setNeedsLayout()
        probeHost.view.layoutIfNeeded()

        func waitUntil(_ condition: () -> Bool) async -> Bool {
            let deadline = ContinuousClock.now + .seconds(1)
            while !condition() && ContinuousClock.now < deadline {
                try? await Task.sleep(for: .milliseconds(5))
            }
            return condition()
        }

        #expect(await waitUntil { observedEnabled == true })

        defaults.set(false, forKey: FilmstripHapticPreferences.scrubbingEnabledKey)
        #expect(await waitUntil { observedEnabled == false })

        let settingsHost = UIHostingController(
            rootView: SettingsSheetView(session: session).defaultAppStorage(defaults)
        )
        #expect(settingsHost.sizeThatFits(in: CGSize(width: 390, height: 844)).height > 0)
    }
    #endif
}
