import XCTest
@testable import MyUsage

/// Verifies Vercel FOCUS v1.3 JSONL decoding, bucket classification, Pacific day aggregation, AI Gateway credits,
/// card building, auto-scaled SpendChart math, request builders, and Vercel-specific error captions.
final class VercelUsageTests: XCTestCase {
    private let periodStart = Date(timeIntervalSince1970: 1_796_025_600) // 2026-11-30T08:00:00Z (2026-11-30 00:00 PST)
    private let periodEnd = Date(timeIntervalSince1970: 1_798_617_600)   // 2026-12-30T08:00:00Z (2026-12-30 00:00 PST)
    private let now = Date(timeIntervalSince1970: 1_796_284_800)         // 2026-12-03T08:00:00Z (2026-12-03 00:00 PST)

    // MARK: Token Validation

    func testValidatedTokenAcceptsPrintableASCIIAndRejectsControlCharactersSpacesOrOversize() {
        // Arrange
        let oversized = String(repeating: "a", count: 4097)
        let exactLimit = String(repeating: "b", count: 4096)

        // Act
        let accepted = VercelUsage.validatedToken("  fake_token_123-ABC.xyz  ")
        let atLimit = VercelUsage.validatedToken(exactLimit)
        let rejected = [
            VercelUsage.validatedToken(""),
            VercelUsage.validatedToken("   \n\t  "),
            VercelUsage.validatedToken("fake token with space"),
            VercelUsage.validatedToken("fake\ntoken"),
            VercelUsage.validatedToken("fake\rtoken"),
            VercelUsage.validatedToken("fake_é_token"),
            VercelUsage.validatedToken(oversized)
        ]

        // Assert
        XCTAssertEqual(accepted, "fake_token_123-ABC.xyz")
        XCTAssertEqual(atLimit?.count, 4096)
        XCTAssertEqual(rejected, [nil, nil, nil, nil, nil, nil, nil])
    }

    // MARK: Requests

    func testVercelRequestsUseReadOnlyGetBearerTokenGzipAndTeamIDQuery() {
        // Arrange
        let token = "fake-vercel-token"
        let ua = "MyUsage/1.11.0"

        // Act
        let teamReq = VercelUsage.teamBySlugRequest(token: token, userAgent: ua)
        let chargesReq = VercelUsage.chargesRequest(teamID: "team_fake123", from: periodStart, to: periodEnd,
                                                    token: token, userAgent: ua)
        let creditsReq = VercelUsage.aiGatewayCreditsRequest(teamID: "team_fake123", token: token, userAgent: ua)
        let integrationsReq = VercelUsage.integrationsRequest(teamID: "team_fake123", token: token, userAgent: ua)

        // Assert
        XCTAssertEqual(teamReq.httpMethod, "GET")
        XCTAssertEqual(teamReq.url?.absoluteString, "https://api.vercel.com/v2/teams?slug=laststance")
        XCTAssertEqual(teamReq.value(forHTTPHeaderField: "Authorization"), "Bearer fake-vercel-token")
        XCTAssertEqual(teamReq.value(forHTTPHeaderField: "Accept-Encoding"), "gzip")
        XCTAssertEqual(teamReq.value(forHTTPHeaderField: "User-Agent"), "MyUsage/1.11.0")

        XCTAssertEqual(chargesReq.httpMethod, "GET")
        XCTAssertEqual(chargesReq.url?.host, "api.vercel.com")
        XCTAssertEqual(chargesReq.url?.path, "/v1/billing/charges")
        XCTAssertTrue(chargesReq.url?.query?.contains("teamId=team_fake123") == true)
        XCTAssertEqual(chargesReq.value(forHTTPHeaderField: "Accept"), "application/jsonl, application/json")

        XCTAssertEqual(creditsReq.httpMethod, "GET")
        XCTAssertEqual(creditsReq.url?.absoluteString, "https://ai-gateway.vercel.sh/v1/credits?teamId=team_fake123")
        XCTAssertEqual(creditsReq.value(forHTTPHeaderField: "Authorization"), "Bearer fake-vercel-token")

        XCTAssertEqual(integrationsReq.httpMethod, "GET")
        XCTAssertEqual(integrationsReq.url?.absoluteString,
                       "https://api.vercel.com/v1/integrations/configurations?teamId=team_fake123&view=account")
    }

    // MARK: Team & Credits Decoders

