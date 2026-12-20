import Dispatch
import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

extension EnvironmentValues {
    @Entry var decodedImageCache: DecodedImageCache = .shared
}

/// Observes platform memory-pressure signals (`UIApplication.didReceiveMemoryWarningNotification`
/// on iOS/iPadOS and `DispatchSource.makeMemoryPressureSource` across Apple platforms) and
/// invokes `onPressure` without retaining its owner.
///
/// - Note: Concurrency Safety Invariant: Marked `@unchecked Sendable` because
///   `memoryWarningObserver` and `memoryPressureSource` are initialized once in `init`
///   and cancelled/removed solely in `deinit`, while `onPressure` is `@Sendable`.
public nonisolated final class MemoryPressureObserver: @unchecked Sendable {
    private nonisolated(unsafe) var memoryWarningObserver: (any NSObjectProtocol)?
    private nonisolated(unsafe) var memoryPressureSource: (any DispatchSourceMemoryPressure)?

    public init(onPressure: @escaping @Sendable () -> Void) {
        #if canImport(UIKit)
        memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { _ in
            onPressure()
        }
        #endif

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .global(qos: .utility)
        )
        source.setEventHandler(handler: onPressure)
        source.resume()
        memoryPressureSource = source
    }

    deinit {
        if let memoryWarningObserver {
            NotificationCenter.default.removeObserver(memoryWarningObserver)
        }
        memoryPressureSource?.cancel()
        memoryPressureSource = nil
    }
}

/// Non-thread-safe O(1) doubly-linked LRU key list designed to be owned and guarded
/// inside an external lock (such as `NSLock` in `RecordCache` or `DirectoryListingCache`).
public nonisolated final class LRUKeyList<Key: Hashable> {
    private final class Node {
        let key: Key
        weak var prev: Node?
        var next: Node?

        init(key: Key) {
            self.key = key
        }
    }

    private var nodes: [Key: Node] = [:]
    private var head: Node?
    private var tail: Node?

    public init() {}

    deinit {
        removeAll()
    }

    public var count: Int {
        nodes.count
    }

    var keys: [Key] {
        Array(nodes.keys)
    }

    public func touch(_ key: Key) {
        if let existing = nodes[key] {
            guard head !== existing else { return }
            unlink(existing)
            insertAtHead(existing)
        } else {
            let node = Node(key: key)
            nodes[key] = node
            insertAtHead(node)
        }
    }

    public func remove(_ key: Key) {
        guard let node = nodes.removeValue(forKey: key) else { return }
        unlink(node)
    }

    @discardableResult
    public func popLRU(preserving preservedKey: Key? = nil) -> Key? {
        var candidate = tail
        while let node = candidate, node.key == preservedKey {
            candidate = node.prev
        }
        guard let victim = candidate else { return nil }
        nodes.removeValue(forKey: victim.key)
        unlink(victim)
        return victim.key
    }

    public func removeAll() {
        var cursor = head
        while let node = cursor {
            let next = node.next
            node.prev = nil
            node.next = nil
            cursor = next
        }
        head = nil
        tail = nil
        nodes.removeAll()
    }

    private func insertAtHead(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func unlink(_ node: Node) {
        let prev = node.prev
        let next = node.next
        if let prev {
            prev.next = next
        } else {
            head = next
        }
        if let next {
            next.prev = prev
        } else {
            tail = prev
        }
        node.prev = nil
        node.next = nil
    }
}

/// Shared lifecycle handler for transient decoded SwiftUI cell/canvas images:
/// - Releases `@State` pixel references when entering `.background`.
/// - Reloads visible active views whose image was purged on `.background` -> `.active`.
/// - On memory warnings, purges only off-screen or non-active views so visible cells do not
///   immediately cancel and re-allocate bitmaps during active jetsam pressure.
struct TransientImageLifecycleModifier: ViewModifier {
    let isVisible: Bool
    let isLoading: Bool
    let hasImage: Bool
    let onClear: () -> Void
    let onReload: () -> Void

    @Environment(\.scenePhase) private var scenePhase

    func body(content: Content) -> some View {
        let modified = content
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .background {
                    onClear()
                } else if newPhase == .active && isVisible && !hasImage && !isLoading {
                    onReload()
                }
            }
        #if canImport(UIKit)
        modified.onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            if !isVisible || scenePhase != .active {
                onClear()
            }
        }
        #else
        modified
        #endif
    }
}
