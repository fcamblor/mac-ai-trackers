import Foundation
import Observation

/// Where the `Claude Safe Storage` Keychain read stands. Surfaced in the Coding
/// Assistants settings so a user who missed (or denied) the macOS dialog can see
/// why Claude Desktop usage is missing, instead of only finding it in the logs.
public enum SafeStorageKeyStatus: Sendable, Equatable {
    /// No read attempted since launch (or since the user asked to retry).
    case notRead
    /// `security` is running; macOS is most likely showing its authorisation dialog.
    case waitingForApproval(since: Date)
    /// Key read and kept in memory until the app quits.
    case ready(since: Date)
    /// Dialog unanswered or denied. Automatic reads stop until the user retries,
    /// otherwise every poll would raise a fresh dialog.
    case paused(SafeStorageError, at: Date)
    /// Other read failure; retried on the next poll since no dialog was involved.
    case failed(SafeStorageError, at: Date)
    /// The cached key decrypted none of the profiles (Claude Desktop reinstalled
    /// or rotated it); it is read again on the next poll.
    case rejected(at: Date)

    /// Timeout and denial both come from the interactive dialog; retrying them
    /// automatically is what produced the prompt loop of issue #69.
    static func afterReadFailure(_ error: SafeStorageError, at date: Date) -> SafeStorageKeyStatus {
        switch error {
        case .keychainTimeout, .keychainAccessDenied:
            .paused(error, at: date)
        default:
            .failed(error, at: date)
        }
    }
}

/// Main-actor mirror of the locator's key status for SwiftUI. The locator runs
/// on its own actor and pushes updates through `publisher`.
@Observable
@MainActor
public final class ClaudeDesktopKeyStatusModel {
    public private(set) var status: SafeStorageKeyStatus = .notRead

    public init() {}

    public func update(_ status: SafeStorageKeyStatus) {
        self.status = status
    }

    /// Callback suitable for `ClaudeDesktopCredentialLocator(onStatusChange:)`.
    public nonisolated var publisher: @Sendable (SafeStorageKeyStatus) -> Void {
        { [weak self] status in
            Task { @MainActor in self?.update(status) }
        }
    }
}

/// Lets the connector clear the cached key and any pause when the user turns
/// the source off, without knowing the concrete locator type.
public protocol SafeStorageKeyResetting: Sendable {
    func resetKeyState() async
}
