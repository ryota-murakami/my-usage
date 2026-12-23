import XCTest
@testable import MyUsage

/// A scripted muse.ai: one deploy with one valid action id, a set of signed-in cookies, and its script files.
///
/// It answers the three kinds of request the session sends and counts them, so a test can say how often the
/// action was searched for and whether a script file was fetched with the sign-in.
private final class FakeMuse: @unchecked Sendable {
    private let lock = NSLock()
    private var action = "0123456789abcdef0123456789abcdef01234567"
    private var signedIn: Set<String> = ["hatch_sess=fake-muse"]
    private var postReply: HTTPReply?
    private var everyActionIsStale = false
    private var pages = 0
    private var posted: [String] = []
    private var chunkCookies: [String?] = []
    private var onPage: (@Sendable () -> Void)?
    private var namesOversizedChunk = false
    private var namesNoSubscriptionAction = false
    private var lostScriptFiles: Set<String> = []
    private var scriptFileReplies: [String: HTTPReply] = [:]
    private var pageReply: HTTPReply?
    private var pageIsOversized = false
    private var settingsPadding = (files: 0, bytesEach: 0)
    private var pageFiles: [String]?
    private var renewal: String?
    private var shares: [String: Int] = [:]

    /// The used share and the reset time the subscription answers with.
    var percentUsed = 9
    var resetsAt = 1_796_266_400

    var pageRequests: Int { lock.withLock { pages } }
    /// The action ids of every subscription request so far.
    var postedActions: [String] { lock.withLock { posted } }
    /// The `Cookie` header of every script file request so far.
    var cookiesSentWithChunks: [String?] { lock.withLock { chunkCookies } }

    /// muse.ai renews the sign-in in its next answer with a subscription: the reply sets `hatch_sess` to this value,
    /// and from then on only the new value is signed in.
    func renewTheSignIn(to value: String) { lock.withLock { renewal = value } }
    /// Another account is signed in with this cookie, and muse.ai answers it with this used share.
    func signIn(_ cookie: String, percentUsed: Int) {
        lock.withLock {
            signedIn.insert(cookie)
            shares[cookie] = percentUsed
        }
    }
    /// muse.ai deploys: the action id changes.
    func deploy(_ newAction: String) { lock.withLock { action = newAction } }
    func signOut(_ cookie: String) { lock.withLock { _ = signedIn.remove(cookie) } }
    /// Every subscription request gets this reply, whatever its action id.
    func answerPosts(with reply: HTTPReply?) { lock.withLock { postReply = reply } }
    /// The site changed so that no action id is accepted, not even the one its scripts name.
    func refuseEveryAction() { lock.withLock { everyActionIsStale = true } }
    /// The page names one more script file first. It is longer than the search accepts, and it begins with a
    /// settings import for a module that the loader does not know, which misleads a search that reads it.
    func nameAnOversizedChunkFirst() { lock.withLock { namesOversizedChunk = true } }
    /// The site renamed its subscription action: the settings script file names another server action, and
    /// no file names `fetchSubscriptionAction` any more.
    func renameTheSubscriptionAction() { lock.withLock { namesNoSubscriptionAction = true } }
    /// The network keeps one script file back: its request gets no reply.
    func loseTheReply(ofScriptFile path: String) { lock.withLock { _ = lostScriptFiles.insert(path) } }
    /// One script file is answered with this status and these headers, and without a body.
    func answerScriptFile(_ path: String, withStatus status: Int, headers: [String: String] = [:]) {
        lock.withLock { scriptFileReplies[path] = HTTPReply(status: status, headers: headers) }
    }
    /// The network is back: every script file is answered as the deploy has it.
    func deliverEveryScriptFile() {
        lock.withLock {
            lostScriptFiles = []
            scriptFileReplies = [:]
        }
    }
    /// Runs when the page is fetched, for a test that lets time pass during a search.
    func whenThePageIsFetched(_ work: @escaping @Sendable () -> Void) { lock.withLock { onPage = work } }
    /// The signed-in page is answered with this status and these headers, and without a body.
    func answerThePage(withStatus status: Int, headers: [String: String] = [:]) {
        lock.withLock { pageReply = HTTPReply(status: status, headers: headers) }
    }
    /// The page is answered as the deploy has it again.
    func deliverThePage() { lock.withLock { pageReply = nil } }
    /// The signed-in page grows past 2 MB after the script files it names.
    func makeThePageLongerThanTheSearchAccepts() { lock.withLock { pageIsOversized = true } }
    /// The page names these script files, in this order. `app` and `loader` lead to the settings module as before,
    /// `action` names the subscription action, and any other file is empty. The settings module's own file no longer
    /// names the action, as in the deploy of December 2026.
    func nameTheActionInThePagesOwnFiles(_ files: [String]) { lock.withLock { pageFiles = files } }
    /// The settings module lists this many files of this size first, none of which names the action.
    func padTheSettingsModule(files: Int, bytesEach: Int) {
        lock.withLock { settingsPadding = (files: files, bytesEach: bytesEach) }
    }

    var transport: ScriptedSiteTransport {
        ScriptedSiteTransport { [self] request in try answer(request) }
    }

