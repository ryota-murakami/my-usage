import XCTest
@testable import MyUsage

/// What MyUsage reads from the Claude Console's responses and how a card is built from them.
///
/// Every body here is synthetic. Green tests show that the parser follows the documented shape; they do not show
/// that the Console still answers in that shape.
final class ClaudeConsoleTests: XCTestCase {
    /// 2026-10-12T00:00:00Z, sixteen days before the fixture's promotional grant ends.
    private let now = Date(timeIntervalSince1970: 1_791_763_200)

    private func credits(_ json: String) throws -> ClaudeConsole.Credits {
        try ClaudeConsole.credits(from: Data(json.utf8), now: now)
    }

    /// The rule a body breaks, or `nil` when it parses.
    private func brokenRule(_ json: String) -> String? {
        do {
            _ = try ClaudeConsole.credits(from: Data(json.utf8), now: now)
            return nil
        } catch let error as ClaudeConsole.FormatError {
            return error.rule.rawValue
        } catch {
            return "other"
        }
    }

    // MARK: Organizations

    // Value: protects=only organizations with the api capability are asked for credits; fails_when=a chat
    //   organization is read as an API organization; why_new=new provider; seam=none; no_claim=the Console's real list (synthetic)
    func testOnlyOrganizationsWithTheApiCapabilityAreCandidates() throws {
        // Arrange
        let body = try fixtureData("console_organizations")

        // Act
        let organizations = try ClaudeConsole.organizations(from: body)

        // Assert
        XCTAssertEqual(organizations, [ClaudeConsole.Organization(id: "22222222-2222-4222-8222-222222222222",
                                                                  name: "Fake API Organization")])
    }

