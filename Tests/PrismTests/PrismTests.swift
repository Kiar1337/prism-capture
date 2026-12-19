import Testing

/// Serializes real-time VideoToolbox + Metal encoder tests so concurrent test suites
/// do not contend for hardware encoders or starve 60 fps wall-clock gap checks.
actor VideoEncoderTestLock {
    static let shared = VideoEncoderTestLock()

    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withExclusiveAccess<T: Sendable>(_ body: @Sendable () async throws -> T) async throws -> T {
        if locked {
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        } else {
            locked = true
        }
        defer { release() }
        return try await body()
    }

    private func release() {
        if let next = waiters.first {
            waiters.removeFirst()
            next.resume()
        } else {
            locked = false
        }
    }
}

@Suite("Prism Capture Core Tests", .timeLimit(.minutes(1)))
struct PrismTests {}
