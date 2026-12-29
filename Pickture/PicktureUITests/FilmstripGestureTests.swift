#if os(iOS) && targetEnvironment(simulator)
import UIKit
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
        app.launchArguments = ["-library.gridStyle", "square", "-library.zoom", "2"]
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
}
#endif
