import Foundation

/// One OAuth bearer resolved from a Claude Desktop profile's token cache, tagged
/// with a stable account identity derived from the profile (and org when a
/// profile holds more than one). `expiresAt` lets the connector short-circuit a
/// request against a token it already knows is dead, mirroring the CLI
/// connector's local expiry pre-check.
public struct ClaudeDesktopCredential: Sendable, Equatable {
    public let accountLabel: String
    /// Anthropic account UUID parsed from the token-cache key. Stable across
    /// runs and shared with the `claude` CLI's `oauthAccount.accountUuid`, so it
    /// is the robust key for detecting that a Claude Desktop profile and a CLI
    /// login are the same account.
    public let accountUuid: String?
    /// The profile directory this credential came from. Used to decide whether
    /// the account is currently "active" — i.e. whether a Claude Desktop app
    /// instance is running against that `--user-data-dir`.
    public let profileDirectoryPath: String
    public let accessToken: String
    public let expiresAt: Date?
    public let subscriptionType: String?

    public init(accountLabel: String, accountUuid: String?, profileDirectoryPath: String, accessToken: String, expiresAt: Date?, subscriptionType: String?) {
        self.accountLabel = accountLabel
        self.accountUuid = accountUuid
        self.profileDirectoryPath = profileDirectoryPath
        self.accessToken = accessToken
        self.expiresAt = expiresAt
        self.subscriptionType = subscriptionType
    }
}

public enum ClaudeDesktopAuthError: Error, CustomStringConvertible, Equatable {
    case noProfiles
    case noUsableCredential
    case safeStorage(SafeStorageError)
    /// A previous dialog was unanswered or denied; no read until the user retries.
    case keyReadPaused(SafeStorageError)

    public var description: String {
        switch self {
        case let .keyReadPaused(cause):
            "Safe Storage read paused until the user retries (last failure: \(cause))"
        case .noProfiles:
            "No Claude Desktop profile directory found"
        case .noUsableCredential:
            "No Claude Desktop profile carries a usable OAuth token"
        case let .safeStorage(error):
            "Safe Storage failure: \(error)"
        }
    }
}

