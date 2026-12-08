import XCTest
@testable import MyUsage

/// Synthetic `agy usage --json` output matching OpenUsage `v0.8.2-beta.2` and live `agy 1.5.25`, including an unused
/// `3p-5h` window whose `reset_time` is the Unix epoch (`1970-01-01T00:00:00Z`).
private let fakeCLIUsage = Data("""
{
  "status": "SUCCESS",
  "command": {
    "name": "usage",
    "data": {
      "groups": [
        {
          "display_name": "Gemini Models",
          "buckets": [
            {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75, "reset_time": "2026-12-04T21:01:04Z"},
            {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.25, "reset_time": "2026-12-09T06:28:32Z"}
          ]
        },
        {
          "display_name": "Claude and GPT models",
          "buckets": [
            {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.5, "reset_time": "2026-12-09T10:10:03Z"},
            {"id": "3p-5h", "window": "5h", "remaining_fraction": 1.0, "reset_time": "1970-01-01T00:00:00Z"}
          ]
        }
      ]
    }
  }
}
""".utf8)

private func freshAntigravityDefaults() -> UserDefaults {
    let name = "io.laststance.MyUsage.tests.antigravity.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defaults.removePersistentDomain(forName: name)
    return defaults
}

/// Scripted CLI seam for fast, deterministic ``AntigravityQuota`` unit tests.
private final class FakeAntigravityCLI: AntigravityCLIRunner, @unchecked Sendable {
    private let lock = NSLock()
    var calls: [String] = []
    var createdProfiles: [UUID] = []
    var acceptedProfiles: [UUID] = []
    var removedProfiles: [UUID] = []
    var authURL: URL? = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback&state=fake")
    var signInResult: Result<Data, AntigravityCLIError> = .success(Data("Logged in as fake-owner@example.invalid.\n".utf8))
    var usageResult: Result<Data, AntigravityCLIError> = .success(fakeCLIUsage)
    var createError: AntigravityCLIError?
    var removeError: AntigravityCLIError?
    var removeErrorForProfile: UUID?
    var beforeUsage: (@Sendable (UUID) async -> Void)?

    func create(profile: UUID) throws {
        try lock.withLock {
            calls.append("create")
            if let createError { throw createError }
            createdProfiles.append(profile)
        }
    }

    func markPending(_ profile: UUID) throws {
        lock.withLock { calls.append("markPending") }
    }

    func accept(_ profile: UUID) throws {
        lock.withLock {
            calls.append("accept")
            acceptedProfiles.append(profile)
        }
    }

    func remove(profile: UUID) throws {
        try lock.withLock {
            calls.append("remove:\(profile.uuidString)")
            if let removeErrorForProfile, removeErrorForProfile == profile {
                throw AntigravityCLIError.profileRemoveFailed
            }
            if let removeError { throw removeError }
            removedProfiles.append(profile)
        }
    }

    func signIn(
        profile: UUID,
        prompt: @escaping @Sendable (URL) async -> Void,
        pastedCode: AsyncStream<String>
    ) async throws -> Data {
        let (url, result) = lock.withLock { () -> (URL?, Result<Data, AntigravityCLIError>) in
            calls.append("signIn")
            return (authURL, signInResult)
        }
        if let url { await prompt(url) }
        var iterator = pastedCode.makeAsyncIterator()
        guard let code = await iterator.next() else { throw AntigravityCLIError.cancelled }
        guard AntigravityLogin.validatedCode(code) != nil else { throw AntigravityCLIError.invalidCode }
        return try result.get()
    }

    func usage(profile: UUID) async throws -> Data {
        let (hook, result) = lock.withLock { () -> ((@Sendable (UUID) async -> Void)?, Result<Data, AntigravityCLIError>) in
            calls.append("usage")
            return (beforeUsage, usageResult)
        }
        await hook?(profile)
        return try result.get()
    }

    @discardableResult
    func recoverInterruptedSignIns(activeProfileID: UUID?, retiredProfileIDs: [UUID], skipPruning: Bool) -> [UUID] {
        lock.withLock { calls.append("recover") }
        return []
    }
}

