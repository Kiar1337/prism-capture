import Foundation

/// A typed, source-scoped user notice emitted by a Prism subsystem.
///
/// Replaces a single overwritable `errorMessage` string so an error from one subsystem
/// (e.g. a custom LUT load failure or recording warning) is not silently erased when
/// another subsystem (e.g. capture session start) clears its own state.
public struct CaptureNotice: Identifiable, Sendable, Equatable {
    public enum Source: String, Sendable, Equatable {
        case capture
        case recording
        case replay
        case audio
        case effects
        case system
    }

    public enum Severity: Int, Sendable, Equatable, Comparable {
        case info = 0
        case warning = 1
        case error = 2

        public static func < (lhs: Severity, rhs: Severity) -> Bool {
            lhs.rawValue < rhs.rawValue
        }
    }

    public let id: UUID
    public let source: Source
    public let severity: Severity
    public let message: String
    public let isDismissible: Bool
    public let revealURL: URL?

    public init(
        id: UUID = UUID(),
        source: Source,
        severity: Severity = .error,
        message: String,
        isDismissible: Bool = true,
        revealURL: URL? = nil
    ) {
        self.id = id
        self.source = source
        self.severity = severity
        self.message = message
        self.isDismissible = isDismissible
        self.revealURL = revealURL
    }
}