/// Reads OAuth bearers from every discovered Claude Desktop profile.
///
/// Read-only by contract: never writes a profile file, never mutates the
/// Keychain, never runs the OAuth refresh flow. The one secret-bearing call
/// (`SafeStorageKeyReading.readKey`) is gated upstream behind the user's
/// explicit Claude Desktop opt-in, satisfying the bootstrap/no-prompt rule
/// (`.claude/rules/swift-quality.md` §9).
public actor ClaudeDesktopCredentialLocator: CredentialLocator, SafeStorageKeyResetting {
    public typealias Credentials = [ClaudeDesktopCredential]

    public static let safeStorageService = "Claude Safe Storage"
    /// Only entries whose cache key carries this scope can read the usage
    /// endpoint; the profile also stores a narrower `user:profile`-only entry we
    /// must skip.
    private static let requiredScope = "user:inference"

    private let profileStore: ClaudeDesktopProfileStore
    private let keyReader: SafeStorageKeyReading
    private let decryptor: AppleSafeStorageDecryptor
    private let logger: FileLogger
    private let clock: @Sendable () -> Date
    private let onStatusChange: @Sendable (SafeStorageKeyStatus) -> Void

    public init(
        profileStore: ClaudeDesktopProfileStore = ClaudeDesktopProfileStore(),
        keyReader: SafeStorageKeyReading = SecuritySafeStorageKeyReader(),
        decryptor: AppleSafeStorageDecryptor = AppleSafeStorageDecryptor(),
        logger: FileLogger = Loggers.claudeDesktop,
        clock: @escaping @Sendable () -> Date = { Date() },
        onStatusChange: @escaping @Sendable (SafeStorageKeyStatus) -> Void = { _ in }
    ) {
        self.profileStore = profileStore
        self.keyReader = keyReader
        self.decryptor = decryptor
        self.logger = logger
        self.clock = clock
        self.onStatusChange = onStatusChange
    }

    /// Kept for the app's lifetime: each Keychain read of this item may raise an
    /// authorisation dialog, so reading it once per poll would re-prompt users
    /// who answered "Allow" rather than "Always Allow".
    private var cachedKeyPassword: Data?
    /// Shared by concurrent `locate()` calls (poll + manual refresh) so actor
    /// reentrancy during the slow interactive read cannot stack two dialogs.
    private var inFlightKeyRead: Task<Data, Error>?
    /// Set after an unanswered or denied dialog; blocks automatic re-reads until
    /// `resetKeyState()` (settings retry button or source toggle).
    private var pausedBy: SafeStorageError?

    private func publish(_ status: SafeStorageKeyStatus) {
        onStatusChange(status)
    }

    private func safeStorageKey() async throws -> Data {
        if let cachedKeyPassword { return cachedKeyPassword }
        if let inFlightKeyRead { return try await inFlightKeyRead.value }
        if let pausedBy { throw ClaudeDesktopAuthError.keyReadPaused(pausedBy) }
        let reader = keyReader
        let read = Task { try await reader.readKey(service: Self.safeStorageService) }
        inFlightKeyRead = read
        defer { inFlightKeyRead = nil }
        publish(.waitingForApproval(since: clock()))
        do {
            let key = try await read.value
            cachedKeyPassword = key
            publish(.ready(since: clock()))
            return key
        } catch let error as SafeStorageError {
            let status = SafeStorageKeyStatus.afterReadFailure(error, at: clock())
            if case .paused = status {
                pausedBy = error
                logger.log(.warning, "Safe Storage read paused until the user retries: \(error)")
            }
            publish(status)
            throw error
        }
    }

    /// Forgets the cached key and lifts a pause, so the next `locate()` reads the
    /// Keychain again. Only called from user actions, never from the poll itself.
    public func resetKeyState() {
        cachedKeyPassword = nil
        pausedBy = nil
        publish(.notRead)
    }

    public func locate() async throws -> [ClaudeDesktopCredential] {
        let profiles = profileStore.discoverProfiles()
        guard !profiles.isEmpty else {
            throw ClaudeDesktopAuthError.noProfiles
        }

        let keyPassword: Data
        do {
            keyPassword = try await safeStorageKey()
        } catch let error as SafeStorageError {
            throw ClaudeDesktopAuthError.safeStorage(error)
        }

        var credentials: [ClaudeDesktopCredential] = []
        var decryptionFailureCount = 0
        for profile in profiles {
            guard let encrypted = profile.encryptedTokenCache else {
                logger.log(.info, "Profile '\(profile.name)' has no token cache — skipping")
                continue
            }
            // One broken profile must not sink the others.
            let plaintext: Data
            do {
                plaintext = try decryptor.decrypt(base64Value: encrypted, keyPassword: keyPassword)
            } catch {
                decryptionFailureCount += 1
                logger.log(.error, "Failed to decrypt token cache for profile '\(profile.name)': \(error)")
                continue
            }
            do {
                credentials.append(contentsOf: try Self.parseCredentials(
                    plaintext: plaintext,
                    profileName: profile.name,
                    profileDirectoryPath: profile.directoryPath
                ))
            } catch {
                // A wrong key still passes the PKCS7 check about 1 time in 256 and
                // yields binary garbage; readable text means the key is good and
                // the format changed, which must not drop the key or every poll
                // would re-read the Keychain.
                if String(data: plaintext, encoding: .utf8) == nil {
                    decryptionFailureCount += 1
                }
                logger.log(.error, "Failed to parse token cache for profile '\(profile.name)': \(error)")
            }
        }

        // Every token cache failing to decrypt points at the key itself (Claude
        // Desktop reinstalled or rotated it), not at one corrupted profile; only
        // then is a fresh, possibly prompting, Keychain read worth it.
        if credentials.isEmpty && decryptionFailureCount > 0 {
            cachedKeyPassword = nil
            publish(.rejected(at: clock()))
            logger.log(.warning, "All \(decryptionFailureCount) token cache(s) failed to decrypt — dropping cached Safe Storage key; next poll re-reads it")
        }

        guard !credentials.isEmpty else {
            throw ClaudeDesktopAuthError.noUsableCredential
        }
        return credentials
    }

    /// Parses the decrypted `oauth:tokenCacheV2` JSON. Keys look like
    /// `acct:<accountUuid>|<sessionUuid>:<orgUuid>:https://api.anthropic.com:<space-separated scopes>`.
    /// We keep only entries carrying the inference scope. When a single profile
    /// holds several orgs we disambiguate the account label with a short org id
    /// so the merge keeps them as distinct accounts.
    static func parseCredentials(plaintext: Data, profileName: String, profileDirectoryPath: String) throws -> [ClaudeDesktopCredential] {
        guard let json = try JSONSerialization.jsonObject(with: plaintext) as? [String: Any] else {
            return []
        }

        let inferenceKeys = json.keys.filter { $0.contains(requiredScope) }
        let distinctOrgs = Set(inferenceKeys.compactMap(orgUuid(fromCacheKey:)))
        let needsOrgSuffix = distinctOrgs.count > 1

        var result: [ClaudeDesktopCredential] = []
        var usedLabels = Set<String>()
        for key in inferenceKeys.sorted() {
            guard let entry = json[key] as? [String: Any],
                  let token = entry["token"] as? String, !token.isEmpty else {
                continue
            }
            let org = orgUuid(fromCacheKey: key)
            var label = profileName
            if needsOrgSuffix, let org {
                label = "\(profileName) · \(org.prefix(8))"
            }
            // Guard against two inference entries for the same org (e.g. differing
            // optional scopes) collapsing onto one label and losing the first.
            guard usedLabels.insert(label).inserted else { continue }
            result.append(ClaudeDesktopCredential(
                accountLabel: label,
                accountUuid: accountUuid(fromCacheKey: key),
                profileDirectoryPath: profileDirectoryPath,
                accessToken: token,
                expiresAt: parseExpiresAt(entry["expiresAt"]),
                subscriptionType: entry["subscriptionType"] as? String
            ))
        }
        return result
    }

    /// Extracts the 36-char organisation UUID that precedes `:https` in a cache
    /// key. Returns nil when the key does not match the expected shape.
    static func orgUuid(fromCacheKey key: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: "([0-9a-fA-F-]{36}):https"
        ) else {
            return nil
        }
        let range = NSRange(key.startIndex..<key.endIndex, in: key)
        guard let match = regex.firstMatch(in: key, range: range),
              let orgRange = Range(match.range(at: 1), in: key) else {
            return nil
        }
        return String(key[orgRange])
    }

    /// Extracts the account UUID between the `acct:` prefix and the first `|` in
    /// a cache key. Returns nil when the key does not match the expected shape.
    static func accountUuid(fromCacheKey key: String) -> String? {
        guard key.hasPrefix("acct:"), let pipe = key.firstIndex(of: "|") else {
            return nil
        }
        let start = key.index(key.startIndex, offsetBy: "acct:".count)
        let uuid = String(key[start..<pipe])
        return uuid.isEmpty ? nil : uuid
    }

    /// Accepts `Double`, `Int`, or numeric `String` millisecond epoch — the same
    /// Node.js `Date.now()` convention the CLI uses.
    static func parseExpiresAt(_ raw: Any?) -> Date? {
        let millis: Double
        switch raw {
        case let value as Double: millis = value
        case let value as Int: millis = Double(value)
        case let value as String:
            guard let parsed = Double(value) else { return nil }
            millis = parsed
        default: return nil
        }
        guard millis.isFinite, millis > 0 else { return nil }
        return Date(timeIntervalSince1970: millis / 1000)
    }
}
