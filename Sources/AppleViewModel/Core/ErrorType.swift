import Foundation

/// Error thrown by the ViewModel system for expected failure modes such as
/// "cache miss", "used after dispose", or "invalid argument".
///
/// Corresponds to the Dart package's `ViewModelError`.
public struct ViewModelError: LocalizedError, CustomStringConvertible, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var description: String {
        "ViewModel error: \(message)"
    }

    /// Without this, `localizedDescription` would not contain the message.
    public var errorDescription: String? { description }
}

/// Error category passed to `ViewModelConfig.onError`.
///
/// Matches the Dart `ErrorType` enum one-to-one.
public enum ErrorType: Sendable {
    /// Thrown from listener callbacks (`notifyListeners`, `listen`, `listenState`, ...).
    case listener
    /// Thrown from lifecycle callbacks (`onCreate`, `onBind`, `onUnbind`).
    case lifecycle
    /// Thrown from cleanup (`dispose`, `onDispose`, `addDispose` blocks).
    case dispose
    /// Thrown from PauseProvider subscription or pause/resume callbacks.
    case pauseResume
}
