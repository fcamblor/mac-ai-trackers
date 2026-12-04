import CommonCrypto
import Foundation
import Testing
@testable import AIUsagesTrackersLib

private let keyPassword = Data("peanuts".utf8)
private let validTokenCache = #"{"acct:u|s:org-uuid:https://api.anthropic.com:user:inference":{"token":"sk-ant-oat01-X"}}"#

/// Electron `v10` encryption, mirror of `AppleSafeStorageDecryptor`, so tests can
/// build token caches whose plaintext is not valid JSON.
private func encryptV10(_ plaintext: String, password: Data = keyPassword) throws -> String {
    let key = try AppleSafeStorageDecryptor.deriveKey(password: password)
    let input = Data(plaintext.utf8)
    let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
    let capacity = input.count + kCCBlockSizeAES128
    var output = Data(count: capacity)
    var moved = 0
    let status = output.withUnsafeMutableBytes { outPtr in
        input.withUnsafeBytes { inPtr in
            iv.withUnsafeBytes { ivPtr in
                key.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                        keyPtr.baseAddress, key.count, ivPtr.baseAddress,
                        inPtr.baseAddress, input.count, outPtr.baseAddress, capacity, &moved
                    )
                }
            }
        }
    }
    try #require(status == kCCSuccess)
    return (Data("v10".utf8) + output.prefix(moved)).base64EncodedString()
}

/// Scripted Keychain reader: each call pops the next outcome (the last one repeats).
private actor ScriptedKeyReader: SafeStorageKeyReading {
    private(set) var callCount = 0
    private var outcomes: [Result<Data, SafeStorageError>]

    init(_ outcomes: [Result<Data, SafeStorageError>]) {
        self.outcomes = outcomes
    }

    func readKey(service: String) async throws -> Data {
        callCount += 1
        let next = outcomes.count > 1 ? outcomes.removeFirst() : outcomes[0]
        return try next.get()
    }
}

private final class StatusRecorder: Sendable {
    private let lock = NSLock()
    // swiftlint:disable:next w1_nonisolated_unsafe — guarded by `lock`
    nonisolated(unsafe) private var recorded: [SafeStorageKeyStatus] = []

    var statuses: [SafeStorageKeyStatus] { lock.withLock { recorded } }
    func record(_ status: SafeStorageKeyStatus) { lock.withLock { recorded.append(status) } }
}

