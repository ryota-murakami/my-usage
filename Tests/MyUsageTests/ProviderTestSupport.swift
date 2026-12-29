import XCTest
@testable import MyUsage

/// A transport whose replies a test scripts per request, so no test of a new provider reaches the network.
///
/// The handler sees every request and returns its reply or throws, which the providers report as offline.
/// Every request is recorded, so a test can check hosts, paths, methods and headers.
final class ScriptedSiteTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [URLRequest] = []
    private var handler: @Sendable (URLRequest) throws -> HTTPReply

    init(_ handler: @escaping @Sendable (URLRequest) throws -> HTTPReply = { _ in HTTPReply(status: 404) }) {
        self.handler = handler
    }

    /// Every request sent so far, oldest first.
    var requests: [URLRequest] { lock.withLock { seen } }

    /// The paths of every request sent so far, such as `/api/organizations`.
    var paths: [String] { requests.map { $0.url?.path ?? "" } }

    /// Replaces the handler for the requests that follow.
    func answer(_ handler: @escaping @Sendable (URLRequest) throws -> HTTPReply) {
        lock.withLock { self.handler = handler }
    }

    func send(_ request: URLRequest, timeout: TimeInterval) async throws -> HTTPReply {
        let handler = lock.withLock { () -> @Sendable (URLRequest) throws -> HTTPReply in
            seen.append(request)
            return self.handler
        }
        return try handler(request)
    }

    func send(_ request: URLRequest, timeout: TimeInterval, maxBytes: Int?) async throws -> HTTPReply {
        let reply = try await send(request, timeout: timeout)
        // As the real transport does: a body past the limit is refused and never handed over.
        if let maxBytes, reply.body.count > maxBytes { throw TransportError.tooLarge }
        return reply
    }
}

/// A transport that runs a hook before it answers, so a test can let something happen while a request is on
/// its way: the owner removing an account, or disconnecting Muse.
///
/// The hook may call the provider's actor. The actor is suspended at the request by then, so the call runs.
final class HookedSiteTransport: HTTPTransport, @unchecked Sendable {
    private let base: HTTPTransport
    private let lock = NSLock()
    private var hook: (@Sendable (URLRequest) async -> Void)?

    init(_ base: HTTPTransport) { self.base = base }

    /// Sets what runs before each of the requests that follow is answered.
    func beforeAnswering(_ hook: (@Sendable (URLRequest) async -> Void)?) {
        lock.withLock { self.hook = hook }
    }

    func send(_ request: URLRequest, timeout: TimeInterval) async throws -> HTTPReply {
        try await send(request, timeout: timeout, maxBytes: nil)
    }

    func send(_ request: URLRequest, timeout: TimeInterval, maxBytes: Int?) async throws -> HTTPReply {
        let hook = lock.withLock { self.hook }
        await hook?(request)
        return try await base.send(request, timeout: timeout, maxBytes: maxBytes)
    }
}

/// Stands in for Chrome's cookie store for a new provider: scripted sessions, or a scripted error.
///
/// It counts every call and records whether macOS could have shown its prompt, because the new providers may
/// look in Chrome only inside a press.
final class ScriptedSiteCookieStore: SiteCookieStore, @unchecked Sendable {
    private let lock = NSLock()
    private var answer: Result<[SiteCookieSession], ChromeStoreError>
    private var calls: [Bool] = []
    private var currentStamp: String?
    private var isolatedEnabled = false
    private var isolatedAnswers: [URL: Result<[SiteCookieSession], ChromeStoreError>] = [:]
    private var isolatedStamps: [URL: String] = [:]
    private var isolatedCalls: [(URL, Bool)] = []
    private var safeStorageChecks = 0
    private var safeStorageError: ChromeStoreError?
    private var partialFailure = false

    init(_ sessions: [SiteCookieSession] = [], supportsIsolatedSignIn: Bool = false) {
        answer = .success(sessions)
        isolatedEnabled = supportsIsolatedSignIn
    }

    var supportsIsolatedSignIn: Bool { lock.withLock { isolatedEnabled } }

    /// The `interactive` flag of every read so far.
    var interactiveFlags: [Bool] { lock.withLock { calls } }

    /// The number of reads of the store so far.
    var readCount: Int { lock.withLock { calls.count } }

    /// Every isolated directory read `(directory, interactive)` so far.
    var isolatedReads: [(URL, Bool)] { lock.withLock { isolatedCalls } }
    /// Number of interactive `ensureSafeStorageAccess()` calls so far.
    var safeStorageCheckCount: Int { lock.withLock { safeStorageChecks } }

