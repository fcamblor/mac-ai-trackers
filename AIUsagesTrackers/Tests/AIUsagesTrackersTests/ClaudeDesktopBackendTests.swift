import Foundation
import Testing
@testable import AIUsagesTrackersLib

/// A `v10` value produced offline with the Electron safeStorage scheme
/// (PBKDF2-HMAC-SHA1("peanuts", "saltysalt", 1003, 16) → AES-128-CBC, IV = 16
/// spaces, PKCS7). Decrypts to a single-entry token cache with the inference
/// scope.
private enum Vector {
    static let password = Data("peanuts".utf8)
    static let base64 = "djEwDBMe+x25reEOCG7BywQPjGIahaHwCps/4sXuHq1EC4E/EIXmYKbDKpp+U+CtpWvMGoZegkeDH3wcrkfcoJfTgync5VrydWlJVMyXrkyiWbCCy0EEqqYecbxJN8619IdZ"
    static let decryptedJSON = #"{"acct:u|s:org-uuid:https://api.anthropic.com:user:inference":{"token":"sk-ant-oat01-X"}}"#
}

private struct StubKeyReader: SafeStorageKeyReading {
    let key: Data
    var error: SafeStorageError?
    func readKey(service: String) async throws -> Data {
        if let error { throw error }
        return key
    }
}

/// Counts Keychain reads so tests can prove the key is not re-read per poll.
/// `releaseAfterFirstCall == false` holds the read open, simulating a user who
/// has not answered the authorisation dialog yet.
private actor CountingKeyReader: SafeStorageKeyReading {
    private(set) var callCount = 0
    private var keys: [Data]
    private var gate: CheckedContinuation<Void, Never>?
    private let holdReads: Bool

    init(keys: [Data], holdReads: Bool = false) {
        self.keys = keys
        self.holdReads = holdReads
    }

    func readKey(service: String) async throws -> Data {
        callCount += 1
        let key = keys.count > 1 ? keys.removeFirst() : keys[0]
        if holdReads {
            await withCheckedContinuation { gate = $0 }
        }
        return key
    }

    var isWaitingOnDialog: Bool { gate != nil }

    func answerDialog() {
        gate?.resume()
        gate = nil
    }
}

private struct CapturingProcessRunner: ProcessRunning {
    let result: ProcessExecutionResult
    let captured: CapturedTimeout

    func run(executablePath: String, arguments: [String], timeoutSeconds: Int) async throws -> ProcessExecutionResult {
        await captured.record(timeoutSeconds)
        return result
    }
}

private actor CapturedTimeout {
    private(set) var value: Int?
    func record(_ seconds: Int) { value = seconds }
}

@Suite("SecuritySafeStorageKeyReader")
struct SecuritySafeStorageKeyReaderTests {
    /// Below this, a person cannot type their login password before
    /// `security` is killed and the dialog is orphaned (issue #69).
    private static let minimumHumanAnswerSeconds = 30

    @Test("default timeout leaves time to answer the Keychain dialog")
    func defaultTimeoutIsInteractive() async throws {
        let captured = CapturedTimeout()
        let runner = CapturingProcessRunner(
            result: ProcessExecutionResult(stdout: Data("secret\n".utf8), terminationStatus: 0, timedOut: false),
            captured: captured
        )
        let key = try await SecuritySafeStorageKeyReader(processRunner: runner).readKey(service: "Claude Safe Storage")
        #expect(key == Data("secret".utf8))
        let timeout = try #require(await captured.value)
        #expect(timeout >= Self.minimumHumanAnswerSeconds)
    }

    @Test("the configured timeout is the one handed to security")
    func configuredTimeoutIsUsed() async throws {
        let captured = CapturedTimeout()
        let runner = CapturingProcessRunner(
            result: ProcessExecutionResult(stdout: Data("secret\n".utf8), terminationStatus: 0, timedOut: false),
            captured: captured
        )
        let customTimeout = 7
        _ = try await SecuritySafeStorageKeyReader(processRunner: runner, timeoutSeconds: customTimeout)
            .readKey(service: "Claude Safe Storage")
        #expect(await captured.value == customTimeout)
    }

