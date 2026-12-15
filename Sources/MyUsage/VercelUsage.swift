import Foundation

/// Persisted identity of a connected Vercel team (`laststance`), holding no API token.
///
/// Kept in `UserDefaults` under ``VercelSession/profileKey``. The Bearer token itself lives exclusively in
/// ``SecretStore`` (the macOS login Keychain for installed builds).
struct VercelProfile: Codable, Equatable, Sendable {
    let teamID: String
    let teamSlug: String
    let teamName: String
    let plan: String?
}

/// Builds Vercel Billing Charges (FOCUS v1.3 JSONL) and AI Gateway requests, parses responses, and formats cards.
///
/// Uses Vercel's official `GET https://api.vercel.com/v1/billing/charges` endpoint (FOCUS v1.3 JSONL, 1-day
/// granularity, up to 1 year) paired with `GET https://api.vercel.com/v2/teams` for billing period metadata and
/// `GET https://ai-gateway.vercel.sh/v1/credits` for AI Gateway free/paid credit balance.
enum VercelUsage {
    static let apiHost = "api.vercel.com"
    static let aiGatewayHost = "ai-gateway.vercel.sh"
    static let targetTeamSlug = "laststance"
    static let tokenSettingsURL = URL(string: "https://vercel.com/account/settings/tokens")!
    static let dashboardURL = URL(string: "https://vercel.com/laststance/~/usage")!
    /// Maximum FOCUS v1.3 JSONL response size (`64 MiB`): one Pro billing cycle can exceed 12 MiB uncompressed.
    static let chargesMaxBytes = 64 * 1024 * 1024
    /// Status code logged when a FOCUS charges payload exceeds ``chargesMaxBytes``.
    static let tooLargeStatus = "too_large"
    /// Allow-listed HTTPS hosts and read-only methods for Vercel's transport.
    static let rules = [
        URLSessionTransport.Rule(host: apiHost, methods: ["GET"]),
        URLSessionTransport.Rule(host: aiGatewayHost, methods: ["GET"])
    ]
    /// Monthly free credit allocated by Vercel AI Gateway before a team purchases paid credits.
    static let aiGatewayFreeTierUSD = 5.0

    /// The words and behaviour flags of the Vercel section.
    static let text = ProviderText(
        name: "Vercel", logName: "vercel", subtitle: "Laststance", button: "Connect Vercel",
        invitation: "MyUsage reads Laststance Pro usage, Vercel Marketplace spend (Neon, Upstash), and AI Gateway credits with a team-scoped Vercel API token.",
        addHint: nil, signInTitle: "Open Token Settings", signInURL: tokenSettingsURL,
        removeTitle: { _ in "Disconnect Vercel" },
        removalFailed: "MyUsage couldn’t delete the Vercel API token from the Keychain, so the connection stays. Choose Disconnect Vercel again.",
        dashboardTitle: "Open Vercel", dashboardURL: dashboardURL, accent: .teal,
        removesWholeProvider: true, refreshesAutomatically: true,
        pressProgress: "Reading Vercel billing…")

    // MARK: Validation & Models

    /// The single failure Vercel decoders throw when a reply breaks an expected schema rule.
    struct FormatError: Error, Equatable {
        let rule: ProviderRule
    }

    /// Validated team metadata from `GET /v2/teams`.
    struct TeamInfo: Equatable, Sendable {
        let id: String
        let slug: String
        let name: String
        let plan: String?
        let periodStart: Date?
        let periodEnd: Date?
        let includedCreditUSD: Double?
    }

    /// Validated AI Gateway credit balance from `GET https://ai-gateway.vercel.sh/v1/credits`.
    struct AIGatewayCredits: Equatable, Sendable {
        /// Remaining available balance in USD.
        let balance: Double
        /// Lifetime or cycle consumed credits in USD.
        let totalUsed: Double

        var totalAllocated: Double { balance + totalUsed }

        /// Whether the team has moved past the $5/month free tier onto purchased credits.
        func isPaid(purchasedInCycle: Double) -> Bool {
            purchasedInCycle > 0.005 || totalAllocated > VercelUsage.aiGatewayFreeTierUSD + 0.01
        }

        var usedPercent: Double {
            guard totalAllocated > 0 else { return 0 }
            return min(100, max(0, (totalUsed / totalAllocated) * 100))
        }
    }

    /// One decoded FOCUS v1.3 billing charge row from `GET /v1/billing/charges`.
    struct FocusCharge: Equatable, Sendable {
        let billedCost: Double
        let effectiveCost: Double
        let chargeCategory: String
        let serviceProviderName: String?
        let publisherName: String?
        let serviceCategory: String?
        let xServiceCategory: String?
        let serviceName: String
        let skuID: String?
        let chargeDescription: String?
        let chargePeriodStart: Date?
        let billingCurrency: String
    }

    /// Which of the three Vercel cards a FOCUS row belongs to.
    enum ChargeBucket: Equatable, Sendable {
        case proPlan(service: String, isSubscription: Bool)
        case marketplace(vendor: String)
        case aiGateway(service: String, isPurchase: Bool)
    }

    /// Aggregated billing summary across one billing period for Pro, Marketplace, and AI Gateway.
    struct BillingSummary: Equatable, Sendable {
        let currency: String
        let periodLabel: String
        let allDays: [String]

        let proSubscriptionCost: Double
        let proUsageCost: Double
        let proOverageCost: Double
        let proDailyByService: [String: [String: Double]]
        let proServiceTotals: [String: Double]

        let marketplaceTotalCost: Double
        let marketplaceDailyByVendor: [String: [String: Double]]
        let marketplaceVendorTotals: [String: Double]

        let aiGatewayUsageCost: Double
        let aiGatewayPurchasedCost: Double
        let aiGatewayDailyByService: [String: [String: Double]]
        let aiGatewayServiceTotals: [String: Double]
    }

    /// Validates a user-pasted Vercel Bearer token: non-empty, <= 4096 bytes, single-line printable ASCII only.
    static func validatedToken(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 4096,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else {
            return nil
        }
        return trimmed
    }

    // MARK: Requests

    /// Looks up a Vercel team by slug (`laststance`).
    static func teamBySlugRequest(slug: String = targetTeamSlug, token: String, userAgent: String) -> URLRequest {
        var components = URLComponents(string: "https://\(apiHost)/v2/teams")!
        components.queryItems = [URLQueryItem(name: "slug", value: slug)]
        return request(url: components.url!, token: token, userAgent: userAgent)
    }

    /// Lists teams accessible to the token (fallback when slug query fails on single-team tokens), supporting pagination.
    static func teamsListRequest(token: String, userAgent: String, until: Int64? = nil) -> URLRequest {
        var components = URLComponents(string: "https://\(apiHost)/v2/teams")!
        if let until {
            components.queryItems = [URLQueryItem(name: "until", value: "\(until)")]
        }
        return request(url: components.url!, token: token, userAgent: userAgent)
    }

    /// Whether `id` is a safe Vercel team identifier (`[A-Za-z0-9_-]{1,128}`).
    static func isValidTeamID(_ id: String) -> Bool {
        id.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil
    }

