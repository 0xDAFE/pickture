import SwiftUI

/// Both platforms follow selection. Only touch scrolling changes the selected item.
struct FilmstripScrubber: View {
    let session: CullingSession
    let position: FilmstripDockPosition

    @State private var centerID: MediaItem.ID?
    #if os(iOS)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @GestureState private var dragTranslation: CGSize = .zero
    @Binding var isScrubbing: Bool
    @State private var scrubHaptic = FilmstripScrubHaptic()
    @State private var hapticTrigger = FilmstripHapticTrigger()
    private var hapticPreferences = FilmstripHapticPreferences()
    #else
    private let isScrubbing = false
    #endif

    private var horizontal: Bool { position == .bottom }

    #if os(iOS)
    // The first and last targets can both sit at center. Start at the same
    // fraction of the scroll range as the opened photo, including in RTL.
    private var startingAnchor: UnitPoint {
        let sequence = session.cullingSequence
        guard let id = session.selectedItem?.id, let index = sequence.index(for: id),
              sequence.items.count > 1 else { return .topLeading }
        let fraction = CGFloat(index) / CGFloat(sequence.items.count - 1)
        return horizontal ? UnitPoint(x: fraction, y: 0.5) : UnitPoint(x: 0.5, y: fraction)
    }
    #endif

    var body: some View {
        GeometryReader { geometry in
            let length = horizontal ? geometry.size.width : geometry.size.height
            #if os(iOS)
            let slot = FilmstripThumbnailLayout(position: position).slot
            let interval = horizontal ? slot.width : slot.height
            // Pad the stack itself. Changing the scroll view's safe area during
            // rotation makes it compensate again for the new navigation bar.
            let inset = max(0, (length - interval) / 2)
            #endif
            ScrollView(horizontal ? .horizontal : .vertical) {
                #if os(iOS)
                FilmstripThumbnails(session: session, position: position, spacing: 0)
                    .padding(horizontal ? .horizontal : .vertical, inset)
                #else
                FilmstripThumbnails(session: session, position: position, spacing: 8)
                    .padding(.horizontal, horizontal ? 12 : 8)
                    .padding(.vertical, horizontal ? 8 : 12)
                #endif
            }
            .scrollPosition(id: $centerID, anchor: .center)
            #if os(iOS)
            .defaultScrollAnchor(startingAnchor)
            .scrollTargetBehavior(AlignThumbnails(
                interval: interval,
                translation: horizontal ? dragTranslation.width * (layoutDirection == .rightToLeft ? -1 : 1)
                    : dragTranslation.height
            ))
            .simultaneousGesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($dragTranslation) { value, state, _ in state = value.translation })
            .scrollIndicators(.hidden)
            .modifier(ScrubActivity(isScrubbing: $isScrubbing, centerID: centerID))
            .onChange(of: isScrubbing) { _, scrubbing in
                if !scrubbing { resetScrubHapticIfNeeded() }
            }
            .onDisappear {
                isScrubbing = false
                resetScrubHapticIfNeeded()
            }
            .onChange(of: centerID) { _, id in
                guard isScrubbing, let id, id != session.selectedItemID,
                      let index = session.cullingSequence.index(for: id) else { return }
                session.selectItemDirectly(id: id)
                if hapticPreferences.scrubbingEnabled,
                   let event = scrubHaptic.record(
                       index: index,
                       count: session.cullingSequence.items.count,
                       at: ProcessInfo.processInfo.systemUptime
                   )
                {
                    hapticTrigger.emit(event)
                }
            }
            .sensoryFeedback(trigger: hapticTrigger) { old, new in
                new.count != old.count ? new.event.sensoryFeedback : nil
            }
            #endif
            .accessibilityIdentifier("Thumbnails")
            .onChange(of: length, initial: true) {
                if !isScrubbing { centerID = session.selectedItem?.id }
            }
            .onChange(of: session.selectedItem?.id) { _, id in
                guard !isScrubbing, let id, id != centerID else { return }
                #if os(macOS)
                // Keep keyboard selection visible even when the window is inactive.
                centerID = id
                #else
                withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
                    centerID = id
                }
                #endif
            }
        }
    }
    #if os(iOS)
    private func resetScrubHapticIfNeeded() {
        if scrubHaptic.needsReset {
            scrubHaptic.reset()
        }
    }
    #endif
}

