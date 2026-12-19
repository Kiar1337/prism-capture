import Foundation

/// Transfers a non-`Sendable` Apple framework value (such as `CVPixelBuffer`, `CMSampleBuffer`,
/// `AVAssetWriter`, or `MTLTexture`) across isolation boundaries when ownership or immutability
/// is guaranteed by the caller.
struct UncheckedSendableBox<Value>: @unchecked Sendable {
    let value: Value

    init(_ value: Value) {
        self.value = value
    }
}

/// Holds a read-only weak reference to a non-`Sendable` class inside a `Sendable` container.
///
/// The underlying reference is initialized once and never reassigned; ARC weak reads are atomic
/// via the Swift runtime side table.
struct WeakBox<Object: AnyObject>: @unchecked Sendable {
    private weak var storage: Object?

    var value: Object? { storage }

    init(_ value: Object? = nil) {
        self.storage = value
    }
}

/// Protects mutable state with an `NSLock`, allowing owning classes to conform to compiler-checked
/// `Sendable` instead of `@unchecked Sendable`.
final class MutexBox<State>: @unchecked Sendable {
    private let lock = NSLock()
    private var state: State

    init(_ initialState: State) {
        self.state = initialState
    }

    @discardableResult
    func withLock<R>(_ body: (inout State) throws -> R) rethrows -> R {
        lock.lock()
        defer { lock.unlock() }
        return try body(&state)
    }
}

/// Guards mutable state owned exclusively by a single serial `DispatchQueue`.
///
/// Every access asserts `dispatchPrecondition(condition: .onQueue(queue))`, turning hand-audited
/// queue confinement into a single audited primitive so owning types can be compiler-checked `Sendable`.
final class QueueIsolated<State>: @unchecked Sendable {
    let queue: DispatchQueue
    private var state: State

    init(queue: DispatchQueue, initialState: State) {
        self.queue = queue
        self.state = initialState
    }

    /// Accesses the protected state when already running on `queue`.
    @discardableResult
    func withValue<R>(_ body: (inout State) throws -> R) rethrows -> R {
        dispatchPrecondition(condition: .onQueue(queue))
        return try body(&state)
    }

    /// Runs `body` asynchronously on `queue` with exclusive access to `state`.
    func async(_ body: @escaping @Sendable (inout State) -> Void) {
        queue.async {
            body(&self.state)
        }
    }

    /// Runs `body` asynchronously on `queue` after `deadline` with exclusive access to `state`.
    func asyncAfter(deadline: DispatchTime, _ body: @escaping @Sendable (inout State) -> Void) {
        queue.asyncAfter(deadline: deadline) {
            body(&self.state)
        }
    }

    /// Runs `body` synchronously on `queue` (must not be called from `queue` itself).
    func sync<R: Sendable>(_ body: (inout State) throws -> R) rethrows -> R {
        try queue.sync {
            try body(&self.state)
        }
    }
}
