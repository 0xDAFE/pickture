#if os(iOS) && targetEnvironment(simulator)
import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest

final class FilmstripGestureTests: XCTestCase {
    @MainActor
    private func openPhoto() throws -> XCUIApplication {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let photos = root.appending(path: "Photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)
        let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "Scrub", withExtension: "mov"))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2400, height: 1600), format: format)
        let jpeg = renderer.jpegData(withCompressionQuality: 0.8) { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 2400, height: 1600))
        }
        for index in 1...9 {
            if index == 6 {
                try FileManager.default.copyItem(at: video, to: photos.appending(path: "Frame6.mov"))
            } else {
                try jpeg.write(to: photos.appending(path: "Frame\(index).jpg"))
            }
        }
        let app = XCUIApplication()
        app.launchEnvironment["PICKTURE_UI_TEST_ROOT"] = root.path()
        app.launchArguments = ["-library.gridStyle", "square", "-library.zoom", "2", "-filmstrip.ratings.automatic", "YES"]
        app.launch()
        addTeardownBlock { @MainActor in
            app.terminate()
            try FileManager.default.removeItem(at: root)
        }
        let photo = gridPhoto(in: app)
        XCTAssertTrue(photo.waitForExistence(timeout: 8))
        photo.tap()
        XCTAssertTrue(app.buttons["PhotoCanvas"].waitForExistence(timeout: 5))
        return app
    }

    @MainActor
    private func gridPhoto(in app: XCUIApplication) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frame3'")).firstMatch
    }

    @MainActor
    func testZoomOutStaysInFilmstripThenGridReopens() throws {
        let app = try openPhoto()
        let canvas = app.buttons["PhotoCanvas"].firstMatch
        let info = app.buttons["MediaInfo"].firstMatch
        canvas.tap()
        XCTAssertTrue(info.waitForNonExistence(timeout: 3))
        let fit = canvas.value as? String
        canvas.pinch(withScale: 2.4, velocity: 2)
        XCTAssertNotEqual(canvas.value as? String, fit)
        canvas.pinch(withScale: 0.14, velocity: -1.2)
        XCTAssertTrue(canvas.exists)
        XCTAssertFalse(info.exists)
        XCTAssertEqual(canvas.value as? String, fit)

        // Only a separate pinch starting at fit should leave the viewer.
        canvas.pinch(withScale: 0.53, velocity: -1.4)
        let photo = gridPhoto(in: app)
        XCTAssertTrue(photo.waitForExistence(timeout: 4))
        photo.tap()
        XCTAssertTrue(canvas.waitForExistence(timeout: 4))
    }

    @MainActor
    func testPhotoAndVideoDecisionsSurviveFilteringAndRelaunch() throws {
        let app = try openPhoto()
        let canvas = app.buttons["PhotoCanvas"].firstMatch
        XCTAssertFalse(canvas.label.contains("RAW"), canvas.label)
        let controls = app.otherElements["Curation Controls"]
        controls.buttons["Picked"].tap()
        app.buttons["BackButton"].firstMatch.tap()
        let video = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frame6'")).firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 4))
        video.tap()
        XCTAssertTrue(app.buttons["MediaInfo"].waitForExistence(timeout: 4))
        let reject = controls.buttons["Rejected"]
        reject.tap()
        XCTAssertTrue(reject.isSelected)
        XCTAssertTrue(app.buttons["All changes saved"].firstMatch.waitForExistence(timeout: 6))
        app.buttons["BackButton"].firstMatch.tap()
        XCTAssertTrue(video.label.contains("Rejected"), video.label)

        app.terminate()
        app.launch()
        let flags = app.segmentedControls["FlagFilter"]
        XCTAssertTrue(flags.waitForExistence(timeout: 8))
        flags.buttons["Picked"].tap()
        let photo = gridPhoto(in: app)
        XCTAssertTrue(photo.waitForExistence(timeout: 3))
        XCTAssertTrue(photo.label.contains("Picked"))
        XCTAssertTrue(video.waitForNonExistence(timeout: 3))
        flags.buttons["Rejected"].tap()
        let rejected = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frame6' AND label CONTAINS 'Rejected'")).firstMatch
        XCTAssertTrue(rejected.waitForExistence(timeout: 4))
        XCTAssertTrue(photo.waitForNonExistence(timeout: 3))
    }

    @MainActor
    private func openPhotoForColorMenu() throws -> XCUIApplication {
        let original = XCUIDevice.shared.orientation
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = original }
        XCUIDevice.shared.orientation = UIDevice.current.userInterfaceIdiom == .pad ? .landscapeLeft : .portrait
        return try openPhoto()
    }

    @MainActor
    func testCompactColorMenuAppliesAndClearsLabel() throws {
        let app = try openPhotoForColorMenu()
        let menu = app.buttons["Color Label"].firstMatch
        if UIDevice.current.userInterfaceIdiom == .pad && !menu.exists {
            // A sidebar or the inline inspector makes the rating bar collapse on wider iPads.
            let sidebar = app.buttons["Show Sidebar"].firstMatch
            if sidebar.exists { sidebar.tap() }
            if !menu.waitForExistence(timeout: 2) { app.buttons["MediaInfo"].firstMatch.tap() }
        }
        XCTAssertTrue(menu.waitForExistence(timeout: 3))
        menu.tap()
        try assertSwatch(in: app.buttons["Red"].firstMatch, color: .systemRed)
        app.buttons["Green"].firstMatch.tap()
        XCTAssertEqual(menu.value as? String, "Green")
        menu.tap()
        app.buttons["None"].firstMatch.tap()
        XCTAssertEqual(menu.value as? String, "None")
    }

    @MainActor
    func testMoreColorsShowsOrangeSwatchOnIOS17() throws {
        if #available(iOS 18, *) { throw XCTSkip("iOS 17 menu rendering fallback") }
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires the full rating bar")
        let app = try openPhotoForColorMenu()
        app.buttons["More Colors"].firstMatch.tap()
        let orange = app.buttons["Orange"].firstMatch
        try assertSwatch(in: orange, color: .systemOrange)
        orange.tap()
        XCTAssertEqual(app.buttons["More Colors"].firstMatch.value as? String, "Orange")
    }

    // A menu can report the correct selection while drawing every icon in white.
    // Sample the row without depending on which side of the label holds the icon.
    @MainActor
    private func assertSwatch(in row: XCUIElement, color: UIColor) throws {
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        let image = try XCTUnwrap(row.screenshot().image.cgImage)
        let width = 128, height = 24
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0
        XCTAssertTrue(color.getRed(&red, green: &green, blue: &blue, alpha: nil))
        let matches = stride(from: 0, to: width * height * 4, by: 4).filter { i in
            abs(Int(pixels[i]) - Int(red * 255)) < 45 &&
            abs(Int(pixels[i + 1]) - Int(green * 255)) < 45 &&
            abs(Int(pixels[i + 2]) - Int(blue * 255)) < 45
        }
        XCTAssertGreaterThan(matches.count, 5, "Missing color swatch for \(row.label)")
    }

    @MainActor
    func testInfoStaysOpenAcrossIPadRotation() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Requires an iPad layout")
        let device = XCUIDevice.shared
        let original = device.orientation
        defer { device.orientation = original }
        device.orientation = .landscapeLeft
        let app = try openPhoto()
        app.buttons["MediaInfo"].firstMatch.tap()
        let done = app.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 4))
        device.orientation = .portrait
        XCTAssertTrue(done.waitForExistence(timeout: 4))
        done.tap()
        XCTAssertTrue(done.waitForNonExistence(timeout: 3))
        let canvas = app.buttons["PhotoCanvas"].firstMatch
        XCTAssertTrue(canvas.isHittable)
        XCTAssertTrue(canvas.label.hasPrefix("Frame3"))
    }

    @MainActor
    func testFilmstripTapsFollowTheExpandedSelectionGap() throws {
        let app = try openPhoto()
        let strip = app.scrollViews["Thumbnails"].firstMatch
        let third = strip.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frame3'")).firstMatch
        let fourth = strip.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frame4'")).firstMatch
        let fifth = strip.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frame5'")).firstMatch
        XCTAssertTrue(fourth.waitForExistence(timeout: 4))
        let side = strip.frame.height > strip.frame.width
        let axis: KeyPath<CGRect, CGFloat> = side ? \.midY : \.midX
        let selected = third.frame[keyPath: axis]
        let neighbor = fourth.frame[keyPath: axis]
        let next = fifth.frame[keyPath: axis]
        XCTAssertGreaterThan(abs(neighbor - selected), abs(next - neighbor))

        // These edges lie beyond the original scroll slots when the strip opens up.
        let edge: CGFloat = neighbor > selected ? 0.88 : 0.12
        let trailing = CGVector(dx: side ? 0.5 : edge, dy: side ? edge : 0.5)
        let leading = CGVector(dx: 1 - trailing.dx, dy: 1 - trailing.dy)
        fourth.coordinate(withNormalizedOffset: trailing).tap()
        XCTAssertTrue(fourth.isSelected)
        third.coordinate(withNormalizedOffset: leading).tap()
        XCTAssertTrue(third.isSelected)
        XCTAssertTrue(app.buttons["PhotoCanvas"].firstMatch.label.hasPrefix("Frame3"))
    }

    @MainActor
    func testScrubbingFromLoadedVideoContinuesPastFirstNeighbor() throws {
        let device = XCUIDevice.shared
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        let original = device.orientation
        if isPad { device.orientation = .landscapeLeft }
        defer { if isPad { device.orientation = original } }

        let app = try openPhoto()
        let strip = app.scrollViews["Thumbnails"].firstMatch
        let video = strip.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frame6'")).firstMatch
        XCTAssertTrue(video.waitForExistence(timeout: 4))
        video.tap()
        XCTAssertTrue(video.isSelected)
        let side = strip.frame.height > strip.frame.width
        let start = strip.coordinate(withNormalizedOffset: CGVector(dx: side ? 0.5 : 0.2, dy: side ? 0.32 : 0.5))
        let end = start.withOffset(CGVector(dx: side ? 0 : 184, dy: side ? 240 : 0))
        start.press(forDuration: 0.06, thenDragTo: end, withVelocity: 125, thenHoldForDuration: 0.35)
        let canvas = app.buttons["PhotoCanvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 3))
        XCTAssertTrue(canvas.label.hasPrefix("Frame2"), canvas.label)
        let selected = strip.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Frame2'")).firstMatch
        XCTAssertTrue(selected.isSelected)
        if side {
            XCTAssertEqual(selected.frame.midY, canvas.frame.midY, accuracy: 1)
        } else {
            XCTAssertEqual(selected.frame.midX, strip.frame.midX, accuracy: 1)
        }
    }

    @MainActor
    func testScrubbingPastVideoReachesNextPhoto() throws {
        let app = try openPhoto()
        let strip = app.scrollViews["Thumbnails"].firstMatch
        XCTAssertTrue(strip.waitForExistence(timeout: 4))
        let side = strip.frame.height > strip.frame.width
        let start = strip.coordinate(withNormalizedOffset: CGVector(dx: side ? 0.5 : 0.8, dy: side ? 0.8 : 0.5))
        // Four thumbnail intervals cross the video at frame 6.
        let end = start.withOffset(CGVector(dx: side ? 0 : -184, dy: side ? -240 : 0))
        start.press(forDuration: 0.06, thenDragTo: end, withVelocity: 125, thenHoldForDuration: 0.35)
        let canvas = app.buttons["PhotoCanvas"].firstMatch
        XCTAssertTrue(canvas.waitForExistence(timeout: 3))
        XCTAssertTrue(canvas.label.contains("Frame7"), canvas.label)
    }
    @MainActor
    func testViewerAndInfoDisplayCaptureLocalExifTime() throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let photos = root.appending(path: "Photos")
        try FileManager.default.createDirectory(at: photos, withIntermediateDirectories: true)

        func writeJPEG(name: String, dateTimeOriginal: String, offsetTimeOriginal: String?, color: UIColor) throws {
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 400, height: 300), format: format)
            let image = renderer.image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
            }
            let cgImage = try XCTUnwrap(image.cgImage)
            let url = photos.appending(path: name)
            let dest = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            var exif: [CFString: Any] = [
                kCGImagePropertyExifDateTimeOriginal: dateTimeOriginal,
                kCGImagePropertyExifDateTimeDigitized: dateTimeOriginal
            ]
            if let offsetTimeOriginal {
                exif[kCGImagePropertyExifOffsetTimeOriginal] = offsetTimeOriginal
                exif[kCGImagePropertyExifOffsetTimeDigitized] = offsetTimeOriginal
                exif[kCGImagePropertyExifOffsetTime] = offsetTimeOriginal
            }
            let props: [CFString: Any] = [
                kCGImagePropertyTIFFDictionary: [
                    kCGImagePropertyTIFFModel: "Sony A7RV",
                    kCGImagePropertyTIFFDateTime: dateTimeOriginal
                ],
                kCGImagePropertyExifDictionary: exif
            ]
            CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
        }

        try writeJPEG(name: "01_tokyo.jpg", dateTimeOriginal: "2026:12:30 14:30:00", offsetTimeOriginal: "+09:00", color: .systemBlue)
        try writeJPEG(name: "02_local.jpg", dateTimeOriginal: "2026:12:30 16:45:00", offsetTimeOriginal: nil, color: .systemOrange)
        try writeJPEG(name: "03_california.jpg", dateTimeOriginal: "2026:07:15 09:00:00", offsetTimeOriginal: "-07:00", color: .systemGreen)

        let app = XCUIApplication()
        app.launchEnvironment["PICKTURE_UI_TEST_ROOT"] = root.path()
        app.launchArguments = ["-library.gridStyle", "square", "-library.zoom", "2"]
        app.launch()
        addTeardownBlock { @MainActor in
            app.terminate()
            try? FileManager.default.removeItem(at: root)
        }

        let cases: [(prefix: String, expectedHeaderTimes: [String], expectedInfoTimes: [String], expectedDay: String)] = [
            ("01_tokyo", ["14:30", "2:30"], ["14:30:00", "2:30:00"], "30"),
            ("02_local", ["16:45", "4:45"], ["16:45:00", "4:45:00"], "30"),
            ("03_california", ["09:00", "9:00"], ["09:00:00", "9:00:00"], "15")
        ]

        // Open first photo from the grid, then step through via filmstrip thumbnails
        let firstGridPhoto = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '01_tokyo'")).firstMatch
        XCTAssertTrue(firstGridPhoto.waitForExistence(timeout: 8))
        firstGridPhoto.tap()
        XCTAssertTrue(app.buttons["PhotoCanvas"].waitForExistence(timeout: 5))

        for (index, item) in cases.enumerated() {
            if index > 0 {
                let strip = app.scrollViews["Thumbnails"].firstMatch
                XCTAssertTrue(strip.waitForExistence(timeout: 4))
                let thumb = strip.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", item.prefix)).firstMatch
                XCTAssertTrue(thumb.waitForExistence(timeout: 4))
                thumb.tap()
            }

            let headerPredicate = NSPredicate(
                format: "label CONTAINS %@ OR label CONTAINS %@",
                item.expectedHeaderTimes[0],
                item.expectedHeaderTimes[1]
            )
            let headerElement = app.navigationBars.descendants(matching: .any).matching(headerPredicate).firstMatch
            XCTAssertTrue(
                headerElement.waitForExistence(timeout: 5),
                "Expected ViewerTitle header to display \(item.expectedHeaderTimes) for \(item.prefix)"
            )
            XCTAssertTrue(
                headerElement.label.contains(item.expectedDay),
                "Expected day \(item.expectedDay) in header '\(headerElement.label)' for \(item.prefix)"
            )

            let infoButton = app.buttons["MediaInfo"].firstMatch
            XCTAssertTrue(infoButton.waitForExistence(timeout: 4))
            infoButton.tap()

            let infoPredicate = NSPredicate(
                format: "label CONTAINS %@ OR label CONTAINS %@",
                item.expectedInfoTimes[0],
                item.expectedInfoTimes[1]
            )
            let infoDateText = app.staticTexts.matching(infoPredicate).firstMatch
            XCTAssertTrue(
                infoDateText.waitForExistence(timeout: 5),
                "Expected Info sheet to display \(item.expectedInfoTimes) for \(item.prefix)"
            )
            XCTAssertTrue(
                infoDateText.label.contains(item.expectedDay),
                "Expected day \(item.expectedDay) in '\(infoDateText.label)' for \(item.prefix)"
            )

            let doneButton = app.buttons["Done"].firstMatch
            XCTAssertTrue(doneButton.waitForExistence(timeout: 3))
            doneButton.tap()
        }
    }
}
#endif
