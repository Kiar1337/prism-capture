import Foundation

/// How long before a refresh a frame must be handed over to be shown at it, from the times probe frames were shown.
///
/// A probe frame sent `lead` before a refresh either makes it (macOS needs at most that) or is shown one
/// refresh later (macOS needs more). Trying times close to the limit finds it to within about 1 ms.
struct DisplayLeadTime: Sendable {
    /// The longest time needed within these seconds counts, so a single good moment doesn't.
    static let window = 8.0
    private static let samplesNeeded = 8
    /// Probes leave up to about 0.5 ms late.
    private static let spare = 0.0008

    private var samples: [(sentAt: Double, delay: Double, isGuess: Bool)] = []
    /// A repeated video frame counts as a sample too, but only until this many probes in a row were quick.
    private static let quickProbesToForgetGuess = 4
    private(set) var hasGuess = false
    private var quickInARow = 0
    private var tries = 0
    private(set) var needed: Double?
    /// More than this was needed at some point within the window.
    private(set) var tooShort = 0.0
    /// Shortest time that was enough since the start; shows quickly when macOS has recovered.
    private(set) var best = Double.infinity
    /// Probes in a row for which the shortest time wasn't enough.
    private var failedInARow = 0
    var isAlwaysLate: Bool { failedInARow >= 3 }
    /// The latest probe was handed over in time but shown a refresh late.
    private(set) var wasLate = false
    /// The latest probe was shown after about the shortest time ever seen.
    private(set) var wasQuick = false
    /// Known to within about 1 ms.
    var isPrecise: Bool { needed.map { $0 - tooShort < 0.0015 } ?? false }

    func isKnown(at now: Double) -> Bool {
        guard needed != nil, samples.count >= Self.samplesNeeded, let last = samples.last else { return false }
        return now - last.sentAt < 3
    }

    mutating func forgetSamples() {
        samples.removeAll(keepingCapacity: true)
        failedInARow = 0
        needed = nil
        tooShort = 0
    }

    /// While `isWatching`, most tries only look for late refreshes.
    mutating func nextLeadToTry(refresh: Double, isWatching: Bool) -> Double {
        tries += 1
        guard let needed, samples.count >= Self.samplesNeeded else {
            return refresh * (0.5 + Double(tries % 8) / 8)
        }
        if isWatching, tries % 4 != 0 { return min(best, needed) + 0.002 }
        switch tries % 3 {
        case 0: return min(best, needed) + Self.spare
        case 1: return needed + Self.spare
        default: return needed - tooShort > 0.001 ? (needed + tooShort) / 2 : needed - 0.001
        }
    }

    mutating func add(sentAt: Double, delay: Double, refresh: Double, isGuess: Bool = false) {
        wasLate = delay > best + refresh + 0.0015 && delay < best + refresh * 1.5
        wasQuick = best.isFinite && delay < best + 0.0015
        samples.append((sentAt, delay, isGuess))
        quickInARow = wasQuick ? quickInARow + 1 : 0
        if quickInARow >= Self.quickProbesToForgetGuess, hasGuess { samples.removeAll { $0.isGuess } }
        if wasQuick {
            failedInARow = 0
        } else if delay > best + refresh * 0.9, delay < best + refresh + 0.0015 {
            failedInARow = min(failedInARow + 1, 3)
        }
        samples.removeAll { $0.sentAt < sentAt - Self.window }
        hasGuess = samples.contains { $0.isGuess }
        tooShort = (samples.lazy.map(\.delay).max() ?? 0) - refresh
        let limit = tooShort
        needed = samples.lazy.map(\.delay).filter { $0 > limit + 0.0001 }.min()
        if let needed, samples.count >= Self.samplesNeeded * 2 { best = min(best, needed) }
    }
}
