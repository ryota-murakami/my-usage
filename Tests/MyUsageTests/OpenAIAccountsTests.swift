import Foundation
import XCTest
@testable import MyUsage

/// In-memory scripted Chrome Local Storage store for deterministic ``OpenAIAccounts`` integration tests.
private final class ScriptedOpenAILocalStorageStore: OpenAILocalStorageStore, @unchecked Sendable {
    private let lock = NSLock()
    private var scanResult: Result<OpenAILocalStorageScan, ChromeStoreError>
    private var currentStamp: String?
    private var isolatedEnabled: Bool
    private var isolatedAnswers: [URL: Result<OpenAILocalStorageScan, ChromeStoreError>] = [:]
    private var isolatedStamps: [URL: String] = [:]
    private var readCounter = 0

    init(
        tokens: [OpenAIChromeToken] = [],
        expiredCount: Int = 0,
        hadPartialFailure: Bool = false,
        supportsIsolatedSignIn: Bool = true
    ) {
        self.scanResult = .success(OpenAILocalStorageScan(
            tokens: tokens, expiredCount: expiredCount, hadPartialFailure: hadPartialFailure
        ))
        self.isolatedEnabled = supportsIsolatedSignIn
    }

    var supportsIsolatedSignIn: Bool { lock.withLock { isolatedEnabled } }
    var readCount: Int { lock.withLock { readCounter } }

    func hold(_ tokens: [OpenAIChromeToken], expiredCount: Int = 0, hadPartialFailure: Bool = false) {
        lock.withLock {
            scanResult = .success(OpenAILocalStorageScan(
                tokens: tokens, expiredCount: expiredCount, hadPartialFailure: hadPartialFailure
            ))
        }
    }

    func fail(_ error: ChromeStoreError) { lock.withLock { scanResult = .failure(error) } }
    func setStamp(_ stamp: String?) { lock.withLock { currentStamp = stamp } }
    func holdIsolated(_ tokens: [OpenAIChromeToken], in directory: URL, expiredCount: Int = 0, hadPartialFailure: Bool = false) {
        lock.withLock {
            isolatedAnswers[directory.standardizedFileURL] = .success(OpenAILocalStorageScan(
                tokens: tokens, expiredCount: expiredCount, hadPartialFailure: hadPartialFailure
            ))
        }
    }
    func setIsolatedStamp(_ stamp: String?, in directory: URL) {
        lock.withLock { isolatedStamps[directory.standardizedFileURL] = stamp }
    }

    func tokens(origin: String, key: String, now: Date) async throws -> OpenAILocalStorageScan {
        try lock.withLock {
            readCounter += 1
            return try scanResult.get()
        }
    }

    func tokens(in directory: URL, origin: String, key: String, now: Date) async throws -> OpenAILocalStorageScan {
        try lock.withLock {
            let answer = isolatedAnswers[directory.standardizedFileURL]
                ?? .success(OpenAILocalStorageScan(tokens: [], expiredCount: 0, hadPartialFailure: false))
            return try answer.get()
        }
    }

    func stamp() -> String? { lock.withLock { currentStamp } }
    func stamp(in directory: URL) -> String? { lock.withLock { isolatedStamps[directory.standardizedFileURL] } }
}

/// Thread-safe mutable box for Swift 6 `@Sendable` closures in tests without compiler warnings.
private final class LockedTestValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { self.storage = value }
    func get() -> Value { lock.withLock { storage } }
    func set(_ value: Value) { lock.withLock { storage = value } }
    func mutate(_ body: (inout Value) -> Void) { lock.withLock { body(&storage) } }
}

/// Integration tests for ``OpenAIAccounts``: multi-account import, isolated Chrome sign-in, concurrent billing +
/// best-effort subscription fetch, post-`org-` subtitle disambiguation, HTTP error mapping, deduplicated silent
/// recovery, ABA remove/re-add race protection, locked Keychain silent updates, and removal safety.
final class OpenAIAccountsTests: XCTestCase {
    private let moment = Date(timeIntervalSince1970: 1_797_000_000)

    private func loginBody(
        sess: String,
        email: String? = "owner@example.invalid",
        userID: String? = nil,
        orgs: [(id: String, title: String)]
    ) -> Data {
        let orgJSON = orgs.map { "{\"id\":\"\($0.id)\",\"title\":\"\($0.title)\",\"is_default\":false}" }.joined(separator: ",")
        let idPart = userID.map { "\"id\":\"\($0)\"," } ?? ""
        let emailPart = email.map { "\"email\":\"\($0)\"," } ?? ""
        return Data("{\"user\":{\(idPart)\(emailPart)\"session\":{\"sensitive_id\":\"\(sess)\",\"expires_at\":null},\"orgs\":{\"data\":[\(orgJSON)]}}}".utf8)
    }

    private func creditsBody(totalAvailable: Double, grantID: String = "chatgpt_api_credits_promo_1", remaining: Double = 80.0, granted: Double = 100.0) -> Data {
        let used = granted - remaining
        let expires = Int(moment.timeIntervalSince1970) + 10 * 86_400
        return Data("""
        {
          "object": "credit_summary",
          "total_available": \(totalAvailable),
          "grants": {
            "object": "list",
            "data": [
              { "id": "\(grantID)", "grant_amount": \(granted), "used_amount": \(used), "effective_at": 1796000000, "expires_at": \(expires), "is_scheduled": false }
            ]
          }
        }
        """.utf8)
    }

    private func subscriptionBody(tier: String = "tier4") -> Data {
        Data("{\"trust_tier\":\"\(tier)\",\"plan\":{\"title\":\"Pay-as-you-go\"}}".utf8)
    }

    private func makeFixture(
        tokens: [OpenAIChromeToken] = [],
        supportsIsolated: Bool = true,
        handler: @escaping @Sendable (URLRequest) throws -> HTTPReply
    ) -> (accounts: OpenAIAccounts, defaults: UserDefaults, secrets: CountingSecretStore,
          storage: ScriptedOpenAILocalStorageStore, transport: ScriptedSiteTransport, clock: ManualClock) {
        let defaults = isolatedDefaults()
        let secrets = CountingSecretStore()
        let storage = ScriptedOpenAILocalStorageStore(tokens: tokens, supportsIsolatedSignIn: supportsIsolated)
        let transport = ScriptedSiteTransport(handler)
        let clock = ManualClock(moment)
        let accounts = OpenAIAccounts(defaults: defaults, secrets: secrets, localStorage: storage,
                                      transport: transport, clock: { clock.now })
        return (accounts, defaults, secrets, storage, transport, clock)
    }

    // MARK: Multi-Account Connect & Disambiguation

    // Value: protects=Add Account imports multiple orgs from one token, stores only sess-... in SecretStore (never
    //   in UserDefaults), fetches credit_grants + subscription concurrently, and disambiguates duplicate titles using
    //   characters after "org-"; fails_when=sess-... leaks into UserDefaults or duplicate orgs both show "org-";
    //   no_claim=live OpenAI API responses (ScriptedSiteTransport seam)
    func testConnectImportsMultipleOrgsStoresOnlySessionInSecretsAndDisambiguatesAfterOrgPrefix() async throws {
        // Arrange
        let token = OpenAIChromeToken(accessToken: "tok-fake-1", expiresAt: moment.addingTimeInterval(3600), profileName: "Default")
        let login = loginBody(sess: "sess-fake-secret", email: "same@example.invalid",
                              orgs: [("org-alpha1111", "Personal"), ("org-beta2222", "Personal")])
        let credits = creditsBody(totalAvailable: 80.0)
        let sub = subscriptionBody(tier: "tier4")
        let fx = makeFixture(tokens: [token]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            case "/v1/dashboard/billing/subscription": return HTTPReply(status: 200, body: sub)
            default: return HTTPReply(status: 404)
            }
        }

