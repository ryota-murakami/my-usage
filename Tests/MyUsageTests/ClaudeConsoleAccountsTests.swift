import XCTest
@testable import MyUsage

/// Which Claude Console accounts MyUsage keeps, what a press of Add Account does, and how one account's
/// failure is kept away from the others.
///
/// Chrome, the Keychain and the network are scripted. Every identity and every cookie value is fake.
final class ClaudeConsoleAccountsTests: XCTestCase {
    private let orgA = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
    private let orgB = "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb"
    private let cookieA = "sessionKey=fake-session-a"
    private let cookieB = "sessionKey=fake-session-b"

    /// The sign-in of one fake Chrome profile.
    private func session(_ name: String) -> SiteCookieSession {
        SiteCookieSession(cookies: [SiteCookie(name: "sessionKey", value: "fake-session-\(name)", expires: nil)])
    }

    private func json(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> HTTPReply {
        HTTPReply(status: status, headers: headers, body: Data(text.utf8))
    }

    /// An organization list that holds one API organization.
    private func organizations(_ id: String, name: String = "Fake Individual Org") -> HTTPReply {
        json(#"[{"uuid": "\#(id)", "name": "\#(name)", "capabilities": ["api", "api_individual"]}]"#)
    }

    /// A credits response with one promotional grant of 200.00, `left` cents of it remaining.
    private func credits(left: Int = 20_000) -> HTTPReply {
        json(#"{"amount": 0, "promo_tranches": [{"name": "API credit (Fake)", "granted_amount_minor_units": 20000, "remaining_amount_minor_units": \#(left), "expires_at": "2099-01-01T00:00:00Z"}]}"#)
    }

    private func bootstrap(_ email: String) -> HTTPReply {
        json(#"{"account": {"email_address": "\#(email)"}}"#)
    }

    /// The Console's 403 for a sign-in it no longer accepts, in the shape public reports of its errors show.
    private func endedSession() -> HTTPReply {
        json(#"{"type": "error", "error": {"type": "permission_error", "message": "Invalid authorization", "details": {"error_visibility": "user_facing", "error_code": "account_session_invalid"}}}"#,
             status: 403)
    }

    /// The path of the request for the cost of today and yesterday.
    private static let costPath = "/v1/organizations/analytics/cost"

    /// A transport that answers by sign-in and path. A cost request without a route is told that nothing was spent;
    /// anything else is a 404.
    private func transport(_ routes: [String: HTTPReply]) -> ScriptedSiteTransport {
        ScriptedSiteTransport(routeHandler(routes))
    }

    /// The routes of one working account: its list, its credits and its label.
    private func routes(_ cookie: String, _ organization: String, email: String? = nil, left: Int = 20_000) -> [String: HTTPReply] {
        var routes = ["\(cookie) /api/organizations": organizations(organization),
                      "\(cookie) /api/organizations/\(organization)/prepaid/credits": credits(left: left)]
        if let email { routes["\(cookie) /api/bootstrap"] = bootstrap(email) }
        return routes
    }

    private struct Fakes {
        let accounts: ClaudeConsoleAccounts
        let cookies: ScriptedSiteCookieStore
        let secrets: CountingSecretStore
        let defaults: UserDefaults
        let clock: ManualClock
    }

    private func make(sessions: [SiteCookieSession] = [], transport: ScriptedSiteTransport) -> Fakes {
        let cookies = ScriptedSiteCookieStore(sessions)
        let secrets = CountingSecretStore()
        let defaults = isolatedDefaults()
        let clock = ManualClock()
        let accounts = ClaudeConsoleAccounts(defaults: defaults, secrets: secrets, cookies: cookies, transport: transport,
                                             userAgent: "MyUsage/9.9.9", clock: { clock.now })
        return Fakes(accounts: accounts, cookies: cookies, secrets: secrets, defaults: defaults, clock: clock)
    }

    // MARK: Add Account

    // Value: protects=two Chrome profiles signed in to two accounts give two cards in one press;
    //   fails_when=only one profile's account is added; why_new=new provider; seam=none; no_claim=real Chrome and the real Console
    func testOnePressAddsTheAccountOfEveryChromeProfile() async {
        // Arrange
        let all = routes(cookieA, orgA, email: "fake-a@example.invalid")
            .merging(routes(cookieB, orgB, email: "fake-b@example.invalid", left: 5_000)) { $1 }
        let fakes = make(sessions: [session("a"), session("b")], transport: transport(all))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 2, overLimit: 0, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["fake-a@example.invalid", "fake-b@example.invalid"])
        XCTAssertEqual(outcome.snapshot.cards.map(\.lines.first), [
            .meter(label: "API credit (Fake)", usedPercent: 0, value: "$200.00 left",
                   ends: Date(timeIntervalSince1970: 4_070_908_800), kind: .credit),
            .meter(label: "API credit (Fake)", usedPercent: 75, value: "$50.00 left",
                   ends: Date(timeIntervalSince1970: 4_070_908_800), kind: .credit)
        ])
        XCTAssertEqual(fakes.secrets.accounts, ["claude-console:\(orgA)", "claude-console:\(orgB)"])
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil),
                                        ProviderEvent(account: 2, code: .ready, detail: nil)])
        XCTAssertEqual(fakes.cookies.interactiveFlags, [true])
    }

