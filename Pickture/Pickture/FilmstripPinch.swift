import CoreGraphics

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

    func scale(from initialScale: CGFloat) -> CGFloat {
        let minimum: CGFloat = initialScale > 1 ? 1 : 0.75
        return min(4, max(minimum, initialScale * magnification))
    }

    func panOffset(
        from initialPan: CGSize,
        scale initialScale: CGFloat,
        containerSize: CGSize,
        imageSize: CGSize
    ) -> CGSize {
        let scale = scale(from: initialScale)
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