    func enableIsolatedSignIn(_ enabled: Bool = true) { lock.withLock { isolatedEnabled = enabled } }
    func failSafeStorageAccess(_ error: ChromeStoreError?) { lock.withLock { safeStorageError = error } }
    func hold(_ sessions: [SiteCookieSession]) { lock.withLock { answer = .success(sessions) } }
    func fail(_ error: ChromeStoreError) { lock.withLock { answer = .failure(error) } }
    func setPartialFailure(_ failed: Bool) { lock.withLock { partialFailure = failed } }
    func holdIsolated(_ sessions: [SiteCookieSession], in directory: URL) {
        lock.withLock { isolatedAnswers[directory.standardizedFileURL] = .success(sessions) }
    }
    func failIsolated(_ error: ChromeStoreError, in directory: URL) {
        lock.withLock { isolatedAnswers[directory.standardizedFileURL] = .failure(error) }
    }
    func setIsolatedStamp(_ stamp: String?, in directory: URL) {
        lock.withLock { isolatedStamps[directory.standardizedFileURL] = stamp }
    }

    /// Sets the token ``stamp()`` returns, so a test can act as Chrome writing its cookie files.
    func setStamp(_ stamp: String?) { lock.withLock { currentStamp = stamp } }

    func sessions(host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) throws -> [SiteCookieSession] {
        let answer = lock.withLock { () -> Result<[SiteCookieSession], ChromeStoreError> in
            calls.append(interactive)
            return self.answer
        }
        return try answer.get()
    }

    func sessionsWithStatus(host: String, required: String?, only: Set<String>?,
                            interactive: Bool, now: Date) throws -> SiteCookieScan {
        let (answer, partial) = lock.withLock { () -> (Result<[SiteCookieSession], ChromeStoreError>, Bool) in
            calls.append(interactive)
            return (self.answer, self.partialFailure)
        }
        return SiteCookieScan(sessions: try answer.get(), hadPartialFailure: partial)
    }

    func sessions(in directory: URL, host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) throws -> [SiteCookieSession] {
        let answer = lock.withLock { () -> Result<[SiteCookieSession], ChromeStoreError> in
            let key = directory.standardizedFileURL
            isolatedCalls.append((key, interactive))
            return isolatedAnswers[key] ?? .success([])
        }
        return try answer.get()
    }

    func stamp() -> String? { lock.withLock { currentStamp } }
    func stamp(in directory: URL) -> String? { lock.withLock { isolatedStamps[directory.standardizedFileURL] } }

    func ensureSafeStorageAccess() async throws {
        try lock.withLock {
            safeStorageChecks += 1
            if let safeStorageError { throw safeStorageError }
        }
    }
}

/// A secret store in memory that counts its calls and can be made to fail, in place of the Keychain.
final class CountingSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]
    private var counted = 0
    private var saves = 0
    private var silentUpdates = 0
    private var saveError: VaultError?
    private var silentUpdateError: VaultError?
    private var loadError: VaultError?
    private var deleteError: VaultError?

    /// The number of loads, saves and deletes so far.
    var callCount: Int { lock.withLock { counted } }
    var saveCount: Int { lock.withLock { saves } }
    var silentUpdateCount: Int { lock.withLock { silentUpdates } }

    /// The names of the items stored now.
    var accounts: [String] { lock.withLock { items.keys.sorted() } }

    /// Every stored item's bytes joined, for checks that nothing else holds a cookie value.
    var allBytes: Data { lock.withLock { items.values.reduce(Data(), +) } }

    func failSaves(with error: VaultError?) { lock.withLock { saveError = error } }
    func failSilentUpdates(with error: VaultError?) { lock.withLock { silentUpdateError = error } }
    func failLoads(with error: VaultError?) { lock.withLock { loadError = error } }
    /// Makes every delete fail and keep the item, as macOS does when the owner denies the change.
    func failDeletes(with error: VaultError?) { lock.withLock { deleteError = error } }
    func drop(_ account: String) { lock.withLock { items[account] = nil } }

    func load(_ account: String) throws -> Data? {
        try lock.withLock {
            counted += 1
            if let loadError { throw loadError }
            return items[account]
        }
    }

    func save(_ data: Data, account: String, label: String) throws {
        try lock.withLock {
            counted += 1
            saves += 1
            if let saveError { throw saveError }
            items[account] = data
        }
    }

    func updateSilently(_ data: Data, account: String, label: String) throws {
        try lock.withLock {
            counted += 1
            silentUpdates += 1
            if let silentUpdateError { throw silentUpdateError }
            if let saveError { throw saveError }
            guard items[account] != nil else { throw VaultError.failed(code: "keychain:missing") }
            items[account] = data
        }
    }

    func delete(_ account: String) throws {
        try lock.withLock {
            counted += 1
            if let deleteError { throw deleteError }
            items[account] = nil
        }
    }
}