    private func answer(_ request: URLRequest) throws -> HTTPReply {
        let cookie = request.value(forHTTPHeaderField: "Cookie")
        let path = request.url?.path ?? ""
        if request.httpMethod == "POST" {
            let sent = request.value(forHTTPHeaderField: "Next-Action") ?? ""
            let (reply, valid, known, stale) = lock.withLock { () -> (HTTPReply?, String, Bool, Bool) in
                posted.append(sent)
                return (postReply, action, signedIn.contains(cookie ?? ""), everyActionIsStale)
            }
            if let reply { return reply }
            guard known else { return HTTPReply(status: 401, body: Data(#"{"error":"Authentication required"}"#.utf8)) }
            guard sent == valid, !stale else { return HTTPReply(status: 404, body: Data("Server action not found.".utf8)) }
            let percent = lock.withLock { shares[cookie ?? ""] } ?? percentUsed
            let body = "0:{\"b\":\"fake-build\"}\n1:{\"success\":true,\"subscription\":{\"tier\":{\"name\":\"Muse Free\"},\"usage\":{\"percentUsed\":\(percent),\"resetsAt\":\(resetsAt)},\"usageRowValueLabel\":\"\(percent)% used\"}}\n"
            let renewed = lock.withLock { () -> String? in
                guard let value = renewal else { return nil }
                renewal = nil
                signedIn.remove(cookie ?? "")
                signedIn.insert("hatch_sess=\(value)")
                return value
            }
            let cookies = renewed.map { [ReplyCookie(name: "hatch_sess", value: $0, expires: nil)] } ?? []
            return HTTPReply(status: 200, cookies: cookies, body: Data(body.utf8))
        }
        if path == "/" {
            let (known, work, oversized, scripted, long) = lock.withLock { () -> (Bool, (@Sendable () -> Void)?, Bool, HTTPReply?, Bool) in
                pages += 1
                return (signedIn.contains(cookie ?? ""), onPage, namesOversizedChunk, pageReply, pageIsOversized)
            }
            work?()
            if let scripted { return scripted }
            // A visitor muse.ai does not know gets its public page, with status 200 and without the app's scripts.
            guard known else {
                return HTTPReply(status: 200, body: Data(#"<script src="/_next/static/chunks/public.js"></script>"#.utf8))
            }
            if let files = lock.withLock({ pageFiles }) {
                let scripts = files.map { #"<script src="/_next/static/chunks/\#($0).js"></script>"# }.joined()
                return HTTPReply(status: 200, body: Data(scripts.utf8))
            }
            let first = oversized ? #"<script src="/_next/static/chunks/oversized.js"></script>"# : ""
            // One byte more than 2 MB of markup follows the scripts of an oversized page.
            let rest = long ? String(repeating: " ", count: 2 * 1024 * 1024 + 1) : ""
            return HTTPReply(status: 200, body: Data((first + #"<script src="/_next/static/chunks/app.js"></script><script src="/_next/static/chunks/loader.js"></script>"# + rest).utf8))
        }
        let (valid, lost, scripted, padding) = lock.withLock { () -> (String, Bool, HTTPReply?, (files: Int, bytesEach: Int)) in
            chunkCookies.append(cookie)
            return (action, lostScriptFiles.contains(path), scriptFileReplies[path], settingsPadding)
        }
        // The network kept the file back: no reply at all, or a status without a body.
        if lost { throw URLError(.timedOut) }
        if let scripted { return scripted }
        switch path {
        case "/_next/static/chunks/app.js":
            return HTTPReply(status: 200, body: Data(#"e.A(434304).then(({preloadHatchSettingsData:e})=>e({}))"#.utf8))
        case "/_next/static/chunks/loader.js":
            let pads = (0..<padding.files).map { #""static/chunks/pad\#($0).js","# }.joined()
            return HTTPReply(status: 200, body: Data(#"},56115,s=>{s.v(t=>Promise.all(["static/chunks/other.js"]))},434304,s=>{s.v(t=>Promise.all([\#(pads)"static/chunks/settings.js"].map(t=>s.l(t))))}"#.utf8))
        case "/_next/static/chunks/settings.js":
            // After a rename the file still creates a server reference, under a name the search does not look for.
            let renamed = lock.withLock { namesNoSubscriptionAction || pageFiles != nil }
            return HTTPReply(status: 200, body: Self.serverReference(valid, name: renamed ? "fetchPlanAction" : "fetchSubscriptionAction"))
        case "/_next/static/chunks/action.js":
            return HTTPReply(status: 200, body: Self.serverReference(valid, name: "fetchSubscriptionAction"))
        case let empty where empty.hasPrefix("/_next/static/chunks/part"):
            return HTTPReply(status: 200)
        case "/_next/static/chunks/public.js":
            return HTTPReply(status: 200, body: Data(#"console.log("signed out")"#.utf8))
        case "/_next/static/chunks/oversized.js":
            // One byte more than 2 MB.
            let decoy = #"e.A(999999).then(({preloadHatchSettingsData:e})=>e({}))"#
            return HTTPReply(status: 200, body: Data((decoy + String(repeating: " ", count: 2 * 1024 * 1024 + 1 - decoy.utf8.count)).utf8))
        case let pad where pad.hasPrefix("/_next/static/chunks/pad"):
            return HTTPReply(status: 200, body: Data(String(repeating: " ", count: padding.bytesEach).utf8))
        default:
            return HTTPReply(status: 404)
        }
    }

    /// The script text that creates the server reference of one action.
    private static func serverReference(_ id: String, name: String) -> Data {
        Data(#"(0,d.createServerReference)("\#(id)",d.callServer,void 0,d.findSourceMapURL,"\#(name)")"#.utf8)
    }
}

/// When MyUsage reads Muse, how it finds muse.ai's subscription action again after a deploy, and what it keeps.
///
/// Chrome, the Keychain and muse.ai are scripted. Every cookie value is fake.
final class MuseSessionTests: XCTestCase {
    private let firstAction = "0123456789abcdef0123456789abcdef01234567"
    private let secondAction = "89abcdef0123456789abcdef0123456789abcdef"

    private func session(_ value: String = "fake-muse") -> SiteCookieSession {
        SiteCookieSession(cookies: [SiteCookie(name: "hatch_sess", value: value, expires: nil)])
    }

    private struct Fakes {
        let muse: MuseSession
        let site: FakeMuse
        let cookies: ScriptedSiteCookieStore
        let secrets: CountingSecretStore
        let defaults: UserDefaults
        let clock: ManualClock
    }

    private func make(sessions: [SiteCookieSession]? = nil, site: FakeMuse = FakeMuse()) -> Fakes {
        let cookies = ScriptedSiteCookieStore(sessions ?? [session()])
        let secrets = CountingSecretStore()
        let defaults = isolatedDefaults()
        let clock = ManualClock()
        let muse = MuseSession(defaults: defaults, secrets: secrets, cookies: cookies, transport: site.transport,
                               clock: { clock.now })
        return Fakes(muse: muse, site: site, cookies: cookies, secrets: secrets, defaults: defaults, clock: clock)
    }

    /// Connects Muse through one press and returns the fakes.
    private func connected(site: FakeMuse = FakeMuse()) async -> Fakes {
        let fakes = make(site: site)
        _ = await fakes.muse.connect(now: fakes.clock.now)
        return fakes
    }

    /// Connects two Muse accounts through one press: the first profile's at 9 %, a second profile's at 40 %.
    private func twoAccounts() async -> Fakes {
        let site = FakeMuse()
        site.signIn("hatch_sess=fake-muse-second", percentUsed: 40)
        let fakes = make(sessions: [session(), session("fake-muse-second")], site: site)
        _ = await fakes.muse.connect(now: fakes.clock.now)
        return fakes
    }

    // MARK: Connect Muse

    // Value: protects=a signed-out Chrome profile does not hide the profile that is signed in; the card shows
    //   and the sign-in is stored; fails_when=the first profile's 401 ends the press; why_new=new provider;
    //   seam=none; no_claim=real Chrome and the real muse.ai (scripted)
    func testConnectUsesTheFirstProfileWhoseSignInWorks() async {
        // Arrange
        let fakes = make(sessions: [session("fake-signed-out"), session()])

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["Free plan"])
        XCTAssertEqual(outcome.snapshot.cards.first?.lines, [
            .meter(label: "Weekly", usedPercent: 9, value: "9% used", ends: Date(timeIntervalSince1970: 1_796_266_400),
                   kind: .allowance)])
        XCTAssertTrue(outcome.snapshot.connected)
        XCTAssertEqual(fakes.secrets.accounts, ["muse"])
        XCTAssertEqual(fakes.defaults.string(forKey: MuseSession.actionKey), firstAction)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil)])
        // Only the profile muse.ai accepted had the site's scripts searched.
        XCTAssertEqual(fakes.site.pageRequests, 1)
    }

    // Value: protects=without a muse.ai sign-in in Chrome the press says so and stores nothing;
    //   fails_when=an empty or signed-out Chrome leaves Muse marked connected; why_new=new provider; seam=none;
    //   no_claim=real Chrome (scripted store)
    func testWithoutASignInInChromeThePressStoresNothing() async {
        // Arrange
        let empty = make(sessions: [])
        let signedOut = make(sessions: [session("fake-signed-out")])

        // Act
        let results = [await empty.muse.connect(now: empty.clock.now), await signedOut.muse.connect(now: signedOut.clock.now)]

        // Assert
        XCTAssertEqual(results.map(\.result), [.noSignIn, .noSignIn])
        XCTAssertEqual(results.map(\.snapshot), [ProviderSnapshot(), ProviderSnapshot()])
        XCTAssertEqual(empty.secrets.accounts + signedOut.secrets.accounts, [])
        XCTAssertEqual(results[0].events, [ProviderEvent(account: nil, code: .noSignIn, detail: nil)])
    }

    // Value: protects=a Chrome that is signed out of muse.ai is told "no sign-in", never "Muse changed its
    //   data"; fails_when=the public page muse.ai serves to visitors is searched for the action and the press
    //   ends as a format change; why_new=muse.ai answers a signed-out visit with status 200 (probed without a
    //   sign-in on 2026-11-30); seam=none; no_claim=muse.ai's answer to a sign-in it accepts
    func testASignedOutChromeIsToldNoSignInAndItsPublicPageIsNeverSearched() async {
        // Arrange: Chrome holds cookies of a visit to muse.ai, and no sign-in.
        let fakes = make(sessions: [session("fake-signed-out")])

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .noSignIn)
        XCTAssertEqual(fakes.site.pageRequests, 0)
        XCTAssertEqual(fakes.site.postedActions, ["0000000000000000000000000000000000000000"])
        XCTAssertNil(fakes.defaults.object(forKey: MuseSession.searchHeldUntilKey))
    }

    // Value: protects=a sign-in that cannot be saved leaves Muse not connected; fails_when=a card stays that
    //   no refresh can read; why_new=found by the outside review; seam=none; no_claim=the real Keychain (scripted failure)
    func testASignInThatCannotBeSavedLeavesMuseNotConnected() async {
        // Arrange
        let fakes = make()
        fakes.secrets.failSaves(with: .failed(code: "keychain:add:-25299"))

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .unexpected(code: "keychain:add:-25299"))
        XCTAssertEqual(outcome.snapshot, ProviderSnapshot())
    }

    // Value: protects=a press on a connected Muse whose new sign-in cannot be saved keeps the last card, marks
    //   its sign-in ended and leaves Muse connected, so the card belongs to what the Keychain still holds and
    //   Disconnect Muse can remove it; fails_when=the new account's numbers are shown beside the old sign-in, or
    //   the reading is forgotten while the old sign-in stays; why_new=found by Devin Review on #15 and on #23
    //   and by CodeRabbit on #23; seam=none; no_claim=the real Keychain (scripted store)
    func testARenewalThatCannotBeSavedKeepsTheLastCardAndMarksTheSignInEnded() async {
        // Arrange: Muse shows 9 % used; Chrome now holds a sign-in whose account has used 80 %, and the Keychain
        // refuses to replace the stored item.
        let fakes = await connected()
        let before = await fakes.muse.snapshot()
        fakes.site.percentUsed = 80
        fakes.secrets.failSaves(with: .failed(code: "keychain:delete:-25244"))

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .unexpected(code: "keychain:delete:-25244"))
        XCTAssertEqual(outcome.snapshot.cards, before.cards)
        XCTAssertEqual(outcome.snapshot.problems, ["muse:1": .signInEnded])
        XCTAssertTrue(outcome.snapshot.connected)
    }

    // Value: protects=Connect Muse with a blocked data folder, a refused key or an unreadable store says which,
    //   and stores and sends nothing; fails_when=any of the three reads as "No Muse sign-in was found in Chrome";
    //   why_new=only the Console's press is tested against these errors, and Muse catches them in its own code;
    //   seam=none; no_claim=macOS and Chrome themselves (scripted store errors)
    func testAPressThatCannotReadChromeSaysWhatMacOSRefusedAndStoresNothing() async {
        // Arrange
        let blocked = make()
        blocked.cookies.fail(.dataBlocked)
        let refused = make()
        refused.cookies.fail(.permissionNeeded)
        let unreadable = make()
        unreadable.cookies.fail(.unreadable(code: "chrome:folder_unreadable"))

        // Act
        let outcomes = [await blocked.muse.connect(now: blocked.clock.now),
                        await refused.muse.connect(now: refused.clock.now),
                        await unreadable.muse.connect(now: unreadable.clock.now)]

        // Assert
        XCTAssertEqual(outcomes.map(\.result), [.chromeDataBlocked, .permissionNeeded,
                                                .unexpected(code: "chrome:folder_unreadable")])
        XCTAssertEqual(outcomes.map(\.snapshot), [ProviderSnapshot(), ProviderSnapshot(), ProviderSnapshot()])
        XCTAssertEqual([blocked, refused, unreadable].map(\.secrets.callCount), [0, 0, 0])
        XCTAssertEqual([blocked, refused, unreadable].map { $0.site.postedActions.count + $0.site.pageRequests },
                       [0, 0, 0])
    }

    // Value: protects=the sign-in is kept in the Keychain only; fails_when=a cookie value is written to
    //   preferences; why_new=new stored records; seam=none; no_claim=the real Keychain (memory store)
    func testPreferencesHoldTheReadingAndNoCookieValue() async throws {
        // Arrange
        let fakes = await connected()

        // Act
        let accounts = try XCTUnwrap(fakes.defaults.array(forKey: MuseSession.accountsKey) as? [Data])
        let preferences = String(decoding: accounts.reduce(Data(), +), as: UTF8.self)
        let keychain = String(decoding: fakes.secrets.allBytes, as: UTF8.self)

        // Assert
        XCTAssertTrue(preferences.contains("Weekly"))
        XCTAssertFalse(preferences.contains("fake-muse"))
        XCTAssertTrue(keychain.contains("fake-muse"))
    }

    // MARK: Several accounts

    // Value: protects=one press shows a card for every Muse account that a Chrome profile is signed in to, each
    //   with its own Keychain item; fails_when=only the first profile's account is shown, as before; why_new=issue
    //   #16 ("Several Muse accounts"); seam=none; no_claim=real Chrome profiles and the real muse.ai (scripted)
    func testOnePressShowsTheAccountOfEveryChromeProfileThatMuseAccepts() async {
        // Arrange
        let site = FakeMuse()
        site.signIn("hatch_sess=fake-muse-second", percentUsed: 40)
        let fakes = make(sessions: [session(), session("fake-muse-second")], site: site)

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), ["muse:1", "muse:2"])
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["Free plan · 1", "Free plan · 2"])
        XCTAssertEqual(outcome.snapshot.cards.map { $0.lines.first }, [
            .meter(label: "Weekly", usedPercent: 9, value: "9% used", ends: Date(timeIntervalSince1970: 1_796_266_400),
                   kind: .allowance),
            .meter(label: "Weekly", usedPercent: 40, value: "40% used", ends: Date(timeIntervalSince1970: 1_796_266_400),
                   kind: .allowance)])
        XCTAssertEqual(fakes.secrets.accounts, ["muse", "muse:2"])
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil),
                                        ProviderEvent(account: 2, code: .ready, detail: nil)])
    }

    // Value: protects=two Chrome profiles signed in to one Muse account give one card; fails_when=the same
    //   account is shown twice; why_new=issue #16 ("Several Muse accounts"); seam=none; no_claim=that muse.ai
    //   answers two accounts differently (scripted)
    func testTwoProfilesSignedInToOneMuseAccountGiveOneCard() async {
        // Arrange: the second profile's sign-in is another session of the same account, answered alike.
        let site = FakeMuse()
        site.signIn("hatch_sess=fake-muse-other-profile", percentUsed: 9)
        let fakes = make(sessions: [session(), session("fake-muse-other-profile")], site: site)

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), ["muse:1"])
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["Free plan"])
        XCTAssertEqual(fakes.secrets.accounts, ["muse"])
    }

    // Value: protects=a Muse account stored by a version with one account is shown, read and renewed after the
    //   update, from its old reading and its old Keychain item; fails_when=the owner has to press Connect Muse
    //   again, or a press adds the same account a second time; why_new=issue #16 ("Several Muse accounts");
    //   seam=none; no_claim=preferences written by the real earlier build (encoded in the same shape)
    func testAMuseAccountStoredBeforeTheUpdateIsShownReadAndRenewedAfterIt() async throws {
        // Arrange: what a version with one Muse account left behind.
        struct EarlierReading: Codable {
            var card: QuotaCard?
            var problem: QuotaProblem?
        }
        let clock = ManualClock()
        let earlierCard = MuseUsage.card(MuseUsage.Subscription(percentUsed: 5, resetsAt: nil, plan: "Free", tokensLeft: nil),
                                         now: clock.now)
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: MuseSession.connectedKey)
        defaults.set(try JSONEncoder().encode(EarlierReading(card: earlierCard, problem: nil)), forKey: MuseSession.readingKey)
        defaults.set(firstAction, forKey: MuseSession.actionKey)
        let secrets = CountingSecretStore()
        try secrets.save(try JSONEncoder().encode(session()), account: "muse", label: "MyUsage Muse session")
        let muse = MuseSession(defaults: defaults, secrets: secrets, cookies: ScriptedSiteCookieStore([session()]),
                               transport: FakeMuse().transport, clock: { clock.now })

        // Act
        let shown = await muse.snapshot()
        let refreshed = await muse.refresh(.scheduled, now: clock.now)
        let pressed = await muse.connect(now: clock.now)

        // Assert
        XCTAssertEqual(shown.cards.map(\.id), ["muse:1"])
        XCTAssertEqual(shown.cards.first?.lines, earlierCard.lines)
        XCTAssertEqual(refreshed.snapshot.cards.first?.lines.first,
                       .meter(label: "Weekly", usedPercent: 9, value: "9% used",
                              ends: Date(timeIntervalSince1970: 1_796_266_400), kind: .allowance))
        XCTAssertEqual(pressed.snapshot.cards.map(\.id), ["muse:1"])
        XCTAssertEqual(secrets.accounts, ["muse"])
    }

