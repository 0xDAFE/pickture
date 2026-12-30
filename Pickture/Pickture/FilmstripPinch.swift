import CoreGraphics

// Gesture and ZoomLock scales are relative to fit. Only pixel limits and
// readouts change when the same framing gets a higher-resolution bitmap.
nonisolated struct FilmstripZoom: Equatable {
    static let defaultMaximumPercent = 400
    static let maximumPercentRange = 100...1000

    let imageSize: CGSize
    let containerSize: CGSize
    let nativeScale: CGFloat
    let isPlaceholder: Bool
    let maximum: CGFloat

    init(
        imageSize: CGSize, containerSize: CGSize, displayScale: CGFloat,
        isPlaceholder: Bool = false, maximumPercent: Int = Self.defaultMaximumPercent
    ) {
        self.isPlaceholder = isPlaceholder
        self.imageSize = imageSize
        self.containerSize = containerSize
        let fitted = CullingLayoutCalculator.fittedImageSize(imageSize: imageSize, in: containerSize)
        let pixels = fitted.width * displayScale
        nativeScale = pixels > 0 && imageSize.width > 0 ? imageSize.width / pixels : 1
        let limit = Self.maximumPercentRange.contains(maximumPercent) ? maximumPercent : Self.defaultMaximumPercent
        maximum = max(1, nativeScale * CGFloat(limit) / 100)
    }

    var doubleTap: CGFloat { max(1, nativeScale) }

    func panOffset(for anchor: CGPoint, at scale: CGFloat) -> CGSize {
        CullingLayoutCalculator.calculatePanOffset(
            forNormalizedAnchor: anchor, containerSize: containerSize, imageSize: imageSize, scale: scale
        )
    }

    func anchor(for pan: CGSize, at scale: CGFloat) -> CGPoint {
        CullingLayoutCalculator.calculateNormalizedAnchor(
            forPanOffset: pan, containerSize: containerSize, imageSize: imageSize, scale: scale
        )
    }

    func clampedPan(_ pan: CGSize, at scale: CGFloat) -> CGSize {
        CullingLayoutCalculator.clampPanOffset(pan, containerSize: containerSize, imageSize: imageSize, scale: scale)
    }

    /// Resist dragging past an image edge without changing the saved Zoom Lock anchor.
    func interactivePan(_ pan: CGSize, at scale: CGFloat, reduceMotion: Bool) -> CGSize {
        let edge = clampedPan(pan, at: scale)
        guard !reduceMotion, scale > 1 else { return edge }
        func resisted(_ excess: CGFloat, length: CGFloat) -> CGFloat {
            let limit = min(48, length * 0.12)
            guard limit > 0 else { return 0 }
            return excess * limit / (2 * limit + abs(excess))
        }
        return CGSize(
            width: edge.width + resisted(pan.width - edge.width, length: containerSize.width),
            height: edge.height + resisted(pan.height - edge.height, length: containerSize.height)
        )
    }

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
