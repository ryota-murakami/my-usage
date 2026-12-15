import XCTest
@testable import MyUsage

/// Verifies `VercelSession` actor lifecycle (connect, Keychain save/delete ordering, 429 retry-after, graceful
/// degradation, oversized stream handling, generation guard) and `ProviderModel`'s token sign-in UI flow.
final class VercelSessionTests: XCTestCase {
    private let moment = Date(timeIntervalSince1970: 1_796_284_800)

    private var teamJSON: Data {
        Data(#"""
        {
          "id": "team_laststance_fake",
          "slug": "laststance",
          "name": "Laststance",
          "billing": {
            "plan": "pro",
            "period": { "start": 1796025600000, "end": 1798617600000 },
            "invoiceItems": { "includedAllocationUsd": { "quantity": 20 } }
          }
        }
        """#.utf8)
    }

    private var chargesJSONL: Data {
        Data("""
        {"BilledCost":20.0,"EffectiveCost":20.0,"ChargeCategory":"Purchase","ServiceProviderName":"Vercel","ServiceName":"Pro Plan","ChargePeriodStart":"2026-11-30T08:00:00Z","BillingCurrency":"USD"}
        {"BilledCost":0.0,"EffectiveCost":6.50,"ChargeCategory":"Usage","ServiceProviderName":"Vercel","ServiceName":"Fluid Active CPU","ChargePeriodStart":"2026-12-01T16:00:00Z","BillingCurrency":"USD"}
        {"BilledCost":2.25,"EffectiveCost":2.25,"ChargeCategory":"Usage","ServiceProviderName":"Neon","ServiceName":"Neon Compute","ChargePeriodStart":"2026-12-02T16:00:00Z","BillingCurrency":"USD"}
        """.utf8)
    }

    private var creditsJSON: Data {
        Data(#"{"balance":"4.80","token_pass":null,"total_used":"0.20"}"#.utf8)
    }

    private var integrationsJSON: Data {
        Data(#"[{"slug":"neon","deletedAt":null},{"slug":"upstash","deletedAt":null}]"#.utf8)
    }

    private func makeSession(
        defaults: UserDefaults? = nil,
        secrets: CountingSecretStore = CountingSecretStore(),
        transport: HTTPTransport,
        clock: ManualClock = ManualClock(Date(timeIntervalSince1970: 1_796_284_800))
    ) -> (VercelSession, UserDefaults, CountingSecretStore) {
        let store = defaults ?? isolatedDefaults()
        let session = VercelSession(
            defaults: store,
            secrets: secrets,
            transport: transport,
            userAgent: "MyUsage/1.11.0",
            clock: { clock.now }
        )
        return (session, store, secrets)
    }

    // MARK: Connect & Persistence

    func testConnectStoresTokenOnlyInKeychainAndProducesThreeCards() async throws {
        // Arrange
        let teamBody = teamJSON
        let chargesBody = chargesJSONL
        let creditsBody = creditsJSON
        let integrationsBody = integrationsJSON
        let transport = ScriptedSiteTransport { request in
            switch request.url?.path {
            case "/v2/teams": return HTTPReply(status: 200, body: teamBody)
            case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesBody)
            case "/v1/credits": return HTTPReply(status: 200, body: creditsBody)
            case "/v1/integrations/configurations": return HTTPReply(status: 200, body: integrationsBody)
            default: return HTTPReply(status: 404)
            }
        }
        let (session, defaults, secrets) = makeSession(transport: transport)

        // Act
        let outcome = await session.connect(token: "fake-vercel-secret-token", now: moment)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertTrue(outcome.snapshot.connected)
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), ["vercel:pro", "vercel:marketplace", "vercel:ai-gateway"])
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .ready, detail: nil)])
        XCTAssertEqual(secrets.accounts, ["vercel"])
        XCTAssertEqual(try secrets.load("vercel"), Data("fake-vercel-secret-token".utf8))
        // Ensure raw token never enters UserDefaults.
        let persistedProfile = defaults.data(forKey: VercelSession.profileKey).map { String(decoding: $0, as: UTF8.self) } ?? ""
        let persistedReading = defaults.data(forKey: VercelSession.readingKey).map { String(decoding: $0, as: UTF8.self) } ?? ""
        XCTAssertFalse(persistedProfile.contains("fake-vercel-secret-token"))
        XCTAssertFalse(persistedReading.contains("fake-vercel-secret-token"))
    }

    func testConnectFallsBackToTeamsListWhenSlugLookupReturns403() async {
        // Arrange
        let listBody = Data(#"{"teams":[{"id":"team_laststance_fake","slug":"laststance","name":"Laststance","billing":{"plan":"pro"}}]}"#.utf8)
        let chargesBody = chargesJSONL
        let transport = ScriptedSiteTransport { request in
            if request.url?.path == "/v2/teams", request.url?.query == "slug=laststance" {
                return HTTPReply(status: 403)
            }
            if request.url?.path == "/v2/teams" {
                return HTTPReply(status: 200, body: listBody)
            }
            if request.url?.path == "/v1/billing/charges" {
                return HTTPReply(status: 200, body: chargesBody)
            }
            return HTTPReply(status: 401)
        }
        let (session, _, secrets) = makeSession(transport: transport)

        // Act
        let outcome = await session.connect(token: "fake-scoped-token", now: moment)

        // Assert: succeeded via /v2/teams fallback even when optional AI Gateway / integrations returned 401.
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), ["vercel:pro", "vercel:marketplace", "vercel:ai-gateway"])
        XCTAssertEqual(secrets.accounts, ["vercel"])
    }

    func testConnectRejectsUnauthorizedOrInvalidTokenWithoutTouchingKeychain() async {
        // Arrange
        let transport = ScriptedSiteTransport { _ in HTTPReply(status: 401) }
        let (session, defaults, secrets) = makeSession(transport: transport)

        // Act
        let badFormat = await session.connect(token: "bad\ntoken", now: moment)
        let unauthorized = await session.connect(token: "fake-expired-token", now: moment)

        // Assert
        XCTAssertEqual(badFormat.result, .problem(.signInEnded))
        XCTAssertEqual(unauthorized.result, .problem(.signInEnded))
        XCTAssertFalse(unauthorized.snapshot.connected)
        XCTAssertEqual(secrets.accounts, [])
        XCTAssertNil(defaults.data(forKey: VercelSession.profileKey))
    }

    // MARK: Refresh, 429 Backoff, Oversized Stream & Disconnect

    func test429RetryAfterPausesAutomaticReadsWhileManualRefreshStillRuns() async {
        // Arrange
        let clock = ManualClock(moment)
        let teamBody = teamJSON
        let chargesBody = chargesJSONL
        let creditsBody = creditsJSON
        let transport = ScriptedSiteTransport { request in
            switch request.url?.path {
            case "/v2/teams": return HTTPReply(status: 200, body: teamBody)
            case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesBody)
            case "/v1/credits": return HTTPReply(status: 200, body: creditsBody)
            default: return HTTPReply(status: 200, body: Data("[]".utf8))
            }
        }
        let (session, _, _) = makeSession(transport: transport, clock: clock)
        _ = await session.connect(token: "fake-token", now: moment)

        transport.answer { _ in HTTPReply(status: 429, headers: ["Retry-After": "120"]) }
        let throttled = await session.refresh(.scheduled, now: clock.now)
        let countAfter429 = transport.requests.count

        // Act: automatic popover read inside retry window skips network; manual refresh bypasses hold.
        clock.advance(30)
        let skipped = await session.refresh(.popover, now: clock.now)
        let countAfterSkipped = transport.requests.count

        transport.answer { request in
            if request.url?.path.hasPrefix("/v2/teams") == true { return HTTPReply(status: 200, body: teamBody) }
            if request.url?.path == "/v1/billing/charges" { return HTTPReply(status: 200, body: chargesBody) }
            return HTTPReply(status: 200, body: creditsBody)
        }
        let manual = await session.refresh(.refresh, now: clock.now)

        // Assert
        XCTAssertEqual(throttled.events, [ProviderEvent(account: nil, code: .unavailable, detail: "status=429")])
        XCTAssertEqual(skipped.events, [ProviderEvent(account: nil, code: .unavailable, detail: "status=429")])
        XCTAssertEqual(countAfterSkipped, countAfter429)
        XCTAssertEqual(manual.events, [ProviderEvent(account: nil, code: .ready, detail: nil)])
        XCTAssertTrue(manual.snapshot.problems.isEmpty)
    }

    func testOversizedChargesStreamMapsToTooLargeStatusAndKeepsLastCards() async {
        // Arrange
        let teamBody = teamJSON
        let chargesBody = chargesJSONL
        let transport = ScriptedSiteTransport { request in
            switch request.url?.path {
            case "/v2/teams": return HTTPReply(status: 200, body: teamBody)
            case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesBody)
            default: return HTTPReply(status: 404)
            }
        }
        let (session, _, _) = makeSession(transport: transport)
        _ = await session.connect(token: "fake-token", now: moment)

        transport.answer { request in
            if request.url?.path == "/v1/billing/charges" { throw TransportError.tooLarge }
            return HTTPReply(status: 200, body: teamBody)
        }

        // Act
        let outcome = await session.refresh(.refresh, now: moment)

        // Assert
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .unavailable, detail: "status=too_large")])
        XCTAssertEqual(outcome.snapshot.cards.count, 3)
        XCTAssertEqual(outcome.snapshot.problems["vercel:pro"], .unavailable(status: "too_large"))
    }

    func testDisconnectDeletesKeychainFirstAndKeepsCardsWhenKeychainRefusesDeletion() async {
        // Arrange
        let teamBody = teamJSON
        let chargesBody = chargesJSONL
        let transport = ScriptedSiteTransport { request in
            switch request.url?.path {
            case "/v2/teams": return HTTPReply(status: 200, body: teamBody)
            case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesBody)
            default: return HTTPReply(status: 404)
            }
        }
        let secrets = CountingSecretStore()
        let (session, defaults, _) = makeSession(secrets: secrets, transport: transport)
        _ = await session.connect(token: "fake-token", now: moment)

        // Act: first fail Keychain delete, then allow it.
        secrets.failDeletes(with: .failed(code: "keychain:delete:-25244"))
        let refused = await session.remove("vercel")
        secrets.failDeletes(with: nil)
        let removed = await session.remove("vercel")

        // Assert
        XCTAssertEqual(refused.kept, ProviderEvent(account: nil, code: .unexpected, detail: "error=keychain:delete:-25244"))
        XCTAssertTrue(refused.snapshot.connected)
        XCTAssertEqual(refused.snapshot.cards.count, 3)

        XCTAssertNil(removed.kept)
        XCTAssertFalse(removed.snapshot.connected)
        XCTAssertTrue(removed.snapshot.cards.isEmpty)
        XCTAssertEqual(secrets.accounts, [])
        XCTAssertNil(defaults.data(forKey: VercelSession.profileKey))
    }

    func testDisconnectDuringInFlightRefreshDropsStaleResult() async {
        // Arrange
        let teamBody = teamJSON
        let chargesBody = chargesJSONL
        let base = ScriptedSiteTransport { request in
            switch request.url?.path {
            case "/v2/teams", "/v2/teams/team_laststance_fake": return HTTPReply(status: 200, body: teamBody)
            case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesBody)
            default: return HTTPReply(status: 404)
            }
        }
        let hooked = HookedSiteTransport(base)
        let (session, _, _) = makeSession(transport: hooked)
        _ = await session.connect(token: "fake-token", now: moment)

        hooked.beforeAnswering { request in
            if request.url?.path == "/v1/billing/charges" {
                _ = await session.remove("vercel")
            }
        }

        // Act
        let refresh = await session.refresh(.refresh, now: moment)

        // Assert
        XCTAssertFalse(refresh.snapshot.connected)
        XCTAssertTrue(refresh.snapshot.cards.isEmpty)
        XCTAssertTrue(refresh.events.isEmpty)
    }

    func testCorruptedStoredProfileTeamIDIsIgnoredSafelyWithoutCrashing() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let badProfile = VercelProfile(teamID: "../bad path", teamSlug: "laststance", teamName: "Laststance", plan: "pro")
        defaults.set(try JSONEncoder().encode(badProfile), forKey: VercelSession.profileKey)
        let transport = ScriptedSiteTransport { _ in HTTPReply(status: 200) }
        let (session, _, _) = makeSession(defaults: defaults, transport: transport)

        // Act
        let snap = await session.snapshot()
        let refreshed = await session.refresh(.refresh, now: moment)

        // Assert
        XCTAssertFalse(snap.connected)
        XCTAssertFalse(refreshed.snapshot.connected)
        XCTAssertEqual(transport.requests.count, 0)
    }

    func testCancelledConnectNeverSavesTokenToKeychain() async {
        // Arrange
        let teamBody = teamJSON
        let chargesBody = chargesJSONL
        let transport = ScriptedSiteTransport { request in
            if request.url?.path == "/v2/teams" { return HTTPReply(status: 200, body: teamBody) }
            if request.url?.path == "/v1/billing/charges" { return HTTPReply(status: 200, body: chargesBody) }
            return HTTPReply(status: 404)
        }
        let secrets = CountingSecretStore()
        let (session, _, _) = makeSession(secrets: secrets, transport: transport)

        // Act: start inside an already-cancelled task so cancellation is observed before Keychain save.
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await session.connect(token: "fake-cancelled-token", now: moment)
        }
        let outcome = await task.value

        // Assert
        XCTAssertFalse(outcome.snapshot.connected)
        XCTAssertEqual(secrets.accounts, [])
    }

    func testRetryWaitParsesZeroDelaySecondsAndHTTPDateHeaders() {
        // Arrange: 2026-12-03T08:00:00Z + 120s = 2026-12-03T08:02:00Z.
        let now = Date(timeIntervalSince1970: 1_796_284_800)

        // Act
        let zero = VercelSession.retryWait(from: "0", now: now)
        let httpDate = VercelSession.retryWait(from: "Thu, 03 Dec 2026 08:02:00 GMT", now: now)
        let pastDate = VercelSession.retryWait(from: "Thu, 03 Dec 2026 07:00:00 GMT", now: now)
        let invalid = VercelSession.retryWait(from: "not-a-date", now: now)
        let resetHeader = VercelSession.rateLimitWait(
            retryAfter: nil,
            rateLimitReset: "\(Int(now.timeIntervalSince1970) + 2700)",
            now: now
        )

        // Assert
        XCTAssertEqual(zero, 0)
        XCTAssertEqual(httpDate, 120, accuracy: 1)
        XCTAssertEqual(pastDate, 0)
        XCTAssertEqual(invalid, VercelSession.defaultRetryWait)
        XCTAssertEqual(resetHeader, 2700, accuracy: 1)
    }

    func testConnectFollowsTeamsListPaginationToFindLaststance() async {
        // Arrange
        let page1 = Data(#"{"teams":[{"id":"team_other","slug":"other","name":"Other"}],"pagination":{"next":1700000000000}}"#.utf8)
        let page2 = Data(#"{"teams":[{"id":"team_laststance_fake","slug":"laststance","name":"Laststance","billing":{"plan":"pro"}}],"pagination":{"next":null}}"#.utf8)
        let chargesBody = chargesJSONL
        let transport = ScriptedSiteTransport { request in
            if request.url?.path == "/v2/teams", request.url?.query == "slug=laststance" {
                return HTTPReply(status: 403)
            }
            if request.url?.path == "/v2/teams", request.url?.query == nil {
                return HTTPReply(status: 200, body: page1)
            }
            if request.url?.path == "/v2/teams", request.url?.query == "until=1700000000000" {
                return HTTPReply(status: 200, body: page2)
            }
            if request.url?.path == "/v1/billing/charges" {
                return HTTPReply(status: 200, body: chargesBody)
            }
            return HTTPReply(status: 404)
        }
        let (session, _, _) = makeSession(transport: transport)

        // Act
        let outcome = await session.connect(token: "fake-paginated-token", now: moment)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(outcome.snapshot.cards.count, 3)
    }

    func testOptionalEndpoint429PreservesItsOwnBackoffWhilePrimaryBillingSucceeds() async {
        // Arrange
        let clock = ManualClock(moment)
        let teamBody = teamJSON
        let chargesBody = chargesJSONL
        let transport = ScriptedSiteTransport { request in
            switch request.url?.path {
            case "/v2/teams", "/v2/teams/team_laststance_fake": return HTTPReply(status: 200, body: teamBody)
            case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesBody)
            case "/v1/credits": return HTTPReply(status: 429, headers: ["Retry-After": "300"])
            default: return HTTPReply(status: 200, body: Data("[]".utf8))
            }
        }
        let (session, _, _) = makeSession(transport: transport, clock: clock)

        // Act: connect succeeds despite /v1/credits 429; next scheduled refresh skips /v1/credits while still reading charges.
        let connected = await session.connect(token: "fake-token", now: clock.now)
        let creditCallsAfterConnect = transport.paths.filter { $0 == "/v1/credits" }.count
        clock.advance(60)
        let scheduled = await session.refresh(.scheduled, now: clock.now)
        let creditCallsAfterScheduled = transport.paths.filter { $0 == "/v1/credits" }.count

        // Assert
        XCTAssertEqual(connected.result, .connected)
        XCTAssertEqual(scheduled.events, [ProviderEvent(account: nil, code: .ready, detail: nil)])
        XCTAssertEqual(creditCallsAfterConnect, 1)
        XCTAssertEqual(creditCallsAfterScheduled, 1)
    }

    func testStale429FromDisconnectedRefreshDoesNotBlockReconnectedSession() async {
        // Arrange
        let clock = ManualClock(moment)
        let teamBody = teamJSON
        let chargesBody = chargesJSONL
        let base = ScriptedSiteTransport { request in
            switch request.url?.path {
            case "/v2/teams", "/v2/teams/team_laststance_fake": return HTTPReply(status: 200, body: teamBody)
            case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesBody)
            default: return HTTPReply(status: 200, body: Data("[]".utf8))
            }
        }
        let hooked = HookedSiteTransport(base)
        let (session, _, _) = makeSession(transport: hooked, clock: clock)
        _ = await session.connect(token: "fake-token-1", now: clock.now)

        // While refresh #1 is in flight on /v1/billing/charges, disconnect & reconnect, then return 429 to refresh #1.
        base.answer { request in
            if request.url?.path == "/v1/billing/charges" { return HTTPReply(status: 429, headers: ["Retry-After": "600"]) }
            return HTTPReply(status: 200, body: teamBody)
        }
        hooked.beforeAnswering { request in
            guard request.url?.path == "/v1/billing/charges" else { return }
            hooked.beforeAnswering(nil)
            _ = await session.remove("vercel")
            base.answer { req in
                switch req.url?.path {
                case "/v2/teams", "/v2/teams/team_laststance_fake": return HTTPReply(status: 200, body: teamBody)
                case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesBody)
                default: return HTTPReply(status: 200, body: Data("[]".utf8))
                }
            }
            _ = await session.connect(token: "fake-token-2", now: clock.now)
        }

        // Act
        _ = await session.refresh(.scheduled, now: clock.now)
        let followUp = await session.refresh(.scheduled, now: clock.now)

        // Assert: new session's automatic refresh runs cleanly instead of hitting the stale 429 backoff.
        XCTAssertEqual(followUp.events, [ProviderEvent(account: nil, code: .ready, detail: nil)])
    }

    // MARK: ProviderModel Token Sign-In UI Flow

    @MainActor func testProviderModelTokenSignInValidatesClearsInputAndHandlesFailureAndSuccess() async {
        // Arrange
        let source = ControlledSource(ProviderSnapshot(), supportsTokenSignIn: true)
        let model = ProviderModel(
            source: source, text: VercelUsage.text,
            openInChrome: { _ in .opened }, openSettings: { _ in true },
            version: "1.11.0", recordDiagnostic: { _ in }
        )
        await model.restore().value

        // Act 1: Connect opens inline token panel without hitting the source.
        await model.connect().value
        XCTAssertTrue(model.tokenSignInActive)
        XCTAssertFalse(model.canSubmitToken)

        // Act 2: Multi-line input shows inline error without calling source.
        model.tokenInput = "bad\ntoken"
        await model.submitToken().value
        XCTAssertEqual(model.tokenError, "Paste a single-line Vercel API token.")
        XCTAssertEqual(source.receivedTokens, [])

        // Act 3: Valid token clears tokenInput immediately before network completes; 401 keeps panel open with error.
        model.tokenInput = "fake-invalid-token"
        let failedSubmit = model.submitToken()
        XCTAssertEqual(model.tokenInput, "")
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), events: [], result: .problem(.signInEnded)))
        await failedSubmit.value
        XCTAssertTrue(model.tokenSignInActive)
        XCTAssertTrue(model.tokenError.contains("Vercel API token"))

        // Act 4: Good token closes panel and shows connected cards.
        let card = QuotaCard(id: "vercel:pro", title: "Laststance", badge: "Pro", lines: [], retrieved: moment)
        model.tokenInput = "fake-valid-token"
        let okSubmit = model.submitToken()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: ProviderSnapshot(cards: [card], problems: [:], connected: true),
            events: [ProviderEvent(account: nil, code: .ready, detail: nil)],
            result: .connected
        ))
        await okSubmit.value

        // Assert
        XCTAssertFalse(model.tokenSignInActive)
        XCTAssertEqual(model.tokenError, "")
        XCTAssertTrue(model.connected)
        XCTAssertEqual(model.cards.map(\.id), ["vercel:pro"])
        XCTAssertEqual(source.receivedTokens, ["fake-invalid-token", "fake-valid-token"])
    }

    // Value: protects=Vercel billing refresh runs /v1/billing/charges and /v1/credits concurrently and skips
    //   /v1/integrations/configurations whenever Marketplace already has spend; fails_when=sequential waterfall returns
    //   or unnecessary integrations call runs on every refresh; why_new=Vercel latency optimization; seam=HTTPTransport;
    //   no_claim=live Vercel API latency
    func testRefreshRunsChargesAndAICreditsConcurrentlyAndSkipsIntegrationsWhenMarketplaceHasSpend() async {
        // Arrange: barrier proves /v1/billing/charges and /v1/credits are both in flight simultaneously.
        actor OverlapBarrier {
            private var arrived: Set<String> = []
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func arrive(_ path: String) async {
                arrived.insert(path)
                if arrived.count >= 2 {
                    let release = waiters
                    waiters.removeAll()
                    release.forEach { $0.resume() }
                    return
                }
                await withCheckedContinuation { continuation in waiters.append(continuation) }
            }
        }
        let barrier = OverlapBarrier()
        let teamBody = teamJSON
        let chargesWithMarketplace = Data("""
        {"BilledCost": 2.50, "EffectiveCost": 2.50, "ChargeCategory": "Usage", "ServiceProviderName": "Neon", "PublisherName": "Neon", "ServiceCategory": "Databases", "ServiceName": "Neon Compute", "ChargePeriodStart": "2026-12-01T16:00:00Z", "BillingCurrency": "USD"}
        """.utf8)
        let creditsBody = Data(#"{"balance": "4.20", "total_used": "0.80"}"#.utf8)
        let base = ScriptedSiteTransport { request in
            switch request.url?.path {
            case "/v2/teams", "/v2/teams/team_laststance_fake": return HTTPReply(status: 200, body: teamBody)
            case "/v1/billing/charges": return HTTPReply(status: 200, body: chargesWithMarketplace)
            case "/v1/credits": return HTTPReply(status: 200, body: creditsBody)
            default: return HTTPReply(status: 200, body: Data("[]".utf8))
            }
        }
        let hooked = HookedSiteTransport(base)
        hooked.beforeAnswering { request in
            guard let path = request.url?.path, path == "/v1/billing/charges" || path == "/v1/credits" else { return }
            await barrier.arrive(path)
        }
        let (session, _, _) = makeSession(transport: hooked)

        // Act: if charges and credits were sequential, arriving at the 2-party barrier would deadlock.
        let outcome = await session.connect(token: "fake-concurrent-token", now: moment)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertTrue(base.paths.contains("/v1/billing/charges"))
        XCTAssertTrue(base.paths.contains("/v1/credits"))
        XCTAssertFalse(base.paths.contains("/v1/integrations/configurations"))
    }
}
