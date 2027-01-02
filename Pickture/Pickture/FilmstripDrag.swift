import CoreGraphics

nonisolated struct FilmstripMotion: Equatable, Sendable {
    let navigationAnimationsDisabled: Bool
    let reduceMotion: Bool

    // Reduce Motion alone still lets the user move the current item directly.
    var tracksNavigationDrag: Bool { !navigationAnimationsDisabled }
    var animatesNavigation: Bool { !navigationAnimationsDisabled && !reduceMotion }
    var animatesSwipeCulling: Bool { !reduceMotion }
}

/// The swipe direction must be deliberate both when the drag starts and
/// when it ends. A flick can turn the page, but never commit a rating.
nonisolated enum FilmstripDrag: Equatable {
    case horizontal
    case vertical

    enum Action: Equatable {
        case navigate(BorderTapDirection)
        case curate(SwipeDirection)
        case returnToGrid
        case showInfo
    }

    init?(translation: CGSize) {
        let x = abs(translation.width)
        let y = abs(translation.height)
        guard x.isFinite, y.isFinite, max(x, y) >= 10 else { return nil }
        if x > y * 1.2 {
            self = .horizontal
        } else if y > x * 1.2 {
            self = .vertical
        } else {
            return nil
        }
    }

    func action(
        translation: CGSize,
        predicted: CGSize,
        viewport: CGSize,
        swipeCulling: Bool
    ) -> Action? {
        guard self == Self(translation: translation) else { return nil }
        switch self {
        case .horizontal:
            let distance = translation.width
            let threshold = CullingLayoutCalculator.swipeNavigationThreshold(for: viewport.width)
            if swipeCulling {
                guard abs(distance) >= threshold else { return nil }
                return .curate(distance > 0 ? .right : .left)
            }
            guard Self.reached(threshold, distance: distance, prediction: predicted.width) else { return nil }
            return .navigate(distance > 0 ? .previous : .next)

        case .vertical:
            let distance = translation.height
            let threshold = min(120, max(60, viewport.height * 0.15))
            guard Self.reached(threshold, distance: distance, prediction: predicted.height) else { return nil }
            return distance > 0 ? .returnToGrid : .showInfo
        }
    }

    private static func reached(_ threshold: CGFloat, distance: CGFloat, prediction: CGFloat) -> Bool {
        abs(distance) >= threshold || (abs(distance) >= 30 && prediction.sign == distance.sign
            && prediction.isFinite && abs(prediction) >= threshold)
    }
}