@Suite("ClaudeDesktopCredentialLocator — key status")
struct ClaudeDesktopKeyStatusTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let timeout = SafeStorageError.keychainTimeout(service: "Claude Safe Storage", timeoutSeconds: 60)
    private static let denied = SafeStorageError.keychainAccessDenied(service: "Claude Safe Storage", exitCode: 51)

    private func makeLocator(
        reader: ScriptedKeyReader,
        tokenCache: String? = nil,
        recorder: StatusRecorder = StatusRecorder()
    ) throws -> ClaudeDesktopCredentialLocator {
        let home = NSTemporaryDirectory() + "cds-status-home-" + UUID().uuidString
        let profileDir = NSTemporaryDirectory() + "cds-status-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: profileDir, withIntermediateDirectories: true)
        let encrypted = try tokenCache ?? encryptV10(validTokenCache)
        try #"{"oauth:tokenCacheV2":"\#(encrypted)"}"#.write(toFile: profileDir + "/config.json", atomically: true, encoding: .utf8)
        return ClaudeDesktopCredentialLocator(
            profileStore: ClaudeDesktopProfileStore(homeDirectoryPath: home, customProfilePaths: { [profileDir] }),
            keyReader: reader,
            clock: { Self.now },
            onStatusChange: { recorder.record($0) }
        )
    }

    @Test("an unanswered or denied dialog pauses reads until the user retries", arguments: [timeout, denied])
    func dialogFailurePauses(error: SafeStorageError) async throws {
        let reader = ScriptedKeyReader([.failure(error), .success(keyPassword)])
        let recorder = StatusRecorder()
        let locator = try makeLocator(reader: reader, recorder: recorder)

        await #expect(throws: ClaudeDesktopAuthError.safeStorage(error)) { _ = try await locator.locate() }
        await #expect(throws: ClaudeDesktopAuthError.keyReadPaused(error)) { _ = try await locator.locate() }
        #expect(await reader.callCount == 1)
        #expect(recorder.statuses == [.waitingForApproval(since: Self.now), .paused(error, at: Self.now)])

        await locator.resetKeyState()
        let credentials = try await locator.locate()
        #expect(credentials.count == 1)
        #expect(await reader.callCount == 2)
        #expect(recorder.statuses.last == .ready(since: Self.now))
    }

    @Test("a non-interactive read failure is retried on the next poll")
    func otherFailureRetries() async throws {
        let empty = SafeStorageError.keychainEmpty(service: "Claude Safe Storage")
        let reader = ScriptedKeyReader([.failure(empty), .success(keyPassword)])
        let recorder = StatusRecorder()
        let locator = try makeLocator(reader: reader, recorder: recorder)

        await #expect(throws: ClaudeDesktopAuthError.safeStorage(empty)) { _ = try await locator.locate() }
        #expect(recorder.statuses.last == .failed(empty, at: Self.now))
        _ = try await locator.locate()
        #expect(await reader.callCount == 2)
    }

    @Test("a parse failure after a good decryption keeps the cached key")
    func parseFailureKeepsKey() async throws {
        let reader = ScriptedKeyReader([.success(keyPassword)])
        let locator = try makeLocator(reader: reader, tokenCache: try encryptV10("not json"))

        for _ in 0..<2 {
            await #expect(throws: ClaudeDesktopAuthError.noUsableCredential) { _ = try await locator.locate() }
        }
        #expect(await reader.callCount == 1)
    }

    @Test("a key that decrypts no profile is reported as rejected")
    func staleKeyIsReported() async throws {
        let reader = ScriptedKeyReader([.success(Data("rotated-away".utf8)), .success(keyPassword)])
        let recorder = StatusRecorder()
        let locator = try makeLocator(reader: reader, recorder: recorder)

        await #expect(throws: ClaudeDesktopAuthError.noUsableCredential) { _ = try await locator.locate() }
        #expect(recorder.statuses.last == .rejected(at: Self.now))
    }

    @Test("resetKeyState forgets the cached key and reports notRead")
    func resetForgetsKey() async throws {
        let reader = ScriptedKeyReader([.success(keyPassword)])
        let recorder = StatusRecorder()
        let locator = try makeLocator(reader: reader, recorder: recorder)

        _ = try await locator.locate()
        await locator.resetKeyState()
        #expect(recorder.statuses.last == .notRead)
        _ = try await locator.locate()
        #expect(await reader.callCount == 2)
    }

    @Test("ClaudeDesktopKeyStatusModel publisher delivers status on the main actor")
    @MainActor
    func modelReceivesStatus() async throws {
        let model = ClaudeDesktopKeyStatusModel()
        model.publisher(.ready(since: Self.now))
        try await eventually { await MainActor.run { model.status == .ready(since: Self.now) } }
    }
}

private actor ResetCountingLocator: CredentialLocator, SafeStorageKeyResetting {
    typealias Credentials = [ClaudeDesktopCredential]
    private(set) var resetCount = 0
    // Returning early keeps the connector from inspecting real processes.
    func locate() async throws -> [ClaudeDesktopCredential] { throw ClaudeDesktopAuthError.noProfiles }
    func resetKeyState() { resetCount += 1 }
}

@Suite("ClaudeDesktopConnector — key reset on disable")
struct ClaudeDesktopConnectorKeyResetTests {
    @Test("turning the source off resets the locator's key once")
    func disableResetsOnce() async throws {
        let locator = ResetCountingLocator()
        let flag = OSAllocatedFlag(true)
        let connector = ClaudeDesktopConnector(
            credentialLocator: locator,
            isEnabled: { flag.value }
        )
        _ = try await connector.fetchUsages()
        flag.value = false
        _ = try await connector.fetchUsages()
        _ = try await connector.fetchUsages()
        #expect(await locator.resetCount == 1)
    }
}

/// Lock-guarded Bool for the synchronous `isEnabled` closure.
private final class OSAllocatedFlag: Sendable {
    private let lock = NSLock()
    // swiftlint:disable:next w1_nonisolated_unsafe — guarded by `lock`
    nonisolated(unsafe) private var stored: Bool
    init(_ value: Bool) { stored = value }
    var value: Bool {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}