    @Test("a timed-out read surfaces keychainTimeout")
    func timedOutReadThrows() async {
        let runner = CapturingProcessRunner(
            result: ProcessExecutionResult(stdout: Data(), terminationStatus: 15, timedOut: true),
            captured: CapturedTimeout()
        )
        let reader = SecuritySafeStorageKeyReader(processRunner: runner)
        await #expect(throws: SafeStorageError.keychainTimeout(
            service: "Claude Safe Storage",
            timeoutSeconds: SecuritySafeStorageKeyReader.defaultTimeoutSeconds
        )) {
            _ = try await reader.readKey(service: "Claude Safe Storage")
        }
    }
}

@Suite("AppleSafeStorageDecryptor")
struct AppleSafeStorageDecryptorTests {
    @Test("decrypts a known v10 vector")
    func decryptsKnownVector() throws {
        let plaintext = try AppleSafeStorageDecryptor().decrypt(base64Value: Vector.base64, keyPassword: Vector.password)
        #expect(String(data: plaintext, encoding: .utf8) == Vector.decryptedJSON)
    }

    @Test("rejects a non-v10 prefix")
    func rejectsWrongPrefix() {
        // "v11…" base64-encoded
        let wrong = Data(base64Encoded: Data("v11abcdef".utf8).base64EncodedString())!
        let value = wrong.base64EncodedString()
        #expect(throws: SafeStorageError.self) {
            _ = try AppleSafeStorageDecryptor().decrypt(base64Value: value, keyPassword: Vector.password)
        }
    }

    @Test("rejects non-base64 input")
    func rejectsNonBase64() {
        #expect(throws: SafeStorageError.self) {
            _ = try AppleSafeStorageDecryptor().decrypt(base64Value: "!!!not base64!!!", keyPassword: Vector.password)
        }
    }
}

@Suite("ClaudeDesktopProfileStore")
struct ClaudeDesktopProfileStoreTests {
    private func makeTempDir() throws -> String {
        let dir = NSTemporaryDirectory() + "cds-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("discovers a custom profile and reads its token cache")
    func discoversCustomProfile() throws {
        let home = try makeTempDir()
        let profileDir = try makeTempDir()
        let config = #"{"oauth:tokenCacheV2":"\#(Vector.base64)","other":1}"#
        try config.write(toFile: profileDir + "/config.json", atomically: true, encoding: .utf8)

        let store = ClaudeDesktopProfileStore(
            homeDirectoryPath: home,
            customProfilePaths: { [profileDir] }
        )
        let profiles = store.discoverProfiles()
        #expect(profiles.count == 1)
        #expect(profiles.first?.name == (profileDir as NSString).lastPathComponent)
        #expect(profiles.first?.encryptedTokenCache == Vector.base64)
    }

    @Test("skips non-existent directories and deduplicates repeated paths")
    func skipsMissingAndDeduplicates() throws {
        let home = try makeTempDir()
        let profileDir = try makeTempDir()
        try "{}".write(toFile: profileDir + "/config.json", atomically: true, encoding: .utf8)
        let missing = try makeTempDir() + "/does-not-exist"

        let store = ClaudeDesktopProfileStore(
            homeDirectoryPath: home,
            customProfilePaths: { [profileDir, profileDir, missing] }
        )
        let profiles = store.discoverProfiles()
        #expect(profiles.count == 1)
        // config.json present but no token cache key → nil, not a crash
        #expect(profiles.first?.encryptedTokenCache == nil)
    }
}

@Suite("ClaudeDesktopCredentialLocator")
struct ClaudeDesktopCredentialLocatorTests {
    private func makeProfileDir(config: String) throws -> String {
        let dir = NSTemporaryDirectory() + "cds-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try config.write(toFile: dir + "/config.json", atomically: true, encoding: .utf8)
        return dir
    }