    func testTeamDecoderExtractsBillingPeriodPlanAndIncludedCreditAndRejectsMalformedTeam() throws {
        // Arrange
        let validJSON = Data(#"""
        {
          "id": "team_fake_laststance",
          "slug": "laststance",
          "name": "Laststance",
          "billing": {
            "plan": "pro",
            "period": { "start": 1796025600000, "end": 1798617600000 },
            "invoiceItems": { "includedAllocationUsd": { "quantity": 20 } }
          }
        }
        """#.utf8)
        let badIDJSON = Data(#"{"id": "team/evil/../path", "slug": "laststance"}"#.utf8)

        // Act
        let team = try VercelUsage.team(from: validJSON)
        var thrown: Error?
        do { _ = try VercelUsage.team(from: badIDJSON) }
        catch { thrown = error }

        // Assert
        XCTAssertEqual(team.id, "team_fake_laststance")
        XCTAssertEqual(team.slug, "laststance")
        XCTAssertEqual(team.name, "Laststance")
        XCTAssertEqual(team.plan, "pro")
        XCTAssertEqual(team.periodStart, periodStart)
        XCTAssertEqual(team.periodEnd, periodEnd)
        XCTAssertEqual(team.includedCreditUSD, 20.0)
        XCTAssertEqual(thrown as? VercelUsage.FormatError, VercelUsage.FormatError(rule: .vercelTeam))
    }

    func testTeamFromListMatchesOnlyLaststanceAndRejectsUnrelatedSoleTeam() throws {
        // Arrange
        let twoTeams = Data(#"""
        {
          "teams": [
            { "id": "team_other", "slug": "other", "name": "Other" },
            { "id": "team_last", "slug": "Laststance", "name": "Laststance" }
          ]
        }
        """#.utf8)
        let unrelatedSole = Data(#"{"teams": [{"id": "team_only", "slug": "other", "name": "Other"}]}"#.utf8)
        let ambiguous = Data(#"""
        {"teams": [{"id": "team_a", "slug": "a"}, {"id": "team_b", "slug": "b"}]}
        """#.utf8)

        // Act
        let preferred = try VercelUsage.teamFromList(from: twoTeams)
        let rejectedSole = try VercelUsage.teamFromList(from: unrelatedSole)
        let none = try VercelUsage.teamFromList(from: ambiguous)

        // Assert
        XCTAssertEqual(preferred?.id, "team_last")
        XCTAssertNil(rejectedSole)
        XCTAssertNil(none)
    }

    func testAIGatewayCreditsAcceptsStringAndNumericDecimalsAndRejectsNegativesOrOverflow() throws {
        // Arrange: live AI Gateway returns decimal strings; keep numeric tolerance and cap huge values.
        let stringBody = Data(#"{"balance":"4.93830661","token_pass":null,"total_used":"0.06169339"}"#.utf8)
        let numericBody = Data(#"{"balance":18.5,"total_used":1.5}"#.utf8)
        let negativeBody = Data(#"{"balance":"-1.0","total_used":"2.0"}"#.utf8)
        let overflowBody = Data(#"{"balance":"1e17","total_used":"0"}"#.utf8)
        let missingBody = Data(#"{"balance":"5.0"}"#.utf8)

        // Act
        let fromString = try VercelUsage.aiGatewayCredits(from: stringBody)
        let fromNumber = try VercelUsage.aiGatewayCredits(from: numericBody)
        var negativeError: Error?
        do { _ = try VercelUsage.aiGatewayCredits(from: negativeBody) }
        catch { negativeError = error }
        var overflowError: Error?
        do { _ = try VercelUsage.aiGatewayCredits(from: overflowBody) }
        catch { overflowError = error }
        var missingError: Error?
        do { _ = try VercelUsage.aiGatewayCredits(from: missingBody) }
        catch { missingError = error }

        // Assert
        XCTAssertEqual(fromString.balance, 4.93830661, accuracy: 0.000001)
        XCTAssertEqual(fromString.totalUsed, 0.06169339, accuracy: 0.000001)
        XCTAssertEqual(fromString.totalAllocated, 5.0, accuracy: 0.0001)
        XCTAssertFalse(fromString.isPaid(purchasedInCycle: 0))
        XCTAssertEqual(fromNumber.balance, 18.5)
        XCTAssertEqual(fromNumber.totalUsed, 1.5)
        XCTAssertTrue(fromNumber.isPaid(purchasedInCycle: 0))
        XCTAssertEqual(negativeError as? VercelUsage.FormatError, VercelUsage.FormatError(rule: .vercelCredits))
        XCTAssertEqual(overflowError as? VercelUsage.FormatError, VercelUsage.FormatError(rule: .vercelCredits))
        XCTAssertEqual(missingError as? VercelUsage.FormatError, VercelUsage.FormatError(rule: .vercelCredits))
    }

    func testInstalledMarketplaceVendorsSkipsDeletedAndNormalizesNames() {
        // Arrange
        let body = Data(#"""
        [
          { "slug": "neon", "deletedAt": null },
          { "slug": "upstash-redis" },
          { "slug": "supabase", "deletedAt": 1796000000000 },
          { "slug": "neon-postgres" }
        ]
        """#.utf8)

        // Act
        let vendors = VercelUsage.installedMarketplaceVendors(from: body)

        // Assert
        XCTAssertEqual(vendors, ["Neon", "Upstash"])
    }

    // MARK: FOCUS v1.3 JSONL & Classification

    func testFocusChargesDecodesJSONLWithBlankLinesAndThrowsVercelChargesOnInvalidLine() throws {
        // Arrange
        let validJSONL = Data("""
        {"BilledCost":20.0,"EffectiveCost":20.0,"ChargeCategory":"Purchase","ServiceProviderName":"Vercel","ServiceName":"Pro Plan","ChargePeriodStart":"2026-11-30T08:00:00Z","BillingCurrency":"USD"}

        {"BilledCost":0.0,"EffectiveCost":4.25,"ChargeCategory":"Usage","ServiceProviderName":"Vercel","ServiceName":"Fluid Active CPU","ChargePeriodStart":"2026-12-01T16:00:00Z","BillingCurrency":"USD"}
        """.utf8)
        let brokenJSONL = Data("{\"BilledCost\":1.0,\"ServiceName\":\"Pro\"}\nnot-json\n".utf8)
        let unrelatedJSON = Data("{\"unexpected\":\"schema_change\"}\n".utf8)

        // Act
        let rows = try VercelUsage.focusCharges(from: validJSONL)
        var brokenError: Error?
        do { _ = try VercelUsage.focusCharges(from: brokenJSONL) }
        catch { brokenError = error }
        var unrelatedError: Error?
        do { _ = try VercelUsage.focusCharges(from: unrelatedJSON) }
        catch { unrelatedError = error }

        // Assert
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].chargeCategory, "Purchase")
        XCTAssertEqual(rows[0].billedCost, 20.0)
        XCTAssertEqual(rows[1].serviceName, "Fluid Active CPU")
        XCTAssertEqual(rows[1].effectiveCost, 4.25)
        XCTAssertEqual(brokenError as? VercelUsage.FormatError, VercelUsage.FormatError(rule: .vercelCharges))
        XCTAssertEqual(unrelatedError as? VercelUsage.FormatError, VercelUsage.FormatError(rule: .vercelCharges))
    }

    func testClassifyRoutesAIGatewayMarketplaceAndProPlanDeterministically() {
        // Arrange
        let aiRow = VercelUsage.FocusCharge(
            billedCost: 0.4, effectiveCost: 0.4, chargeCategory: "Usage",
            serviceProviderName: "OpenAI", publisherName: "Vercel",
            serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
            serviceName: "AI Gateway Tokens", skuID: "ai_gateway_gpt5", chargeDescription: nil,
            chargePeriodStart: now, billingCurrency: "USD"
        )
        let neonRow = VercelUsage.FocusCharge(
            billedCost: 3.5, effectiveCost: 3.5, chargeCategory: "Usage",
            serviceProviderName: "Neon", publisherName: "Neon",
            serviceCategory: "Databases", xServiceCategory: "Storage",
            serviceName: "Neon Compute", skuID: "neon_cu", chargeDescription: nil,
            chargePeriodStart: now, billingCurrency: "USD"
        )
        let upstashRow = VercelUsage.FocusCharge(
            billedCost: 1.2, effectiveCost: 1.2, chargeCategory: "Usage",
            serviceProviderName: "Vercel", publisherName: "Upstash",
            serviceCategory: "Databases", xServiceCategory: "Marketplace",
            serviceName: "Upstash Redis", skuID: "upstash_req", chargeDescription: nil,
            chargePeriodStart: now, billingCurrency: "USD"
        )
        let proUsageRow = VercelUsage.FocusCharge(
            billedCost: 0, effectiveCost: 2.1, chargeCategory: "Usage",
            serviceProviderName: "Vercel", publisherName: "Vercel",
            serviceCategory: "Compute", xServiceCategory: "Compute",
            serviceName: "Fluid Active CPU", skuID: "fluid_cpu", chargeDescription: nil,
            chargePeriodStart: now, billingCurrency: "USD"
        )
        let proPurchaseRow = VercelUsage.FocusCharge(
            billedCost: 20, effectiveCost: 20, chargeCategory: "Purchase",
            serviceProviderName: "Vercel", publisherName: "Vercel",
            serviceCategory: "Compute", xServiceCategory: "Subscription",
            serviceName: "Pro Plan", skuID: "pro_seat", chargeDescription: nil,
            chargePeriodStart: periodStart, billingCurrency: "USD"
        )

        // Act
        let buckets = [aiRow, neonRow, upstashRow, proUsageRow, proPurchaseRow].map(VercelUsage.classify)

        // Assert
        XCTAssertEqual(buckets, [
            .aiGateway(service: "OpenAI", isPurchase: false),
            .marketplace(vendor: "Neon"),
            .marketplace(vendor: "Upstash"),
            .proPlan(service: "Fluid Active CPU", isSubscription: false),
            .proPlan(service: "Pro Plan", isSubscription: true)
        ])
    }

    func testPacificDayKeyConvertsUTCTimestampsToAmericaLosAngelesCalendarDay() throws {
        // Arrange: 2026-12-02T07:59:59Z is 2026-12-01 23:59:59 PST; 08:00:00Z is 2026-12-02 00:00:00 PST.
        let beforeMidnightPST = try XCTUnwrap(Quota.timestamp("2026-12-02T07:59:59Z"))
        let atMidnightPST = try XCTUnwrap(Quota.timestamp("2026-12-02T08:00:00Z"))

        // Act
        let keys = [VercelUsage.pacificDayKey(beforeMidnightPST), VercelUsage.pacificDayKey(atMidnightPST)]

        // Assert
        XCTAssertEqual(keys, ["2026-12-01", "2026-12-02"])
    }

    // MARK: Card Building (Pro + Marketplace Bar-Line Only + AI Gateway Free & Paid)

    func testCardsRenderProCreditGaugeMarketplaceChartWithoutGaugeAndAIGatewayFreeTier() throws {
        // Arrange
        let team = VercelUsage.TeamInfo(
            id: "team_laststance", slug: "laststance", name: "Laststance", plan: "pro",
            periodStart: periodStart, periodEnd: periodEnd, includedCreditUSD: 20.0
        )
        let day1 = try XCTUnwrap(Quota.timestamp("2026-12-01T16:00:00Z"))
        let day2 = try XCTUnwrap(Quota.timestamp("2026-12-02T16:00:00Z"))
        let charges: [VercelUsage.FocusCharge] = [
            .init(billedCost: 20.0, effectiveCost: 20.0, chargeCategory: "Purchase",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Pro Plan", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: periodStart, billingCurrency: "USD"),
            .init(billedCost: 0.0, effectiveCost: 7.30, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Fluid Active CPU", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0.0, effectiveCost: 5.00, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Fast Data Transfer", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day2, billingCurrency: "USD"),
            .init(billedCost: 4.10, effectiveCost: 4.10, chargeCategory: "Usage",
                  serviceProviderName: "Neon", publisherName: "Neon", serviceCategory: "Databases",
                  xServiceCategory: nil, serviceName: "Neon Compute", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 1.40, effectiveCost: 1.40, chargeCategory: "Usage",
                  serviceProviderName: "Upstash", publisherName: "Upstash", serviceCategory: "Databases",
                  xServiceCategory: nil, serviceName: "Upstash Redis", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day2, billingCurrency: "USD")
        ]
        let summary = VercelUsage.summarize(charges, periodStart: periodStart, periodEnd: periodEnd, now: now)
        let aiCredits = VercelUsage.AIGatewayCredits(balance: 4.94, totalUsed: 0.06)

        // Act
        let cards = VercelUsage.cards(team: team, summary: summary, aiCredits: aiCredits,
                                      installedIntegrations: ["Neon", "Upstash"], now: now)

        // Assert: 3 cards in canonical order.
        XCTAssertEqual(cards.map(\.id), ["vercel:pro", "vercel:marketplace", "vercel:ai-gateway"])

        // Pro card: included credit meter ($7.70 left, 61.5% used), $20.00/mo subscription, spend chart ($12.30).
        XCTAssertEqual(cards[0].title, "Laststance")
        XCTAssertEqual(cards[0].badge, "Pro")
        guard case .meter(let proLabel, let proUsed, let proValue, let proEnds, let proKind, _, _) = cards[0].lines[0] else {
            return XCTFail("Expected included credit meter on Pro card")
        }
        XCTAssertEqual(proLabel, "Included credit")
        XCTAssertEqual(proUsed, 61.5, accuracy: 0.01)
        XCTAssertEqual(proValue, "$7.70 left")
        XCTAssertEqual(proEnds, periodEnd)
        XCTAssertEqual(proKind, .allowance)
        XCTAssertEqual(cards[0].lines[1], .amount(label: "Pro subscription", value: "$20.00/mo"))
        guard case .spendChart(let proChart) = cards[0].lines[2] else {
            return XCTFail("Expected spend chart on Pro card")
        }
        XCTAssertEqual(proChart.totalLabel, "$12.30")
        XCTAssertNil(proChart.emptyMessage)

        // Marketplace card: strictly ZERO meters — only auto-scaled colored spend bar-line chart.
        XCTAssertEqual(cards[1].title, "Marketplace")
        XCTAssertNil(cards[1].badge)
        XCTAssertEqual(cards[1].lines.count, 1)
        guard case .spendChart(let marketChart) = cards[1].lines[0] else {
            return XCTFail("Expected only a spend chart on Marketplace card")
        }
        XCTAssertEqual(marketChart.totalLabel, "$5.50")
        XCTAssertEqual(marketChart.legend.map(\.label), ["Neon", "Upstash"])
        XCTAssertEqual(marketChart.legend.map(\.color), [.green, .teal])

        // AI Gateway card: Free tier gauge ($4.94 left) + honest empty chart when FOCUS has no dated rows.
        XCTAssertEqual(cards[2].title, "AI Gateway")
        XCTAssertEqual(cards[2].badge, "Free")
        guard case .meter(let aiLabel, let aiUsed, let aiValue, let aiEnds, let aiKind, _, _) = cards[2].lines[0] else {
            return XCTFail("Expected Free tier meter on AI Gateway card")
        }
        XCTAssertEqual(aiLabel, "Free tier")
        XCTAssertEqual(aiUsed, 1.2, accuracy: 0.05)
        XCTAssertEqual(aiValue, "$4.94 left")
        XCTAssertEqual(aiEnds, periodEnd)
        XCTAssertEqual(aiKind, .allowance)
        guard case .spendChart(let aiChart) = cards[2].lines[1] else {
            return XCTFail("Expected spend chart on AI Gateway card")
        }
        XCTAssertEqual(aiChart.totalLabel, "$0.00")
        XCTAssertEqual(aiChart.emptyMessage, "No dated AI Gateway charges this cycle · $0.06 used total")
        XCTAssertTrue(aiChart.days.allSatisfy { $0.segments.isEmpty })
    }

    func testSignedRefundsNetOutInMarketplaceAndUnavailableCreditsAreShownExplicitly() throws {
        // Arrange: $10 Neon charge + -$4 Neon refund; plus 4 distinct services including one literally named "Other".
        let team = VercelUsage.TeamInfo(
            id: "team_laststance", slug: "laststance", name: "Laststance", plan: "pro",
            periodStart: periodStart, periodEnd: periodEnd, includedCreditUSD: 20.0
        )
        let day1 = try XCTUnwrap(Quota.timestamp("2026-12-01T16:00:00Z"))
        let charges: [VercelUsage.FocusCharge] = [
            .init(billedCost: 10.0, effectiveCost: 10.0, chargeCategory: "Usage",
                  serviceProviderName: "Neon", publisherName: "Neon", serviceCategory: "Databases",
                  xServiceCategory: nil, serviceName: "Neon Compute", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: -4.0, effectiveCost: -4.0, chargeCategory: "Usage",
                  serviceProviderName: "Neon", publisherName: "Neon", serviceCategory: "Databases",
                  xServiceCategory: nil, serviceName: "Neon Refund", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 5.0, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Other", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 4.0, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Functions", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 3.0, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Edge", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 1.0, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Analytics", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD")
        ]
        let summary = VercelUsage.summarize(charges, periodStart: periodStart, periodEnd: periodEnd, now: now)

        // Act: aiCredits is nil (e.g. 401/403 from credits endpoint).
        let cards = VercelUsage.cards(team: team, summary: summary, aiCredits: nil, installedIntegrations: [], now: now)

        // Assert: Marketplace total nets to $6.00 with refund day visible; Pro legend uses unique seriesIDs; AI Gateway surfaces Credits Unavailable.
        guard case .spendChart(let proChart) = cards[0].lines.last else {
            return XCTFail("Expected Pro spendChart")
        }
        XCTAssertEqual(proChart.legend.map(\.label), ["Other", "Functions", "Edge", "Other services"])
        XCTAssertEqual(Set(proChart.legend.map(\.id)).count, 4)
        guard case .spendChart(let marketChart) = cards[1].lines[0] else {
            return XCTFail("Expected Marketplace spendChart")
        }
        XCTAssertEqual(marketChart.totalLabel, "$6.00")
        XCTAssertEqual(cards[2].lines[0], .amount(label: "Credits", value: "Unavailable"))
    }

    func testUndatedChargeRowDoesNotAppearOnLastChartDayAndPurchaseShowsWhenCreditsUnavailable() throws {
        // Arrange: one undated AI Gateway usage row ($3.00) and one confirmed $25 purchase, with aiCredits == nil.
        let team = VercelUsage.TeamInfo(
            id: "team_laststance", slug: "laststance", name: "Laststance", plan: "pro",
            periodStart: periodStart, periodEnd: periodEnd, includedCreditUSD: 20.0
        )
        let day1 = try XCTUnwrap(Quota.timestamp("2026-12-01T16:00:00Z"))
        let charges: [VercelUsage.FocusCharge] = [
            .init(billedCost: 25.0, effectiveCost: 25.0, chargeCategory: "Purchase",
                  serviceProviderName: "Vercel", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway Credits", skuID: "ai_gateway_credits", chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 3.0, effectiveCost: 3.0, chargeCategory: "Usage",
                  serviceProviderName: "OpenAI", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway", skuID: "ai_gateway_openai", chargeDescription: nil,
                  chargePeriodStart: nil, billingCurrency: "USD")
        ]
        let summary = VercelUsage.summarize(charges, periodStart: periodStart, periodEnd: periodEnd, now: now)

        // Act
        let cards = VercelUsage.cards(team: team, summary: summary, aiCredits: nil, installedIntegrations: [], now: now)

        // Assert: purchase row is preserved, badge is Paid, and undated $3 stays in total without fabricating a chart day.
        XCTAssertEqual(cards[2].badge, "Paid")
        XCTAssertEqual(cards[2].lines[0], .amount(label: "Credits", value: "Unavailable"))
        XCTAssertEqual(cards[2].lines[1], .amount(label: "Purchased this cycle", value: "$25.00"))
        guard case .spendChart(let aiChart) = cards[2].lines[2] else {
            return XCTFail("Expected AI Gateway spendChart")
        }
        XCTAssertEqual(aiChart.totalLabel, "$3.00")
        XCTAssertTrue(aiChart.days.allSatisfy { $0.segments.isEmpty })
    }

    func testMarketplaceZeroSpendListsInstalledIntegrationsAndAIGatewaySwitchesToPaidCredits() throws {
        // Arrange
        let team = VercelUsage.TeamInfo(
            id: "team_laststance", slug: "laststance", name: "Laststance", plan: "pro",
            periodStart: periodStart, periodEnd: periodEnd, includedCreditUSD: 20.0
        )
        let day1 = try XCTUnwrap(Quota.timestamp("2026-12-01T16:00:00Z"))
        let charges: [VercelUsage.FocusCharge] = [
            .init(billedCost: 25.0, effectiveCost: 25.0, chargeCategory: "Purchase",
                  serviceProviderName: "Vercel", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway Credits", skuID: "ai_gateway_credits", chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 3.50, effectiveCost: 3.50, chargeCategory: "Usage",
                  serviceProviderName: "Anthropic", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway", skuID: "ai_gateway_claude", chargeDescription: nil,
                  chargePeriodStart: day1, billingCurrency: "USD")
        ]
        let summary = VercelUsage.summarize(charges, periodStart: periodStart, periodEnd: periodEnd, now: now)
        let paidCredits = VercelUsage.AIGatewayCredits(balance: 21.50, totalUsed: 3.50)

        // Act
        let cards = VercelUsage.cards(team: team, summary: summary, aiCredits: paidCredits,
                                      installedIntegrations: ["Neon", "Upstash"], now: now)

        // Assert: Marketplace zero spend names installed integrations cleanly with no gauge.
        guard case .spendChart(let marketChart) = cards[1].lines[0] else {
            return XCTFail("Expected spendChart on Marketplace card")
        }
        XCTAssertEqual(marketChart.emptyMessage, "No charges this cycle · Neon, Upstash ($0.00)")

        // Assert: AI Gateway switches to Paid badge, Paid credits meter (no cycle expiry), purchased amount, & chart.
        XCTAssertEqual(cards[2].badge, "Paid")
        guard case .meter(let label, let used, let value, let ends, let kind, _, _) = cards[2].lines[0] else {
            return XCTFail("Expected Paid credits meter")
        }
        XCTAssertEqual(label, "Paid credits")
        XCTAssertEqual(used, 14.0, accuracy: 0.01)
        XCTAssertEqual(value, "$21.50 left")
        XCTAssertNil(ends)
        XCTAssertEqual(kind, .credit)
        XCTAssertEqual(cards[2].lines[1], .amount(label: "Purchased this cycle", value: "$25.00"))
        guard case .spendChart(let aiChart) = cards[2].lines[2] else {
            return XCTFail("Expected spendChart on Paid AI Gateway card")
        }
        XCTAssertEqual(aiChart.totalLabel, "$3.50")
        XCTAssertEqual(aiChart.legend.map(\.label), ["Anthropic"])
    }

    // MARK: SpendChart Math & Captions

    func testSpendChartAutoScalesNicelyFromSmallCentsToThousandsAndHonorsCurrency() {
        // Arrange & Act
        let ceilings = [0.0, 0.06, 0.14, 0.42, 1.80, 4.10, 12.30, 84.0, 1_150.0].map(SpendChart.niceCeiling)
        let labels = [0.0, 0.10, 0.50, 1.50, 5.0, 12.5, 15.0, 1_000.0, 1_500.0].map { SpendChart.axisLabel($0) }
        let eurLabels = [0.0, 5.0, 10.0].map { SpendChart.axisLabel($0, currency: "EUR") }
        let hugeFormatted = SpendChart.formatMoney(1e20, currency: "USD")

        // Assert
        XCTAssertEqual(ceilings, [1.0, 0.10, 0.15, 0.50, 2.0, 5.0, 15.0, 100.0, 1_500.0])
        XCTAssertEqual(labels, ["$0", "$0.1", "$0.5", "$1.5", "$5", "$12.5", "$15", "$1k", "$1.5k"])
        XCTAssertEqual(eurLabels, ["€0", "€5", "€10"])
        XCTAssertTrue(hugeFormatted.hasPrefix("$"))
    }

    func testSpendChartSelectedDayDefaultsToPeakAndBreaksTiesByLatestDate() {
        // Arrange
        let chart = SpendChart(
            periodLabel: "Dec 1 – Dec 3",
            totalLabel: "$4.00",
            currency: "USD",
            days: [
                SpendDay(date: "2026-12-01", segments: [SpendSegment(label: "Neon", amount: 2.0, color: .green)]),
                SpendDay(date: "2026-12-02", segments: []),
                SpendDay(date: "2026-12-03", segments: [SpendSegment(label: "Neon", amount: 2.0, color: .green)])
            ],
            legend: [SpendLegendItem(label: "Neon", total: 4.0, color: .green)],
            lineColor: .teal,
            emptyMessage: nil
        )

        // Act
        let defaultDay = chart.selectedDay(for: nil)
        let pinnedDay = chart.selectedDay(for: "2026-12-02")

        // Assert
        XCTAssertEqual(defaultDay?.date, "2026-12-03")
        XCTAssertEqual(pinnedDay?.date, "2026-12-02")
    }

    @MainActor func testVercelCaptionsNeverMentionChromeForTokenOrKeychainErrors() {
        // Arrange
        let problems: [QuotaProblem] = [
            .signInEnded,
            .accessDenied,
            .keychainLocked,
            .unavailable(status: VercelUsage.tooLargeStatus)
        ]

        // Act
        let captions = problems.map {
            ProviderModel.caption(for: $0, provider: VercelUsage.text.name, button: VercelUsage.text.button)
        }

        // Assert
        for caption in captions {
            XCTAssertFalse(caption.localizedCaseInsensitiveContains("Chrome"), "Unexpected Chrome mention in: \(caption)")
        }
        XCTAssertTrue(captions[0].contains("Vercel API token"))
        XCTAssertTrue(captions[1].contains("Laststance"))
        XCTAssertTrue(captions[2].contains("Vercel token"))
        XCTAssertTrue(captions[3].contains("more billing rows"))
    }

    // Value: protects=20,000-row FOCUS summarization with memoized LA hour buckets finishes quickly and preserves
    //   exact America/Los_Angeles calendar day boundaries including DST shifts; fails_when=O(N) calendar churn returns
    //   or hour-bucket caching drifts across DST; why_new=Vercel refresh CPU optimization; seam=none; no_claim=network
    func testSummarize20000RowsRunsFastAndMatchesPacificCalendarDayBoundaries() throws {
        // Arrange: 20,000 rows spanning November 2026 DST fall-back (Nov 1 02:00 PDT -> 01:00 PST).
        let dstStart = try XCTUnwrap(Quota.timestamp("2026-10-31T07:00:00Z")) // Oct 31 00:00 PDT
        let dstEnd = try XCTUnwrap(Quota.timestamp("2026-11-30T08:00:00Z"))   // Nov 30 00:00 PST
        let preFallBack = try XCTUnwrap(Quota.timestamp("2026-11-01T07:30:00Z")) // Nov 1 00:30 PDT -> 2026-11-01
        let postFallBack = try XCTUnwrap(Quota.timestamp("2026-11-02T07:30:00Z")) // Nov 1 23:30 PST -> 2026-11-01
        let nextDay = try XCTUnwrap(Quota.timestamp("2026-11-02T08:30:00Z"))     // Nov 2 00:30 PST -> 2026-11-02
        var charges: [VercelUsage.FocusCharge] = []
        charges.reserveCapacity(20_000)
        for index in 0..<20_000 {
            let timestamp: Date
            switch index % 3 {
            case 0: timestamp = preFallBack
            case 1: timestamp = postFallBack
            default: timestamp = nextDay
            }
            charges.append(.init(
                billedCost: 0, effectiveCost: 0.001, chargeCategory: "Usage",
                serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                xServiceCategory: nil, serviceName: "Fluid Active CPU", skuID: nil, chargeDescription: nil,
                chargePeriodStart: timestamp, billingCurrency: "USD"
            ))
        }

        // Act
        let began = ContinuousClock.now
        let summary = VercelUsage.summarize(charges, periodStart: dstStart, periodEnd: dstEnd, now: dstEnd)
        let elapsed = began.duration(to: .now)

        // Assert: both pre- and post-DST timestamps land on 2026-11-01, nextDay on 2026-11-02, in well under 1s.
        XCTAssertLessThan(elapsed, .seconds(1))
        XCTAssertEqual(summary.proDailyByService["2026-11-01"]?["Fluid Active CPU"] ?? 0, 13.334, accuracy: 0.002)
        XCTAssertEqual(summary.proDailyByService["2026-11-02"]?["Fluid Active CPU"] ?? 0, 6.666, accuracy: 0.002)
    }

    // Value: protects=every plotted bar color has a unique non-colliding palette assignment, a zero-net tail stays
    //   in the legend when plotted on any day, and readout shows all 4 segments with real "Other" sorted by spend and
    //   the tail bucket last; fails_when=palette collides, zero-net tail drops, or 4th readout row is truncated;
    //   why_new=SpendChart palette, isTail metadata, and readout ordering; seam=none; no_claim=SwiftUI drawing
    @MainActor func testSpendChartAssignsUniqueColorsKeepsZeroNetTailInLegendAndOrdersAllFourReadoutSegments() throws {
        // Arrange: 5 services where top 3 include a real service named "Other" plus two tail services whose charges
        // on day1 (+$2.00) and refund on day2 (-$2.00) net to $0.00 overall.
        let team = VercelUsage.TeamInfo(
            id: "team_laststance", slug: "laststance", name: "Laststance", plan: "pro",
            periodStart: periodStart, periodEnd: periodEnd, includedCreditUSD: 20.0
        )
        let day1 = try XCTUnwrap(Quota.timestamp("2026-12-01T16:00:00Z"))
        let day2 = try XCTUnwrap(Quota.timestamp("2026-12-02T16:00:00Z"))
        let charges: [VercelUsage.FocusCharge] = [
            .init(billedCost: 0, effectiveCost: 6.0, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Other", skuID: nil, chargeDescription: nil, chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 5.0, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Fluid Active CPU", skuID: nil, chargeDescription: nil, chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 4.0, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Deployment Storage", skuID: nil, chargeDescription: nil, chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 2.0, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Edge Requests", skuID: nil, chargeDescription: nil, chargePeriodStart: day1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: -2.0, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Edge Requests", skuID: nil, chargeDescription: nil, chargePeriodStart: day2, billingCurrency: "USD")
        ]
        let summary = VercelUsage.summarize(charges, periodStart: periodStart, periodEnd: periodEnd, now: now)

        // Act
        let cards = VercelUsage.cards(team: team, summary: summary, aiCredits: nil, installedIntegrations: [], now: now)
        guard case .spendChart(let chart) = cards[0].lines.last else {
            return XCTFail("Expected Pro spend chart")
        }
        let dec1 = try XCTUnwrap(chart.days.first { $0.date == "2026-12-01" })
        let ordered = SpendBarLineChartView.orderedReadoutSegments(for: dec1)

        // Assert: all 4 legend colors are distinct, zero-net tail stays in legend, and readout includes all 4 with tail last.
        XCTAssertEqual(chart.legend.map(\.label), ["Other", "Fluid Active CPU", "Deployment Storage", "Other services"])
        XCTAssertEqual(Set(chart.legend.map(\.color)).count, 4)
        XCTAssertEqual(chart.legend.last?.seriesID, "tail:__other__")
        XCTAssertEqual(ordered.map(\.label), ["Other", "Fluid Active CPU", "Deployment Storage", "Other services"])
        XCTAssertEqual(ordered.last?.isTail, true)
    }
}
