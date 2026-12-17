import XCTest
@testable import MyUsage

/// Answers every request itself with a scripted status and body, so the transport tests never reach the network.
private final class CannedProtocol: URLProtocol {
    private static let lock = NSLock()
    private static var seen: [URLRequest] = []
    private static var body = Data()

    /// Every request that reached the protocol since the last ``answer(body:)``.
    static var requests: [URLRequest] { lock.withLock { seen } }

    /// Forgets earlier requests and sets the body every following request is answered with.
    static func answer(body: Data = Data("{}".utf8)) {
        lock.withLock {
            seen = []
            self.body = body
        }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let body = Self.lock.withLock { () -> Data in
            Self.seen.append(request)
            return Self.body
        }
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: [:]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// How the new providers get a sign-in from Chrome, keep it, and which requests they may send.
final class SiteAccessTests: XCTestCase {
    private static let moment = Date(timeIntervalSince1970: 1_796_000_000)
    private let now = SiteAccessTests.moment

    /// One fake cookie as the reader returns it; nothing in it resembles a real session.
    private static func record(_ name: String, value: String = "fake-value", domain: String, hostOnly: Bool = true,
                               path: String = "/", expiresIn: TimeInterval? = 3_600) -> ChromeCookie {
        ChromeCookie(domain: domain, scope: hostOnly ? .hostOnly : .domain, name: name, path: path, value: value,
                     expires: expiresIn.map { moment.addingTimeInterval($0) })
    }

    // MARK: Which cookies a request would carry

    // Value: protects=a cookie set for platform.claude.com or for claude.com as a domain cookie is sent, one of
    //   another host is not; fails_when=the scope rule is inverted; why_new=new reader; seam=none; no_claim=Chrome's own matching
    func testACookieOfTheHostOrOfAParentDomainIsSentAndOneOfAnotherHostIsNot() throws {
        // Arrange
        let records = [Self.record("host-cookie", value: "fake-host", domain: "platform.claude.com"),
                       Self.record("parent-cookie", value: "fake-parent", domain: "claude.com", hostOnly: false),
                       Self.record("other-host", value: "fake-other", domain: "claude.com", hostOnly: true),
                       Self.record("stranger", value: "fake-stranger", domain: "example.com", hostOnly: false)]

        // Act
        let session = try XCTUnwrap(ChromeSiteCookieStore.session(for: "platform.claude.com", required: nil, only: nil,
                                                                 records: records, now: now))

        // Assert
        XCTAssertEqual(session.cookies.map(\.name), ["host-cookie", "parent-cookie"])
        XCTAssertEqual(session.header(now: now), "host-cookie=fake-host; parent-cookie=fake-parent")
    }

    // Value: protects=an expired cookie, one without a value and one for another path are left out;
    //   fails_when=a path-restricted or dead cookie is replayed; why_new=new reader; seam=none; no_claim=Chrome's own matching
    func testAnExpiredAnEmptyAndAPathRestrictedCookieAreLeftOut() throws {
        // Arrange
        let records = [Self.record("live", value: "fake-live", domain: "muse.ai"),
                       Self.record("expired", domain: "muse.ai", expiresIn: -60),
                       Self.record("empty", value: "", domain: "muse.ai"),
                       Self.record("scoped", domain: "muse.ai", path: "/account")]

        // Act
        let session = try XCTUnwrap(ChromeSiteCookieStore.session(for: "muse.ai", required: nil, only: nil,
                                                                 records: records, now: now))

        // Assert
        XCTAssertEqual(session.cookies.map(\.name), ["live"])
    }

    // Value: protects=only sessionKey is kept for the Console and a profile without it gives no session;
    //   fails_when=other cookies ride along or a signed-out profile counts; why_new=new reader; seam=none; no_claim=the Console's real cookies
    func testOnlyTheNamedCookieIsKeptAndAProfileWithoutItGivesNoSession() {
        // Arrange
        let signedIn = [Self.record("sessionKey", value: "fake-session", domain: "platform.claude.com"),
                        Self.record("device-id", value: "fake-device", domain: "claude.com", hostOnly: false)]
        let signedOut = [Self.record("device-id", value: "fake-device", domain: "claude.com", hostOnly: false)]

        // Act
        let kept = ChromeSiteCookieStore.session(for: "platform.claude.com", required: "sessionKey",
                                                 only: ["sessionKey"], records: signedIn, now: now)
        let none = ChromeSiteCookieStore.session(for: "platform.claude.com", required: "sessionKey",
                                                 only: ["sessionKey"], records: signedOut, now: now)

        // Assert
        XCTAssertEqual(kept?.header(now: now), "sessionKey=fake-session")
        XCTAssertNil(none)
    }

    // Value: protects=of two cookies with one name the one set for the host itself is sent; fails_when=the
    //   parent domain's copy wins; why_new=new reader; seam=none; no_claim=Chrome's own ordering
    func testTheCookieOfTheHostItselfWinsOverTheParentDomainsCopy() {
        // Arrange
        let records = [Self.record("sessionKey", value: "fake-parent", domain: "claude.com", hostOnly: false),
                       Self.record("sessionKey", value: "fake-host", domain: "platform.claude.com")]

        // Act
        let session = ChromeSiteCookieStore.session(for: "platform.claude.com", required: nil, only: nil,
                                                    records: records, now: now)

        // Assert
        XCTAssertEqual(session?.header(now: now), "sessionKey=fake-host")
    }

    // Value: protects=a stored sign-in whose required cookie expired counts as signed out; fails_when=an
    //   expired cookie is still sent; why_new=sessions are stored with their expiries; seam=none; no_claim=the server's own expiry
    func testAStoredSignInWhoseRequiredCookieExpiredGivesNoHeader() {
        // Arrange
        let session = SiteCookieSession(cookies: [
            SiteCookie(name: "sessionKey", value: "fake-session", expires: now.addingTimeInterval(60)),
            SiteCookie(name: "extra", value: "fake-extra", expires: nil)
        ])

        // Act
        let before = session.header(now: now, requiring: "sessionKey")
        let after = session.header(now: now.addingTimeInterval(120), requiring: "sessionKey")

        // Assert
        XCTAssertEqual(before, "sessionKey=fake-session; extra=fake-extra")
        XCTAssertNil(after)
    }

    // Value: protects=a sign-in never prints its cookie values; fails_when=a value reaches a string
    //   interpolation or a dump; why_new=new credential type; seam=none; no_claim=other ways to read a struct
    func testASignInDescribesItselfWithoutItsCookieValues() {
        // Arrange
        let session = SiteCookieSession(cookies: [SiteCookie(name: "sessionKey", value: "fake-session", expires: nil)])

        // Act
        let texts = ["\(session)", String(reflecting: session), "\(session.cookies[0])", String(reflecting: session.cookies)]

        // Assert
        XCTAssertEqual(texts[0], "SiteCookieSession(<redacted>)")
        XCTAssertFalse(texts.joined().contains("fake-session"))
    }

    // Value: protects=cookies are looked up under the host and its parent domain only; fails_when=the bare
    //   top-level domain or an unrelated name is queried; why_new=new reader; seam=none; no_claim=public-suffix rules
    func testCookiesAreLookedUpUnderTheHostAndItsParentDomains() {
        // Arrange
        let hosts = ["platform.claude.com", "muse.ai"]

        // Act
        let domains = hosts.map { ChromeSiteCookieStore.domains(for: $0) }

        // Assert
        XCTAssertEqual(domains, [["platform.claude.com", "claude.com"], ["muse.ai"]])
    }

    // MARK: Reading Chrome

    private let password = "fake-safe-storage-password"

    /// The Console's and Muse's store over a fake Chrome.
    private func store(_ chrome: FakeChrome, access: (@Sendable () -> ChromeDataAccess)? = nil) -> ChromeSiteCookieStore {
        ChromeSiteCookieStore(reader: chrome.reader(access: access))
    }

    // Value: protects=two Chrome profiles signed in to two accounts give two sign-ins in profile order, with one
    //   prompt and one key for both; fails_when=only the first profile is read, or the key is read per profile;
    //   why_new=own reader; seam=ChromeSiteCookieStore over a fake Chrome; no_claim=real Chrome profiles
    func testTwoChromeProfilesGiveTwoSignInsInProfileOrder() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        for profile in ["Default", "Profile 1"] {
            try chrome.setCookie(profile: profile, hostKey: "platform.claude.com", name: "sessionKey",
                                 value: "fake-\(profile)", expires: now.addingTimeInterval(3_600),
                                 encryptedWith: password)
        }

        // Act
        let sessions = try await store(chrome).sessions(host: "platform.claude.com", required: "sessionKey",
                                                        only: ["sessionKey"], interactive: true, now: now)

        // Assert
        XCTAssertEqual(sessions.map { $0.header(now: now) }, ["sessionKey=fake-Default", "sessionKey=fake-Profile 1"])
        XCTAssertEqual(chrome.keychain.requests, [true, false])
    }

    // Value: protects=a read without a press never lets macOS show its prompt; fails_when=a silent read raises
    //   the Keychain prompt; why_new=own reader; seam=the fake Keychain; no_claim=the real Keychain
    func testAReadThatIsNotAPressNeverLetsMacOSShowItsPrompt() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: "muse.ai", name: "hatch_sess", value: "fake-muse",
                             expires: now.addingTimeInterval(3_600), encryptedWith: password)