    @Test("locate decrypts and returns the inference credential")
    func locateReturnsCredential() async throws {
        let home = NSTemporaryDirectory() + "cds-home-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let profileDir = try makeProfileDir(config: #"{"oauth:tokenCacheV2":"\#(Vector.base64)"}"#)
        let store = ClaudeDesktopProfileStore(homeDirectoryPath: home, customProfilePaths: { [profileDir] })
        let locator = ClaudeDesktopCredentialLocator(
            profileStore: store,
            keyReader: StubKeyReader(key: Vector.password)
        )
        let credentials = try await locator.locate()
        #expect(credentials.count == 1)
        #expect(credentials.first?.accessToken == "sk-ant-oat01-X")
        #expect(credentials.first?.accountLabel == (profileDir as NSString).lastPathComponent)
    }

    @Test("locate throws noProfiles when nothing is discovered")
    func locateNoProfiles() async throws {
        let home = NSTemporaryDirectory() + "cds-empty-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let store = ClaudeDesktopProfileStore(homeDirectoryPath: home, customProfilePaths: { [] })
        let locator = ClaudeDesktopCredentialLocator(
            profileStore: store,
            keyReader: StubKeyReader(key: Vector.password)
        )
        await #expect(throws: ClaudeDesktopAuthError.noProfiles) {
            _ = try await locator.locate()
        }
    }

    private func makeLocator(keyReader: SafeStorageKeyReading) throws -> ClaudeDesktopCredentialLocator {
        let home = NSTemporaryDirectory() + "cds-home-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        let profileDir = try makeProfileDir(config: #"{"oauth:tokenCacheV2":"\#(Vector.base64)"}"#)
        let store = ClaudeDesktopProfileStore(homeDirectoryPath: home, customProfilePaths: { [profileDir] })
        return ClaudeDesktopCredentialLocator(profileStore: store, keyReader: keyReader)
    }

    @Test("successive polls read the Keychain key only once")
    func keyIsReadOncePerLaunch() async throws {
        let reader = CountingKeyReader(keys: [Vector.password])
        let locator = try makeLocator(keyReader: reader)
        _ = try await locator.locate()
        _ = try await locator.locate()
        #expect(await reader.callCount == 1)
    }

