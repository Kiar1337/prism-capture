import Testing

extension Tag {
    /// Marks tests that pace frames at real-time wall-clock cadence and check throughput/drop bounds.
    @Tag static var realtime: Self
}

/// Polls `condition` until it returns `true` or `timeout` elapses, avoiding fixed sleep durations.
func waitUntil(
    timeout: Duration = .seconds(5),
    pollInterval: Duration = .milliseconds(10),
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: pollInterval)
    }
    return await condition()
}

@Suite("Prism Capture Core Tests", .timeLimit(.minutes(1)))
struct PrismTests {}

/// Serializes VideoToolbox + Metal encoder tests natively so each test gets its own 1-minute
/// time limit without contending for hardware encoders or queueing behind a shared lock.
@Suite("Prism Video Encoder Tests", .serialized, .timeLimit(.minutes(1)))
struct PrismVideoEncoderTests {}