        // Act
        let outcome = await fx.accounts.connect(now: moment)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 2, overLimit: 0, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.cards.count, 2)
        XCTAssertEqual(outcome.snapshot.cards.map(\.subtitle), ["Personal · alph", "Personal · beta"])
        XCTAssertEqual(outcome.snapshot.cards.map(\.badge), ["Tier 4", "Tier 4"])
        XCTAssertEqual(fx.secrets.accounts, ["openai:org-alpha1111", "openai:org-beta2222"])
        let storedPrefs = try XCTUnwrap(fx.defaults.data(forKey: OpenAIAccounts.listKey))
        let prefsText = String(data: storedPrefs, encoding: .utf8) ?? ""
        XCTAssertFalse(prefsText.contains("sess-fake-secret"))
        XCTAssertFalse(prefsText.contains("tok-fake-1"))
    }

    // Value: protects=subscription endpoint failure degrades cleanly to badge == nil while credit_grants card still
    //   renders; fails_when=a 500 or timeout on subscription fails the whole OpenAI account refresh;
    //   no_claim=live OpenAI server behavior (ScriptedSiteTransport seam)
    func testSubscriptionFailureDegradesCleanlyToNilBadgeWithoutFailingCard() async {
        // Arrange
        let token = OpenAIChromeToken(accessToken: "tok-fake-1", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-fake-1", orgs: [("org-alpha1111", "Personal")])
        let credits = creditsBody(totalAvailable: 50.0, remaining: 50.0, granted: 100.0)
        let fx = makeFixture(tokens: [token]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            case "/v1/dashboard/billing/subscription": return HTTPReply(status: 500)
            default: return HTTPReply(status: 404)
            }
        }

        // Act
        let outcome = await fx.accounts.connect(now: moment)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 1, overLimit: 0, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.cards.count, 1)
        XCTAssertNil(outcome.snapshot.cards[0].badge)
        XCTAssertTrue(outcome.snapshot.problems.isEmpty)
    }

    // Value: protects=Add Account enforces ProviderLimits.accounts (8) and reports overLimit for extra orgs;
    //   fails_when=more than 8 OpenAI organizations are stored; no_claim=none beyond protects
    func testConnectEnforcesEightAccountCapAndReportsOverLimit() async {
        // Arrange
        let orgs = (1...9).map { (id: "org-000\($0)aaaa", title: "Org \($0)") }
        let token = OpenAIChromeToken(accessToken: "tok-many", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-many", orgs: orgs)
        let credits = creditsBody(totalAvailable: 10.0, remaining: 10.0, granted: 10.0)
        let fx = makeFixture(tokens: [token]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }

        // Act
        let outcome = await fx.accounts.connect(now: moment)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 8, overLimit: 1, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.cards.count, 8)
    }

    // Value: protects=pressing Add Account after removing an org keeps the freed slot open and launches
    //   IsolatedChromeSignIn instead of immediately re-importing the removed org from main Chrome;
    //   fails_when=skipReturningForIsolatedLaunch is missing and removed org bounces right back;
    //   no_claim=real Chrome process launch (IsolatedChromeSignIn handled by ProviderModel)
    func testConnectSkipsJustRemovedOrgAndRequestsIsolatedSignInWhenAnotherAccountExists() async {
        // Arrange
        let token = OpenAIChromeToken(accessToken: "tok-two", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-two", orgs: [("org-keep1111", "Keep"), ("org-drop2222", "Drop")])
        let credits = creditsBody(totalAvailable: 20.0, remaining: 20.0, granted: 20.0)
        let fx = makeFixture(tokens: [token], supportsIsolated: true) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)
        _ = await fx.accounts.remove("org-drop2222")

        // Act
        let secondPress = await fx.accounts.connect(now: moment)

        // Assert
        XCTAssertTrue(secondPress.launchIsolatedSignIn)
        XCTAssertEqual(secondPress.snapshot.cards.map(\.id), ["org-keep1111"])
    }

    // Value: protects=Keychain save failure during Add Account writes nothing to UserDefaults for new accounts and
    //   preserves the previous card, email, and healthy status untouched for existing accounts; fails_when=a failed
    //   Keychain save leaves an orphan card, pairs new metadata with an unsaved credential, or marks a locked healthy
    //   account signInEnded; why_new=keep() Keychain-first commit ordering; seam=none; no_claim=real macOS Keychain ACLs
    func testConnectRollsBackNewAccountAndPreservesExistingOnSecretSaveFailure() async {
        // Arrange
        let token = OpenAIChromeToken(accessToken: "tok-save-fail", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-save-fail", email: "original@example.invalid", orgs: [("org-roll1111", "Rollback")])
        let renewalLogin = loginBody(sess: "sess-unsaved", email: "other@example.invalid", orgs: [("org-roll1111", "Renamed")])
        let credits = creditsBody(totalAvailable: 25.0, remaining: 25.0, granted: 50.0)
        let fx = makeFixture(tokens: [token]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }

        // Act 1: initial connect fails to write Keychain -> nothing written to UserDefaults.
        fx.secrets.failSaves(with: .failed(code: "keychain:add:-25293"))
        let failedAdd = await fx.accounts.connect(now: moment)

        // Act 2: succeed once to store the account, then fail renewal save -> previous metadata and healthy status stay intact.
        fx.secrets.failSaves(with: nil)
        let initialAdd = await fx.accounts.connect(now: moment)
        fx.transport.answer { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: renewalLogin)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        fx.secrets.failSaves(with: .locked)
        fx.secrets.failLoads(with: .locked)
        let failedRenewLocked = await fx.accounts.connect(now: moment)

        // Act 3: if a failing save also lost the prior Keychain item, mark signInEnded while keeping prior metadata.
        fx.secrets.failLoads(with: nil)
        fx.secrets.drop("openai:org-roll1111")
        fx.secrets.failSaves(with: .failed(code: "keychain:add:-25293"))
        let failedRenewLost = await fx.accounts.connect(now: moment)

        // Assert
        XCTAssertEqual(failedAdd.result, .unexpected(code: "keychain:add:-25293"))
        XCTAssertEqual(failedAdd.snapshot.cards, [])
        XCTAssertFalse(failedAdd.snapshot.connected)
        XCTAssertEqual(initialAdd.result, .added(count: 1, overLimit: 0, unchecked: 0))
        XCTAssertEqual(failedRenewLocked.result, .unexpected(code: "keychain:locked"))
        XCTAssertEqual(failedRenewLocked.snapshot.cards.map(\.id), ["org-roll1111"])
        XCTAssertEqual(failedRenewLocked.snapshot.cards.first?.title, "original@example.invalid")
        XCTAssertNil(failedRenewLocked.snapshot.problems["org-roll1111"])
        XCTAssertEqual(failedRenewLocked.events.count, 2)
        XCTAssertEqual(failedRenewLocked.events.first?.detail, "error=keychain:locked")
        XCTAssertEqual(failedRenewLost.result, .unexpected(code: "keychain:add:-25293"))
        XCTAssertEqual(failedRenewLost.snapshot.cards.first?.title, "original@example.invalid")
        XCTAssertEqual(failedRenewLost.snapshot.problems["org-roll1111"], .signInEnded)
    }

    // Value: protects=Add Account and connectIsolated surface unreadable Chrome Local Storage (hadPartialFailure)
    //   instead of misreporting .noSignIn, and reconnect preserves existing Tier badge on transient subscription errors;
    //   fails_when=corrupt Chrome DB opens an isolated sign-in window or transient 503 wipes an existing Tier badge;
    //   seam=none; no_claim=real Chrome disk errors
    func testConnectAndIsolatedSurfacePartialStorageFailureAndReconnectPreservesTierBadge() async {
        // Arrange: unreadable Chrome Local Storage (tokens=[], expired=0, hadPartialFailure=true).
        let fx = makeFixture(tokens: []) { _ in HTTPReply(status: 200, body: Data("{}".utf8)) }
        fx.storage.hold([], expiredCount: 0, hadPartialFailure: true)
        let partialConnect = await fx.accounts.connect(now: moment)

        // Isolated partial failure retries twice (launchIsolatedSignIn == true) then settles as unexpected on 3rd attempt.
        let isoDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        fx.storage.holdIsolated([], in: isoDir, hadPartialFailure: true)
        let iso1 = await fx.accounts.connectIsolated(in: isoDir, now: moment)
        let iso2 = await fx.accounts.connectIsolated(in: isoDir, now: moment)
        let iso3 = await fx.accounts.connectIsolated(in: isoDir, now: moment)

        // Connect healthy with Tier 4, then reconnect while subscription returns 503 -> Tier 4 badge stays.
        let token = OpenAIChromeToken(accessToken: "tok-tier", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-tier", userID: "user-tier", orgs: [("org-tier1111", "TierOrg")])
        let credits = creditsBody(totalAvailable: 50.0, remaining: 50.0, granted: 100.0)
        let sub = subscriptionBody(tier: "tier4")
        fx.storage.hold([token])
        fx.transport.answer { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            case "/v1/dashboard/billing/subscription": return HTTPReply(status: 200, body: sub)
            default: return HTTPReply(status: 404)
            }
        }
        _ = await fx.accounts.connect(now: moment)

        fx.transport.answer { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            case "/v1/dashboard/billing/subscription": return HTTPReply(status: 503)
            default: return HTTPReply(status: 404)
            }
        }
        let reconnected = await fx.accounts.connect(now: moment)

        // Assert
        XCTAssertEqual(partialConnect.result, .unexpected(code: ChromeCookieReader.loadFailedCode))
        XCTAssertFalse(partialConnect.launchIsolatedSignIn)
        XCTAssertEqual(iso1.result, .unexpected(code: ChromeCookieReader.loadFailedCode))
        XCTAssertTrue(iso1.launchIsolatedSignIn)
        XCTAssertTrue(iso2.launchIsolatedSignIn)
        XCTAssertEqual(iso3.result, .unexpected(code: ChromeCookieReader.loadFailedCode))
        XCTAssertFalse(iso3.launchIsolatedSignIn)
        XCTAssertEqual(reconnected.snapshot.cards.first?.badge, "Tier 4")
    }

    // Value: protects=silent recovery binds to OpenAI userID (refusing a different user sharing the org), never enters
    //   an onboarding/login loop when a Keychain item is missing, skips re-minting sessions for unchanged Chrome tokens
    //   when unrelated browsing changes the LevelDB stamp, and honors 429 Retry-After on onboarding/login;
    //   fails_when=another user's Chrome session overwrites Keychain or background refresh spams onboarding/login;
    //   seam=none; no_claim=live OpenAI API responses
    func testSilentRecoveryGuardsUserIdentityMissingKeychainUnchangedTokenAndLogin429() async throws {
        // Arrange: Alice connects org-shared1111 with userID "user-alice".
        let tokAlice = OpenAIChromeToken(accessToken: "tok-alice", expiresAt: nil, profileName: "Default")
        let loginAlice = loginBody(sess: "sess-alice", email: "alice@example.invalid", userID: "user-alice",
                                   orgs: [("org-shared1111", "SharedOrg")])
        let loginBob = loginBody(sess: "sess-bob", email: "bob@example.invalid", userID: "user-bob",
                                 orgs: [("org-shared1111", "SharedOrg")])
        let credits = creditsBody(totalAvailable: 90.0, remaining: 90.0, granted: 100.0)
        let fx = makeFixture(tokens: [tokAlice]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: loginAlice)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)

        // Act 1: Alice's session expires (401), Chrome only has Bob's token for the same org -> MUST NOT overwrite Alice!
        let tokBob = OpenAIChromeToken(accessToken: "tok-bob", expiresAt: nil, profileName: "Profile 1")
        fx.storage.hold([tokBob])
        fx.storage.setStamp("stamp-1")
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: loginBob) }
            if req.url?.path == "/v1/dashboard/billing/credit_grants" { return HTTPReply(status: 401) }
            return HTTPReply(status: 200, body: Data("{}".utf8))
        }
        let bobAttempt = await fx.accounts.refresh(.scheduled, now: moment)
        let storedAfterBob = try XCTUnwrap(try fx.secrets.load("openai:org-shared1111"))
        let savedAfterBob = try JSONDecoder().decode(OpenAIUsage.Session.self, from: storedAfterBob)
        XCTAssertEqual(bobAttempt.snapshot.problems["org-shared1111"], .signInEnded)
        XCTAssertEqual(savedAfterBob.sensitiveID, "sess-alice")

        // Act 2: Unrelated Chrome browsing changes the LevelDB stamp while tok-bob stays identical -> zero new login call!
        let loginsAfterBob = fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count
        fx.storage.setStamp("stamp-2-unrelated-browsing")
        _ = await fx.accounts.refresh(.scheduled, now: moment)
        XCTAssertEqual(fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count, loginsAfterBob)

        // Act 3: New token hits 429 on onboarding/login -> first scheduled attempt gets 429 with that token,
        // and next scheduled refresh respects Retry-After with zero login calls.
        fx.storage.hold([OpenAIChromeToken(accessToken: "tok-rate-limited", expiresAt: nil, profileName: "Default")])
        fx.storage.setStamp("stamp-3")
        let rateLimitedTokenCalls = LockedTestValue(0)
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" {
                if req.value(forHTTPHeaderField: "Authorization") == "Bearer tok-rate-limited" {
                    rateLimitedTokenCalls.mutate { $0 += 1 }
                }
                return HTTPReply(status: 429, headers: ["Retry-After": "120"])
            }
            return HTTPReply(status: 401)
        }
        _ = await fx.accounts.refresh(.scheduled, now: moment)
        XCTAssertEqual(rateLimitedTokenCalls.get(), 1)
        let loginsAfter429 = fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count
        XCTAssertEqual(loginsAfter429, loginsAfterBob + 1)
        fx.storage.setStamp("stamp-4")
        _ = await fx.accounts.refresh(.scheduled, now: moment)
        XCTAssertEqual(fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count, loginsAfter429)

        // Act 4: Missing Keychain item surfaces .signInEnded directly with zero onboarding/login calls even on manual refresh.
        try fx.secrets.delete("openai:org-shared1111")
        fx.storage.hold([tokAlice])
        fx.storage.setStamp("stamp-5")
        let loginsBeforeMissing = fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count
        let missingRefresh = await fx.accounts.refresh(.refresh, now: moment)
        XCTAssertEqual(missingRefresh.snapshot.problems["org-shared1111"], .signInEnded)
        XCTAssertEqual(fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count, loginsBeforeMissing)
    }

    // Value: protects=reconnecting a shared org as another user without userID clears the previous userID atomically,
    //   manual refresh honors a fresh 429 Retry-After for remaining tokens in the same pass, and transient Keychain
    //   update errors do not poison recoveryFailedTokens; fails_when=stale userID reverts credential to old user,
    //   manual refresh keeps hammering 429 across profiles, or transient Keychain glitch permanently blocks recovery;
    //   seam=none; no_claim=live OpenAI API responses
    func testReconnectReplacesIdentityPairManualRefreshHonorsFresh429AndTransientKeychainErrorRetries() async throws {
        // Arrange: Alice connects org-shared1111 with userID "user-alice", then Bob reconnects with email only (no userID).
        let tokAlice = OpenAIChromeToken(accessToken: "tok-alice", expiresAt: nil, profileName: "Default")
        let tokBob = OpenAIChromeToken(accessToken: "tok-bob", expiresAt: nil, profileName: "Profile 1")
        let loginAlice = loginBody(sess: "sess-alice", email: "alice@example.invalid", userID: "user-alice",
                                   orgs: [("org-shared1111", "SharedOrg")])
        let loginBobNoID = loginBody(sess: "sess-bob-1", email: "bob@example.invalid", userID: nil,
                                     orgs: [("org-shared1111", "SharedOrg")])
        let loginBobFresh = loginBody(sess: "sess-bob-2", email: "bob@example.invalid", userID: nil,
                                      orgs: [("org-shared1111", "SharedOrg")])
        let credits = creditsBody(totalAvailable: 40.0, remaining: 40.0, granted: 100.0)
        let fx = makeFixture(tokens: [tokAlice]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: loginAlice)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)

        fx.storage.hold([tokBob])
        fx.transport.answer { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: loginBobNoID)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)

        // Act 1: Bob's session returns 401 while Chrome holds Alice's token -> Alice MUST NOT match (stale userID cleared).
        fx.storage.hold([tokAlice])
        fx.storage.setStamp("stamp-alice-only")
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: loginAlice) }
            return HTTPReply(status: 401)
        }
        let aliceBlocked = await fx.accounts.refresh(.scheduled, now: moment)
        XCTAssertEqual(aliceBlocked.snapshot.problems["org-shared1111"], .signInEnded)

        // Act 2: Manual refresh with 2 tokens where token #1 hits 429 -> token #2 MUST NOT be exchanged in the same pass.
        fx.storage.hold([
            OpenAIChromeToken(accessToken: "tok-first-429", expiresAt: moment.addingTimeInterval(7200), profileName: "Default"),
            OpenAIChromeToken(accessToken: "tok-second-skipped", expiresAt: moment.addingTimeInterval(3600), profileName: "Profile 1")
        ])
        fx.storage.setStamp("stamp-429")
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" {
                return HTTPReply(status: 429, headers: ["Retry-After": "120"])
            }
            return HTTPReply(status: 401)
        }
        let loginsBeforeManual = fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count
        _ = await fx.accounts.refresh(.refresh, now: moment)
        XCTAssertEqual(fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count - loginsBeforeManual, 1)

        // Act 3: Transient Keychain update failure does NOT poison recoveryFailedTokens for tokBob; next scheduled refresh recovers.
        fx.clock.advance(180)
        fx.storage.hold([tokBob])
        fx.storage.setStamp("stamp-bob-retry")
        fx.secrets.failSilentUpdates(with: .failed(code: "keychain:update:-25299"))
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: loginBobFresh) }
            if req.url?.path == "/v1/dashboard/billing/credit_grants" {
                return req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-bob-2"
                    ? HTTPReply(status: 200, body: credits)
                    : HTTPReply(status: 401)
            }
            return HTTPReply(status: 200, body: Data("{}".utf8))
        }
        let transientFail = await fx.accounts.refresh(.scheduled, now: fx.clock.now)
        XCTAssertEqual(transientFail.snapshot.problems["org-shared1111"], .signInEnded)

        fx.secrets.failSilentUpdates(with: nil)
        let recovered = await fx.accounts.refresh(.scheduled, now: fx.clock.now)
        XCTAssertNil(recovered.snapshot.problems["org-shared1111"])
        let stored = try XCTUnwrap(try fx.secrets.load("openai:org-shared1111"))
        let saved = try JSONDecoder().decode(OpenAIUsage.Session.self, from: stored)
        XCTAssertEqual(saved.sensitiveID, "sess-bob-2")
    }

    // Value: protects=Add Account distinguishes expired Chrome JWTs (signInEnded), macOS Chrome folder blocks
    //   (chromeDataBlocked), and valid logins with no readable billing org (noReadableOrganization) from noSignIn;
    //   fails_when=these distinct failure flows collapse into "No OpenAI sign-in was found in Chrome";
    //   why_new=connect() empty/error outcome classification in OpenAIAccounts was untested; seam=none;
    //   no_claim=real Chrome TCC dialogs or live OpenAI 403 responses
    func testConnectClassifiesExpiredTokensBlockedDataAndNoReadableOrganizations() async {
        // Arrange
        let fx = makeFixture(tokens: []) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login":
                return HTTPReply(status: 200, body: self.loginBody(sess: "sess-no-billing", orgs: [("org-deny1111", "Denied")]))
            case "/v1/dashboard/billing/credit_grants":
                return HTTPReply(status: 403, body: Data(#"{"error":{"code":"insufficient_permissions"}}"#.utf8))
            default:
                return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }

        // Act 1: zero tokens and zero expired -> .noSignIn
        let noSignIn = await fx.accounts.connect(now: moment)

        // Act 2: zero live tokens with expired JWT count > 0 -> .signInEnded
        fx.storage.hold([], expiredCount: 1)
        let expiredOnly = await fx.accounts.connect(now: moment)

        // Act 3: Chrome data directory blocked by macOS -> .chromeDataBlocked
        fx.storage.fail(.dataBlocked)
        let blocked = await fx.accounts.connect(now: moment)

        // Act 4: valid login token whose only org returns 403 role refusal -> .noReadableOrganization
        fx.storage.hold([OpenAIChromeToken(accessToken: "tok-valid", expiresAt: nil, profileName: "Default")])
        let noOrg = await fx.accounts.connect(now: moment)

        // Assert
        XCTAssertEqual(noSignIn.result, .noSignIn)
        XCTAssertEqual(expiredOnly.result, .signInEnded)
        XCTAssertEqual(blocked.result, .chromeDataBlocked)
        XCTAssertEqual(noOrg.result, .noReadableOrganization)
    }

    // MARK: HTTP Error Classification & 429 Backoff

    // Value: protects=HTTP 401/403/429/5xx/challenge/network errors classify into exact QuotaProblem states and 429
    //   holds back scheduled refreshes until Retry-After expires while manual Refresh overrides;
    //   fails_when=bot challenges mark sign-in ended or 429 ignores Retry-After; no_claim=none beyond protects
    func testRefreshClassifiesHTTPStatusesAndHonorsRetryAfterOnScheduledRefresh() async {
        // Arrange
        let token = OpenAIChromeToken(accessToken: "tok-1", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-1", orgs: [("org-alpha1111", "Alpha")])
        let credits = creditsBody(totalAvailable: 20.0, remaining: 20.0, granted: 20.0)
        let fx = makeFixture(tokens: [token]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)

        // Act & Assert: 403 JSON role refusal -> .accessDenied
        fx.transport.answer { _ in HTTPReply(status: 403, body: Data(#"{"error":{"code":"insufficient_permissions"}}"#.utf8)) }
        let denied = await fx.accounts.refresh(.refresh, now: moment)
        XCTAssertEqual(denied.snapshot.problems["org-alpha1111"], .accessDenied)

        // Act & Assert: Cloudflare challenge -> .unavailable("challenge")
        fx.transport.answer { _ in HTTPReply(status: 403, headers: ["cf-mitigated": "challenge"]) }
        let challenge = await fx.accounts.refresh(.refresh, now: moment)
        XCTAssertEqual(challenge.snapshot.problems["org-alpha1111"], .unavailable(status: "challenge"))

        // Act & Assert: 429 with Retry-After skips scheduled refresh until elapsed
        fx.transport.answer { _ in HTTPReply(status: 429, headers: ["Retry-After": "120"]) }
        let limited = await fx.accounts.refresh(.refresh, now: moment)
        XCTAssertEqual(limited.snapshot.problems["org-alpha1111"], .unavailable(status: "429"))

        let countBeforeScheduled = fx.transport.requests.count
        let skipped = await fx.accounts.refresh(.scheduled, now: moment)
        XCTAssertEqual(fx.transport.requests.count, countBeforeScheduled)
        XCTAssertEqual(skipped.events.first?.detail, "status=429")

        // Act & Assert: 503 server error -> .unavailable(status: "503")
        fx.transport.answer { _ in HTTPReply(status: 503) }
        let unavailable = await fx.accounts.refresh(.refresh, now: moment)
        XCTAssertEqual(unavailable.snapshot.problems["org-alpha1111"], .unavailable(status: "503"))

        // Act & Assert: network transport failure -> .offline
        fx.transport.answer { _ in throw URLError(.notConnectedToInternet) }
        let offline = await fx.accounts.refresh(.refresh, now: moment)
        XCTAssertEqual(offline.snapshot.problems["org-alpha1111"], .offline)

        // Manual refresh bypasses Retry-After and succeeds
        fx.transport.answer { req in
            req.url?.path == "/v1/dashboard/billing/credit_grants" ? HTTPReply(status: 200, body: credits) : HTTPReply(status: 200, body: Data("{}".utf8))
        }
        let recovered = await fx.accounts.refresh(.refresh, now: moment)
        XCTAssertNil(recovered.snapshot.problems["org-alpha1111"])
    }

    // MARK: Deduplicated Silent Recovery, Multi-Profile Precedence & Isolated Reconnect

    // Value: protects=silent recovery deduplicates POST onboarding/login to 1 call per unique Chrome token across
    //   multiple expired orgs, never adds unconnected orgs, and never revives removed orgs;
    //   fails_when=recovery calls onboarding/login once per org or imports an unconnected org;
    //   no_claim=live OpenAI token rotation (ScriptedSiteTransport seam)
    func testSilentRecoveryDeduplicatesLoginPerUniqueTokenAndNeverAddsUnconnectedOrRemovedOrgs() async {
        // Arrange: connect 3 orgs, then remove org-removed3333; org-unconnected4444 also appears on recovery login.
        let tokInitial = OpenAIChromeToken(accessToken: "tok-initial", expiresAt: moment.addingTimeInterval(3600), profileName: "Default")
        let login1 = loginBody(sess: "sess-old", orgs: [
            ("org-one1111", "One"), ("org-two2222", "Two"), ("org-removed3333", "Removed")
        ])
        let login2 = loginBody(sess: "sess-fresh", orgs: [
            ("org-one1111", "One"), ("org-two2222", "Two"),
            ("org-removed3333", "Removed"), ("org-unconnected4444", "Unconnected")
        ])
        let credits = creditsBody(totalAvailable: 42.0, remaining: 42.0, granted: 100.0)

        let fx = makeFixture(tokens: [tokInitial]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login1)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)
        _ = await fx.accounts.remove("org-removed3333")

        // Chrome now holds two identical copies of the refreshed token across profiles; old sess returns 401.
        let tokFresh = OpenAIChromeToken(accessToken: "tok-fresh", expiresAt: moment.addingTimeInterval(7200), profileName: "Default")
        fx.storage.hold([tokFresh, tokFresh])
        fx.storage.setStamp("stamp-v2")
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" {
                return HTTPReply(status: 200, body: login2)
            }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-old" {
                return HTTPReply(status: 401)
            }
            return req.url?.path == "/v1/dashboard/billing/credit_grants"
                ? HTTPReply(status: 200, body: credits)
                : HTTPReply(status: 200, body: Data("{}".utf8))
        }
        let loginCountBefore = fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count

        // Act
        let refreshed = await fx.accounts.refresh(.scheduled, now: moment)

        // Assert: exactly 1 onboarding/login call recovered BOTH org-one1111 and org-two2222 without adding/reviving others!
        let loginCountAfter = fx.transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count
        XCTAssertEqual(loginCountAfter - loginCountBefore, 1)
        XCTAssertEqual(refreshed.snapshot.cards.map(\.id), ["org-one1111", "org-two2222"])
        XCTAssertTrue(refreshed.snapshot.problems.isEmpty)
        XCTAssertEqual(fx.secrets.accounts, ["openai:org-one1111", "openai:org-two2222"])
    }

    // Value: protects=multi-profile silent recovery tries tokens in storage priority order (newer JWT exp first) and
    //   stops once every expired org recovers without exchanging lower-priority tokens; fails_when=recovery exchanges
    //   the older profile token first or calls onboarding/login for already-recovered orgs; why_new=prior dedup test
    //   used duplicate identical tokens rather than two distinct profile tokens; seam=none; no_claim=live OpenAI API
    func testSilentRecoveryTriesHigherPriorityProfileTokenFirst() async throws {
        // Arrange: connect org-alpha1111, then place two distinct Chrome tokens (Profile 1 newer, Default older).
        let initial = OpenAIChromeToken(accessToken: "tok-init", expiresAt: moment.addingTimeInterval(600), profileName: "Default")
        let loginInit = loginBody(sess: "sess-old", orgs: [("org-alpha1111", "Alpha")])
        let credits = creditsBody(totalAvailable: 55.0, remaining: 55.0, granted: 100.0)
        let fx = makeFixture(tokens: [initial]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: loginInit)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)

        let newerProfileToken = OpenAIChromeToken(accessToken: "tok-profile1-newer",
                                                  expiresAt: moment.addingTimeInterval(7200),
                                                  profileName: "Profile 1")
        let olderDefaultToken = OpenAIChromeToken(accessToken: "tok-default-older",
                                                  expiresAt: moment.addingTimeInterval(1800),
                                                  profileName: "Default")
        fx.storage.hold([newerProfileToken, olderDefaultToken])
        fx.storage.setStamp("stamp-multi-profile")

        let loginProfile1 = loginBody(sess: "sess-profile1", orgs: [("org-alpha1111", "Alpha")])
        let loginDefault = loginBody(sess: "sess-default", orgs: [("org-alpha1111", "Alpha")])
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" {
                let auth = req.value(forHTTPHeaderField: "Authorization")
                return HTTPReply(status: 200, body: auth == "Bearer tok-profile1-newer" ? loginProfile1 : loginDefault)
            }
            if req.url?.path == "/v1/dashboard/billing/credit_grants" {
                if req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-profile1" {
                    return HTTPReply(status: 200, body: credits)
                }
                return HTTPReply(status: 401)
            }
            return HTTPReply(status: 200, body: Data("{}".utf8))
        }

        // Act
        let outcome = await fx.accounts.refresh(.refresh, now: moment)

        // Assert: only the higher-priority Profile 1 token was exchanged; Keychain updated to sess-profile1.
        let loginAuths = fx.transport.requests
            .filter { $0.url?.path == "/v1/dashboard/onboarding/login" }
            .compactMap { $0.value(forHTTPHeaderField: "Authorization") }
        XCTAssertEqual(loginAuths, ["Bearer tok-init", "Bearer tok-profile1-newer"])
        XCTAssertNil(outcome.snapshot.problems["org-alpha1111"])
        let stored = try XCTUnwrap(try fx.secrets.load("openai:org-alpha1111"))
        let savedSession = try JSONDecoder().decode(OpenAIUsage.Session.self, from: stored)
        XCTAssertEqual(savedSession.sensitiveID, "sess-profile1")
    }

    // Value: protects=concurrent remove during silent recovery drops the stale recovery commit and never recreates
    //   the deleted Keychain item or UserDefaults entry; fails_when=a removed account resurrects after an in-flight
    //   HTTP response arrives; no_claim=none beyond protects
    func testConcurrentRemoveDuringSilentRecoveryNeverRevivesAccountOrRecreatesKeychainItem() async {
        // Arrange
        let tokInitial = OpenAIChromeToken(accessToken: "tok-1", expiresAt: nil, profileName: "Default")
        let login1 = loginBody(sess: "sess-old", orgs: [("org-race1111", "Race")])
        let login2 = loginBody(sess: "sess-new", orgs: [("org-race1111", "Race")])
        let credits = creditsBody(totalAvailable: 15.0, remaining: 15.0, granted: 20.0)

        let defaults = isolatedDefaults()
        let secrets = CountingSecretStore()
        let storage = ScriptedOpenAILocalStorageStore(tokens: [tokInitial])
        let baseTransport = ScriptedSiteTransport { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login1)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        let hooked = HookedSiteTransport(baseTransport)
        let accounts = OpenAIAccounts(defaults: defaults, secrets: secrets, localStorage: storage,
                                      transport: hooked, clock: { self.moment })
        _ = await accounts.connect(now: moment)

        // Expired session triggers recovery; remove org-race1111 while recovery is awaiting credit_grants!
        baseTransport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: login2) }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-old" { return HTTPReply(status: 401) }
            return req.url?.path == "/v1/dashboard/billing/credit_grants"
                ? HTTPReply(status: 200, body: credits)
                : HTTPReply(status: 200, body: Data("{}".utf8))
        }
        hooked.beforeAnswering { req in
            if req.url?.path == "/v1/dashboard/billing/credit_grants",
               req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-new" {
                _ = await accounts.remove("org-race1111")
            }
        }

        // Act
        let outcome = await accounts.refresh(.refresh, now: moment)

        // Assert
        XCTAssertTrue(outcome.snapshot.cards.isEmpty)
        XCTAssertEqual(secrets.accounts, [])
    }

    // Value: protects=ABA remove-and-readd race during an in-flight silent recovery is rejected by per-account
    //   monotonic generation checks so the freshly re-added session is never overwritten by a stale recovery;
    //   fails_when=an isStored(orgID) check alone lets stale recovery overwrite the newly added session;
    //   no_claim=none beyond protects
    func testABARemoveAndReaddDuringInFlightRecoveryDoesNotOverwriteFreshSession() async throws {
        // Arrange
        let tokInitial = OpenAIChromeToken(accessToken: "tok-1", expiresAt: nil, profileName: "Default")
        let loginOld = loginBody(sess: "sess-old", orgs: [("org-aba1111", "ABA")])
        let loginStaleRecovery = loginBody(sess: "sess-stale-recovery", orgs: [("org-aba1111", "ABA")])
        let loginFreshReadd = loginBody(sess: "sess-fresh-readd", orgs: [("org-aba1111", "ABA")])
        let creditsOld = creditsBody(totalAvailable: 10.0, remaining: 10.0, granted: 20.0)
        let creditsFresh = creditsBody(totalAvailable: 99.0, remaining: 99.0, granted: 100.0)

        let defaults = isolatedDefaults()
        let secrets = CountingSecretStore()
        let storage = ScriptedOpenAILocalStorageStore(tokens: [tokInitial])
        let baseTransport = ScriptedSiteTransport { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: loginOld)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: creditsOld)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        let hooked = HookedSiteTransport(baseTransport)
        let accounts = OpenAIAccounts(defaults: defaults, secrets: secrets, localStorage: storage,
                                      transport: hooked, clock: { self.moment })
        _ = await accounts.connect(now: moment)

        // Trigger recovery with tok-stale -> sess-stale-recovery. While sess-stale-recovery awaits credit_grants,
        // remove org-aba1111 AND re-add it via connectIsolated with tok-fresh -> sess-fresh-readd!
        let isolatedDir = URL(fileURLWithPath: "/tmp/myusage-aba-isolated-\(UUID().uuidString)")
        storage.hold([OpenAIChromeToken(accessToken: "tok-stale", expiresAt: nil, profileName: "Default")])
        storage.holdIsolated([OpenAIChromeToken(accessToken: "tok-fresh", expiresAt: nil, profileName: "Default")], in: isolatedDir)

        baseTransport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" {
                let auth = req.value(forHTTPHeaderField: "Authorization")
                return HTTPReply(status: 200, body: auth == "Bearer tok-fresh" ? loginFreshReadd : loginStaleRecovery)
            }
            let auth = req.value(forHTTPHeaderField: "Authorization")
            if auth == "Bearer sess-old" { return HTTPReply(status: 401) }
            if req.url?.path == "/v1/dashboard/billing/credit_grants" {
                return HTTPReply(status: 200, body: auth == "Bearer sess-fresh-readd" ? creditsFresh : creditsOld)
            }
            return HTTPReply(status: 200, body: Data("{}".utf8))
        }

        final class OneShotFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var triggered = false
            func take() -> Bool {
                lock.withLock {
                    guard !triggered else { return false }
                    triggered = true
                    return true
                }
            }
        }
        let abaFlag = OneShotFlag()
        hooked.beforeAnswering { req in
            guard req.url?.path == "/v1/dashboard/billing/credit_grants",
                  req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-stale-recovery",
                  abaFlag.take() else { return }
            _ = await accounts.remove("org-aba1111")
            _ = await accounts.connectIsolated(in: isolatedDir, now: self.moment)
        }

        // Act
        let outcome = await accounts.refresh(.refresh, now: moment)

        // Assert: stored Keychain session and card MUST remain sess-fresh-readd ($99.00), NOT sess-stale-recovery ($10.00)!
        let storedRaw = try XCTUnwrap(try secrets.load("openai:org-aba1111"))
        let storedSession = try JSONDecoder().decode(OpenAIUsage.Session.self, from: storedRaw)
        XCTAssertEqual(storedSession.sensitiveID, "sess-fresh-readd")
        XCTAssertEqual(outcome.snapshot.cards.first?.lines.last, .amount(label: "Total balance", value: "$99.00"))
    }

    // Value: protects=locked Keychain during silent recovery uses updateSilently, preserves the existing Keychain item
    //   without prompting or deleting, and marks the account keychainLocked; fails_when=silent recovery calls save()
    //   with delete+add fallback; no_claim=real macOS login keychain (CountingSecretStore seam)
    func testLockedKeychainDuringSilentRecoveryPreservesItemAndMarksKeychainLocked() async throws {
        // Arrange
        let tok = OpenAIChromeToken(accessToken: "tok-1", expiresAt: nil, profileName: "Default")
        let login1 = loginBody(sess: "sess-old", orgs: [("org-lock1111", "Locked")])
        let login2 = loginBody(sess: "sess-new", orgs: [("org-lock1111", "Locked")])
        let credits = creditsBody(totalAvailable: 30.0, remaining: 30.0, granted: 50.0)
        let fx = makeFixture(tokens: [tok]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login1)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)

        // Keychain updateSilently fails with .locked; old session hits 401 -> recovery tries updateSilently -> locked!
        fx.secrets.failSilentUpdates(with: .locked)
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: login2) }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-old" { return HTTPReply(status: 401) }
            return req.url?.path == "/v1/dashboard/billing/credit_grants"
                ? HTTPReply(status: 200, body: credits)
                : HTTPReply(status: 200, body: Data("{}".utf8))
        }

        // Act
        let outcome = await fx.accounts.refresh(.refresh, now: moment)

        // Assert: old item untouched in Keychain, problem is .keychainLocked
        let storedRaw = try XCTUnwrap(try fx.secrets.load("openai:org-lock1111"))
        let storedSession = try JSONDecoder().decode(OpenAIUsage.Session.self, from: storedRaw)
        XCTAssertEqual(storedSession.sensitiveID, "sess-old")
        XCTAssertEqual(outcome.snapshot.problems["org-lock1111"], .keychainLocked)
    }

    // Value: protects=an account added solely via IsolatedChromeSignIn stays signInEnded on silent recovery once
    //   expired and reconnects cleanly via Add Account -> isolated window; fails_when=isolated account cannot be
    //   reconnected or crashes silent recovery when main Chrome lacks its token; no_claim=real Chrome window launch
    func testIsolatedAccountExpiryReconnectsViaAddAccountIsolatedWindow() async {
        // Arrange: main Chrome holds no tokens; account is added from isolated Chrome dir 1.
        let dir1 = URL(fileURLWithPath: "/tmp/myusage-iso-1-\(UUID().uuidString)")
        let dir2 = URL(fileURLWithPath: "/tmp/myusage-iso-2-\(UUID().uuidString)")
        let login1 = loginBody(sess: "sess-iso-1", orgs: [("org-iso1111", "Isolated Org")])
        let login2 = loginBody(sess: "sess-iso-2", orgs: [("org-iso1111", "Isolated Org")])
        let credits = creditsBody(totalAvailable: 75.0, remaining: 75.0, granted: 100.0)

        let fx = makeFixture(tokens: [], supportsIsolated: true) { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" {
                let auth = req.value(forHTTPHeaderField: "Authorization")
                return HTTPReply(status: 200, body: auth == "Bearer tok-iso-2" ? login2 : login1)
            }
            return req.url?.path == "/v1/dashboard/billing/credit_grants"
                ? HTTPReply(status: 200, body: credits)
                : HTTPReply(status: 200, body: Data("{}".utf8))
        }
        fx.storage.holdIsolated([OpenAIChromeToken(accessToken: "tok-iso-1", expiresAt: nil, profileName: "Default")], in: dir1)
        let initial = await fx.accounts.connectIsolated(in: dir1, now: moment)
        XCTAssertEqual(initial.result, .added(count: 1, overLimit: 0, unchecked: 0))

        // Session expires; main Chrome has no token -> silent recovery marks .signInEnded
        fx.storage.setStamp("empty:1")
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: login2) }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-iso-1" { return HTTPReply(status: 401) }
            return req.url?.path == "/v1/dashboard/billing/credit_grants"
                ? HTTPReply(status: 200, body: credits)
                : HTTPReply(status: 200, body: Data("{}".utf8))
        }
        let expiredRefresh = await fx.accounts.refresh(.scheduled, now: moment)
        XCTAssertEqual(expiredRefresh.snapshot.problems["org-iso1111"], .signInEnded)

        // Pressing Add Account sees main Chrome empty while account exists -> asks ProviderModel to launch isolated window!
        let press = await fx.accounts.connect(now: moment)
        XCTAssertTrue(press.launchIsolatedSignIn)

        // Isolated window dir 2 signs in -> renews & clears .signInEnded!
        fx.storage.holdIsolated([OpenAIChromeToken(accessToken: "tok-iso-2", expiresAt: nil, profileName: "Default")], in: dir2)
        let reconnected = await fx.accounts.connectIsolated(in: dir2, now: moment)

        // Assert
        XCTAssertEqual(reconnected.result, .renewed(count: 1, unchecked: 0))
        XCTAssertNil(reconnected.snapshot.problems["org-iso1111"])
    }

    // Value: protects=failed Keychain deletion keeps the account visible and returns RemovalOutcome(kept:) so the
    //   owner can retry removal, and forward-compatible persistence preserves unreadable future entries;
    //   fails_when=failed Keychain delete orphans the secret or update() wipes future-version entries;
    //   no_claim=none beyond protects
    func testFailedKeychainDeleteKeepsAccountAndPersistencePreservesUnreadableFutureEntries() async throws {
        // Arrange
        let tok = OpenAIChromeToken(accessToken: "tok-1", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-1", orgs: [("org-keep1111", "Keep")])
        let credits = creditsBody(totalAvailable: 12.0, remaining: 12.0, granted: 20.0)
        let fx = makeFixture(tokens: [tok]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        // Seed an unreadable future-version entry in openai-accounts-v1 before connecting.
        let futureEntry = Data(#"[{"id":"org-future999","unknownFutureRequired":true,"problem":{"futureCase":{}}}]"#.utf8)
        fx.defaults.set(futureEntry, forKey: OpenAIAccounts.listKey)

        // Act 1: Connect adds org-keep1111 while preserving org-future999 in raw UserDefaults JSON.
        _ = await fx.accounts.connect(now: moment)
        let rawAfterConnect = try XCTUnwrap(fx.defaults.data(forKey: OpenAIAccounts.listKey))
        XCTAssertTrue(String(data: rawAfterConnect, encoding: .utf8)?.contains("org-future999") == true)

        // Act 2: Keychain refuses delete -> account stays listed and reports kept event.
        fx.secrets.failDeletes(with: .failed(code: "keychain:delete:-25244"))
        let removal = await fx.accounts.remove("org-keep1111")

        // Assert
        XCTAssertEqual(removal.kept?.code, .unexpected)
        XCTAssertEqual(removal.kept?.detail, "error=keychain:delete:-25244")
        XCTAssertEqual(removal.snapshot.cards.map(\.id), ["org-keep1111"])
    }

    // Value: protects=recoveryIdle skips scanning Chrome Local Storage on scheduled refreshes when stamp is unchanged
    //   and no new account expired, while manual Refresh always scans; fails_when=scheduled polling re-reads Chrome
    //   LevelDB repeatedly on an unrecoverable expired account; no_claim=none beyond protects
    func testRecoveryIdleSkipsUnchangedChromeOnScheduledRefreshButScansOnManualRefresh() async {
        // Arrange
        let tok = OpenAIChromeToken(accessToken: "tok-1", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-1", orgs: [("org-idle1111", "Idle")])
        let credits = creditsBody(totalAvailable: 12.0, remaining: 12.0, granted: 20.0)
        let fx = makeFixture(tokens: [tok]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)

        fx.storage.hold([])
        fx.storage.setStamp("stamp-unchanged")
        fx.transport.answer { _ in HTTPReply(status: 401) }

        // Act 1: first scheduled refresh scans Chrome once and caches recoveryIdle.
        _ = await fx.accounts.refresh(.scheduled, now: moment)
        let readsAfterFirst = fx.storage.readCount

        // Act 2: second scheduled refresh with identical stamp skips Chrome completely.
        _ = await fx.accounts.refresh(.scheduled, now: moment)
        let readsAfterSecond = fx.storage.readCount

        // Act 3: manual Refresh forces a fresh Chrome scan.
        _ = await fx.accounts.refresh(.refresh, now: moment)
        let readsAfterManual = fx.storage.readCount

        // Assert
        XCTAssertEqual(readsAfterSecond, readsAfterFirst)
        XCTAssertEqual(readsAfterManual, readsAfterSecond + 1)
    }

    // Value: protects=transient subscription 503 during refresh preserves the existing Tier badge without flicker,
    //   while a valid 200 response with no tier/plan clears it cleanly; fails_when=a 503 on subscription blanks the
    //   card badge; no_claim=live OpenAI subscription responses (ScriptedSiteTransport seam)
    func testTransientSubscriptionErrorOnRefreshPreservesExistingTierBadge() async {
        // Arrange
        let tok = OpenAIChromeToken(accessToken: "tok-1", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-1", orgs: [("org-badge111", "Badge")])
        let credits = creditsBody(totalAvailable: 40.0, remaining: 40.0, granted: 100.0)
        let subTier4 = subscriptionBody(tier: "tier4")
        let fx = makeFixture(tokens: [tok]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            case "/v1/dashboard/billing/subscription": return HTTPReply(status: 200, body: subTier4)
            default: return HTTPReply(status: 404)
            }
        }
        let connected = await fx.accounts.connect(now: moment)
        XCTAssertEqual(connected.snapshot.cards.first?.badge, "Tier 4")

        // Act 1: subscription returns transient 503 during refresh -> Tier 4 badge stays.
        fx.transport.answer { req in
            req.url?.path == "/v1/dashboard/billing/credit_grants"
                ? HTTPReply(status: 200, body: credits)
                : HTTPReply(status: 503)
        }
        let after503 = await fx.accounts.refresh(.refresh, now: moment)

        // Act 2: subscription returns 200 with empty object -> badge legitimately clears to nil.
        fx.transport.answer { req in
            req.url?.path == "/v1/dashboard/billing/credit_grants"
                ? HTTPReply(status: 200, body: credits)
                : HTTPReply(status: 200, body: Data("{}".utf8))
        }
        let afterEmpty200 = await fx.accounts.refresh(.refresh, now: moment)

        // Assert
        XCTAssertEqual(after503.snapshot.cards.first?.badge, "Tier 4")
        XCTAssertNil(afterEmpty200.snapshot.cards.first?.badge)
    }

    // Value: protects=reconnecting a shared org with neither userID nor email clears the previous user's stored
    //   identity so the prior user's Chrome token cannot silently hijack recovery after session expiry;
    //   fails_when=keep() retains known?.userID/known?.email when replacement login carries no identity;
    //   seam=none; no_claim=live OpenAI API responses
    func testReconnectWithoutIdentityClearsPreviousUserIdentity() async throws {
        // Arrange: Alice connects org-shared1111 with userID + email, then Bob reconnects with neither.
        let tokAlice = OpenAIChromeToken(accessToken: "tok-alice", expiresAt: nil, profileName: "Default")
        let tokBob = OpenAIChromeToken(accessToken: "tok-bob", expiresAt: nil, profileName: "Profile 1")
        let loginAlice = loginBody(sess: "sess-alice", email: "alice@example.invalid", userID: "user-alice",
                                   orgs: [("org-shared1111", "SharedOrg")])
        let loginBobNoIdentity = loginBody(sess: "sess-bob-anon", email: nil, userID: nil,
                                           orgs: [("org-shared1111", "SharedOrg")])
        let credits = creditsBody(totalAvailable: 50.0, remaining: 50.0, granted: 100.0)
        let fx = makeFixture(tokens: [tokAlice]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: loginAlice)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        _ = await fx.accounts.connect(now: moment)

        // Act 1: Replacement session has neither userID nor email.
        fx.storage.hold([tokBob])
        fx.transport.answer { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: loginBobNoIdentity)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        let replaced = await fx.accounts.connect(now: moment)

        // Act 2: Replacement session expires while Chrome holds Alice's token -> Alice must NOT silently replace it.
        fx.storage.hold([tokAlice])
        fx.storage.setStamp("stamp-alice")
        fx.transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: loginAlice) }
            return HTTPReply(status: 401)
        }
        let afterExpiry = await fx.accounts.refresh(.scheduled, now: moment)
        let stored = try XCTUnwrap(try fx.secrets.load("openai:org-shared1111"))
        let savedSession = try JSONDecoder().decode(OpenAIUsage.Session.self, from: stored)

        // Assert
        XCTAssertEqual(replaced.snapshot.cards.first?.title, "SharedOrg")
        XCTAssertEqual(afterExpiry.snapshot.problems["org-shared1111"], .signInEnded)
        XCTAssertEqual(savedSession.sensitiveID, "sess-bob-anon")
    }

    // Value: protects=when billing rejects a freshly minted onboarding/login session during silent recovery,
    //   recovery backs off briefly instead of poisoning recoveryFailedTokens/recoveryIdle so a later scheduled
    //   refresh retries the same unchanged Chrome token and recovers; fails_when=fresh-session 401 permanently
    //   sticks the card in .signInEnded until manual intervention; seam=clock; no_claim=live OpenAI propagation lag
    func testSilentRecoveryRetriesFreshSessionRejectionAfterBackoffWithoutChromeChange() async throws {
        // Arrange: Injectable clock so we can advance past freshSessionRejectionBackoff.
        let currentTime = LockedTestValue(moment)
        let nowClock: @Sendable () -> Date = { currentTime.get() }

        let defaults = UserDefaults(suiteName: "OpenAIAccountsTests.\(UUID().uuidString)")!
        let secrets = MemorySecretStore()
        let tok = OpenAIChromeToken(accessToken: "tok-same", expiresAt: nil, profileName: "Default")
        let storage = ScriptedOpenAILocalStorageStore(tokens: [tok])
        storage.setStamp("stamp-static")
        let login1 = loginBody(sess: "sess-1", email: "owner@example.invalid", userID: "user-1",
                               orgs: [("org-retry1111", "RetryOrg")])
        let login2 = loginBody(sess: "sess-2", email: "owner@example.invalid", userID: "user-1",
                               orgs: [("org-retry1111", "RetryOrg")])
        let login3 = loginBody(sess: "sess-3", email: "owner@example.invalid", userID: "user-1",
                               orgs: [("org-retry1111", "RetryOrg")])
        let credits = creditsBody(totalAvailable: 60.0, remaining: 60.0, granted: 100.0)
        let transport = ScriptedSiteTransport { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login1)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }
        let accounts = OpenAIAccounts(defaults: defaults, secrets: secrets, localStorage: storage,
                                      transport: transport, clock: nowClock)
        _ = await accounts.connect(now: nowClock())

        // Act 1: Stored sess-1 expires; onboarding/login returns sess-2, but credit_grants rejects sess-2 (401).
        transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: login2) }
            return HTTPReply(status: 401)
        }
        let rejected = await accounts.refresh(.scheduled, now: nowClock())
        let loginsAfterReject = transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count

        // Act 2: 10s later (inside 60s backoff) with unchanged Chrome token & stamp -> skipped (0 new login calls).
        currentTime.set(moment.addingTimeInterval(10))
        _ = await accounts.refresh(.scheduled, now: nowClock())
        let loginsDuringBackoff = transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count

        // Act 3: 61s later (after backoff) with SAME unchanged Chrome token & stamp -> retries login and recovers!
        currentTime.set(moment.addingTimeInterval(61))
        transport.answer { req in
            if req.url?.path == "/v1/dashboard/onboarding/login" { return HTTPReply(status: 200, body: login3) }
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer sess-3" {
                return req.url?.path == "/v1/dashboard/billing/credit_grants"
                    ? HTTPReply(status: 200, body: credits)
                    : HTTPReply(status: 200, body: Data("{}".utf8))
            }
            return HTTPReply(status: 401)
        }
        let recovered = await accounts.refresh(.scheduled, now: nowClock())
        let loginsAfterRecovery = transport.paths.filter { $0 == "/v1/dashboard/onboarding/login" }.count

        // Assert
        XCTAssertEqual(rejected.snapshot.problems["org-retry1111"], .signInEnded)
        XCTAssertEqual(loginsDuringBackoff, loginsAfterReject)
        XCTAssertEqual(loginsAfterRecovery, loginsAfterReject + 1)
        XCTAssertTrue(recovered.snapshot.problems.isEmpty)
        XCTAssertEqual(recovered.snapshot.cards.first?.id, "org-retry1111")
    }

    // Value: protects=same-title organization cards whose stripped IDs share a 4-character prefix receive the shortest
    //   unique prefix so subtitles remain distinct in both shortID and "<name> · <shortID>" branches;
    //   fails_when=two orgs org-abcd1111 and org-abcd2222 collapse to identical "abcd" / "Personal · abcd" subtitles;
    //   seam=none; no_claim=visual layout width
    func testSameTitleOrganizationSubtitlesExtendPrefixPastFourCharsOnCollision() async {
        // Arrange: Two pairs of colliding org IDs under one email (same org name "Personal" + prefix-of-another).
        let tok = OpenAIChromeToken(accessToken: "tok-1", expiresAt: nil, profileName: "Default")
        let login = loginBody(sess: "sess-1", email: "owner@example.invalid", orgs: [
            ("org-abcd1111", "Personal"),
            ("org-abcd2222", "Personal"),
            ("org-wxyz", "owner@example.invalid"),
            ("org-wxyz9", "owner@example.invalid")
        ])
        let credits = creditsBody(totalAvailable: 10.0, remaining: 10.0, granted: 10.0)
        let fx = makeFixture(tokens: [tok]) { req in
            switch req.url?.path {
            case "/v1/dashboard/onboarding/login": return HTTPReply(status: 200, body: login)
            case "/v1/dashboard/billing/credit_grants": return HTTPReply(status: 200, body: credits)
            default: return HTTPReply(status: 200, body: Data("{}".utf8))
            }
        }

        // Act
        let outcome = await fx.accounts.connect(now: moment)
        let subtitles = Dictionary(uniqueKeysWithValues: outcome.snapshot.cards.map { ($0.id, $0.subtitle) })

        // Assert: Colliding prefixes extend to shortest unique length; non-colliding fallback uses full stripped ID.
        XCTAssertEqual(subtitles["org-abcd1111"], "Personal · abcd1")
        XCTAssertEqual(subtitles["org-abcd2222"], "Personal · abcd2")
        XCTAssertEqual(subtitles["org-wxyz"], "wxyz")
        XCTAssertEqual(subtitles["org-wxyz9"], "wxyz9")
    }
}