    // Value: protects=a second press with the same sign-ins adds nothing and says they were renewed;
    //   fails_when=an account is listed twice; why_new=new provider; seam=none; no_claim=none beyond protects
    func testASecondPressAddsNoAccountTwiceAndSaysTheSignInsWereRenewed() async {
        // Arrange
        let fakes = make(sessions: [session("a")], transport: transport(routes(cookieA, orgA)))
        _ = await fakes.accounts.connect(now: fakes.clock.now)

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .renewed(count: 1, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), [orgA])
    }

    // Value: protects=an account keeps its e-mail title when a later press renews its sign-in and the label
    //   cannot be asked for; fails_when=the card's title falls back to the organization's name;
    //   why_new=found while reading the press again; seam=none; no_claim=the Console's real label request
    func testARenewedSignInKeepsTheAccountsEmailWhenTheLabelCannotBeAsked() async {
        // Arrange: the first press learns the address; at the second press the label request answers 503.
        let scripted = transport(routes(cookieA, orgA, email: "fake-a@example.invalid"))
        let fakes = make(sessions: [session("a")], transport: scripted)
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        var later = routes(cookieA, orgA)
        later["\(cookieA) /api/bootstrap"] = json("{}", status: 503)
        scripted.answer(routeHandler(later))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .renewed(count: 1, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["fake-a@example.invalid"])
    }

    // Value: protects=a press that added an account still writes to the log why another sign-in could not be
    //   checked; fails_when=the notice says "1 sign-in could not be checked" and the log has no cause;
    //   why_new=found while reading the press again; seam=none; no_claim=the unified log itself
    func testAPressThatAddedAnAccountStillLogsWhyAnotherSignInCouldNotBeChecked() async {
        // Arrange: profile a works; the Console is busy for profile b.
        var all = routes(cookieA, orgA)
        all["\(cookieB) /api/organizations"] = json("{}", status: 503)
        let fakes = make(sessions: [session("a"), session("b")], transport: transport(all))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 1, overLimit: 0, unchecked: 1))
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil),
                                        ProviderEvent(account: nil, code: .unavailable, detail: "status=503")])
    }

    // Value: protects=a press with nothing to add tells why: no sign-in, an ended one, one without an API
    //   organization, or a list that changed shape; fails_when=they read alike, or a changed list reads as an
    //   ended sign-in or as offline; why_new=new provider; the changed-list row: no press ended in a problem
    //   result before it; seam=none; no_claim=the Console's real answers (synthetic bodies)
    func testAPressThatAddsNothingSaysWhy() async {
        // Arrange
        let none = make(sessions: [], transport: transport([:]))
        let ended = make(sessions: [session("a")],
                         transport: transport(["\(cookieA) /api/organizations": json("{}", status: 403)]))
        let chatOnly = make(sessions: [session("a")], transport: transport([
            "\(cookieA) /api/organizations": json(#"[{"uuid": "\#(orgA)", "capabilities": ["chat"]}]"#)]))
        // The list arrives as an object instead of an array: the Console changed its answer.
        let changed = make(sessions: [session("a")], transport: transport([
            "\(cookieA) /api/organizations": json(#"{"organizations": []}"#)]))

        // Act
        let results = [await none.accounts.connect(now: none.clock.now).result,
                       await ended.accounts.connect(now: ended.clock.now).result,
                       await chatOnly.accounts.connect(now: chatOnly.clock.now).result,
                       await changed.accounts.connect(now: changed.clock.now).result]

        // Assert
        XCTAssertEqual(results, [.noSignIn, .signInEnded, .noReadableOrganization,
                                 .problem(.formatChanged(rule: "console_organizations"))])
    }

    // Value: protects=a blocked data folder and a refused key end the press as such, with nothing stored;
    //   fails_when=they read as "no sign-in"; why_new=new provider; seam=none; no_claim=macOS itself (scripted store)
    func testAPressThatCannotReadChromeSaysWhatMacOSRefused() async {
        // Arrange
        let blocked = make(transport: transport([:]))
        blocked.cookies.fail(.dataBlocked)
        let refused = make(transport: transport([:]))
        refused.cookies.fail(.permissionNeeded)

        // Act
        let results = [await blocked.accounts.connect(now: blocked.clock.now).result,
                       await refused.accounts.connect(now: refused.clock.now).result]

        // Assert
        XCTAssertEqual(results, [.chromeDataBlocked, .permissionNeeded])
        XCTAssertEqual(blocked.secrets.callCount + refused.secrets.callCount, 0)
    }

    // Value: protects=Add Account with a Chrome cookie store that cannot be loaded ends as an unexpected error
    //   naming the store's code, with nothing stored; fails_when=it reads as "No Claude Console sign-in was found";
    //   why_new=the press test above covers a blocked folder and a refused key only; seam=none;
    //   no_claim=Chrome's real store (scripted error)
    func testAPressWithAnUnreadableChromeStoreIsAnUnexpectedErrorAndNotAMissingSignIn() async {
        // Arrange
        let fakes = make(transport: transport([:]))
        fakes.cookies.fail(.unreadable(code: "chrome:load_failed"))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .unexpected(code: "chrome:load_failed"))
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .unexpected, detail: "error=chrome:load_failed")])
        XCTAssertEqual(fakes.secrets.callCount, 0)
    }

    // Value: protects=a sign-in the Console rejects when its credits are asked for, after it listed the
    //   organizations, reads as an ended sign-in with the way to sign in again; fails_when=the press says
    //   "Couldn't reach Claude Console. Check the connection"; why_new=found by the coverage audit of this
    //   change; seam=none; no_claim=which status the Console really sends for such a sign-in
    func testASignInRejectedAfterItsOrganizationsWereListedReadsAsEnded() async {
        // Arrange: the list answers, and the credits of its one organization answer 401.
        let fakes = make(sessions: [session("a")], transport: transport([
            "\(cookieA) /api/organizations": organizations(orgA),
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": json("{}", status: 401)]))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .signInEnded)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .signInExpired, detail: nil)])
        XCTAssertEqual(outcome.snapshot, ProviderSnapshot())
        XCTAssertEqual(fakes.secrets.accounts, [])
    }

    // Value: protects=a press whose credits request the Console refuses with the code of an ended session says
    //   that the sign-in in Chrome ended, with the way to sign in again; fails_when=the press says the sign-in has
    //   no organization whose billing it can read; why_new=issue #16; seam=none; no_claim=that the Console sends
    //   this undocumented code at a press
    func testAPressWhoseCreditsAreRefusedForAnEndedSessionSaysTheSignInEnded() async {
        // Arrange: the list answers, and the credits of its one organization are refused for an ended session.
        let fakes = make(sessions: [session("a")], transport: transport([
            "\(cookieA) /api/organizations": organizations(orgA),
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": endedSession()]))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .signInEnded)
        XCTAssertEqual(fakes.secrets.accounts, [])
    }

    // Value: protects=an organization one profile can read stays readable when a later profile is refused;
    //   fails_when=the result depends on the order of Chrome's profiles; why_new=found by the outside review;
    //   seam=none; no_claim=real Console roles (scripted replies)
    func testAnOrganizationOneProfileCanReadIsNotChangedByAProfileThatIsRefused() async {
        // Arrange: profile a reads the organization, profile b is a member without billing access.
        var all = routes(cookieA, orgA)
        all["\(cookieB) /api/organizations"] = organizations(orgA)
        all["\(cookieB) /api/organizations/\(orgA)/prepaid/credits"] = json("{}", status: 403)
        let fakes = make(sessions: [session("a"), session("b")], transport: transport(all))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)
        let stored = try? fakes.secrets.load("claude-console:\(orgA)")

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 1, overLimit: 0, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.problems, [:])
        XCTAssertEqual(String(decoding: stored ?? Data(), as: UTF8.self).contains("fake-session-a"), true)
    }

    // Value: protects=a press as a member without billing access leaves an account alone whose stored sign-in
    //   still works; fails_when=the working card is marked "cannot read billing"; why_new=found by the outside
    //   review; seam=none; no_claim=real Console roles (scripted replies)
    func testAPressWithoutBillingAccessLeavesAWorkingAccountAlone() async {
        // Arrange: the account was added with sign-in a; Chrome now holds sign-in b, which is refused.
        var all = routes(cookieA, orgA)
        all["\(cookieB) /api/organizations"] = organizations(orgA)
        all["\(cookieB) /api/organizations/\(orgA)/prepaid/credits"] = json("{}", status: 403)
        let fakes = make(sessions: [session("a")], transport: transport(all))
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        fakes.cookies.hold([session("b")])

        // Act
        let press = await fakes.accounts.connect(now: fakes.clock.now)
        let refresh = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(press.result, .noReadableOrganization)
        XCTAssertEqual(press.snapshot.problems, [:])
        XCTAssertEqual(refresh.events, [ProviderEvent(account: 1, code: .ready, detail: nil)])
    }

    // Value: protects=with eight accounts stored a ninth is not added and the press says so;
    //   fails_when=the list grows without limit or the press reports nothing; why_new=found by the outside
    //   review; seam=none; no_claim=none beyond protects
    func testANinthAccountIsNotAddedAndThePressSaysTheLimitIsReached() async {
        // Arrange
        var all: [String: HTTPReply] = [:]
        var sessions: [SiteCookieSession] = []
        for index in 1...9 {
            let organization = "0000000\(index)-0000-4000-8000-000000000000"
            all.merge(routes("sessionKey=fake-session-\(index)", organization)) { $1 }
            sessions.append(session("\(index)"))
        }
        let fakes = make(sessions: Array(sessions.prefix(8)), transport: transport(all))
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        fakes.cookies.hold([sessions[8]])

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .overLimit(count: 1))
        XCTAssertEqual(outcome.snapshot.cards.count, 8)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .unavailable, detail: "status=account_limit")])
    }

    // Value: protects=with eight accounts, removing one and pressing Add Account adds the new account, also when
    //   the removed account's sign-in comes first in Chrome; fails_when=the removed account takes the free place
    //   back and the new one hits the limit; why_new=issue #16, found by Devin's review of #15; seam=none;
    //   no_claim=the order of real Chrome profiles
    func testAtTheLimitANewAccountTakesThePlaceOfOneJustRemoved() async {
        // Arrange: eight accounts; the first is removed; Chrome holds its sign-in first and a ninth account's next.
        var all: [String: HTTPReply] = [:]
        var sessions: [SiteCookieSession] = []
        var organizations: [String] = []
        for index in 1...9 {
            let organization = "0000000\(index)-0000-4000-8000-000000000000"
            all.merge(routes("sessionKey=fake-session-\(index)", organization)) { $1 }
            sessions.append(session("\(index)"))
            organizations.append(organization)
        }
        let fakes = make(sessions: Array(sessions.prefix(8)), transport: transport(all))
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        _ = await fakes.accounts.remove(organizations[0])
        fakes.cookies.hold([sessions[0], sessions[8]])

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 1, overLimit: 1, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), Array(organizations[1...8]))
    }

    // Value: protects=an account removed since the last press comes back at the next press while there is room;
    //   fails_when=a removal by mistake cannot be undone with Add Account; why_new=issue #16: a removed account now
    //   waits for the new ones; seam=none; no_claim=none beyond protects
    func testAnAccountRemovedSinceTheLastPressComesBackWhileThereIsRoom() async {
        // Arrange
        let (fakes, _) = await twoAccounts()
        _ = await fakes.accounts.remove(orgA)

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 1, overLimit: 0, unchecked: 0))
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), [orgB, orgA])
    }

    // Value: protects=a press stops asking after 45 seconds, keeps what it added and counts the rest as not
    //   checked; fails_when=a slow host holds the press open; why_new=found by the outside review; seam=none;
    //   no_claim=real waiting (clock moved by the scripted transport)
    func testAPressStopsAfterFortyFiveSecondsAndKeepsWhatItAdded() async {
        // Arrange: answering the first profile takes 50 seconds on the clock.
        let clock = ManualClock()
        let all = routes(cookieA, orgA).merging(routes(cookieB, orgB)) { $1 }
        let slow = ScriptedSiteTransport { request in
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            if request.url?.path.hasSuffix("/prepaid/credits") == true { clock.advance(50) }
            return all["\(cookie) \(request.url?.path ?? "")"] ?? HTTPReply(status: 404)
        }
        let accounts = ClaudeConsoleAccounts(defaults: isolatedDefaults(), secrets: CountingSecretStore(),
                                             cookies: ScriptedSiteCookieStore([session("a"), session("b")]),
                                             transport: slow, userAgent: "MyUsage/9.9.9", clock: { clock.now })

        // Act
        let outcome = await accounts.connect(now: clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 1, overLimit: 0, unchecked: 1))
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), [orgA])
    }

    // Value: protects=an account whose sign-in could not be saved is not listed; fails_when=a card stays
    //   that can never be refreshed, or a Keychain item stays without a card; why_new=found by the outside
    //   review; seam=none; no_claim=the real Keychain (scripted failure)
    func testAnAccountWhoseSignInCannotBeSavedIsNotListed() async {
        // Arrange
        let fakes = make(sessions: [session("a")], transport: transport(routes(cookieA, orgA)))
        fakes.secrets.failSaves(with: .failed(code: "keychain:add:-25299"))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .unexpected(code: "keychain:add:-25299"))
        XCTAssertEqual(outcome.snapshot, ProviderSnapshot())
        XCTAssertNil(fakes.defaults.data(forKey: ClaudeConsoleAccounts.listKey))
    }

    // Value: protects=a renewal whose Keychain save fails keeps the account and its card, marked as a sign-in
    //   that ended; fails_when=the account is deleted with its card, or the card claims a sign-in that works;
    //   why_new=testAnAccountWhoseSignInCannotBeSavedIsNotListed covers a new account only; seam=none;
    //   no_claim=the real Keychain's delete-then-add (the counting store keeps the old item on a failed save)
    func testARenewalWhoseSignInCannotBeSavedKeepsTheCardAndMarksTheSignInEnded() async {
        // Arrange: the first press adds the account; the Keychain refuses the save of the second press.
        let fakes = make(sessions: [session("a")],
                         transport: transport(routes(cookieA, orgA, email: "fake-a@example.invalid")))
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        fakes.secrets.failSaves(with: .failed(code: "keychain:add:-25299"))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .unexpected(code: "keychain:add:-25299"))
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["fake-a@example.invalid"])
        XCTAssertEqual(outcome.snapshot.problems, [orgA: .signInEnded])
        XCTAssertTrue(outcome.snapshot.connected)
    }

    // Value: protects=the sign-in is kept in the Keychain only: preferences hold the card and no cookie value;
    //   fails_when=a session is written to preferences; why_new=new stored records; seam=none; no_claim=the real Keychain (memory store)
    func testPreferencesHoldTheCardAndNoCookieValue() async throws {
        // Arrange
        let fakes = make(sessions: [session("a")],
                         transport: transport(routes(cookieA, orgA, email: "fake-a@example.invalid")))

        // Act
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        let preferences = String(decoding: try XCTUnwrap(fakes.defaults.data(forKey: ClaudeConsoleAccounts.listKey)),
                                 as: UTF8.self)
        let keychain = String(decoding: fakes.secrets.allBytes, as: UTF8.self)

        // Assert
        XCTAssertTrue(preferences.contains("fake-a@example.invalid"))
        XCTAssertFalse(preferences.contains("fake-session-a"))
        XCTAssertTrue(keychain.contains("fake-session-a"))
    }

    /// Adds account a through a press, then stores beside it an entry of account b that this build cannot read:
    /// its problem is a case that a later version might add. Chrome's sign-in b reads organization b.
    private func accountBesideAnEntryThisBuildCannotRead() async throws -> Fakes {
        let all = routes(cookieA, orgA, email: "fake-a@example.invalid").merging(routes(cookieB, orgB)) { $1 }
        let fakes = make(sessions: [session("a")], transport: transport(all))
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        let stored = try XCTUnwrap(fakes.defaults.data(forKey: ClaudeConsoleAccounts.listKey))
        var entries = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [Any])
        entries.append(["id": orgB, "name": "Fake Org Two", "problem": ["fakeLaterProblem": [String: Any]()]])
        fakes.defaults.set(try JSONSerialization.data(withJSONObject: entries), forKey: ClaudeConsoleAccounts.listKey)
        return fakes
    }

    /// Each entry of the stored list as `<id> <case of its problem>`, or `<id> none`, read as plain JSON.
    private func storedEntries(_ defaults: UserDefaults) throws -> [String] {
        let stored = try XCTUnwrap(defaults.data(forKey: ClaudeConsoleAccounts.listKey))
        let entries = try XCTUnwrap(JSONSerialization.jsonObject(with: stored) as? [[String: Any]])
        return entries.map { entry in
            "\(entry["id"] as? String ?? "?") \((entry["problem"] as? [String: Any])?.keys.sorted().first ?? "none")"
        }
    }

    // Value: protects=a stored account this build cannot read, as a later version may write one, leaves the other
    //   accounts on screen; fails_when=one unknown problem or card hides every account until the later version
    //   runs again; why_new=issue #16; seam=preferences; no_claim=what a later version will really store
    func testAStoredAccountThisBuildCannotReadHidesOnlyItself() async throws {
        // Arrange
        let fakes = try await accountBesideAnEntryThisBuildCannotRead()

        // Act
        let snapshot = await fakes.accounts.snapshot()

        // Assert
        XCTAssertEqual(snapshot.cards.map(\.id), [orgA])
        XCTAssertTrue(snapshot.connected)
    }

    // Value: protects=an entry this build cannot read is still stored after this build writes the list, so the
    //   version that wrote it finds its account again; fails_when=a press of an earlier build drops a later
    //   version's account for good; why_new=issue #16; seam=preferences; no_claim=the later version's own reading
    func testAStoredAccountThisBuildCannotReadIsKeptWhenTheListIsWritten() async throws {
        // Arrange
        let fakes = try await accountBesideAnEntryThisBuildCannotRead()

        // Act: a press renews account a and writes the list.
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .renewed(count: 1, unchecked: 0))
        XCTAssertEqual(try storedEntries(fakes.defaults), ["\(orgA) none", "\(orgB) fakeLaterProblem"])
    }

    // Value: protects=an account this build adds under the id of an entry it cannot read takes that entry's place
    //   and is not listed twice; fails_when=the later version finds two accounts with one id; why_new=issue #16;
    //   seam=preferences; no_claim=none beyond protects
    func testAnAccountAddedUnderTheIdOfAnEntryThisBuildCannotReadTakesItsPlace() async throws {
        // Arrange: Chrome now holds sign-in b as well.
        let fakes = try await accountBesideAnEntryThisBuildCannotRead()
        fakes.cookies.hold([session("a"), session("b")])

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.result, .added(count: 1, overLimit: 0, unchecked: 0))
        XCTAssertEqual(try storedEntries(fakes.defaults), ["\(orgA) none", "\(orgB) none"])
    }

    // Value: protects=two accounts whose organizations share a name can be told apart, by a part of their ids on
    //   the line under the title; fails_when=two cards read alike; why_new=new provider; the line of its own: issue
    //   #16; seam=none; no_claim=the Console's real names
    func testTwoAccountsWithTheSameOrganizationNameAreToldApartByTheirIds() async {
        // Arrange: the label request fails for both, so the organization's name is the title.
        let all = routes(cookieA, orgA).merging(routes(cookieB, orgB)) { $1 }
        let fakes = make(sessions: [session("a"), session("b")], transport: transport(all))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["Fake Individual Org", "Fake Individual Org"])
        XCTAssertEqual(outcome.snapshot.cards.map(\.subtitle), ["aaaa", "bbbb"])
    }

    // Value: protects=two organizations that one sign-in reads are told apart by their names, each on a line of
    //   its own under the address; fails_when=both cards carry the same address with four characters of an id, or
    //   the name follows the address in the title, where a long address cuts it short; why_new=found by the
    //   outside design review; the line of its own: issue #16; seam=none; no_claim=the Console's real names
    func testTwoOrganizationsUnderOneAddressAreToldApartByTheirNames() async {
        // Arrange: one sign-in reads two organizations, and its address is the title of both.
        let list = json(#"[{"uuid": "\#(orgA)", "name": "Fake Org One", "capabilities": ["api", "api_individual"]}, {"uuid": "\#(orgB)", "name": "Fake Org Two", "capabilities": ["api", "api_individual"]}]"#)
        let fakes = make(sessions: [session("a")], transport: transport([
            "\(cookieA) /api/organizations": list,
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": credits(),
            "\(cookieA) /api/organizations/\(orgB)/prepaid/credits": credits(),
            "\(cookieA) /api/bootstrap": bootstrap("fake-a@example.invalid")]))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.cards.map(\.title), ["fake-a@example.invalid", "fake-a@example.invalid"])
        XCTAssertEqual(outcome.snapshot.cards.map(\.subtitle), ["Fake Org One", "Fake Org Two"])
    }

    // Value: protects=under one address each organization keeps its own name, and only a name that is missing or
    //   repeated gets a part of the id; fails_when=one repeated name sends every card of the address back to ids;
    //   why_new=issue #16; seam=none; no_claim=the Console's real names
    func testOneRepeatedOrganizationNameLeavesTheOtherNamesAlone() async {
        // Arrange: one sign-in reads four organizations: Research, Operations twice, and one without a name.
        let orgC = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        let orgD = "dddddddd-dddd-4ddd-8ddd-dddddddddddd"
        let list = json(#"[{"uuid": "\#(orgA)", "name": "Research", "capabilities": ["api"]}, {"uuid": "\#(orgB)", "name": "Operations", "capabilities": ["api"]}, {"uuid": "\#(orgC)", "name": "Operations", "capabilities": ["api"]}, {"uuid": "\#(orgD)", "capabilities": ["api"]}]"#)
        var all = ["\(cookieA) /api/organizations": list, "\(cookieA) /api/bootstrap": bootstrap("fake-a@example.invalid")]
        for organization in [orgA, orgB, orgC, orgD] {
            all["\(cookieA) /api/organizations/\(organization)/prepaid/credits"] = credits()
        }
        let fakes = make(sessions: [session("a")], transport: transport(all))

        // Act
        let outcome = await fakes.accounts.connect(now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.cards.map(\.subtitle), ["Research", "Operations · bbbb", "Operations · cccc", "dddd"])
    }

    // MARK: The cost of today and yesterday

    // Value: protects=a refresh colours the gauge with what the account spent today and yesterday; fails_when=the cost
    //   is not asked for, or its answer does not reach the card; why_new=#94; seam=none; no_claim=that the real
    //   Console accepts the request (scripted replies)
    func testARefreshShowsWhatTheAccountSpentTodayAndYesterday() async throws {
        // Arrange: the clock stands at 2026-11-30T00:53:20Z; the calendar's days are UTC days.
        var all = routes(cookieA, orgA, left: 9_213)
        all["\(cookieA) \(Self.costPath)"] = json("""
        {"data": [
          {"starting_at": "2026-11-30T00:00:00Z", "cost": {"currency": "USD", "amount": "1230.000000"}},
          {"starting_at": "2026-11-29T22:00:00Z", "cost": {"currency": "USD", "amount": "410.000000"}}
        ], "data_refreshed_at": "2026-11-30T00:23:00Z"}
        """)
        let scripted = transport(all)
        let clock = ManualClock()
        let accounts = ClaudeConsoleAccounts(defaults: isolatedDefaults(), secrets: CountingSecretStore(),
                                             cookies: ScriptedSiteCookieStore([session("a")]), transport: scripted,
                                             userAgent: "MyUsage/9.9.9", clock: { clock.now }, calendar: utcCalendar)
        _ = await accounts.connect(now: clock.now)

        // Act
        let outcome = await accounts.refresh(.refresh, now: clock.now)

        // Assert
        guard case .meter(_, _, "$92.13 left", _, _, _, let recent?) = outcome.snapshot.cards.first?.lines.first else {
            return XCTFail("The grant's row carries no spend")
        }
        XCTAssertEqual(recent.days.map(\.value), ["$12.30", "$4.10"])
        XCTAssertEqual(recent.days[0].percent, 6.15, accuracy: 0.0001)
        XCTAssertEqual(recent.days[1].percent, 2.05, accuracy: 0.0001)
        XCTAssertEqual(recent.through, Date(timeIntervalSince1970: 1_795_998_180))
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil)])
    }

    // Value: protects=an account keeps its fresh balance and its sign-in when only the cost is refused, and the log says
    //   why; fails_when=a 401 or 429 of the cost ends the sign-in, marks the card or holds back the next read;
    //   why_new=#94, an optional request behind the required one; seam=none; no_claim=the Console's real refusals
    func testARefusedCostLeavesTheBalanceAndTheSignInAndNamesItselfInTheLog() async {
        // Arrange
        let refusals: [(reply: HTTPReply, detail: String)] = [
            (json("{}", status: 401), "cost=http_401"),
            (json("{}", status: 403), "cost=403"),
            (endedSession(), "cost=session_invalid"),
            (json("{}", status: 429, headers: ["Retry-After": "600"]), "cost=429"),
            (json("{}", status: 500), "cost=500"),
            (json(#"{"rows": []}"#), "cost=console_cost"),
            (json(#"{"data": [], "data_refreshed_at": null}"#), "cost=no_data")
        ]

        for refusal in refusals {
            var all = routes(cookieA, orgA, left: 5_000)
            all["\(cookieA) \(Self.costPath)"] = refusal.reply
            let fakes = make(sessions: [session("a")], transport: transport(all))
            _ = await fakes.accounts.connect(now: fakes.clock.now)

            // Act: the second read is one the owner did not ask for, which a 429 wait would skip.
            let first = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)
            let second = await fakes.accounts.refresh(.scheduled, now: fakes.clock.now)

            // Assert
            XCTAssertEqual(first.snapshot.problems, [:], refusal.detail)
            XCTAssertEqual(leftOnEachCard(first.snapshot.cards), ["$50.00 left"], refusal.detail)
            XCTAssertEqual(first.events, [ProviderEvent(account: 1, code: .ready, detail: refusal.detail)])
            XCTAssertEqual(second.events, first.events)
        }
    }

    // MARK: Refresh and Remove

    /// Adds account a and b through one press and returns the fakes with a transport that can be re-scripted.
    private func twoAccounts(_ extra: [String: HTTPReply] = [:]) async -> (Fakes, ScriptedSiteTransport) {
        let all = routes(cookieA, orgA).merging(routes(cookieB, orgB)) { $1 }
        let scripted = transport(all)
        let fakes = make(sessions: [session("a"), session("b")], transport: scripted)
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        if !extra.isEmpty { scripted.answer(routeHandler(all.merging(extra) { $1 })) }
        return (fakes, scripted)
    }

    private func routeHandler(_ routes: [String: HTTPReply]) -> @Sendable (URLRequest) throws -> HTTPReply {
        { request in
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? "", path = request.url?.path ?? ""
            let nothingSpent = HTTPReply(status: 200, body: Data(#"{"data": [], "data_refreshed_at": "2026-11-30T00:00:00Z"}"#.utf8))
            return routes["\(cookie) \(path)"] ?? (path == Self.costPath ? nothingSpent : HTTPReply(status: 404))
        }
    }

    /// Adds accounts a and b with $200.00 left each. At a refresh a's credits wait at the returned gate until the
    /// test opens it, and b's answer at once with $50.00 left.
    private func accountsWithASlowFirstAccount() async -> (ClaudeConsoleAccounts, Gate, ManualClock) {
        let all = routes(cookieA, orgA).merging(routes(cookieB, orgB)) { $1 }
        let scripted = transport(all)
        let hooked = HookedSiteTransport(scripted)
        let clock = ManualClock()
        let accounts = ClaudeConsoleAccounts(defaults: isolatedDefaults(), secrets: CountingSecretStore(),
                                             cookies: ScriptedSiteCookieStore([session("a"), session("b")]),
                                             transport: hooked, userAgent: "MyUsage/9.9.9", clock: { clock.now })
        _ = await accounts.connect(now: clock.now)
        scripted.answer(routeHandler(all.merging(
            ["\(cookieB) /api/organizations/\(orgB)/prepaid/credits": credits(left: 5_000)]) { $1 }))
        let gate = Gate()
        let slowPath = "/api/organizations/\(orgA)/prepaid/credits"
        hooked.beforeAnswering { request in
            if request.url?.path == slowPath { await gate.wait() }
        }
        return (accounts, gate, clock)
    }

    /// What is left on the first row of each card, in the order of the cards.
    private func leftOnEachCard(_ cards: [QuotaCard]) -> [String] {
        cards.map { card in
            guard case .meter(_, _, let value, _, _, _, _) = card.lines.first else { return "" }
            return value
        }
    }

    // Value: protects=one slow account does not hold back the other cards: each card changes as soon as its own
    //   read has ended, in its own place; fails_when=the accounts are read one after the other, or the section
    //   shows nothing until the last read ends; why_new=issue #16; seam=none; no_claim=real network timing
    //   (account a's request waits at a gate that the test opens)
    @MainActor func testASlowAccountDoesNotHoldBackTheOtherAccountsCard() async throws {
        // Arrange
        let (accounts, gate, clock) = await accountsWithASlowFirstAccount()
        let model = ProviderModel(source: accounts, text: ClaudeConsole.text, now: { clock.now },
                                  openInChrome: { _ in .opened }, openSettings: { _ in true }, version: "9.9.9",
                                  recordDiagnostic: { _ in })
        await model.restore().value

        // Act
        let read = try XCTUnwrap(model.refresh())
        await settle { self.leftOnEachCard(model.cards) == ["$200.00 left", "$50.00 left"] }
        let whileAWaits = leftOnEachCard(model.cards)
        gate.open()
        await read.value

        // Assert
        XCTAssertEqual(whileAWaits, ["$200.00 left", "$50.00 left"])
        XCTAssertEqual(model.cards.map(\.id), [orgA, orgB])
    }

    // Value: protects=the log lines of a refresh name the accounts in the order of their cards, also when a later
    //   account's read ends first; fails_when=the lines follow the order in which the reads ended;
    //   why_new=issue #16: the reads now run at the same time; seam=none; no_claim=the unified log itself
    @MainActor func testTheLogOfARefreshKeepsTheOrderOfTheCardsWhenALaterAccountEndsFirst() async {
        // Arrange
        let (accounts, gate, clock) = await accountsWithASlowFirstAccount()
        var shown: [ProviderSnapshot] = []

        // Act: b's read ends and is shown before a's request is let through.
        let refresh = Task { await accounts.refresh(.refresh, now: clock.now) { shown.append($0) } }
        await settle { !shown.isEmpty }
        gate.open()
        let outcome = await refresh.value

        // Assert
        XCTAssertEqual(leftOnEachCard(shown.first?.cards ?? []), ["$200.00 left", "$50.00 left"])
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil),
                                        ProviderEvent(account: 2, code: .ready, detail: nil)])
    }

    // Value: protects=an ended sign-in dims that account only and keeps its last reading; fails_when=the
    //   other account's card changes or the reading disappears; why_new=new provider; seam=none; no_claim=the Console's real status codes
    func testAnEndedSignInMarksThatAccountOnlyAndKeepsItsLastReading() async {
        // Arrange
        let (fakes, _) = await twoAccounts(["\(cookieB) /api/organizations/\(orgB)/prepaid/credits": json("{}", status: 401)])

        // Act
        let outcome = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems, [orgB: .signInEnded])
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), [orgA, orgB])
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil),
                                        ProviderEvent(account: 2, code: .signInExpired, detail: "status=http_401")])
    }

    // Value: protects=a 403 on the credits is told apart by the organization list: readable list means no
    //   billing access, refused list an ended sign-in, a busy list unavailable; fails_when=a server hiccup
    //   sends the owner to sign in again; why_new=found by the outside review; seam=none; no_claim=the Console's real status codes
    func testAForbiddenAnswerIsToldApartByTheOrganizationList() async {
        // Arrange
        let forbidden = ["\(cookieA) /api/organizations/\(orgA)/prepaid/credits": json("{}", status: 403)]
        let (denied, _) = await twoAccounts(forbidden)
        let (ended, _) = await twoAccounts(forbidden.merging(["\(cookieA) /api/organizations": json("{}", status: 403)]) { $1 })
        let (busy, _) = await twoAccounts(forbidden.merging(["\(cookieA) /api/organizations": json("{}", status: 503)]) { $1 })

        // Act
        let problems = [await denied.accounts.refresh(.refresh, now: denied.clock.now).snapshot.problems[orgA],
                        await ended.accounts.refresh(.refresh, now: ended.clock.now).snapshot.problems[orgA],
                        await busy.accounts.refresh(.refresh, now: busy.clock.now).snapshot.problems[orgA]]

        // Assert
        XCTAssertEqual(problems, [.accessDenied, .signInEnded, .unavailable(status: "503")])
    }

    // Value: protects=a refused credits request whose body names an ended session reads as an ended sign-in
    //   without a second request; fails_when=every ended session costs a request for the organization list, or the
    //   code is not read and a list that still answers turns the card into "cannot read billing"; why_new=issue
    //   #16; seam=none; no_claim=that the Console keeps sending this undocumented code (without it the list is
    //   asked as before, see testAForbiddenAnswerIsToldApartByTheOrganizationList)
    func testARefusalThatNamesAnEndedSessionReadsAsEndedWithoutASecondRequest() async {
        // Arrange: a's credits are refused for an ended session; its organization list would still answer.
        let (fakes, scripted) = await twoAccounts(["\(cookieA) /api/organizations/\(orgA)/prepaid/credits": endedSession()])
        let sentByThePress = scripted.requests.count

        // Act
        let outcome = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)

        // Assert
        let sentWithSignInA = scripted.requests.dropFirst(sentByThePress)
            .filter { $0.value(forHTTPHeaderField: "Cookie") == cookieA }.map { $0.url?.path ?? "" }
        XCTAssertEqual(outcome.snapshot.problems[orgA], .signInEnded)
        XCTAssertEqual(sentWithSignInA, ["/api/organizations/\(orgA)/prepaid/credits"])
    }

    // Value: protects=a bot-challenge page reads as unavailable, never as an ended sign-in; fails_when=a
    //   challenge sends the owner to sign in again; why_new=engineering review; seam=none; no_claim=a real challenge page
    func testABotChallengeIsUnavailableAndNotAnEndedSignIn() async {
        // Arrange
        let (fakes, _) = await twoAccounts([
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": json("<html>", status: 403,
                                                                         headers: ["cf-mitigated": "challenge"])])

        // Act
        let outcome = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.problems[orgA], .unavailable(status: "challenge"))
    }

    // Value: protects=after a 429 the schedule leaves that account alone for as long as the server asked and
    //   Refresh still asks; fails_when=a rate-limited account is asked every 30 minutes regardless;
    //   why_new=new provider; seam=none; no_claim=the Console's real limits
    func testAfterARateLimitTheScheduleWaitsAndRefreshStillAsks() async {
        // Arrange
        let limited = ["\(cookieA) /api/organizations/\(orgA)/prepaid/credits": json("{}", status: 429,
                                                                                    headers: ["Retry-After": "600"])]
        let (fakes, scripted) = await twoAccounts(limited)
        _ = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)
        let creditsPath = "/api/organizations/\(orgA)/prepaid/credits"
        let before = scripted.paths.filter { $0 == creditsPath }.count

        // Act
        fakes.clock.advance(300)
        let scheduled = await fakes.accounts.refresh(.scheduled, now: fakes.clock.now)
        let afterSchedule = scripted.paths.filter { $0 == creditsPath }.count
        _ = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)
        let afterRefresh = scripted.paths.filter { $0 == creditsPath }.count

        // Assert
        XCTAssertEqual(scheduled.snapshot.problems[orgA], .unavailable(status: "429"))
        XCTAssertEqual(scheduled.events.first, ProviderEvent(account: 1, code: .unavailable, detail: "status=429"))
        XCTAssertEqual([afterSchedule - before, afterRefresh - afterSchedule], [0, 1])
    }

    // Value: protects=a Keychain item that is gone (with no replacement in Chrome) shows as an ended sign-in, and
    //   a Keychain that does not release the item is named as the cause without touching Chrome, so the card points
    //   at Add Account; fails_when=either hides the card or crashes the read, or a locked item reads as an error
    //   that only Refresh is offered for; why_new=found by the outside review; seam=none; no_claim=the real Keychain (scripted store)
    func testAMissingKeychainItemIsAnEndedSignInAndALockedKeychainIsNamedAsTheCause() async {
        // Arrange
        let (missing, _) = await twoAccounts()
        missing.secrets.drop("claude-console:\(orgA)")
        missing.cookies.hold([])
        let (locked, _) = await twoAccounts()
        locked.secrets.failLoads(with: .locked)

        // Act
        let problems = [await missing.accounts.refresh(.refresh, now: missing.clock.now).snapshot.problems[orgA],
                        await locked.accounts.refresh(.refresh, now: locked.clock.now).snapshot.problems[orgA]]

        // Assert
        XCTAssertEqual(problems, [.signInEnded, .keychainLocked])
        XCTAssertEqual(locked.cookies.readCount, 1)
    }

    // Value: protects=a 403 that is not the Console's own JSON refusal is reported as the status it is and
    //   keeps the sign-in; fails_when=a block page of the network in front of the Console sends the owner to
    //   sign in again, which cannot help; why_new=found by the pre-landing review: a 403 on both requests
    //   read as an ended sign-in whatever its body; seam=none; no_claim=a real block page (synthetic body)
    func testAForbiddenPageThatIsNotTheConsolesOwnRefusalIsNotAnEndedSignIn() async {
        // Arrange
        let page = json("<html>blocked</html>", status: 403)
        let (stored, _) = await twoAccounts(["\(cookieA) /api/organizations/\(orgA)/prepaid/credits": page,
                                             "\(cookieA) /api/organizations": page])
        let pressing = make(sessions: [session("a")], transport: transport(["\(cookieA) /api/organizations": page]))

        // Act
        let refreshed = await stored.accounts.refresh(.refresh, now: stored.clock.now)
        let pressed = await pressing.accounts.connect(now: pressing.clock.now)

        // Assert
        XCTAssertEqual(refreshed.snapshot.problems[orgA], .unavailable(status: "403"))
        XCTAssertEqual(pressed.result, .problem(.unavailable(status: "403")))
    }

    // Value: protects=a changed response and a silent network keep the last reading and name the cause;
    //   fails_when=the card shows wrong money or disappears; why_new=new provider; seam=none; no_claim=the Console's real changes
    func testAChangedResponseAndASilentNetworkKeepTheLastReading() async {
        // Arrange
        let (changed, _) = await twoAccounts(["\(cookieA) /api/organizations/\(orgA)/prepaid/credits": json(#"{"amount": "0"}"#)])
        let (silent, scripted) = await twoAccounts()
        scripted.answer { _ in throw URLError(.timedOut) }

        // Act
        let afterChange = await changed.accounts.refresh(.refresh, now: changed.clock.now)
        let afterSilence = await silent.accounts.refresh(.refresh, now: silent.clock.now)

        // Assert
        XCTAssertEqual(afterChange.snapshot.problems[orgA], .formatChanged(rule: "console_amount"))
        XCTAssertEqual(afterSilence.snapshot.problems, [orgA: .offline, orgB: .offline])
        XCTAssertEqual(afterSilence.snapshot.cards.count, 2)
        XCTAssertEqual(afterChange.events.first, ProviderEvent(account: 1, code: .formatChanged, detail: "rule=console_amount"))
    }

    // Value: protects=Remove takes that account's card and its Keychain item away and nothing else;
    //   fails_when=the sign-in stays in the Keychain or the other account goes too; why_new=new provider;
    //   seam=none; no_claim=the real Keychain (memory store)
    func testRemoveTakesThatAccountsCardAndKeychainItemAway() async {
        // Arrange
        let (fakes, _) = await twoAccounts()

        // Act
        let removal = await fakes.accounts.remove(orgA)
        let afterRefresh = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(removal.snapshot.cards.map(\.id), [orgB])
        XCTAssertNil(removal.kept)
        XCTAssertEqual(fakes.secrets.accounts, ["claude-console:\(orgB)"])
        XCTAssertEqual(afterRefresh.snapshot.cards.map(\.id), [orgB])
    }

    // Value: protects=a Remove whose sign-in the Keychain keeps leaves that account listed, so it can be
    //   removed again, and names the account's position and the Keychain's status; fails_when=the card goes
    //   while its sign-in stays in the Keychain; why_new=issue #17, found by the review of #15; seam=none;
    //   no_claim=the real Keychain (scripted store)
    func testARemovalWhoseSignInTheKeychainKeepsLeavesTheAccountListed() async {
        // Arrange
        let (fakes, _) = await twoAccounts()
        fakes.secrets.failDeletes(with: .failed(code: "keychain:delete:-25244"))

        // Act
        let removal = await fakes.accounts.remove(orgB)

        // Assert
        XCTAssertEqual(removal.snapshot.cards.map(\.id), [orgA, orgB])
        XCTAssertEqual(removal.kept, ProviderEvent(account: 2, code: .unexpected, detail: "error=keychain:delete:-25244"))
        XCTAssertEqual(fakes.secrets.accounts, ["claude-console:\(orgA)", "claude-console:\(orgB)"])
    }

    // Value: protects=an account removed while its refresh is on its way stays removed, with its Keychain
    //   item gone; fails_when=the late answer writes the card back or leaves a sign-in nothing shows;
    //   why_new=named by the outside review of the plan (O4); seam=none; no_claim=real timing (the removal
    //   runs inside the scripted request)
    func testAnAccountRemovedWhileItsRefreshIsOnItsWayStaysRemoved() async {
        // Arrange: two accounts; account a is removed while its credits request is on its way.
        let all = routes(cookieA, orgA).merging(routes(cookieB, orgB)) { $1 }
        let hooked = HookedSiteTransport(transport(all))
        let secrets = CountingSecretStore()
        let clock = ManualClock()
        let accounts = ClaudeConsoleAccounts(defaults: isolatedDefaults(), secrets: secrets,
                                             cookies: ScriptedSiteCookieStore([session("a"), session("b")]),
                                             transport: hooked, userAgent: "MyUsage/9.9.9", clock: { clock.now })
        _ = await accounts.connect(now: clock.now)
        let removed = orgA
        hooked.beforeAnswering { [accounts] request in
            if request.url?.path.contains(removed) == true { _ = await accounts.remove(removed) }
        }

        // Act
        let outcome = await accounts.refresh(.refresh, now: clock.now)

        // Assert
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), [orgB])
        XCTAssertEqual(outcome.snapshot.problems, [:])
        XCTAssertEqual(secrets.accounts, ["claude-console:\(orgB)"])
        XCTAssertEqual(outcome.events, [ProviderEvent(account: 1, code: .ready, detail: nil)])
    }

    // Value: protects=once an account is removed, the read that is on its way sends nothing more with its
    //   sign-in: no organization list after refused credits, and no label request after readable ones;
    //   fails_when=a removed account's sign-in still goes to the Console; why_new=issue #22, found by the
    //   review of #15; seam=none; no_claim=real timing (the removal runs inside the scripted request)
    func testAnAccountRemovedDuringItsReadSendsNothingMoreWithItsSignIn() async {
        // Arrange: a's credits are refused, so its read would ask for the organization list next; b has no known
        // address, so its read would ask for its label next. Each is removed while its credits request is on its way.
        let all = routes(cookieA, orgA).merging(routes(cookieB, orgB)) { $1 }
        let scripted = transport(all)
        let hooked = HookedSiteTransport(scripted)
        let clock = ManualClock()
        let accounts = ClaudeConsoleAccounts(defaults: isolatedDefaults(), secrets: CountingSecretStore(),
                                             cookies: ScriptedSiteCookieStore([session("a"), session("b")]),
                                             transport: hooked, userAgent: "MyUsage/9.9.9", clock: { clock.now })
        _ = await accounts.connect(now: clock.now)
        scripted.answer(routeHandler(all.merging(
            ["\(cookieA) /api/organizations/\(orgA)/prepaid/credits": json(#"{"type": "error"}"#, status: 403)]) { $1 }))
        let removing = [orgA, orgB]
        hooked.beforeAnswering { [accounts] request in
            for id in removing where request.url?.path == "/api/organizations/\(id)/prepaid/credits" {
                _ = await accounts.remove(id)
            }
        }
        let sentByThePress = scripted.requests.count

        // Act
        let outcome = await accounts.refresh(.refresh, now: clock.now)

        // Assert
        // The two reads run at the same time, so their requests may come in either order.
        let sent = scripted.requests.dropFirst(sentByThePress)
            .map { "\($0.value(forHTTPHeaderField: "Cookie") ?? "") \($0.url?.path ?? "")" }.sorted()
        XCTAssertEqual(sent, ["\(cookieA) /api/organizations/\(orgA)/prepaid/credits",
                              "\(cookieB) /api/organizations/\(orgB)/prepaid/credits"])
        XCTAssertEqual(outcome.snapshot, ProviderSnapshot())
    }

    // MARK: The press rule

    // Value: protects=with no account, launching, opening, Refresh and the schedule touch neither Chrome nor
    //   the Keychain nor the network; fails_when=anything is read before a press; why_new=new provider;
    //   seam=none; no_claim=the real stores (counting fakes)
    func testWithoutAnAccountNothingIsReadFromChromeTheKeychainOrTheNetwork() async {
        // Arrange
        let scripted = transport([:])
        let fakes = make(sessions: [session("a")], transport: scripted)

        // Act
        let snapshot = await fakes.accounts.snapshot()
        _ = await fakes.accounts.refresh(.scheduled, now: fakes.clock.now)
        _ = await fakes.accounts.refresh(.popover, now: fakes.clock.now)
        _ = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(snapshot, ProviderSnapshot())
        XCTAssertEqual(fakes.cookies.readCount, 0)
        XCTAssertEqual(fakes.secrets.callCount, 0)
        XCTAssertEqual(scripted.requests.count, 0)
    }

    // Value: protects=with accounts stored, Refresh and the schedule read with the stored sign-ins and never
    //   look in Chrome; fails_when=a background read opens Chrome's cookie store; why_new=new provider;
    //   seam=none; no_claim=the real cookie store (counting fake)
    func testWithAccountsStoredRefreshNeverLooksInChrome() async {
        // Arrange
        let (fakes, _) = await twoAccounts()
        let readsAfterThePress = fakes.cookies.readCount

        // Act
        _ = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)
        _ = await fakes.accounts.refresh(.scheduled, now: fakes.clock.now)
        _ = await fakes.accounts.snapshot()

        // Assert
        XCTAssertEqual(readsAfterThePress, 1)
        XCTAssertEqual(fakes.cookies.readCount, 1)
    }

    // MARK: Persistent dedicated Chrome sign-in (#88)

    // Value: protects=pressing Add Account with Chrome isolated sign-in enabled always checks Safe Storage access
    //   and launches the persistent dedicated Chrome profile without ever reading main Chrome (for 0 accounts,
    //   additional accounts, broken accounts, and removed accounts), connectIsolated imports ONLY from that dedicated
    //   directory, and denied Safe Storage access aborts cleanly without launching Chrome;
    //   fails_when=Add Account imports main Chrome's sessionKey (coupling MyUsage to main Chrome logouts) or skips
    //   Safe Storage authorization before opening dedicated Chrome; why_new=Issue #88 persistent dedicated profile;
    //   seam=ScriptedSiteCookieStore; no_claim=live Chrome process
    func testPersistentIsolatedSignInRoutesExclusivelyToDedicatedDirectoryAndChecksSafeStorage() async {
        // Arrange
        let orgC = "cccccccc-cccc-4ccc-8ccc-cccccccccccc"
        let cookieC = "sessionKey=fake-session-c"
        let cookieARenewed = "sessionKey=fake-session-a2"
        let allRoutes = routes(cookieA, orgA, email: "fake-a@example.invalid")
            .merging(routes(cookieB, orgB, email: "fake-b@example.invalid")) { $1 }
            .merging(routes(cookieC, orgC, email: "fake-c@example.invalid")) { $1 }
            .merging(routes(cookieARenewed, orgA, email: "fake-a@example.invalid")) { $1 }
        let scripted = transport(allRoutes)
        // Put sessions A and C in main Chrome to prove connect() never reads or imports them.
        let cookies = ScriptedSiteCookieStore([session("a"), session("c")], supportsIsolatedSignIn: true)
        let secrets = CountingSecretStore()
        let defaults = isolatedDefaults()
        let clock = ManualClock()
        let accounts = ClaudeConsoleAccounts(defaults: defaults, secrets: secrets, cookies: cookies, transport: scripted,
                                             userAgent: "MyUsage/1.14.0", clock: { clock.now })
        let persistentDir = URL(fileURLWithPath: "/tmp/myusage-persistent-accounts-test/ClaudeConsole", isDirectory: true)

        // Act 1: 0 accounts -> Add Account checks Safe Storage and launches persistent Chrome with 0 main-Chrome reads.
        let firstPress = await accounts.connect(now: clock.now)
        cookies.holdIsolated([session("a")], in: persistentDir)
        let firstImport = await accounts.connectIsolated(in: persistentDir, now: clock.now)

        // Act 2: Account A is connected -> pressing Add Account again routes to persistent Chrome and adds B without
        // touching A or reviving unrelated C from main Chrome.
        let secondPress = await accounts.connect(now: clock.now)
        cookies.holdIsolated([session("b")], in: persistentDir)
        let secondImport = await accounts.connectIsolated(in: persistentDir, now: clock.now)

        // Act 3: Expire A -> pressing Add Account STILL launches persistent Chrome (never reading main Chrome),
        // and signing in with renewed a2 inside persistentDir repairs A while keeping B intact.
        var expiredARoutes = allRoutes
        expiredARoutes["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = endedSession()
        expiredARoutes["\(cookieA) /api/organizations"] = endedSession()
        scripted.answer(routeHandler(expiredARoutes))
        _ = await accounts.refresh(.refresh, now: clock.now)
        let repairPress = await accounts.connect(now: clock.now)
        cookies.holdIsolated([session("a2")], in: persistentDir)
        let repairImport = await accounts.connectIsolated(in: persistentDir, now: clock.now)

        // Act 4: Safe Storage denied -> connect() surfaces .permissionNeeded and does NOT launch Chrome.
        cookies.failSafeStorageAccess(.permissionNeeded)
        let deniedPress = await accounts.connect(now: clock.now)

        // Assert
        XCTAssertEqual(
            accounts.isolatedSignInMode,
            .persistent(name: "ClaudeConsole", clearCookieHosts: ["claude.com", "claude.ai", "anthropic.com"], waitLimit: 600)
        )
        XCTAssertTrue(firstPress.launchIsolatedSignIn)
        XCTAssertEqual(firstImport.result, .added(count: 1, overLimit: 0, unchecked: 0))
        XCTAssertEqual(firstImport.snapshot.cards.map(\.id), [orgA])
        XCTAssertTrue(secondPress.launchIsolatedSignIn)
        XCTAssertEqual(secondImport.result, .added(count: 1, overLimit: 0, unchecked: 0))
        XCTAssertEqual(secondImport.snapshot.cards.map(\.id), [orgA, orgB])
        XCTAssertEqual(secondImport.snapshot.problems, [:])
        XCTAssertTrue(repairPress.launchIsolatedSignIn)
        XCTAssertEqual(repairImport.result, .renewed(count: 1, unchecked: 0))
        XCTAssertEqual(repairImport.snapshot.problems, [:])
        XCTAssertFalse(deniedPress.launchIsolatedSignIn)
        XCTAssertEqual(deniedPress.result, .permissionNeeded)
        XCTAssertEqual(cookies.readCount, 0, "Main Chrome must never be read when persistent isolated sign-in is enabled.")
        XCTAssertEqual(cookies.safeStorageCheckCount, 4)
        XCTAssertEqual(cookies.isolatedReads.map(\.1), [false, false, false])
        let stamp = await accounts.signInStamp()
        XCTAssertNil(stamp, "Persistent isolated sign-in must not enumerate main Chrome's cookie-file stamp.")
    }

    func testToppedUpAccountRecoversDepletedUltraGrantFromInvoicesAndKeepsCardWhenInvoicesUnavailable() async {
        // Arrange
        let toppedUpCredits = json("""
        {
          "amount": 351,
          "currency": "USD",
          "promo_tranches": [],
          "tranches": [
            {
              "name": "Purchased credit",
              "granted_amount_minor_units": 500,
              "remaining_amount_minor_units": 350,
              "expires_at": "2099-12-08T00:00:00Z"
            }
          ],
          "past_credits": {
            "credits": [
              {
                "id": "prior_max",
                "name": "API credit (Max)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 10000,
                "ended_at": "2026-11-10T00:00:00Z"
              }
            ]
          }
        }
        """)
        let ultraInvoices = json("""
        {
          "invoices": [
            {
              "id": "inv_ultra_active",
              "type": "free_credits",
              "name": "API credit (Ultra)",
              "amount": 20000,
              "currency": "USD",
              "invoice_status": "free",
              "effective_at": "2020-01-01T00:00:00Z",
              "expires_at": "2099-01-21T00:00:00Z"
            }
          ]
        }
        """)
        let initialRoutes: [String: HTTPReply] = [
            "\(cookieA) /api/organizations": organizations(orgA),
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": toppedUpCredits,
            "\(cookieA) /api/organizations/\(orgA)/invoices": ultraInvoices,
            "\(cookieA) /api/bootstrap": bootstrap("fake-a@example.invalid")
        ]
        let scripted = transport(initialRoutes)
        let fakes = make(sessions: [session("a")], transport: scripted)

        // Act
        let connected = await fakes.accounts.connect(now: fakes.clock.now)
        var degradedRoutes = initialRoutes
        degradedRoutes["\(cookieA) /api/organizations/\(orgA)/invoices"] = json("{}", status: 503)
        degradedRoutes["\(cookieA) \(Self.costPath)"] = json("{}", status: 503)
        scripted.answer(routeHandler(degradedRoutes))
        let refreshedWhenInvoicesDown = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)
        var rateLimitedInvoicesRoutes = initialRoutes
        rateLimitedInvoicesRoutes["\(cookieA) /api/organizations/\(orgA)/invoices"] = json(
            "{}", status: 429, headers: ["Retry-After": "600"]
        )
        scripted.answer(routeHandler(rateLimitedInvoicesRoutes))
        let refreshedWhenInvoicesRateLimited = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)
        let requestsAfter429 = scripted.requests.count
        fakes.clock.advance(300)
        _ = await fakes.accounts.refresh(.scheduled, now: fakes.clock.now)
        let requestsAfterScheduledDuring429 = scripted.requests.count

        // Verify optional invoice supplementation runs only after mandatory credits imports so a slow invoice call
        // on orgA cannot starve orgB's mandatory import during Add Account.
        let budgetClock = ManualClock()
        let twoAccountRoutes = initialRoutes
            .merging(routes(cookieB, orgB, email: "fake-b@example.invalid")) { $1 }
        let budgetTransport = ScriptedSiteTransport { request in
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            let path = request.url?.path ?? ""
            if path == "/api/organizations/\(self.orgA)/invoices" {
                budgetClock.advance(ClaudeConsoleAccounts.pressLimit)
                return HTTPReply(status: 503)
            }
            return twoAccountRoutes["\(cookie) \(path)"] ?? HTTPReply(status: 404)
        }
        let budgetAccounts = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: CountingSecretStore(),
            cookies: ScriptedSiteCookieStore([session("a"), session("b")]),
            transport: budgetTransport, userAgent: "MyUsage/9.9.9", clock: { budgetClock.now }
        )
        let budgetConnect = await budgetAccounts.connect(now: budgetClock.now)

        // Assert
        XCTAssertEqual(connected.snapshot.cards.first?.badge, "Ultra")
        XCTAssertEqual(connected.snapshot.cards.first?.lines, [
            .meter(label: "Purchased credit", usedPercent: 30, value: "$3.50 left",
                   ends: Quota.timestamp("2099-12-08T00:00:00Z"), kind: .credit),
            .meter(label: "API credit (Ultra)", usedPercent: 100, value: "$0.00 left",
                   ends: Quota.timestamp("2099-01-21T00:00:00Z"), kind: .credit),
            .amount(label: "Balance", value: "$3.51")
        ])
        XCTAssertEqual(refreshedWhenInvoicesDown.snapshot.problems, [:])
        XCTAssertEqual(refreshedWhenInvoicesDown.snapshot.cards.first?.badge, "Max")
        XCTAssertEqual(refreshedWhenInvoicesDown.snapshot.cards.first?.lines, [
            .meter(label: "Purchased credit", usedPercent: 30, value: "$3.50 left",
                   ends: Quota.timestamp("2099-12-08T00:00:00Z"), kind: .credit),
            .meter(label: "API credit (Max)", usedPercent: 100, value: "$0.00 left",
                   ends: nil, kind: .credit),
            .amount(label: "Balance", value: "$3.51")
        ])
        XCTAssertEqual(refreshedWhenInvoicesRateLimited.snapshot.problems, [:])
        XCTAssertEqual(requestsAfterScheduledDuring429, requestsAfter429)
        XCTAssertEqual(budgetConnect.result, .added(count: 2, overLimit: 0, unchecked: 0))
        XCTAssertEqual(budgetConnect.snapshot.cards.map(\.id), [orgA, orgB])
    }

    // MARK: Stored-session isolation & structured expiry reasons (#88)

    // Value: protects=refresh never reads main Chrome even when stored sessions expire (across scheduled and manual
    //   refresh) and emits all five structured sign_in_expired reason details (http_401, session_invalid,
    //   session_forbidden, expired_locally, missing_secret) while preserving each card's last reading;
    //   fails_when=refresh silently pulls main Chrome cookies back into Keychain or omits the structured expiry reason;
    //   why_new=Issue #88 removes main-Chrome coupling and adds diagnostic expiry reasons;
    //   seam=ScriptedSiteCookieStore; no_claim=real Console HTTP responses
    func testRefreshNeverReadsMainChromeWhenStoredSessionEndsAndLogsStructuredExpiryReasons() async {
        // Arrange: connect 1 account, then exercise all five expiry paths while main Chrome holds a valid session a2.
        let cookieA2 = "sessionKey=fake-session-a2"
        let baseRoutes = routes(cookieA, orgA, email: "fake-a@example.invalid", left: 15_000)
            .merging(routes(cookieA2, orgA, email: "fake-a@example.invalid", left: 18_000)) { $1 }

        func makeConnected() async -> (ClaudeConsoleAccounts, ScriptedSiteTransport, ScriptedSiteCookieStore, CountingSecretStore, ManualClock) {
            let scripted = transport(baseRoutes)
            let cookies = ScriptedSiteCookieStore([session("a")])
            let secrets = CountingSecretStore()
            let clock = ManualClock()
            let accounts = ClaudeConsoleAccounts(
                defaults: isolatedDefaults(), secrets: secrets, cookies: cookies,
                transport: scripted, userAgent: "MyUsage/1.14.0", clock: { clock.now }
            )
            _ = await accounts.connect(now: clock.now)
            cookies.hold([session("a2")])
            cookies.setStamp("fresh-main-chrome-stamp")
            return (accounts, scripted, cookies, secrets, clock)
        }

        // Act 1: HTTP 401 -> status=http_401, 0 Chrome reads on scheduled AND manual refresh.
        let (acc401, tr401, ck401, _, cl401) = await makeConnected()
        var r401 = baseRoutes
        r401["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = json("{}", status: 401)
        tr401.answer(routeHandler(r401))
        let reads401Before = ck401.readCount
        let out401Scheduled = await acc401.refresh(.scheduled, now: cl401.now)
        let out401Manual = await acc401.refresh(.refresh, now: cl401.now)

        // Act 2: HTTP 403 account_session_invalid -> status=session_invalid.
        let (accInvalid, trInvalid, ckInvalid, _, clInvalid) = await makeConnected()
        var rInvalid = baseRoutes
        rInvalid["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = endedSession()
        trInvalid.answer(routeHandler(rInvalid))
        let readsInvalidBefore = ckInvalid.readCount
        let outInvalid = await accInvalid.refresh(.scheduled, now: clInvalid.now)

        // Act 3: Generic HTTP 403 on credits + HTTP 403 OR 401 on /api/organizations -> status=session_forbidden.
        let (accForbidden, trForbidden, ckForbidden, _, clForbidden) = await makeConnected()
        var rForbidden = baseRoutes
        rForbidden["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = json("{}", status: 403)
        rForbidden["\(cookieA) /api/organizations"] = json("{}", status: 403)
        trForbidden.answer(routeHandler(rForbidden))
        let readsForbiddenBefore = ckForbidden.readCount
        let outForbidden = await accForbidden.refresh(.scheduled, now: clForbidden.now)

        let (accForbidden401, trForbidden401, ckForbidden401, _, clForbidden401) = await makeConnected()
        var rForbidden401 = baseRoutes
        rForbidden401["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = json("{}", status: 403)
        rForbidden401["\(cookieA) /api/organizations"] = json("{}", status: 401)
        trForbidden401.answer(routeHandler(rForbidden401))
        let readsForbidden401Before = ckForbidden401.readCount
        let outForbidden401 = await accForbidden401.refresh(.scheduled, now: clForbidden401.now)

        // Act 4: Locally expired stored cookie -> status=expired_locally.
        let clLocal = ManualClock()
        let expiringSession = SiteCookieSession(cookies: [
            SiteCookie(name: "sessionKey", value: "fake-session-a", expires: clLocal.now.addingTimeInterval(3_600))
        ])
        let ckLocal = ScriptedSiteCookieStore([expiringSession])
        let accLocal = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: CountingSecretStore(), cookies: ckLocal,
            transport: transport(baseRoutes), userAgent: "MyUsage/1.14.0", clock: { clLocal.now }
        )
        _ = await accLocal.connect(now: clLocal.now)
        ckLocal.hold([session("a2")])
        let readsLocalBefore = ckLocal.readCount
        clLocal.advance(7_200)
        let outLocal = await accLocal.refresh(.scheduled, now: clLocal.now)

        // Act 5: Missing Keychain item -> status=missing_secret.
        let (accMissing, _, ckMissing, secMissing, clMissing) = await makeConnected()
        let readsMissingBefore = ckMissing.readCount
        secMissing.drop(ClaudeConsoleAccounts.secretName(orgA))
        let outMissing = await accMissing.refresh(.scheduled, now: clMissing.now)

        // Assert: every path marks .signInEnded, keeps the $150.00 reading, logs its exact reason, and never reads Chrome.
        XCTAssertEqual(out401Scheduled.snapshot.problems, [orgA: .signInEnded])
        XCTAssertEqual(leftOnEachCard(out401Scheduled.snapshot.cards), ["$150.00 left"])
        XCTAssertEqual(out401Scheduled.events, [ProviderEvent(account: 1, code: .signInExpired, detail: "status=http_401")])
        XCTAssertEqual(out401Manual.events, [ProviderEvent(account: 1, code: .signInExpired, detail: "status=http_401")])
        XCTAssertEqual(ck401.readCount, reads401Before)

        XCTAssertEqual(outInvalid.snapshot.problems, [orgA: .signInEnded])
        XCTAssertEqual(outInvalid.events, [ProviderEvent(account: 1, code: .signInExpired, detail: "status=session_invalid")])
        XCTAssertEqual(ckInvalid.readCount, readsInvalidBefore)

        XCTAssertEqual(outForbidden.snapshot.problems, [orgA: .signInEnded])
        XCTAssertEqual(outForbidden.events, [ProviderEvent(account: 1, code: .signInExpired, detail: "status=session_forbidden")])
        XCTAssertEqual(ckForbidden.readCount, readsForbiddenBefore)
        XCTAssertEqual(outForbidden401.snapshot.problems, [orgA: .signInEnded])
        XCTAssertEqual(outForbidden401.events, [ProviderEvent(account: 1, code: .signInExpired, detail: "status=session_forbidden")])
        XCTAssertEqual(ckForbidden401.readCount, readsForbidden401Before)

        XCTAssertEqual(outLocal.snapshot.problems, [orgA: .signInEnded])
        XCTAssertEqual(outLocal.events, [ProviderEvent(account: 1, code: .signInExpired, detail: "status=expired_locally")])
        XCTAssertEqual(ckLocal.readCount, readsLocalBefore)

        XCTAssertEqual(outMissing.snapshot.problems, [orgA: .signInEnded])
        XCTAssertEqual(outMissing.events, [ProviderEvent(account: 1, code: .signInExpired, detail: "status=missing_secret")])
        XCTAssertEqual(ckMissing.readCount, readsMissingBefore)
    }

    // Value: protects=accounts holding the same sessionKey value with slightly drifted expiry timestamps stay grouped
    //   in one sequential signInGroup so Set-Cookie rotation never races across orgs; fails_when=SiteCookieSession
    //   equality splits shared logins on expiry drift; why_new=cookie-value grouping fix; seam=HookedSiteTransport;
    //   no_claim=real Anthropic API
    func testAccountsSharingSameCookieValueWithDriftedExpiryRefreshSequentiallyInOneGroup() async throws {
        // Arrange: orgA and orgB share cookie value "shared" with 10-minute expiry drift.
        let listAB = json(#"[{"uuid": "\#(orgA)", "name": "Org A", "capabilities": ["api"]}, {"uuid": "\#(orgB)", "name": "Org B", "capabilities": ["api"]}]"#)
        let scripted = transport([
            "\(cookieA) /api/organizations": listAB,
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": credits(),
            "\(cookieA) /api/organizations/\(orgB)/prepaid/credits": credits(),
            "\(cookieA) /api/bootstrap": bootstrap("fake-shared@example.invalid")
        ])
        let fakes = make(sessions: [session("a")], transport: scripted)
        _ = await fakes.accounts.connect(now: fakes.clock.now)

        let sessionA = SiteCookieSession(cookies: [
            SiteCookie(name: "sessionKey", value: "fake-session-shared", expires: fakes.clock.now.addingTimeInterval(10_000))
        ])
        let sessionB = SiteCookieSession(cookies: [
            SiteCookie(name: "sessionKey", value: "fake-session-shared", expires: fakes.clock.now.addingTimeInterval(10_600))
        ])
        try fakes.secrets.save(try JSONEncoder().encode(sessionA), account: ClaudeConsoleAccounts.secretName(orgA), label: "Fake")
        try fakes.secrets.save(try JSONEncoder().encode(sessionB), account: ClaudeConsoleAccounts.secretName(orgB), label: "Fake")

        let renewedUntil = fakes.clock.now.addingTimeInterval(30 * 86_400)
        let creditsBody = Data(#"{"amount": 0, "promo_tranches": [{"name": "API credit (Fake)", "granted_amount_minor_units": 20000, "remaining_amount_minor_units": 15000, "expires_at": "2099-01-01T00:00:00Z"}]}"#.utf8)
        scripted.answer { request in
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            let path = request.url?.path ?? ""
            if cookie == "sessionKey=fake-session-shared", path == "/api/organizations/\(self.orgA)/prepaid/credits" {
                return HTTPReply(status: 200,
                                 cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-rotated", expires: renewedUntil)],
                                 body: creditsBody)
            }
            if cookie == "sessionKey=fake-session-rotated", path == "/api/organizations/\(self.orgB)/prepaid/credits" {
                return HTTPReply(status: 200, body: creditsBody)
            }
            return HTTPReply(status: 401)
        }

        // Act
        let outcome = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)

        // Assert: orgB used the cookie rotated by orgA because both were placed in the same sequential group.
        XCTAssertEqual(outcome.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(outcome.snapshot.cards), ["$150.00 left", "$150.00 left"])
    }

    // Value: protects=ClaudeConsoleAccounts.connectIsolated retries two transient chrome:load_failed SQLite startup
    //   errors before settling on the 3rd consecutive failure, settles immediately on chrome:unsupported_encryption,
    //   and connect surfaces Safe Storage failures before launching Chrome;
    //   fails_when=startup DB race aborts watch on 1st poll or Safe Storage errors are swallowed;
    //   why_new=Issue #85 + Issue #88 persistent isolated sign-in; seam=ScriptedSiteCookieStore; no_claim=real SQLite WAL timing
    func testConnectIsolatedRetriesTransientLoadFailedAndHandlesUnsupportedEncryptionAndSafeStorageErrors() async {
        // Arrange: connect orgA via connectIsolated with persistent isolated sign-in enabled.
        let isolatedDir = URL(fileURLWithPath: "/tmp/myusage-console-retry-test", isDirectory: true)
        let cookies = ScriptedSiteCookieStore([], supportsIsolatedSignIn: true)
        cookies.holdIsolated([session("a")], in: isolatedDir)
        let accounts = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: CountingSecretStore(), cookies: cookies,
            transport: transport(routes(cookieA, orgA, email: "fake-a@example.invalid")),
            userAgent: "MyUsage/1.14.0", clock: { ManualClock().now }
        )
        _ = await accounts.connectIsolated(in: isolatedDir, now: ManualClock().now)

        // Act 1: Isolated dir fails twice with chrome:load_failed (retryable) then settles on 3rd consecutive failure.
        cookies.failIsolated(.unreadable(code: ChromeCookieReader.loadFailedCode), in: isolatedDir)
        let load1 = await accounts.connectIsolated(in: isolatedDir, now: ManualClock().now)
        let load2 = await accounts.connectIsolated(in: isolatedDir, now: ManualClock().now)
        let load3 = await accounts.connectIsolated(in: isolatedDir, now: ManualClock().now)

        // Act 2: Fresh accounts instance with full retry budget — isolated chrome:unsupported_encryption settles on 1st read.
        let freshV11Cookies = ScriptedSiteCookieStore([], supportsIsolatedSignIn: true)
        freshV11Cookies.holdIsolated([session("a")], in: isolatedDir)
        let freshV11Accounts = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: CountingSecretStore(), cookies: freshV11Cookies,
            transport: transport(routes(cookieA, orgA, email: "fake-a@example.invalid")),
            userAgent: "MyUsage/1.14.0", clock: { ManualClock().now }
        )
        _ = await freshV11Accounts.connectIsolated(in: isolatedDir, now: ManualClock().now)
        freshV11Cookies.failIsolated(.unreadable(code: ChromeCookieReader.unsupportedEncryptionCode), in: isolatedDir)
        let isoV11 = await freshV11Accounts.connectIsolated(in: isolatedDir, now: ManualClock().now)

        // Act 3: Safe Storage failure during connect() surfaces error cleanly without launching Chrome.
        let safeStorageFailCookies = ScriptedSiteCookieStore([], supportsIsolatedSignIn: true)
        safeStorageFailCookies.failSafeStorageAccess(.unreadable(code: ChromeCookieReader.unsupportedEncryptionCode))
        let safeStorageFailAccounts = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: CountingSecretStore(), cookies: safeStorageFailCookies,
            transport: transport([:]), userAgent: "MyUsage/1.14.0", clock: { ManualClock().now }
        )
        let safeStorageFail = await safeStorageFailAccounts.connect(now: ManualClock().now)

        // Assert
        XCTAssertTrue(accounts.needsLegacyCookieEncryptionForIsolatedSignIn)
        XCTAssertEqual(load1.result, .unexpected(code: ChromeCookieReader.loadFailedCode))
        XCTAssertTrue(load1.launchIsolatedSignIn)
        XCTAssertEqual(load1.events, [])
        XCTAssertEqual(load2.result, .unexpected(code: ChromeCookieReader.loadFailedCode))
        XCTAssertTrue(load2.launchIsolatedSignIn)
        XCTAssertEqual(load2.events, [])
        XCTAssertEqual(load3.result, .unexpected(code: ChromeCookieReader.loadFailedCode))
        XCTAssertFalse(load3.launchIsolatedSignIn)
        XCTAssertEqual(isoV11.result, .unexpected(code: ChromeCookieReader.unsupportedEncryptionCode))
        XCTAssertFalse(isoV11.launchIsolatedSignIn)
        XCTAssertEqual(safeStorageFail.result, .unexpected(code: ChromeCookieReader.unsupportedEncryptionCode))
        XCTAssertFalse(safeStorageFail.launchIsolatedSignIn)
        XCTAssertEqual(safeStorageFail.events, [ProviderEvent(account: nil, code: .unexpected, detail: "error=chrome:unsupported_encryption")])
    }

    // Value: protects=Set-Cookie rotation uses best-effort updateSilently (never save) so a locked Keychain keeps the
    //   card healthy and persists the rotated cookie once unlocked, and a missing Keychain item marks .signInEnded
    //   with status=missing_secret without reading Chrome;
    //   fails_when=background refresh calls secrets.save (prompting macOS) or reads Chrome on missing secret;
    //   why_new=Issue #85 + Issue #88; seam=CountingSecretStore; no_claim=real Keychain dialog
    func testCookieRotationUsesUpdateSilentlyAndMissingKeychainLogsMissingSecretWithoutReadingChrome() async throws {
        // Arrange: connect orgA, lock Keychain updateSilently, and have server rotate sessionKey.
        let baseRoutes = routes(cookieA, orgA, email: "fake-a@example.invalid")
        let scripted = transport(baseRoutes)
        let fakes = make(sessions: [session("a")], transport: scripted)
        _ = await fakes.accounts.connect(now: fakes.clock.now)
        let savesAfterConnect = fakes.secrets.saveCount
        let originalBytes = try XCTUnwrap(fakes.secrets.load(ClaudeConsoleAccounts.secretName(orgA)))

        let renewedUntil = fakes.clock.now.addingTimeInterval(30 * 86_400)
        var rotateRoutes = baseRoutes
        rotateRoutes["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = HTTPReply(
            status: 200,
            cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-rotated", expires: renewedUntil)],
            body: credits(left: 16_000).body
        )
        scripted.answer(routeHandler(rotateRoutes))
        fakes.secrets.failSilentUpdates(with: .locked)

        // Act 1: Rotation while Keychain updateSilently is locked -> card succeeds, Keychain bytes stay untouched,
        // and once Keychain unlocks on the next refresh, the rotated cookie is persisted.
        let rotatedWhileLocked = await fakes.accounts.refresh(.refresh, now: fakes.clock.now)
        let bytesAfterLockedRotation = try XCTUnwrap(fakes.secrets.load(ClaudeConsoleAccounts.secretName(orgA)))
        fakes.secrets.failSilentUpdates(with: nil)
        rotateRoutes["sessionKey=fake-session-rotated /api/organizations/\(orgA)/prepaid/credits"] = credits(left: 15_500)
        rotateRoutes["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = endedSession()
        scripted.answer(routeHandler(rotateRoutes))
        let persistedAfterUnlock = await fakes.accounts.refresh(.scheduled, now: fakes.clock.now)
        let bytesAfterUnlockPersist = try XCTUnwrap(fakes.secrets.load(ClaudeConsoleAccounts.secretName(orgA)))
        let decodedAfterUnlock = try JSONDecoder().decode(SiteCookieSession.self, from: bytesAfterUnlockPersist)

        // Act 2: Missing Keychain item (`load == nil`) -> marks .signInEnded with status=missing_secret, 0 Chrome reads.
        fakes.secrets.drop(ClaudeConsoleAccounts.secretName(orgA))
        let readsBeforeMissing = fakes.cookies.readCount
        let missingSecretOutcome = await fakes.accounts.refresh(.scheduled, now: fakes.clock.now)

        // Assert
        XCTAssertEqual(fakes.secrets.saveCount, savesAfterConnect, "Background rotation must never call secrets.save.")
        XCTAssertGreaterThan(fakes.secrets.silentUpdateCount, 0)
        XCTAssertEqual(rotatedWhileLocked.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(rotatedWhileLocked.snapshot.cards), ["$160.00 left"])
        XCTAssertEqual(bytesAfterLockedRotation, originalBytes)
        XCTAssertEqual(persistedAfterUnlock.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(persistedAfterUnlock.snapshot.cards), ["$155.00 left"])
        XCTAssertEqual(decodedAfterUnlock.header(now: fakes.clock.now), "sessionKey=fake-session-rotated")
        XCTAssertEqual(missingSecretOutcome.snapshot.problems, [orgA: .signInEnded])
        XCTAssertEqual(missingSecretOutcome.events, [ProviderEvent(account: 1, code: .signInExpired, detail: "status=missing_secret")])
        XCTAssertEqual(fakes.cookies.readCount, readsBeforeMissing, "Missing Keychain item must never read Chrome.")
    }

    // Value: protects=ABA remove-and-readd during an in-flight refresh or silent recovery blocks stale card writes,
    //   stale Set-Cookie Keychain writes, and stale 429 retryAfter cooldowns from touching the re-added generation;
    //   fails_when=stale in-flight response overwrites re-added session/card or poisons retryAfter with a 429 wait;
    //   why_new=Issue #85 + Codex Outside Voice Finding 4; seam=HookedSiteTransport; no_claim=real timing
    func testABARemoveAndReaddBlocksStaleCardCookieRotationAnd429CooldownDuringRefresh() async throws {
        // Arrange: connect orgA (gen 1) with session("a"); during its refresh request returning 429 + Set-Cookie,
        // remove orgA and re-add orgA (gen 2) with session("a2").
        let cookieA2 = "sessionKey=fake-session-a2"
        let cookieRotated = "sessionKey=fake-session-stale-rotated"
        let clock = ManualClock()
        let renewedUntil = clock.now.addingTimeInterval(30 * 86_400)
        var routeMap = routes(cookieA, orgA, email: "fake-a@example.invalid", left: 10_000)
            .merging(routes(cookieA2, orgA, email: "fake-a@example.invalid", left: 19_000)) { $1 }
        let scripted = transport(routeMap)
        let hooked = HookedSiteTransport(scripted)
        let cookies = ScriptedSiteCookieStore([session("a")])
        let secrets = CountingSecretStore()
        let accounts = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: secrets, cookies: cookies,
            transport: hooked, userAgent: "MyUsage/9.9.9", clock: { clock.now }
        )
        _ = await accounts.connect(now: clock.now)

        // Make gen 1's credits request return 429 Retry-After: 600 + rotated cookie while hook removes & re-adds orgA.
        routeMap["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = HTTPReply(
            status: 429,
            headers: ["Retry-After": "600"],
            cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-stale-rotated", expires: renewedUntil)],
            body: Data("{}".utf8)
        )
        routeMap["\(cookieRotated) /api/organizations/\(orgA)/prepaid/credits"] = credits(left: 1_000)
        scripted.answer(routeHandler(routeMap))

        let targetOrg = orgA
        let cookieForGen1 = cookieA
        let nextSession = session("a2")
        hooked.beforeAnswering { [accounts, cookies] request in
            if request.value(forHTTPHeaderField: "Cookie") == cookieForGen1,
               request.url?.path == "/api/organizations/\(targetOrg)/prepaid/credits" {
                _ = await accounts.remove(targetOrg)
                cookies.hold([nextSession])
                _ = await accounts.connect(now: clock.now)
            }
        }

        // Act: run gen 1 refresh (which triggers ABA remove+readd mid-request), then run a scheduled refresh on gen 2.
        let staleRefresh = await accounts.refresh(.refresh, now: clock.now)
        hooked.beforeAnswering(nil)
        let followUpScheduled = await accounts.refresh(.scheduled, now: clock.now)

        // Assert: gen 2's card ($190.00 left), Keychain session (a2), and non-429 scheduled refresh stay intact.
        XCTAssertEqual(staleRefresh.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(staleRefresh.snapshot.cards), ["$190.00 left"])
        XCTAssertEqual(followUpScheduled.snapshot.problems, [:])
        XCTAssertEqual(followUpScheduled.events, [ProviderEvent(account: 1, code: .ready, detail: nil)])
        XCTAssertEqual(leftOnEachCard(followUpScheduled.snapshot.cards), ["$190.00 left"])
        let stored = try XCTUnwrap(secrets.load(ClaudeConsoleAccounts.secretName(orgA)))
        let decoded = try JSONDecoder().decode(SiteCookieSession.self, from: stored)
        XCTAssertEqual(decoded.header(now: clock.now), cookieA2)
    }

    // Value: protects=when orgA and orgB share one sign-in and orgA is removed mid-request while Set-Cookie rotates
    //   the cookie, sibling orgB still receives the rotated cookie and succeeds; and when chained orgB is removed and
    //   re-added while orgA is in flight, the stale queued read for orgB exits before touching orgB's new credential;
    //   fails_when=sibling orgB sends the invalidated cookie or stale queued orgB drops its own new rotation;
    //   why_new=Open Code Review Findings 1 and 2 (#85); seam=HookedSiteTransport; no_claim=real timing
    func testSharedSignInRemovalPropagatesCookieRotationToSiblingAndSkipsStaleChainedReaddedOrg() async throws {
        // Arrange 1: orgA and orgB share session("a"); orgA is removed while its credits request returns Set-Cookie: rotated.
        let listAB = json(#"[{"uuid": "\#(orgA)", "name": "Org A", "capabilities": ["api"]}, {"uuid": "\#(orgB)", "name": "Org B", "capabilities": ["api"]}]"#)
        let clock = ManualClock()
        let renewedUntil = clock.now.addingTimeInterval(30 * 86_400)
        let scripted1 = transport([
            "\(cookieA) /api/organizations": listAB,
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": credits(left: 10_000),
            "\(cookieA) /api/organizations/\(orgB)/prepaid/credits": credits(left: 10_000),
            "\(cookieA) /api/bootstrap": bootstrap("fake-shared@example.invalid")
        ])
        let hooked1 = HookedSiteTransport(scripted1)
        let secrets1 = CountingSecretStore()
        let accounts1 = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: secrets1,
            cookies: ScriptedSiteCookieStore([session("a")]),
            transport: hooked1, userAgent: "MyUsage/9.9.9", clock: { clock.now }
        )
        _ = await accounts1.connect(now: clock.now)

        let rotatedHeader = "sessionKey=fake-session-sibling-rotated"
        scripted1.answer { request in
            let cookie = request.value(forHTTPHeaderField: "Cookie") ?? ""
            let path = request.url?.path ?? ""
            if cookie == self.cookieA, path == "/api/organizations/\(self.orgA)/prepaid/credits" {
                return HTTPReply(
                    status: 200,
                    cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-sibling-rotated", expires: renewedUntil)],
                    body: self.credits(left: 11_000).body
                )
            }
            if cookie == rotatedHeader, path == "/api/organizations/\(self.orgB)/prepaid/credits" {
                return self.credits(left: 17_500)
            }
            return HTTPReply(status: 401)
        }
        let targetOrgA = orgA
        hooked1.beforeAnswering { [accounts1] request in
            if request.url?.path == "/api/organizations/\(targetOrgA)/prepaid/credits" {
                _ = await accounts1.remove(targetOrgA)
            }
        }

        // Act 1
        let outcome1 = await accounts1.refresh(.refresh, now: clock.now)

        // Arrange 2: orgA -> orgB chained in signInGroups; while orgA is in flight, orgB is removed and re-added with session("b2").
        let listBOnly = json(#"[{"uuid": "\#(orgB)", "name": "Org B", "capabilities": ["api"]}]"#)
        let cookieB2 = "sessionKey=fake-session-b2"
        let scripted2 = transport([
            "\(cookieA) /api/organizations": listAB,
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": credits(left: 12_000),
            "\(cookieA) /api/organizations/\(orgB)/prepaid/credits": credits(left: 12_000),
            "\(cookieA) /api/bootstrap": bootstrap("fake-shared@example.invalid"),
            "\(cookieB2) /api/organizations": listBOnly,
            "\(cookieB2) /api/organizations/\(orgB)/prepaid/credits": credits(left: 18_500),
            "\(cookieB2) /api/bootstrap": bootstrap("fake-b2@example.invalid")
        ])
        let hooked2 = HookedSiteTransport(scripted2)
        let cookies2 = ScriptedSiteCookieStore([session("a")])
        let secrets2 = CountingSecretStore()
        let accounts2 = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: secrets2, cookies: cookies2,
            transport: hooked2, userAgent: "MyUsage/9.9.9", clock: { clock.now }
        )
        _ = await accounts2.connect(now: clock.now)
        let targetOrgB = orgB
        let readdB = session("b2")
        hooked2.beforeAnswering { [accounts2, cookies2] request in
            if request.url?.path == "/api/organizations/\(targetOrgA)/prepaid/credits" {
                _ = await accounts2.remove(targetOrgB)
                cookies2.hold([readdB])
                _ = await accounts2.connect(now: clock.now)
            }
        }
        let beforeCount = scripted2.requests.count

        // Act 2
        let outcome2 = await accounts2.refresh(.refresh, now: clock.now)
        let creditsRequestsForOrgBAfterHook = scripted2.requests.dropFirst(beforeCount).filter {
            $0.url?.path == "/api/organizations/\(orgB)/prepaid/credits"
        }

        // Assert 1: orgB survived orgA's removal using the rotated cookie.
        XCTAssertEqual(outcome1.snapshot.cards.map(\.id), [orgB])
        XCTAssertEqual(outcome1.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(outcome1.snapshot.cards), ["$175.00 left"])
        let storedB1 = try XCTUnwrap(secrets1.load(ClaudeConsoleAccounts.secretName(orgB)))
        XCTAssertEqual(try JSONDecoder().decode(SiteCookieSession.self, from: storedB1).header(now: clock.now), rotatedHeader)

        // Assert 2: stale chained read for orgB did NOT re-query orgB with either cookie (only the re-add connect did, once with cookieB2).
        XCTAssertEqual(creditsRequestsForOrgBAfterHook.count, 1)
        XCTAssertEqual(creditsRequestsForOrgBAfterHook.first?.value(forHTTPHeaderField: "Cookie"), cookieB2)
        XCTAssertEqual(outcome2.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(outcome2.snapshot.cards), ["$120.00 left", "$185.00 left"])
    }

    // Value: protects=ABA remove-and-readd during /api/bootstrap blocks stale bootstrap Set-Cookie from overwriting the
    //   re-added generation's longer expiry, and pressing Add Account when all ProviderLimits.accounts slots are stored
    //   and healthy skips launching isolated Chrome;
    //   fails_when=label() bypasses generation guards or 8 healthy accounts open a useless isolated Chrome window;
    //   why_new=Pass 1 cross-model review fixes (#85); seam=HookedSiteTransport; no_claim=real timing
    func testBootstrapABAGuardsKeychainAndFullHealthyAccountLimitSkipsIsolatedLaunch() async throws {
        // Arrange 1: orgA stored with email == nil (bootstrap initially failed) and short expiry; during refresh's
        // /api/bootstrap, remove orgA and re-add orgA with the SAME sessionKey value but a 60-day expiry while the
        // stale bootstrap reply carries a 48-hour Set-Cookie (>= 24h delta so SiteCookieSession.renewed triggers!).
        let clock = ManualClock()
        let shortExpiry = clock.now.addingTimeInterval(3_600)
        let staleBootstrapExpiry = clock.now.addingTimeInterval(48 * 3_600)
        let readdLongExpiry = clock.now.addingTimeInterval(60 * 86_400)
        let shortSession = SiteCookieSession(cookies: [SiteCookie(name: "sessionKey", value: "fake-session-a", expires: shortExpiry)])
        let longSession = SiteCookieSession(cookies: [SiteCookie(name: "sessionKey", value: "fake-session-a", expires: readdLongExpiry)])

        let listA = json(#"[{"uuid": "\#(orgA)", "name": "Org A", "capabilities": ["api"]}]"#)
        var routeMap: [String: HTTPReply] = [
            "\(cookieA) /api/organizations": listA,
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": credits(left: 12_000),
            "\(cookieA) /api/bootstrap": HTTPReply(status: 500, body: Data())
        ]
        let scripted = transport(routeMap)
        let hooked = HookedSiteTransport(scripted)
        let cookies = ScriptedSiteCookieStore([shortSession])
        let secrets = CountingSecretStore()
        let accounts = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: secrets, cookies: cookies,
            transport: hooked, userAgent: "MyUsage/9.9.9", clock: { clock.now }
        )
        _ = await accounts.connect(now: clock.now)

        // Now make /api/bootstrap return 200 with a stale 48h Set-Cookie while hook removes & re-adds orgA with 60-day expiry.
        routeMap["\(cookieA) /api/bootstrap"] = HTTPReply(
            status: 200,
            cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-a", expires: staleBootstrapExpiry)],
            body: bootstrap("fake-a@example.invalid").body
        )
        scripted.answer(routeHandler(routeMap))
        let targetOrg = orgA
        hooked.beforeAnswering { [accounts, cookies] request in
            if request.url?.path == "/api/bootstrap" {
                hooked.beforeAnswering(nil)
                _ = await accounts.remove(targetOrg)
                cookies.hold([longSession])
                _ = await accounts.connect(now: clock.now)
            }
        }

        // Act 1
        _ = await accounts.refresh(.refresh, now: clock.now)
        let storedAfterBootstrap = try XCTUnwrap(secrets.load(ClaudeConsoleAccounts.secretName(orgA)))
        let decodedAfterBootstrap = try JSONDecoder().decode(SiteCookieSession.self, from: storedAfterBootstrap)

        // Arrange 2: /api/bootstrap 429 must NOT throttle subsequent scheduled /prepaid/credits refreshes.
        var bootstrap429Routes: [String: HTTPReply] = [
            "\(cookieA) /api/organizations": listA,
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": credits(left: 13_000),
            "\(cookieA) /api/bootstrap": HTTPReply(status: 429, headers: ["Retry-After": "600"], body: Data("{}".utf8))
        ]
        let bootstrap429Transport = transport(bootstrap429Routes)
        let bootstrap429Accounts = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: CountingSecretStore(),
            cookies: ScriptedSiteCookieStore([session("a")]),
            transport: bootstrap429Transport, userAgent: "MyUsage/9.9.9", clock: { clock.now }
        )
        _ = await bootstrap429Accounts.connect(now: clock.now)
        _ = await bootstrap429Accounts.refresh(.refresh, now: clock.now)
        bootstrap429Routes["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = credits(left: 12_500)
        bootstrap429Transport.answer(routeHandler(bootstrap429Routes))
        let scheduledAfterBootstrap429 = await bootstrap429Accounts.refresh(.scheduled, now: clock.now)

        // Arrange 3: Fill all ProviderLimits.accounts (8) healthy accounts via connectIsolated, then verify:
        // (a) pressing Add Account when all 8 are healthy returns .overLimit(count: 0) with launchIsolatedSignIn == false;
        // (b) when 1 of the 8 expires, Add Account launches persistent Chrome to allow repair;
        // (c) after removing 1 account, Add Account launches persistent Chrome and adds org 9.
        let fullOrgIDs = (1...ProviderLimits.accounts).map { index in
            String(format: "00000000-0000-4000-8000-%012d", index)
        }
        let org9 = "00000000-0000-4000-8000-000000000009"
        let fullListJSON = "[" + fullOrgIDs.enumerated().map { idx, id in
            #"{"uuid":"\#(id)","name":"Org \#(idx + 1)","capabilities":["api"]}"#
        }.joined(separator: ",") + "]"
        let org9ListJSON = #"[{"uuid":"\#(org9)","name":"Org 9","capabilities":["api"]}]"#
        var fullRoutes: [String: HTTPReply] = [
            "\(cookieA) /api/organizations": json(fullListJSON),
            "\(cookieA) /api/bootstrap": bootstrap("fake-full@example.invalid"),
            "\(cookieB) /api/organizations": json(org9ListJSON),
            "\(cookieB) /api/organizations/\(org9)/prepaid/credits": credits(left: 11_000),
            "\(cookieB) /api/bootstrap": bootstrap("fake-org9@example.invalid")
        ]
        for id in fullOrgIDs {
            fullRoutes["\(cookieA) /api/organizations/\(id)/prepaid/credits"] = credits(left: 10_000)
        }
        let isoDir = URL(fileURLWithPath: "/tmp/myusage-full-limit-iso", isDirectory: true)
        let fullCookies = ScriptedSiteCookieStore([], supportsIsolatedSignIn: true)
        fullCookies.holdIsolated([session("a")], in: isoDir)
        let fullTransport = transport(fullRoutes)
        let fullAccounts = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: CountingSecretStore(), cookies: fullCookies,
            transport: fullTransport, userAgent: "MyUsage/1.14.0", clock: { clock.now }
        )
        _ = await fullAccounts.connectIsolated(in: isoDir, now: clock.now)

        let fullHealthyPress = await fullAccounts.connect(now: clock.now)

        var oneBrokenRoutes = fullRoutes
        oneBrokenRoutes["\(cookieA) /api/organizations/\(fullOrgIDs[7])/prepaid/credits"] = endedSession()
        fullTransport.answer(routeHandler(oneBrokenRoutes))
        _ = await fullAccounts.refresh(.refresh, now: clock.now)
        let fullWithBrokenPress = await fullAccounts.connect(now: clock.now)

        // After removing org8 while at capacity, a rejected (401) isolated poll must preserve removedSinceLastPress priority
        // so the subsequent settled poll containing both removed org8 and new org9 prioritizes org9 into the freed slot.
        var rejectedRoutes = fullRoutes
        rejectedRoutes["sessionKey=fake-session-rejected-poll /api/organizations"] = json("{}", status: 401)
        fullTransport.answer(routeHandler(rejectedRoutes))
        _ = await fullAccounts.remove(fullOrgIDs[7])
        let sevenHealthyPress = await fullAccounts.connect(now: clock.now)
        fullCookies.holdIsolated([session("rejected-poll")], in: isoDir)
        let rejectedPoll = await fullAccounts.connectIsolated(in: isoDir, now: clock.now)
        let org8And9ListJSON = #"[{"uuid":"\#(fullOrgIDs[7])","name":"Org 8","capabilities":["api"]},{"uuid":"\#(org9)","name":"Org 9","capabilities":["api"]}]"#
        var priorityRoutes = fullRoutes
        priorityRoutes["\(cookieB) /api/organizations"] = json(org8And9ListJSON)
        priorityRoutes["\(cookieB) /api/organizations/\(fullOrgIDs[7])/prepaid/credits"] = credits(left: 10_000)
        fullTransport.answer(routeHandler(priorityRoutes))
        fullCookies.holdIsolated([session("b")], in: isoDir)
        let addedNinth = await fullAccounts.connectIsolated(in: isoDir, now: clock.now)
        let fullAgainPress = await fullAccounts.connect(now: clock.now)

        // Assert
        XCTAssertEqual(decodedAfterBootstrap.cookies.first?.expires, readdLongExpiry, "Stale /api/bootstrap Set-Cookie must not shorten re-added account's expiry.")
        XCTAssertEqual(scheduledAfterBootstrap429.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(scheduledAfterBootstrap429.snapshot.cards), ["$125.00 left"])
        XCTAssertEqual(fullHealthyPress.snapshot.cards.count, ProviderLimits.accounts)
        XCTAssertEqual(fullHealthyPress.result, .overLimit(count: 0))
        XCTAssertFalse(fullHealthyPress.launchIsolatedSignIn, "Must not launch persistent Chrome when all 8 slots are healthy.")
        XCTAssertTrue(fullWithBrokenPress.launchIsolatedSignIn, "A broken account among 8 must still allow persistent Chrome repair.")
        XCTAssertTrue(sevenHealthyPress.launchIsolatedSignIn)
        XCTAssertTrue(rejectedPoll.launchIsolatedSignIn)
        XCTAssertEqual(addedNinth.result, .added(count: 1, overLimit: 1, unchecked: 0))
        XCTAssertTrue(addedNinth.snapshot.cards.contains(where: { $0.id == org9 }), "New org9 must take the freed slot ahead of removed org8 even after a rejected isolated poll.")
        XCTAssertEqual(fullAgainPress.result, .overLimit(count: 0))
        XCTAssertFalse(fullAgainPress.launchIsolatedSignIn)
        XCTAssertEqual(fullCookies.readCount, 0)
    }

    // Value: protects=locking Keychain mid-request still retains a rotated Set-Cookie for the originating account,
    //   and externally renewed Keychain credentials are never overwritten on pending-rotation retry;
    //   fails_when=mid-request Keychain lock drops a rotated session or retry overwrites another instance's credential;
    //   why_new=Pass 2 cross-model review fixes (#85); seam=HookedSiteTransport; no_claim=real Keychain timing
    func testLockedKeychainMidRequestRetainsRotationAndRespectsExternalRenewal() async throws {
        // Arrange 1: Lock BOTH load and updateSilently mid-request while server rotates session("a") -> session("mid-lock-rotated").
        let clock = ManualClock()
        let renewedUntil = clock.now.addingTimeInterval(30 * 86_400)
        var routes1 = routes(cookieA, orgA, email: "fake-a@example.invalid", left: 10_000)
        let scripted1 = transport(routes1)
        let hooked1 = HookedSiteTransport(scripted1)
        let secrets1 = CountingSecretStore()
        let accounts1 = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: secrets1,
            cookies: ScriptedSiteCookieStore([session("a")]),
            transport: hooked1, userAgent: "MyUsage/1.14.0", clock: { clock.now }
        )
        _ = await accounts1.connect(now: clock.now)

        let rotatedHeader = "sessionKey=fake-session-mid-lock-rotated"
        routes1["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = HTTPReply(
            status: 200,
            cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-mid-lock-rotated", expires: renewedUntil)],
            body: credits(left: 14_000).body
        )
        routes1["\(rotatedHeader) /api/organizations/\(orgA)/prepaid/credits"] = credits(left: 13_500)
        scripted1.answer(routeHandler(routes1))
        hooked1.beforeAnswering { [secrets1] _ in
            secrets1.failLoads(with: .locked)
            secrets1.failSilentUpdates(with: .locked)
        }

        // Act 1: Mid-request lock -> card succeeds; unlock & revoke old cookie -> next refresh uses & persists rotated cookie.
        let midLockOutcome = await accounts1.refresh(.refresh, now: clock.now)
        hooked1.beforeAnswering(nil)
        secrets1.failLoads(with: nil)
        secrets1.failSilentUpdates(with: nil)
        routes1["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = endedSession()
        scripted1.answer(routeHandler(routes1))
        let afterUnlockOutcome = await accounts1.refresh(.scheduled, now: clock.now)
        let persistedData1 = try XCTUnwrap(secrets1.load(ClaudeConsoleAccounts.secretName(orgA)))
        let persistedHeader1 = try JSONDecoder().decode(SiteCookieSession.self, from: persistedData1).header(now: clock.now)

        // Arrange 2: External instance updates Keychain while a pending rotation is waiting -> retry MUST NOT overwrite it.
        let externalHeader = "sessionKey=fake-session-external-new"
        var routes2 = routes(cookieA, orgA, email: "fake-a@example.invalid", left: 10_000)
        routes2["\(externalHeader) /api/organizations/\(orgA)/prepaid/credits"] = credits(left: 18_000)
        let scripted2 = transport(routes2)
        let secrets2 = CountingSecretStore()
        let accounts2 = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: secrets2,
            cookies: ScriptedSiteCookieStore([session("a")]),
            transport: scripted2, userAgent: "MyUsage/1.14.0", clock: { clock.now }
        )
        _ = await accounts2.connect(now: clock.now)
        routes2["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = HTTPReply(
            status: 200,
            cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-pending-old", expires: renewedUntil)],
            body: credits(left: 11_000).body
        )
        scripted2.answer(routeHandler(routes2))
        secrets2.failSilentUpdates(with: .locked)
        _ = await accounts2.refresh(.refresh, now: clock.now)
        // Another instance writes `external-new` directly to Keychain before unlock.
        secrets2.failSilentUpdates(with: nil)
        try secrets2.save(try JSONEncoder().encode(session("external-new")),
                          account: ClaudeConsoleAccounts.secretName(orgA), label: "External")
        let externalOutcome = await accounts2.refresh(.scheduled, now: clock.now)
        let persistedData2 = try XCTUnwrap(secrets2.load(ClaudeConsoleAccounts.secretName(orgA)))
        let persistedHeader2 = try JSONDecoder().decode(SiteCookieSession.self, from: persistedData2).header(now: clock.now)

        // Assert
        XCTAssertEqual(midLockOutcome.snapshot.problems, [:])
        XCTAssertEqual(afterUnlockOutcome.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(afterUnlockOutcome.snapshot.cards), ["$135.00 left"])
        XCTAssertEqual(persistedHeader1, rotatedHeader)
        XCTAssertEqual(externalOutcome.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(externalOutcome.snapshot.cards), ["$180.00 left"])
        XCTAssertEqual(persistedHeader2, externalHeader, "Pending retry must never overwrite a newer credential written externally.")
    }

    // Value: protects=pending rotation verification in keep() checks Keychain before writing a second rotation
    //   (preserving an externally written credential T and retaining S2 if Keychain locks again), and signInGroups()
    //   keeps sibling organizations sharing the predecessor on one serial chain with the pending owner running first;
    //   fails_when=S1->S2 rotation overwrites external Keychain credential T or sibling B runs concurrently with stale S0;
    //   why_new=CodeRabbit CLI review fixes (#86); seam=HookedSiteTransport; no_claim=real Keychain scheduling
    func testPendingRotationVerifiesKeychainBeforeChainedWriteAndSerializesSiblingOrganizations() async throws {
        // Arrange 1: Keychain holds S0, pending rotation holds S0->S1; next refresh fails retry, sends S1, and while
        // in flight another instance writes T to Keychain. Server rotates S1->S2: keep() must NOT overwrite T.
        let clock = ManualClock()
        let renewedUntil = clock.now.addingTimeInterval(30 * 86_400)
        let s1Header = "sessionKey=fake-session-s1"
        let s2Header = "sessionKey=fake-session-s2"
        let externalT = session("external-t")
        let externalTHeader = "sessionKey=fake-session-external-t"
        var routes1 = routes(cookieA, orgA, email: "fake-a@example.invalid", left: 10_000)
        let scripted1 = transport(routes1)
        let hooked1 = HookedSiteTransport(scripted1)
        let secrets1 = CountingSecretStore()
        let accounts1 = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: secrets1,
            cookies: ScriptedSiteCookieStore([session("a")]),
            transport: hooked1, userAgent: "MyUsage/9.9.9", clock: { clock.now }
        )
        _ = await accounts1.connect(now: clock.now)

        routes1["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = HTTPReply(
            status: 200,
            cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-s1", expires: renewedUntil)],
            body: credits(left: 11_000).body
        )
        routes1["\(s1Header) /api/organizations/\(orgA)/prepaid/credits"] = HTTPReply(
            status: 200,
            cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-s2", expires: renewedUntil)],
            body: credits(left: 12_000).body
        )
        scripted1.answer(routeHandler(routes1))
        secrets1.failSilentUpdates(with: .locked)
        _ = await accounts1.refresh(.refresh, now: clock.now) // Leaves Keychain at S0 with pending S0->S1.

        let encodedT = try JSONEncoder().encode(externalT)
        hooked1.beforeAnswering { [secrets1, orgA] _ in
            // Unlock Keychain and simulate another instance writing T while S1's request is in flight.
            secrets1.failSilentUpdates(with: nil)
            try? secrets1.save(encodedT, account: ClaudeConsoleAccounts.secretName(orgA), label: "External")
        }

        // Act 1
        _ = await accounts1.refresh(.scheduled, now: clock.now)
        let storedAfterS2 = try XCTUnwrap(secrets1.load(ClaudeConsoleAccounts.secretName(orgA)))
        let storedHeaderAfterS2 = try JSONDecoder().decode(SiteCookieSession.self, from: storedAfterS2).header(now: clock.now)

        // Arrange 2: orgB is listed BEFORE orgA, both share S0. Keychain locks mid-request while orgA rotates S0->S1
        // so only orgA carries pending S0->S1 (orgB stays at S0). Next refresh must run orgA before orgB on one
        // serial chain, persisting S1 to orgB so orgB never sends stale S0.
        let sharedTwoOrgs = json("""
        [
          { "uuid": "\(orgB)", "name": "Org B", "capabilities": ["api"] },
          { "uuid": "\(orgA)", "name": "Org A", "capabilities": ["api"] }
        ]
        """)
        var routes2: [String: HTTPReply] = [
            "\(cookieA) /api/organizations": sharedTwoOrgs,
            "\(cookieA) /api/organizations/\(orgB)/prepaid/credits": credits(left: 20_000),
            "\(cookieA) /api/organizations/\(orgA)/prepaid/credits": credits(left: 10_000),
            "\(cookieA) /api/bootstrap": bootstrap("fake-shared@example.invalid")
        ]
        let scripted2 = transport(routes2)
        let hooked2 = HookedSiteTransport(scripted2)
        let secrets2 = CountingSecretStore()
        let accounts2 = ClaudeConsoleAccounts(
            defaults: isolatedDefaults(), secrets: secrets2,
            cookies: ScriptedSiteCookieStore([session("a")]),
            transport: hooked2, userAgent: "MyUsage/9.9.9", clock: { clock.now }
        )
        _ = await accounts2.connect(now: clock.now)

        // First refresh: orgB succeeds with S0; when orgA runs, lock Keychain mid-request while orgA rotates S0->S1.
        routes2["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = HTTPReply(
            status: 200,
            cookies: [ReplyCookie(name: "sessionKey", value: "fake-session-s1", expires: renewedUntil)],
            body: credits(left: 10_500).body
        )
        routes2["\(s1Header) /api/organizations/\(orgA)/prepaid/credits"] = credits(left: 11_000)
        routes2["\(s1Header) /api/organizations/\(orgB)/prepaid/credits"] = credits(left: 19_000)
        scripted2.answer(routeHandler(routes2))
        hooked2.beforeAnswering { [secrets2, orgA] request in
            if request.url?.path == "/api/organizations/\(orgA)/prepaid/credits" {
                secrets2.failLoads(with: .locked)
                secrets2.failSilentUpdates(with: .locked)
            }
        }
        _ = await accounts2.refresh(.refresh, now: clock.now)

        // Unlock Keychain and revoke S0 on the server: if orgB ran before orgA, orgB would send S0 and fail.
        hooked2.beforeAnswering(nil)
        secrets2.failLoads(with: nil)
        secrets2.failSilentUpdates(with: nil)
        routes2["\(cookieA) /api/organizations/\(orgA)/prepaid/credits"] = endedSession()
        routes2["\(cookieA) /api/organizations/\(orgB)/prepaid/credits"] = endedSession()
        scripted2.answer(routeHandler(routes2))
        let beforeSecondRefresh = scripted2.requests.count

        // Act 2
        let serialOutcome = await accounts2.refresh(.scheduled, now: clock.now)
        let secondRefreshRequests = Array(scripted2.requests.dropFirst(beforeSecondRefresh))
        let storedOrgB = try XCTUnwrap(secrets2.load(ClaudeConsoleAccounts.secretName(orgB)))
        let storedOrgBHeader = try JSONDecoder().decode(SiteCookieSession.self, from: storedOrgB).header(now: clock.now)

        // Assert
        XCTAssertEqual(storedHeaderAfterS2, externalTHeader, "Pending S1->S2 rotation must not overwrite external Keychain credential T.")
        XCTAssertNotEqual(storedHeaderAfterS2, s2Header)
        XCTAssertEqual(serialOutcome.snapshot.problems, [:])
        XCTAssertEqual(leftOnEachCard(serialOutcome.snapshot.cards), ["$190.00 left", "$110.00 left"])
        XCTAssertEqual(storedOrgBHeader, s1Header)
        XCTAssertEqual(
            secondRefreshRequests.filter { $0.url?.path != Self.costPath }
                .map { "\($0.value(forHTTPHeaderField: "Cookie") ?? "") \($0.url?.path ?? "")" },
            [
                "\(s1Header) /api/organizations/\(orgA)/prepaid/credits",
                "\(s1Header) /api/organizations/\(orgB)/prepaid/credits"
            ],
            "Pending rotation owner orgA must run before sibling orgB on the same chain so orgB never sends stale S0."
        )
    }
}

/// A gate that scripted requests wait at until the test opens it, so that a test can hold one account's read on
/// its way while another's ends.
private final class Gate: @unchecked Sendable {
    private let lock = NSLock()
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    /// Returns once ``open()`` was called, at once when it already was.
    func wait() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let passes = lock.withLock { () -> Bool in
                if isOpen { return true }
                waiting.append(continuation)
                return false
            }
            if passes { continuation.resume() }
        }
    }

    /// Lets every waiting request through, and every later one.
    func open() {
        let released = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            isOpen = true
            let released = waiting
            waiting = []
            return released
        }
        released.forEach { $0.resume() }
    }
}
