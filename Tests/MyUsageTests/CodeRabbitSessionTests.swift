import XCTest
@testable import MyUsage

// MARK: - Procedure names

/// Path component of the first request of every read. The scripted transport files replies under it.
private let getSession = "session.getSession"
/// Path component of the second request of every read.
private let getUser = "session.getUser"
/// Path component of the usage history request, the only one that carries the organization header.
private let getHistory = "rateLimit.reviewCapacityUserHistory"

// MARK: - Fakes

/// A clock that only moves when a test (or the scripted transport) moves it.
///
/// It exists so that the 30-second read limit and the 429 wait can be tested without real waiting. Every test
/// passes `{ clock.now }` as the session's `now`; ``ScriptedTransport`` advances it to model a slow request.
private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date

    /// - Parameter start: The moment the clock shows until it is advanced.
    init(_ start: Date) { current = start }

    /// The moment the clock shows now.
    var now: Date { lock.withLock { current } }

    /// Moves the clock forward.
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

/// Stands in for the network: it answers each procedure from its own queue of scripted results and records
/// every request it was asked to send.
///
/// Used by every read test. It can also move the ``TestClock`` while a request is "on the wire" (for the
/// 30-second limit) and hold one reply until the test releases it (for overlapping reads, session rule 12).
private final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    /// One scripted answer to one request.
    enum Step {
        /// The reply arrives at once.
        case reply(HTTPReply)
        /// No reply arrives; `send` throws.
        case failure(Error)
        /// The request takes `seconds` on the test clock, then the reply arrives.
        case replyAfter(seconds: TimeInterval, HTTPReply)
        /// The reply arrives only after ``release()``.
        case held(HTTPReply)
    }

    /// What one request carried, reduced to what the tests assert.
    struct Sent: Equatable {
        let procedure: String
        let url: String
        let cookie: String?
        let organization: String?
        let timeout: TimeInterval
    }

    private let lock = NSLock()
    private let clock: TestClock
    private var steps: [String: [Step]]
    private var sent: [Sent] = []
    private var heldContinuation: CheckedContinuation<Void, Never>?
    private var released = false

    /// - Parameters:
    ///   - clock: The clock `replyAfter` steps advance.
    ///   - steps: Scripted results per procedure, consumed oldest first.
    init(clock: TestClock, _ steps: [String: [Step]] = [:]) {
        self.clock = clock
        self.steps = steps
    }

    /// Every request sent so far, oldest first.
    var requests: [Sent] { lock.withLock { sent } }

    /// Whether a ``Step/held(_:)`` reply is waiting for ``release()``.
    var isHolding: Bool { lock.withLock { heldContinuation != nil } }

    /// Lets the held reply arrive. A read that reaches the hold after this call does not wait either, so a test
    /// that stopped early cannot leave a read suspended.
    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            defer { heldContinuation = nil }
            released = true
            return heldContinuation
        }
        continuation?.resume()
    }

    func send(_ request: URLRequest, timeout: TimeInterval) async throws -> HTTPReply {
        let procedure = request.url?.lastPathComponent ?? ""
        let step: Step? = lock.withLock {
            sent.append(Sent(procedure: procedure, url: request.url?.absoluteString ?? "",
                             cookie: request.value(forHTTPHeaderField: "Cookie"),
                             organization: request.value(forHTTPHeaderField: CodeRabbitUsage.organizationHeader),
                             timeout: timeout))
            // An unscripted request is a test bug; it reaches the session as a transport error.
            guard var queue = steps[procedure], !queue.isEmpty else { return nil }
            let next = queue.removeFirst()
            steps[procedure] = queue
            return next
        }
        switch step {
        case nil:
            throw URLError(.resourceUnavailable)
        case .reply(let reply):
            return reply
        case .failure(let error):
            throw error
        case .replyAfter(let seconds, let reply):
            clock.advance(by: seconds)
            return reply
        case .held(let reply):
            await withCheckedContinuation { continuation in
                let alreadyReleased = lock.withLock { () -> Bool in
                    if released { return true }
                    heldContinuation = continuation
                    return false
                }
                if alreadyReleased { continuation.resume() }
            }
            return reply
        }
    }
}