/// A clock a test moves by hand.
final class ManualClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    init(_ start: Date = Date(timeIntervalSince1970: 1_796_000_000)) { current = start }

    var now: Date { lock.withLock { current } }
    func advance(_ seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// A provider source whose press and refresh a test completes by hand.
///
/// ``ProviderModel`` calls ``connect(now:)`` and ``refresh(_:now:)``; each call waits until the test calls
/// ``finishRefresh(_:)`` or ``finishConnect(_:)``. It records the order of the calls, so a test can check that a
/// press is never joined to a running refresh.
final class ControlledSource: QuotaSource, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ProviderSnapshot
    private var refreshWaiters: [CheckedContinuation<ProviderOutcome, Never>] = []
    private var connectWaiters: [CheckedContinuation<ProviderOutcome, Never>] = []
    private var snapshotWaiters: [CheckedContinuation<ProviderSnapshot, Never>] = []
    private var holdNextSnapshot = false
    private var interactivePrompts: [@Sendable (URL) async -> Void] = []
    private var interactiveCodes: [String] = []
    private var submittedTokens: [String] = []
    private var cancelledCount = 0
    private var log: [String] = []
    private var keptSignIn: ProviderEvent?
    private var currentStamp: String?
    private var stampReads = 0
    private var isolatedStamps: [URL: String] = [:]
    private let interactiveSignIn: Bool
    private let tokenSignIn: Bool
    private let legacyCookieEncryption: Bool
    private let signInMode: IsolatedSignInMode

    init(_ stored: ProviderSnapshot = ProviderSnapshot(), supportsInteractiveCodeSignIn: Bool = false,
         supportsTokenSignIn: Bool = false,
         needsLegacyCookieEncryptionForIsolatedSignIn: Bool = false,
         isolatedSignInMode: IsolatedSignInMode = .ephemeral) {
        self.stored = stored
        self.interactiveSignIn = supportsInteractiveCodeSignIn
        self.tokenSignIn = supportsTokenSignIn
        self.legacyCookieEncryption = needsLegacyCookieEncryptionForIsolatedSignIn
        self.signInMode = isolatedSignInMode
    }

    nonisolated var supportsInteractiveCodeSignIn: Bool { interactiveSignIn }
    nonisolated var needsLegacyCookieEncryptionForIsolatedSignIn: Bool { legacyCookieEncryption }
    nonisolated var isolatedSignInMode: IsolatedSignInMode { signInMode }
    nonisolated var supportsTokenSignIn: Bool { tokenSignIn }

    /// Every call so far, in order: `refresh:<trigger>`, `connect`, `connectInteractive`, `connectToken`, `remove:<id>`, `snapshot`.
    var calls: [String] { lock.withLock { log } }

    /// Codes yielded to `connectInteractive(now:prompt:pastedCode:)` so far.
    var receivedInteractiveCodes: [String] { lock.withLock { interactiveCodes } }

    /// Tokens handed to `connect(token:now:)` so far.
    var receivedTokens: [String] { lock.withLock { submittedTokens } }

    /// How many `connectInteractive` or `refresh` calls observed task cancellation.
    var cancellations: Int { lock.withLock { cancelledCount } }

    /// Sets the token ``signInStamp()`` returns, so a test can act as Chrome writing its cookie files while the
    /// model waits for a sign-in.
    func setStamp(_ stamp: String?) { lock.withLock { currentStamp = stamp } }
    func setIsolatedStamp(_ stamp: String?, in directory: URL) {
        lock.withLock { isolatedStamps[directory.standardizedFileURL] = stamp }
    }

    /// How many times ``signInStamp()`` was called on the unscoped main Chrome store.
    var signInStampCallCount: Int { lock.withLock { stampReads } }

    func signInStamp() async -> String? {
        lock.withLock {
            stampReads += 1
            return currentStamp
        }
    }
    func isolatedSignInStamp(in directory: URL) async -> String? {
        lock.withLock { isolatedStamps[directory.standardizedFileURL] }
    }
    var pendingRefreshes: Int { lock.withLock { refreshWaiters.count } }
    var pendingConnects: Int { lock.withLock { connectWaiters.count } }
    var pendingSnapshots: Int { lock.withLock { snapshotWaiters.count } }

    func pauseNextSnapshot() { lock.withLock { holdNextSnapshot = true } }

    func finishSnapshot() {
        let entry = lock.withLock { () -> (CheckedContinuation<ProviderSnapshot, Never>, ProviderSnapshot)? in
            guard !snapshotWaiters.isEmpty else { return nil }
            return (snapshotWaiters.removeFirst(), stored)
        }
        entry?.0.resume(returning: entry!.1)
    }

    func snapshot() async -> ProviderSnapshot {
        let immediate: ProviderSnapshot? = lock.withLock {
            log.append("snapshot")
            if holdNextSnapshot {
                holdNextSnapshot = false
                return nil
            }
            return stored
        }
        if let immediate { return immediate }
        return await withCheckedContinuation { continuation in
            lock.withLock { snapshotWaiters.append(continuation) }
        }
    }

    func connect(now: Date) async -> ProviderOutcome {
        await withCheckedContinuation { continuation in
            lock.withLock {
                log.append("connect")
                connectWaiters.append(continuation)
            }
        }
    }

    func connectIsolated(in directory: URL, now: Date) async -> ProviderOutcome {
        await withCheckedContinuation { continuation in
            lock.withLock {
                log.append("connectIsolated:\(directory.lastPathComponent)")
                connectWaiters.append(continuation)
            }
        }
    }

    func connect(token: String, now: Date) async -> ProviderOutcome {
        await withCheckedContinuation { continuation in
            lock.withLock {
                log.append("connectToken")
                submittedTokens.append(token)
                connectWaiters.append(continuation)
            }
        }
    }

    func connectInteractive(
        now: Date,
        prompt: @escaping @Sendable (URL) async -> Void,
        pastedCode: AsyncStream<String>
    ) async -> ProviderOutcome {
        let reader = Task {
            for await code in pastedCode {
                lock.withLock { interactiveCodes.append(code) }
            }
        }
        defer { reader.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    log.append("connectInteractive")
                    interactivePrompts.append(prompt)
                    connectWaiters.append(continuation)
                }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<ProviderOutcome, Never>? in
                cancelledCount += 1
                guard !connectWaiters.isEmpty else { return nil }
                return connectWaiters.removeFirst()
            }
            waiter?.resume(returning: ProviderOutcome(snapshot: lock.withLock { stored }))
        }
    }

    /// Emits an OAuth URL to the oldest waiting `connectInteractive` call.
    func emitInteractiveAuthURL(_ url: URL) async {
        let prompt = lock.withLock { interactivePrompts.first }
        await prompt?(url)
    }

    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                lock.withLock {
                    log.append("refresh:\(trigger.rawValue)")
                    refreshWaiters.append(continuation)
                }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> CheckedContinuation<ProviderOutcome, Never>? in
                cancelledCount += 1
                guard !refreshWaiters.isEmpty else { return nil }
                return refreshWaiters.removeFirst()
            }
            waiter?.resume(returning: ProviderOutcome(snapshot: lock.withLock { stored }))
        }
    }

    /// Makes every removal that follows keep the account, as one whose sign-in the Keychain keeps, and report
    /// this event.
    func keepSignIns(reporting event: ProviderEvent?) { lock.withLock { keptSignIn = event } }

    func remove(_ id: String) async -> RemovalOutcome {
        lock.withLock {
            log.append("remove:\(id)")
            if let keptSignIn { return RemovalOutcome(snapshot: stored, kept: keptSignIn) }
            stored.cards.removeAll { $0.id == id }
            stored.problems[id] = nil
            stored.connected = !stored.cards.isEmpty
            return RemovalOutcome(snapshot: stored)
        }
    }

    /// Completes the oldest waiting refresh with this outcome, optionally updating `stored` (defaults to `true`).
    func finishRefresh(_ outcome: ProviderOutcome, updateStored: Bool = true) {
        let waiter = lock.withLock { () -> CheckedContinuation<ProviderOutcome, Never> in
            if updateStored { stored = outcome.snapshot }
            return refreshWaiters.removeFirst()
        }
        waiter.resume(returning: outcome)
    }

    /// Replaces the authoritative snapshot returned by `snapshot()`.
    func setStored(_ snapshot: ProviderSnapshot) {
        lock.withLock { stored = snapshot }
    }

    /// Completes the oldest waiting press with this outcome.
    func finishConnect(_ outcome: ProviderOutcome) {
        let waiter = lock.withLock { () -> CheckedContinuation<ProviderOutcome, Never> in
            stored = outcome.snapshot
            return connectWaiters.removeFirst()
        }
        waiter.resume(returning: outcome)
    }
}

extension XCTestCase {
    /// Waits until a condition holds, for three seconds at most, letting started tasks run in between.
    ///
    /// The limit is a time and not a number of turns: a press reaches its source on another thread, and a busy
    /// machine needs more turns for that than any fixed count allows.
    @MainActor func settle(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let limit = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < limit {
            try? await Task.sleep(nanoseconds: 500_000)
        }
        XCTAssertTrue(condition(), "The condition did not hold within three seconds.", file: file, line: line)
    }
}

/// A calendar whose days are UTC days, so that a test's "today" does not depend on the Mac's time zone.
let utcCalendar: Calendar = {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(secondsFromGMT: 0)!
    return calendar
}()