    // Value: protects=a list that is not an array, or an API organization with an odd uuid, names its rule;
    //   fails_when=a changed list is taken for "no organization"; why_new=new provider; seam=none; no_claim=none beyond protects
    func testAChangedOrganizationListNamesTheRuleItBroke() {
        // Arrange
        let bodies = [#"{"organizations": []}"#, #"[{"uuid": "not a uuid!", "capabilities": ["api"]}]"#, #"[17]"#]

        // Act
        let rules = bodies.map { body -> String? in
            do {
                _ = try ClaudeConsole.organizations(from: Data(body.utf8))
                return nil
            } catch let error as ClaudeConsole.FormatError {
                return error.rule.rawValue
            } catch {
                return "other"
            }
        }

        // Assert
        XCTAssertEqual(rules, ["console_organizations", "console_organization_id", "console_organizations"])
    }

    // MARK: Credits

    // Value: protects=the card lists the promotional grant, then the purchased one, then the balance, with
    //   what is left and the countdown; fails_when=an amount, an order or a countdown is wrong; why_new=new
    //   provider; seam=none; no_claim=the Console's real numbers (synthetic fixture)
    func testACardShowsTheGrantsWithWhatIsLeftTheirCountdownsAndTheBalance() throws {
        // Arrange
        let body = try fixtureData("console_credits")

        // Act
        let card = ClaudeConsole.card(id: "22222222-2222-4222-8222-222222222222", title: "fake-owner@example.invalid",
                                      credits: try ClaudeConsole.credits(from: body, now: now), now: now)

        // Assert
        XCTAssertEqual(card.lines, [
            .meter(label: "API credit (Max)", usedPercent: 37.625, value: "$124.75 left",
                   ends: Date(timeIntervalSince1970: 1_793_145_600), kind: .credit),
            .meter(label: "Purchased credit", usedPercent: 37.5, value: "$62.50 left",
                   ends: Date(timeIntervalSince1970: 1_809_129_600), kind: .credit),
            .amount(label: "Balance", value: "$62.50")
        ])
        XCTAssertEqual(card.badge, "Max")
        XCTAssertEqual(Quota.countdown(to: Date(timeIntervalSince1970: 1_793_145_600), now: now), "16d")
        XCTAssertEqual(Quota.countdown(to: Date(timeIntervalSince1970: 1_809_129_600), now: now), "201d")
    }

    // Value: protects=a negative balance reads "Unpaid balance" with the amount owed, beside an untouched
    //   grant; fails_when=the sign is lost or the grant is netted against the debt; why_new=new provider;
    //   seam=none; no_claim=the Console's real numbers (synthetic fixture)
    func testANegativeBalanceReadsUnpaidBalanceBesideAnUntouchedGrant() throws {
        // Arrange
        let body = try fixtureData("console_credits_unpaid")

        // Act
        let card = ClaudeConsole.card(id: "fake", title: "Fake", credits: try ClaudeConsole.credits(from: body, now: now),
                                      now: now)

        // Assert
        XCTAssertEqual(card.lines, [
            .meter(label: "API credit (Ultra)", usedPercent: 0, value: "$200.00 left",
                   ends: Date(timeIntervalSince1970: 1_797_379_200), kind: .credit),
            .amount(label: "Unpaid balance", value: "$0.44")
        ])
        XCTAssertEqual(card.badge, "Ultra")
    }

    // Value: protects=the balance is computed the way the Console's page computes it; fails_when=promotional
    //   credit is counted into the balance or subtracted twice; why_new=new provider; seam=none; no_claim=the page's future arithmetic
    func testTheBalanceFollowsTheConsolePagesArithmetic() throws {
        // Arrange: the amount includes both kinds; it includes only part of the promotion; there is no promotion.
        let includesBoth = #"{"amount": 18725, "tranches": [{"granted_amount_minor_units": 10000, "remaining_amount_minor_units": 6250}], "promo_tranches": [{"granted_amount_minor_units": 20000, "remaining_amount_minor_units": 12475}]}"#
        let largerThanBoth = #"{"amount": 30000, "tranches": [{"granted_amount_minor_units": 10000, "remaining_amount_minor_units": 6250}], "promo_tranches": [{"granted_amount_minor_units": 20000, "remaining_amount_minor_units": 12475}]}"#
        let noPromotion = #"{"amount": 4200, "tranches": [{"granted_amount_minor_units": 5000, "remaining_amount_minor_units": 4200}]}"#

        // Act
        let figures = try [includesBoth, largerThanBoth, noPromotion].map { ClaudeConsole.balanceFigure(try credits($0)) }

        // Assert
        XCTAssertEqual(figures, [6_250, 17_525, 4_200])
    }

    // Value: protects=a grant that has ended is not shown, one in another currency is skipped, and one without
    //   an end shows no countdown; fails_when=dead or foreign credit is counted as spendable; why_new=new
    //   provider; seam=none; no_claim=none beyond protects
    func testAnEndedGrantIsDroppedAForeignOneSkippedAndAnOpenEndedOneKept() throws {
        // Arrange
        let body = #"""
        {"amount": 0, "currency": "usd", "promo_tranches": [
          {"name": "Ended", "granted_amount_minor_units": 500, "remaining_amount_minor_units": 500, "expires_at": "2026-10-11T00:00:00Z"},
          {"name": "Euros", "granted_amount_minor_units": 500, "remaining_amount_minor_units": 500, "currency": "EUR"},
          {"name": "Open", "granted_amount_minor_units": 500, "remaining_amount_minor_units": 125, "expires_at": "soon"}
        ]}
        """#

        // Act
        let parsed = try credits(body)

        // Assert
        XCTAssertEqual(parsed.currency, "USD")
        XCTAssertEqual(parsed.grants, [ClaudeConsole.Grant(name: "Open", granted: 500, remaining: 125, ends: nil,
                                                          promotional: true)])
    }

    // Value: protects=grants with credit left come before used-up ones, and at most six rows are shown;
    //   fails_when=six empty grants hide the one that can be spent; why_new=found by the outside review;
    //   seam=none; no_claim=none beyond protects
    func testGrantsWithCreditLeftComeFirstAndAtMostSixRowsAreShown() throws {
        // Arrange: six used-up promotional grants ending soon, one with credit ending later.
        let empties = (1...6).map { #"{"name": "Empty \#($0)", "granted_amount_minor_units": 100, "remaining_amount_minor_units": 0, "expires_at": "2026-10-2\#($0)T00:00:00Z"}"# }
        let body = #"{"amount": 0, "promo_tranches": [\#(empties.joined(separator: ",")), {"name": "Spendable", "granted_amount_minor_units": 100, "remaining_amount_minor_units": 40, "expires_at": "2026-11-30T00:00:00Z"}]}"#

        // Act
        let card = ClaudeConsole.card(id: "fake", title: "Fake", credits: try credits(body), now: now)
        let labels = card.lines.map { line -> String in
            switch line {
            case .meter(let label, _, _, _, _, _, _): return label
            case .amount(let label, let value, _): return "\(label) \(value)"
            case .spendChart(let chart): return chart.totalLabel
            }
        }

        // Assert
        XCTAssertEqual(labels, ["Spendable", "Empty 1", "Empty 2", "Empty 3", "Empty 4", "Empty 5", "More grants +1",
                                "Balance $0.00"])
    }

    // Value: protects=an exponent of 3 divides by a thousand; fails_when=amounts are always read as cents;
    //   why_new=new provider; seam=none; no_claim=none beyond protects
    func testTheReportedExponentSetsTheScaleOfEveryAmount() throws {
        // Arrange
        let body = #"{"amount": 12500, "balance": {"credits": {"exponent": 3}}}"#

        // Act
        let card = ClaudeConsole.card(id: "fake", title: "Fake", credits: try credits(body), now: now)

        // Assert
        XCTAssertEqual(card.lines, [.amount(label: "Balance", value: "$12.50")])
    }

    // Value: protects=each changed field of the credits response names its own rule; fails_when=a changed
    //   response shows wrong money instead of "changed its data"; why_new=new provider; seam=none; no_claim=none beyond protects
    func testEachChangedFieldOfTheCreditsResponseNamesItsRule() {
        // Arrange
        let bodies = [
            #"[1, 2]"#,
            #"{"currency": "USD"}"#,
            #"{"amount": "18725"}"#,
            #"{"amount": 187.25}"#,
            #"{"amount": 1, "currency": "DOLLARS"}"#,
            #"{"amount": 1, "balance": {"credits": {"exponent": 9}}}"#,
            #"{"amount": 1, "tranches": {}}"#,
            #"{"amount": 1, "promo_tranches": [{"granted_amount_minor_units": "100", "remaining_amount_minor_units": 1}]}"#,
            #"{"amount": 1, "promo_tranches": null, "tranches": null}"#
        ]

        // Act
        let rules = bodies.map(brokenRule)

        // Assert
        XCTAssertEqual(rules, ["console_credits", "console_amount", "console_amount", "console_amount",
                               "console_currency", "console_exponent", "console_tranches", "console_grant_amount", nil])
    }

    // Value: protects=an answer whose grants add up past what one amount may be is a changed answer, and one
    //   just below that still reads; fails_when=1,100 grants of 89 trillion dollars overflow the card's sum
    //   and stop MyUsage at every read; why_new=issue #19, found by the review of #15; seam=none;
    //   no_claim=the Console's real answers (synthetic)
    func testGrantsThatAddUpPastTheLargestAmountAreAChangedAnswer() throws {
        // Arrange
        let huge = #"{"granted_amount_minor_units": 8900000000000000, "remaining_amount_minor_units": 8900000000000000}"#
        let overflowing = #"{"amount": 1, "promo_tranches": ["# + Array(repeating: huge, count: 1_100).joined(separator: ",") + "]}"
        let large = #"{"granted_amount_minor_units": 4000000000000000, "remaining_amount_minor_units": 4000000000000000}"#
        let belowTheBound = #"{"amount": 1, "promo_tranches": [\#(large), \#(large)]}"#

        // Act
        let rule = brokenRule(overflowing)
        let readable = try credits(belowTheBound)

        // Assert
        XCTAssertEqual(rule, "console_grant_amount")
        XCTAssertEqual(readable.grants.map(\.remaining), [4_000_000_000_000_000, 4_000_000_000_000_000])
    }

    // Value: protects=only a missing or null currency is read as US dollars; a number, an object or an empty
    //   text is a changed answer; fails_when=a card shows dollars for an answer MyUsage did not understand;
    //   why_new=issue #20, found by the review of #15; seam=none; no_claim=the Console's real answers (synthetic)
    func testOnlyAMissingCurrencyIsReadAsUSDollars() throws {
        // Arrange
        let unreadable = [#"{"amount": 1, "currency": 840}"#,
                          #"{"amount": 1, "currency": {"code": "USD"}}"#,
                          #"{"amount": 1, "currency": ""}"#]

        // Act
        let rules = unreadable.map(brokenRule)
        let missing = try credits(#"{"amount": 1}"#).currency
        let null = try credits(#"{"amount": 1, "currency": null}"#).currency
        let lowerCase = try credits(#"{"amount": 1, "currency": " eur "}"#).currency

        // Assert
        XCTAssertEqual(rules, ["console_currency", "console_currency", "console_currency"])
        XCTAssertEqual([missing, null, lowerCase], ["USD", "USD", "EUR"])
    }

    // MARK: Label and requests

    // Value: protects=the account label is the e-mail of the signed-in account, and a signed-out answer gives
    //   none; fails_when=two same-named organizations cannot be told apart; why_new=new provider; seam=none;
    //   no_claim=the Console's real bootstrap response (synthetic)
    func testTheAccountLabelComesFromTheSignedInAccountsEmail() throws {
        // Arrange
        let signedIn = try fixtureData("console_bootstrap")
        let signedOut = Data(#"{"account": null, "statsig": {}}"#.utf8)

        // Act
        let labels = [ClaudeConsole.email(fromBootstrap: signedIn), ClaudeConsole.email(fromBootstrap: signedOut),
                      ClaudeConsole.email(fromBootstrap: Data("not json".utf8))]

        // Assert
        XCTAssertEqual(labels, ["fake-owner@example.invalid", nil, nil])
    }

    // Value: protects=a Console request is a GET to its host that carries the sign-in and MyUsage's own name;
    //   fails_when=the request goes elsewhere or loses its header; why_new=new provider; seam=none; no_claim=what the server accepts
    func testAConsoleRequestIsAGetToItsHostWithTheSignInAndMyUsagesName() {
        // Arrange
        let cookie = "sessionKey=fake-session"

        // Act
        let request = ClaudeConsole.creditsRequest(organization: "22222222-2222-4222-8222-222222222222", cookie: cookie,
                                                   userAgent: "MyUsage/9.9.9")

        // Assert
        XCTAssertEqual(request.url?.absoluteString,
                       "https://platform.claude.com/api/organizations/22222222-2222-4222-8222-222222222222/prepaid/credits?include_past_credits=true")
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionKey=fake-session")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MyUsage/9.9.9")
    }

    // MARK: Used-up promotional grants after credit-card top-up (#69)

    // Value: protects=an exhausted monthly promotional grant in past_credits.credits (status: "used_up", purchased: false)
    //   remains visible at $0.00 left (100% used) alongside a credit-card top-up and keeps the Ultra plan badge;
    //   fails_when=topping up moves the exhausted grant out of promo_tranches and causes API credit (Ultra) and its
    //   badge to vanish; why_new=API credit (Ultra) disappears after card top-up (#69); seam=none; no_claim=live Console
    func testUsedUpPromotionalGrantInPastCreditsStaysVisibleBesidePurchasedTopUp() throws {
        // Arrange
        let referenceNow = try XCTUnwrap(Quota.timestamp("2026-12-08T12:00:00Z"))
        let body = Data("""
        {
          "amount": 351,
          "currency": "USD",
          "promo_tranches": [],
          "tranches": [
            {
              "id": "tranche_topup_1",
              "granted_amount_minor_units": 500,
              "remaining_amount_minor_units": 351,
              "expires_at": "2027-12-07T00:00:00Z"
            }
          ],
          "past_credits": {
            "credits": [
              {
                "id": "promo_ultra_dec",
                "name": "API credit (Ultra)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 20000,
                "unused_amount_minor_units": 0,
                "ended_at": null,
                "used_up_month": "2026-12-01"
              }
            ]
          }
        }
        """.utf8)

        // Act
        let decoded = try ClaudeConsole.credits(from: body, now: referenceNow)
        let card = ClaudeConsole.card(id: "fake-org", title: "fake-owner@example.invalid", credits: decoded, now: referenceNow)

        // Assert
        XCTAssertEqual(card.badge, "Ultra")
        XCTAssertEqual(card.lines, [
            .meter(label: "Purchased credit", usedPercent: Double(500 - 351) / Double(500) * 100, value: "$3.51 left",
                   ends: Quota.timestamp("2027-12-07T00:00:00Z"), kind: .credit),
            .meter(label: "API credit (Ultra)", usedPercent: 100, value: "$0.00 left",
                   ends: nil, kind: .credit),
            .amount(label: "Balance", value: "$3.51")
        ])
    }

    // Value: protects=past_credits filtering drops missing ended_at, expired cycle (expires_at <= now), status expired,
    //   purchased, >35-day stale, and older-cycle used_up grants, suppresses past_credits whenever promo_tranches already
    //   holds an active promotional grant, and counts only live grants toward Balance rounding tolerance;
    //   fails_when=old cycles duplicate active grants or missing ended_at fails open; why_new=review findings (#69);
    //   seam=none; no_claim=live Console
    func testPastCreditsFiltersStaleExpiredPurchasedDuplicatesAndPreservesLiveBalanceTolerance() throws {
        // Arrange
        let referenceNow = try XCTUnwrap(Quota.timestamp("2026-12-08T12:00:00Z"))
        let noActivePromoBody = Data("""
        {
          "amount": 100,
          "currency": "USD",
          "promo_tranches": [],
          "tranches": [
            {
              "id": "live_purchased",
              "name": "Purchased credit",
              "granted_amount_minor_units": 100,
              "remaining_amount_minor_units": 100,
              "expires_at": "2027-12-31T00:00:00Z"
            }
          ],
          "past_credits": {
            "credits": [
              {
                "id": "missing_ended_at",
                "name": "API credit (Enterprise)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 50000
              },
              {
                "id": "expired_cycle_window",
                "name": "API credit (Max)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 10000,
                "ended_at": "2026-12-07T00:00:00Z",
                "expires_at": "2026-12-08T00:00:00Z"
              },
              {
                "id": "expired_old",
                "name": "API credit (Team)",
                "status": "expired",
                "purchased": false,
                "granted_amount_minor_units": 5000,
                "ended_at": "2026-12-06T00:00:00Z"
              },
              {
                "id": "purchased_used_up",
                "name": "Purchased credit",
                "status": "used_up",
                "purchased": true,
                "granted_amount_minor_units": 1000,
                "ended_at": "2026-12-06T00:00:00Z"
              },
              {
                "id": "stale_over_35_days",
                "name": "API credit (Max)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 10000,
                "ended_at": "2026-10-15T00:00:00Z"
              },
              {
                "id": "older_pro",
                "name": "API credit (Pro)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 2000,
                "ended_at": "2026-11-10T00:00:00Z"
              },
              {
                "id": "stale_used_up_month",
                "name": "API credit (Max)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 10000,
                "ended_at": null,
                "used_up_month": "2026-10-01"
              },
              {
                "id": "newer_ultra",
                "name": "API credit (Ultra)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 20000,
                "ended_at": null,
                "used_up_month": "2026-12-01"
              }
            ]
          }
        }
        """.utf8)

        let activePromoCycleBody = Data("""
        {
          "amount": 20004,
          "currency": "USD",
          "promo_tranches": [
            {
              "id": "new_cycle_ultra",
              "name": "API credit (Ultra)",
              "granted_amount_minor_units": 20000,
              "remaining_amount_minor_units": 20000,
              "expires_at": "2027-01-08T00:00:00Z"
            }
          ],
          "tranches": [],
          "past_credits": {
            "credits": [
              {
                "id": "last_cycle_ultra",
                "name": "API credit (Ultra)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 20000,
                "ended_at": "2026-12-01T00:00:00Z"
              }
            ]
          }
        }
        """.utf8)

        let churnedUndatedBody = Data("""
        {
          "amount": 0,
          "currency": "USD",
          "promo_tranches": [],
          "tranches": [],
          "past_credits": {
            "credits": [
              {
                "id": "undated_without_topup",
                "name": "API credit (Ultra)",
                "status": "used_up",
                "purchased": false,
                "granted_amount_minor_units": 20000,
                "ended_at": null,
                "used_up_month": null
              }
            ]
          }
        }
        """.utf8)

        // Act
        let noActiveDecoded = try ClaudeConsole.credits(from: noActivePromoBody, now: referenceNow)
        let noActiveCard = ClaudeConsole.card(id: "fake-org", title: "fake-owner@example.invalid",
                                              credits: noActiveDecoded, now: referenceNow)
        let activeCycleDecoded = try ClaudeConsole.credits(from: activePromoCycleBody, now: referenceNow)
        let activeCycleCard = ClaudeConsole.card(id: "fake-org", title: "fake-owner@example.invalid",
                                                 credits: activeCycleDecoded, now: referenceNow)
        let churnedDecoded = try ClaudeConsole.credits(from: churnedUndatedBody, now: referenceNow)

        // Assert
        XCTAssertEqual(noActiveDecoded.grants.map(\.name), ["Purchased credit", "API credit (Ultra)"])
        XCTAssertEqual(noActiveCard.badge, "Ultra")
        XCTAssertEqual(noActiveCard.lines.last, .amount(label: "Balance", value: "$1.00"))
        XCTAssertEqual(activeCycleDecoded.grants.map(\.name), ["API credit (Ultra)"])
        XCTAssertEqual(activeCycleCard.lines.last, .amount(label: "Balance", value: "$0.04"))
        XCTAssertTrue(churnedDecoded.grants.isEmpty)
    }

    func testDepletedPromotionalGrantFromInvoicesRecoversActiveCycleGrantAndSkipsExpiredOrVoidEntries() throws {
        // Arrange
        let referenceNow = Quota.timestamp("2026-12-09T03:00:00Z")!
        let toppedUpCreditsBody = Data("""
        {
          "amount": 351,
          "currency": "USD",
          "promo_tranches": [],
          "tranches": [
            {
              "id": "purchased_topup",
              "name": "Purchased credit",
              "granted_amount_minor_units": 500,
              "remaining_amount_minor_units": 350,
              "expires_at": "2027-12-08T00:00:00Z"
            }
          ]
        }
        """.utf8)
        let activeInvoicesBody = Data("""
        {
          "invoices": [
            {
              "id": "inv_prepaid",
              "type": "prepaid_credits",
              "name": "Credit purchase",
              "amount": 500,
              "currency": "USD",
              "invoice_status": "paid",
              "effective_at": "2026-12-08T00:00:00Z",
              "expires_at": "2027-12-08T00:00:00Z"
            },
            {
              "id": "inv_current_ultra",
              "type": "free_credits",
              "name": "API credit (Ultra)",
              "amount": 20000,
              "currency": "USD",
              "invoice_status": "free",
              "replaced_by_invoice_id": null,
              "effective_at": "2026-11-21T09:00:00Z",
              "expires_at": "2026-12-21T09:00:00Z"
            },
            {
              "id": "inv_last_month_ultra",
              "type": "free_credits",
              "name": "API credit (Ultra)",
              "amount": 20000,
              "currency": "USD",
              "invoice_status": "free",
              "replaced_by_invoice_id": null,
              "effective_at": "2026-10-21T09:00:00Z",
              "expires_at": "2026-11-21T09:00:00Z"
            }
          ]
        }
        """.utf8)
        let ineligibleInvoicesBody = Data("""
        {
          "invoices": [
            {
              "id": "inv_expired",
              "type": "free_credits",
              "name": "API credit (Ultra)",
              "amount": 20000,
              "currency": "USD",
              "invoice_status": "free",
              "effective_at": "2026-10-21T09:00:00Z",
              "expires_at": "2026-11-21T09:00:00Z"
            },
            {
              "id": "inv_void",
              "type": "free_credits",
              "name": "API credit (Ultra)",
              "amount": 20000,
              "currency": "USD",
              "invoice_status": "void",
              "effective_at": "2026-12-01T00:00:00Z",
              "expires_at": "2027-01-01T00:00:00Z"
            },
            {
              "id": "inv_replaced",
              "type": "free_credits",
              "name": "API credit (Ultra)",
              "amount": 20000,
              "currency": "USD",
              "invoice_status": "free",
              "replaced_by_invoice_id": "inv_newer",
              "effective_at": "2026-12-01T00:00:00Z",
              "expires_at": "2027-01-01T00:00:00Z"
            },
            {
              "id": "inv_future",
              "type": "free_credits",
              "name": "API credit (Ultra)",
              "amount": 20000,
              "currency": "USD",
              "invoice_status": "free",
              "effective_at": "2026-12-21T09:00:00Z",
              "expires_at": "2027-01-21T09:00:00Z"
            },
            {
              "id": "inv_eur",
              "type": "free_credits",
              "name": "API credit (Ultra)",
              "amount": 20000,
              "currency": "EUR",
              "invoice_status": "free",
              "effective_at": "2026-12-01T00:00:00Z",
              "expires_at": "2027-01-01T00:00:00Z"
            }
          ]
        }
        """.utf8)

        // Act
        let baseCredits = try ClaudeConsole.credits(from: toppedUpCreditsBody, now: referenceNow)
        let recoveredGrant = ClaudeConsole.depletedPromotionalGrant(fromInvoices: activeInvoicesBody,
                                                                    currency: baseCredits.currency,
                                                                    now: referenceNow)
        let supplemented = recoveredGrant.map { baseCredits.addingPromotionalGrant($0) } ?? baseCredits
        let card = ClaudeConsole.card(id: "fake-org", title: "fake-owner@example.invalid",
                                      credits: supplemented, now: referenceNow)
        let ineligibleGrant = ClaudeConsole.depletedPromotionalGrant(fromInvoices: ineligibleInvoicesBody,
                                                                     currency: "USD",
                                                                     now: referenceNow)

        // Assert
        XCTAssertEqual(recoveredGrant?.name, "API credit (Ultra)")
        XCTAssertEqual(recoveredGrant?.granted, 20000)
        XCTAssertEqual(recoveredGrant?.remaining, 0)
        XCTAssertEqual(recoveredGrant?.ends, Quota.timestamp("2026-12-21T09:00:00Z"))
        XCTAssertEqual(card.badge, "Ultra")
        XCTAssertEqual(card.lines, [
            .meter(label: "Purchased credit", usedPercent: 30, value: "$3.50 left",
                   ends: Quota.timestamp("2027-12-08T00:00:00Z"), kind: .credit),
            .meter(label: "API credit (Ultra)", usedPercent: 100, value: "$0.00 left",
                   ends: Quota.timestamp("2026-12-21T09:00:00Z"), kind: .credit),
            .amount(label: "Balance", value: "$3.51")
        ])
        XCTAssertNil(ineligibleGrant)
    }

    // MARK: The cost of today and yesterday

    /// The gauge segments of a card's credit rows, as `[today, yesterday]` in percent of each grant.
    private func segments(_ card: QuotaCard) -> [[Double]] {
        card.lines.compactMap { line in
            guard case .meter(_, _, _, _, _, _, let recent?) = line else { return nil }
            return recent.days.map(\.percent)
        }
    }

    /// The amounts the first credit row names for today and yesterday.
    private func amounts(_ card: QuotaCard) -> [String] {
        guard case .meter(_, _, _, _, _, _, let recent?) = card.lines.first else { return [] }
        return recent.days.map(\.value)
    }

    private func grant(_ name: String, granted: Int, remaining: Int, promotional: Bool = true, given: Date? = nil,
                       ends: TimeInterval = 86_400) -> ClaudeConsole.Grant {
        ClaudeConsole.Grant(name: name, granted: granted, remaining: remaining, ends: now.addingTimeInterval(ends),
                            promotional: promotional, grantedAt: given)
    }

    private func costs(today: Double, yesterday: Double) -> ClaudeConsole.Costs {
        ClaudeConsole.Costs(hours: [.init(start: now.addingTimeInterval(3_600), cents: today),
                                    .init(start: now.addingTimeInterval(-3_600), cents: yesterday)], through: nil)
    }

    // Value: protects=the cost is asked for the owner's own two days, by the hour, for one organization; fails_when=the
    //   range follows UTC days, or a header the Console needs is missing; why_new=#94; seam=none; no_claim=that the
    //   Console accepts it
    func testTheCostIsAskedForTheOwnersTwoDaysByTheHour() {
        // Arrange: 08:00 on 2026-12-30 in Tokyo.
        let morning = Date(timeIntervalSince1970: 1_798_585_200)
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!

        // Act
        let request = ClaudeConsole.costRequest(organization: "22222222-2222-4222-8222-222222222222", now: morning,
                                                calendar: tokyo, cookie: "sessionKey=fake", userAgent: "MyUsage/9.9.9")

        // Assert
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://platform.claude.com/v1/organizations/analytics/cost?starting_at=2026-12-28T15:00:00Z&ending_at=2026-12-30T15:00:00Z&time_bucket_width=1h&order_by=time&limit=1000")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-organization-uuid"), "22222222-2222-4222-8222-222222222222")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), "2026-10-21")
        XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-beta"), "analytics-usage-cost-2026-08-24")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "sessionKey=fake")
    }

    // Value: protects=an hour belongs to the day it has in Tokyo, not in UTC; fails_when=yesterday evening's spend is
    //   shown as today's; why_new=#94; seam=none; no_claim=none beyond protects
    func testAnHourCountsForTheDayItHasInTheOwnersTimeZone() throws {
        // Arrange: 08:00 on 2026-12-30 in Tokyo. 14:00 UTC is 23:00 of the day before, 15:00 UTC is midnight.
        let morning = Date(timeIntervalSince1970: 1_798_585_200)
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let body = Data("""
        {"data": [
          {"starting_at": "2026-12-29T15:00:00Z", "cost": {"currency": "USD", "amount": "1000.000000"}},
          {"starting_at": "2026-12-29T14:00:00Z", "cost": {"currency": "USD", "amount": "300.000000"}}
        ], "data_refreshed_at": "2026-12-29T22:30:00Z"}
        """.utf8)
        let credits = ClaudeConsole.Credits(amount: 0, currency: "USD", exponent: 2, grants: [
            ClaudeConsole.Grant(name: "API credit (Ultra)", granted: 20_000, remaining: 10_000, ends: nil, promotional: true)])

        // Act
        let card = ClaudeConsole.card(id: "fake", title: "Fake", credits: credits,
                                      costs: try ClaudeConsole.costs(from: body), now: morning, calendar: tokyo)

        // Assert
        XCTAssertEqual(amounts(card), ["$10.00", "$3.00"])
    }

    // Value: protects=a cost answer MyUsage does not understand is refused, and an empty one means nothing was spent
    //   only when the Console had counted; fails_when=a broken row or a day not counted yet reads $0.00; why_new=#94; seam=none;
    //   no_claim=the Console's real answers (synthetic)
    func testAChangedCostAnswerIsRefusedAndOnlyACountedEmptyOneMeansNothingWasSpent() throws {
        // Arrange
        let changed = [#"[]"#, #"{"rows": []}"#, #"{"data": [17]}"#,
                       #"{"data": [{"starting_at": "soon", "cost": {"currency": "USD", "amount": "1.0"}}]}"#,
                       #"{"data": [{"starting_at": "2026-12-29T14:00:00Z", "cost": {"currency": "USD", "amount": "-1.0"}}]}"#,
                       #"{"data": [{"starting_at": "2026-12-29T14:00:00Z", "cost": {"currency": "USD", "amount": "nan"}}]}"#,
                       #"{"data": [{"starting_at": "2026-12-29T14:00:00Z", "cost": {"currency": "EUR", "amount": "1.0"}}]}"#]

        // Act
        let rules = changed.map { body -> String? in
            do {
                _ = try ClaudeConsole.costs(from: Data(body.utf8))
                return nil
            } catch {
                return (error as? ClaudeConsole.FormatError)?.rule.rawValue
            }
        }
        let quiet = try ClaudeConsole.costs(from: Data(#"{"data": [], "data_refreshed_at": "2026-12-29T12:00:00Z"}"#.utf8))
        let notCounted = try ClaudeConsole.costs(from: Data(#"{"data": [], "data_refreshed_at": null}"#.utf8))

        // Assert
        XCTAssertEqual(rules, Array(repeating: "console_cost", count: 7))
        XCTAssertEqual(quiet, ClaudeConsole.Costs(hours: [], through: Date(timeIntervalSince1970: 1_798_545_600)))
        XCTAssertNil(notCounted)
    }

    // Value: protects=on the day a grant runs out, the credit that pays now is coloured first and the used-up grant gets
    //   the rest; fails_when=one gauge shows more than its grant has used, or the used-up one stays plain; why_new=#94;
    //   seam=none; no_claim=which grant really paid, which the Console does not say
    func testTheDayAGrantRunsOutColoursTheCreditThatPaysNowAndThenTheUsedUpOne() {
        // Arrange: $8.00 today, of which the purchased credit can have paid $5.00.
        let credits = ClaudeConsole.Credits(amount: 0, currency: "USD", exponent: 2, grants: [
            grant("API credit (Ultra)", granted: 20_000, remaining: 0),
            grant("Purchased credit", granted: 1_000, remaining: 500, promotional: false)])

        // Act
        let card = ClaudeConsole.card(id: "fake", title: "Fake", credits: credits, costs: costs(today: 800, yesterday: 2_000),
                                      now: now, calendar: utcCalendar)

        // Assert: the rows are the purchased credit and the used-up grant, and both name the account's amounts.
        XCTAssertEqual(segments(card), [[50, 0], [1.5, 10]])
        XCTAssertEqual(amounts(card), ["$8.00", "$20.00"])
    }

    // Value: protects=a fresh monthly grant does not show the old one's spend of yesterday; fails_when=yesterday's
    //   segment stands on a grant given today; why_new=#94; seam=none; no_claim=none beyond protects
    func testAGrantGivenTodayShowsNoSpendOfYesterday() {
        // Arrange
        let credits = ClaudeConsole.Credits(amount: 0, currency: "USD", exponent: 2, grants: [
            grant("API credit (Ultra)", granted: 20_000, remaining: 15_000, given: now.addingTimeInterval(1_800))])

        // Act
        let card = ClaudeConsole.card(id: "fake", title: "Fake", credits: credits, costs: costs(today: 1_000, yesterday: 4_000),
                                      now: now, calendar: utcCalendar)

        // Assert
        XCTAssertEqual(segments(card), [[5, 0]])
        XCTAssertEqual(amounts(card), ["$10.00", "$40.00"])
    }

    // Value: protects=cents are turned into the minor unit the balance is counted in; fails_when=a balance with three
    //   decimal places shows a tenth of the spend; why_new=#94, found by the outside plan review; seam=none;
    //   no_claim=that the Console ever sends such an exponent
    func testCentsAreTurnedIntoTheMinorUnitOfTheBalance() {
        // Arrange: $200.000 granted, $100.000 left, $10.00 spent today.
        let credits = ClaudeConsole.Credits(amount: 0, currency: "USD", exponent: 3, grants: [
            grant("API credit (Ultra)", granted: 200_000, remaining: 100_000)])

        // Act
        let card = ClaudeConsole.card(id: "fake", title: "Fake", credits: credits, costs: costs(today: 1_000, yesterday: 0),
                                      now: now, calendar: utcCalendar)

        // Assert
        XCTAssertEqual(segments(card), [[5, 0]])
        XCTAssertEqual(amounts(card), ["$10.00", "$0.00"])
    }
}