/// Answers every request of a `URLSession` it is installed in, so a test of the real transport never reaches the
/// network, and records what it was asked for.
///
/// `URLSessionTransport(protocolClasses:)` puts it ahead of the system's protocols. The two tests of the real
/// transport's own guards use it: a request the guard let through would end here, inside the test process, and
/// fail the test by being counted.
private final class InterceptingProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var seen: [URLRequest] = []
    private static var status = 200
    private static var headers: [String: String] = [:]

    /// Every request that reached the protocol since the last ``answer(status:headers:)``.
    static var requests: [URLRequest] { lock.withLock { seen } }

    /// Forgets earlier requests and sets what every following request is answered with.
    static func answer(status: Int = 200, headers: [String: String] = [:]) {
        lock.withLock {
            seen = []
            self.status = status
            self.headers = headers
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let (status, headers) = Self.lock.withLock { () -> (Int, [String: String]) in
            Self.seen.append(request)
            return (Self.status, Self.headers)
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                             headerFields: headers) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        // A redirect is offered to the session's delegate first, as the system's HTTP protocol does.
        if (300..<400).contains(status), let location = headers["Location"], let target = URL(string: location) {
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// Stands in for Chrome's cookie store: it returns a scripted list of sessions or throws a scripted error.
///
/// Used by every test that reaches a read of Chrome's store. It records the `interactive` flag of every call
/// (only Use Chrome Sign-In may show a prompt), has a stamp the test can change (session rule 5) and counts
/// calls to ``removeLeftoverCopies()`` (session rule 10).
private final class ScriptedChromeStore: ChromeSessionStore, @unchecked Sendable {
    private let lock = NSLock()
    private let result: Result<[SessionCredential], ChromeStoreError>
    private let whileReading: (@Sendable () -> Void)?
    private var currentStamp: String?
    private var flags: [Bool] = []
    private var removals = 0
    /// What the next reads find before ``result``, oldest first.
    private var queued: [[SessionCredential]] = []

    /// A store that holds `sessions`, newest first, and reports `stamp`.
    ///
    /// - Parameter whileReading: Runs during each read, for example to move the clock while the owner sits at
    ///   the macOS prompt.
    init(_ sessions: [SessionCredential] = [], stamp: String? = nil, whileReading: (@Sendable () -> Void)? = nil) {
        result = .success(sessions)
        currentStamp = stamp
        self.whileReading = whileReading
    }

    /// A store whose every read throws `error`.
    init(failing error: ChromeStoreError) {
        result = .failure(error)
        whileReading = nil
    }

    /// A store whose reads find `reads` in turn, and the last of them after that, while its stamp stays `stamp`:
    /// a profile that could not be read at first is read later, and Chrome wrote none of its files in between.
    init(reads: [[SessionCredential]], stamp: String?) {
        result = .success(reads.last ?? [])
        queued = Array(reads.dropLast())
        currentStamp = stamp
        whileReading = nil
    }

    /// The `interactive` flag of every read of the store, oldest first.
    var interactiveFlags: [Bool] { lock.withLock { flags } }

    /// How many times leftover copies were removed.
    var leftoverRemovals: Int { lock.withLock { removals } }

    /// Models Chrome writing its cookie files.
    func setStamp(_ stamp: String?) { lock.withLock { currentStamp = stamp } }

    func sessions(interactive: Bool, now: Date) throws -> [SessionCredential] {
        let next: [SessionCredential]? = lock.withLock {
            flags.append(interactive)
            return queued.isEmpty ? nil : queued.removeFirst()
        }
        whileReading?()
        return try next ?? result.get()
    }

    func stamp() -> String? { lock.withLock { currentStamp } }

    func removeLeftoverCopies() { lock.withLock { removals += 1 } }
}

/// A vault that can fail on `load` or on `save`, and counts every call.
///
/// `MemorySessionVault` never fails, so the Keychain error paths (``VaultError/locked``, ``VaultError/failed(code:)``)
/// and the "nothing touched the vault" assertion use this one instead.
private final class ScriptedVault: SessionVault, @unchecked Sendable {
    private let lock = NSLock()
    private let loadError: VaultError?
    private let saveError: VaultError?
    private var credential: SessionCredential?
    private var counts = (loads: 0, saves: 0, deletes: 0)

    /// - Parameters:
    ///   - credential: What a successful `load` returns.
    ///   - loadError: When set, every `load` throws it.
    ///   - saveError: When set, every `save` throws it.
    init(_ credential: SessionCredential? = nil, loadError: VaultError? = nil, saveError: VaultError? = nil) {
        self.credential = credential
        self.loadError = loadError
        self.saveError = saveError
    }

    /// The number of `load`, `save` and `delete` calls so far, in that order.
    var calls: [Int] { lock.withLock { [counts.loads, counts.saves, counts.deletes] } }

    func load() throws -> SessionCredential? {
        try lock.withLock {
            counts.loads += 1
            if let loadError { throw loadError }
            return credential
        }
    }

    func save(_ credential: SessionCredential) throws {
        try lock.withLock {
            counts.saves += 1
            if let saveError { throw saveError }
            self.credential = credential
        }
    }

    func delete() throws {
        lock.withLock {
            counts.deletes += 1
            credential = nil
        }
    }
}

/// Collects the diagnostics of the replies, as the log would get them. Used by the tests of the log lines.
private final class ReplyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [CodeRabbitReplyDiagnostic] = []

    /// The lines the log gets: plain replies write none.
    var lines: [String] { lock.withLock { replies.filter { !$0.isPlain }.map(\.line) } }
    /// How many replies were seen, the plain ones included.
    var count: Int { lock.withLock { replies.count } }

    func record(_ reply: CodeRabbitReplyDiagnostic) { lock.withLock { replies.append(reply) } }
}

// MARK: - Tests

final class CodeRabbitSessionTests: XCTestCase {
    /// 2026-11-28T10:00:00Z, the moment every test clock starts at.
    private let start = Date(timeIntervalSince1970: 1_795_860_000)

    /// Parses a hard-coded ISO 8601 timestamp, with or without fractional seconds.
    private func instant(_ text: String) -> Date {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: text) { return date }
        parser.formatOptions = [.withInternetDateTime]
        return parser.date(from: text)!
    }

    /// Builds the session under test with fixed time zone, user agent and locale.
    ///
    /// Only the four seams and the clock vary between tests, so they stay visible at every call site.
    private func makeSession(defaults: UserDefaults, vault: SessionVault, chrome: ChromeSessionStore,
                             transport: HTTPTransport, clock: TestClock,
                             replies: ReplyRecorder = ReplyRecorder()) -> CodeRabbitSession {
        CodeRabbitSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport,
                          now: { clock.now }, timeZoneID: { "Asia/Tokyo" }, userAgent: "MyUsage/test",
                          locale: Locale(identifier: "en_US"), recordReply: { replies.record($0) })
    }

    /// A reply whose body is one of the fixtures in `Fixtures/`.
    private func fixtureReply(_ name: String, status: Int = 200, cookies: [ReplyCookie] = []) throws -> HTTPReply {
        HTTPReply(status: status, cookies: cookies, body: try fixtureData(name))
    }

    /// A `session.getUser` body in the fixture's envelope for an account or organization the fixture does not carry.
    private func userBody(providerUserID: String, userName: String, organizationID: String,
                          organizationName: String) -> Data {
        Data("""
        {"result":{"data":{"data":{"user":{"id":"user_inline","user_name":"\(userName)","provider":"github",\
        "provider_user_id":"\(providerUserID)"},"currentOrganization":{"id":"\(organizationID)",\
        "organization_name":"\(organizationName)","provider":"github"}},"isSuccess":true}}}
        """.utf8)
    }

    /// Thrown by ``waitUntil(_:file:line:)`` so that the test stops where its condition was not met.
    private struct ConditionNotMet: Error {}

    /// Polls a condition for up to two seconds, for the one test that has to wait for a read to reach the network.
    ///
    /// - Throws: ``ConditionNotMet`` after recording the failure, so the test does not go on without its premise.
    private func waitUntil(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<2000 where !condition() {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        guard condition() else {
            XCTFail("Condition not met within two seconds", file: file, line: line)
            throw ConditionNotMet()
        }
    }

    // MARK: Stored session

    func testThreeSuccessfulResponsesOnTheStoredSessionGiveAReadingForTheOwnerInLaststance() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let storedExpiry = instant("2026-11-30T10:00:00Z")
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored", expires: storedExpiry))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        guard case .ready(let reading, let account, let organization) = result.outcome else {
            return XCTFail("Expected a reading, got \(result.outcome)")
        }
        XCTAssertEqual(account, "github:1000001")
        XCTAssertEqual(organization, "laststance")
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 45, threshold: 50, percent: 90,
                                                observed: instant("2026-11-28T09:51:12.345Z"),
                                                observedText: "Nov 28, 2026 at 18:51"))
        XCTAssertEqual(result.status, SessionStatus(enrolled: true, owner: "github:1000001", signedInUntil: storedExpiry))
        XCTAssertEqual(transport.requests, [
            .init(procedure: getSession, url: "https://app.coderabbit.ai/trpc/session.getSession",
                  cookie: "cr-session=sess_fake_stored", organization: nil, timeout: 20),
            .init(procedure: getUser,
                  url: "https://app.coderabbit.ai/trpc/session.getUser?input=%7B%22currentOrgId%22%3A%22org_test_1%22%7D",
                  cookie: "cr-session=sess_fake_stored", organization: nil, timeout: 20),
            .init(procedure: getHistory,
                  url: "https://app.coderabbit.ai/trpc/rateLimit.reviewCapacityUserHistory?input="
                      + "%7B%22deferFindings%22%3Atrue%2C%22limit%22%3A500%2C%22timeZone%22%3A%22Asia%2FTokyo%22"
                      + "%2C%22username%22%3A%22octo-user%22%2C%22windowDays%22%3A7%7D",
                  cookie: "cr-session=sess_fake_stored", organization: "org_test_1", timeout: 20)
        ])
    }

    func testANewSessionCookieFromTheServerReplacesTheStoredCopyAndItsExpiryAndIsSentByTheNextRequests() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let renewed = ReplyCookie(name: "cr-session", value: "sess_fake_renewed", expires: instant("2026-12-01T10:00:00Z"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session", cookies: [renewed]))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_renewed",
                                                           expires: instant("2026-12-01T10:00:00Z")))
        XCTAssertEqual(result.status.signedInUntil, instant("2026-12-01T10:00:00Z"))
        XCTAssertEqual(transport.requests.map(\.cookie), ["cr-session=sess_fake_stored",
                                                          "cr-session=sess_fake_renewed",
                                                          "cr-session=sess_fake_renewed"])
    }

    func testASessionCookieWithoutAnExpiryLeavesTheStoredCopyUnchanged() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let storedExpiry = instant("2026-11-30T10:00:00Z")
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored", expires: storedExpiry))
        let clock = TestClock(start)
        let sessionOnly = ReplyCookie(name: "cr-session", value: "sess_fake_session_only", expires: nil)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session", cookies: [sessionOnly]))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_stored", expires: storedExpiry))
        XCTAssertEqual(result.status.signedInUntil, storedExpiry)
        XCTAssertEqual(transport.requests.map(\.cookie), ["cr-session=sess_fake_stored",
                                                          "cr-session=sess_fake_stored",
                                                          "cr-session=sess_fake_stored"])
    }

    // MARK: The log lines of replies

    // Value: protects=the log tells which request ended a sign-in, and with which codes; fails_when=a sign-in that
    //   ends early leaves only sign_in_expired behind; why_new=sign-ins ended after half an hour on 2026-12-01;
    //   seam=recordReply; no_claim=why CodeRabbit ends a sign-in
    func testTheReplyThatEndsASignInIsLoggedWithItsProcedureStatusAndCodes() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let refusal = Data(#"{"error":{"message":"SESSION_ROTATED","code":-32001,"data":{"code":"UNAUTHORIZED"}}}"#.utf8)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(HTTPReply(status: 401, body: refusal))]
        ])
        let replies = ReplyRecorder()
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore([]),
                                  transport: transport, clock: clock, replies: replies)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .signInExpired)
        XCTAssertEqual(replies.lines, [
            "provider=coderabbit reply=session.getUser status=401 code=UNAUTHORIZED message=SESSION_ROTATED cookie=kept"
        ])
    }

    // Value: protects=an ordinary read adds no line to the log; fails_when=every read writes three more lines;
    //   why_new=new log lines; seam=recordReply; no_claim=what a reply that is not plain writes
    func testAReadWithThreePlainRepliesLogsNoReply() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let replies = ReplyRecorder()
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock, replies: replies)

        // Act
        _ = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(replies.count, 3)
        XCTAssertEqual(replies.lines, [])
    }

    // Value: protects=no cookie value and no token reaches the log; fails_when=a log line quotes what a reply
    //   carried; why_new=new log lines; seam=recordReply; no_claim=what MyUsage does with such a cookie
    func testALoggedReplyNamesANewCookieAndNewTokensAndNeverTheirValues() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let sessionOnly = ReplyCookie(name: "cr-session", value: "sess_fake_session_only", expires: nil)
        let rotated = Data(#"{"result":{"data":{"data":{"currentOrgId":"org_test_1"},"isSuccess":true,"rotatedAccessToken":"token_fake"}}}"#.utf8)
        let words = Data(#"{"error":{"message":"No user octo-user","code":-32001,"data":{"code":"UNAUTHORIZED"}}}"#.utf8)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 200, cookies: [sessionOnly], body: rotated))],
            getUser: [.reply(HTTPReply(status: 401, body: words))]
        ])
        let replies = ReplyRecorder()
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore([]),
                                  transport: transport, clock: clock, replies: replies)

        // Act
        _ = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(replies.lines, [
            "provider=coderabbit reply=session.getSession status=200 cookie=renewed_without_end rotated=true",
            "provider=coderabbit reply=session.getUser status=401 code=UNAUTHORIZED cookie=kept"
        ])
    }

    func testACookieTheServerClearsWithAnEmptyValueEndsTheStoredSessionLikeA401() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let chrome = ScriptedChromeStore([])
        let clock = TestClock(start)
        let cleared = ReplyCookie(name: "cr-session", value: "", expires: instant("2026-12-01T10:00:00Z"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session", cookies: [cleared]))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .signInExpired)
        XCTAssertNil(try vault.load())
        XCTAssertEqual(chrome.interactiveFlags, [false])
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession])
    }

    func testACookieTheServerExpiresInThePastEndsTheStoredSessionLikeA401() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let chrome = ScriptedChromeStore([])
        let clock = TestClock(start)
        let expired = ReplyCookie(name: "cr-session", value: "deleted", expires: instant("1970-01-01T00:00:00Z"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session", cookies: [expired]))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .signInExpired)
        XCTAssertNil(try vault.load())
        XCTAssertEqual(chrome.interactiveFlags, [false])
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession])
    }

    func testARejectedStoredSessionIsReplacedByANewerOneFromChromeWithoutAPrompt() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let newerExpiry = instant("2026-12-01T09:00:00Z")
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_newer", expires: newerExpiry)])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("error_unauthorized", status: 401)),
                         .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        guard case .ready(_, let account, _) = result.outcome else {
            return XCTFail("Expected a reading, got \(result.outcome)")
        }
        XCTAssertEqual(account, "github:1000001")
        XCTAssertEqual(chrome.interactiveFlags, [false])
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_newer", expires: newerExpiry))
        XCTAssertEqual(result.status, SessionStatus(enrolled: true, owner: "github:1000001", signedInUntil: newerExpiry))
        XCTAssertEqual(transport.requests.map(\.cookie), ["cr-session=sess_fake_stored",
                                                          "cr-session=sess_fake_newer",
                                                          "cr-session=sess_fake_newer",
                                                          "cr-session=sess_fake_newer"])
    }

    func testARejectedStoredSessionWithNothingInChromeIsSignInExpiredAndForgetsTheStoredCopy() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let chrome = ScriptedChromeStore([])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("error_unauthorized", status: 401))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .signInExpired)
        XCTAssertEqual(result.status, SessionStatus(enrolled: true, owner: "github:1000001", signedInUntil: nil))
        XCTAssertNil(try vault.load())
        XCTAssertEqual(chrome.interactiveFlags, [false])
    }

    func testARedirectToTheSignInPageEndsTheStoredSessionLikeA401() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let chrome = ScriptedChromeStore([])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 302, headers: ["Location": "/login"]))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .signInExpired)
        XCTAssertNil(try vault.load())
        XCTAssertEqual(chrome.interactiveFlags, [false])
    }

    func testARedirectElsewhereIsUnavailableWithItsStatusAndKeepsTheStoredSession() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let vault = MemorySessionVault(stored)
        let chrome = ScriptedChromeStore([])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 302, headers: ["Location": "https://app.coderabbit.ai/dashboard"]))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .unavailable(status: "302", retryAfter: nil))
        XCTAssertEqual(try vault.load(), stored)
        XCTAssertEqual(chrome.interactiveFlags, [])
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession])
    }

    func testAForbiddenStatusIsUnavailableWith403() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 403))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .unavailable(status: "403", retryAfter: nil))
    }

    func testATRPCForbiddenCodeIsUnavailableWithTheCodeName() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let forbidden = Data("""
        {"error":{"message":"Forbidden","code":-32003,"data":{"code":"FORBIDDEN","httpStatus":403,"path":"session.getSession"}}}
        """.utf8)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 403, body: forbidden))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .unavailable(status: "FORBIDDEN", retryAfter: nil))
    }

    func testATooManyRequestsReplyWaitsForTheServersRetryAfter() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 429, headers: ["Retry-After": "120"]))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .unavailable(status: "429", retryAfter: instant("2026-11-28T10:02:00Z")))
    }

    func testARetryAfterLongerThanAnHourIsCappedAtOneHour() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 429, headers: ["Retry-After": "7200"]))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .unavailable(status: "429", retryAfter: instant("2026-11-28T11:00:00Z")))
    }

    func testATooManyRequestsReplyWithoutRetryAfterWaitsOneHour() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 429))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .unavailable(status: "429", retryAfter: instant("2026-11-28T11:00:00Z")))
    }

    func testDuringA429WaitScheduledPopoverAndWaitingReadsSendNothingAndReportTheSameWait() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let chrome = ScriptedChromeStore([])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 429, headers: ["Retry-After": "120"]))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)
        _ = await session.read(.scheduled)
        clock.advance(by: 60)

        // Act
        let scheduled = await session.read(.scheduled)
        let popover = await session.read(.popover)
        let waiting = await session.read(.waiting)

        // Assert
        let wait = UsageOutcome.unavailable(status: "429", retryAfter: instant("2026-11-28T10:02:00Z"))
        XCTAssertEqual(scheduled.outcome, wait)
        XCTAssertEqual(popover.outcome, wait)
        XCTAssertEqual(waiting.outcome, wait)
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(chrome.interactiveFlags, [])
    }

    func testRefreshDuringA429WaitIgnoresTheWaitAndSendsRequests() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 429, headers: ["Retry-After": "120"])),
                         .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)
        _ = await session.read(.scheduled)

        // Act
        let result = await session.read(.refresh)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getSession, getUser, getHistory])
    }

    func testAServerErrorIsUnavailableWith503() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 503))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .unavailable(status: "503", retryAfter: nil))
    }

    func testARequestThatNeverReachesTheServerIsOffline() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let vault = MemorySessionVault(stored)
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.failure(URLError(.notConnectedToInternet))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .offline)
        XCTAssertEqual(try vault.load(), stored)
    }

    func testAReadThatPassesThirtySecondsStopsBeforeTheNextRequestAndIsOffline() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.replyAfter(seconds: 31, try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .offline)
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession])
    }

    func testEachRequestGetsTwentySecondsOrWhatIsLeftOfTheThirtySecondReadBudget() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.replyAfter(seconds: 15, try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(transport.requests.map(\.timeout), [20, 15, 15])
    }

    func testTheSequenceStopsAtTheFirstFailureWithoutAskingWhoTheUserIs() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 503))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        _ = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession])
    }

    func testATRPCBadRequestIsAFormatChangeNamedBadRequest() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("error_bad_request", status: 400))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .formatChanged(rule: "bad_request"))
    }

    func testAnHTTP404IsAFormatChangeNamedNotFound() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(HTTPReply(status: 404))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .formatChanged(rule: "not_found"))
    }

    func testAHistoryThatBreaksAMappingRuleIsAFormatChangeNamingThatRule() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bad_band_label"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .formatChanged(rule: "band_label"))
    }

    // MARK: Reading Chrome's store

    func testOnlyUseChromeSignInMayShowAKeychainPromptWhenReadingChrome() async throws {
        // Arrange
        let expectations: [(trigger: ReadTrigger, interactive: Bool)] = [
            (.signIn, true), (.scheduled, false), (.popover, false), (.refresh, false), (.waiting, false)
        ]
        var observed: [ReadTrigger: [Bool]] = [:]

        // Act
        for (trigger, _) in expectations {
            let defaults = isolatedDefaults()
            defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
            defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
            let chrome = ScriptedChromeStore([])
            let clock = TestClock(start)
            let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                      transport: ScriptedTransport(clock: clock), clock: clock)
            _ = await session.read(trigger)
            observed[trigger] = chrome.interactiveFlags
        }

        // Assert
        for (trigger, interactive) in expectations {
            XCTAssertEqual(observed[trigger], [interactive], "trigger \(trigger)")
        }
    }

    func testUseChromeSignInThatFindsNothingStillEnrollsTheOwnerForSilentReads() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let chrome = ScriptedChromeStore([])
        let clock = TestClock(start)
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: ScriptedTransport(clock: clock), clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        XCTAssertEqual(result.outcome, .noSignIn)
        XCTAssertEqual(result.status, SessionStatus(enrolled: true, owner: nil, signedInUntil: nil))
        XCTAssertTrue(defaults.bool(forKey: CodeRabbitSession.enrollmentKey))
        XCTAssertEqual(chrome.interactiveFlags, [true])
    }

    func testASilentReadBeforeEnrollmentAsksForPermissionWithoutTouchingChromeTheVaultOrTheNetwork() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        let vault = ScriptedVault(SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z")))
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_in_chrome",
                                                            expires: instant("2026-12-01T09:00:00Z"))])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock)
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let outcomes = [await session.read(.scheduled).outcome, await session.read(.popover).outcome,
                        await session.read(.refresh).outcome, await session.read(.waiting).outcome]

        // Assert
        XCTAssertEqual(outcomes, [.permissionNeeded, .permissionNeeded, .permissionNeeded, .permissionNeeded])
        XCTAssertEqual(chrome.interactiveFlags, [])
        XCTAssertEqual(chrome.leftoverRemovals, 1, "only the launch duty")
        XCTAssertEqual(vault.calls, [0, 0, 0])
        XCTAssertEqual(transport.requests, [])
    }

    func testADeniedKeychainPromptIsPermissionNeededAndDoesNotEnroll() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let chrome = ScriptedChromeStore(failing: .permissionNeeded)
        let clock = TestClock(start)
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: ScriptedTransport(clock: clock), clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        XCTAssertEqual(result.outcome, .permissionNeeded)
        XCTAssertFalse(result.status.enrolled)
        XCTAssertFalse(defaults.bool(forKey: CodeRabbitSession.enrollmentKey))
    }

    func testChromeDataBlockedByMacOSIsNotReportedAsAMissingSignInAndDoesNotEnroll() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let chrome = ScriptedChromeStore(failing: .dataBlocked)
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock)
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        XCTAssertEqual(result.outcome, .chromeDataBlocked)
        XCTAssertFalse(result.status.enrolled)
        XCTAssertFalse(defaults.bool(forKey: CodeRabbitSession.enrollmentKey))
        XCTAssertEqual(transport.requests, [])
    }

    func testChromeDataBlockedByMacOSAfterTheStoredSignInEndedIsNotReportedAsAnEndedSignIn() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let chrome = ScriptedChromeStore(failing: .dataBlocked)
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("error_unauthorized", status: 401))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .chromeDataBlocked)
        XCTAssertEqual(result.status, SessionStatus(enrolled: true, owner: "github:1000001", signedInUntil: nil))
        XCTAssertEqual(chrome.interactiveFlags, [false])
    }

    func testAnUnreadableChromeStoreIsUnexpectedWithItsCode() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let chrome = ScriptedChromeStore(failing: .unreadable(code: "chrome:load_failed"))
        let clock = TestClock(start)
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: ScriptedTransport(clock: clock), clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        XCTAssertEqual(result.outcome, .unexpected(code: "chrome:load_failed"))
    }

    func testChromeSessionsAreValidatedInStoreOrderAndADuplicateValueOnlyOnce() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let first = SessionCredential(value: "sess_fake_first", expires: instant("2026-12-01T09:00:00Z"))
        let second = SessionCredential(value: "sess_fake_second", expires: instant("2026-12-01T08:00:00Z"))
        let chrome = ScriptedChromeStore([first, second, first])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session")), .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user")), .reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let vault = MemorySessionVault()
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getUser, getSession, getUser, getHistory])
        XCTAssertEqual(transport.requests.map(\.cookie), ["cr-session=sess_fake_first", "cr-session=sess_fake_first",
                                                          "cr-session=sess_fake_second", "cr-session=sess_fake_second",
                                                          "cr-session=sess_fake_first"])
        XCTAssertEqual(try vault.load(), first)
    }

    func testNothingUsableInChromeWithoutABoundOwnerIsNoSignIn() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let clock = TestClock(start)
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: ScriptedChromeStore([]),
                                  transport: ScriptedTransport(clock: clock), clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        XCTAssertEqual(result.outcome, .noSignIn)
    }

    func testNothingUsableInChromeWithABoundOwnerIsSignInExpired() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: ScriptedChromeStore([]),
                                  transport: ScriptedTransport(clock: clock), clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .signInExpired)
    }

    func testWaitingDoesNotReadChromeAgainUntilChromeWritesItsCookieFiles() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let chrome = ScriptedChromeStore([], stamp: "stamp-1")
        let clock = TestClock(start)
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: ScriptedTransport(clock: clock), clock: clock)

        // Act
        let first = await session.read(.waiting)
        let unchanged = await session.read(.waiting)
        let readsWhileUnchanged = chrome.interactiveFlags.count
        chrome.setStamp("stamp-2")
        let afterWrite = await session.read(.waiting)

        // Assert
        XCTAssertEqual([first.outcome, unchanged.outcome, afterWrite.outcome],
                       [.signInExpired, .signInExpired, .signInExpired])
        XCTAssertEqual(readsWhileUnchanged, 1)
        XCTAssertEqual(chrome.interactiveFlags, [false, false])
    }

    func testASessionRejectedDuringTheWaitIsNotRequestedAgainUntilRefresh() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_rejected",
                                                            expires: instant("2026-12-01T09:00:00Z"))],
                                         stamp: "stamp-1")
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("error_unauthorized", status: 401)),
                         .reply(try fixtureReply("error_unauthorized", status: 401))]
        ])
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: transport, clock: clock)

        // Act
        _ = await session.read(.waiting)
        chrome.setStamp("stamp-2")
        _ = await session.read(.waiting)
        let requestsDuringTheWait = transport.requests.count
        _ = await session.read(.refresh)

        // Assert
        XCTAssertEqual(requestsDuringTheWait, 1)
        XCTAssertEqual(chrome.interactiveFlags, [false, false, false])
        XCTAssertEqual(transport.requests.map(\.cookie), ["cr-session=sess_fake_rejected",
                                                          "cr-session=sess_fake_rejected"])
    }

    // MARK: Account rules

    func testAValidSessionOfAnotherAccountIsNotAcceptedWhenAnOwnerIsBound() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:2000002", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault()
        // The fixture user is github:1000001, which is not the bound owner.
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_other_account",
                                                            expires: instant("2026-12-01T09:00:00Z"))])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .differentAccount(.anotherAccount))
        XCTAssertNil(try vault.load())
        XCTAssertEqual(defaults.string(forKey: CodeRabbitSession.ownerKey), "github:2000002")
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getUser])
    }

    func testWithoutABoundOwnerTheOnlyAccountInChromeIsBoundAndItsSessionStored() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let vault = MemorySessionVault()
        let imported = SessionCredential(value: "sess_fake_imported", expires: instant("2026-12-01T09:00:00Z"))
        let chrome = ScriptedChromeStore([imported])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(defaults.string(forKey: CodeRabbitSession.ownerKey), "github:1000001")
        XCTAssertEqual(try vault.load(), imported)
        XCTAssertEqual(result.status, SessionStatus(enrolled: true, owner: "github:1000001",
                                                    signedInUntil: instant("2026-12-01T09:00:00Z")))
    }

    func testWithoutABoundOwnerSessionsOfTwoAccountsBindNoneAndStoreNothing() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let vault = MemorySessionVault()
        let chrome = ScriptedChromeStore([
            SessionCredential(value: "sess_fake_first_account", expires: instant("2026-12-01T09:00:00Z")),
            SessionCredential(value: "sess_fake_second_account", expires: instant("2026-12-01T08:00:00Z"))
        ])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session")), .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user")),
                      .reply(HTTPReply(status: 200, body: userBody(providerUserID: "2000002", userName: "other-user",
                                                                   organizationID: "org_test_1",
                                                                   organizationName: "laststance")))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        XCTAssertEqual(result.outcome, .differentAccount(.twoAccounts))
        XCTAssertNil(defaults.string(forKey: CodeRabbitSession.ownerKey))
        XCTAssertNil(try vault.load())
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getUser, getSession, getUser])
    }

    func testTheOrganizationNameIsComparedWithoutCase() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(HTTPReply(status: 200, body: userBody(providerUserID: "1000001", userName: "octo-user",
                                                                   organizationID: "org_test_1",
                                                                   organizationName: "LastStance")))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        guard case .ready(_, let account, let organization) = result.outcome else {
            return XCTFail("Expected a reading, got \(result.outcome)")
        }
        XCTAssertEqual(account, "github:1000001")
        XCTAssertEqual(organization, "LastStance")
    }

    func testAnOrganizationIdOtherThanTheSessionsCurrentOrganizationIsADifferentAccount() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)
        // session.json names org_test_1 as currentOrgId; the user reply says org_test_2.
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(HTTPReply(status: 200, body: userBody(providerUserID: "1000001", userName: "octo-user",
                                                                   organizationID: "org_test_2",
                                                                   organizationName: "laststance")))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .differentAccount(.anotherOrganization))
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getUser])
    }

    func testLaunchingWithoutABoundOwnerDeletesTheStoredSessionAndTheEnrollmentMark() throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let clock = TestClock(start)

        // Act
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore(),
                                  transport: ScriptedTransport(clock: clock), clock: clock)

        // Assert
        XCTAssertEqual(session.launchStatus, SessionStatus(enrolled: false, owner: nil, signedInUntil: nil))
        XCTAssertNil(try vault.load())
        XCTAssertNil(defaults.object(forKey: CodeRabbitSession.enrollmentKey))
    }

    // MARK: Leftover copies of Chrome's store

    func testLeftoverChromeCopiesAreRemovedAtLaunchAndBeforeEachReadOfChrome() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let chrome = ScriptedChromeStore([])
        let clock = TestClock(start)
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: ScriptedTransport(clock: clock), clock: clock)
        let atLaunch = chrome.leftoverRemovals

        // Act
        _ = await session.read(.scheduled)
        let afterFirstRead = chrome.leftoverRemovals
        _ = await session.read(.refresh)

        // Assert
        XCTAssertEqual(atLaunch, 1)
        XCTAssertEqual(afterFirstRead, 2)
        XCTAssertEqual(chrome.leftoverRemovals, 3)
        XCTAssertEqual(chrome.interactiveFlags.count, 2)
    }

    // Value: protects=copies older than a minute are removed, MyUsage's own and those named as SweetCookieKit
    //   named them, and nothing younger or unrelated is touched; fails_when=one prefix is forgotten or a running
    //   read's copy is removed; why_new=MyUsage names its copies itself now; seam=a temporary folder;
    //   no_claim=what other apps put in the temporary directory
    func testOnlyLeftoverCopyFoldersOlderThanAMinuteAreRemoved() throws {
        // Arrange
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("MyUsageTests-" + UUID().uuidString)
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let now = Date()
        let old = directory.appendingPathComponent("myusage-chrome-cookies-old")
        let young = directory.appendingPathComponent("myusage-chrome-cookies-young")
        let libraryOld = directory.appendingPathComponent("sweet-cookie-kit-chrome-cookies-old")
        let libraryYoung = directory.appendingPathComponent("sweet-cookie-kit-chrome-cookies-young")
        let unrelated = directory.appendingPathComponent("some-other-app-cache")
        for (folder, age) in [(old, 61.0), (young, 10.0), (libraryOld, 61.0), (libraryYoung, 10.0), (unrelated, 3600.0)] {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try manager.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: folder.path)
        }

        // Act
        ChromeCookieReader.removeLeftoverCopies(in: directory, now: now)

        // Assert
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: directory.path).sorted(),
                       ["myusage-chrome-cookies-young", "some-other-app-cache", "sweet-cookie-kit-chrome-cookies-young"])
    }

    // MARK: Vault errors

    func testALockedKeychainItemIsPermissionNeeded() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock)
        let session = makeSession(defaults: defaults, vault: ScriptedVault(loadError: .locked),
                                  chrome: ScriptedChromeStore(), transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .permissionNeeded)
        XCTAssertEqual(transport.requests, [])
    }

    func testAKeychainReadFailureIsUnexpectedWithItsCode() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let session = makeSession(defaults: defaults, vault: ScriptedVault(loadError: .failed(code: "keychain:-1")),
                                  chrome: ScriptedChromeStore(), transport: ScriptedTransport(clock: clock),
                                  clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .unexpected(code: "keychain:-1"))
    }

    func testAKeychainWriteFailureDuringAScanIsUnexpectedAndBindsNoOwner() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let vault = ScriptedVault(saveError: .failed(code: "keychain:-25299"))
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_imported",
                                                            expires: instant("2026-12-01T09:00:00Z"))])
        let clock = TestClock(start)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        XCTAssertEqual(result.outcome, .unexpected(code: "keychain:-25299"))
        XCTAssertNil(defaults.string(forKey: CodeRabbitSession.ownerKey))
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getUser])
    }

    // MARK: Session numbering (rule 12)

    func testAReadOverlappedByOneThatReplacedTheStoredSessionWritesNothingAndIsSuperseded() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                         expires: instant("2026-11-30T10:00:00Z")))
        let fromChrome = SessionCredential(value: "sess_fake_from_chrome", expires: instant("2026-12-01T09:00:00Z"))
        let chrome = ScriptedChromeStore([fromChrome])
        let clock = TestClock(start)
        let lateCookie = ReplyCookie(name: "cr-session", value: "sess_fake_late_renewal",
                                     expires: instant("2026-12-02T10:00:00Z"))
        let transport = ScriptedTransport(clock: clock, [
            // Read A's first request is held; read B gets the 401 and then validates the session from Chrome.
            getSession: [.held(try fixtureReply("session", cookies: [lateCookie])),
                         .reply(try fixtureReply("error_unauthorized", status: 401)),
                         .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user")), .reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)
        // If the test stops early, read A must not stay suspended at the hold.
        addTeardownBlock { transport.release() }
        let readA = Task { await session.read(.scheduled) }
        try await waitUntil { transport.isHolding }
        let readB = await session.read(.refresh)

        // Act
        transport.release()
        let resultA = await readA.value

        // Assert
        guard case .ready = readB.outcome else { return XCTFail("Expected read B to be ready, got \(readB.outcome)") }
        XCTAssertEqual(resultA.outcome, .superseded)
        XCTAssertEqual(try vault.load(), fromChrome)
        XCTAssertEqual(resultA.status.signedInUntil, instant("2026-12-01T09:00:00Z"))
    }

    // MARK: Session rule 8

    func testNoFailureOutcomeEverDescribesTheSessionCookie() async throws {
        // Arrange
        let renewed = ReplyCookie(name: "cr-session", value: "sess_fake_renewed", expires: instant("2026-12-01T10:00:00Z"))
        let forbidden = Data("""
        {"error":{"message":"Forbidden","code":-32003,"data":{"code":"FORBIDDEN","httpStatus":403,"path":"session.getSession"}}}
        """.utf8)
        let scripts: [[String: [ScriptedTransport.Step]]] = [
            [getSession: [.reply(try fixtureReply("error_unauthorized", status: 401))]],
            [getSession: [.reply(HTTPReply(status: 403, cookies: [renewed]))]],
            [getSession: [.reply(HTTPReply(status: 403, body: forbidden))]],
            [getSession: [.reply(HTTPReply(status: 429, headers: ["Retry-After": "120"], cookies: [renewed]))]],
            [getSession: [.reply(HTTPReply(status: 302, headers: ["Location": "/dashboard"]))]],
            [getSession: [.reply(HTTPReply(status: 503, cookies: [renewed]))]],
            [getSession: [.reply(HTTPReply(status: 404))]],
            [getSession: [.failure(URLError(.notConnectedToInternet))]],
            [getSession: [.reply(try fixtureReply("session"))],
             getUser: [.reply(try fixtureReply("user"))],
             getHistory: [.reply(try fixtureReply("history_bad_band_label"))]]
        ]
        var outcomes: [UsageOutcome] = []

        // Act
        for script in scripts {
            let defaults = isolatedDefaults()
            defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
            defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
            let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored",
                                                             expires: instant("2026-11-30T10:00:00Z")))
            let clock = TestClock(start)
            let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore([]),
                                      transport: ScriptedTransport(clock: clock, script), clock: clock)
            outcomes.append(await session.read(.scheduled).outcome)
        }
        let otherOwnerDefaults = isolatedDefaults()
        otherOwnerDefaults.set("github:2000002", forKey: CodeRabbitSession.ownerKey)
        otherOwnerDefaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let otherClock = TestClock(start)
        let otherAccount = makeSession(
            defaults: otherOwnerDefaults, vault: MemorySessionVault(),
            chrome: ScriptedChromeStore([SessionCredential(value: "sess_fake_other", expires: nil)]),
            transport: ScriptedTransport(clock: otherClock, [getSession: [.reply(try fixtureReply("session"))],
                                                             getUser: [.reply(try fixtureReply("user"))]]),
            clock: otherClock)
        outcomes.append(await otherAccount.read(.scheduled).outcome)
        let lockedClock = TestClock(start)
        let failingVault = makeSession(
            defaults: otherOwnerDefaults, vault: ScriptedVault(loadError: .failed(code: "keychain:-25300")),
            chrome: ScriptedChromeStore(), transport: ScriptedTransport(clock: lockedClock), clock: lockedClock)
        outcomes.append(await failingVault.read(.scheduled).outcome)

        // Assert
        XCTAssertEqual(outcomes, [
            .signInExpired,
            .unavailable(status: "403", retryAfter: nil),
            .unavailable(status: "FORBIDDEN", retryAfter: nil),
            .unavailable(status: "429", retryAfter: instant("2026-11-28T10:02:00Z")),
            .unavailable(status: "302", retryAfter: nil),
            .unavailable(status: "503", retryAfter: nil),
            .formatChanged(rule: "not_found"),
            .offline,
            .formatChanged(rule: "band_label"),
            .differentAccount(.anotherAccount),
            .unexpected(code: "keychain:-25300")
        ])
        for outcome in outcomes {
            XCTAssertFalse(String(describing: outcome).contains("sess_fake"), "\(outcome) names a session cookie")
        }
    }

    // MARK: Static helpers

    func testOnlyTheInstalledBundleGetsTheRealStores() {
        // Arrange
        let identifiers: [String?] = [nil, "com.apple.dt.xctest.tool", "io.laststance.MyUsage"]

        // Act
        let stores = identifiers.map { CodeRabbitSession.stores(forBundleIdentifier: $0) }

        // Assert
        XCTAssertEqual(stores, [.development, .development, .installed])
    }

    func testAResponsesSetCookieHeaderBecomesTheSessionCookieWithItsExpiry() throws {
        // Arrange
        let url = try XCTUnwrap(URL(string: "https://app.coderabbit.ai/trpc/session.getSession"))
        // Foundation caps an expiry more than 400 days ahead, so the date stays near; a past date is kept as sent.
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [
            "Set-Cookie": "cr-session=sess_fake_new; Expires=Tue, 01 Dec 2026 02:16:00 GMT; Path=/; HttpOnly; Secure"
        ]))

        // Act
        let reply = URLSessionTransport.reply(from: response, body: Data())

        // Assert
        XCTAssertEqual(reply.status, 200)
        XCTAssertEqual(reply.cookies, [ReplyCookie(name: "cr-session", value: "sess_fake_new",
                                                   expires: instant("2026-12-01T02:16:00Z"))])
    }

    func testARetryAfterInSecondsResumesThatManySecondsLater() {
        // Arrange
        let now = start

        // Act
        let date = CodeRabbitSession.retryDate("120", now: now)

        // Assert
        XCTAssertEqual(date, instant("2026-11-28T10:02:00Z"))
    }

    func testARetryAfterAsAnHTTPDateResumesAtThatDate() {
        // Arrange
        let now = start

        // Act
        let date = CodeRabbitSession.retryDate("Sat, 28 Nov 2026 10:30:00 GMT", now: now)

        // Assert
        XCTAssertEqual(date, instant("2026-11-28T10:30:00Z"))
    }

    func testARetryAfterInThePastResumesNow() {
        // Arrange
        let now = start

        // Act
        let date = CodeRabbitSession.retryDate("Sat, 28 Nov 2026 09:00:00 GMT", now: now)

        // Assert
        XCTAssertEqual(date, instant("2026-11-28T10:00:00Z"))
    }

    func testAnUnreadableRetryAfterWaitsOneHour() {
        // Arrange
        let now = start

        // Act
        let date = CodeRabbitSession.retryDate("soon", now: now)

        // Assert
        XCTAssertEqual(date, instant("2026-11-28T11:00:00Z"))
    }

    func testLoginAndSignInPathsAreSignInPages() {
        // Arrange
        let locations = ["/login", "https://app.coderabbit.ai/login?next=x", "/sign-in"]

        // Act
        let judged = locations.map(CodeRabbitSession.isSignInPath)

        // Assert
        XCTAssertEqual(judged, [true, true, true])
    }

    func testTheDashboardIsNotASignInPage() {
        // Arrange
        let location = "/dashboard"

        // Act
        let judged = CodeRabbitSession.isSignInPath(location)

        // Assert
        XCTAssertFalse(judged)
    }

    func testAPathThatOnlyContainsLoginInsideAComponentIsNotASignInPageBecauseWholeComponentsAreCompared() {
        // Arrange
        let location = "/blog/login-tips-x"

        // Act
        let judged = CodeRabbitSession.isSignInPath(location)

        // Assert
        XCTAssertFalse(judged)
    }

    // MARK: Found in review

    func testTheTimeTheOwnerSpendsAtTheKeychainPromptDoesNotCountAgainstTheReadLimit() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let clock = TestClock(start)
        let chrome = ScriptedChromeStore(
            [SessionCredential(value: "sess_fake_chrome", expires: instant("2026-11-30T10:00:00Z"))],
            whileReading: { clock.advance(by: 45) })
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getUser, getHistory])
        XCTAssertEqual(transport.requests.map(\.timeout), [20, 20, 20])
    }

    func testAStoredSessionWithAnotherOrganizationGivesWayToAChromeSessionThatPasses() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let expiry = instant("2026-11-30T10:00:00Z")
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored", expires: expiry))
        let clock = TestClock(start)
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_stored", expires: expiry),
                                          SessionCredential(value: "sess_fake_second_profile", expires: expiry)])
        let otherOrganization = HTTPReply(status: 200, body: userBody(
            providerUserID: "1000001", userName: "octo-user", organizationID: "org_test_1",
            organizationName: "another-organization"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session")), .reply(try fixtureReply("session"))],
            getUser: [.reply(otherOrganization), .reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.refresh)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_second_profile", expires: expiry))
        XCTAssertEqual(chrome.interactiveFlags, [false])
        XCTAssertEqual(transport.requests.map(\.cookie), [
            "cr-session=sess_fake_stored", "cr-session=sess_fake_stored",
            "cr-session=sess_fake_second_profile", "cr-session=sess_fake_second_profile",
            "cr-session=sess_fake_second_profile"
        ])
    }

    func testAStoredSessionWithAnotherOrganizationStaysStoredWhenChromeHoldsNoOtherSession() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let vault = MemorySessionVault(stored)
        let clock = TestClock(start)
        let otherOrganization = HTTPReply(status: 200, body: userBody(
            providerUserID: "1000001", userName: "octo-user", organizationID: "org_test_1",
            organizationName: "another-organization"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(otherOrganization)]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore([stored]),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.refresh)

        // Assert
        XCTAssertEqual(result.outcome, .differentAccount(.anotherOrganization))
        XCTAssertEqual(try vault.load(), stored)
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getUser])
    }

    func testAStoredSessionWithAnotherOrganizationIsADifferentAccountEvenWhenChromeCannotBeRead() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let vault = MemorySessionVault(stored)
        let clock = TestClock(start)
        let otherOrganization = HTTPReply(status: 200, body: userBody(
            providerUserID: "1000001", userName: "octo-user", organizationID: "org_test_1",
            organizationName: "another-organization"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(otherOrganization)]
        ])
        let session = makeSession(defaults: defaults, vault: vault,
                                  chrome: ScriptedChromeStore(failing: .permissionNeeded),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .differentAccount(.anotherOrganization))
        XCTAssertEqual(try vault.load(), stored)
    }

    func testAStoredSessionWithAnotherOrganizationStaysADifferentAccountWhenMacOSBlocksChromesData() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let vault = MemorySessionVault(stored)
        let clock = TestClock(start)
        let otherOrganization = HTTPReply(status: 200, body: userBody(
            providerUserID: "1000001", userName: "octo-user", organizationID: "org_test_1",
            organizationName: "another-organization"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(otherOrganization)]
        ])
        let session = makeSession(defaults: defaults, vault: vault,
                                  chrome: ScriptedChromeStore(failing: .dataBlocked),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert: the reading of another organization stays hidden, whatever kept Chrome from being read.
        XCTAssertEqual(result.outcome, .differentAccount(.anotherOrganization, chromeDataBlocked: true))
        XCTAssertEqual(try vault.load(), stored)
    }

    // MARK: The real transport's guards (an intercepting URL protocol answers; nothing reaches the network)

    // Value: protects=the session cookie is only ever sent as a GET over HTTPS to app.coderabbit.ai;
    //   fails_when=the host, scheme or method guard in URLSessionTransport.send is removed or loosened;
    //   why_new=every other test replaces the transport, so nothing exercised its own guard;
    //   seam=URLSessionTransport(protocolClasses:); no_claim=a real request to CodeRabbit
    func testTheRealTransportRefusesAnyRequestThatIsNotAGetToTheCodeRabbitHostOverHTTPS() async {
        // Arrange
        InterceptingProtocol.answer(status: 200)
        let transport = URLSessionTransport(protocolClasses: [InterceptingProtocol.self])
        var otherHost = URLRequest(url: URL(string: "https://example.invalid/trpc/session.getSession")!)
        otherHost.httpMethod = "GET"
        var plainHTTP = URLRequest(url: URL(string: "http://app.coderabbit.ai/trpc/session.getSession")!)
        plainHTTP.httpMethod = "GET"
        var post = URLRequest(url: URL(string: "https://app.coderabbit.ai/trpc/session.getSession")!)
        post.httpMethod = "POST"

        // Act
        var refusals: [URLError.Code] = []
        for request in [otherHost, plainHTTP, post] {
            do {
                _ = try await transport.send(request, timeout: 1)
                XCTFail("The transport sent \(request.httpMethod ?? "") \(request.url?.absoluteString ?? "")")
            } catch let error as URLError {
                refusals.append(error.code)
            } catch {
                XCTFail("Unexpected error \(error)")
            }
        }

        // Assert
        XCTAssertEqual(refusals, [.badURL, .badURL, .badURL])
        XCTAssertEqual(InterceptingProtocol.requests.count, 0)
    }

    // Value: protects=a redirect is never followed, so the Cookie header never travels to another URL;
    //   fails_when=URLSessionTransport loses its redirect delegate, or the delegate passes the new request on;
    //   why_new=the session tests only classify a 3xx reply the fake transport hands them;
    //   seam=URLSessionTransport(protocolClasses:); no_claim=a real redirect from CodeRabbit
    func testTheRealTransportDeliversARedirectAndSendsNothingToItsTarget() async throws {
        // Arrange
        InterceptingProtocol.answer(status: 302, headers: ["Location": "https://example.invalid/login"])
        let transport = URLSessionTransport(protocolClasses: [InterceptingProtocol.self])
        var request = URLRequest(url: URL(string: "https://app.coderabbit.ai/trpc/session.getSession")!)
        request.httpMethod = "GET"
        request.setValue("cr-session=sess_fake_redirect", forHTTPHeaderField: "Cookie")

        // Act
        let reply = try await transport.send(request, timeout: 5)

        // Assert
        XCTAssertEqual(reply.status, 302)
        XCTAssertEqual(InterceptingProtocol.requests.map { $0.url?.absoluteString },
                       ["https://app.coderabbit.ai/trpc/session.getSession"])
    }

    // MARK: A session the server rejects at the usage query

    // Value: protects=a session rejected at the usage query, after its identity passed, is forgotten and the read
    //   ends as sign-in expired; fails_when=forget is skipped or the outcome ignores the freshly bound owner;
    //   why_new=every other test answers the usage query with 200 or a format error; seam=none;
    //   no_claim=the live server's behaviour (scripted replies)
    func testASessionTheServerRejectsAtTheUsageQueryIsForgottenAndTheReadEndsSignInExpired() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let vault = ScriptedVault()
        let clock = TestClock(start)
        let chrome = ScriptedChromeStore(
            [SessionCredential(value: "sess_fake_chrome", expires: instant("2026-11-30T10:00:00Z"))])
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("error_unauthorized", status: 401))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.signIn)

        // Assert
        XCTAssertEqual(result.outcome, .signInExpired)
        XCTAssertEqual(result.status, SessionStatus(enrolled: true, owner: "github:1000001", signedInUntil: nil))
        XCTAssertNil(try vault.load())
        XCTAssertEqual(defaults.string(forKey: CodeRabbitSession.ownerKey), "github:1000001")
        XCTAssertEqual(transport.requests.map(\.procedure), [getSession, getUser, getHistory])
    }

    // Value: protects=a stored session rejected at the usage query is deleted and replaced by a newer one from
    //   Chrome in the same read; fails_when=a 401 at the usage query is treated as a plain failure;
    //   why_new=the stored-session tests reject the session at its first request only; seam=none;
    //   no_claim=the live server's behaviour (scripted replies)
    func testAStoredSessionRejectedAtTheUsageQueryIsReplacedByANewerOneFromChrome() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let expiry = instant("2026-11-30T10:00:00Z")
        let vault = MemorySessionVault(SessionCredential(value: "sess_fake_stored", expires: expiry))
        let clock = TestClock(start)
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_newer", expires: expiry)])
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session")), .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user")), .reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("error_unauthorized", status: 401)),
                         .reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        guard case .ready = result.outcome else { return XCTFail("Expected a reading, got \(result.outcome)") }
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_newer", expires: expiry))
        XCTAssertEqual(chrome.interactiveFlags, [false])
        XCTAssertEqual(transport.requests.map(\.cookie), [
            "cr-session=sess_fake_stored", "cr-session=sess_fake_stored", "cr-session=sess_fake_stored",
            "cr-session=sess_fake_newer", "cr-session=sess_fake_newer", "cr-session=sess_fake_newer"
        ])
    }

    // MARK: What a read already learned stands (review of the pull request)

    func testAStoredSessionWithAnotherOrganizationStaysADifferentAccountWhenAChromeSessionCannotBeChecked() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let vault = MemorySessionVault(stored)
        let clock = TestClock(start)
        let otherOrganization = HTTPReply(status: 200, body: userBody(
            providerUserID: "1000001", userName: "octo-user", organizationID: "org_test_1",
            organizationName: "another-organization"))
        let transport = ScriptedTransport(clock: clock, [
            // The stored session answers; the session from Chrome gets no answer.
            getSession: [.reply(try fixtureReply("session")), .failure(URLError(.notConnectedToInternet))],
            getUser: [.reply(otherOrganization)]
        ])
        let secondProfile = SessionCredential(value: "sess_fake_second_profile", expires: instant("2026-11-30T10:00:00Z"))
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore([secondProfile]),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .differentAccount(.anotherOrganization))
        XCTAssertEqual(try vault.load(), stored)
        XCTAssertEqual(transport.requests.map(\.cookie), [
            "cr-session=sess_fake_stored", "cr-session=sess_fake_stored", "cr-session=sess_fake_second_profile"
        ])
    }

    func testAnotherAccountSeenInChromeStandsWhenALaterSessionCannotBeChecked() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let expiry = instant("2026-11-30T10:00:00Z")
        let anotherAccount = HTTPReply(status: 200, body: userBody(
            providerUserID: "2000002", userName: "other-user", organizationID: "org_test_1",
            organizationName: "laststance"))
        let transport = ScriptedTransport(clock: clock, [
            // The first profile belongs to another account; the second profile gets no answer.
            getSession: [.reply(try fixtureReply("session")), .failure(URLError(.notConnectedToInternet))],
            getUser: [.reply(anotherAccount)]
        ])
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_other_account", expires: expiry),
                                          SessionCredential(value: "sess_fake_unanswered", expires: expiry)])
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .differentAccount(.anotherAccount))
        XCTAssertEqual(transport.requests.map(\.cookie), [
            "cr-session=sess_fake_other_account", "cr-session=sess_fake_other_account",
            "cr-session=sess_fake_unanswered"
        ])
    }

    // Value: protects=when Chrome holds another account's session and the owner's own session with another
    //   organization, the popover asks for laststance, the step that makes the owner's session pass;
    //   fails_when=another account is named instead; why_new=the mismatch kinds are new (#8); seam=none;
    //   no_claim=the live server's behaviour (scripted replies)
    func testTheOwnersSessionWithAnotherOrganizationIsNamedBeforeAnotherAccount() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let expiry = instant("2026-11-30T10:00:00Z")
        let anotherAccount = HTTPReply(status: 200, body: userBody(
            providerUserID: "2000002", userName: "other-user", organizationID: "org_test_1",
            organizationName: "laststance"))
        let ownerInAnotherOrganization = HTTPReply(status: 200, body: userBody(
            providerUserID: "1000001", userName: "octo-user", organizationID: "org_test_1",
            organizationName: "another-organization"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session")), .reply(try fixtureReply("session"))],
            getUser: [.reply(anotherAccount), .reply(ownerInAnotherOrganization)]
        ])
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_other_account", expires: expiry),
                                          SessionCredential(value: "sess_fake_owner_other_org", expires: expiry)])
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .differentAccount(.anotherOrganization))
    }

    // Value: protects=after another account was seen, a 429 on the next Chrome session keeps the different-account
    //   state, with its sentence and button, for the whole wait; fails_when=reads during the wait report the bare
    //   429, which the popover shows as "Couldn't read Personal Usage"; why_new=finding of the final review of #9
    //   (#8); seam=none; no_claim=the live server's behaviour (scripted replies)
    func testA429AfterAnotherAccountWasSeenKeepsTheDifferentAccountStateDuringItsWait() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let expiry = instant("2026-11-30T10:00:00Z")
        let anotherAccount = HTTPReply(status: 200, body: userBody(
            providerUserID: "2000002", userName: "other-user", organizationID: "org_test_1",
            organizationName: "laststance"))
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session")),
                         .reply(HTTPReply(status: 429, headers: ["Retry-After": "600"]))],
            getUser: [.reply(anotherAccount)]
        ])
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_other_account", expires: expiry),
                                          SessionCredential(value: "sess_fake_slowed_down", expires: expiry)])
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: transport, clock: clock)
        let first = await session.read(.scheduled)

        // Act
        clock.advance(by: 60)
        let duringTheWait = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(first.outcome, .differentAccount(.anotherAccount))
        XCTAssertEqual(duringTheWait.outcome, .differentAccount(.anotherAccount))
        XCTAssertEqual(transport.requests.count, 3)
    }

    // Value: protects=the wait after Sign In to CodeRabbit looks in Chrome again when its last look found only a
    //   session the server rejected, so a profile that could not be read then is read at a later step;
    //   fails_when=the wait skips Chrome until Chrome writes its files; why_new=finding of #8;
    //   seam=ScriptedChromeStore(reads:stamp:); no_claim=the real store's unreadable profile
    func testTheWaitLooksInChromeAgainWhenItsLastLookFoundOnlyARejectedSession() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let expiry = instant("2026-11-30T10:00:00Z")
        let rejected = SessionCredential(value: "sess_fake_rejected", expires: expiry)
        let readableLater = SessionCredential(value: "sess_fake_readable_later", expires: expiry)
        let chrome = ScriptedChromeStore(reads: [[rejected], [rejected, readableLater]], stamp: "stamp-1")
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("error_unauthorized", status: 401)),
                         .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: transport, clock: clock)
        let first = await session.read(.waiting)

        // Act
        let second = await session.read(.waiting)

        // Assert
        XCTAssertEqual(first.outcome, .signInExpired)
        guard case .ready = second.outcome else { return XCTFail("Expected a reading, got \(second.outcome)") }
        XCTAssertEqual(chrome.interactiveFlags, [false, false])
    }

    func testACookieTheServerReplacedAndThenRejectedIsNotSentAgainFromAnotherChromeProfile() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let expiry = instant("2026-11-30T10:00:00Z")
        let renewal = ReplyCookie(name: "cr-session", value: "sess_fake_renewed", expires: instant("2026-12-02T10:00:00Z"))
        let transport = ScriptedTransport(clock: clock, [
            // The server replaces the first profile's cookie, then rejects the replacement.
            getSession: [.reply(try fixtureReply("session", cookies: [renewal]))],
            getUser: [.reply(try fixtureReply("error_unauthorized", status: 401))]
        ])
        let chrome = ScriptedChromeStore([SessionCredential(value: "sess_fake_first_profile", expires: expiry),
                                          SessionCredential(value: "sess_fake_renewed", expires: expiry)])
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(), chrome: chrome,
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.scheduled)

        // Assert
        XCTAssertEqual(result.outcome, .signInExpired)
        XCTAssertEqual(transport.requests.map(\.cookie), [
            "cr-session=sess_fake_first_profile", "cr-session=sess_fake_renewed"
        ])
    }

    // MARK: Renew Sign-In… meets the wait (review of #38)

    // Value: protects=Renew Sign-In… takes only a session that ends later than the stored one, so an older session
    //   of the owner in another Chrome profile does not end the renewal with an earlier end; fails_when="Signed in
    //   until" moves earlier and the owner's real new sign-in is not waited for; why_new=found by the review of #38
    //   (#5); seam=none; no_claim=how CodeRabbit dates its sessions (scripted)
    func testARenewalCheckPassesOverAnOlderSessionOfTheOwnerInAnotherProfile() async throws {
        // Arrange: the stored session ends Dec 1, and another profile holds an older session of the owner.
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-12-01T10:00:00Z"))
        let older = SessionCredential(value: "sess_fake_older_profile", expires: instant("2026-11-29T10:00:00Z"))
        let vault = MemorySessionVault(stored)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: ScriptedChromeStore([stored, older]),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.renew)

        // Assert
        XCTAssertEqual(result.outcome, .noNewSession)
        XCTAssertEqual(result.status.signedInUntil, instant("2026-12-01T10:00:00Z"))
        XCTAssertEqual(try vault.load(), stored)
        XCTAssertEqual(transport.requests.count, 0)
    }

    // Value: protects=a renewal's checks look in Chrome again when the last one found a session the server
    //   rejected, as the wait after Sign In does, so a profile that could not be read then is read at a later check;
    //   fails_when=every later check skips Chrome until Chrome writes its files, and the renewal runs out;
    //   why_new=found by the review of #38 (#5, with the rule of #8); seam=ScriptedChromeStore(reads:stamp:);
    //   no_claim=the real store's unreadable profile
    func testARenewalLooksInChromeAgainWhenItsLastCheckFoundOnlyARejectedSession() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let rejected = SessionCredential(value: "sess_fake_rejected", expires: instant("2026-11-30T12:00:00Z"))
        let renewed = SessionCredential(value: "sess_fake_renewed", expires: instant("2026-12-01T10:00:00Z"))
        let chrome = ScriptedChromeStore(reads: [[rejected, stored], [renewed, rejected, stored]], stamp: "stamp-1")
        let vault = MemorySessionVault(stored)
        let transport = ScriptedTransport(clock: clock, [
            getSession: [.reply(try fixtureReply("error_unauthorized", status: 401)),
                         .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session = makeSession(defaults: defaults, vault: vault, chrome: chrome, transport: transport, clock: clock)
        let first = await session.read(.renew)

        // Act
        let second = await session.read(.renew)

        // Assert
        XCTAssertEqual(first.outcome, .noNewSession)
        guard case .ready = second.outcome else { return XCTFail("Expected a reading, got \(second.outcome)") }
        XCTAssertEqual(try vault.load(), renewed)
    }

    // Value: protects=a renewal's check that cannot read Chrome changes nothing, so the stored sign-in keeps reading
    //   and the next check looks again; fails_when=the section shows an unexpected error and the renewal ends while
    //   the owner signs out and in in Chrome; why_new=found by the review of #38 (#5); seam=none; no_claim=when the
    //   real store fails
    func testARenewalCheckThatCannotReadChromeKeepsTheStoredSignIn() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let vault = MemorySessionVault(stored)
        let transport = ScriptedTransport(clock: clock)
        let session = makeSession(defaults: defaults, vault: vault,
                                  chrome: ScriptedChromeStore(failing: .unreadable(code: "chrome:load_failed")),
                                  transport: transport, clock: clock)

        // Act
        let result = await session.read(.renew)

        // Assert
        XCTAssertEqual(result.outcome, .noNewSession)
        XCTAssertEqual(try vault.load(), stored)
        XCTAssertEqual(transport.requests.count, 0)
    }

    // Value: protects=a renewal's check that macOS would have to ask about still says permission is needed, so the
    //   owner learns why no new sign-in can be found; fails_when=the renewal waits two minutes in silence and ends
    //   with nothing changed; why_new=the boundary of the fix above (review of #38); seam=none; no_claim=the real
    //   Keychain
    func testARenewalCheckThatMacOSHasToAskAboutSaysPermissionIsNeeded() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock = TestClock(start)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let session = makeSession(defaults: defaults, vault: MemorySessionVault(stored),
                                  chrome: ScriptedChromeStore(failing: .permissionNeeded),
                                  transport: ScriptedTransport(clock: clock), clock: clock)

        // Act
        let result = await session.read(.renew)

        // Assert
        XCTAssertEqual(result.outcome, .permissionNeeded)
    }

    // MARK: Quiet-week 30-day base band lookup (#69)

    // Value: protects=a quiet 7-day history triggers a best-effort 30-day reviewCapacityUserHistory lookup that
    //   adopts the organization's actual 0-band rate, falls back to 10 reviews/hour (0 of 50) when the 30-day lookup
    //   fails, and never runs on an active week; fails_when=quiet weeks omit the 30-day lookup, fail the whole read on
    //   a 30-day error, or double-fetch on active weeks; why_new=CodeRabbit Refill rate on quiet weeks (#69);
    //   seam=ScriptedTransport; no_claim=live CodeRabbit tRPC
    func testQuietSevenDayHistoryFetchesThirtyDayBaseBandFallsBackOnErrorAndSkipsActiveWeeks() async throws {
        // Arrange 1: 7-day history has no activity; 30-day history carries a custom 0-99 band at 20 reviews/hour.
        let defaults1 = isolatedDefaults()
        defaults1.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults1.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock1 = TestClock(start)
        let stored = SessionCredential(value: "sess_fake_stored", expires: instant("2026-11-30T10:00:00Z"))
        let customThirtyDay = HTTPReply(status: 200, body: Data("""
        {"result":{"data":{"json":{
          "windowStart":"2026-10-29T09:51:12.345Z","windowEnd":"2026-11-28T09:51:12.345Z","bucketTimeZone":"Asia/Tokyo",
          "days":[],"events":[
            {"created_at":"2026-11-14T10:00:00.000Z","bucket_label":"50-99","reviews_per_hour":8,"rolling_seven_day_attempts":54},
            {"created_at":"2026-11-10T10:00:00.000Z","bucket_label":"0-99","reviews_per_hour":20,"rolling_seven_day_attempts":12}
          ],"transitions":[]
        }}}}
        """.utf8))
        let transport1 = ScriptedTransport(clock: clock1, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_no_activity")), .reply(customThirtyDay)]
        ])
        let session1 = makeSession(defaults: defaults1, vault: MemorySessionVault(stored),
                                   chrome: ScriptedChromeStore(), transport: transport1, clock: clock1)

        // Arrange 2: 7-day history has no activity; 30-day history fails with 429 -> still ready with 10/50 fallback
        // AND does not poison retryAfter for the next scheduled read.
        let defaults2 = isolatedDefaults()
        defaults2.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults2.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock2 = TestClock(start)
        let transport2 = ScriptedTransport(clock: clock2, [
            getSession: [.reply(try fixtureReply("session")), .reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user")), .reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_no_activity")),
                         .reply(HTTPReply(status: 429, headers: ["Retry-After": "120"])),
                         .reply(try fixtureReply("history_bounded"))]
        ])
        let session2 = makeSession(defaults: defaults2, vault: MemorySessionVault(stored),
                                   chrome: ScriptedChromeStore(), transport: transport2, clock: clock2)

        // Arrange 3: Active 7-day history -> sends only one history request (windowDays: 7).
        let defaults3 = isolatedDefaults()
        defaults3.set("github:1000001", forKey: CodeRabbitSession.ownerKey)
        defaults3.set(true, forKey: CodeRabbitSession.enrollmentKey)
        let clock3 = TestClock(start)
        let transport3 = ScriptedTransport(clock: clock3, [
            getSession: [.reply(try fixtureReply("session"))],
            getUser: [.reply(try fixtureReply("user"))],
            getHistory: [.reply(try fixtureReply("history_bounded"))]
        ])
        let session3 = makeSession(defaults: defaults3, vault: MemorySessionVault(stored),
                                   chrome: ScriptedChromeStore(), transport: transport3, clock: clock3)

        // Act
        let customQuiet = await session1.read(.scheduled)
        let fallbackQuiet = await session2.read(.scheduled)
        clock2.advance(by: 10)
        let followUpAfter429Lookback = await session2.read(.scheduled)
        let activeWeek = await session3.read(.scheduled)

        // Assert
        guard case .ready(let customReading, _, _) = customQuiet.outcome else {
            return XCTFail("Expected custom quiet reading, got \(customQuiet.outcome)")
        }
        guard case .ready(let fallbackReading, _, _) = fallbackQuiet.outcome else {
            return XCTFail("Expected fallback quiet reading, got \(fallbackQuiet.outcome)")
        }
        guard case .ready = followUpAfter429Lookback.outcome else {
            return XCTFail("Expected follow-up scheduled read not blocked by 429 lookback, got \(followUpAfter429Lookback.outcome)")
        }
        guard case .ready = activeWeek.outcome else {
            return XCTFail("Expected active reading, got \(activeWeek.outcome)")
        }
        XCTAssertEqual(customReading.refill, .quiet(CodeRabbitUsage.IdleBand(hourly: 20, threshold: 100)))
        XCTAssertEqual(transport1.requests.map(\.procedure), [getSession, getUser, getHistory, getHistory])
        XCTAssertTrue(transport1.requests[2].url.contains("windowDays%22%3A7"))
        XCTAssertTrue(transport1.requests[3].url.contains("windowDays%22%3A30"))
        XCTAssertEqual(fallbackReading.refill, .noActivity)
        XCTAssertEqual(transport3.requests.map(\.procedure), [getSession, getUser, getHistory])
    }
}