    @Test("a stale cached key is dropped when every profile fails to decrypt")
    func staleKeyIsReRead() async throws {
        let reader = CountingKeyReader(keys: [Data("rotated-away".utf8), Vector.password])
        let locator = try makeLocator(keyReader: reader)
        await #expect(throws: ClaudeDesktopAuthError.noUsableCredential) {
            _ = try await locator.locate()
        }
        let credentials = try await locator.locate()
        #expect(credentials.count == 1)
        #expect(await reader.callCount == 2)
    }

    @Test("concurrent locate calls share one pending Keychain read")
    func concurrentLocatesShareOneRead() async throws {
        let reader = CountingKeyReader(keys: [Vector.password], holdReads: true)
        let locator = try makeLocator(keyReader: reader)
        async let first = locator.locate()
        async let second = locator.locate()
        try await eventually { await reader.isWaitingOnDialog }
        await reader.answerDialog()
        let results = try await [first, second]
        #expect(results.allSatisfy { $0.count == 1 })
        #expect(await reader.callCount == 1)
    }

    @Test("parseCredentials keeps only inference entries and disambiguates multiple orgs")
    func parseCredentialsMultiOrg() throws {
        let json = """
        {
          "acct:u|s:11111111-1111-1111-1111-111111111111:https://api.anthropic.com:user:inference user:profile": {"token":"tok-a","expiresAt":1900000000000,"subscriptionType":"pro"},
          "acct:u|s:22222222-2222-2222-2222-222222222222:https://api.anthropic.com:user:inference": {"token":"tok-b"},
          "acct:u|s:33333333-3333-3333-3333-333333333333:https://api.anthropic.com:user:profile": {"token":"tok-profile-only"}
        }
        """
        let creds = try ClaudeDesktopCredentialLocator.parseCredentials(plaintext: Data(json.utf8), profileName: "Perso", profileDirectoryPath: "/tmp/Perso")
        #expect(creds.count == 2)
        #expect(creds.allSatisfy { $0.accountLabel.hasPrefix("Perso · ") })
        #expect(Set(creds.map(\.accessToken)) == ["tok-a", "tok-b"])
    }

    @Test("parseCredentials uses the bare profile name for a single org")
    func parseCredentialsSingleOrg() throws {
        let json = #"{"acct:u|s:11111111-1111-1111-1111-111111111111:https://api.anthropic.com:user:inference":{"token":"tok"}}"#
        let creds = try ClaudeDesktopCredentialLocator.parseCredentials(plaintext: Data(json.utf8), profileName: "Dentalsoft", profileDirectoryPath: "/tmp/Dentalsoft")
        #expect(creds.count == 1)
        #expect(creds.first?.accountLabel == "Dentalsoft")
    }

    @Test("orgUuid extracts the organisation id preceding :https")
    func orgUuidExtraction() {
        let key = "acct:u|s:abcdef01-2345-6789-abcd-ef0123456789:https://api.anthropic.com:user:inference"
        #expect(ClaudeDesktopCredentialLocator.orgUuid(fromCacheKey: key) == "abcdef01-2345-6789-abcd-ef0123456789")
    }

    @Test("accountUuid extracts the id between acct: and the first pipe")
    func accountUuidExtraction() {
        let key = "acct:839b59f1-5fcc-4731-8933-2086e5b040e5|session:org:https://api.anthropic.com:user:inference"
        #expect(ClaudeDesktopCredentialLocator.accountUuid(fromCacheKey: key) == "839b59f1-5fcc-4731-8933-2086e5b040e5")
        #expect(ClaudeDesktopCredentialLocator.accountUuid(fromCacheKey: "no-prefix") == nil)
    }

    @Test("parseExpiresAt accepts ms epoch in several shapes")
    func parseExpiresAtShapes() {
        #expect(ClaudeDesktopCredentialLocator.parseExpiresAt(1_700_000_000_000 as Double) != nil)
        #expect(ClaudeDesktopCredentialLocator.parseExpiresAt(1_700_000_000_000 as Int) != nil)
        #expect(ClaudeDesktopCredentialLocator.parseExpiresAt("1700000000000") != nil)
        #expect(ClaudeDesktopCredentialLocator.parseExpiresAt(nil) == nil)
        #expect(ClaudeDesktopCredentialLocator.parseExpiresAt("not-a-number") == nil)
    }
}

@Suite("PSClaudeDesktopProcessInspector — parsing")
struct PSClaudeDesktopProcessInspectorTests {
    private let ps = """
    /Users/me/Applications/Claude.app/Contents/MacOS/Claude
    /Users/me/Applications/Claude.app/Contents/MacOS/Claude --user-data-dir=/Users/me/Claude/Profiles/Perso
    /Users/me/Applications/Claude.app/Contents/MacOS/Claude Helper (GPU).app/Contents/MacOS/Claude Helper (GPU)
    /Users/me/Applications/Claude.app/Contents/MacOS/claude --version
    /usr/bin/something else
    """

    @Test("default profile active when a main process has no --user-data-dir")
    func defaultActive() {
        let active = PSClaudeDesktopProcessInspector.parseActivePaths(
            psOutput: ps, defaultProfilePath: "/Users/me/Library/Application Support/Claude")
        #expect(active.contains("/Users/me/Library/Application Support/Claude"))
    }

    @Test("custom profile active via --user-data-dir")
    func customActive() {
        let active = PSClaudeDesktopProcessInspector.parseActivePaths(
            psOutput: ps, defaultProfilePath: "/Users/me/Library/Application Support/Claude")
        #expect(active.contains("/Users/me/Claude/Profiles/Perso"))
    }

