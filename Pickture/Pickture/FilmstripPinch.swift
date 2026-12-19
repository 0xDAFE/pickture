import CoreGraphics

// Gesture and ZoomLock scales are relative to fit. Only pixel limits and
// readouts change when the same framing gets a higher-resolution bitmap.
nonisolated struct FilmstripZoom {
    let nativeScale: CGFloat

    init(imageSize: CGSize, containerSize: CGSize, displayScale: CGFloat) {
        let fitted = CullingLayoutCalculator.fittedImageSize(imageSize: imageSize, in: containerSize)
        let pixels = fitted.width * displayScale
        nativeScale = pixels > 0 && imageSize.width > 0 ? imageSize.width / pixels : 1
    }

    var maximum: CGFloat { max(1, nativeScale * 1.5) }
    // If Fit already exceeds 100%, use any remaining zoom range.
    var doubleTap: CGFloat { nativeScale > 1 ? nativeScale : maximum }

    func percent(at scale: CGFloat) -> Int {
        Int((100 * scale / nativeScale).rounded())
    }
}

nonisolated struct FilmstripPinch: Equatable {
    let start: CGPoint
    var location: CGPoint
    var magnification: CGFloat

    // On iOS 17 only the drag translation is available. Exclude any pan
    // already applied before the second finger joined.
    mutating func followDrag(_ translation: CGSize, from initialTranslation: CGSize) {
        location = CGPoint(
            x: start.x + translation.width - initialTranslation.width,
            y: start.y + translation.height - initialTranslation.height
        )
    }

    func scale(from initialScale: CGFloat, maximum: CGFloat, elastic: Bool = false) -> CGFloat {
        let minimum: CGFloat = initialScale > 1 ? 1 : 0.75
        let requested = max(minimum, initialScale * magnification)
        guard requested > maximum else { return requested }
        guard elastic else { return maximum }
        // Progressively resist overshoot, bounded at 20% beyond the limit.
        let excess = requested - maximum
        return maximum + maximum * 0.2 * excess / (maximum * 0.5 + excess)
    }

    func panOffset(
        from initialPan: CGSize,
        scale initialScale: CGFloat,
        to scale: CGFloat,
        containerSize: CGSize,
        imageSize: CGSize
    ) -> CGSize {
        let ratio = scale / initialScale
        let center = CGPoint(x: containerSize.width / 2, y: containerSize.height / 2)
        // Scale the vector from the initial midpoint to the image center,
        // then place it relative to the fingers' current midpoint.
        let pan = CGSize(
            width: location.x - center.x + (center.x + initialPan.width - start.x) * ratio,
            height: location.y - center.y + (center.y + initialPan.height - start.y) * ratio
        )
        return CullingLayoutCalculator.clampPanOffset(
            pan, containerSize: containerSize, imageSize: imageSize, scale: scale
        )
    }
}
