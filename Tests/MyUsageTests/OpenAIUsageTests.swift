import Foundation
import XCTest
@testable import MyUsage

/// Verifies OpenAI Platform request builders, JSON decoders, bounded float-to-cent conversion, grant classification,
/// ordering, card formatting, and credential redaction.
final class OpenAIUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    // MARK: Request Builders & Redaction

    // Value: protects=OpenAI request builders send expected URLs, methods, headers, body, and zero Cookie headers;
    //   fails_when=onboarding/login or billing endpoints use wrong method, host, or miss OpenAI-Organization;
    //   no_claim=live OpenAI server acceptance (builder contract only)
    func testRequestBuildersSendExpectedMethodsHeadersAndNoCookies() {
        // Arrange
        let session = OpenAIUsage.Session(sensitiveID: "sess-fake123456")

        // Act
        let login = OpenAIUsage.loginRequest(accessToken: "tok-fake", userAgent: "MyUsage/1.12.5")
        let credits = OpenAIUsage.creditGrantsRequest(session: session, organization: "org-fake1234", userAgent: "MyUsage/1.12.5")
        let subscription = OpenAIUsage.subscriptionRequest(session: session, organization: "org-fake1234", userAgent: "MyUsage/1.12.5")

        // Assert
        XCTAssertEqual(login.httpMethod, "POST")
        XCTAssertEqual(login.url?.absoluteString, "https://api.openai.com/v1/dashboard/onboarding/login")
        XCTAssertEqual(login.value(forHTTPHeaderField: "Authorization"), "Bearer tok-fake")
        XCTAssertEqual(login.value(forHTTPHeaderField: "Content-Type"), "application/json")
        XCTAssertEqual(login.value(forHTTPHeaderField: "User-Agent"), "MyUsage/1.12.5")
        XCTAssertNil(login.value(forHTTPHeaderField: "Cookie"))
        XCTAssertEqual(login.httpBody, Data("{\"app\":\"api\"}".utf8))

        XCTAssertEqual(credits.httpMethod, "GET")
        XCTAssertEqual(credits.url?.absoluteString, "https://api.openai.com/v1/dashboard/billing/credit_grants")
        XCTAssertEqual(credits.value(forHTTPHeaderField: "Authorization"), "Bearer sess-fake123456")
        XCTAssertEqual(credits.value(forHTTPHeaderField: "OpenAI-Organization"), "org-fake1234")
        XCTAssertNil(credits.value(forHTTPHeaderField: "Cookie"))

        XCTAssertEqual(subscription.httpMethod, "GET")
        XCTAssertEqual(subscription.url?.absoluteString, "https://api.openai.com/v1/dashboard/billing/subscription")
        XCTAssertEqual(subscription.value(forHTTPHeaderField: "Authorization"), "Bearer sess-fake123456")
        XCTAssertEqual(subscription.value(forHTTPHeaderField: "OpenAI-Organization"), "org-fake1234")
    }

    // Value: protects=OpenAIUsage.Session never leaks sensitive_id through description or debugDescription;
    //   fails_when=a sess-... token appears in string interpolation or Swift diagnostics; no_claim=none beyond protects
    func testSessionDescriptionAlwaysRedactsSensitiveID() {
        // Arrange
        let session = OpenAIUsage.Session(sensitiveID: "sess-never-show-this")

        // Act & Assert
        XCTAssertEqual("\(session)", "OpenAISession(<redacted>)")
        XCTAssertEqual(String(reflecting: session), "OpenAISession(<redacted>)")
    }

    // MARK: Login Decoder

    // Value: protects=login(from:) parses sess-... token, optional email, and deduplicated organizations;
    //   fails_when=valid onboarding/login payload fails decoding or duplicates an organization;
    //   no_claim=live OpenAI onboarding/login schema stability (synthetic JSON)
    func testLoginDecoderParsesValidSessionEmailAndDeduplicatedOrganizations() throws {
        // Arrange
        let body = Data("""
        {
          "user": {
            "id": "user-fake1",
            "email": "owner@example.invalid",
            "session": { "sensitive_id": "sess-fake999", "expires_at": null },
            "orgs": {
              "data": [
                { "id": "org-alpha123", "title": "Personal", "is_default": true },
                { "id": "org-alpha123", "title": "Duplicate", "is_default": false },
                { "id": "org-beta4567", "title": "Team", "is_default": false }
              ]
            }
          }
        }
        """.utf8)

        // Act
        let result = try OpenAIUsage.login(from: body)

        // Assert
        XCTAssertEqual(result.session.sensitiveID, "sess-fake999")
        XCTAssertEqual(result.email, "owner@example.invalid")
        XCTAssertEqual(result.organizations, [
            OpenAIUsage.Organization(id: "org-alpha123", title: "Personal", isDefault: true),
            OpenAIUsage.Organization(id: "org-beta4567", title: "Team", isDefault: false)
        ])
    }

    // Value: protects=login(from:) rejects missing sess- prefix, whitespace in sensitive_id, or invalid org IDs with
    //   openai_login; fails_when=malformed session or path-injectable org ID is accepted; no_claim=none beyond protects
    func testLoginDecoderRejectsMalformedSessionOrInvalidOrgIDWithOpenAILoginRule() {
        // Arrange
        let cases: [String] = [
            #"{"user":{"session":{"sensitive_id":"not-a-sess"},"orgs":{"data":[]}}}"#,
            #"{"user":{"session":{"sensitive_id":"sess-has space"},"orgs":{"data":[]}}}"#,
            #"{"user":{"session":{"sensitive_id":"sess-ok123"},"orgs":{"data":[{"id":"bad/org"}]}}}"#,
            #"{"user":{"session":{"sensitive_id":"sess-ok123"},"orgs":{"data":"not-an-array"}}}"#
        ]

        // Act & Assert
        for json in cases {
            XCTAssertThrowsError(try OpenAIUsage.login(from: Data(json.utf8))) { error in
                XCTAssertEqual(error as? OpenAIUsage.FormatError, OpenAIUsage.FormatError(rule: .openaiLogin))
            }
        }
    }

    // MARK: Subscription Badge Decoder

    // Value: protects=subscription(from:) formats trust_tier "tier4" as "Tier 4", falls back to plan.title, and
    //   returns nil on malformed payloads without failing the card; fails_when=tier badge formats wrong or throws;
    //   no_claim=live OpenAI subscription response fields (synthetic JSON)
    func testSubscriptionDecoderFormatsTrustTierFallsBackToPlanTitleAndDegradesToNil() {
        // Arrange
        let tierBody = Data(#"{"trust_tier":"tier4","plan":{"title":"Pay-as-you-go"}}"#.utf8)
        let upperTierBody = Data(#"{"trust_tier":"Tier12"}"#.utf8)
        let planOnlyBody = Data(#"{"trust_tier":"free","plan":{"title":"Pay-as-you-go"}}"#.utf8)
        let brokenBody = Data("not-json".utf8)

        // Act & Assert
        XCTAssertEqual(OpenAIUsage.subscription(from: tierBody).badge, "Tier 4")
        XCTAssertEqual(OpenAIUsage.subscription(from: upperTierBody).badge, "Tier 12")
        XCTAssertEqual(OpenAIUsage.subscription(from: planOnlyBody).badge, "Pay-as-you-go")
        XCTAssertNil(OpenAIUsage.subscription(from: brokenBody).badge)
    }

    // MARK: Credit Grants Decoder & Bounded Float Conversion

    // Value: protects=credit grant labels classify ChatGPT promo, purchased invoice, and other promotional grants
    //   and sort soonest expiry first, promotional before purchased on ties, then effective_at;
    //   fails_when=grant labels misclassify or ordering breaks; no_claim=live OpenAI grant ID prefixes (synthetic JSON)
    func testCreditsAndCardClassifySortAndFormatActiveGrants() throws {
        // Arrange
        let soon = now.timeIntervalSince1970 + 86_400
        let later = now.timeIntervalSince1970 + 10 * 86_400
        let body = Data("""
        {
          "object": "credit_summary",
          "total_available": 196.90,
          "grants": {
            "object": "list",
            "data": [
              { "id": "in_purchased_1", "grant_amount": 30.0, "used_amount": 15.50, "effective_at": 1795000000, "expires_at": \(soon), "is_scheduled": false },
              { "id": "chatgpt_api_credits_promo_1", "grant_amount": 100.0, "used_amount": 17.60, "effective_at": 1796000000, "expires_at": \(soon), "is_scheduled": false },
              { "id": "promo_other_1", "grant_amount": 100.0, "used_amount": 0.0, "effective_at": 1796500000, "expires_at": \(later), "is_scheduled": false }
            ]
          }
        }
        """.utf8)

        // Act
        let credits = try OpenAIUsage.credits(from: body, now: now)
        let card = OpenAIUsage.card(id: "org-fake1234", title: "owner@example.invalid", badge: "Tier 4",
                                    credits: credits, now: now)

        // Assert
        XCTAssertEqual(card.badge, "Tier 4")
        XCTAssertEqual(card.lines.count, 4)
        XCTAssertEqual(card.lines[0], .meter(label: "ChatGPT credit", usedPercent: 17.6, value: "$82.40 left",
                                             ends: Date(timeIntervalSince1970: soon), kind: .credit))
        XCTAssertEqual(card.lines[1], .meter(label: "Purchased credit", usedPercent: 15.50 / 30.0 * 100.0,
                                             value: "$14.50 left", ends: Date(timeIntervalSince1970: soon), kind: .credit))
        XCTAssertEqual(card.lines[2], .meter(label: "Promotional credit", usedPercent: 0, value: "$100.00 left",
                                             ends: Date(timeIntervalSince1970: later), kind: .credit))
        XCTAssertEqual(card.lines[3], .amount(label: "Total balance", value: "$196.90"))
    }

    // Value: protects=cards cap grant gauges at 6 and fold additional active grants into "More grants";
    //   fails_when=7+ grants overflow the popover or omit the "+N" summary row; no_claim=none beyond protects
    func testCardCapsGrantRowsAtSixAndAppendsMoreGrantsSummary() throws {
        // Arrange
        let grants = (1...8).map { i in
            OpenAIUsage.Grant(
                id: "in_\(i)", label: "Purchased credit", grantAmountCents: 1000, remainingCents: 500,
                usedPercent: 50, effectiveAt: nil, expiresAt: now.addingTimeInterval(Double(i) * 86_400),
                promotional: false
            )
        }
        let credits = OpenAIUsage.Credits(totalAvailableCents: 4000, grants: grants)

        // Act
        let card = OpenAIUsage.card(id: "org-fake", title: "owner@example.invalid", badge: nil, credits: credits, now: now)

        // Assert
        XCTAssertEqual(card.lines.count, 8) // 6 meters + More grants + Total balance
        XCTAssertEqual(card.lines[6], .amount(label: "More grants", value: "+2"))
        XCTAssertEqual(card.lines[7], .amount(label: "Total balance", value: "$40.00"))
    }

    // Value: protects=null, omitted, or empty grants produce a valid balance-only card for zero, positive, and
    //   negative total_available without throwing openai_credits; fails_when=empty/null grants throw or show $0.00
    //   when total_available is nonzero; no_claim=live OpenAI empty-grant payload shape (synthetic JSON)
    func testNullOmittedAndEmptyGrantsProduceBalanceOnlyCardsForZeroPositiveAndNegativeBalances() throws {
        // Arrange
        let zeroNull = Data(#"{"total_available":0.0,"grants":null}"#.utf8)
        let positiveOmitted = Data(#"{"total_available":25.50}"#.utf8)
        let emptyListData = Data(#"{"total_available":10.00,"grants":{"data":[]}}"#.utf8)
        let nullDataField = Data(#"{"total_available":-12.34,"grants":{"data":null}}"#.utf8)

        // Act
        let c0 = OpenAIUsage.card(id: "o", title: "t", badge: nil, credits: try OpenAIUsage.credits(from: zeroNull, now: now), now: now)
        let cPos = OpenAIUsage.card(id: "o", title: "t", badge: nil, credits: try OpenAIUsage.credits(from: positiveOmitted, now: now), now: now)
        let cEmpty = OpenAIUsage.card(id: "o", title: "t", badge: nil, credits: try OpenAIUsage.credits(from: emptyListData, now: now), now: now)
        let cNeg = OpenAIUsage.card(id: "o", title: "t", badge: nil, credits: try OpenAIUsage.credits(from: nullDataField, now: now), now: now)

        // Assert
        XCTAssertEqual(c0.lines, [.amount(label: "Total balance", value: "$0.00")])
        XCTAssertEqual(cPos.lines, [.amount(label: "Total balance", value: "$25.50")])
        XCTAssertEqual(cEmpty.lines, [.amount(label: "Total balance", value: "$10.00")])
        XCTAssertEqual(cNeg.lines, [.amount(label: "Unpaid balance", value: "$12.34")])
    }

    // Value: protects=inactive, scheduled, future-effective, expired, zero-amount stub, and overused grants are
    //   filtered or clamped without NaN or negative remaining balances; fails_when=grant_amount == 0 divides by zero
    //   or used_amount > grant_amount shows negative "$ left"; no_claim=none beyond protects
    func testCreditsSkipsZeroStubScheduledFutureExpiredAndOverusedGrantsSafely() throws {
        // Arrange
        let future = now.timeIntervalSince1970 + 86_400
        let past = now.timeIntervalSince1970 - 86_400
        let body = Data("""
        {
          "total_available": 5.00,
          "grants": {
            "data": [
              { "id": "in_zero", "grant_amount": 0.0, "used_amount": 0.0, "effective_at": \(past), "expires_at": \(future), "is_scheduled": false },
              { "id": "in_scheduled", "grant_amount": 10.0, "used_amount": 0.0, "effective_at": \(past), "expires_at": \(future), "is_scheduled": true },
              { "id": "in_future", "grant_amount": 10.0, "used_amount": 0.0, "effective_at": \(future), "expires_at": \(future + 1000), "is_scheduled": false },
              { "id": "in_expired", "grant_amount": 10.0, "used_amount": 0.0, "effective_at": \(past - 1000), "expires_at": \(past), "is_scheduled": false },
              { "id": "in_overused", "grant_amount": 10.0, "used_amount": 10.05, "effective_at": \(past), "expires_at": \(future), "is_scheduled": false },
              { "id": "in_active", "grant_amount": 10.0, "used_amount": 5.0, "effective_at": \(past), "expires_at": \(future), "is_scheduled": false }
            ]
          }
        }
        """.utf8)

        // Act
        let credits = try OpenAIUsage.credits(from: body, now: now)

        // Assert
        XCTAssertEqual(credits.grants.map(\.id), ["in_active"])
        XCTAssertEqual(credits.grants[0].remainingCents, 500)
        XCTAssertEqual(credits.grants[0].usedPercent, 50.0, accuracy: 0.001)
    }

    // Value: protects=exact Decimal cent rounding (1.005 -> $1.01, ties away from zero), pre-rounding sign validation
    //   (rejecting sub-cent negative used_amount -0.004), and overflow/boolean rejection via OpenAIUsage.credits without
    //   trapping; fails_when=binary float drift rounds 1.005 to $1.00, negative sub-cent usage inflates remaining credit,
    //   or huge/boolean numbers crash or pass validation; seam=none; no_claim=none beyond protects
    func testBoundedDollarConversionRejectsOverflowNonFiniteAndBooleansWithoutTrapping() throws {
        // Exact Decimal rounding: 1.005 -> 101 cents ($1.01), -1.005 -> -101 cents (-$1.01), 1.004 - 0.005 -> 100 cents.
        let halfCentBody = Data("""
        {
          "total_available": 1.005,
          "grants": {
            "data": [
              { "id": "in_half", "grant_amount": 1.004, "used_amount": 0.005, "is_scheduled": false }
            ]
          }
        }
        """.utf8)
        let halfCent = try OpenAIUsage.credits(from: halfCentBody, now: now)
        XCTAssertEqual(halfCent.totalAvailableCents, 101)
        XCTAssertEqual(halfCent.grants.first?.remainingCents, 100)

        let negHalfCent = try OpenAIUsage.credits(from: Data(#"{"total_available":-1.005,"grants":null}"#.utf8), now: now)
        XCTAssertEqual(negHalfCent.totalAvailableCents, -101)

        // Sub-cent negative used_amount (-0.004) must be rejected BEFORE rounding instead of inflating remaining balance.
        let subCentNegative = Data(#"{"total_available":1.0,"grants":{"data":[{"id":"in_1","grant_amount":1.004,"used_amount":-0.004}]}}"#.utf8)
        XCTAssertThrowsError(try OpenAIUsage.credits(from: subCentNegative, now: now)) { error in
            XCTAssertEqual(error as? OpenAIUsage.FormatError, OpenAIUsage.FormatError(rule: .openaiGrantAmount))
        }

        // Overflow (1e20, -1e20) and booleans at the real JSON credits boundary.
        for badTotal in [#"{"total_available":1e20,"grants":null}"#,
                         #"{"total_available":-1e20,"grants":null}"#,
                         #"{"total_available":true,"grants":null}"#,
                         #"{"total_available":"10.0","grants":null}"#] {
            XCTAssertThrowsError(try OpenAIUsage.credits(from: Data(badTotal.utf8), now: now)) { error in
                XCTAssertEqual(error as? OpenAIUsage.FormatError, OpenAIUsage.FormatError(rule: .openaiCredits))
            }
        }
        for badGrant in [#"{"total_available":10.0,"grants":{"data":[{"id":"in_1","grant_amount":10.0,"used_amount":-1.0}]}}"#,
                         #"{"total_available":10.0,"grants":{"data":[{"id":"in_1","grant_amount":true,"used_amount":0.0}]}}"#,
                         #"{"total_available":10.0,"grants":{"data":[{"id":"in_1","grant_amount":1e20,"used_amount":0.0}]}}"#] {
            XCTAssertThrowsError(try OpenAIUsage.credits(from: Data(badGrant.utf8), now: now)) { error in
                XCTAssertEqual(error as? OpenAIUsage.FormatError, OpenAIUsage.FormatError(rule: .openaiGrantAmount))
            }
        }
        let wrongGrantsType = Data(#"{"total_available":10.0,"grants":[]}"#.utf8)
        XCTAssertThrowsError(try OpenAIUsage.credits(from: wrongGrantsType, now: now)) { error in
            XCTAssertEqual(error as? OpenAIUsage.FormatError, OpenAIUsage.FormatError(rule: .openaiCredits))
        }
        // A present grants object missing `data` (e.g. schema drift `{"items":[...]}` or `{}`) must throw openai_credits,
        // while omitted `grants`, `grants: null`, `grants: {"data": null}`, and `grants: {"data": []}` remain valid.
        for missingDataGrants in [#"{"total_available":10.0,"grants":{}}"#,
                                  #"{"total_available":10.0,"grants":{"items":[{"id":"in_1","grant_amount":10.0,"used_amount":0.0}]}}"#] {
            XCTAssertThrowsError(try OpenAIUsage.credits(from: Data(missingDataGrants.utf8), now: now)) { error in
                XCTAssertEqual(error as? OpenAIUsage.FormatError, OpenAIUsage.FormatError(rule: .openaiCredits))
            }
        }
        for validEmptyGrants in [#"{"total_available":10.0}"#,
                                 #"{"total_available":10.0,"grants":null}"#,
                                 #"{"total_available":10.0,"grants":{"data":null}}"#,
                                 #"{"total_available":10.0,"grants":{"data":[]}}"#] {
            let empty = try OpenAIUsage.credits(from: Data(validEmptyGrants.utf8), now: now)
            XCTAssertEqual(empty.totalAvailableCents, 1000)
            XCTAssertTrue(empty.grants.isEmpty)
        }
        // Embedded control characters in sensitive_id are rejected.
        let badControlSess = Data(#"{"user":{"id":"user-1","session":{"sensitive_id":"sess-abc\u0007def"},"orgs":{"data":[]}}}"#.utf8)
        XCTAssertThrowsError(try OpenAIUsage.login(from: badControlSess)) { error in
            XCTAssertEqual(error as? OpenAIUsage.FormatError, OpenAIUsage.FormatError(rule: .openaiLogin))
        }
    }

    // Value: protects=403 error body classifiers distinguish OpenAI session-ended codes from role denial and non-JSON
    //   edge/WAF blocks; fails_when=a Cloudflare HTML 403 is misclassified as accessDenied or expired session;
    //   no_claim=exhaustive OpenAI error code catalog (known codes only)
    func testHTTP403ClassifiersDistinguishEndedSessionRoleDenialAndNonJSONBlocks() {
        // Arrange
        let expired = Data(#"{"error":{"code":"session_expired","message":"expired"}}"#.utf8)
        let invalidKey = Data(#"{"error":{"code":"invalid_api_key"}}"#.utf8)
        let denied = Data(#"{"error":{"code":"insufficient_permissions"}}"#.utf8)
        let htmlBlock = Data("<html>403 Forbidden</html>".utf8)

        // Act & Assert
        XCTAssertTrue(OpenAIUsage.isJSONRefusal(expired))
        XCTAssertTrue(OpenAIUsage.namesEndedSession(expired))
        XCTAssertTrue(OpenAIUsage.namesEndedSession(invalidKey))
        XCTAssertTrue(OpenAIUsage.isJSONRefusal(denied))
        XCTAssertFalse(OpenAIUsage.namesEndedSession(denied))
        XCTAssertFalse(OpenAIUsage.isJSONRefusal(htmlBlock))
        XCTAssertFalse(OpenAIUsage.namesEndedSession(htmlBlock))
    }
}
