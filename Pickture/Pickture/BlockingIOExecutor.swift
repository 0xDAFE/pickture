import Dispatch
import Foundation

/// Executes synchronous blocking POSIX, Foundation, ImageIO, NSFileCoordinator, and statfs I/O
/// on dedicated concurrent DispatchQueues outside Swift Concurrency's cooperative thread pool.
///
/// Under high-latency or stalled SMB network mounts, kernel VFS syscalls can block threads in
/// uninterruptible sleep for seconds. Isolating blocking syscalls onto dedicated GCD queues
/// prevents starvation of Swift's CPU-core-bounded cooperative thread pool.
public nonisolated enum BlockingIOExecutor {
    private nonisolated final class CancellationFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var cancelled = false

        var isCancelled: Bool {
            lock.withLock { cancelled }
        }

        func cancel() {
            lock.withLock { cancelled = true }
        }
    }

    private static let userInteractiveQueue = DispatchQueue(
        label: "com.pickture.blocking-io.user-interactive",
        qos: .userInteractive,
        attributes: .concurrent
    )
    private static let userInitiatedQueue = DispatchQueue(
        label: "com.pickture.blocking-io.user-initiated",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private static let defaultQueue = DispatchQueue(
        label: "com.pickture.blocking-io.default",
        qos: .default,
        attributes: .concurrent
    )
    private static let utilityQueue = DispatchQueue(
        label: "com.pickture.blocking-io.utility",
        qos: .utility,
        attributes: .concurrent
    )
    private static let backgroundQueue = DispatchQueue(
        label: "com.pickture.blocking-io.background",
        qos: .background,
        attributes: .concurrent
    )

    private static func queue(for qos: DispatchQoS.QoSClass) -> DispatchQueue {
        switch qos {
        case .userInteractive: return userInteractiveQueue
        case .userInitiated: return userInitiatedQueue
        case .utility: return utilityQueue
        case .background: return backgroundQueue
        default: return defaultQueue
        }
    }

    /// Runs throwing synchronous blocking work off Swift's cooperative thread pool.
    /// Checks cancellation before dispatch and again on the worker queue prior to executing `work`.
    @concurrent
    public static func run<T: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let cancelFlag = CancellationFlag()
        let targetQueue = queue(for: qos)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                targetQueue.async {
                    if cancelFlag.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    do {
                        let result = try work()
                        continuation.resume(returning: result)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }

    /// Runs non-throwing synchronous blocking work off Swift's cooperative thread pool.
    @concurrent
    public static func run<T: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        let targetQueue = queue(for: qos)
        return await withCheckedContinuation { continuation in
            targetQueue.async {
                let result = work()
                continuation.resume(returning: result)
            }
        }
    }

    /// Runs cancellable synchronous blocking work off Swift's cooperative thread pool,
    /// passing a thread-safe cancellation check closure to `work` and skipping execution
    /// if the parent Task was cancelled before the GCD worker started.
    @concurrent
    public static func runCancellable<T: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ work: @escaping @Sendable (_ isCancelled: @Sendable () -> Bool) -> T?
    ) async -> T? {
        guard !Task.isCancelled else { return nil }
        let cancelFlag = CancellationFlag()
        let targetQueue = queue(for: qos)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                targetQueue.async {
                    if cancelFlag.isCancelled {
                        continuation.resume(returning: nil)
                        return
                    }
                    let result = work { cancelFlag.isCancelled }
                    continuation.resume(returning: cancelFlag.isCancelled ? nil : result)
                }
            }
        } onCancel: {
            cancelFlag.cancel()
        }
    }
}