    // Value: protects=a press after an account's sign-in ended renews that account in its place and adds no second
    //   card, as the single account was renewed before; fails_when=the ended card stays beside a new one of the
    //   same account; why_new=issue #16 ("Several Muse accounts"); seam=none; no_claim=the real muse.ai (scripted)
    func testAPressAfterTheSignInEndedRenewsTheAccountInsteadOfAddingOne() async throws {
        // Arrange: the stored sign-in ended, and the owner signed in again in Chrome.
        let fakes = await connected()
        fakes.site.signOut("hatch_sess=fake-muse")
        fakes.site.signIn("hatch_sess=fake-muse-again", percentUsed: 9)
        fakes.cookies.hold([session("fake-muse-again")])

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), ["muse:1"])
        XCTAssertEqual(outcome.snapshot.problems, [:])
        let stored = try XCTUnwrap(fakes.secrets.load("muse"))
        XCTAssertEqual(try JSONDecoder().decode(SiteCookieSession.self, from: stored).header(now: fakes.clock.now),
                       "hatch_sess=fake-muse-again")
    }

    // Value: protects=disconnecting one Muse account deletes its sign-in and card and keeps the other account;
    //   fails_when=Disconnect forgets every account, or leaves the item behind; why_new=issue #16 ("Several Muse
    //   accounts"); seam=none; no_claim=the real Keychain (memory store)
    func testDisconnectingOneMuseAccountKeepsTheOther() async {
        // Arrange
        let fakes = await twoAccounts()

        // Act
        let removal = await fakes.muse.remove("muse:2")

        // Assert
        XCTAssertEqual(removal.snapshot.cards.map(\.id), ["muse:1"])
        XCTAssertEqual(removal.snapshot.cards.map(\.title), ["Free plan"])
        XCTAssertEqual(fakes.secrets.accounts, ["muse"])
    }

    // Value: protects=Disconnect All Muse Accounts deletes every Muse sign-in and card; fails_when=an account or
    //   an item stays behind; why_new=issue #16 ("Several Muse accounts"); seam=none; no_claim=the real Keychain
    func testDisconnectingAllMuseAccountsForgetsEveryOne() async {
        // Arrange
        let fakes = await twoAccounts()

        // Act
        let removal = await fakes.muse.remove("muse")

        // Assert
        XCTAssertEqual(removal.snapshot, ProviderSnapshot())
        XCTAssertEqual(fakes.secrets.accounts, [])
    }

    // Value: protects=the … menu offers one Disconnect per Muse account, each naming its card, and one for all,
    //   while Connect Muse stays hidden once Muse cards are fetched (#59); fails_when=the items read alike, the
    //   owner cannot forget one account, or Connect Muse reappears beside healthy cards; why_new=issue #16 & #59;
    //   seam=none; no_claim=the drawn menu
    @MainActor func testTheMenuOffersADisconnectForEachMuseAccountAndOneForAll() async {
        // Arrange
        let fakes = await twoAccounts()
        let model = ProviderModel(source: fakes.muse, text: MuseUsage.text, openInChrome: { _ in .opened },
                                  openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in })

        // Act
        await model.restore().value

        // Assert
        XCTAssertEqual(model.removals.map(\.title), ["Disconnect Muse (Free plan · 1)", "Disconnect Muse (Free plan · 2)",
                                                      "Disconnect All Muse Accounts"])
        XCTAssertFalse(model.offersButton)
    }

    // MARK: Finding the action again

    // Value: protects=while muse.ai has not deployed, a refresh is one request and no search;
    //   fails_when=every refresh downloads the site's script files; why_new=new provider; seam=none; no_claim=real traffic
    func testAStoredActionThatStillWorksNeedsNoSearch() async {
        // Arrange
        let fakes = await connected()
        let pagesAfterConnect = fakes.site.pageRequests

        // Act
        let outcome = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil)])
        XCTAssertEqual(fakes.site.pageRequests, pagesAfterConnect)
        XCTAssertEqual(fakes.site.postedActions.last, firstAction)
    }

    // Value: protects=after a deploy the new action is found with exactly one search and one retry, and the
    //   numbers come back without the owner; fails_when=a deploy ends as an error or searches in a loop;
    //   why_new=new provider; seam=none; no_claim=today's muse.ai build (scripted site)
    func testAfterADeployTheNewActionIsFoundWithOneSearchAndOneRetry() async {
        // Arrange
        let fakes = await connected()
        let pagesBefore = fakes.site.pageRequests
        let postsBefore = fakes.site.postedActions.count
        fakes.site.deploy(secondAction)
        fakes.site.percentUsed = 12

        // Act
        let outcome = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, [:])
        XCTAssertEqual(outcome.snapshot.cards.first?.lines.first,
                       .meter(label: "Weekly", usedPercent: 12, value: "12% used",
                              ends: Date(timeIntervalSince1970: 1_796_266_400), kind: .allowance))
        XCTAssertEqual(fakes.site.pageRequests - pagesBefore, 1)
        XCTAssertEqual(Array(fakes.site.postedActions.dropFirst(postsBefore)), [firstAction, secondAction])
        XCTAssertEqual(fakes.defaults.string(forKey: MuseSession.actionKey), secondAction)
    }

    // Value: protects=signing in again and pressing Connect Muse renews an ended account when muse.ai names its action
    //   in one of the page's own script files, the 114th of 120, and the settings module's file does not name it;
    //   fails_when=the search stops at the 96th file or looks only in the settings module, so the press ends as
    //   muse_action, stores nothing and the card keeps saying that the sign-in ended; why_new=muse.ai's deploy of
    //   December 2026; seam=none; no_claim=the real script files (scripted, in the layout measured on 2026-12-24)
    func testSigningInAgainRenewsAnEndedAccountWhenThePagesOwnScriptFilesNameTheAction() async {
        // Arrange: muse.ai deploys with the action in a page file, the stored sign-in ends, and the owner signs in again.
        let fakes = await connected()
        var files = (0..<120).map { "part\($0)" }
        files[95] = "loader"
        files[96] = "app"
        files[113] = "action"
        fakes.site.deploy(secondAction)
        fakes.site.nameTheActionInThePagesOwnFiles(files)
        fakes.site.signOut("hatch_sess=fake-muse")
        fakes.site.signIn("hatch_sess=fake-muse-again", percentUsed: 12)
        fakes.cookies.hold([session("fake-muse-again")])

        // Act
        let ended = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        let pressed = await fakes.muse.connect(now: fakes.clock.now)
        let refreshed = await fakes.muse.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(ended.snapshot.problems, ["muse:1": .signInEnded])
        XCTAssertEqual(pressed.result, .connected)
        XCTAssertEqual(pressed.snapshot.problems, [:])
        XCTAssertEqual(refreshed.events, [ProviderEvent(account: 1, code: .ready, detail: nil)])
        XCTAssertEqual(fakes.defaults.string(forKey: MuseSession.actionKey), secondAction)
    }

    // Value: protects=a page that names more script files than any build does costs 192 downloads at most;
    //   fails_when=every file a page names is fetched; why_new=the limit moved from 96 with muse.ai's deploy of
    //   December 2026; seam=none; no_claim=real downloads (scripted)
    func testASearchFetchesAtMostOneHundredNinetyTwoOfThePagesScriptFiles() async {
        // Arrange
        let fakes = make()
        fakes.site.nameTheActionInThePagesOwnFiles((0..<240).map { "part\($0)" })

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .problem(.formatChanged(rule: "muse_action")))
        XCTAssertEqual(fakes.site.cookiesSentWithChunks.count, 192)
    }

    // Value: protects=when the action the scripts name is refused as well, the card says muse.ai changed and
    //   the stored id is dropped; fails_when=the read retries forever or keeps a dead id; why_new=new provider;
    //   seam=none; no_claim=muse.ai's real changes
    func testWhenTheFoundActionIsRefusedAsWellTheCardSaysMuseChanged() async {
        // Arrange
        let fakes = await connected()
        let pagesBefore = fakes.site.pageRequests
        fakes.site.refuseEveryAction()

        // Act
        let outcome = await fakes.muse.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, ["muse:1": .formatChanged(rule: "muse_action")])
        XCTAssertEqual(outcome.snapshot.cards.count, 1)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .formatChanged, detail: "rule=muse_action")])
        XCTAssertEqual(fakes.site.pageRequests - pagesBefore, 1)
        XCTAssertNil(fakes.defaults.string(forKey: MuseSession.actionKey))
    }

    // Value: protects=after a failed search the schedule does not search again for six hours, and Refresh
    //   does; fails_when=megabytes are downloaded every 30 minutes; why_new=engineering review; seam=none;
    //   no_claim=real traffic (scripted site)
    func testAfterAFailedSearchTheScheduleWaitsSixHoursAndRefreshDoesNot() async {
        // Arrange
        let fakes = await connected()
        fakes.site.refuseEveryAction()
        _ = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        let pagesAfterTheFailure = fakes.site.pageRequests

        // Act
        fakes.clock.advance(3_600)
        _ = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        _ = await fakes.muse.refresh(.popover, now: fakes.clock.now)
        let duringTheWait = fakes.site.pageRequests - pagesAfterTheFailure
        fakes.clock.advance(5 * 3_600 + 1)
        _ = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        let afterTheWait = fakes.site.pageRequests - pagesAfterTheFailure
        _ = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        let afterRefresh = fakes.site.pageRequests - pagesAfterTheFailure

        // Assert
        XCTAssertEqual([duringTheWait, afterTheWait, afterRefresh], [0, 1, 2])
    }

    // Value: protects=a search whose script files name no subscription action ends as muse_action and stops the
    //   schedule from searching again; fails_when=only a found id that is refused sets the mark, so the schedule
    //   downloads the scripts every 30 minutes; why_new=the six-hour test reaches the mark through a found id that
    //   is refused, never through a search that finds none; seam=none; no_claim=today's muse.ai scripts (scripted site)
    func testASearchThatFindsNoActionSaysMuseChangedAndTheScheduleDoesNotSearchAgain() async {
        // Arrange: muse.ai deploys and renames its action, so the stored id is refused and no script names one.
        let fakes = await connected()
        fakes.site.deploy(secondAction)
        fakes.site.renameTheSubscriptionAction()

        // Act
        let afterTheSearch = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        let pagesAfterTheSearch = fakes.site.pageRequests
        fakes.clock.advance(3_600)
        let scheduled = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(afterTheSearch.snapshot.problems, ["muse:1": .formatChanged(rule: "muse_action")])
        XCTAssertEqual(afterTheSearch.snapshot.cards.count, 1)
        XCTAssertEqual(scheduled.events, [ProviderEvent(account: 1, code: .formatChanged, detail: "rule=muse_action")])
        XCTAssertEqual(fakes.site.pageRequests - pagesAfterTheSearch, 0)
    }

    // Value: protects=a script file is never fetched with the sign-in; fails_when=the cookies travel to
    //   static files; why_new=new provider; seam=none; no_claim=none beyond protects
    func testNoScriptFileIsFetchedWithTheSignIn() async {
        // Arrange
        let fakes = make()

        // Act
        _ = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(fakes.site.cookiesSentWithChunks, [nil, nil, nil])
    }

    // Value: protects=a script file longer than 2 MB is left out and the search goes on with the others;
    //   fails_when=an oversized file is read into the search, or ends it; why_new=named by the outside review
    //   of the plan (X4); seam=none; no_claim=real downloads (the scripted transport refuses the body as the
    //   real one does)
    func testAScriptFileLongerThanTwoMegabytesIsLeftOutOfTheSearch() async {
        // Arrange: the oversized file would mislead a search that read it.
        let fakes = make()
        fakes.site.nameAnOversizedChunkFirst()

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(fakes.site.cookiesSentWithChunks.count, 4)
        XCTAssertEqual(fakes.defaults.string(forKey: MuseSession.actionKey), firstAction)
    }

    // Value: protects=a search that takes longer than a minute ends as offline; fails_when=a slow site holds
    //   a read open; why_new=new provider; seam=none; no_claim=real waiting (clock moved by the scripted site)
    func testASearchThatTakesLongerThanAMinuteEndsAsOffline() async {
        // Arrange
        let fakes = make()
        let clock = fakes.clock
        fakes.site.whenThePageIsFetched { clock.advance(61) }

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .problem(.offline))
        XCTAssertFalse(outcome.snapshot.connected)
    }

    // MARK: Refresh

    // Value: protects=a sign-in muse.ai no longer accepts shows as ended, keeps the last reading and starts
    //   no search; fails_when=a sign-out is taken for a deploy; why_new=new provider; seam=none; no_claim=muse.ai's real status codes
    func testAnEndedSignInKeepsTheLastReadingAndStartsNoSearch() async {
        // Arrange
        let fakes = await connected()
        let pagesBefore = fakes.site.pageRequests
        fakes.site.signOut("hatch_sess=fake-muse")

        // Act
        let outcome = await fakes.muse.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, ["muse:1": .signInEnded])
        XCTAssertEqual(outcome.snapshot.cards.count, 1)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .signInExpired, detail: nil)])
        XCTAssertEqual(fakes.site.pageRequests, pagesBefore)
    }

    // Value: protects=a busy server, a rate limit and a bot challenge keep the stored action and start no
    //   search; fails_when=a 503 throws the working id away; why_new=engineering review; seam=none;
    //   no_claim=muse.ai's real status codes
    func testABusyServerARateLimitAndAChallengeKeepTheStoredActionAndStartNoSearch() async {
        // Arrange
        let replies = [HTTPReply(status: 503), HTTPReply(status: 429, headers: ["Retry-After": "600"]),
                       HTTPReply(status: 403, headers: ["x-vercel-mitigated": "challenge"])]

        // Act
        var problems: [QuotaProblem?] = []
        var searches: [Int] = []
        var keptActions: [String?] = []
        for reply in replies {
            let fakes = await connected()
            let pagesBefore = fakes.site.pageRequests
            fakes.site.answerPosts(with: reply)
            let outcome = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
            problems.append(outcome.snapshot.problems["muse:1"])
            searches.append(fakes.site.pageRequests - pagesBefore)
            keptActions.append(fakes.defaults.string(forKey: MuseSession.actionKey))
        }

        // Assert
        XCTAssertEqual(problems, [.unavailable(status: "503"), .unavailable(status: "429"), .unavailable(status: "challenge")])
        XCTAssertEqual(searches, [0, 0, 0])
        XCTAssertEqual(keptActions, [firstAction, firstAction, firstAction])
    }

    // Value: protects=after a rate limit the schedule waits as long as muse.ai asked, and Refresh still asks;
    //   fails_when=a rate-limited account is asked every 30 minutes; why_new=engineering review; seam=none;
    //   no_claim=muse.ai's real limits
    func testAfterARateLimitTheScheduleWaitsAndRefreshStillAsks() async {
        // Arrange
        let fakes = await connected()
        fakes.site.answerPosts(with: HTTPReply(status: 429, headers: ["Retry-After": "600"]))
        _ = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        let postsBefore = fakes.site.postedActions.count

        // Act
        fakes.clock.advance(300)
        let scheduled = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        let afterSchedule = fakes.site.postedActions.count - postsBefore
        _ = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        let afterRefresh = fakes.site.postedActions.count - postsBefore

        // Assert
        XCTAssertEqual(scheduled.events, [ProviderEvent(account: 1, code: .unavailable, detail: "status=429")])
        XCTAssertEqual([afterSchedule, afterRefresh], [0, 1])
    }

    // Value: protects=a Keychain item that is gone shows as an ended sign-in and a silent network as offline,
    //   both with the last reading; fails_when=the card disappears; why_new=new provider; seam=none;
    //   no_claim=the real Keychain and network (scripted)
    func testAMissingKeychainItemAndASilentNetworkKeepTheLastReading() async {
        // Arrange
        let missing = await connected()
        missing.secrets.drop("muse")
        let silent = await connected()
        silent.site.answerPosts(with: nil)
        let silentTransportMuse = MuseSession(defaults: silent.defaults, secrets: silent.secrets, cookies: silent.cookies,
                                              transport: ScriptedSiteTransport { _ in throw URLError(.timedOut) },
                                              clock: { silent.clock.now })

        // Act
        let afterLoss = await missing.muse.refresh(.refresh, now: missing.clock.now)
        let afterSilence = await silentTransportMuse.refresh(.scheduled, now: silent.clock.now)

        // Assert
        XCTAssertEqual(afterLoss.snapshot.problems, ["muse:1": .signInEnded])
        XCTAssertEqual(afterSilence.snapshot.problems, ["muse:1": .offline])
        XCTAssertEqual(afterLoss.snapshot.cards.count + afterSilence.snapshot.cards.count, 2)
    }

    // Value: protects=a Muse refresh that the Keychain does not release the sign-in for keeps the last
    //   reading and names the Keychain as the cause, which brings Connect Muse back; fails_when=it reads as an
    //   ended sign-in and sends the owner to sign in again, or as an error that only Refresh is offered for;
    //   why_new=only the Console is tested with a locked Keychain; seam=none;
    //   no_claim=the real Keychain (scripted failure)
    func testALockedKeychainKeepsTheMuseReadingAndIsNotAnEndedSignIn() async {
        // Arrange
        let fakes = await connected()
        let postsBefore = fakes.site.postedActions.count
        fakes.secrets.failLoads(with: .locked)

        // Act
        let outcome = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, ["muse:1": .keychainLocked])
        XCTAssertEqual(outcome.snapshot.cards.count, 1)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .unexpected, detail: "error=keychain:locked")])
        XCTAssertEqual(fakes.site.postedActions.count - postsBefore, 0)
    }

    // Value: protects=a 403 without a robot check is reported as the status it is and keeps the reading and
    //   the action id; fails_when=muse.ai refuses the shape of the request and the card says "Sign-in ended",
    //   which no sign-in in Chrome can repair; why_new=found by the pre-landing review: every 403 read as a
    //   sign-out; seam=none; no_claim=muse.ai's real answer to a request it refuses (scripted)
    func testAForbiddenAnswerWithoutARobotCheckIsNotAnEndedSignIn() async {
        // Arrange
        let fakes = await connected()
        fakes.site.answerPosts(with: HTTPReply(status: 403))
        let pagesBefore = fakes.site.pageRequests

        // Act
        let outcome = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, ["muse:1": .unavailable(status: "403")])
        XCTAssertEqual(outcome.snapshot.cards.count, 1)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .unavailable, detail: "status=403")])
        // A refused request is not a stale action: nothing is searched for.
        XCTAssertEqual(fakes.site.pageRequests - pagesBefore, 0)
        XCTAssertEqual(fakes.defaults.string(forKey: MuseSession.actionKey), firstAction)
    }

    // Value: protects=Connect Muse that muse.ai refuses with 403, also with the action its scripts name, says
    //   that Muse changed and stores nothing; fails_when=the press says "No Muse sign-in was found in Chrome"
    //   while Chrome is signed in; why_new=found by the pre-landing review: a 403 passed every profile over
    //   as signed out; seam=none; no_claim=muse.ai's real answer to a request it refuses (scripted)
    func testAPressThatMuseRefusesWith403SaysThatMuseChangedAndNotThatNoSignInWasFound() async {
        // Arrange
        let fakes = make()
        fakes.site.answerPosts(with: HTTPReply(status: 403))

        // Act
        let outcome = await fakes.muse.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .problem(.formatChanged(rule: "muse_action")))
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .formatChanged, detail: "rule=muse_action")])
        XCTAssertEqual(fakes.secrets.accounts, [])
        XCTAssertFalse(outcome.snapshot.connected)
    }

    // Value: protects=when muse.ai refuses with 403 the action a search just found, the card says that Muse
    //   changed and the reads the owner did not ask for leave the search alone for six hours;
    //   fails_when=every scheduled read and every opening of the popover downloads the script files again for
    //   as long as muse.ai keeps refusing; why_new=found by the second review round: once a 403 stopped
    //   counting as a sign-out, nothing held this search back; seam=none; no_claim=muse.ai's real answers (scripted)
    func testAfterAFoundActionIsRefusedWith403TheScheduleDoesNotSearchAgainForSixHours() async {
        // Arrange: no action id is known any more, and muse.ai refuses every request for the subscription with 403.
        let fakes = await connected()
        fakes.defaults.removeObject(forKey: MuseSession.actionKey)
        fakes.site.answerPosts(with: HTTPReply(status: 403))
        let first = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        let pagesAfterTheSearch = fakes.site.pageRequests

        // Act
        fakes.clock.advance(6 * 3600 - 1)
        let held = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        let pagesWhileHeld = fakes.site.pageRequests
        fakes.clock.advance(1)
        _ = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(first.snapshot.problems, ["muse:1": .formatChanged(rule: "muse_action")])
        XCTAssertEqual(held.snapshot.problems, ["muse:1": .formatChanged(rule: "muse_action")])
        XCTAssertEqual(pagesWhileHeld - pagesAfterTheSearch, 0)
        XCTAssertEqual(fakes.site.pageRequests - pagesWhileHeld, 1)
    }

    // Value: protects=a search that the network kept a script file from ends as that network problem, waits
    //   half an hour and then searches again; fails_when=a dropped connection or a busy server during the
    //   search reads as "Muse changed its data" and holds the search back for six hours, or every opening of
    //   the popover downloads the script files again; why_new=found by the pre-landing review: a script file
    //   that failed counted as empty; the wait by its second round; seam=none; no_claim=muse.ai's real script files (scripted)
    func testASearchThatTheNetworkKeptAScriptFileFromIsNotAChangedSiteAndIsTriedAgainAfterHalfAnHour() async {
        // Arrange: muse.ai deploys, and the file that names the new action does not arrive.
        let dropped = await connected()
        dropped.site.deploy(secondAction)
        dropped.site.loseTheReply(ofScriptFile: "/_next/static/chunks/settings.js")
        let busy = await connected()
        busy.site.deploy(secondAction)
        busy.site.answerScriptFile("/_next/static/chunks/settings.js", withStatus: 503)

        // Act
        let outcomes = [await dropped.muse.refresh(.scheduled, now: dropped.clock.now),
                        await busy.muse.refresh(.scheduled, now: busy.clock.now)]
        // The network is back at once, and the popover opens a minute before the half hour is over.
        dropped.site.deliverEveryScriptFile()
        let requestsAfterTheSearch = dropped.site.pageRequests + dropped.site.postedActions.count
        dropped.clock.advance(30 * 60 - 1)
        let tooEarly = await dropped.muse.refresh(.popover, now: dropped.clock.now)
        let requestsTooEarly = dropped.site.pageRequests + dropped.site.postedActions.count
        dropped.clock.advance(1)
        let afterwards = await dropped.muse.refresh(.scheduled, now: dropped.clock.now)

        // Assert
        XCTAssertEqual(outcomes.map(\.snapshot.problems), [["muse:1": .offline], ["muse:1": .unavailable(status: "503")]])
        XCTAssertEqual(tooEarly.snapshot.problems, ["muse:1": .offline])
        XCTAssertEqual(requestsTooEarly - requestsAfterTheSearch, 0)
        XCTAssertEqual(afterwards.snapshot.problems, [:])
        XCTAssertEqual(dropped.defaults.string(forKey: MuseSession.actionKey), secondAction)
    }

    // Value: protects=after a press whose search the network cut short, the reads that wait for the search say that
    //   Muse could not be reached; fails_when=the card reads "Muse changed its data" until the half hour is over;
    //   why_new=issue #16 ("Say what a held-back search ended with"); seam=none; no_claim=muse.ai's real script
    //   files (scripted)
    func testAfterAPressWhoseSearchTheNetworkCutShortTheWaitingReadsSayMuseCouldNotBeReached() async {
        // Arrange: muse.ai deploys, and at the next press the file that names the new action does not arrive.
        let fakes = await connected()
        fakes.site.deploy(secondAction)
        fakes.site.loseTheReply(ofScriptFile: "/_next/static/chunks/settings.js")
        let press = await fakes.muse.connect(now: fakes.clock.now)
        fakes.clock.advance(600)

        // Act: ten minutes later, while the search is held back.
        let scheduled = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(press.result, .problem(.offline))
        XCTAssertEqual(scheduled.snapshot.problems, ["muse:1": .offline])
    }

    // Value: protects=a card whose sign-in ended keeps saying so, and keeps Connect Muse, while a failed search holds
    //   the next one back; fails_when=the scheduled read after a failed press shows muse_action instead, and the only
    //   button that renews the sign-in goes away; why_new=seen in the installed 1.14.1 on 2026-12-24; seam=none;
    //   no_claim=the real muse.ai (scripted)
    func testAnEndedSignInKeepsConnectMuseWhileAFailedSearchHoldsTheNextOneBack() async {
        // Arrange: muse.ai renames its action, the stored sign-in ends, and a press with a new one finds no action.
        let fakes = await connected()
        fakes.site.deploy(secondAction)
        fakes.site.renameTheSubscriptionAction()
        _ = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        fakes.site.signOut("hatch_sess=fake-muse")
        fakes.site.signIn("hatch_sess=fake-muse-again", percentUsed: 9)
        fakes.cookies.hold([session("fake-muse-again")])
        let ended = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        let pressed = await fakes.muse.connect(now: fakes.clock.now)

        // Act
        fakes.clock.advance(1_800)
        let scheduled = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(ended.snapshot.problems, ["muse:1": .signInEnded])
        XCTAssertEqual(pressed.result, .problem(.formatChanged(rule: "muse_action")))
        XCTAssertEqual(scheduled.snapshot.problems, ["muse:1": .signInEnded])
        XCTAssertEqual(scheduled.events, [ProviderEvent(account: 1, code: .signInExpired, detail: nil)])
    }

    // Value: protects=a Keychain problem seen while a failed search is held back is not repeated once the Keychain
    //   releases the sign-in: the card says what the search ended with; fails_when=the card keeps saying that the
    //   Keychain did not release the sign-in until the six hours are over; why_new=issue #16 ("Say what a
    //   held-back search ended with"); seam=none; no_claim=the real Keychain (scripted failure)
    func testAKeychainProblemDuringAHeldBackSearchIsNotRepeatedOnceTheKeychainReleasesTheSignIn() async {
        // Arrange: a search finds no action, then a scheduled read meets a locked Keychain.
        let fakes = await connected()
        fakes.site.deploy(secondAction)
        fakes.site.renameTheSubscriptionAction()
        _ = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        fakes.secrets.failLoads(with: .locked)
        fakes.clock.advance(1_800)
        let locked = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        fakes.secrets.failLoads(with: nil)
        fakes.clock.advance(1_800)

        // Act
        let released = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(locked.snapshot.problems, ["muse:1": .keychainLocked])
        XCTAssertEqual(released.snapshot.problems, ["muse:1": .formatChanged(rule: "muse_action")])
    }

    // Value: protects=a 429 on a script file holds back the reads the owner did not ask for as long as muse.ai
    //   asked, at most an hour, and Refresh still searches; fails_when=the schedule keeps downloading script
    //   files from a server that asked MyUsage to slow down, against what the README says about 429;
    //   why_new=found by the second review round: only a 429 on the action itself set the wait; seam=none;
    //   no_claim=muse.ai's real limits (scripted)
    func testARateLimitOnAScriptFileHoldsTheUnaskedReadsBackAsLongAsMuseAsked() async {
        // Arrange: muse.ai deploys and answers the file that names the new action with 429 for 50 minutes.
        let fakes = await connected()
        fakes.site.deploy(secondAction)
        fakes.site.answerScriptFile("/_next/static/chunks/settings.js", withStatus: 429, headers: ["Retry-After": "3000"])

        // Act
        let limited = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        fakes.site.deliverEveryScriptFile()
        let requestsAfterTheSearch = fakes.site.pageRequests + fakes.site.postedActions.count
        fakes.clock.advance(2999)
        let waiting = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        let requestsWhileWaiting = fakes.site.pageRequests + fakes.site.postedActions.count
        fakes.clock.advance(1)
        let afterwards = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(limited.snapshot.problems, ["muse:1": .unavailable(status: "429")])
        XCTAssertEqual(waiting.snapshot.problems, ["muse:1": .unavailable(status: "429")])
        XCTAssertEqual(requestsWhileWaiting - requestsAfterTheSearch, 0)
        XCTAssertEqual(afterwards.snapshot.problems, [:])
        XCTAssertEqual(fakes.defaults.string(forKey: MuseSession.actionKey), secondAction)
    }

    // Value: protects=a 429 on the signed-in page holds back the reads the owner did not ask for as long as
    //   muse.ai asked, also past the half hour after which a failed search may run again; fails_when=the
    //   schedule loads the page again before muse.ai's wait is over; why_new=issue #21, found by the review of
    //   #15; seam=none; no_claim=muse.ai's real limits (scripted)
    func testARateLimitOnThePageHoldsTheUnaskedReadsBackAsLongAsMuseAsked() async {
        // Arrange: muse.ai deploys and answers its page with 429 for 50 minutes.
        let fakes = await connected()
        fakes.site.deploy(secondAction)
        fakes.site.answerThePage(withStatus: 429, headers: ["Retry-After": "3000"])

        // Act
        let limited = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        fakes.site.deliverThePage()
        let requestsAfterTheSearch = fakes.site.pageRequests + fakes.site.postedActions.count
        fakes.clock.advance(31 * 60)
        let waiting = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        let requestsWhileWaiting = fakes.site.pageRequests + fakes.site.postedActions.count
        fakes.clock.advance(3000 - 31 * 60)
        let afterwards = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(limited.snapshot.problems, ["muse:1": .unavailable(status: "429")])
        XCTAssertEqual(waiting.snapshot.problems, ["muse:1": .unavailable(status: "429")])
        XCTAssertEqual(requestsWhileWaiting - requestsAfterTheSearch, 0)
        XCTAssertEqual(afterwards.snapshot.problems, [:])
        XCTAssertEqual(fakes.defaults.string(forKey: MuseSession.actionKey), secondAction)
    }

    // Value: protects=a signed-in page longer than 2 MB ends the search as muse_action before any script file
    //   is fetched; fails_when=the page is read whatever its size and every path it names is collected;
    //   why_new=issue #21, found by the review of #15; seam=none; no_claim=real downloads (the scripted
    //   transport refuses the body as the real one does)
    func testAPageLongerThanTwoMegabytesEndsTheSearchAsAChangedSite() async {
        // Arrange
        let fakes = await connected()
        fakes.site.deploy(secondAction)
        fakes.site.makeThePageLongerThanTheSearchAccepts()
        let filesBefore = fakes.site.cookiesSentWithChunks.count

        // Act
        let outcome = await fakes.muse.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, ["muse:1": .formatChanged(rule: "muse_action")])
        XCTAssertEqual(fakes.site.cookiesSentWithChunks.count - filesBefore, 0)
    }

    // Value: protects=the settings module's script files count toward the 12 MB a search reads at most, and a
    //   batch that takes the search past it is not searched, even when it names the action; the search ends as
    //   muse_action; fails_when=a settings module of many large files is read and searched past that limit;
    //   why_new=found by Devin Review on #15, the batch rule by Devin Review and CodeRabbit on #23; seam=none;
    //   no_claim=muse.ai's real script files (scripted)
    func testTheSettingsModulesScriptFilesCountTowardTheTwelveMegabytesASearchReads() async {
        // Arrange: muse.ai deploys, and its settings module lists seven files of 1.9 MB before the one that names
        // the action, all in one batch of eight.
        let fakes = await connected()
        fakes.site.deploy(secondAction)
        fakes.site.padTheSettingsModule(files: 7, bytesEach: 1_900_000)

        // Act
        let outcome = await fakes.muse.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, ["muse:1": .formatChanged(rule: "muse_action")])
        XCTAssertNil(fakes.defaults.string(forKey: MuseSession.actionKey))
    }

    // Value: protects=a Refresh that reads during a 429 wait ends the wait, so the next scheduled read asks
    //   muse.ai again; fails_when=the old wait marks the card that was just read as unavailable without asking;
    //   why_new=found by Devin Review on #15; seam=none; no_claim=muse.ai's real limits (scripted)
    func testARefreshThatReadsDuringARateLimitWaitEndsTheWait() async {
        // Arrange: muse.ai answers with 429 and asks for ten minutes, then answers again.
        let fakes = await connected()
        fakes.site.answerPosts(with: HTTPReply(status: 429, headers: ["Retry-After": "600"]))
        _ = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        fakes.site.answerPosts(with: nil)

        // Act
        let refreshed = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        fakes.clock.advance(60)
        let postsBefore = fakes.site.postedActions.count
        let scheduled = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(refreshed.snapshot.problems, [:])
        XCTAssertEqual(scheduled.snapshot.problems, [:])
        XCTAssertEqual(fakes.site.postedActions.count - postsBefore, 1)
    }

    // Value: protects=a cookie muse.ai renews during a refresh is kept and sent from then on; fails_when=the
    //   stored sign-in keeps the value taken from Chrome and the card says the sign-in ended once muse.ai stops
    //   accepting it; why_new=issue #16 ("Take over Set-Cookie"); seam=none; no_claim=whether the real muse.ai
    //   renews its session cookie (scripted site)
    func testARefreshKeepsTheCookieMuseRenewedAndSendsItFromThenOn() async throws {
        // Arrange
        let fakes = await connected()
        fakes.site.renewTheSignIn(to: "fake-muse-renewed")

        // Act
        let renewing = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        let next = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual([renewing.snapshot.problems, next.snapshot.problems], [[:], [:]])
        let stored = try XCTUnwrap(fakes.secrets.load("muse"))
        XCTAssertEqual(try JSONDecoder().decode(SiteCookieSession.self, from: stored).header(now: fakes.clock.now),
                       "hatch_sess=fake-muse-renewed")
    }

    // Value: protects=a cookie muse.ai renews during Connect Muse is what the press stores; fails_when=the press
    //   stores the value taken from Chrome, which muse.ai no longer accepts, and the next refresh says the sign-in
    //   ended; why_new=issue #16 ("Take over Set-Cookie"); seam=none; no_claim=the real muse.ai (scripted site)
    func testAPressStoresTheCookieMuseRenewedDuringIt() async {
        // Arrange
        let fakes = make()
        fakes.site.renewTheSignIn(to: "fake-muse-renewed")

        // Act
        let press = await fakes.muse.connect(now: fakes.clock.now)
        let refreshed = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(press.result, .connected)
        XCTAssertEqual(refreshed.snapshot.problems, [:])
    }

    // Value: protects=Disconnect deletes the sign-in and the reading; fails_when=the Keychain item or the
    //   card survives; why_new=new provider; seam=none; no_claim=the real Keychain (memory store)
    func testDisconnectDeletesTheSignInAndTheReading() async {
        // Arrange
        let fakes = await connected()

        // Act
        let removal = await fakes.muse.remove("muse")
        let afterRefresh = await fakes.muse.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(removal.snapshot, ProviderSnapshot())
        XCTAssertNil(removal.kept)
        XCTAssertEqual(fakes.secrets.accounts, [])
        XCTAssertNil(fakes.defaults.data(forKey: MuseSession.readingKey))
        XCTAssertEqual(afterRefresh.events, [])
    }

    // Value: protects=a Disconnect whose sign-in the Keychain keeps leaves Muse connected with its card and
    //   names the Keychain's status; fails_when=the card and Disconnect Muse go while the sign-in stays in the
    //   Keychain; why_new=issue #17, found by the review of #15; seam=none; no_claim=the real Keychain (scripted store)
    func testADisconnectWhoseSignInTheKeychainKeepsLeavesMuseConnected() async {
        // Arrange
        let fakes = await connected()
        fakes.secrets.failDeletes(with: .failed(code: "keychain:delete:-25244"))

        // Act
        let removal = await fakes.muse.remove("muse")

        // Assert
        XCTAssertEqual(removal.snapshot.cards.map(\.id), ["muse:1"])
        XCTAssertTrue(removal.snapshot.connected)
        XCTAssertEqual(removal.kept, ProviderEvent(account: 1, code: .unexpected, detail: "error=keychain:delete:-25244"))
        XCTAssertEqual(fakes.secrets.accounts, ["muse"])
    }

    // Value: protects=Muse disconnected while a read is on its way stays disconnected, with no card and no
    //   Keychain item; fails_when=the late answer writes the reading back; why_new=named by the outside review
    //   of the plan (O4); seam=none; no_claim=real timing (the disconnect runs inside the scripted request)
    func testMuseDisconnectedWhileAReadIsOnItsWayStaysDisconnected() async {
        // Arrange
        let hooked = HookedSiteTransport(FakeMuse().transport)
        let secrets = CountingSecretStore()
        let defaults = isolatedDefaults()
        let clock = ManualClock()
        let muse = MuseSession(defaults: defaults, secrets: secrets, cookies: ScriptedSiteCookieStore([session()]),
                               transport: hooked, clock: { clock.now })
        _ = await muse.connect(now: clock.now)
        hooked.beforeAnswering { [muse] _ in _ = await muse.remove("muse") }

        // Act
        let outcome = await muse.refresh(.refresh, now: clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot, ProviderSnapshot())
        XCTAssertEqual(outcome.events, [])
        XCTAssertEqual(secrets.accounts, [])
        XCTAssertNil(defaults.data(forKey: MuseSession.readingKey))
    }

    // Value: protects=once Muse is disconnected, the read that is on its way sends nothing more: after muse.ai
    //   calls the stored id stale it neither loads the page with the forgotten sign-in nor fetches script files
    //   nor asks again; fails_when=the forgotten sign-in still goes to muse.ai; why_new=issue #22, found by the
    //   review of #15; seam=none; no_claim=real timing (the disconnect runs inside the scripted request)
    func testADisconnectDuringAReadStopsItAtItsNextRequest() async {
        // Arrange: muse.ai deployed, so the stored id is refused, and Muse is disconnected while that request is
        // on its way.
        let site = FakeMuse()
        let hooked = HookedSiteTransport(site.transport)
        let clock = ManualClock()
        let muse = MuseSession(defaults: isolatedDefaults(), secrets: CountingSecretStore(),
                               cookies: ScriptedSiteCookieStore([session()]), transport: hooked, clock: { clock.now })
        _ = await muse.connect(now: clock.now)
        site.deploy(secondAction)
        let before = (posts: site.postedActions.count, pages: site.pageRequests, files: site.cookiesSentWithChunks.count)
        hooked.beforeAnswering { [muse] request in
            if request.httpMethod == "POST" { _ = await muse.remove("muse") }
        }

        // Act
        let outcome = await muse.refresh(.refresh, now: clock.now)

        // Assert
        XCTAssertEqual(site.postedActions.count - before.posts, 1)
        XCTAssertEqual(site.pageRequests - before.pages, 0)
        XCTAssertEqual(site.cookiesSentWithChunks.count - before.files, 0)
        XCTAssertEqual(outcome.snapshot, ProviderSnapshot())
    }

    // Value: protects=a cookie muse.ai renews for one account is kept when the owner disconnects another account
    //   while that request is on its way; fails_when=the refresh drops it, the Keychain keeps the old value and the
    //   card says the sign-in ended once muse.ai refuses that; why_new=found by the review of #37, where several
    //   Muse accounts meet the cookie take-over; seam=none; no_claim=real timing (the disconnect runs inside the
    //   scripted request)
    func testDisconnectingAnotherMuseAccountDuringARefreshKeepsTheCookieMuseRenewed() async throws {
        // Arrange: two accounts. While the first account's request is on its way, the owner disconnects the second,
        // and muse.ai's answer renews the first account's sign-in and refuses its old value from then on.
        let site = FakeMuse()
        site.signIn("hatch_sess=fake-muse-second", percentUsed: 40)
        let hooked = HookedSiteTransport(site.transport)
        let secrets = CountingSecretStore()
        let clock = ManualClock()
        let muse = MuseSession(defaults: isolatedDefaults(), secrets: secrets,
                               cookies: ScriptedSiteCookieStore([session(), session("fake-muse-second")]),
                               transport: hooked, clock: { clock.now })
        _ = await muse.connect(now: clock.now)
        site.renewTheSignIn(to: "fake-muse-renewed")
        hooked.beforeAnswering { [muse] request in
            guard request.httpMethod == "POST",
                  request.value(forHTTPHeaderField: "Cookie") == "hatch_sess=fake-muse" else { return }
            _ = await muse.remove("muse:2")
        }

        // Act
        _ = await muse.refresh(.refresh, now: clock.now)
        hooked.beforeAnswering(nil)
        let next = await muse.refresh(.refresh, now: clock.now)

        // Assert
        let stored = try XCTUnwrap(secrets.load("muse"))
        XCTAssertEqual(try JSONDecoder().decode(SiteCookieSession.self, from: stored).header(now: clock.now),
                       "hatch_sess=fake-muse-renewed")
        XCTAssertEqual(secrets.accounts, ["muse"])
        XCTAssertEqual(next.snapshot.cards.map(\.id), ["muse:1"])
        XCTAssertEqual(next.snapshot.problems, [:])
    }

    // MARK: The press rule

    // Value: protects=while Muse is not connected, launching, opening, Refresh and the schedule touch neither
    //   Chrome nor the Keychain nor the network; fails_when=anything is read before the press; why_new=new
    //   provider; seam=none; no_claim=the real stores (counting fakes)
    func testWhileNotConnectedNothingIsReadFromChromeTheKeychainOrTheNetwork() async {
        // Arrange
        let fakes = make()

        // Act
        let snapshot = await fakes.muse.snapshot()
        _ = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)
        _ = await fakes.muse.refresh(.popover, now: fakes.clock.now)
        _ = await fakes.muse.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(snapshot, ProviderSnapshot())
        XCTAssertEqual(fakes.cookies.readCount, 0)
        XCTAssertEqual(fakes.secrets.callCount, 0)
        XCTAssertEqual(fakes.site.postedActions.count + fakes.site.pageRequests, 0)
    }

    // Value: protects=once connected, refreshes use the stored sign-in and never look in Chrome;
    //   fails_when=a background read opens Chrome's cookie store; why_new=new provider; seam=none;
    //   no_claim=the real cookie store (counting fake)
    func testOnceConnectedRefreshNeverLooksInChrome() async {
        // Arrange
        let fakes = await connected()

        // Act
        _ = await fakes.muse.refresh(.refresh, now: fakes.clock.now)
        _ = await fakes.muse.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(fakes.cookies.readCount, 1)
        XCTAssertEqual(fakes.cookies.interactiveFlags, [true])
    }
}