        // Act
        let sessions = try await store(chrome).sessions(host: "muse.ai", required: nil, only: nil, interactive: false,
                                                        now: now)

        // Assert
        XCTAssertEqual(sessions.map { $0.header(now: now) }, ["hatch_sess=fake-muse"])
        XCTAssertEqual(chrome.keychain.requests, [false])
    }

    // Value: protects=a data folder macOS keeps from the app reads as blocked, not as "no sign-in", and the key
    //   is not asked for; fails_when=the block ends as noSignIn; why_new=own reader; seam=the access check;
    //   no_claim=macOS 27 itself
    func testChromeDataThatMacOSBlocksIsReportedAsBlockedWithoutAskingForTheKey() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        var thrown: Error?

        // Act
        do {
            _ = try await store(chrome, access: { .blocked }).sessions(host: "muse.ai", required: nil, only: nil,
                                                                       interactive: true, now: now)
        } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .dataBlocked)
        XCTAssertEqual(chrome.keychain.requests, [])
    }

    // Value: protects=a Chrome without profiles gives no sign-in and a folder that cannot be listed gives its
    //   own code; fails_when=the two are mixed up; why_new=own reader; seam=the access check;
    //   no_claim=the file system
    func testAChromeWithoutProfilesGivesNoSignInAndAnUnlistableFolderItsOwnCode() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)

        // Act
        let none = try await store(chrome, access: { .open }).sessions(host: "muse.ai", required: nil, only: nil,
                                                                       interactive: true, now: now)
        var thrown: Error?
        do {
            _ = try await store(chrome, access: { .failed }).sessions(host: "muse.ai", required: nil, only: nil,
                                                                      interactive: true, now: now)
        } catch { thrown = error }

        // Assert
        XCTAssertEqual(none, [])
        XCTAssertEqual(thrown as? ChromeStoreError, .unreadable(code: "chrome:folder_unreadable"))
    }

    // Value: protects=a key that macOS did not release reads as permission needed; fails_when=it ends as an
    //   unexpected error or as no sign-in; why_new=own reader; seam=the fake Keychain; no_claim=the real Keychain
    func testAKeyThatMacOSDidNotReleaseIsReportedAsPermissionNeeded() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        chrome.keychain.answerSilentRead(with: errSecAuthFailed)
        try chrome.setCookie(hostKey: "muse.ai", name: "hatch_sess", value: "fake-muse",
                             expires: now.addingTimeInterval(3_600), encryptedWith: password)
        var thrown: Error?

        // Act
        do {
            _ = try await store(chrome).sessions(host: "muse.ai", required: nil, only: nil, interactive: false, now: now)
        } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .permissionNeeded)
    }

    // Value: protects=one unreadable profile does not hide the sign-in of another; fails_when=the first
    //   failure ends the read; why_new=own reader; seam=a fake Chrome with a broken file; no_claim=real disk errors
    func testAnUnreadableProfileDoesNotHideTheSignInOfAnother() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.breakDatabase("Default")
        try chrome.setCookie(profile: "Profile 1", hostKey: "muse.ai", name: "hatch_sess", value: "fake-muse",
                             expires: now.addingTimeInterval(3_600), encryptedWith: password)

        // Act
        let sessions = try await store(chrome).sessions(host: "muse.ai", required: nil, only: nil, interactive: false,
                                                        now: now)

        // Assert
        XCTAssertEqual(sessions.map { $0.header(now: now) }, ["hatch_sess=fake-muse"])
    }

    // Value: protects=a Chrome whose every profile fails to load reports that the store could not be read;
    //   fails_when=an empty list comes back and the press says "no sign-in was found"; why_new=the test above
    //   has one broken profile beside a working one; seam=a fake Chrome with broken files; no_claim=real disk errors
    func testAChromeWhoseEveryProfileFailsToLoadIsUnreadableAndNotSignedOut() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.breakDatabase("Default")
        try chrome.breakDatabase("Profile 1")
        var thrown: Error?

        // Act
        do {
            _ = try await store(chrome).sessions(host: "muse.ai", required: nil, only: nil, interactive: false, now: now)
        } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .unreadable(code: "chrome:load_failed"))
    }

    // Value: protects=a Console sign-in Chrome holds that the key of the press cannot decrypt ends as chrome:decrypt,
    //   not as "no sign-in was found"; fails_when=undecryptable cookies are skipped in silence; why_new=issue #6;
    //   seam=a fake Chrome whose cookie was encrypted with another password; no_claim=why a real key differs
    func testAConsoleSignInTheKeyCannotDecryptIsChromeDecryptAndNotAMissingSignIn() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: "platform.claude.com", name: "sessionKey", value: "fake-session",
                             expires: now.addingTimeInterval(3_600), encryptedWith: "fake-earlier-password")
        var thrown: Error?

        // Act
        do {
            _ = try await store(chrome).sessions(host: "platform.claude.com", required: "sessionKey",
                                                 only: ["sessionKey"], interactive: true, now: now)
        } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .unreadable(code: "chrome:decrypt"))
    }

    // Value: protects=an undecryptable cookie the Console does not use does not turn "no sign-in" into a decrypt
    //   problem; fails_when=any cookie of the domain that does not decrypt is reported; why_new=new chrome:decrypt
    //   rule; seam=a fake Chrome; no_claim=the Console's real cookies
    func testAnUndecryptableCookieTheConsoleDoesNotUseLeavesNoSignIn() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: ".claude.com", name: "device-id", value: "fake-device",
                             expires: now.addingTimeInterval(3_600), encryptedWith: "fake-earlier-password")

        // Act
        let sessions = try await store(chrome).sessions(host: "platform.claude.com", required: "sessionKey",
                                                        only: ["sessionKey"], interactive: true, now: now)

        // Assert
        XCTAssertEqual(sessions, [])
    }

    // Value: protects=a profile that appears while the prompt of Add Account is open is read at that press;
    //   fails_when=the press reads the profiles it found before the prompt; why_new=issue #8; seam=the fake
    //   Keychain lets the profile appear while it answers; no_claim=how long a real owner takes
    func testAProfileThatAppearsWhileThePromptIsOpenIsReadAtThatPress() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.database("Default")
        let expires = now.addingTimeInterval(3_600)
        let password = self.password
        chrome.keychain.whileAnswering { interactive in
            guard interactive else { return }
            try? chrome.setCookie(profile: "Profile 1", hostKey: "platform.claude.com", name: "sessionKey",
                                  value: "fake-new-profile", expires: expires, encryptedWith: password)
        }

        // Act
        let sessions = try await store(chrome).sessions(host: "platform.claude.com", required: "sessionKey",
                                                        only: ["sessionKey"], interactive: true, now: now)

        // Assert
        XCTAssertEqual(sessions.map { $0.header(now: now) }, ["sessionKey=fake-new-profile"])
    }

    // Value: protects=the prompt of Add Account and Connect Muse is asked for on the reader's own queue, so no
    //   thread of the concurrency pool waits while it is open; fails_when=the read runs on the provider actor's
    //   thread; why_new=issue #8; seam=the fake Keychain records its queue; no_claim=the real dialog
    func testThePromptIsAskedForOnTheReadersOwnQueueAndNotOnTheConcurrencyPool() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.database("Default")

        // Act
        _ = try await store(chrome).sessions(host: "muse.ai", required: nil, only: nil, interactive: true, now: now)

        // Assert
        XCTAssertEqual(chrome.keychain.queueLabels, ["io.laststance.MyUsage.chrome-cookies"])
    }

    // MARK: Which requests may leave the app

    // Value: protects=the Console's transport sends only GET to platform.claude.com over HTTPS; fails_when=a
    //   POST, another host or plain HTTP gets out; why_new=new allow-list; seam=none; no_claim=the real network (URL protocol stand-in)
    func testTheConsoleTransportSendsOnlyGetRequestsToItsHostOverHTTPS() async throws {
        // Arrange
        CannedProtocol.answer()
        let transport = URLSessionTransport(protocolClasses: [CannedProtocol.self],
                                            allowing: [.init(host: "platform.claude.com", methods: ["GET"])])
        var post = URLRequest(url: try XCTUnwrap(URL(string: "https://platform.claude.com/api/organizations")))
        post.httpMethod = "POST"
        let refused = [post,
                       URLRequest(url: try XCTUnwrap(URL(string: "https://app.coderabbit.ai/trpc/session.getSession"))),
                       URLRequest(url: try XCTUnwrap(URL(string: "http://platform.claude.com/api/organizations")))]

        // Act
        let allowed = try await transport.send(
            URLRequest(url: try XCTUnwrap(URL(string: "https://platform.claude.com/api/organizations"))), timeout: 5)
        var refusals: [URLError.Code] = []
        for request in refused {
            do { _ = try await transport.send(request, timeout: 5) }
            catch let error as URLError { refusals.append(error.code) }
        }

        // Assert
        XCTAssertEqual(allowed.status, 200)
        XCTAssertEqual(refusals, [.badURL, .badURL, .badURL])
        XCTAssertEqual(CannedProtocol.requests.count, 1)
    }

    // Value: protects=Muse's transport may post to muse.ai and nowhere else; fails_when=the subscription
    //   request is refused or another host is reachable; why_new=new allow-list; seam=none; no_claim=the real network (URL protocol stand-in)
    func testTheMuseTransportMayPostToMuseAndReachesNoOtherHost() async throws {
        // Arrange
        CannedProtocol.answer()
        let transport = URLSessionTransport(protocolClasses: [CannedProtocol.self],
                                            allowing: [.init(host: "muse.ai", methods: ["GET", "POST"])])
        var post = URLRequest(url: try XCTUnwrap(URL(string: "https://muse.ai/")))
        post.httpMethod = "POST"
        var elsewhere = URLRequest(url: try XCTUnwrap(URL(string: "https://auth.muse.ai/login")))
        elsewhere.httpMethod = "POST"

        // Act
        let allowed = try await transport.send(post, timeout: 5)
        var refusal: URLError.Code?
        do { _ = try await transport.send(elsewhere, timeout: 5) }
        catch let error as URLError { refusal = error.code }

        // Assert
        XCTAssertEqual(allowed.status, 200)
        XCTAssertEqual(refusal, .badURL)
        XCTAssertEqual(CannedProtocol.requests.count, 1)
    }

    // Value: protects=a body longer than the caller's limit is cut off and refused; fails_when=an oversized
    //   script file is read whole into memory; why_new=new byte limit; seam=none; no_claim=real downloads (URL protocol stand-in)
    func testABodyLongerThanTheLimitIsRefusedAndAShorterOneIsRead() async throws {
        // Arrange
        CannedProtocol.answer(body: Data(repeating: 0x61, count: 10))
        let transport = URLSessionTransport(protocolClasses: [CannedProtocol.self],
                                            allowing: [.init(host: "muse.ai", methods: ["GET"])])
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://muse.ai/_next/static/chunks/fake.js")))

        // Act
        let within = try await transport.send(request, timeout: 5, maxBytes: 10)
        var refusal: Error?
        do { _ = try await transport.send(request, timeout: 5, maxBytes: 9) }
        catch { refusal = error }

        // Assert
        XCTAssertEqual(within.body.count, 10)
        XCTAssertEqual(refusal as? TransportError, .tooLarge)
    }

    // Value: protects=a reply that grows without end is refused at 8 MB also when the caller sets no limit, as for
    //   CodeRabbit's and the Console's requests; fails_when=a request without its own limit reads any size into
    //   memory; why_new=issue #8; seam=none; no_claim=real downloads (URL protocol stand-in)
    func testAReplyLongerThanEightMegabytesIsRefusedWithoutACallerLimit() async throws {
        // Arrange
        let transport = URLSessionTransport(protocolClasses: [CannedProtocol.self],
                                            allowing: [.init(host: "platform.claude.com", methods: ["GET"])])
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://platform.claude.com/api/fake")))

        // Act
        CannedProtocol.answer(body: Data(repeating: 0x61, count: 8 * 1024 * 1024))
        let atTheLimit = try await transport.send(request, timeout: 30)
        CannedProtocol.answer(body: Data(repeating: 0x61, count: 8 * 1024 * 1024 + 1))
        var refusal: Error?
        do { _ = try await transport.send(request, timeout: 30) }
        catch { refusal = error }

        // Assert
        XCTAssertEqual(atTheLimit.body.count, 8_388_608)
        XCTAssertEqual(refusal as? TransportError, .tooLarge)
    }

    // Value: protects=a caller-supplied maxBytes above the 8 MB default (such as Vercel's 64 MB FOCUS stream) reads
    //   a >8 MB response smoothly via chunked streaming while still refusing bodies past its own limit;
    //   fails_when=URLSessionTransport clamps every request to 8 MB or drops chunks; why_new=chunked transport;
    //   seam=none; no_claim=real downloads (URL protocol stand-in)
    func testCallerMaxBytesAboveDefaultStreamsMoreThanEightMegabytesAndEnforcesItsOwnCap() async throws {
        // Arrange
        let transport = URLSessionTransport(protocolClasses: [CannedProtocol.self], allowing: VercelUsage.rules)
        let request = URLRequest(url: try XCTUnwrap(URL(string: "https://api.vercel.com/v1/billing/charges")))
        let nineMegabytes = 9 * 1024 * 1024

        // Act
        CannedProtocol.answer(body: Data(repeating: 0x6A, count: nineMegabytes))
        let allowed = try await transport.send(request, timeout: 30, maxBytes: 10 * 1024 * 1024)
        var refusal: Error?
        do { _ = try await transport.send(request, timeout: 30, maxBytes: nineMegabytes - 1) }
        catch { refusal = error }

        // Assert
        XCTAssertEqual(allowed.body.count, 9_437_184)
        XCTAssertEqual(refusal as? TransportError, .tooLarge)
    }

    // Value: protects=the allow-lists the app ships with: the Console, CodeRabbit and Vercel may only read, Muse and
    //   OpenAI may also post, each at its own host; fails_when=a provider's list gains a host or a method;
    //   why_new=the transport tests above build their lists themselves; seam=none; no_claim=that the
    //   transport enforces a list (the tests above)
    func testEachProviderShipsWithAnAllowListForItsOwnHostOnly() {
        // Arrange
        typealias Rule = URLSessionTransport.Rule

        // Act
        let lists = [ClaudeConsole.rules, MuseUsage.rules, URLSessionTransport.codeRabbitRules, VercelUsage.rules,
                     OpenAIUsage.rules]

        // Assert
        XCTAssertEqual(lists, [[Rule(host: "platform.claude.com", methods: ["GET"])],
                               [Rule(host: "muse.ai", methods: ["GET", "POST"])],
                               [Rule(host: "app.coderabbit.ai", methods: ["GET"])],
                               [Rule(host: "api.vercel.com", methods: ["GET"]),
                                Rule(host: "ai-gateway.vercel.sh", methods: ["GET"])],
                               [Rule(host: "api.openai.com", methods: ["GET", "POST"])]])
    }

    // MARK: Where sign-ins are kept

    // Value: protects=a stored sign-in comes back under its own name and is gone after a delete;
    //   fails_when=items overwrite each other or survive a delete; why_new=new store; seam=none; no_claim=the real Keychain (memory store)
    func testAStoredSignInComesBackUnderItsNameAndIsGoneAfterDelete() throws {
        // Arrange
        let store = MemorySecretStore()
        try store.save(Data("fake-one".utf8), account: "claude-console:one", label: "Fake")
        try store.save(Data("fake-two".utf8), account: "claude-console:two", label: "Fake")

        // Act
        try store.delete("claude-console:one")
        let kept = try store.load("claude-console:two")
        let gone = try store.load("claude-console:one")

        // Assert
        XCTAssertEqual(kept, Data("fake-two".utf8))
        XCTAssertNil(gone)
    }

    // Value: protects=one readable Chrome root beside an inaccessible root returns the readable session while setting
    //   hadPartialFailure=true so Claude Console recovery does not cache recoveryIdle; fails_when=sessionsWithStatus
    //   misses directory enumeration errors; why_new=partial-profile recovery guard; seam=FileManager/FakeChrome;
    //   no_claim=real Chrome SQLite lock
    func testChromeSiteCookieStoreReportsPartialFailureWhenAnotherChromeRootIsUnreadable() async throws {
        // Arrange: readable FakeChrome root + an unreadable 0000 sibling Chrome root.
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: "platform.claude.com", name: "sessionKey", value: "fake-claude-session",
                             expires: now.addingTimeInterval(3_600), encryptedWith: password)
        let blockedRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("MyUsageBlockedChrome-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: blockedRoot, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blockedRoot.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blockedRoot.path)
            try? FileManager.default.removeItem(at: blockedRoot)
        }
        let keychain = chrome.keychain
        let reader = ChromeCookieReader(
            homes: [chrome.home],
            extraDataFolders: { [blockedRoot] },
            temporaryDirectory: chrome.copies,
            keychain: { keychain.answer(allowInteraction: $0) },
            access: { .open }
        )
        let siteStore = ChromeSiteCookieStore(reader: reader)

        // Act
        let scan = try await siteStore.sessionsWithStatus(
            host: "platform.claude.com", required: "sessionKey", only: ["sessionKey"],
            interactive: false, now: now
        )

        // Assert
        XCTAssertEqual(scan.sessions.map { $0.header(now: now) }, ["sessionKey=fake-claude-session"])
        XCTAssertTrue(scan.hadPartialFailure)
    }

    // Value: protects=ChromeSiteCookieStore reports chrome:unsupported_encryption only when no valid session exists
    //   and every matching undecrypted cookie uses a non-v10 prefix, falls back to chrome:decrypt on mixed v10+v11,
    //   and returns valid v10 sessions beside v11 with hadPartialFailure=true;
    //   fails_when=v11 collapses into chrome:decrypt or masks a valid v10 profile;
    //   why_new=Chrome 159 v11 detection (#85); seam=FakeChrome; no_claim=real Chrome OS-crypt
    func testChromeSiteCookieStoreDistinguishesV11UnsupportedEncryptionFromMixedV10DecryptAndPartialFailure() async throws {
        // Arrange 1: Only v11 sessionKey -> chrome:unsupported_encryption.
        let v11Only = try makeFakeChrome(password: password)
        try v11Only.setCookie(profile: "Default", hostKey: "platform.claude.com", name: "sessionKey",
                              value: "fake-v11", expires: now.addingTimeInterval(3_600),
                              encryptedWith: password, encryptionPrefix: "v11")

        // Arrange 2: v11 + wrong-key v10 -> chrome:decrypt.
        let mixed = try makeFakeChrome(password: password)
        try mixed.setCookie(profile: "Default", hostKey: "platform.claude.com", name: "sessionKey",
                            value: "fake-v11", expires: now.addingTimeInterval(3_600),
                            encryptedWith: password, encryptionPrefix: "v11")
        try mixed.setCookie(profile: "Profile 1", hostKey: "platform.claude.com", name: "sessionKey",
                            value: "fake-v10-old", expires: now.addingTimeInterval(3_600),
                            encryptedWith: "fake-old-password", encryptionPrefix: "v10")

        // Arrange 3: v11 beside a valid v10 profile -> returns valid v10 session + hadPartialFailure=true.
        let partialValid = try makeFakeChrome(password: password)
        try partialValid.setCookie(profile: "Default", hostKey: "platform.claude.com", name: "sessionKey",
                                   value: "fake-v11", expires: now.addingTimeInterval(3_600),
                                   encryptedWith: password, encryptionPrefix: "v11")
        try partialValid.setCookie(profile: "Profile 1", hostKey: "platform.claude.com", name: "sessionKey",
                                   value: "fake-v10-good", expires: now.addingTimeInterval(3_600),
                                   encryptedWith: password, encryptionPrefix: "v10")

        // Act
        var v11Error: Error?
        do {
            _ = try await store(v11Only).sessions(host: "platform.claude.com", required: "sessionKey",
                                                  only: ["sessionKey"], interactive: false, now: now)
        } catch { v11Error = error }

        var mixedError: Error?
        do {
            _ = try await store(mixed).sessions(host: "platform.claude.com", required: "sessionKey",
                                                only: ["sessionKey"], interactive: false, now: now)
        } catch { mixedError = error }

        let partialScan = try await store(partialValid).sessionsWithStatus(
            host: "platform.claude.com", required: "sessionKey", only: ["sessionKey"],
            interactive: false, now: now
        )

        // Assert
        XCTAssertEqual(v11Error as? ChromeStoreError, .unreadable(code: "chrome:unsupported_encryption"))
        XCTAssertEqual(mixedError as? ChromeStoreError, .unreadable(code: "chrome:decrypt"))
        XCTAssertEqual(partialScan.sessions.map { $0.header(now: now) }, ["sessionKey=fake-v10-good"])
        XCTAssertTrue(partialScan.hadPartialFailure)
    }

    // Value: protects=IsolatedChromeSignIn.removeDirectoryWhenUnlocked removes unlocked dirs immediately on zero delay,
    //   waits for a live SingletonLock to release before background removal, malformed SingletonLock fails closed,
    //   processStartTime rejects non-positive PIDs, and OpenAIAccounts keeps default Chrome cookie protection;
    //   fails_when=cleanup deletes a live locked dir, leaks after lock clears, or OpenAI opts into legacy v10 flag;
    //   why_new=Step 7 coverage gap (#85); seam=none; no_claim=real Chrome SingletonLock creation timing
    func testIsolatedChromeRemoveDirectoryWhenUnlockedAndMalformedLockHandling() async throws {
        // Arrange
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("myusage-cleanup-\(UUID().uuidString)", isDirectory: true)
        let immediateDir = root.appendingPathComponent("immediate", isDirectory: true)
        let delayedDir = root.appendingPathComponent("delayed", isDirectory: true)
        let malformedDir = root.appendingPathComponent("malformed", isDirectory: true)
        try fm.createDirectory(at: immediateDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: delayedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: malformedDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }

        let liveLock = delayedDir.appendingPathComponent("SingletonLock")
        try fm.createSymbolicLink(atPath: liveLock.path, withDestinationPath: "localhost-\(getpid())")
        let malformedLock = malformedDir.appendingPathComponent("SingletonLock")
        try fm.createSymbolicLink(atPath: malformedLock.path, withDestinationPath: "no-pid-here")

        let openAI = OpenAIAccounts(
            defaults: isolatedDefaults(),
            secrets: CountingSecretStore(),
            localStorage: EmptyOpenAILocalStorageStore(),
            transport: ScriptedSiteTransport { _ in HTTPReply(status: 200, body: Data()) },
            userAgent: "MyUsage/9.9.9"
        )

        // Act 1: Immediate deletion removes unlocked dir synchronously; malformed lock fails closed.
        IsolatedChromeSignIn.removeDirectoryWhenUnlocked(immediateDir, initialDelay: .zero)
        let malformedLocked = IsolatedChromeSignIn.isLocked(malformedDir)
        let malformedPID = IsolatedChromeSignIn.singletonLockPID(in: malformedDir)
        let zeroStartTime = IsolatedChromeSignIn.processStartTime(for: 0)

        // Act 2: Start delayed removal while live lock is held, confirm dir survives past initialDelay + pollInterval,
        // then release lock and poll until background removal deletes it. Also verify a live owningProcess prevents
        // deletion even without SingletonLock.
        let processProtectedDir = root.appendingPathComponent("process-protected", isDirectory: true)
        let recycledPIDDir = root.appendingPathComponent("recycled-pid", isDirectory: true)
        let quitProtectedDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let unownedStaleDir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: processProtectedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: recycledPIDDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: quitProtectedDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: unownedStaleDir, withIntermediateDirectories: true)
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let selfStart = try XCTUnwrap(IsolatedChromeSignIn.processStartTime(for: selfPID))
        let selfHandle = IsolatedChromeProcess(
            processIdentifier: selfPID,
            startTimeSeconds: selfStart.seconds,
            startTimeMicroseconds: selfStart.microseconds
        )
        let mismatchedStartHandle = IsolatedChromeProcess(
            processIdentifier: selfPID,
            startTimeSeconds: selfStart.seconds - 1,
            startTimeMicroseconds: selfStart.microseconds
        )
        let zeroPIDHandle = IsolatedChromeProcess(
            processIdentifier: 0,
            startTimeSeconds: selfStart.seconds,
            startTimeMicroseconds: selfStart.microseconds
        )
        IsolatedChromeSignIn.removeDirectoryIfUnlocked(processProtectedDir, owningProcess: selfHandle)
        let survivedLiveProcess = fm.fileExists(atPath: processProtectedDir.path)
        IsolatedChromeSignIn.removeDirectoryIfUnlocked(recycledPIDDir, owningProcess: mismatchedStartHandle)
        let deletedWithRecycledPID = !fm.fileExists(atPath: recycledPIDDir.path)

        IsolatedChromeSignIn.registerOwner(selfHandle, for: quitProtectedDir)
        defer { IsolatedChromeSignIn.unregisterOwner(for: quitProtectedDir) }
        IsolatedChromeSignIn.pruneStaleDirectories(in: root, maxAge: 0)
        let survivedQuitPruneWithLiveOwner = fm.fileExists(atPath: quitProtectedDir.path)
        let prunedUnownedSiblingInSameRun = !fm.fileExists(atPath: unownedStaleDir.path)

        IsolatedChromeSignIn.removeDirectoryWhenUnlocked(
            delayedDir,
            initialDelay: .milliseconds(20),
            pollInterval: .milliseconds(20),
            maxAttempts: 100
        )
        // gstack-timing-ok: verifies live SingletonLock prevents premature deletion across initialDelay + pollInterval.
        try? await Task.sleep(for: .milliseconds(60))
        let survivedWhileLocked = fm.fileExists(atPath: delayedDir.path)
        let lockedBeforeRelease = IsolatedChromeSignIn.isLocked(delayedDir)
        try fm.removeItem(at: liveLock)
        let deadline = ContinuousClock.now + .seconds(2)
        while fm.fileExists(atPath: delayedDir.path), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(15))
        }

        // Assert
        XCTAssertFalse(fm.fileExists(atPath: immediateDir.path))
        XCTAssertTrue(malformedLocked)
        XCTAssertNil(malformedPID)
        XCTAssertNil(zeroStartTime)
        XCTAssertFalse(IsolatedChromeSignIn.isProcessAlive(zeroPIDHandle))
        XCTAssertFalse(IsolatedChromeSignIn.isProcessAlive(mismatchedStartHandle))
        XCTAssertTrue(survivedLiveProcess, "Cleanup must not delete a directory while its owning Chrome process is still alive.")
        XCTAssertTrue(deletedWithRecycledPID, "Mismatched startTime (recycled PID) must allow cleanup to delete unlocked dir.")
        XCTAssertTrue(survivedQuitPruneWithLiveOwner, "App-quit pruneStaleDirectories(maxAge: 0) must not delete a booting profile owned by a live process.")
        XCTAssertTrue(prunedUnownedSiblingInSameRun, "App-quit pruneStaleDirectories(maxAge: 0) must remove an unowned stale sibling in the same run.")
        XCTAssertTrue(survivedWhileLocked, "Cleanup must not delete a directory while SingletonLock is held.")
        XCTAssertTrue(lockedBeforeRelease)
        XCTAssertFalse(fm.fileExists(atPath: delayedDir.path))
        XCTAssertFalse(openAI.needsLegacyCookieEncryptionForIsolatedSignIn)
    }
}