/// Answers every request itself, so transport boundary tests never reach the network or loopback.
private final class DummyTransportProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("{}".utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class AntigravityUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_400_000)

    // MARK: Reply decoding (OpenUsage AntigravityUsageMapper parity)

    // Value: protects=agy usage --json decodes all five OpenUsage metrics in deterministic card and row order and
    //   treats the Unix epoch reset_time as no countdown; fails_when=Argon Weekly is missing, rows reorder, or an
    //   unused window shows "now"; why_new=replaces old hub RPC decoder with OpenUsage agy CLI mapper (#59);
    //   seam=none; no_claim=live agy binary output shape (synthetic JSON)
    func testCLIUsageDecodesAllFiveOpenUsageMetricsInOrderAndDropsUnixEpochResetTime() throws {
        // Arrange
        let body = Data("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "buckets": [
                    {"id": "3p-5h", "window": "5h", "remaining_fraction": 1.0, "reset_time": "1970-01-01T00:00:00Z"},
                    {"id": "gemini-argon-wtu-weekly", "window": "weekly", "remaining_fraction": 0.6, "reset_time": "2026-12-10T00:00:00Z"},
                    {"id": "gemini-5h", "window": "5h", "remaining_fraction": 0.75, "reset_time": "2026-12-04T21:01:04Z"},
                    {"id": "3p-weekly", "window": "weekly", "remaining_fraction": 0.5, "reset_time": "2026-12-09T10:10:03Z"},
                    {"id": "gemini-weekly", "window": "weekly", "remaining_fraction": 0.25, "reset_time": "2026-12-09T06:28:32Z"}
                  ]
                }
              ]
            }
          }
        }
        """.utf8)

        // Act
        let groups = try XCTUnwrap(AntigravityUsage.groups(from: body))
        let cards = groups.map { AntigravityUsage.card($0, now: now) }

        // Assert
        XCTAssertEqual(cards.map(\.id), ["antigravity:gemini", "antigravity:argon", "antigravity:3p"])
        XCTAssertEqual(cards.map(\.title), ["Gemini Models", "Gemini 4 Argon", "Claude and GPT models"])
        XCTAssertEqual(cards[0].lines, [
            .meter(label: "Weekly", usedPercent: 75, value: "25% left", ends: Date(timeIntervalSince1970: 1_796_797_712), kind: .allowance),
            .meter(label: "5-hour", usedPercent: 25, value: "75% left", ends: Date(timeIntervalSince1970: 1_796_418_064), kind: .allowance)
        ])
        XCTAssertEqual(cards[1].lines, [
            .meter(label: "Argon Weekly", usedPercent: 40, value: "60% left", ends: Date(timeIntervalSince1970: 1_796_860_800), kind: .allowance)
        ])
        XCTAssertEqual(cards[2].lines, [
            .meter(label: "Weekly", usedPercent: 50, value: "50% left", ends: Date(timeIntervalSince1970: 1_796_811_003), kind: .allowance),
            .meter(label: "5-hour", usedPercent: 0, value: "100% left", ends: nil, kind: .allowance, idleChip: "5h window")
        ])
        let partialNoResetGroup = AntigravityUsage.Group(
            id: "gemini", name: "Gemini Models",
            buckets: [.init(metricID: "gemini-5h", window: .fiveHour, label: "5-hour", remaining: 0.4, resets: nil)]
        )
        XCTAssertEqual(AntigravityUsage.card(partialNoResetGroup, now: now).lines, [
            .meter(label: "5-hour", usedPercent: 60, value: "40% left", ends: nil, kind: .allowance, idleChip: nil)
        ])
    }

    // Value: protects=unknown bucket ids and disabled known buckets are skipped before reading their other fields,
    //   matching OpenUsage; fails_when=a new or disabled agy bucket breaks decoding for valid buckets;
    //   why_new=OpenUsage AntigravityUsageMapper parity (#59); seam=none; no_claim=none beyond protects
    func testUnknownAndDisabledBucketsAreSkippedEvenWhenOtherFieldsHaveUnexpectedTypes() throws {
        // Arrange
        let body = Data("""
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "buckets": [
                    {"id": "future-model-monthly", "window": 999, "remaining_fraction": "n/a"},
                    {"id": "gemini-argon-wtu-weekly", "disabled": true, "window": "wrong", "remaining_fraction": 99},
                    {"id": "gemini-weekly", "disabled": false, "window": "weekly", "remaining_fraction": 0.4}
                  ]
                }
              ]
            }
          }
        }
        """.utf8)

        // Act
        let groups = try XCTUnwrap(AntigravityUsage.groups(from: body))

        // Assert
        XCTAssertEqual(groups.map(\.id), ["gemini"])
        XCTAssertEqual(groups[0].buckets.map(\.metricID), ["gemini-weekly"])
        XCTAssertEqual(groups[0].buckets.map(\.remaining), [0.4])
    }

    // Value: protects=malformed JSON, wrong envelope status/command, duplicate known ids, out-of-range shares,
    //   window mismatches, and invalid reset dates are rejected as antigravity_response; fails_when=corrupt CLI
    //   output renders fabricated numbers; why_new=OpenUsage strict mapper contract (#59); seam=none; no_claim=none
    func testInvalidStatusDuplicateIdsOutOfRangeSharesWindowMismatchesAndBadResetDatesAreRejected() {
        // Arrange
        let invalidPayloads = [
            "not json",
            #"{"status":"ERROR","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"other","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","disabled":true,"window":"weekly","remaining_fraction":0.5}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5},{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.4}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":-0.1}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":1.2}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"5h","remaining_fraction":0.5}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2026-02-30T10:00:00Z"}]}]}}}"#,
            #"{"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"not-a-date"}]}]}}}"#
        ]

        // Act
        let decoded = invalidPayloads.map { AntigravityUsage.groups(from: Data($0.utf8)) }

        // Assert
        XCTAssertEqual(decoded.count, 11)
        XCTAssertEqual(decoded.compactMap { $0 }.count, 0)
    }

    // MARK: OAuth URL, email, and pasted code validation (OpenUsage AntigravityLogin parity)

    // Value: protects=only complete newline-terminated Google OAuth URLs with the official Antigravity callback
    //   redirect_uri are accepted; fails_when=a truncated line, non-Google host, wrong redirect_uri, or fragment
    //   opens in the owner's browser; why_new=OpenUsage AntigravityLogin security check (#59); seam=none; no_claim=none
    func testAuthorizationURLAcceptsOnlyCompleteStrictGoogleOAuthLines() throws {
        // Arrange
        let valid = "Visit:\nhttps://accounts.google.com/o/oauth2/v2/auth?client_id=abc&redirect_uri=https://antigravity.google/oauth-callback&response_type=code\n"
        let incomplete = "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback"
        let hostile = [
            "http://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback\n",
            "https://evil.example/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback\n",
            "https://accounts.google.com:8443/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback\n",
            "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https://evil.example/cb\n",
            "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback#frag\n",
            "https://accounts.google.com/o/oauth2/other?redirect_uri=https://antigravity.google/oauth-callback\n"
        ]

        // Act
        let accepted = try AntigravityLogin.authorizationURL(in: Data(valid.utf8))
        let notYetComplete = try AntigravityLogin.authorizationURL(in: Data(incomplete.utf8))

        // Assert
        XCTAssertEqual(accepted?.host, "accounts.google.com")
        XCTAssertNil(notYetComplete)
        for line in hostile {
            XCTAssertThrowsError(try AntigravityLogin.authorizationURL(in: Data(line.utf8))) { error in
                XCTAssertEqual(error as? AntigravityCLIError, .invalidAuthURL)
            }
        }
    }

    // Value: protects=signed-in email parsing extracts valid emails and drops malformed ones, and pasted code
    //   validation trims whitespace while rejecting empty, multiline, and >8 KB values; fails_when=newline
    //   injection reaches agy stdin or malformed emails leak into stored profiles; why_new=OpenUsage parity (#59);
    //   seam=none; no_claim=none
    func testEmailAndPastedCodeValidationRejectMalformedInputs() {
        // Arrange
        let longCode = String(repeating: "a", count: 8_193)

        // Act
        let emails = [
            AntigravityLogin.email(in: Data("Logged in as fake-owner@example.invalid.\n".utf8)),
            AntigravityLogin.email(in: Data("Logged in as not-an-email.\n".utf8)),
            AntigravityLogin.email(in: Data("Logged in as two words@example.invalid.\n".utf8)),
            AntigravityLogin.email(in: Data("No login line here\n".utf8))
        ]
        let codes = [
            AntigravityLogin.validatedCode("  https://antigravity.google/oauth-callback?code=123  \n"),
            AntigravityLogin.validatedCode("   \n  "),
            AntigravityLogin.validatedCode("first\nsecond"),
            AntigravityLogin.validatedCode(longCode)
        ]

        // Assert
        XCTAssertEqual(emails, ["fake-owner@example.invalid", nil, nil, nil])
        XCTAssertEqual(codes, ["https://antigravity.google/oauth-callback?code=123", nil, nil, nil])
    }

    // MARK: Words and menu

    // Value: protects=Antigravity error captions refer to the official agy CLI (never Chrome or the old desktop hub);
    //   fails_when=stale hub or Chrome wording shows on Antigravity cards; why_new=CLI migration (#59);
    //   seam=none; no_claim=popover layout
    @MainActor func testAntigravityCaptionsNameTheOfficialCLIAndNotChromeOrTheDesktopApp() {
        // Arrange
        let button = "Connect Antigravity"

        // Act
        let sentences = [
            ProviderModel.caption(for: .signInEnded, provider: "Antigravity", button: button),
            ProviderModel.caption(for: .unavailable(status: AntigravityUsage.cliMissing), provider: "Antigravity", button: button),
            ProviderModel.pressCaption(for: .unavailable(status: AntigravityUsage.cliMissing), provider: "Antigravity", button: button),
            ProviderModel.caption(for: .unavailable(status: AntigravityUsage.cliFailed), provider: "Antigravity", button: button),
            ProviderModel.pressCaption(for: .unavailable(status: AntigravityUsage.cliFailed), provider: "Antigravity", button: button),
            ProviderModel.caption(for: .offline, provider: "Antigravity", button: button),
            ProviderModel.pressCaption(for: .offline, provider: "Antigravity", button: button),
            ProviderModel.caption(for: .signInEnded, provider: "Muse", button: "Connect Muse")
        ]

        // Assert
        XCTAssertEqual(sentences, [
            "Antigravity sign-in ended. Press Connect Antigravity to sign in again.",
            "Install Antigravity CLI (agy) 1.5.22 or later, then press Refresh.",
            "Install Antigravity CLI (agy) 1.5.22 or later, then press Connect Antigravity again.",
            "Antigravity CLI couldn’t complete the request. Showing the last reading. Press Refresh to try again.",
            "Antigravity CLI couldn’t complete the request. Press Connect Antigravity again.",
            "Antigravity CLI timed out. Showing the last reading. Press Refresh to try again.",
            "Antigravity CLI timed out. Press Connect Antigravity again.",
            "Sign-in ended. Sign in in Chrome, then press Connect Muse."
        ])
    }

    // Value: protects=the … menu always offers one Disconnect Antigravity item regardless of how many model cards
    //   are displayed; fails_when=each card gets its own broken disconnect entry; why_new=retains single-provider
    //   disconnect under CLI cards (#59); seam=none; no_claim=the drawn menu
    @MainActor func testTheMenuOffersOneDisconnectAntigravityWhateverTheNumberOfCards() async throws {
        // Arrange
        let groups = try XCTUnwrap(AntigravityUsage.groups(from: fakeCLIUsage))
        let cards = groups.map { AntigravityUsage.card($0, now: now) }
        let model = ProviderModel(source: ControlledSource(ProviderSnapshot(cards: cards, problems: [:], connected: true)),
                                  text: AntigravityUsage.text, openInChrome: { _ in .opened }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })

        // Act
        await model.restore().value

        // Assert
        XCTAssertEqual(model.removals.map(\.title), ["Disconnect Antigravity"])
        XCTAssertEqual(model.removals.map(\.id), ["antigravity"])
    }
}

final class AntigravityQuotaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_400_000)

    private func stream(emitting code: String) -> AsyncStream<String> {
        AsyncStream { continuation in
            continuation.yield(code)
            continuation.finish()
        }
    }

    // Value: protects=interactive Connect signs in via CLI, fetches initial usage, persists profile + cards, and
    //   clears legacy v1.9.0 hub key; fails_when=Connect omits initial usage or leaves legacy keys behind;
    //   why_new=new CLI sign-in flow (#59); seam=FakeAntigravityCLI; no_claim=real agy binary (tested in AntigravityCLITests)
    func testInteractiveConnectSignsInFetchesUsageAndPersistsProfile() async {
        // Arrange
        let defaults = freshAntigravityDefaults()
        defaults.set(true, forKey: AntigravityQuota.legacyConnectedKey)
        let cli = FakeAntigravityCLI()
        let quota = AntigravityQuota(defaults: defaults, cli: cli, clock: { self.now })
        let promptedURLs = URLRecorder()

        // Act
        let outcome = await quota.connectInteractive(
            now: now,
            prompt: { url in promptedURLs.append(url) },
            pastedCode: stream(emitting: "https://antigravity.google/oauth-callback?code=fake")
        )

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertEqual(outcome.events, [ProviderEvent(account: nil, code: .ready, detail: nil)])
        XCTAssertTrue(outcome.snapshot.connected)
        XCTAssertEqual(outcome.snapshot.cards.map(\.id), ["antigravity:gemini", "antigravity:3p"])
        XCTAssertEqual(promptedURLs.urls.count, 1)
        XCTAssertEqual(AntigravityProfile.load(from: defaults)?.email, "fake-owner@example.invalid")
        XCTAssertNil(defaults.object(forKey: AntigravityQuota.legacyConnectedKey))
        XCTAssertEqual(cli.calls, ["create", "markPending", "signIn", "usage", "accept"])
    }

    // Value: protects=user-initiated .popover and .refresh invoke agy usage --json while unattended .scheduled timers/wakes
    //   return the saved cards without running agy; fails_when=background polling runs agy or popover open stays stale;
    //   why_new=Issue #69 Antigravity 5h reset countdown; seam=FakeAntigravityCLI; no_claim=ProviderModel 5m cooldown (tested separately)
    func testPopoverAndManualRefreshRunCLIWhileScheduledReturnsSavedCardsWithoutRunningCLI() async {
        // Arrange
        let defaults = freshAntigravityDefaults()
        let cli = FakeAntigravityCLI()
        let quota = AntigravityQuota(defaults: defaults, cli: cli, clock: { self.now })
        _ = await quota.connectInteractive(now: now, prompt: { _ in }, pastedCode: stream(emitting: "code-1"))
        let callsAfterConnect = cli.calls.count

        // Act
        let scheduled = await quota.refresh(.scheduled, now: now.addingTimeInterval(1_800))
        let callsAfterScheduled = cli.calls.count
        let popover = await quota.refresh(.popover, now: now.addingTimeInterval(1_860))
        let manual = await quota.refresh(.refresh, now: now.addingTimeInterval(1_920))

        // Assert
        XCTAssertEqual(callsAfterScheduled, callsAfterConnect)
        XCTAssertEqual(scheduled.events, [])
        XCTAssertEqual(scheduled.snapshot.cards.first?.retrieved, now)
        XCTAssertEqual(popover.events, [ProviderEvent(account: nil, code: .ready, detail: nil)])
        XCTAssertEqual(popover.snapshot.cards.first?.retrieved, now.addingTimeInterval(1_860))
        XCTAssertEqual(manual.events, [ProviderEvent(account: nil, code: .ready, detail: nil)])
        XCTAssertEqual(manual.snapshot.cards.first?.retrieved, now.addingTimeInterval(1_920))
        XCTAssertEqual(cli.calls.count, callsAfterConnect + 2)
    }

    // Value: protects=re-sign-in persists the new profile and cards before attempting to remove the old profile, so a
    //   failed old-profile removal never destroys the newly authenticated profile (plan review R6 / O1);
    //   fails_when=old profile is deleted first or new profile is discarded on cleanup error; why_new=crash-safe
    //   re-sign-in (#59); seam=FakeAntigravityCLI; no_claim=real filesystem recovery (tested in AntigravityCLITests)
    func testReSignInPersistsNewProfileBeforeRemovingOldProfileEvenIfOldRemovalFails() async throws {
        // Arrange
        let defaults = freshAntigravityDefaults()
        let cli = FakeAntigravityCLI()
        let quota = AntigravityQuota(defaults: defaults, cli: cli, clock: { self.now })
        _ = await quota.connectInteractive(now: now, prompt: { _ in }, pastedCode: stream(emitting: "code-1"))
        let firstProfile = try XCTUnwrap(AntigravityProfile.load(from: defaults))
        cli.removeErrorForProfile = firstProfile.id
        cli.signInResult = .success(Data("Logged in as second@example.invalid.\n".utf8))

        // Act
        let outcome = await quota.connectInteractive(now: now.addingTimeInterval(60), prompt: { _ in }, pastedCode: stream(emitting: "code-2"))
        let secondProfile = try XCTUnwrap(AntigravityProfile.load(from: defaults))

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        XCTAssertNotEqual(secondProfile.id, firstProfile.id)
        XCTAssertEqual(secondProfile.email, "second@example.invalid")
        XCTAssertEqual(cli.acceptedProfiles, [firstProfile.id, secondProfile.id])
        let acceptIndex = try XCTUnwrap(cli.calls.lastIndex(of: "accept"))
        let removeOldIndex = try XCTUnwrap(cli.calls.lastIndex(of: "remove:\(firstProfile.id.uuidString)"))
        XCTAssertLessThan(acceptIndex, removeOldIndex)
    }

    // Value: protects=CLI error cases map cleanly to cli_missing, signInEnded, offline, and cli_failed without
    //   leaking raw errors or breaking saved cards on refresh; fails_when=error mapping drops cards or logs raw text;
    //   why_new=closed AntigravityCLIError mapping (#59); seam=FakeAntigravityCLI; no_claim=real agy stderr
    func testRefreshErrorsKeepSavedCardsAndMapToExpectedProblemsAndLogEvents() async {
        // Arrange
        let cases: [(AntigravityCLIError, QuotaProblem, ProviderEvent)] = [
            (.cliMissing, .unavailable(status: "cli_missing"), ProviderEvent(account: nil, code: .unavailable, detail: "status=cli_missing")),
            (.signInExpired, .signInEnded, ProviderEvent(account: nil, code: .signInExpired, detail: nil)),
            (.timedOut, .offline, ProviderEvent(account: nil, code: .offline, detail: nil)),
            (.failed, .unavailable(status: "cli_failed"), ProviderEvent(account: nil, code: .unavailable, detail: "status=cli_failed"))
        ]

        for (error, expectedProblem, expectedEvent) in cases {
            let defaults = freshAntigravityDefaults()
            let cli = FakeAntigravityCLI()
            let quota = AntigravityQuota(defaults: defaults, cli: cli)
            _ = await quota.connectInteractive(now: now, prompt: { _ in }, pastedCode: stream(emitting: "code-1"))
            cli.usageResult = .failure(error)

            // Act
            let outcome = await quota.refresh(.refresh, now: now.addingTimeInterval(60))

            // Assert
            XCTAssertEqual(outcome.snapshot.cards.map(\.id), ["antigravity:gemini", "antigravity:3p"])
            XCTAssertEqual(outcome.snapshot.problems, ["antigravity:gemini": expectedProblem, "antigravity:3p": expectedProblem])
            XCTAssertEqual(outcome.events, [expectedEvent])
        }
    }

    // Value: protects=Disconnect removes the CLI profile folder before clearing preferences, keeps Disconnect
    //   available if folder deletion fails, and drops an in-flight refresh result if Disconnect races it;
    //   fails_when=preferences clear while profile tokens remain on disk or late refresh resurrects cards;
    //   why_new=CLI profile disconnect contract (#59); seam=FakeAntigravityCLI; no_claim=real filesystem deletion
    func testDisconnectRemovesProfileBeforePreferencesAndDropsRacingRefresh() async throws {
        // Arrange: failed folder removal keeps the connection so the user can retry.
        let defaults = freshAntigravityDefaults()
        let cli = FakeAntigravityCLI()
        let quota = AntigravityQuota(defaults: defaults, cli: cli)
        _ = await quota.connectInteractive(now: now, prompt: { _ in }, pastedCode: stream(emitting: "code-1"))
        let profile = try XCTUnwrap(AntigravityProfile.load(from: defaults))
        cli.removeError = .profileRemoveFailed

        // Act
        let failedRemove = await quota.remove("antigravity")
        let profileAfterFailedRemove = AntigravityProfile.load(from: defaults)
        cli.removeError = nil
        cli.beforeUsage = { _ in _ = await quota.remove("antigravity") }
        let racingRefresh = await quota.refresh(.refresh, now: now.addingTimeInterval(60))

        // Assert
        XCTAssertTrue(failedRemove.snapshot.connected)
        XCTAssertEqual(failedRemove.kept, ProviderEvent(account: nil, code: .unexpected, detail: "error=antigravity:profile_remove"))
        XCTAssertEqual(profileAfterFailedRemove, profile)
        XCTAssertFalse(racingRefresh.snapshot.connected)
        XCTAssertEqual(racingRefresh.snapshot.cards, [])
        XCTAssertNil(AntigravityProfile.load(from: defaults))
        XCTAssertEqual(cli.removedProfiles, [profile.id])
    }

    // Value: protects=legacy v1.9.0 preferences without an antigravity-profile-v1 record appear disconnected so the
    //   user upgrades cleanly into the CLI sign-in flow; fails_when=legacy hub state pretends to be connected;
    //   why_new=v1.9.0 -> v1.10.0 migration (#59); seam=none; no_claim=none
    func testLegacyConnectedPreferenceWithoutCLIProfileStartsDisconnected() async {
        // Arrange
        let defaults = freshAntigravityDefaults()
        defaults.set(true, forKey: AntigravityQuota.legacyConnectedKey)
        let quota = AntigravityQuota(defaults: defaults, cli: FakeAntigravityCLI())

        // Act
        let snapshot = await quota.snapshot()

        // Assert
        XCTAssertEqual(snapshot, ProviderSnapshot())
    }

    // Value: protects=failed retirement tracks the old UUID so Disconnect retries deleting it and refuses to clear
    //   preferences until deletion succeeds, while post-login cards stamp the fetch completion clock (review fixes);
    //   fails_when=retired folders leak or card timestamps lag by browser login time; why_new=pre-landing review;
    //   seam=FakeAntigravityCLI; no_claim=real disk errors
    func testFailedRetirementIsRetriedOnDisconnectAndCardsStampPostFetchTime() async throws {
        // Arrange
        let defaults = freshAntigravityDefaults()
        let cli = FakeAntigravityCLI()
        let clock = ManualClock(now)
        let quota = AntigravityQuota(defaults: defaults, cli: cli, clock: { clock.now })
        _ = await quota.connectInteractive(now: now, prompt: { _ in }, pastedCode: stream(emitting: "code-1"))
        let firstID = try XCTUnwrap(AntigravityProfile.load(from: defaults)?.id)
        cli.removeErrorForProfile = firstID
        clock.advance(420) // 7 minutes spent in browser OAuth

        // Act
        let reconnected = await quota.connectInteractive(now: now, prompt: { _ in }, pastedCode: stream(emitting: "code-2"))
        let keptDisconnect = await quota.remove("antigravity")
        cli.removeErrorForProfile = nil
        let cleanDisconnect = await quota.remove("antigravity")

        // Assert: newly fetched cards carry the post-fetch timestamp (now + 420), not pre-login now.
        XCTAssertEqual(reconnected.snapshot.cards.first?.retrieved, now.addingTimeInterval(420))
        XCTAssertNotNil(keptDisconnect.kept)
        XCTAssertFalse(cleanDisconnect.snapshot.connected)
        XCTAssertNil(cleanDisconnect.kept)
        XCTAssertTrue(cli.removedProfiles.contains(firstID))
    }

    // Value: protects=non-interactive connect fallback does not touch disk or run agy, and cached readings with a
    //   mismatched profile UUID or legacy v1.9.0 key are never paired with a CLI profile (review fixes);
    //   fails_when=downgrade/re-upgrade pairs desktop cards with a CLI profile or connect(now:) spawns agy;
    //   why_new=pre-landing review; seam=FakeAntigravityCLI; no_claim=none
    func testNonInteractiveConnectIsNoOpAndMismatchedReadingIsIgnored() async throws {
        // Arrange
        let defaults = freshAntigravityDefaults()
        let cli = FakeAntigravityCLI()
        let quota = AntigravityQuota(defaults: defaults, cli: cli)
        let profile = AntigravityProfile(id: UUID(), email: "a@example.invalid")
        defaults.set(try JSONEncoder().encode(profile), forKey: AntigravityQuota.profileKey)
        defaults.set(Data(#"{"cards":[],"problem":null}"#.utf8), forKey: AntigravityQuota.legacyReadingKey)

        // Act
        let fallback = await quota.connect(now: now)

        // Assert
        XCTAssertEqual(cli.calls, [])
        XCTAssertTrue(fallback.snapshot.connected)
        XCTAssertEqual(fallback.snapshot.cards, [])
    }
}

final class TransportHTTPSOnlyTests: XCTestCase {
    private func request(_ url: String, method: String = "POST") -> URLRequest {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = method
        return request
    }

    private func isRefused(_ transport: URLSessionTransport, _ request: URLRequest) async -> Bool {
        do {
            _ = try await transport.send(request, timeout: 5)
            return false
        } catch {
            return (error as? URLError)?.code == .badURL
        }
    }

    // Value: protects=after removing Antigravity's loopback hub RPC, every URLSessionTransport in MyUsage rejects
    //   plain HTTP including 127.0.0.1; fails_when=plain HTTP loopback exception remains active;
    //   why_new=loopback HTTP exception removal (#59); seam=DummyTransportProtocol; no_claim=real sockets
    func testEveryHTTPTransportRefusesPlainHTTPIncludingLoopback() async {
        // Arrange
        let loopbackRule = [URLSessionTransport.Rule(host: "127.0.0.1", methods: ["POST"])]
        let loopback = URLSessionTransport(protocolClasses: [DummyTransportProtocol.self], allowing: loopbackRule)
        let muse = URLSessionTransport(protocolClasses: [DummyTransportProtocol.self], allowing: MuseUsage.rules)
        let console = URLSessionTransport(protocolClasses: [DummyTransportProtocol.self], allowing: ClaudeConsole.rules)
        let codeRabbit = URLSessionTransport(protocolClasses: [DummyTransportProtocol.self])

        // Act
        let refused = [
            await isRefused(loopback, request("http://127.0.0.1:51731/call")),
            await isRefused(muse, request("http://muse.ai/", method: "GET")),
            await isRefused(console, request("http://platform.claude.com/api/organizations", method: "GET")),
            await isRefused(codeRabbit, request("http://127.0.0.1:51731/call"))
        ]

        // Assert
        XCTAssertEqual(refused, [true, true, true, true])
    }
}

private final class URLRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URL] = []
    var urls: [URL] { lock.withLock { items } }
    func append(_ url: URL) { lock.withLock { items.append(url) } }
}