    /// Fetches one team's latest billing period and plan metadata by validated team ID.
    static func teamDetailRequest(teamID: String, token: String, userAgent: String) -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = apiHost
        components.path = "/v2/teams/\(teamID)"
        components.queryItems = [URLQueryItem(name: "teamId", value: teamID)]
        let url = components.url ?? URL(string: "https://\(apiHost)/v2/teams")!
        return request(url: url, token: token, userAgent: userAgent)
    }

    /// Fetches FOCUS v1.3 JSONL billing charges for `[from, to)` on `teamID`.
    static func chargesRequest(teamID: String, from: Date, to: Date, token: String, userAgent: String) -> URLRequest {
        var components = URLComponents(string: "https://\(apiHost)/v1/billing/charges")!
        components.queryItems = [
            URLQueryItem(name: "teamId", value: teamID),
            URLQueryItem(name: "from", value: iso8601UTC(from)),
            URLQueryItem(name: "to", value: iso8601UTC(to))
        ]
        var req = request(url: components.url!, token: token, userAgent: userAgent)
        req.setValue("application/jsonl, application/json", forHTTPHeaderField: "Accept")
        return req
    }

    /// Fetches AI Gateway credit balance and total consumed credits using the same Vercel Bearer token.
    static func aiGatewayCreditsRequest(teamID: String, token: String, userAgent: String) -> URLRequest {
        var components = URLComponents(string: "https://\(aiGatewayHost)/v1/credits")!
        components.queryItems = [URLQueryItem(name: "teamId", value: teamID)]
        return request(url: components.url!, token: token, userAgent: userAgent)
    }

    /// Fetches installed Marketplace integration configurations (best-effort; used only to name $0 vendors).
    static func integrationsRequest(teamID: String, token: String, userAgent: String) -> URLRequest {
        var components = URLComponents(string: "https://\(apiHost)/v1/integrations/configurations")!
        components.queryItems = [
            URLQueryItem(name: "teamId", value: teamID),
            URLQueryItem(name: "view", value: "account")
        ]
        return request(url: components.url!, token: token, userAgent: userAgent)
    }

    private static func request(url: URL, token: String, userAgent: String) -> URLRequest {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("gzip", forHTTPHeaderField: "Accept-Encoding")
        req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return req
    }

    // MARK: Decoders

    /// Decodes a single team JSON object (`GET /v2/teams?slug=...` or `GET /v2/teams/<id>`).
    static func team(from body: Data) throws -> TeamInfo {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw FormatError(rule: .vercelTeam)
        }
        return try parseTeamObject(object)
    }

    /// Decodes `GET /v2/teams` (`{"teams": [...], "pagination": {"next": ...}}`), matching only `preferredSlug`.
    static func teamsPage(from body: Data, preferredSlug: String = targetTeamSlug) throws -> (match: TeamInfo?, nextCursor: Int64?) {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let list = object["teams"] as? [[String: Any]] else {
            throw FormatError(rule: .vercelTeam)
        }
        let decoded = try list.map(parseTeamObject)
        let match = decoded.first(where: { $0.slug.caseInsensitiveCompare(preferredSlug) == .orderedSame })
        let pagination = object["pagination"] as? [String: Any]
        let nextCursor = doubleValue(pagination?["next"]).flatMap { Int64(exactly: $0.rounded()) }
        return (match, nextCursor)
    }

    /// Convenience wrapper returning only the matched team from one `/v2/teams` response body.
    static func teamFromList(from body: Data, preferredSlug: String = targetTeamSlug) throws -> TeamInfo? {
        try teamsPage(from: body, preferredSlug: preferredSlug).match
    }

    private static func parseTeamObject(_ object: [String: Any]) throws -> TeamInfo {
        guard let id = ClaudeConsole.text(object["id"]),
              isValidTeamID(id),
              let slug = ClaudeConsole.text(object["slug"]) else {
            throw FormatError(rule: .vercelTeam)
        }
        let name = ClaudeConsole.text(object["name"]) ?? slug
        let billing = object["billing"] as? [String: Any]
        let plan = ClaudeConsole.text(billing?["plan"])
        let period = billing?["period"] as? [String: Any]
        let periodStart = epochMillis(period?["start"])
        let periodEnd = epochMillis(period?["end"])
        let invoiceItems = billing?["invoiceItems"] as? [String: Any]
        let includedItem = invoiceItems?["includedAllocationUsd"] as? [String: Any]
        let includedCreditUSD = doubleValue(includedItem?["quantity"]).flatMap { $0 >= 0 ? $0 : nil }
        return TeamInfo(
            id: id, slug: slug, name: name, plan: plan,
            periodStart: periodStart, periodEnd: periodEnd, includedCreditUSD: includedCreditUSD
        )
    }

    /// Decodes `GET https://ai-gateway.vercel.sh/v1/credits`, accepting string/numeric decimals within safe currency bounds.
    static func aiGatewayCredits(from body: Data) throws -> AIGatewayCredits {
        let maxCredit = 1_000_000_000.0
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let balance = decimalDouble(object["balance"]), balance >= 0, balance <= maxCredit,
              let totalUsed = decimalDouble(object["total_used"]), totalUsed >= 0, totalUsed <= maxCredit else {
            throw FormatError(rule: .vercelCredits)
        }
        return AIGatewayCredits(balance: balance, totalUsed: totalUsed)
    }

    /// Extracts human-readable Marketplace integration vendor names (e.g. `Neon`, `Upstash`) from configurations.
    static func installedMarketplaceVendors(from body: Data) -> [String] {
        guard let list = try? JSONSerialization.jsonObject(with: body) as? [[String: Any]] else { return [] }
        var seen: Set<String> = []
        var names: [String] = []
        for entry in list {
            // Skip deleted/uninstalled configurations when a deletion timestamp is set.
            if entry["deletedAt"] != nil && !(entry["deletedAt"] is NSNull) { continue }
            guard let slug = ClaudeConsole.text(entry["slug"]) else { continue }
            let display = friendlyVendorName(slug)
            if seen.insert(display.lowercased()).inserted { names.append(display) }
        }
        return names.sorted()
    }

    /// Wire shape matching Vercel FOCUS v1.3 JSONL rows.
    private struct RawFocusRow: Decodable {
        let BilledCost: Double?
        let EffectiveCost: Double?
        let ChargeCategory: String?
        let ServiceProviderName: String?
        let PublisherName: String?
        let ServiceCategory: String?
        let x_ServiceCategory: String?
        let ServiceName: String?
        let SkuId: String?
        let ChargeDescription: String?
        let ChargePeriodStart: String?
        let BillingCurrency: String?
    }

    /// Decodes newline-delimited FOCUS v1.3 JSONL bytes into validated ``FocusCharge`` rows.
    static func focusCharges(from body: Data) throws -> [FocusCharge] {
        guard !body.isEmpty else { return [] }
        let decoder = JSONDecoder()
        var charges: [FocusCharge] = []
        var start = body.startIndex
        let newline = UInt8(ascii: "\n")
        while start < body.endIndex {
            let end = body[start...].firstIndex(of: newline) ?? body.endIndex
            let slice = body[start..<end]
            start = end < body.endIndex ? body.index(after: end) : body.endIndex
            guard slice.contains(where: { $0 != 0x20 && $0 != 0x09 && $0 != 0x0D }) else { continue }
            guard let row = try? decoder.decode(RawFocusRow.self, from: Data(slice)) else {
                throw FormatError(rule: .vercelCharges)
            }
            // Require at least one FOCUS cost field and one service/category field so unrelated JSON triggers format_changed.
            guard (row.BilledCost != nil || row.EffectiveCost != nil),
                  (row.ServiceName != nil || row.ChargeCategory != nil) else {
                throw FormatError(rule: .vercelCharges)
            }
            let billed = row.BilledCost ?? 0
            let effective = row.EffectiveCost ?? billed
            guard billed.isFinite, effective.isFinite, billed >= -1_000_000, effective >= -1_000_000,
                  billed <= 1_000_000_000, effective <= 1_000_000_000 else {
                throw FormatError(rule: .vercelCharges)
            }
            let serviceName = row.ServiceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let category = row.ChargeCategory?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Usage"
            let currency = (row.BillingCurrency?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
                .flatMap { $0.count == 3 ? $0 : nil } ?? "USD"
            let periodStart = row.ChargePeriodStart.flatMap { Quota.timestamp($0) }
            charges.append(FocusCharge(
                billedCost: billed,
                effectiveCost: effective,
                chargeCategory: category,
                serviceProviderName: trimmedNonEmpty(row.ServiceProviderName),
                publisherName: trimmedNonEmpty(row.PublisherName),
                serviceCategory: trimmedNonEmpty(row.ServiceCategory),
                xServiceCategory: trimmedNonEmpty(row.x_ServiceCategory),
                serviceName: serviceName.isEmpty ? "Usage" : serviceName,
                skuID: trimmedNonEmpty(row.SkuId),
                chargeDescription: trimmedNonEmpty(row.ChargeDescription),
                chargePeriodStart: periodStart,
                billingCurrency: currency
            ))
        }
        return charges
    }

    // MARK: Classification & Aggregation

    /// Routes one FOCUS v1.3 charge row into AI Gateway, Vercel Marketplace, or Vercel Pro Plan.
    static func classify(_ charge: FocusCharge) -> ChargeBucket {
        let lowerService = charge.serviceName.lowercased()
        let lowerXCat = (charge.xServiceCategory ?? "").lowercased()
        let lowerCat = (charge.serviceCategory ?? "").lowercased()
        let lowerSku = (charge.skuID ?? "").lowercased()
        let lowerDesc = (charge.chargeDescription ?? "").lowercased()
        let isPurchase = charge.chargeCategory.caseInsensitiveCompare("Purchase") == .orderedSame

        // 1. AI Gateway rows (FOCUS category "AI and Machine Learning" or explicit AI Gateway naming).
        if lowerCat == "ai and machine learning"
            || lowerXCat.contains("ai gateway") || lowerXCat.contains("ai-gateway")
            || lowerService.contains("ai gateway") || lowerService.contains("ai-gateway")
            || lowerSku.contains("aigateway") || lowerSku.contains("ai_gateway") || lowerSku.contains("ai-gateway")
            || lowerDesc.contains("ai gateway") {
            let label = aiGatewayLabel(for: charge)
            return .aiGateway(service: label, isPurchase: isPurchase)
        }

        // 2. Vercel Marketplace rows (third-party ServiceProviderName/PublisherName or Marketplace category).
        if let provider = charge.serviceProviderName, provider.caseInsensitiveCompare("Vercel") != .orderedSame {
            return .marketplace(vendor: friendlyVendorName(provider))
        }
        if let publisher = charge.publisherName, publisher.caseInsensitiveCompare("Vercel") != .orderedSame {
            return .marketplace(vendor: friendlyVendorName(publisher))
        }
        if lowerXCat.contains("marketplace") || lowerXCat.contains("integration") {
            return .marketplace(vendor: friendlyVendorName(charge.serviceName))
        }

        // 3. First-party Vercel Pro subscription & usage.
        return .proPlan(service: charge.serviceName, isSubscription: isPurchase)
    }

    /// Aggregates FOCUS v1.3 rows into daily spend series and totals for Pro, Marketplace, and AI Gateway.
    static func summarize(
        _ charges: [FocusCharge], periodStart: Date, periodEnd: Date, now: Date
    ) -> BillingSummary {
        let currency = charges.first?.billingCurrency ?? "USD"
        let chartEnd = min(now, periodEnd)
        let allDays = pacificCalendarDays(from: periodStart, through: max(periodStart, chartEnd))
        let periodLabel = shortDateRange(start: periodStart, end: chartEnd)

        var proSub = 0.0, proUsage = 0.0, proOverage = 0.0
        var proDaily: [String: [String: Double]] = [:]
        var proTotals: [String: Double] = [:]

        var marketTotal = 0.0
        var marketDaily: [String: [String: Double]] = [:]
        var marketTotals: [String: Double] = [:]

        var aiUsage = 0.0, aiPurchased = 0.0
        var aiDaily: [String: [String: Double]] = [:]
        var aiTotals: [String: Double] = [:]

        // Reuse one Pacific calendar and memoize by floored UTC hour bucket (LA DST shifts fall on whole hours)
        // to avoid tens of thousands of Calendar/TimeZone/String(format:) allocations on multi-MiB FOCUS payloads.
        let pacificCalendar = makePacificCalendar()
        var hourDayCache: [Int64: String] = [:]
        func cachedPacificDayKey(_ date: Date) -> String {
            let epoch = date.timeIntervalSince1970
            guard epoch >= 0 else { return formatPacificDayKey(date, calendar: pacificCalendar) }
            let hourBucket = Int64(floor(epoch / 3600.0))
            if let cached = hourDayCache[hourBucket] { return cached }
            let key = formatPacificDayKey(date, calendar: pacificCalendar)
            hourDayCache[hourBucket] = key
            return key
        }

        for row in charges {
            // Preserve signed FOCUS v1.3 costs so negative usage refunds net out accurately in totals.
            // Only rows with a valid ChargePeriodStart are plotted on daily buckets; undated rows stay in totals only.
            let cost = row.effectiveCost
            let billed = row.billedCost
            let day = row.chargePeriodStart.map(cachedPacificDayKey)
            switch classify(row) {
            case .proPlan(let service, let isSubscription):
                if isSubscription {
                    proSub += billed != 0 ? billed : cost
                } else {
                    proUsage += cost
                    proOverage += billed
                    if cost != 0 {
                        proTotals[service, default: 0] += cost
                        if let day { proDaily[day, default: [:]][service, default: 0] += cost }
                    }
                }
            case .marketplace(let vendor):
                let amount = cost != 0 ? cost : billed
                marketTotal += amount
                if amount != 0 {
                    marketTotals[vendor, default: 0] += amount
                    if let day { marketDaily[day, default: [:]][vendor, default: 0] += amount }
                }
            case .aiGateway(let service, let isPurchase):
                if isPurchase {
                    aiPurchased += billed != 0 ? billed : cost
                } else {
                    let amount = cost != 0 ? cost : billed
                    aiUsage += amount
                    if amount != 0 {
                        aiTotals[service, default: 0] += amount
                        if let day { aiDaily[day, default: [:]][service, default: 0] += amount }
                    }
                }
            }
        }

        return BillingSummary(
            currency: currency,
            periodLabel: periodLabel,
            allDays: allDays,
            proSubscriptionCost: proSub,
            proUsageCost: proUsage,
            proOverageCost: proOverage,
            proDailyByService: proDaily,
            proServiceTotals: proTotals,
            marketplaceTotalCost: marketTotal,
            marketplaceDailyByVendor: marketDaily,
            marketplaceVendorTotals: marketTotals,
            aiGatewayUsageCost: aiUsage,
            aiGatewayPurchasedCost: aiPurchased,
            aiGatewayDailyByService: aiDaily,
            aiGatewayServiceTotals: aiTotals
        )
    }

    // MARK: Card Building

    /// Builds the three Vercel cards: Laststance Pro, Marketplace (no quota gauge; bar-line chart), and AI Gateway.
    static func cards(
        team: TeamInfo,
        summary: BillingSummary,
        aiCredits: AIGatewayCredits?,
        installedIntegrations: [String],
        now: Date
    ) -> [QuotaCard] {
        var result: [QuotaCard] = []

        // 1. Laststance Pro Plan card
        var proLines: [QuotaLine] = []
        if let included = team.includedCreditUSD, included > 0 {
            let remaining = max(0, included - summary.proUsageCost)
            let usedPercent = min(100, max(0, (summary.proUsageCost / included) * 100))
            proLines.append(.meter(
                label: "Included credit",
                usedPercent: usedPercent,
                value: "\(SpendChart.formatMoney(remaining, currency: summary.currency)) left",
                ends: team.periodEnd,
                kind: .allowance
            ))
        } else if summary.proUsageCost > 0 {
            proLines.append(.amount(
                label: "Usage this cycle",
                value: SpendChart.formatMoney(summary.proUsageCost, currency: summary.currency)
            ))
        }
        if summary.proOverageCost >= 0.005 {
            proLines.append(.amount(
                label: "Overage billed",
                value: SpendChart.formatMoney(summary.proOverageCost, currency: summary.currency)
            ))
        }
        if summary.proSubscriptionCost >= 0.005 {
            proLines.append(.amount(
                label: "\(planTitle(team.plan) ?? "Plan") subscription",
                value: "\(SpendChart.formatMoney(summary.proSubscriptionCost, currency: summary.currency))/mo"
            ))
        }
        let proChart = buildSpendChart(
            periodLabel: summary.periodLabel,
            total: summary.proUsageCost,
            currency: summary.currency,
            allDays: summary.allDays,
            dailyBySeries: summary.proDailyByService,
            seriesTotals: summary.proServiceTotals,
            palette: [.blue, .teal, .indigo, .orange],
            lineColor: .blue,
            fixedVendorColors: false,
            emptyMessage: "No Pro usage charges this cycle"
        )
        proLines.append(.spendChart(proChart))
        result.append(QuotaCard(
            id: "vercel:pro",
            title: team.name,
            badge: planTitle(team.plan),
            lines: proLines,
            retrieved: now
        ))

        // 2. Vercel Marketplace card (no quota gauge — auto-scaled colored bar-line chart only)
        let marketplaceEmpty: String?
        if summary.marketplaceTotalCost < 0.0001 {
            if !installedIntegrations.isEmpty {
                let names = installedIntegrations.prefix(3).joined(separator: ", ")
                marketplaceEmpty = "No charges this cycle · \(names) ($0.00)"
            } else {
                marketplaceEmpty = "No Marketplace charges this cycle"
            }
        } else {
            marketplaceEmpty = nil
        }
        let marketChart = buildSpendChart(
            periodLabel: summary.periodLabel,
            total: summary.marketplaceTotalCost,
            currency: summary.currency,
            allDays: summary.allDays,
            dailyBySeries: summary.marketplaceDailyByVendor,
            seriesTotals: summary.marketplaceVendorTotals,
            palette: [.green, .teal, .orange, .indigo, .pink, .yellow],
            lineColor: .teal,
            fixedVendorColors: true,
            emptyMessage: marketplaceEmpty
        )
        result.append(QuotaCard(
            id: "vercel:marketplace",
            title: "Marketplace",
            badge: nil,
            lines: [.spendChart(marketChart)],
            retrieved: now
        ))

        // 3. AI Gateway card (Free tier / Paid credits gauge + dated FOCUS spend bar-line chart)
        var aiLines: [QuotaLine] = []
        var aiBadge: String?
        if let credits = aiCredits {
            let paid = credits.isPaid(purchasedInCycle: summary.aiGatewayPurchasedCost)
            aiBadge = paid ? "Paid" : "Free"
            aiLines.append(.meter(
                label: paid ? "Paid credits" : "Free tier",
                usedPercent: credits.usedPercent,
                value: "\(SpendChart.formatMoney(credits.balance, currency: summary.currency)) left",
                ends: paid ? nil : team.periodEnd,
                kind: paid ? .credit : .allowance
            ))
        } else {
            // Surface explicit state instead of silently omitting credit balance when the credits API is unavailable.
            aiLines.append(.amount(label: "Credits", value: "Unavailable"))
        }
        // Always surface confirmed FOCUS credit purchases even if the supplemental credits API timed out.
        if summary.aiGatewayPurchasedCost >= 0.005 {
            if aiBadge == nil { aiBadge = "Paid" }
            aiLines.append(.amount(
                label: "Purchased this cycle",
                value: SpendChart.formatMoney(summary.aiGatewayPurchasedCost, currency: summary.currency)
            ))
        }
        // Chart strictly dated FOCUS v1.3 AI Gateway rows; never fabricate a date for undated lifetime `total_used`.
        let aiEmptyMessage: String
        if let credits = aiCredits, credits.totalUsed >= 0.005 {
            let lifetime = SpendChart.formatMoney(credits.totalUsed, currency: summary.currency)
            aiEmptyMessage = "No dated AI Gateway charges this cycle · \(lifetime) used total"
        } else {
            aiEmptyMessage = "No AI Gateway spend this cycle"
        }
        let aiChart = buildSpendChart(
            periodLabel: summary.periodLabel,
            total: summary.aiGatewayUsageCost,
            currency: summary.currency,
            allDays: summary.allDays,
            dailyBySeries: summary.aiGatewayDailyByService,
            seriesTotals: summary.aiGatewayServiceTotals,
            palette: [.purple, .indigo, .teal, .pink],
            lineColor: .purple,
            fixedVendorColors: false,
            emptyMessage: aiEmptyMessage
        )
        aiLines.append(.spendChart(aiChart))
        result.append(QuotaCard(
            id: "vercel:ai-gateway",
            title: "AI Gateway",
            badge: aiBadge,
            lines: aiLines,
            retrieved: now
        ))

        return result
    }

    /// Vercel-specific error captions so Chrome cookie wording never appears for Bearer token errors.
    static func caption(for problem: QuotaProblem, button: String, pressed: Bool) -> String? {
        switch problem {
        case .signInEnded:
            return "Vercel API token was rejected or expired. Press \(button) to enter a new token."
        case .accessDenied:
            return "This Vercel token cannot read Laststance billing. Create a token scoped to Laststance, then press \(button)."
        case .keychainLocked:
            return "The Keychain didn’t release this Vercel token. Showing the last reading. Unlock the login keychain and press Refresh, or press \(button) to enter the token again."
        case .unavailable(let status) where status == tooLargeStatus:
            return pressed
                ? "Vercel returned more billing rows than MyUsage can buffer."
                : "Vercel returned more billing rows than MyUsage can buffer. Showing the last reading."
        default:
            return nil
        }
    }

    // MARK: Formatting & Chart Helpers

    /// Returns `true` when the Marketplace card will display its empty-state copy and therefore needs installed vendor names.
    static func needsInstalledMarketplaceVendors(for summary: BillingSummary) -> Bool {
        let chart = buildSpendChart(
            periodLabel: summary.periodLabel,
            total: summary.marketplaceTotalCost,
            currency: summary.currency,
            allDays: summary.allDays,
            dailyBySeries: summary.marketplaceDailyByVendor,
            seriesTotals: summary.marketplaceVendorTotals,
            palette: [.green, .teal, .orange, .indigo, .purple, .pink],
            lineColor: .teal,
            fixedVendorColors: true,
            emptyMessage: "empty"
        )
        return chart.emptyMessage != nil
    }

    private static func buildSpendChart(
        periodLabel: String,
        total: Double,
        currency: String,
        allDays: [String],
        dailyBySeries: [String: [String: Double]],
        seriesTotals: [String: Double],
        palette: [SpendSeriesColor],
        lineColor: SpendSeriesColor,
        fixedVendorColors: Bool,
        emptyMessage: String?
    ) -> SpendChart {
        // Keep top 3 series by absolute magnitude (positive net first) and fold any remaining tail cleanly.
        let ranked = seriesTotals.filter { abs($0.value) >= 0.0001 }.sorted { ($0.value, $1.key) > ($1.value, $0.key) }
        let topNames = Array(ranked.prefix(3).map(\.key))
        let topSet = Set(topNames)

        var colorMap: [String: SpendSeriesColor] = [:]
        var usedColors = Set<SpendSeriesColor>()
        var paletteIndex = 0
        func nextUnusedColor() -> SpendSeriesColor {
            while paletteIndex < palette.count {
                let candidate = palette[paletteIndex]
                paletteIndex += 1
                if !usedColors.contains(candidate) { return candidate }
            }
            return SpendSeriesColor.allCases.first { !usedColors.contains($0) } ?? lineColor
        }
        for name in topNames {
            let chosen: SpendSeriesColor
            if fixedVendorColors, let fixed = fixedColor(forVendor: name), !usedColors.contains(fixed) {
                chosen = fixed
            } else {
                chosen = nextUnusedColor()
            }
            colorMap[name] = chosen
            usedColors.insert(chosen)
        }
        // Pick an unused color for v1.12.3 compatibility; SpendBarLineChartView renders `isTail` / `tail:__other__` in neutral gray.
        let otherColor: SpendSeriesColor = nextUnusedColor()
        let tailLabel = topSet.contains("Other") ? "Other services" : "Other"

        // Preserve signed daily amounts in SpendDay segments so refunds stay visible in the daily readout while
        // SpendBarLineChartView renders positive stacked bars without clipping.
        let days: [SpendDay] = allDays.map { date in
            let entries = dailyBySeries[date] ?? [:]
            var segments: [SpendSegment] = []
            for name in topNames {
                if let value = entries[name], abs(value) >= 0.0001 {
                    segments.append(SpendSegment(label: name, amount: value, color: colorMap[name] ?? lineColor))
                }
            }
            let dayOther = entries.filter { !topSet.contains($0.key) }.values.reduce(0.0, +)
            if abs(dayOther) >= 0.0001 {
                segments.append(SpendSegment(label: tailLabel, amount: dayOther, color: otherColor, isTail: true))
            }
            return SpendDay(date: date, segments: segments)
        }

        var legend: [SpendLegendItem] = topNames.map { name in
            SpendLegendItem(
                label: name,
                total: seriesTotals[name] ?? 0,
                color: colorMap[name] ?? lineColor,
                seriesID: "series:\(name)"
            )
        }
        let otherTotal = ranked.dropFirst(3).reduce(0.0) { $0 + $1.value }
        let tailHasPlottedActivity = days.contains { day in day.segments.contains { $0.isTail == true } }
        if abs(otherTotal) >= 0.005 || tailHasPlottedActivity {
            legend.append(SpendLegendItem(label: tailLabel, total: otherTotal, color: otherColor, seriesID: "tail:__other__"))
        }

        let hasDatedActivity = days.contains { !$0.segments.isEmpty }
        return SpendChart(
            periodLabel: periodLabel,
            totalLabel: SpendChart.formatMoney(total, currency: currency),
            currency: currency,
            days: days,
            legend: legend,
            lineColor: lineColor,
            emptyMessage: (abs(total) < 0.0001 && !hasDatedActivity) ? emptyMessage : nil
        )
    }

    private static func fixedColor(forVendor vendor: String) -> SpendSeriesColor? {
        let lower = vendor.lowercased()
        if lower.contains("neon") { return .green }
        if lower.contains("upstash") { return .teal }
        if lower.contains("supabase") { return .green }
        if lower.contains("redis") { return .orange }
        if lower.contains("turso") { return .indigo }
        if lower.contains("sentry") { return .purple }
        return nil
    }

    private static func aiGatewayLabel(for charge: FocusCharge) -> String {
        if let provider = charge.serviceProviderName, provider.caseInsensitiveCompare("Vercel") != .orderedSame {
            return provider
        }
        return charge.serviceName
    }

    private static func friendlyVendorName(_ raw: String) -> String {
        let lower = raw.lowercased()
        if lower.hasPrefix("neon") { return "Neon" }
        if lower.hasPrefix("upstash") { return "Upstash" }
        if lower.hasPrefix("supabase") { return "Supabase" }
        if lower == raw {
            return raw.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
        return raw
    }

    private static func planTitle(_ plan: String?) -> String? {
        guard let plan, !plan.isEmpty else { return nil }
        return plan.prefix(1).uppercased() + plan.dropFirst().lowercased()
    }

    private static func trimmedNonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private static func epochMillis(_ value: Any?) -> Date? {
        guard let ms = doubleValue(value), ms > 0 else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    private static func doubleValue(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }

    private static func decimalDouble(_ value: Any?) -> Double? {
        if let numeric = doubleValue(value) { return numeric }
        if let string = value as? String,
           let parsed = Double(string.trimmingCharacters(in: .whitespacesAndNewlines)),
           parsed.isFinite {
            return parsed
        }
        return nil
    }

    private static func iso8601UTC(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }

    /// Builds a Gregorian calendar pinned to Vercel's billing timezone (`America/Los_Angeles`).
    private static func makePacificCalendar() -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? TimeZone(secondsFromGMT: -8 * 3600)!
        return calendar
    }

    private static func formatPacificDayKey(_ date: Date, calendar: Calendar) -> String {
        let comps = calendar.dateComponents([.year, .month, .day], from: date)
        let year = comps.year ?? 1970
        let month = comps.month ?? 1
        let day = comps.day ?? 1
        let y = year < 1000 ? String(format: "%04d", year) : "\(year)"
        let m = month < 10 ? "0\(month)" : "\(month)"
        let d = day < 10 ? "0\(day)" : "\(day)"
        return "\(y)-\(m)-\(d)"
    }

    /// Formats a UTC instant into Vercel's billing timezone (`America/Los_Angeles`) `YYYY-MM-DD`.
    static func pacificDayKey(_ date: Date) -> String {
        formatPacificDayKey(date, calendar: makePacificCalendar())
    }

    /// Builds a sorted, contiguous list of `America/Los_Angeles` calendar days from `start` through `end` (max 366).
    static func pacificCalendarDays(from start: Date, through end: Date) -> [String] {
        let calendar = makePacificCalendar()
        let startDay = calendar.startOfDay(for: start)
        let endDay = calendar.startOfDay(for: end)
        guard startDay <= endDay else { return [formatPacificDayKey(start, calendar: calendar)] }
        var result: [String] = []
        var cursor = startDay
        while cursor <= endDay, result.count < 366 {
            result.append(formatPacificDayKey(cursor, calendar: calendar))
            guard let next = calendar.date(byAdding: .day, value: 1, to: cursor) else { break }
            cursor = next
        }
        return result
    }

    private static func shortDateRange(start: Date, end: Date) -> String {
        let tz = TimeZone(identifier: "America/Los_Angeles") ?? .gmt
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = tz
        let sameYear = calendar.isDate(start, equalTo: end, toGranularity: .year)
        let style = Date.FormatStyle(locale: Locale(identifier: "en_US"), calendar: calendar, timeZone: tz)
            .month(.abbreviated).day()
        return "\(start.formatted(sameYear ? style : style.year())) – \(end.formatted(style))"
    }
}

// MARK: - Session Actor

/// Owns the Vercel API token (in Keychain), cached billing snapshot, and FOCUS v1.3 + AI Gateway reads.
///
/// The Bearer token is stored only in ``SecretStore`` under ``secretName`` and never enters `UserDefaults`, logs,
/// or error messages. Follows the same generation-token, 429 retry-after, and delete-secret-before-clearing-record
/// safety guarantees as ``ClaudeConsoleAccounts`` and ``MuseSession``.
actor VercelSession: QuotaSource {
    static let secretName = "vercel"
    static let profileKey = "vercel-profile-v1"
    static let readingKey = "vercel-reading-v1"
    static let requestLimit: TimeInterval = 25
    static let chargesRequestLimit: TimeInterval = 40
    static let defaultRetryWait: TimeInterval = 15 * 60
    static let longestRetryWait: TimeInterval = 60 * 60

    private struct StoredReading: Codable, Equatable {
        var cards: [QuotaCard] = []
        var problem: QuotaProblem?
    }

    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let transport: HTTPTransport
    private let userAgent: String
    private let clock: @Sendable () -> Date
    /// Primary billing (teams/charges) 429 backoff deadline.
    private var retryAfter: Date?
    /// Separate per-endpoint 429 backoff deadlines for optional supplemental reads.
    private var aiCreditsRetryAfter: Date?
    private var integrationsRetryAfter: Date?
    /// Incremented on Disconnect so an in-flight connect or refresh drops its result and backoff.
    private var generation = 0

    nonisolated var supportsTokenSignIn: Bool { true }

    init(
        defaults: UserDefaults,
        secrets: SecretStore,
        transport: HTTPTransport,
        userAgent: String = CodeRabbitSession.defaultUserAgent,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.secrets = secrets
        self.transport = transport
        self.userAgent = userAgent
        self.clock = clock
    }

    func snapshot() async -> ProviderSnapshot { current() }

    func connect(now: Date) async -> ProviderOutcome {
        ProviderOutcome(snapshot: current())
    }

    /// Validates a newly pasted Vercel API token against `laststance`, fetches initial FOCUS v1.3 billing + AI
    /// Gateway credits, stores the token in Keychain, and saves the initial snapshot.
    func connect(token rawToken: String, now: Date) async -> ProviderOutcome {
        guard let token = VercelUsage.validatedToken(rawToken) else {
            return ended(.problem(.signInEnded))
        }
        let started = generation
        let team: VercelUsage.TeamInfo
        switch await resolveTeam(token: token, generation: started) {
        case .team(let found): team = found
        case .problem(let problem): return ended(.problem(problem))
        }
        guard !Task.isCancelled, generation == started else { return ProviderOutcome(snapshot: current()) }

        let reading: [QuotaCard]
        switch await fetchCards(team: team, token: token, trigger: .signIn, generation: started, now: max(now, clock())) {
        case .cards(let cards): reading = cards
        case .problem(let problem): return ended(.problem(problem))
        }
        guard !Task.isCancelled, generation == started else { return ProviderOutcome(snapshot: current()) }

        do {
            try secrets.save(Data(token.utf8), account: Self.secretName, label: "MyUsage Vercel API token")
        } catch {
            return ended(.unexpected(code: storeErrorCode(error)))
        }
        let profile = VercelProfile(teamID: team.id, teamSlug: team.slug, teamName: team.name, plan: team.plan)
        save(profile: profile)
        save(reading: StoredReading(cards: reading, problem: nil))
        // Primary connect succeeded; clear primary backoff while preserving any per-endpoint optional backoffs.
        retryAfter = nil
        return ProviderOutcome(
            snapshot: current(),
            events: [ProviderEvent(account: nil, code: .ready, detail: nil)],
            result: .connected
        )
    }

    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        guard let profile = storedProfile() else { return ProviderOutcome(snapshot: current()) }
        if let retryAfter, clock() < retryAfter, trigger != .refresh {
            return finishProblem(.unavailable(status: "429"))
        }
        let tokenData: Data?
        do { tokenData = try secrets.load(Self.secretName) }
        catch VaultError.locked { return finishProblem(.keychainLocked) }
        catch { return finishProblem(.unexpected(code: storeErrorCode(error))) }
        guard let tokenData, let token = VercelUsage.validatedToken(String(decoding: tokenData, as: UTF8.self)) else {
            return finishProblem(.signInEnded)
        }

        let started = generation
        let team: VercelUsage.TeamInfo
        switch await fetchTeamDetail(teamID: profile.teamID, fallback: profile, token: token, generation: started) {
        case .team(let found): team = found
        case .problem(let problem):
            guard !Task.isCancelled, generation == started else { return ProviderOutcome(snapshot: current()) }
            return finishProblem(problem)
        }
        guard !Task.isCancelled, generation == started else { return ProviderOutcome(snapshot: current()) }

        switch await fetchCards(team: team, token: token, trigger: trigger, generation: started, now: max(now, clock())) {
        case .cards(let cards):
            guard !Task.isCancelled, generation == started else { return ProviderOutcome(snapshot: current()) }
            // Clear primary backoff on primary success; optional endpoint backoffs are managed independently.
            retryAfter = nil
            save(profile: VercelProfile(teamID: team.id, teamSlug: team.slug, teamName: team.name, plan: team.plan))
            save(reading: StoredReading(cards: cards, problem: nil))
            return ProviderOutcome(snapshot: current(), events: [ProviderEvent(account: nil, code: .ready, detail: nil)])
        case .problem(let problem):
            guard !Task.isCancelled, generation == started else { return ProviderOutcome(snapshot: current()) }
            return finishProblem(problem)
        }
    }

    /// Deletes the Keychain token first; clears stored preferences only once Keychain removal succeeds.
    func remove(_ id: String) async -> RemovalOutcome {
        do {
            try secrets.delete(Self.secretName)
        } catch {
            return RemovalOutcome(
                snapshot: current(),
                kept: ProviderEvent(account: nil, code: .unexpected, detail: "error=\(storeErrorCode(error))")
            )
        }
        generation += 1
        retryAfter = nil
        aiCreditsRetryAfter = nil
        integrationsRetryAfter = nil
        defaults.removeObject(forKey: Self.profileKey)
        defaults.removeObject(forKey: Self.readingKey)
        return RemovalOutcome(snapshot: current())
    }

    // MARK: Network Fetch Steps

    private enum TeamResult {
        case team(VercelUsage.TeamInfo)
        case problem(QuotaProblem)
    }

    private enum CardsResult {
        case cards([QuotaCard])
        case problem(QuotaProblem)
    }

    private func resolveTeam(token: String, generation started: Int) async -> TeamResult {
        let slugReq = VercelUsage.teamBySlugRequest(token: token, userAgent: userAgent)
        switch await send(slugReq, timeout: Self.requestLimit, maxBytes: nil) {
        case .body(let body):
            do {
                let team = try VercelUsage.team(from: body)
                guard team.slug.caseInsensitiveCompare(VercelUsage.targetTeamSlug) == .orderedSame else {
                    return .problem(.accessDenied)
                }
                return .team(team)
            } catch {
                return .problem(.formatChanged(rule: Self.rule(of: error)))
            }
        case .rateLimited(let wait):
            if generation == started { retryAfter = clock().addingTimeInterval(wait) }
            return .problem(.unavailable(status: "429"))
        case .status(401, _):
            return .problem(.signInEnded)
        case .status(403, _), .status(404, _):
            // Fall back to paginated /v2/teams (bounded at 5 pages) for single-team tokens where slug lookup returns 403/404.
            var cursor: Int64?
            for _ in 0..<5 {
                let listReq = VercelUsage.teamsListRequest(token: token, userAgent: userAgent, until: cursor)
                switch await send(listReq, timeout: Self.requestLimit, maxBytes: nil) {
                case .body(let body):
                    do {
                        let page = try VercelUsage.teamsPage(from: body)
                        if let found = page.match { return .team(found) }
                        guard let next = page.nextCursor, next != cursor else { return .problem(.accessDenied) }
                        cursor = next
                    } catch {
                        return .problem(.formatChanged(rule: Self.rule(of: error)))
                    }
                case .rateLimited(let wait):
                    if generation == started { retryAfter = clock().addingTimeInterval(wait) }
                    return .problem(.unavailable(status: "429"))
                case .status(401, _): return .problem(.signInEnded)
                case .status(403, _): return .problem(.accessDenied)
                case .status(let code, let retryWait):
                    if let retryWait, generation == started { retryAfter = clock().addingTimeInterval(retryWait) }
                    return .problem(.unavailable(status: "\(code)"))
                case .problem(let problem): return .problem(problem)
                }
            }
            return .problem(.accessDenied)
        case .status(let code, let retryWait):
            if let retryWait, generation == started { retryAfter = clock().addingTimeInterval(retryWait) }
            return .problem(.unavailable(status: "\(code)"))
        case .problem(let problem):
            return .problem(problem)
        }
    }

    private func fetchTeamDetail(teamID: String, fallback: VercelProfile, token: String, generation started: Int) async -> TeamResult {
        let req = VercelUsage.teamDetailRequest(teamID: teamID, token: token, userAgent: userAgent)
        switch await send(req, timeout: Self.requestLimit, maxBytes: nil) {
        case .body(let body):
            do {
                let team = try VercelUsage.team(from: body)
                guard team.slug.caseInsensitiveCompare(VercelUsage.targetTeamSlug) == .orderedSame else {
                    return .problem(.accessDenied)
                }
                return .team(team)
            } catch {
                return .problem(.formatChanged(rule: Self.rule(of: error)))
            }
        case .rateLimited(let wait):
            if generation == started { retryAfter = clock().addingTimeInterval(wait) }
            return .problem(.unavailable(status: "429"))
        case .status(401, _):
            return .problem(.signInEnded)
        case .status(403, _):
            return .problem(.accessDenied)
        case .status(404, _):
            // Re-resolve by slug in case the team endpoint path changed.
            return await resolveTeam(token: token, generation: started)
        case .status(let code, let retryWait):
            if let retryWait, generation == started { retryAfter = clock().addingTimeInterval(retryWait) }
            return .problem(.unavailable(status: "\(code)"))
        case .problem(let problem):
            return .problem(problem)
        }
    }

    private struct AIGatewayCreditsResult: Sendable {
        let credits: VercelUsage.AIGatewayCredits?
        let retryHold: Date?
        let clearedHold: Bool
    }

    private func fetchCards(
        team: VercelUsage.TeamInfo,
        token: String,
        trigger: ReadTrigger,
        generation started: Int,
        now: Date
    ) async -> CardsResult {
        let (periodStart, periodEnd) = billingWindow(for: team, now: now)
        let chargesReq = VercelUsage.chargesRequest(
            teamID: team.id, from: periodStart, to: periodEnd, token: token, userAgent: userAgent
        )
        let transport = self.transport
        let clock = self.clock
        let skipCredits = aiCreditsRetryAfter.map { clock() < $0 && trigger != .refresh && trigger != .signIn } ?? false
        let creditsReq = VercelUsage.aiGatewayCreditsRequest(teamID: team.id, token: token, userAgent: userAgent)

        // Run the primary FOCUS stream and optional AI Gateway credits concurrently without mutating actor state
        // from the speculative child; apply supplemental backoff only if primary charges succeeds for this generation.
        async let chargesOutcome = send(chargesReq, timeout: Self.chargesRequestLimit, maxBytes: VercelUsage.chargesMaxBytes)
        async let aiCreditsOutcome: AIGatewayCreditsResult = {
            guard !skipCredits else { return AIGatewayCreditsResult(credits: nil, retryHold: nil, clearedHold: false) }
            return await Self.fetchAIGatewayCreditsIsolated(request: creditsReq, transport: transport, clock: clock)
        }()

        let charges: [VercelUsage.FocusCharge]
        switch await chargesOutcome {
        case .body(let body):
            do { charges = try VercelUsage.focusCharges(from: body) }
            catch { return .problem(.formatChanged(rule: Self.rule(of: error))) }
        case .rateLimited(let wait):
            if !Task.isCancelled, generation == started { retryAfter = clock().addingTimeInterval(wait) }
            return .problem(.unavailable(status: "429"))
        case .status(401, _):
            return .problem(.signInEnded)
        case .status(403, _):
            return .problem(.accessDenied)
        case .status(let code, let retryWait):
            if let retryWait, !Task.isCancelled, generation == started { retryAfter = clock().addingTimeInterval(retryWait) }
            return .problem(.unavailable(status: "\(code)"))
        case .problem(let problem):
            return .problem(problem)
        }

        let aiResult = await aiCreditsOutcome
        if !Task.isCancelled, generation == started {
            if aiResult.clearedHold { aiCreditsRetryAfter = nil }
            else if let hold = aiResult.retryHold { aiCreditsRetryAfter = hold }
        }

        let summary = VercelUsage.summarize(charges, periodStart: periodStart, periodEnd: periodEnd, now: now)
        // Only query installed Marketplace vendors when the Marketplace card will actually render its empty-state copy.
        let installedVendors: [String]
        if VercelUsage.needsInstalledMarketplaceVendors(for: summary) {
            installedVendors = await fetchInstalledVendors(teamID: team.id, token: token, trigger: trigger, generation: started)
        } else {
            installedVendors = []
        }
        return .cards(VercelUsage.cards(
            team: team, summary: summary, aiCredits: aiResult.credits, installedIntegrations: installedVendors, now: now
        ))
    }

    private static func fetchAIGatewayCreditsIsolated(
        request: URLRequest,
        transport: HTTPTransport,
        clock: @Sendable () -> Date
    ) async -> AIGatewayCreditsResult {
        let reply: HTTPReply
        do {
            reply = try await transport.send(request, timeout: Self.requestLimit, maxBytes: nil)
        } catch {
            return AIGatewayCreditsResult(credits: nil, retryHold: nil, clearedHold: false)
        }
        if reply.isBotChallenge { return AIGatewayCreditsResult(credits: nil, retryHold: nil, clearedHold: false) }
        switch reply.status {
        case 200..<300:
            return AIGatewayCreditsResult(
                credits: try? VercelUsage.aiGatewayCredits(from: reply.body),
                retryHold: nil,
                clearedHold: true
            )
        case 429:
            let wait = Self.rateLimitWait(
                retryAfter: reply.header("Retry-After"),
                rateLimitReset: reply.header("X-RateLimit-Reset"),
                now: clock()
            )
            return AIGatewayCreditsResult(credits: nil, retryHold: clock().addingTimeInterval(wait), clearedHold: false)
        default:
            return AIGatewayCreditsResult(credits: nil, retryHold: nil, clearedHold: false)
        }
    }

    private func fetchInstalledVendors(
        teamID: String, token: String, trigger: ReadTrigger, generation started: Int
    ) async -> [String] {
        if let hold = integrationsRetryAfter, clock() < hold, trigger != .refresh { return [] }
        let req = VercelUsage.integrationsRequest(teamID: teamID, token: token, userAgent: userAgent)
        switch await send(req, timeout: Self.requestLimit, maxBytes: nil) {
        case .body(let body):
            if generation == started { integrationsRetryAfter = nil }
            return VercelUsage.installedMarketplaceVendors(from: body)
        case .rateLimited(let wait):
            if generation == started { integrationsRetryAfter = clock().addingTimeInterval(wait) }
            return []
        default:
            return []
        }
    }

    private enum FetchOutcome {
        case body(Data)
        case rateLimited(wait: TimeInterval)
        case status(Int, retryWait: TimeInterval? = nil)
        case problem(QuotaProblem)
    }

    private func send(_ request: URLRequest, timeout: TimeInterval, maxBytes: Int?) async -> FetchOutcome {
        let reply: HTTPReply
        do {
            reply = try await transport.send(request, timeout: timeout, maxBytes: maxBytes)
        } catch TransportError.tooLarge {
            return .problem(.unavailable(status: VercelUsage.tooLargeStatus))
        } catch {
            return .problem(.offline)
        }
        if reply.isBotChallenge { return .problem(.unavailable(status: "challenge")) }
        let now = clock()
        switch reply.status {
        case 200:
            return .body(reply.body)
        case 429:
            return .rateLimited(wait: Self.rateLimitWait(
                retryAfter: reply.header("Retry-After"),
                rateLimitReset: reply.header("X-RateLimit-Reset"),
                now: now
            ))
        case 503:
            let wait = reply.header("Retry-After").map { Self.retryWait(from: $0, now: now) }
            return .status(503, retryWait: wait)
        default:
            return .status(reply.status)
        }
    }

    /// Resolves 429 backoff from `Retry-After` or Vercel's `X-RateLimit-Reset` Unix epoch seconds header.
    static func rateLimitWait(retryAfter: String?, rateLimitReset: String?, now: Date) -> TimeInterval {
        if let retryAfter, !retryAfter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return retryWait(from: retryAfter, now: now)
        }
        if let resetRaw = rateLimitReset?.trimmingCharacters(in: .whitespacesAndNewlines),
           let epoch = Double(resetRaw), epoch.isFinite, epoch > 0 {
            return min(Self.longestRetryWait, max(0, epoch - now.timeIntervalSince1970))
        }
        return Self.defaultRetryWait
    }

    private func billingWindow(for team: VercelUsage.TeamInfo, now: Date) -> (Date, Date) {
        if let start = team.periodStart, let end = team.periodEnd, end > start {
            // Clamp to at most 365 days per Vercel FOCUS API contract.
            let maxSpan: TimeInterval = 365 * 86_400
            let clampedStart = end.timeIntervalSince(start) > maxSpan ? end.addingTimeInterval(-maxSpan) : start
            return (clampedStart, end)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .gmt
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now.addingTimeInterval(-30 * 86_400)
        let monthEnd = calendar.date(byAdding: .month, value: 1, to: monthStart) ?? now
        return (monthStart, monthEnd)
    }

    /// Parses RFC 9110 `Retry-After` (nonnegative delay-seconds including `0`, or HTTP-date), capped at 60 minutes.
    static func retryWait(from header: String?, now: Date) -> TimeInterval {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return Self.defaultRetryWait
        }
        if let seconds = Double(raw), seconds.isFinite, seconds >= 0 {
            return min(Self.longestRetryWait, seconds)
        }
        for format in ["EEE, dd MMM yyyy HH:mm:ss zzz", "EEEE, dd-MMM-yy HH:mm:ss zzz", "EEE MMM d HH:mm:ss yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: raw) {
                return min(Self.longestRetryWait, max(0, date.timeIntervalSince(now)))
            }
        }
        return Self.defaultRetryWait
    }

    private static func rule(of error: Error) -> String {
        (error as? VercelUsage.FormatError)?.rule.rawValue ?? ProviderRule.vercelCharges.rawValue
    }

    // MARK: Persistence

    private func storedProfile() -> VercelProfile? {
        guard let data = defaults.data(forKey: Self.profileKey),
              let profile = try? JSONDecoder().decode(VercelProfile.self, from: data),
              VercelUsage.isValidTeamID(profile.teamID) else {
            return nil
        }
        return profile
    }

    private func save(profile: VercelProfile) {
        if let data = try? JSONEncoder().encode(profile) { defaults.set(data, forKey: Self.profileKey) }
    }

    private func storedReading() -> StoredReading {
        defaults.data(forKey: Self.readingKey).flatMap { try? JSONDecoder().decode(StoredReading.self, from: $0) }
            ?? StoredReading()
    }

    private func save(reading: StoredReading) {
        if let data = try? JSONEncoder().encode(reading) { defaults.set(data, forKey: Self.readingKey) }
    }

    private func current() -> ProviderSnapshot {
        guard storedProfile() != nil else { return ProviderSnapshot() }
        let reading = storedReading()
        var problems: [String: QuotaProblem] = [:]
        if let problem = reading.problem { for card in reading.cards { problems[card.id] = problem } }
        return ProviderSnapshot(cards: reading.cards, problems: problems, connected: true)
    }

    private func ended(_ result: ConnectResult) -> ProviderOutcome {
        ProviderOutcome(snapshot: current(), events: [result.event], result: result)
    }

    private func finishProblem(_ problem: QuotaProblem) -> ProviderOutcome {
        var reading = storedReading()
        reading.problem = problem
        save(reading: reading)
        return ProviderOutcome(
            snapshot: current(),
            events: [ProviderEvent(account: nil, code: problem.logCode, detail: problem.logDetail)]
        )
    }
}
