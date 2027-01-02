import CoreGraphics
import Testing
@testable import Pickture

struct PhotoBrowsingTests {
    private let viewport = CGSize(width: 390, height: 660)

    @Test("Disabling navigation motion keeps the canvas still and preserves Swipe Culling")
    func filmstripMotion() {
        let standard = FilmstripMotion(navigationAnimationsDisabled: false, reduceMotion: false)
        #expect(standard.tracksNavigationDrag)
        #expect(standard.animatesNavigation)
        #expect(standard.animatesSwipeCulling)

        let instant = FilmstripMotion(navigationAnimationsDisabled: true, reduceMotion: false)
        #expect(!instant.tracksNavigationDrag)
        #expect(!instant.animatesNavigation)
        #expect(instant.animatesSwipeCulling)

        let reduced = FilmstripMotion(navigationAnimationsDisabled: false, reduceMotion: true)
        #expect(reduced.tracksNavigationDrag)
        #expect(!reduced.animatesNavigation)
        #expect(!reduced.animatesSwipeCulling)

        let both = FilmstripMotion(navigationAnimationsDisabled: true, reduceMotion: true)
        #expect(!both.tracksNavigationDrag)
        #expect(!both.animatesNavigation)
        #expect(!both.animatesSwipeCulling)
    }

    @Test("Only a steady horizontal drag can commit a swipe action")
    func swipeIntent() {
        #expect(FilmstripDrag(translation: CGSize(width: 1, height: -2)) == nil)
        #expect(FilmstripDrag(translation: CGSize(width: 85, height: 90)) == nil)
        #expect(FilmstripDrag(translation: CGSize(width: -110, height: 22)) == .horizontal)
        #expect(FilmstripDrag(translation: CGSize(width: -110, height: 220)) == .vertical)
        #expect(FilmstripDrag(translation: CGSize(width: CGFloat.infinity, height: 0)) == nil)

        for (x, direction) in [(-100.0, SwipeDirection.left), (100.0, .right)] {
            let drag = CGSize(width: x, height: -5)
            #expect(FilmstripDrag.horizontal.action(
                translation: drag, predicted: drag, viewport: viewport, swipeCulling: true
            ) == .curate(direction))
            #expect(FilmstripDrag.vertical.action(
                translation: drag, predicted: drag, viewport: viewport, swipeCulling: true
            ) == nil)
        }
    }

    @Test("A short flick turns the page but never applies curation")
    func navigationVersusCulling() {
        let distance = CGSize(width: -42, height: 6)
        let prediction = CGSize(width: -240, height: 6)
        #expect(FilmstripDrag.horizontal.action(
            translation: distance, predicted: prediction, viewport: viewport, swipeCulling: false
        ) == .navigate(.next))
        #expect(FilmstripDrag.horizontal.action(
            translation: distance, predicted: prediction, viewport: viewport, swipeCulling: true
        ) == nil)
        #expect(FilmstripDrag.horizontal.action(
            translation: distance, predicted: CGSize(width: 200, height: 6), viewport: viewport, swipeCulling: false
        ) == nil)
        #expect(FilmstripDrag.horizontal.action(
            translation: CGSize(width: 121, height: 0), predicted: .zero, viewport: viewport, swipeCulling: false
        ) == .navigate(.previous))
    }

    @Test("A diagonal finish or a short pan on iPad cannot apply a rating")
    func cullingThresholds() {
        let tablet = CGSize(width: 744, height: 900)
        let fastLeft = CGSize(width: -640, height: 0)
        for drag in [
            CGSize(width: -139, height: 10),
            CGSize(width: -160, height: 160)
        ] {
            #expect(FilmstripDrag.horizontal.action(
                translation: drag, predicted: fastLeft, viewport: tablet, swipeCulling: true
            ) == nil)
        }
        #expect(FilmstripDrag.horizontal.action(
            translation: CGSize(width: -140, height: -20), predicted: fastLeft, viewport: tablet, swipeCulling: true
        ) == .curate(.left))
    }

    @Test("Vertical gestures stay distinct from swipe culling")
    func verticalIntent() {
        for culling in [false, true] {
            let down = CGSize(width: 110, height: 200)
            let up = CGSize(width: -110, height: -200)
            #expect(FilmstripDrag.vertical.action(
                translation: down, predicted: down, viewport: viewport, swipeCulling: culling
            ) == .returnToGrid)
            #expect(FilmstripDrag.vertical.action(
                translation: up, predicted: up, viewport: viewport, swipeCulling: culling
            ) == .showInfo)
            #expect(FilmstripDrag.horizontal.action(
                translation: up, predicted: up, viewport: viewport, swipeCulling: culling
            ) == nil)
            #expect(FilmstripDrag.vertical.action(
                translation: CGSize(width: 0, height: 24), predicted: down, viewport: viewport, swipeCulling: culling
            ) == nil)
        }
    }

    #if os(iOS)
    @MainActor
    @Test("The library adapts to its container and reserves room for rating buttons")
    func gridSizes() {
        #expect(LibraryZoom.medium.columnCount(width: 390, style: .square) == 3)
        #expect(LibraryZoom.medium.columnCount(width: 744, style: .square) == 6)
        #expect(LibraryZoom.medium.columnCount(width: 390, style: .details) == 2)
        #expect(LibraryZoom.overview.columnCount(width: .nan, style: .aspectRatio) == 1)
        for style in LibraryGridStyle.allCases {
            for width: CGFloat in [280, 320, 375, 390, 402, 744, 1024, 1366] {
                let counts = LibraryZoom.allCases.map { $0.columnCount(width: width, style: style) }
                let minimumWidth: CGFloat = style == .details ? 182 : 50
                #expect(counts == counts.sorted(by: >))
                #expect(counts.allSatisfy { $0 > 0 && width / CGFloat($0) >= minimumWidth })
                for level in LibraryZoom.allCases {
                    let count = level.columnCount(width: width, style: style)
                    let larger = level.zoomed(by: 1.5, width: width, style: style)
                    let smaller = level.zoomed(by: 0.5, width: width, style: style)
                    #expect(larger.columnCount(width: width, style: style) == (counts.first { $0 < count } ?? count))
                    #expect(smaller.columnCount(width: width, style: style) == (counts.last { $0 > count } ?? count))
                }
            }
        }
    }

    @MainActor
    @Test("Pinching changes one grid size and respects the ends of the scale")
    func gridZoom() {
        #expect(LibraryZoom.medium.zoomed(by: 1.04, width: 390, style: .square) == .medium)
        #expect(LibraryZoom.medium.zoomed(by: 0.95, width: 390, style: .square) == .medium)
        #expect(LibraryZoom.medium.zoomed(by: 1.35, width: 390, style: .square) == .large)
        #expect(LibraryZoom.medium.zoomed(by: 0.6, width: 390, style: .square) == .small)
        #expect(LibraryZoom.extraLarge.zoomed(by: 4, width: 390, style: .square) == .extraLarge)
        #expect(LibraryZoom.overview.zoomed(by: 0.4, width: 390, style: .square) == .overview)
        #expect(LibraryZoom.large.zoomed(by: .nan, width: 390, style: .square) == .large)
        #expect(LibraryZoom.medium.zoomed(by: 2, width: 390, style: .details) == .extraLarge)
        #expect(LibraryZoom.medium.zoomed(by: 0.5, width: 390, style: .details) == .medium)
        #expect(LibraryZoom.extraLarge.zoomed(by: 0.5, width: 320, style: .square) == .large)
    }
    #endif
}
