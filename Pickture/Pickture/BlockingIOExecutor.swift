import Dispatch
import Foundation
import os

/// Executes synchronous blocking POSIX, Foundation, ImageIO, NSFileCoordinator, and statfs I/O
/// on dedicated bounded OperationQueues outside Swift Concurrency's cooperative thread pool.
///
/// Under high-latency or stalled SMB network mounts, kernel VFS syscalls can block threads in
/// uninterruptible sleep for seconds. Isolating blocking syscalls onto dedicated bounded queues
/// prevents both starvation of Swift's CPU-core-bounded cooperative thread pool and unbounded
/// GCD thread explosion.
public nonisolated enum BlockingIOExecutor {
    private static func makeQueue(
        name: String,
        qos: QualityOfService,
        maxConcurrent: Int
    ) -> OperationQueue {
        let queue = OperationQueue()
        queue.name = name
        queue.qualityOfService = qos
        queue.maxConcurrentOperationCount = maxConcurrent
        return queue
    }

    private static let userInteractiveQueue = makeQueue(
        name: "com.pickture.blocking-io.user-interactive",
        qos: .userInteractive,
        maxConcurrent: 8
    )
    private static let userInitiatedQueue = makeQueue(
        name: "com.pickture.blocking-io.user-initiated",
        qos: .userInitiated,
        maxConcurrent: 8
    )
    private static let defaultQueue = makeQueue(
        name: "com.pickture.blocking-io.default",
        qos: .default,
        maxConcurrent: 4
    )
    private static let utilityQueue = makeQueue(
        name: "com.pickture.blocking-io.utility",
        qos: .utility,
        maxConcurrent: 4
    )
    private static let backgroundQueue = makeQueue(
        name: "com.pickture.blocking-io.background",
        qos: .background,
        maxConcurrent: 4
    )

    private static func queue(for qos: DispatchQoS.QoSClass) -> OperationQueue {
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
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let targetQueue = queue(for: qos)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                targetQueue.addOperation {
                    if cancelled.withLock({ $0 }) {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    autoreleasepool {
                        do {
                            let result = try work()
                            continuation.resume(returning: result)
                        } catch {
                            continuation.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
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
            targetQueue.addOperation {
                autoreleasepool {
                    let result = work()
                    continuation.resume(returning: result)
                }
            }
        }
    }

    /// Runs cancellable synchronous blocking work off Swift's cooperative thread pool,
    /// passing a thread-safe cancellation check closure to `work` and skipping execution
    /// if the parent Task was cancelled before the worker started.
    @concurrent
    public static func runCancellable<T: Sendable>(
        qos: DispatchQoS.QoSClass = .userInitiated,
        _ work: @escaping @Sendable (_ isCancelled: @Sendable () -> Bool) -> T?
    ) async -> T? {
        guard !Task.isCancelled else { return nil }
        let cancelled = OSAllocatedUnfairLock(initialState: false)
        let targetQueue = queue(for: qos)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                targetQueue.addOperation {
                    if cancelled.withLock({ $0 }) {
                        continuation.resume(returning: nil)
                        return
                    }
                    autoreleasepool {
                        let result = work { cancelled.withLock { $0 } }
                        continuation.resume(returning: cancelled.withLock({ $0 }) ? nil : result)
                    }
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
    }
}