    @Test("helper processes and the claude CLI are excluded")
    func excludesHelpersAndCli() {
        let active = PSClaudeDesktopProcessInspector.parseActivePaths(
            psOutput: ps, defaultProfilePath: "/Users/me/Library/Application Support/Claude")
        // Only the default + Perso; no entry derived from the Helper or lower-case `claude` CLI.
        #expect(active == ["/Users/me/Library/Application Support/Claude", "/Users/me/Claude/Profiles/Perso"])
    }

    @Test("userDataDir supports both = and space forms")
    func userDataDirForms() {
        #expect(PSClaudeDesktopProcessInspector.userDataDir(fromArgs: "x --user-data-dir=/a/b c") == "/a/b")
        #expect(PSClaudeDesktopProcessInspector.userDataDir(fromArgs: "x --user-data-dir /a/b c") == "/a/b")
        #expect(PSClaudeDesktopProcessInspector.userDataDir(fromArgs: "x --other") == nil)
    }
}

@Suite("HTTPClaudeProfileResolver — parsing")
struct HTTPClaudeProfileResolverTests {
    @Test("parses account.email from a profile payload")
    func parsesEmail() {
        let json = #"{"account":{"uuid":"u","email":"frederic.camblor@4sh.fr","full_name":"F"},"organization":{"uuid":"o","name":"4SH"}}"#
        #expect(HTTPClaudeProfileResolver.parseEmail(Data(json.utf8)) == AccountEmail(rawValue: "frederic.camblor@4sh.fr"))
    }

    @Test("falls back to email_address when email is absent")
    func parsesEmailAddressFallback() {
        let json = #"{"account":{"uuid":"u","email_address":"x@y.com"}}"#
        #expect(HTTPClaudeProfileResolver.parseEmail(Data(json.utf8)) == AccountEmail(rawValue: "x@y.com"))
    }

    @Test("returns nil when no email field is present")
    func missingEmail() {
        let json = #"{"account":{"uuid":"u"}}"#
        #expect(HTTPClaudeProfileResolver.parseEmail(Data(json.utf8)) == nil)
    }
}

@Suite("ClaudeUsageResponseParser — breakdown")
struct ClaudeUsageResponseParserBreakdownTests {
    @Test("breakdown rows become per-product weekly-share metrics")
    func breakdownMetrics() throws {
        let json = """
        {
          "five_hour": {"utilization": 10.0, "resets_at": "2026-10-17T16:20:00+00:00"},
          "seven_day": {"utilization": 60.0, "resets_at": "2026-10-21T04:00:00+00:00"},
          "seven_day_breakdown": {"rows": [
            {"key":"cowork","display_name":"Cowork","percent":97},
            {"key":"chat","display_name":"Chats","percent":3}
          ]}
        }
        """
        let metrics = try ClaudeUsageResponseParser().parseMetrics(Data(json.utf8))
        let names = metrics.compactMap { metric -> String? in
            if case let .timeWindow(name, _, _, _) = metric { return name }
            return nil
        }
        #expect(names.contains("Weekly share · Cowork"))
        #expect(names.contains("Weekly share · Chats"))
    }

    @Test("breakdown is omitted when the weekly window is absent")
    func breakdownRequiresWeekly() throws {
        let json = """
        {
          "five_hour": {"utilization": 10.0, "resets_at": "2026-10-17T16:20:00+00:00"},
          "seven_day_breakdown": {"rows": [{"key":"cowork","display_name":"Cowork","percent":97}]}
        }
        """
        let metrics = try ClaudeUsageResponseParser().parseMetrics(Data(json.utf8))
        let hasBreakdown = metrics.contains { metric in
            if case let .timeWindow(name, _, _, _) = metric { return name.hasPrefix("Weekly share") }
            return false
        }
        #expect(!hasBreakdown)
    }
}