#if os(iOS)
/// Tracks haptic ticks during touch scrubbing of the filmstrip:
/// - Emits `.step` (`.selection`) for discrete item changes, throttled to avoid buzzing on fast flings.
/// - Emits `.boundary` (subtle rigid impact) when arriving at the first or last item of strips with 3+ items.
/// Boundary events use a separate path from `lastStepTime` so reversing off an end is not swallowed.
nonisolated struct FilmstripScrubHaptic: Equatable, Sendable {
    enum Event: Equatable, Sendable {
        case step
        case boundary

        var sensoryFeedback: SensoryFeedback {
            switch self {
            case .step:
                .selection
            case .boundary:
                .impact(flexibility: .rigid, intensity: 0.5)
            }
        }
    }

    let minimumStepInterval: TimeInterval
    private var lastIndex: Int?
    private var lastStepTime: TimeInterval?

    var needsReset: Bool {
        lastIndex != nil || lastStepTime != nil
    }

    init(minimumStepInterval: TimeInterval = 0.04) {
        self.minimumStepInterval = minimumStepInterval
    }

    static func event(for index: Int, count: Int) -> Event? {
        guard count > 1, (0..<count).contains(index) else { return nil }
        return count > 2 && (index == 0 || index == count - 1) ? .boundary : .step
    }

    mutating func record(index: Int, count: Int, at timestamp: TimeInterval) -> Event? {
        guard let event = Self.event(for: index, count: count), index != lastIndex else {
            return nil
        }
        lastIndex = index
        if event == .boundary {
            return .boundary
        }
        if let lastStepTime, timestamp - lastStepTime < minimumStepInterval {
            return nil
        }
        lastStepTime = timestamp
        return .step
    }

    mutating func reset() {
        lastIndex = nil
        lastStepTime = nil
    }
}

struct FilmstripHapticTrigger: Equatable {
    var count = 0
    var event: FilmstripScrubHaptic.Event = .step

    mutating func emit(_ event: FilmstripScrubHaptic.Event) {
        self.event = event
        count &+= 1
    }
}

/// The scroll targets keep a constant pitch, even as the selected image expands.
/// Move the buttons on either side together so only the two adjacent gaps grow.
struct FilmstripThumbnailLayout {
    let position: FilmstripDockPosition

    private let gap: CGFloat = 3
    private let selectionGap: CGFloat = 13
    private let expansion: CGFloat = 10

    var slot: CGSize {
        position == .bottom ? CGSize(width: 46, height: 44) : CGSize(width: 72, height: 60)
    }

    var neighborOffset: CGFloat { selectionGap - gap + expansion / 2 }

    func imageSize(selected: Bool) -> CGSize {
        let extra = selected ? expansion : 0
        return position == .bottom
            ? CGSize(width: slot.width - gap + extra, height: selected ? slot.height : 36)
            : CGSize(width: selected ? slot.width : 60, height: slot.height - gap + extra)
    }
}

private struct AlignThumbnails: ScrollTargetBehavior {
    let interval: CGFloat
    let translation: CGFloat

    func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
        // A programmatic selection targets the cell itself, already anchored at its center.
        guard target.anchor == nil else { return }
        // The first cell is already centered by the stack padding. Every other
        // center is a whole number of thumbnail intervals from that origin.
        let axis: WritableKeyPath<CGPoint, CGFloat> = context.axes.contains(.horizontal) ? \.x : \.y
        let proposed = target.rect.origin[keyPath: axis]
        let initial = context.originalTarget.rect.origin[keyPath: axis]
        // A held drag can lose its first stretch before scrolling starts.
        // Use the full finger travel at rest and preserve native momentum on a flick.
        let position = context.velocity == .zero && translation != 0 ? initial - translation : proposed
        target.rect.origin[keyPath: axis] = (position / interval).rounded() * interval
    }
}

private struct ScrubActivity: ViewModifier {
    @GestureState private var dragging = false
    @Binding var isScrubbing: Bool
    let centerID: MediaItem.ID?

    func body(content: Content) -> some View {
        if #available(iOS 18, *) {
            content.onScrollPhaseChange { _, phase in
                isScrubbing = phase == .interacting || phase == .decelerating
            }
        } else {
            content.simultaneousGesture(
                DragGesture(minimumDistance: 5)
                    .updating($dragging) { _, active, _ in active = true }
            )
            .onChange(of: dragging) {
                if dragging { isScrubbing = true }
            }
            // iOS 17 has no scroll phases. Keep following deceleration until
            // the center stops changing, cancelling the wait on every new tile.
            .task(id: dragging ? nil : (centerID ?? "")) {
                guard !dragging, isScrubbing else { return }
                do {
                    try await Task.sleep(for: .milliseconds(200))
                    isScrubbing = false
                } catch {
                    // The strip moved again or disappeared.
                }
            }
        }
    }
}
#endif
