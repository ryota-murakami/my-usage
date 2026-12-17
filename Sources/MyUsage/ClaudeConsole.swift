import Foundation

/// Builds the Claude Console requests MyUsage sends and turns their responses into a card.
///
/// It exists so that the wire format (paths, field names, the page's balance arithmetic) stays in one file. It
/// holds no state: ``ClaudeConsoleAccounts`` calls the request builders, sends the requests itself and passes
/// each body to the matching decoder. Every decoder either returns a validated value or throws
/// ``FormatError`` naming the broken rule.
///
/// The endpoints are the ones the Console's own billing page calls. They are not documented and can change;
/// the field names follow the Console's public script bundle and CodexBar's open-source provider.
enum ClaudeConsole {
    /// Host of the Claude Console.
    static let host = "platform.claude.com"
    /// Name of the cookie that carries the Console sign-in, the only cookie MyUsage sends there.
    static let sessionCookieName = "sessionKey"
    /// The billing page, where the same numbers are shown and where the owner signs in.
    static let billingURL = URL(string: "https://platform.claude.com/settings/billing")!
    /// What the Console's transport may do: read-only requests to the Console.
    static let rules = [URLSessionTransport.Rule(host: host, methods: ["GET"])]
    /// How many grant rows a card shows before the rest is summed up as "More grants".
    static let grantRows = 6
    /// The bound every amount of a credits answer stays below, and the remaining amounts of its grants added up:
    /// 9 × 10¹⁵ minor units. Below it the card's sums and differences cannot overflow, whatever the number of grants.
    static let amountBound = 9_000_000_000_000_000

    /// The words of the Claude Console section.
    static let text = ProviderText(
        name: "Claude Console", logName: "claude_console", subtitle: "API credit", button: "Add Account",
        invitation: "MyUsage can show the API credit of your Claude Console organizations. It reads your Console sign-in from Google Chrome when you press Add Account.",
        addHint: "Press Add Account to sign in to another account in a separate Chrome window without signing out of existing ones.",
        signInTitle: "Sign In to Claude Console", signInURL: billingURL,
        removeTitle: { "Remove \($0)" },
        removalFailed: "MyUsage couldn’t delete this account’s sign-in from the Keychain, so the account stays. Choose Remove again, and allow it if macOS asks.",
        dashboardTitle: "Open Claude Console", dashboardURL: billingURL, accent: .blue)

    /// Claude Console-specific error captions so multi-account users never click Log out in a shared Chrome profile.
    static func caption(for problem: QuotaProblem, button: String, pressed: Bool) -> String? {
        switch problem {
        case .signInEnded:
            return "Sign-in ended (signing out on platform.claude.com ends that session). Press \(button) to sign in again in a separate Chrome window."
        case .unexpected(code: ChromeCookieReader.unsupportedEncryptionCode):
            return "Chrome encrypted this sign-in with an unsupported format. Update MyUsage to reconnect."
        default:
            return nil
        }
    }

    // MARK: Results

    /// One organization whose credits may be read: the list's entries that have the `api` capability.
    struct Organization: Equatable, Sendable {
        /// The organization's `uuid`, which the credits path takes.
        let id: String
        let name: String?
    }

    /// One grant of credit that has not ended (or a promotional grant used up in the current billing cycle).
    struct Grant: Equatable, Sendable {
        let name: String
        /// Granted and remaining amounts in minor units; `remaining` lies between 0 and `granted`.
        let granted: Int
        let remaining: Int
        /// When the grant ends; `nil` when the response names no end that parses or when already used up.
        let ends: Date?
        /// Whether the grant was given (for example with a subscription) and not bought.
        let promotional: Bool
        /// When a used-up promotional grant from `past_credits` hit zero, used to order recent grants newest first.
        var endedAt: Date? = nil
    }

    /// A validated reading of `prepaid/credits`.
    struct Credits: Equatable, Sendable {
        /// The response's `amount` in minor units; it can be negative.
        let amount: Int
        /// The ISO 4217 code, upper-cased.
        let currency: String
        /// How many decimal places the minor unit has.
        let exponent: Int
        /// Promotional and purchased grants that have not ended, in the response's order.
        let grants: [Grant]

        /// Whether `promo_tranches` supplied a live promotional grant (as opposed to a `past_credits` fallback).
        var hasLivePromotionalTranche: Bool {
            grants.contains { $0.promotional && $0.endedAt == nil }
        }

        /// Returns a copy inserting `grant` when no live promotional tranche is present, superseding any historical
        /// `past_credits` fallback while leaving purchased tranches intact.
        func addingPromotionalGrant(_ grant: Grant) -> Credits {
            guard !hasLivePromotionalTranche else { return self }
            let withoutFallback = grants.filter { !($0.promotional && $0.endedAt != nil) }
            return Credits(amount: amount, currency: currency, exponent: exponent, grants: withoutFallback + [grant])
        }
    }

    /// The single failure every decoder throws when a response does not match what MyUsage expects.
    ///
    /// It carries the rule only, never text from the response.
    struct FormatError: Error, Equatable {
        let rule: ProviderRule
    }

    // MARK: Requests

    /// Builds the request for the list of organizations, the first request of a press.
    ///
    /// - Parameters:
    ///   - cookie: The `Cookie` header value, `sessionKey=…`.
    ///   - userAgent: MyUsage's own `User-Agent`.
    static func organizationsRequest(cookie: String, userAgent: String) -> URLRequest {
        request(path: "/api/organizations", cookie: cookie, userAgent: userAgent)
    }

    /// Builds the request for one organization's balance, active grants, and recently used-up promotional grants.
    ///
    /// Passing `include_past_credits=true` matches `platform.claude.com/settings/billing`, which moves depleted
    /// subscription grants (such as `API credit (Ultra)`) out of `promo_tranches` into `past_credits.credits` once the
    /// owner tops up via credit card.
    ///
    /// - Parameter organization: The organization's `uuid`, already checked by ``organizations(from:)``.
    static func creditsRequest(organization: String, cookie: String, userAgent: String) -> URLRequest {
        request(path: "/api/organizations/\(organization)/prepaid/credits?include_past_credits=true",
                cookie: cookie, userAgent: userAgent)
    }

    /// Builds the request for recent invoices and promotional credit grants (`type == "free_credits"`).
    ///
    /// Once a subscription grant such as `API credit (Ultra)` hits `$0.00 left` and the owner tops up by credit card,
    /// `prepaid/credits` drops the depleted promotional tranche from `promo_tranches`; the current billing cycle's
    /// active `free_credits` grant remains listed here until its `expires_at` passes.
    ///
    /// - Parameter organization: The organization's `uuid`, already checked by ``organizations(from:)``.
    static func invoicesRequest(organization: String, cookie: String, userAgent: String) -> URLRequest {
        request(path: "/api/organizations/\(organization)/invoices?limit=25&include_free_credits=true",
                cookie: cookie, userAgent: userAgent)
    }

    /// Builds the request whose answer names the signed-in account. Its only use is the account's label.
    static func bootstrapRequest(cookie: String, userAgent: String) -> URLRequest {
        request(path: "/api/bootstrap", cookie: cookie, userAgent: userAgent)
    }

    private static func request(path: String, cookie: String, userAgent: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://\(host)\(path)")!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        return request
    }

    // MARK: Decoders

    /// Reads the organization list and keeps the organizations that have the `api` capability.
    ///
    /// Chat organizations of claude.ai share the list; only API organizations own Console billing.
    ///
    /// - Throws: ``FormatError`` with `console_organizations` when the body is not an array of objects, or
    ///   `console_organization_id` when an API organization's `uuid` is missing or has an unexpected form.
    static func organizations(from body: Data) throws -> [Organization] {
        guard let list = try? JSONSerialization.jsonObject(with: body) as? [Any] else {
            throw FormatError(rule: .consoleOrganizations)
        }
        var result: [Organization] = []
        for entry in list {
            guard let organization = entry as? [String: Any] else { throw FormatError(rule: .consoleOrganizations) }
            let capabilities = organization["capabilities"] as? [Any] ?? []
            guard capabilities.contains(where: { $0 as? String == "api" }) else { continue }
            // The id goes into a path, so only a plain identifier is accepted.
            guard let id = organization["uuid"] as? String,
                  id.range(of: #"^[A-Za-z0-9-]{1,64}$"#, options: .regularExpression) != nil else {
                throw FormatError(rule: .consoleOrganizationID)
            }
            result.append(Organization(id: id, name: text(organization["name"])))
        }
        return result
    }

    /// Reads one organization's balance and its grants that have not ended.
    ///
    /// - Parameters:
    ///   - body: The body of the `prepaid/credits` response.
    ///   - now: The moment a grant's end is judged against.
    /// - Throws: ``FormatError`` naming the rule a field broke.
    static func credits(from body: Data, now: Date) throws -> Credits {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw FormatError(rule: .consoleCredits)
        }
        guard let amount = integer(object["amount"]) else { throw FormatError(rule: .consoleAmount) }
        // Only a missing currency means dollars. A field of another kind, or an empty one, is an answer MyUsage
        // does not understand, and showing it in dollars could show the wrong money.
        var currency = "USD"
        if let field = object["currency"], !(field is NSNull) {
            guard let code = (field as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased(),
                  code.range(of: #"^[A-Z]{3}$"#, options: .regularExpression) != nil else {
                throw FormatError(rule: .consoleCurrency)
            }
            currency = code
        }
        var exponent = 2
        if let balance = object["balance"], !(balance is NSNull) {
            guard let balance = balance as? [String: Any] else { throw FormatError(rule: .consoleExponent) }
            if let credits = balance["credits"], !(credits is NSNull) {
                guard let credits = credits as? [String: Any] else { throw FormatError(rule: .consoleExponent) }
                if let reported = credits["exponent"], !(reported is NSNull) {
                    guard let value = integer(reported), (0...4).contains(value) else {
                        throw FormatError(rule: .consoleExponent)
                    }
                    exponent = value
                }
            }
        }
        var grants: [Grant] = []
        var seenIDs: Set<String> = []
        for (field, promotional) in [("promo_tranches", true), ("tranches", false)] {
            guard let value = object[field], !(value is NSNull) else { continue }
            guard let list = value as? [Any] else { throw FormatError(rule: .consoleTranches) }
            for entry in list {
                guard let tranche = entry as? [String: Any] else { throw FormatError(rule: .consoleTranches) }
                if let id = text(tranche["id"]) { seenIDs.insert(id) }
                guard let granted = integer(tranche["granted_amount_minor_units"]),
                      let remaining = integer(tranche["remaining_amount_minor_units"]) else {
                    throw FormatError(rule: .consoleGrantAmount)
                }
                // A grant in another currency cannot be added to this balance.
                if let own = text(tranche["currency"]), own.uppercased() != currency { continue }
                // The page shows `shown_expires_at` when there is one; an unparseable end is an unknown end.
                let ends = [tranche["shown_expires_at"], tranche["expires_at"]]
                    .compactMap { text($0) }.compactMap { Quota.timestamp($0) }.first
                if granted <= 0 { continue }
                if let ends, ends <= now { continue }
                grants.append(Grant(name: text(tranche["name"]) ?? (promotional ? "API credit" : "Purchased credit"),
                                    granted: granted, remaining: min(max(0, remaining), granted), ends: ends,
                                    promotional: promotional))
            }
        }
        // Parse `past_credits.credits` for the current billing cycle's promotional grant (`API credit (Ultra)`) only
        // when no active promotional tranche remains in `promo_tranches` (as after exhausting it and topping up by card).
        if !grants.contains(where: \.promotional),
           let pastField = object["past_credits"] as? [String: Any],
           let list = pastField["credits"] as? [Any] {
            let hasActivePurchasedCredit = grants.contains { !$0.promotional && $0.remaining > 0 }
            let recentCutoff = now.addingTimeInterval(-35 * 86_400)
            var pastGrants: [Grant] = []
            for entry in list {
                guard let item = entry as? [String: Any] else { continue }
                if (item["purchased"] as? Bool) == true { continue }
                let status = text(item["status"])?.lowercased()
                guard status != "expired" else { continue }
                if let unused = integer(item["unused_amount_minor_units"]), unused > 0 { continue }
                guard let granted = integer(item["granted_amount_minor_units"]), granted > 0 else { continue }
                if let own = text(item["currency"]), own.uppercased() != currency { continue }
                let ends = [item["shown_expires_at"], item["expires_at"]]
                    .compactMap { text($0) }.compactMap { Quota.timestamp($0) }.first
                if let ends, ends <= now { continue }
                let rawEndedAt = text(item["ended_at"])
                let rawUsedUpMonth = text(item["used_up_month"])
                let effectiveEndedAt: Date
                if rawEndedAt != nil || rawUsedUpMonth != nil {
                    guard let parsed = pastCreditDate(endedAt: rawEndedAt, usedUpMonth: rawUsedUpMonth),
                          parsed >= recentCutoff else { continue }
                    effectiveEndedAt = parsed
                } else if hasActivePurchasedCredit {
                    effectiveEndedAt = recentCutoff
                } else {
                    continue
                }
                if let id = text(item["id"]), !seenIDs.insert(id).inserted { continue }
                pastGrants.append(Grant(name: text(item["name"]) ?? "API credit",
                                        granted: granted, remaining: 0, ends: nil,
                                        promotional: true, endedAt: effectiveEndedAt))
            }
            pastGrants.sort { ($0.endedAt ?? .distantPast) > ($1.endedAt ?? .distantPast) }
            if let latestPromotionalGrant = pastGrants.first {
                grants.append(latestPromotionalGrant)
            }
        }
        // The card adds up what is left of the grants. Each term is below the bound and the total is checked after
        // every addition, so the addition itself cannot overflow.
        var left = 0
        for grant in grants {
            left += grant.remaining
            guard left < amountBound else { throw FormatError(rule: .consoleGrantAmount) }
        }
        return Credits(amount: amount, currency: currency, exponent: exponent, grants: grants)
    }

    /// Extracts the current billing cycle's depleted promotional grant (such as `API credit (Ultra)`) from
    /// `invoices?limit=25&include_free_credits=true` when `promo_tranches` no longer lists an active promotional grant.
    ///
    /// Only an unreplaced, non-void `free_credits` entry whose `effective_at` has started and whose `expires_at` is
    /// still in the future qualifies, so expired grants from past months or cancelled plans never appear.
    ///
    /// - Parameters:
    ///   - body: The body of the `invoices?limit=25&include_free_credits=true` response.
    ///   - currency: The organization's validated ISO 4217 currency code from `prepaid/credits`.
    ///   - now: The moment `effective_at` and `expires_at` are judged against.
    /// - Returns: The newest active promotional grant with `remaining == 0`, or `nil` when none applies.
    static func depletedPromotionalGrant(fromInvoices body: Data, currency: String, now: Date) -> Grant? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let list = object["invoices"] as? [Any] else { return nil }
        let normalizedCurrency = currency.uppercased()
        var candidates: [Grant] = []
        for entry in list {
            guard let item = entry as? [String: Any],
                  text(item["type"])?.lowercased() == "free_credits" else { continue }
            if let replaced = item["replaced_by_invoice_id"], !(replaced is NSNull) { continue }
            if let status = text(item["invoice_status"])?.lowercased(),
               ["void", "draft", "uncollectible"].contains(status) { continue }
            if let own = text(item["currency"]), own.uppercased() != normalizedCurrency { continue }
            guard let granted = integer(item["amount"])
                ?? integer(item["total"])
                ?? integer(item["amount_minor_units"])
                ?? integer(item["granted_amount_minor_units"]),
                  granted > 0 else { continue }
            let ends = [item["shown_expires_at"], item["expires_at"]]
                .compactMap { text($0) }
                .compactMap { invoiceDate($0, endOfDay: true) }
                .first
            // Require a future expiry so historical months and churned subscriptions are never resurrected.
            guard let ends, ends > now else { continue }
            let effective = text(item["effective_at"]).flatMap { invoiceDate($0, endOfDay: false) }
            if let effective, effective > now { continue }
            candidates.append(Grant(name: text(item["name"]) ?? "API credit",
                                    granted: granted, remaining: 0, ends: ends,
                                    promotional: true, endedAt: effective ?? now))
        }
        candidates.sort { lhs, rhs in
            let leftStart = lhs.endedAt ?? .distantPast
            let rightStart = rhs.endedAt ?? .distantPast
            if leftStart != rightStart { return leftStart > rightStart }
            return (lhs.ends ?? .distantFuture) < (rhs.ends ?? .distantFuture)
        }
        return candidates.first
    }

    /// Parses an ISO 8601 timestamp or a `YYYY-MM-DD` UTC calendar date from an invoice entry.
    private static func invoiceDate(_ raw: String, endOfDay: Bool) -> Date? {
        if let exact = Quota.timestamp(raw) { return exact }
        if raw.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil {
            return Quota.timestamp("\(raw)T\(endOfDay ? "23:59:59" : "00:00:00")Z")
        }
        return nil
    }

    /// Parses the recency timestamp of a `past_credits.credits` row (`ended_at` or `used_up_month`).
    ///
    /// In Anthropic's `PastCreditsDialog`, `used_up` rows omit `ended_at` and carry `used_up_month` (such as
    /// `"2026-12"` or `"2026-12-01"`), whose precision is a UTC calendar month; using the last second of that UTC
    /// month keeps a grant exhausted late in month M visible throughout an active ~monthly cycle into month M+1.
    private static func pastCreditDate(endedAt: String?, usedUpMonth: String?) -> Date? {
        if let endedAt {
            if let exact = Quota.timestamp(endedAt) { return exact }
            if endedAt.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
               let dayEnd = Quota.timestamp("\(endedAt)T23:59:59Z") {
                return dayEnd
            }
        }
        if let usedUpMonth {
            if let match = usedUpMonth.firstMatch(of: #/^(\d{4})-(\d{2})(?:-\d{2}(?:T.*)?)?$/#),
               let year = Int(match.1), let month = Int(match.2), (1...12).contains(month) {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = TimeZone(secondsFromGMT: 0)!
                let nextYear = month == 12 ? year + 1 : year
                let nextMonth = month == 12 ? 1 : month + 1
                if let nextStart = calendar.date(from: DateComponents(year: nextYear, month: nextMonth, day: 1)) {
                    return nextStart.addingTimeInterval(-1)
                }
            }
            if let exact = Quota.timestamp(usedUpMonth) { return exact }
        }
        return nil
    }

    /// Reads the signed-in account's e-mail from the bootstrap response.
    ///
    /// - Returns: The address, or `nil` when the answer names no account (it answers 200 with `"account": null`
    ///   for a sign-in it does not accept) or has another shape. A missing label is never an error.
    static func email(fromBootstrap body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let account = object["account"] as? [String: Any],
              let email = text(account["email_address"]), email.contains("@"), email.count <= 254 else { return nil }
        return email
    }

    // MARK: Card

    /// The balance as the Console's own billing page shows it, in minor units.
    ///
    /// `amount` can include promotional credit. The page takes that part out: with promotional credit `c` and
    /// purchased credit `d` left over `n` grants, an amount within `n` of `d + c` shows `min(d, amount)`, and a
    /// larger one shows `amount − c`, never below zero. Without promotional credit, or with an amount that is
    /// not positive, the amount is shown as it is. A negative figure is what the page calls the unpaid balance.
    static func balanceFigure(_ credits: Credits) -> Int {
        let amount = credits.amount
        // Count current tranches (`endedAt == nil`, including 0-remaining current tranches) for the 1-cent-per-grant
        // rounding tolerance while excluding historical `past_credits` rows (`endedAt != nil`).
        let currentTranches = credits.grants.filter { $0.endedAt == nil }
        let promotional = currentTranches.filter(\.promotional).reduce(0) { $0 + $1.remaining }
        guard amount > 0, promotional > 0 else { return amount }
        let purchased = currentTranches.filter { !$0.promotional }.reduce(0) { $0 + $1.remaining }
        if amount - purchased - promotional <= currentTranches.count { return min(purchased, amount) }
        return max(0, amount - promotional)
    }

    /// Builds one organization's card: its grants with what is left and their countdowns, then the balance.
    ///
    /// Grants with credit left come first, promotional ones before purchased ones and each group soonest end
    /// first; used-up promotional grants follow. At most ``grantRows`` grant rows are shown.
    ///
    /// - Parameters:
    ///   - id: The organization's uuid.
    ///   - title: The account label.
    ///   - credits: The validated reading.
    ///   - now: When the reading was taken.
    static func card(id: String, title: String, credits: Credits, now: Date) -> QuotaCard {
        func soonestFirst(_ lhs: Grant, _ rhs: Grant) -> Bool {
            (lhs.ends ?? .distantFuture) < (rhs.ends ?? .distantFuture)
        }
        let spendablePromotional = credits.grants.filter { $0.promotional && $0.remaining > 0 }.sorted(by: soonestFirst)
        let spendablePurchased = credits.grants.filter { !$0.promotional && $0.remaining > 0 }.sorted(by: soonestFirst)
        let usedUp = credits.grants.filter { $0.promotional && $0.remaining == 0 }.sorted { lhs, rhs in
            if lhs.ends != rhs.ends { return soonestFirst(lhs, rhs) }
            return (lhs.endedAt ?? .distantPast) > (rhs.endedAt ?? .distantPast)
        }
        let ordered = spendablePromotional + spendablePurchased + usedUp
        func money(_ minor: Int) -> String {
            Quota.money(minor: minor, exponent: credits.exponent, currency: credits.currency)
        }
        var lines: [QuotaLine] = ordered.prefix(grantRows).map { grant in
            .meter(label: grant.name, usedPercent: Double(grant.granted - grant.remaining) / Double(grant.granted) * 100,
                   value: "\(money(grant.remaining)) left", ends: grant.ends, kind: .credit)
        }
        if ordered.count > grantRows {
            lines.append(.amount(label: "More grants", value: "+\(ordered.count - grantRows)"))
        }
        let figure = balanceFigure(credits)
        lines.append(figure < 0 ? .amount(label: "Unpaid balance", value: money(-figure))
                                : .amount(label: "Balance", value: money(figure)))
        return QuotaCard(id: id, title: title, badge: plan(of: ordered.first(where: \.promotional)), lines: lines,
                         retrieved: now)
    }

    /// The plan a subscription grant names in brackets, such as `Ultra` in `API credit (Ultra)`.
    private static func plan(of grant: Grant?) -> String? {
        guard let name = grant?.name, name.hasSuffix(")"), let open = name.lastIndex(of: "(") else { return nil }
        let plan = name[name.index(after: open)..<name.index(before: name.endIndex)]
        return plan.isEmpty ? nil : String(plan)
    }

    // MARK: Helpers

    /// A JSON number that is a whole number below ``amountBound``, as an `Int`. Booleans, fractions and text are not.
    static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(), abs(double) < Double(amountBound) else { return nil }
        return Int(double)
    }

    /// A JSON string with something in it, trimmed.
    static func text(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty else {
            return nil
        }
        return string
    }

    /// Whether the body of a 403 is the Console's own refusal: a JSON object, which it sends for a sign-in it
    /// no longer accepts and for billing a sign-in may not read.
    ///
    /// A 403 with any other body, such as a block page of the network in front of the Console, says nothing
    /// about the sign-in. ``ClaudeConsoleAccounts`` then reports the status and keeps the sign-in.
    static func isRefusal(_ body: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: body)) is [String: Any]
    }

    /// Whether the body of a 403 names `account_session_invalid` in `error.details.error_code`, the code the
    /// Console gives a sign-in it no longer accepts.
    ///
    /// The field is not documented. ``ClaudeConsoleAccounts`` reads it so that an ended sign-in needs no second
    /// request to be told from missing billing access. A refusal without it says nothing either way, and the
    /// organization list is asked as before.
    static func namesEndedSession(_ body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = object["error"] as? [String: Any],
              let details = error["details"] as? [String: Any] else { return false }
        return details["error_code"] as? String == "account_session_invalid"
    }
}

// MARK: - Accounts

/// Owns the Claude Console accounts: which there are, the sign-in of each, and their last cards.
///
/// It exists so that every rule about these sign-ins sits behind ``QuotaSource``. A press of Add Account reads
/// Chrome interactively to discover and add accounts; each organization keeps its sign-in in the Keychain and
/// normal refreshes read with those alone. When an already-stored account's sign-in ends, a refresh silently
/// (`interactive: false`) checks Chrome's cookie store to recover that account without prompting macOS or adding
/// new accounts. One account's failure never changes another account's card.
///
/// The list of accounts with their cards lives in preferences and holds nothing of a sign-in.
actor ClaudeConsoleAccounts: QuotaSource {
    /// Preference key of the account list.
    static let listKey = "claude-console-accounts-v1"
    /// The longest one request of a refresh may take.
    static let requestLimit: TimeInterval = 20
    /// The longest one request of a press may take, so that two slow sign-ins do not use up the press.
    static let pressRequestLimit: TimeInterval = 10
    /// The longest the requests of one press may take together.
    static let pressLimit: TimeInterval = 45

    /// One account as preferences keep it. It has no field for a sign-in, on purpose.
    struct StoredAccount: Codable, Equatable {
        /// The organization's uuid.
        let id: String
        var name: String?
        var email: String?
        var card: QuotaCard?
        var problem: QuotaProblem?
    }

    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let cookies: SiteCookieStore
    private let transport: HTTPTransport
    private let userAgent: String
    private let clock: @Sendable () -> Date
    /// End of a 429 wait, by account. Reads the owner did not ask for skip the account until then.
    private var retryAfter: [String: Date] = [:]
    /// The accounts removed since the last press. That press adds them again only after every new organization it
    /// found, so that at the limit a removal makes room for a new account.
    private var removedSinceLastPress: Set<String> = []
    /// Chrome cookie-file stamp and unrecovered expired account ids from the last clean silent recovery scan.
    /// Non-manual refreshes skip Chrome while the stamp is unchanged and no new account has expired.
    private var recoveryIdle: (stamp: String, accounts: Set<String>)?
    /// Consecutive transient `chrome:load_failed` reads observed for the active isolated sign-in directory.
    private var isolatedPartialStreak: (directory: URL, count: Int)?
    /// Rotated `Set-Cookie` session waiting to be persisted after a transient Keychain write refusal.
    /// Records the `replacing` Keychain session so retry never overwrites a newer credential written externally.
    private struct PendingRotation {
        let generation: UInt64
        let replacing: SiteCookieSession
        let renewed: SiteCookieSession
    }

    /// Monotonic generation token per stored account to guard async refresh/recovery commits against ABA remove/re-add races.
    private var accountGenerations: [String: UInt64] = [:]
    private var nextGeneration: UInt64 = 1
    /// Rotated `Set-Cookie` sessions retained in memory after Keychain refused a non-interactive update;
    /// retried silently on the next refresh for the same account generation and cleared on remove/re-add or persistence.
    private var pendingRotatedSessions: [String: PendingRotation] = [:]

    /// - Parameters:
    ///   - defaults: Preferences holding the account list.
    ///   - secrets: Where the sign-ins are kept.
    ///   - cookies: Chrome's cookie store, read interactively on Add Account and silently during refresh only when an
    ///     already-stored account's sign-in has ended.
    ///   - transport: The connection to the Console.
    ///   - userAgent: MyUsage's own `User-Agent`.
    ///   - clock: The current time, for the limit of a press and for waits; tests pin it.
    init(defaults: UserDefaults, secrets: SecretStore, cookies: SiteCookieStore, transport: HTTPTransport,
         userAgent: String = CodeRabbitSession.defaultUserAgent, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.secrets = secrets
        self.cookies = cookies
        self.transport = transport
        self.userAgent = userAgent
        self.clock = clock
    }

    /// The Keychain item of one account.
    static func secretName(_ id: String) -> String { "claude-console:\(id)" }

    // MARK: QuotaSource

    nonisolated var needsLegacyCookieEncryptionForIsolatedSignIn: Bool { true }

    func snapshot() async -> ProviderSnapshot { current() }

    /// The Chrome cookie-file token, so ``ProviderModel`` can watch for a sign-in after a press found none. It reads
    /// no cookie, so it carries no `interactive` flag and shows no Keychain prompt.
    func signInStamp() async -> String? { cookies.stamp() }

    func isolatedSignInStamp(in directory: URL) async -> String? { cookies.stamp(in: directory) }

    func connect(now: Date) async -> ProviderOutcome {
        recoveryIdle = nil
        isolatedPartialStreak = nil
        let sessions: [SiteCookieSession]
        do {
            sessions = try await cookies.sessions(host: ClaudeConsole.host, required: ClaudeConsole.sessionCookieName,
                                                  only: [ClaudeConsole.sessionCookieName], interactive: true, now: now)
        } catch ChromeStoreError.permissionNeeded {
            return ended(.permissionNeeded)
        } catch ChromeStoreError.dataBlocked {
            return ended(.chromeDataBlocked)
        } catch ChromeStoreError.unreadable(code: ChromeCookieReader.unsupportedEncryptionCode)
            where cookies.supportsIsolatedSignIn && canAddOrRepairAccount {
            // Do not dead-end before isolated sign-in if main Chrome cookies use an unsupported prefix while accounts
            // exist and a slot is free or an account needs repair.
            return ProviderOutcome(
                snapshot: current(),
                events: [],
                result: .unexpected(code: ChromeCookieReader.unsupportedEncryptionCode),
                launchIsolatedSignIn: true
            )
        } catch {
            return ended(.unexpected(code: storeErrorCode(error)))
        }
        return await importSessions(sessions, fromIsolatedWindow: false, now: now)
    }

    func connectIsolated(in directory: URL, now: Date) async -> ProviderOutcome {
        recoveryIdle = nil
        let sessions: [SiteCookieSession]
        do {
            sessions = try await cookies.sessions(in: directory, host: ClaudeConsole.host,
                                                  required: ClaudeConsole.sessionCookieName,
                                                  only: [ClaudeConsole.sessionCookieName], interactive: false, now: now)
        } catch ChromeStoreError.permissionNeeded {
            isolatedPartialStreak = nil
            return ended(.permissionNeeded)
        } catch ChromeStoreError.dataBlocked {
            isolatedPartialStreak = nil
            return ended(.chromeDataBlocked)
        } catch ChromeStoreError.unreadable(code: ChromeCookieReader.loadFailedCode) {
            // Chrome may create `Default/Network/Cookies` before SQLite finishes writing `meta`; retry twice without latching.
            let normalized = directory.standardizedFileURL
            let nextCount = (isolatedPartialStreak?.directory == normalized ? isolatedPartialStreak!.count : 0) + 1
            if nextCount < 3 {
                isolatedPartialStreak = (normalized, nextCount)
                return ProviderOutcome(
                    snapshot: current(),
                    events: [],
                    result: .unexpected(code: ChromeCookieReader.loadFailedCode),
                    launchIsolatedSignIn: true
                )
            }
            isolatedPartialStreak = nil
            return ended(.unexpected(code: ChromeCookieReader.loadFailedCode))
        } catch {
            isolatedPartialStreak = nil
            return ended(.unexpected(code: storeErrorCode(error)))
        }
        isolatedPartialStreak = nil
        // An isolated Chrome window writes an empty `Default/Cookies` file at startup before login completes; keep
        // waiting quietly without logging `no_sign_in` until a `sessionKey` cookie arrives.
        guard !sessions.isEmpty else {
            return ProviderOutcome(snapshot: current(), events: [], result: .noSignIn, launchIsolatedSignIn: true)
        }
        return await importSessions(sessions, fromIsolatedWindow: true, now: now)
    }

    private func importSessions(_ sessions: [SiteCookieSession], fromIsolatedWindow: Bool, now: Date) async -> ProviderOutcome {
        guard !sessions.isEmpty else {
            // When every slot is already occupied and healthy, report capacity directly instead of returning `.noSignIn`
            // (which would fall through in ProviderModel and open main Chrome for a 5-minute watch).
            if !fromIsolatedWindow, !canAddOrRepairAccount, list().count >= ProviderLimits.accounts {
                return ended(.overLimit(count: 0))
            }
            var outcome = ended(.noSignIn)
            outcome.launchIsolatedSignIn = cookies.supportsIsolatedSignIn && !fromIsolatedWindow && canAddOrRepairAccount
            return outcome
        }
        let removed = removedSinceLastPress
        if !fromIsolatedWindow {
            removedSinceLastPress = []
        }

        // The limit covers the requests only: the time the owner spent at the macOS prompt is over by now.
        let deadline = clock().addingTimeInterval(Self.pressLimit)
        var added = 0, renewed = 0, repaired = 0, overLimit = 0, unchecked = 0, worked = 0
        // Whether the Console rejected a sign-in only when its credits were asked for.
        var rejectedLate = false
        var firstProblem: QuotaProblem?
        var settled: Set<String> = []
        var events: [ProviderEvent] = []
        // Organizations removed since the last press that this press could read. They wait for the others, and
        // each is stored with what its sign-in (an index into `sessions`) ended the loop with.
        var returning: [(organization: ClaudeConsole.Organization, signIn: Int,
                         reading: ClaudeConsole.Credits, email: String?)] = []
        // Kept organizations with no active promotional tranche in `prepaid/credits`, supplemented from `invoices`
        // only after every mandatory organization/credits import finishes so optional lookups never starve later accounts.
        var supplementTargets: [(organization: ClaudeConsole.Organization, signIn: Int,
                                 reading: ClaudeConsole.Credits, generation: UInt64)] = []

        /// Keeps one organization this press could read: renews its account, or adds one while there is room.
        ///
        /// - Returns: The Keychain's error code when the sign-in could not be saved, which ends the press.
        func keep(_ organization: ClaudeConsole.Organization, _ session: SiteCookieSession, signIn: Int,
                  _ reading: ClaudeConsole.Credits, email: String?) -> String? {
            let known = list().first { $0.id == organization.id }
            let existing = known != nil
            let wasBroken = known?.problem != nil || known?.card == nil
            if !existing, list().count >= ProviderLimits.accounts {
                overLimit += 1
                return nil
            }
            // The record is written first and the sign-in second: a record without a sign-in can be seen and
            // removed, a sign-in without a record could not. An account keeps the address it is known by when
            // the label could not be asked for this time.
            let title = email ?? known?.email ?? organization.name ?? ClaudeConsole.text.name
            let card = ClaudeConsole.card(id: organization.id, title: title, credits: reading, now: clock())
            update { accounts in
                if let index = accounts.firstIndex(where: { $0.id == organization.id }) {
                    accounts[index].name = organization.name
                    accounts[index].email = email ?? accounts[index].email
                    accounts[index].card = card
                    accounts[index].problem = nil
                } else {
                    accounts.append(StoredAccount(id: organization.id, name: organization.name, email: email,
                                                  card: card, problem: nil))
                }
            }
            do {
                try secrets.save(try JSONEncoder().encode(session), account: Self.secretName(organization.id),
                                 label: "MyUsage Claude Console session")
            } catch {
                // Without its sign-in a new account is of no use; an existing one shows that it ended.
                update { accounts in
                    if existing {
                        if let index = accounts.firstIndex(where: { $0.id == organization.id }) {
                            accounts[index].problem = .signInEnded
                        }
                    } else {
                        accounts.removeAll { $0.id == organization.id }
                    }
                }
                if existing {
                    // Preserve any pending rotation when Keychain save failed without replacing the item (e.g. locked),
                    // rebinding it to the bumped generation so `read()` still verifies `replacing` against Keychain.
                    let priorPending = pendingRotatedSessions[organization.id]
                    let bumped = bumpGeneration(for: organization.id)
                    if let priorPending {
                        pendingRotatedSessions[organization.id] = PendingRotation(
                            generation: bumped,
                            replacing: priorPending.replacing,
                            renewed: priorPending.renewed
                        )
                    }
                } else {
                    clearGeneration(for: organization.id)
                }
                return storeErrorCode(error)
            }
            let assignedGeneration = bumpGeneration(for: organization.id)
            retryAfter[organization.id] = nil
            if existing {
                renewed += 1
                if wasBroken { repaired += 1 }
            } else {
                added += 1
            }
            if let position = list().firstIndex(where: { $0.id == organization.id }) {
                events.append(ProviderEvent(account: position + 1, code: .ready, detail: nil))
            }
            if !reading.hasLivePromotionalTranche {
                supplementTargets.append((organization, signIn, reading, assignedGeneration))
            }
            return nil
        }

        let agent = userAgent

        // A cookie a reply renews replaces the one Chrome gave in `session`, and that is what is stored. `latest`
        // keeps each sign-in as its turn left it, for the organizations that come back after the loop.
        var latest = sessions
        for (signIn, chromeSession) in sessions.enumerated() {
            var session = chromeSession
            defer { latest[signIn] = session }
            guard clock() < deadline else { unchecked += 1; continue }
            // A sign-in that has expired, or that the Console rejects, is passed over.
            guard session.header(now: clock(), requiring: ClaudeConsole.sessionCookieName) != nil else { continue }
            let organizations: [ClaudeConsole.Organization]
            switch await get({ ClaudeConsole.organizationsRequest(cookie: $0, userAgent: agent) }, with: &session,
                             limit: Self.pressRequestLimit) {
            case .rejected, .expiredLocally, .forbidden:
                continue
            case .problem(let problem):
                unchecked += 1
                firstProblem = firstProblem ?? problem
                continue
            case .body(let body):
                do { organizations = try ClaudeConsole.organizations(from: body) }
                catch {
                    unchecked += 1
                    firstProblem = firstProblem ?? .formatChanged(rule: Self.rule(of: error))
                    continue
                }
            }
            worked += 1
            var email: String?
            var askedForEmail = false
            var sessionUnchecked = false
            // An organization that one sign-in could read is settled: a later sign-in does not touch it.
            for organization in organizations where !settled.contains(organization.id) {
                guard clock() < deadline else { sessionUnchecked = true; break }
                let reading: ClaudeConsole.Credits
                switch await get({ ClaudeConsole.creditsRequest(organization: organization.id, cookie: $0, userAgent: agent) },
                                 with: &session, limit: Self.pressRequestLimit) {
                case .forbidden:
                    // This sign-in may not read the organization's billing. It is not used, and an account
                    // whose own stored sign-in still works stays as it is.
                    continue
                case .rejected, .expiredLocally:
                    // The Console listed the organizations and then rejected the same sign-in: it has ended.
                    // That is not a sign-in that could not be checked, and not a network problem.
                    rejectedLate = true
                    continue
                case .problem(let problem):
                    sessionUnchecked = true
                    firstProblem = firstProblem ?? problem
                    continue
                case .body(let body):
                    do { reading = try ClaudeConsole.credits(from: body, now: clock()) }
                    catch {
                        sessionUnchecked = true
                        firstProblem = firstProblem ?? .formatChanged(rule: Self.rule(of: error))
                        continue
                    }
                }
                settled.insert(organization.id)
                // The label is asked for once per sign-in, and only when it turned out to be of use.
                if !askedForEmail {
                    askedForEmail = true
                    email = await label(with: &session, limit: Self.pressRequestLimit)
                }
                // At the limit a new organization takes the free place before one the owner just removed.
                if removed.contains(organization.id), !isStored(organization.id) {
                    returning.append((organization, signIn, reading, email))
                    continue
                }
                if let code = keep(organization, session, signIn: signIn, reading, email: email) {
                    return ended(.unexpected(code: code))
                }
            }
            if sessionUnchecked { unchecked += 1 }
        }
        // When isolated sign-in is enabled, at least one account remains stored, and main Chrome holds only an account
        // the owner just removed (with no new or repaired account and no blocking failure), keep that freed slot open
        // and launch the isolated Chrome sign-in window instead of immediately re-importing the removed account.
        let skipReturningForIsolatedLaunch = cookies.supportsIsolatedSignIn && !fromIsolatedWindow && canAddOrRepairAccount
            && added == 0 && repaired == 0 && overLimit == 0 && firstProblem == nil && unchecked == 0
            && !returning.isEmpty
        if !skipReturningForIsolatedLaunch {
            for entry in returning {
                if let code = keep(entry.organization, latest[entry.signIn], signIn: entry.signIn,
                                   entry.reading, email: entry.email) {
                    return ended(.unexpected(code: code))
                }
            }
        }
        for target in supplementTargets {
            let remainingPressBudget = deadline.timeIntervalSince(clock())
            guard remainingPressBudget > 1 else { break }
            guard storedGeneration(of: target.organization.id) == target.generation else { continue }
            let supplemented = await supplementPromotionalGrant(
                target.reading, organization: target.organization.id, with: &latest[target.signIn],
                limit: min(Self.pressRequestLimit, remainingPressBudget),
                account: target.organization.id, generation: target.generation, fromStoredAccount: true)
            guard supplemented != target.reading,
                  storedGeneration(of: target.organization.id) == target.generation else { continue }
            update { accounts in
                guard let index = accounts.firstIndex(where: { $0.id == target.organization.id }) else { return }
                let title = accounts[index].email ?? accounts[index].name ?? ClaudeConsole.text.name
                accounts[index].card = ClaudeConsole.card(id: target.organization.id, title: title,
                                                          credits: supplemented, now: clock())
            }
        }

        // The press ends in exactly one result: the first of this list that applies.
        let result: ConnectResult
        if added > 0 {
            result = .added(count: added, overLimit: overLimit, unchecked: unchecked)
        } else if overLimit > 0 {
            result = .overLimit(count: overLimit)
        } else if renewed > 0 {
            result = .renewed(count: renewed, unchecked: unchecked)
        } else if let firstProblem {
            result = .problem(firstProblem)
        } else if unchecked > 0 {
            result = .problem(.offline)
        } else if rejectedLate {
            result = .signInEnded
        } else if worked > 0 {
            result = .noReadableOrganization
        } else {
            // Chrome held sign-ins, and every one was rejected.
            result = .signInEnded
        }
        let shouldLaunchIsolated: Bool
        if fromIsolatedWindow {
            // Inside the dedicated isolated window, wait only while the session is not yet accepted; any valid
            // completed login (including `.renewed` on an already-connected org or `.noReadableOrganization`) settles.
            shouldLaunchIsolated = (result == .noSignIn || result == .signInEnded) && !rejectedLate
        } else {
            shouldLaunchIsolated = cookies.supportsIsolatedSignIn && canAddOrRepairAccount
                && added == 0 && repaired == 0 && overLimit == 0 && firstProblem == nil && unchecked == 0
        }
        if events.isEmpty {
            events = shouldLaunchIsolated ? [] : [result.event]
        } else if let firstProblem {
            // A press that settled accounts still says why another sign-in could not be checked.
            events.append(ProviderEvent(account: nil, code: firstProblem.logCode, detail: firstProblem.logDetail))
        }
        return ProviderOutcome(snapshot: current(), events: events, result: result,
                               launchIsolatedSignIn: shouldLaunchIsolated)
    }

    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        await refresh(trigger, now: now, progress: { _ in })
    }

    /// Reads every stored account at the same time, each with its own sign-in and its own request limits.
    ///
    /// Accounts that keep one sign-in are the exception: they are read one after another, because a cookie the
    /// Console renews in a reply to one of them is written to all of them, and the next one has to send it. Each
    /// account's result is written as soon as its read ends and handed to `progress`, so one slow account does not
    /// hold back the other cards. If any stored account's Keychain sign-in ended, a silent (`interactive: false`)
    /// Chrome recovery pass runs after the Keychain reads finish so expired accounts recover automatically whenever
    /// Chrome holds a valid session for them. The cards keep the order of the stored list, and so do the events.
    func refresh(_ trigger: ReadTrigger, now: Date,
                 progress: @escaping @MainActor @Sendable (ProviderSnapshot) -> Void) async -> ProviderOutcome {
        var events: [ProviderEvent] = []
        var expiredAccounts: [(account: StoredAccount, generation: UInt64)] = []
        var rejectedCookieValues: Set<String> = []
        await withTaskGroup(of: (StoredAccount, UInt64, Reading?).self) { group in
            var due: [StoredAccount] = []
            var generations: [String: UInt64] = [:]
            for account in list() {
                // A 429 holds back every read the owner did not ask for.
                if let until = retryAfter[account.id], clock() < until, trigger != .refresh {
                    if let position = list().firstIndex(where: { $0.id == account.id }) {
                        events.append(ProviderEvent(account: position + 1, code: .unavailable, detail: "status=429"))
                    }
                    continue
                }
                guard let snapshotGen = storedGeneration(of: account.id) else { continue }
                generations[account.id] = snapshotGen
                due.append(account)
            }
            // The first account of each sign-in starts now; each of the others waits for the one before it.
            var next: [String: StoredAccount] = [:]
            for chain in signInGroups(due) {
                for (earlier, later) in zip(chain, chain.dropFirst()) { next[earlier.id] = later }
                let first = chain[0]
                if let snapshotGen = generations[first.id] {
                    group.addTask { (first, snapshotGen, await self.read(first, generation: snapshotGen)) }
                }
            }
            while let (account, snapshotGen, outcome) = await group.next() {
                // The next account of the same sign-in sends what this read kept, also when this one was removed.
                if let following = next[account.id], let followGen = generations[following.id] {
                    group.addTask { (following, followGen, await self.read(following, generation: followGen)) }
                }
                // Drop stale results if the account was removed or removed-and-readded while the request was in flight.
                guard let outcome,
                      storedGeneration(of: account.id) == snapshotGen,
                      let position = list().firstIndex(where: { $0.id == account.id }) else { continue }
                switch outcome {
                case .card(let card, let email):
                    update { accounts in
                        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
                        accounts[index].card = card
                        accounts[index].email = email ?? accounts[index].email
                        accounts[index].problem = nil
                    }
                    events.append(ProviderEvent(account: position + 1, code: .ready, detail: nil))
                    await progress(current())
                case .missingSecret:
                    // Missing Keychain item cannot be recreated by non-interactive updateSilently; skip silent Chrome scan.
                    update { accounts in
                        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
                        accounts[index].problem = .signInEnded
                    }
                    events.append(ProviderEvent(account: position + 1, code: .signInExpired, detail: nil))
                    await progress(current())
                case .signInEnded(let rejected):
                    // Defer `.signInEnded` until silent Chrome recovery finishes after all Keychain reads settle.
                    expiredAccounts.append((account, snapshotGen))
                    rejectedCookieValues.formUnion(rejected)
                case .problem(let problem):
                    update { accounts in
                        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
                        accounts[index].problem = problem
                    }
                    events.append(ProviderEvent(account: position + 1, code: problem.logCode, detail: problem.logDetail))
                    await progress(current())
                }
            }
        }
        if !expiredAccounts.isEmpty {
            events += await recoverExpiredAccounts(
                expiredAccounts, trigger: trigger, rejectedValues: rejectedCookieValues, progress: progress
            )
        }
        // The reads end in any order; the log names the accounts in the order of their cards.
        events.sort { ($0.account ?? 0) < ($1.account ?? 0) }
        return ProviderOutcome(snapshot: current(), events: events)
    }

    /// Silently checks Chrome's cookie store (`interactive: false`) for a valid `sessionKey` matching any stored
    /// account whose Keychain sign-in ended during ``refresh(_:now:progress:)``.
    ///
    /// Runs only after all Keychain reads in the refresh finish, so recovery never races with an in-flight read
    /// rotating a shared cookie. Never prompts macOS, never adds unknown organizations, updates Keychain strictly via
    /// ``SecretStore/updateSilently(_:account:label:)``, and guards every commit with monotonic per-account generations
    /// against ABA remove/re-add races.
    private func recoverExpiredAccounts(
        _ expired: [(account: StoredAccount, generation: UInt64)],
        trigger: ReadTrigger,
        rejectedValues: Set<String>,
        progress: @escaping @MainActor @Sendable (ProviderSnapshot) -> Void
    ) async -> [ProviderEvent] {
        var remainingByID: [String: (account: StoredAccount, generation: UInt64)] = [:]
        for item in expired where storedGeneration(of: item.account.id) == item.generation {
            remainingByID[item.account.id] = item
        }
        guard !remainingByID.isEmpty else { return [] }

        var events: [ProviderEvent] = []
        let stampBeforeRead = cookies.stamp()
        let remainingIDs = Set(remainingByID.keys)
        // Skip copying Chrome's cookie database on scheduled/popover reads while Chrome has not written since the
        // last clean scan covering every currently expired account; manual Refresh always checks Chrome.
        let skipChrome = trigger != .refresh
            && stampBeforeRead != nil
            && recoveryIdle?.stamp == stampBeforeRead
            && remainingIDs.isSubset(of: recoveryIdle?.accounts ?? [])

        if !skipChrome {
            var chromeReadSucceeded = false
            var hadTransientFailure = false
            var deterministicUnsupportedEncryption = false
            var missingKeychainGenerations: [String: UInt64] = [:]
            var chromeSessions: [SiteCookieSession] = []
            do {
                let scan = try await cookies.sessionsWithStatus(
                    host: ClaudeConsole.host,
                    required: ClaudeConsole.sessionCookieName,
                    only: [ClaudeConsole.sessionCookieName],
                    interactive: false,
                    now: clock()
                )
                chromeSessions = scan.sessions
                if scan.hadPartialFailure { hadTransientFailure = true }
                chromeReadSucceeded = true
            } catch ChromeStoreError.unreadable(code: ChromeCookieReader.unsupportedEncryptionCode) {
                // Deterministic unsupported encryption (e.g. Chrome 159 v11) cannot recover while the stamp is unchanged.
                deterministicUnsupportedEncryption = true
            } catch {
                // Never prompt or overwrite `.signInEnded` when Chrome's store cannot be read silently.
                recoveryIdle = nil
            }
            // Drop any account removed or replaced while awaiting Chrome's cookie store.
            remainingByID = remainingByID.filter { storedGeneration(of: $0.key) == $0.value.generation }

            if chromeReadSucceeded, !remainingByID.isEmpty {
                let deadline = clock().addingTimeInterval(Self.pressLimit)
                let agent = userAgent
                var skippedValues = rejectedValues

                for chromeSession in chromeSessions {
                    guard !remainingByID.isEmpty else { break }
                    let orgBudget = deadline.timeIntervalSince(clock())
                    guard orgBudget > 0 else { hadTransientFailure = true; break }
                    var session = chromeSession
                    // Never resend a `sessionKey` value that the Console already rejected in this refresh.
                    if let value = Self.sessionKeyValue(of: session), skippedValues.contains(value) { continue }
                    guard session.header(now: clock(), requiring: ClaudeConsole.sessionCookieName) != nil else { continue }

                    let organizations: [ClaudeConsole.Organization]
                    switch await get({ ClaudeConsole.organizationsRequest(cookie: $0, userAgent: agent) },
                                     with: &session, limit: min(Self.pressRequestLimit, orgBudget)) {
                    case .rejected, .forbidden:
                        if let value = Self.sessionKeyValue(of: chromeSession) { skippedValues.insert(value) }
                        if let value = Self.sessionKeyValue(of: session) { skippedValues.insert(value) }
                        continue
                    case .expiredLocally:
                        continue
                    case .problem:
                        hadTransientFailure = true
                        continue
                    case .body(let body):
                        do { organizations = try ClaudeConsole.organizations(from: body) }
                        catch {
                            hadTransientFailure = true
                            continue
                        }
                    }

                    var sessionEmail: String?
                    var askedForEmail = false
                    organizationsLoop: for organization in organizations {
                        guard let target = remainingByID[organization.id] else { continue }
                        guard storedGeneration(of: organization.id) == target.generation else {
                            remainingByID.removeValue(forKey: organization.id)
                            continue
                        }
                        let creditsBudget = deadline.timeIntervalSince(clock())
                        guard creditsBudget > 0 else { hadTransientFailure = true; break organizationsLoop }

                        let baseReading: ClaudeConsole.Credits
                        switch await get({ ClaudeConsole.creditsRequest(organization: organization.id, cookie: $0, userAgent: agent) },
                                         with: &session, limit: min(Self.pressRequestLimit, creditsBudget),
                                         account: organization.id, generation: target.generation) {
                        case .rejected:
                            if let value = Self.sessionKeyValue(of: chromeSession) { skippedValues.insert(value) }
                            if let value = Self.sessionKeyValue(of: session) { skippedValues.insert(value) }
                            break organizationsLoop
                        case .expiredLocally:
                            break organizationsLoop
                        case .forbidden:
                            // This Chrome sign-in lacks billing access for this org; another profile might have it.
                            continue
                        case .problem:
                            hadTransientFailure = true
                            continue
                        case .body(let body):
                            do { baseReading = try ClaudeConsole.credits(from: body, now: clock()) }
                            catch {
                                hadTransientFailure = true
                                continue
                            }
                        }

                        guard storedGeneration(of: organization.id) == target.generation else {
                            remainingByID.removeValue(forKey: organization.id)
                            continue
                        }
                        retryAfter[organization.id] = nil

                        let remainingBudget = deadline.timeIntervalSince(clock())
                        let reading: ClaudeConsole.Credits
                        if remainingBudget > 1 {
                            reading = await supplementPromotionalGrant(
                                baseReading, organization: organization.id, with: &session,
                                limit: min(Self.pressRequestLimit, remainingBudget),
                                account: organization.id, generation: target.generation
                            )
                        } else {
                            reading = baseReading
                        }
                        guard storedGeneration(of: organization.id) == target.generation else {
                            remainingByID.removeValue(forKey: organization.id)
                            continue
                        }

                        let currentEmail = list().first(where: { $0.id == organization.id })?.email ?? target.account.email
                        if currentEmail == nil, !askedForEmail {
                            let labelBudget = deadline.timeIntervalSince(clock())
                            if labelBudget > 1 {
                                askedForEmail = true
                                sessionEmail = await label(with: &session, limit: min(Self.pressRequestLimit, labelBudget),
                                                           account: organization.id, generation: target.generation)
                                guard storedGeneration(of: organization.id) == target.generation else {
                                    remainingByID.removeValue(forKey: organization.id)
                                    continue
                                }
                            }
                        }

                        // Persist to Keychain non-interactively before updating preferences, with no `await` in between
                        // so a concurrent removal or ABA re-add can never leave an orphaned or stale Keychain item behind.
                        do {
                            try secrets.updateSilently(try JSONEncoder().encode(session),
                                                       account: Self.secretName(organization.id),
                                                       label: "MyUsage Claude Console session")
                            pendingRotatedSessions.removeValue(forKey: organization.id)
                        } catch VaultError.locked {
                            // Preserve the locked Keychain item untouched and surface `.keychainLocked` cleanly.
                            hadTransientFailure = true
                            remainingByID.removeValue(forKey: organization.id)
                            update { accounts in
                                guard let index = accounts.firstIndex(where: { $0.id == organization.id }) else { return }
                                accounts[index].problem = .keychainLocked
                            }
                            if let position = list().firstIndex(where: { $0.id == organization.id }) {
                                events.append(ProviderEvent(account: position + 1,
                                                            code: QuotaProblem.keychainLocked.logCode,
                                                            detail: QuotaProblem.keychainLocked.logDetail))
                            }
                            await progress(current())
                            continue
                        } catch VaultError.failed(code: "keychain:missing") {
                            // Remove from remainingByID so later Chrome profiles do not re-fetch or emit duplicate events.
                            remainingByID.removeValue(forKey: organization.id)
                            missingKeychainGenerations[organization.id] = target.generation
                            update { accounts in
                                guard let index = accounts.firstIndex(where: { $0.id == organization.id }) else { return }
                                accounts[index].problem = .signInEnded
                            }
                            if let position = list().firstIndex(where: { $0.id == organization.id }) {
                                events.append(ProviderEvent(account: position + 1, code: .unexpected,
                                                            detail: "error=keychain:missing"))
                            }
                            await progress(current())
                            continue
                        } catch {
                            hadTransientFailure = true
                            remainingByID.removeValue(forKey: organization.id)
                            update { accounts in
                                guard let index = accounts.firstIndex(where: { $0.id == organization.id }) else { return }
                                accounts[index].problem = .signInEnded
                            }
                            if let position = list().firstIndex(where: { $0.id == organization.id }) {
                                events.append(ProviderEvent(account: position + 1, code: .unexpected,
                                                            detail: "error=\(storeErrorCode(error))"))
                            }
                            await progress(current())
                            continue
                        }

                        let latestAccount = list().first(where: { $0.id == organization.id }) ?? target.account
                        let resolvedEmail = currentEmail ?? sessionEmail
                        let title = resolvedEmail ?? organization.name ?? latestAccount.name ?? ClaudeConsole.text.name
                        let card = ClaudeConsole.card(id: organization.id, title: title, credits: reading, now: clock())
                        update { accounts in
                            guard let index = accounts.firstIndex(where: { $0.id == organization.id }) else { return }
                            accounts[index].name = organization.name ?? accounts[index].name
                            accounts[index].email = resolvedEmail ?? accounts[index].email
                            accounts[index].card = card
                            accounts[index].problem = nil
                        }
                        remainingByID.removeValue(forKey: organization.id)
                        if let position = list().firstIndex(where: { $0.id == organization.id }) {
                            events.append(ProviderEvent(account: position + 1, code: .ready, detail: nil))
                        }
                        await progress(current())
                    }
                }
            }

            // Re-filter in case an account was removed or re-added during a progress hop.
            remainingByID = remainingByID.filter { storedGeneration(of: $0.key) == $0.value.generation }
            let stillMissingIDs = missingKeychainGenerations.filter { storedGeneration(of: $0.key) == $0.value }.keys
            let idleIDs = Set(remainingByID.keys).union(stillMissingIDs)
            if idleIDs.isEmpty {
                recoveryIdle = nil
            } else if (chromeReadSucceeded || deterministicUnsupportedEncryption), !hadTransientFailure, let stampBeforeRead {
                recoveryIdle = (stamp: stampBeforeRead, accounts: idleIDs)
            } else {
                recoveryIdle = nil
            }
        }

        // Any account still unrecovered stays marked `.signInEnded` and logs one `sign_in_expired` event.
        var wroteProblem = false
        for item in expired where remainingByID[item.account.id] != nil {
            guard storedGeneration(of: item.account.id) == item.generation,
                  let position = list().firstIndex(where: { $0.id == item.account.id }) else { continue }
            update { accounts in
                guard let index = accounts.firstIndex(where: { $0.id == item.account.id }) else { return }
                accounts[index].problem = .signInEnded
            }
            events.append(ProviderEvent(account: position + 1, code: .signInExpired, detail: nil))
            wroteProblem = true
        }
        if wroteProblem { await progress(current()) }
        return events
    }

    func remove(_ id: String) async -> RemovalOutcome {
        // The sign-in goes first: an account whose sign-in the Keychain keeps stays listed, so that Remove is
        // still offered for it. Nothing runs between the two steps, so a request that is still on its way finds
        // either both or neither.
        do {
            try secrets.delete(Self.secretName(id))
        } catch {
            let position = list().firstIndex { $0.id == id }.map { $0 + 1 }
            return RemovalOutcome(snapshot: current(),
                                  kept: ProviderEvent(account: position, code: .unexpected,
                                                      detail: "error=\(storeErrorCode(error))"))
        }
        update { $0.removeAll { $0.id == id } }
        clearGeneration(for: id)
        retryAfter[id] = nil
        isolatedPartialStreak = nil
        removedSinceLastPress.insert(id)
        if var idle = recoveryIdle {
            idle.accounts.remove(id)
            recoveryIdle = idle.accounts.isEmpty ? nil : idle
        }
        return RemovalOutcome(snapshot: current())
    }

    /// Puts the accounts that keep the same sign-in into one group, in the order of the list.
    ///
    /// Called by ``refresh(_:now:progress:)``, which reads the accounts of a group one after another. An account whose
    /// Keychain item cannot be read or understood forms a group of its own, and its read says why.
    ///
    /// - Returns: The groups, none of them empty, in the order of their first account.
    /// Normalized `(name, value)` pairs for comparing whether two stored sessions carry the same cookies, ignoring
    /// `expires` drift across orgs that refreshed at different times or skipped minor expiry bumps.
    private static func cookiePairs(of session: SiteCookieSession) -> [(String, String)] {
        session.cookies.map { ($0.name, $0.value) }.sorted { ($0.0, $0.1) < ($1.0, $1.1) }
    }

    private static func sameCookieValues(_ lhs: SiteCookieSession, _ rhs: SiteCookieSession) -> Bool {
        let left = cookiePairs(of: lhs), right = cookiePairs(of: rhs)
        guard left.count == right.count else { return false }
        return zip(left, right).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
    }

    private func signInGroups(_ accounts: [StoredAccount]) -> [[StoredAccount]] {
        var groups: [(sessions: [SiteCookieSession], accounts: [(account: StoredAccount, hasPending: Bool)])] = []
        for account in accounts {
            let storedSession = (try? secrets.load(Self.secretName(account.id))).flatMap { data in
                try? JSONDecoder().decode(SiteCookieSession.self, from: data)
            }
            let activePending: PendingRotation? = {
                guard let gen = storedGeneration(of: account.id),
                      let pending = pendingRotatedSessions[account.id],
                      pending.generation == gen else { return nil }
                // Ignore stale pending entries when Keychain already holds an unrelated external credential.
                if let storedSession,
                   !Self.sameCookieValues(storedSession, pending.replacing),
                   !Self.sameCookieValues(storedSession, pending.renewed) {
                    return nil
                }
                return pending
            }()
            var keys: [SiteCookieSession] = []
            if let activePending {
                keys.append(activePending.replacing)
                keys.append(activePending.renewed)
            }
            if let storedSession {
                keys.append(storedSession)
            }
            let entry = (account: account, hasPending: activePending != nil)
            guard !keys.isEmpty else {
                groups.append(([], [entry]))
                continue
            }
            // Merge every group whose sessions intersect `keys` so pending rotations and siblings stay serialized.
            let matchingIndices = groups.indices.filter { index in
                groups[index].sessions.contains { existing in
                    keys.contains { Self.sameCookieValues(existing, $0) }
                }
            }
            if let primary = matchingIndices.first {
                groups[primary].sessions.append(contentsOf: keys)
                groups[primary].accounts.append(entry)
                for other in matchingIndices.dropFirst().reversed() {
                    groups[primary].sessions.append(contentsOf: groups[other].sessions)
                    groups[primary].accounts.append(contentsOf: groups[other].accounts)
                    groups.remove(at: other)
                }
            } else {
                groups.append((keys, [entry]))
            }
        }
        // Run accounts carrying a pending rotation first in each chain so sibling orgs inherit the persisted cookie.
        return groups.map { group in
            let pendingFirst = group.accounts.filter(\.hasPending).map(\.account)
            let others = group.accounts.filter { !$0.hasPending }.map(\.account)
            return pendingFirst + others
        }
    }

    // MARK: One account

    private enum Reading {
        case card(QuotaCard, email: String?)
        /// Stored Keychain item is missing (`load == nil`), so non-interactive `updateSilently` cannot recover it.
        case missingSecret
        /// Stored sign-in is corrupted, expired locally, or rejected by the Console.
        /// `rejectedCookieValues` holds only `sessionKey` values rejected by the server (never local-only expiry).
        case signInEnded(rejectedCookieValues: Set<String>)
        case problem(QuotaProblem)
    }

    /// Reads one stored account with its stored sign-in.
    ///
    /// - Returns: The reading, or `nil` when the owner removed or replaced the account while a request was on its way.
    private func read(_ account: StoredAccount, generation: UInt64) async -> Reading? {
        guard storedGeneration(of: account.id) == generation else { return nil }
        let stored: Data?
        do { stored = try secrets.load(Self.secretName(account.id)) }
        // Only Add Account stores the sign-in anew; Refresh cannot get past a Keychain that would have to ask.
        catch VaultError.locked { return .problem(.keychainLocked) }
        catch { return .problem(.unexpected(code: storeErrorCode(error))) }
        // A missing Keychain item cannot be created by non-interactive updateSilently; surface signInEnded directly.
        guard let stored else {
            pendingRotatedSessions.removeValue(forKey: account.id)
            return .missingSecret
        }
        // Retry persisting any rotated Set-Cookie retained after a prior transient Keychain write refusal ONLY when
        // Keychain still holds `pending.replacing` (never overwriting a newer credential written by another instance).
        var decodedSession = try? JSONDecoder().decode(SiteCookieSession.self, from: stored)
        if let pending = pendingRotatedSessions[account.id] {
            if pending.generation == generation,
               let currentStored = decodedSession,
               Self.sameCookieValues(currentStored, pending.replacing) {
                if let data = try? JSONEncoder().encode(pending.renewed),
                   (try? secrets.updateSilently(data, account: Self.secretName(account.id),
                                                label: "MyUsage Claude Console session")) != nil {
                    pendingRotatedSessions.removeValue(forKey: account.id)
                    // Propagate the persisted rotation to any still-stored sibling orgs whose Keychain locked earlier.
                    keep(pending.renewed, replacing: pending.replacing, excluding: account.id)
                }
                decodedSession = pending.renewed
            } else {
                pendingRotatedSessions.removeValue(forKey: account.id)
            }
        }
        // An item that cannot be understood or holds only expired cookies is a sign-in that ended.
        guard var session = decodedSession,
              session.header(now: clock(), requiring: ClaudeConsole.sessionCookieName) != nil else {
            return .signInEnded(rejectedCookieValues: [])
        }
        let initialValue = Self.sessionKeyValue(of: session)
        let agent = userAgent
        switch await get({ ClaudeConsole.creditsRequest(organization: account.id, cookie: $0, userAgent: agent) },
                         with: &session, limit: Self.requestLimit, account: account.id, generation: generation,
                         fromStoredAccount: true) {
        case .expiredLocally:
            return .signInEnded(rejectedCookieValues: [])
        case .rejected:
            return .signInEnded(rejectedCookieValues: Set([initialValue, Self.sessionKeyValue(of: session)].compactMap { $0 }))
        case .problem(let problem):
            return .problem(problem)
        case .forbidden:
            // A 403 that names no ended session can mean an ended sign-in or a sign-in without billing access;
            // the list tells them apart.
            guard storedGeneration(of: account.id) == generation else { return nil }
            switch await get({ ClaudeConsole.organizationsRequest(cookie: $0, userAgent: agent) }, with: &session,
                             limit: Self.requestLimit, account: account.id, generation: generation,
                             fromStoredAccount: true) {
            case .body: return .problem(.accessDenied)
            case .expiredLocally: return .signInEnded(rejectedCookieValues: [])
            case .rejected, .forbidden:
                return .signInEnded(rejectedCookieValues: Set([initialValue, Self.sessionKeyValue(of: session)].compactMap { $0 }))
            case .problem(let problem): return .problem(problem)
            }
        case .body(let body):
            let baseReading: ClaudeConsole.Credits
            do { baseReading = try ClaudeConsole.credits(from: body, now: clock()) }
            catch { return .problem(.formatChanged(rule: Self.rule(of: error))) }
            guard storedGeneration(of: account.id) == generation else { return nil }
            retryAfter[account.id] = nil
            let reading = await supplementPromotionalGrant(baseReading, organization: account.id, with: &session,
                                                           limit: Self.requestLimit,
                                                           account: account.id, generation: generation,
                                                           fromStoredAccount: true)
            guard storedGeneration(of: account.id) == generation else { return nil }
            // The label is asked for until it is known.
            let email = account.email == nil
                ? await label(with: &session, limit: Self.requestLimit, account: account.id, generation: generation,
                              fromStoredAccount: true)
                : nil
            guard storedGeneration(of: account.id) == generation else { return nil }
            let title = email ?? account.email ?? account.name ?? ClaudeConsole.text.name
            return .card(ClaudeConsole.card(id: account.id, title: title, credits: reading, now: clock()), email: email)
        }
    }

    /// Returns the raw `sessionKey` cookie value stored in `session`, for in-memory deduplication only (never logged).
    private static func sessionKeyValue(of session: SiteCookieSession) -> String? {
        session.cookies.first(where: { $0.name == ClaudeConsole.sessionCookieName })?.value
    }

    /// Queries `invoices?limit=25&include_free_credits=true` on a best-effort basis when `prepaid/credits` reports no
    /// active promotional tranche, recovering a depleted current-cycle subscription grant such as `API credit (Ultra)`.
    private func supplementPromotionalGrant(_ reading: ClaudeConsole.Credits, organization: String,
                                            with session: inout SiteCookieSession,
                                            limit: TimeInterval,
                                            account: String? = nil,
                                            generation: UInt64? = nil,
                                            fromStoredAccount: Bool = false) async -> ClaudeConsole.Credits {
        guard !reading.hasLivePromotionalTranche else { return reading }
        let agent = userAgent
        guard case .body(let body) = await get(
            { ClaudeConsole.invoicesRequest(organization: organization, cookie: $0, userAgent: agent) },
            with: &session, limit: limit, account: account, generation: generation,
            fromStoredAccount: fromStoredAccount),
              let grant = ClaudeConsole.depletedPromotionalGrant(
                  fromInvoices: body, currency: reading.currency, now: clock()) else {
            return reading
        }
        return reading.addingPromotionalGrant(grant)
    }

    /// Asks who the sign-in belongs to. Any failure gives no label and changes nothing else.
    private func label(with session: inout SiteCookieSession, limit: TimeInterval,
                       account: String? = nil, generation: UInt64? = nil,
                       fromStoredAccount: Bool = false) async -> String? {
        let agent = userAgent
        guard case .body(let body) = await get({ ClaudeConsole.bootstrapRequest(cookie: $0, userAgent: agent) },
                                               with: &session, limit: limit,
                                               account: account, generation: generation,
                                               recordRetryAfter: false,
                                               fromStoredAccount: fromStoredAccount) else { return nil }
        return ClaudeConsole.email(fromBootstrap: body)
    }

    // MARK: Requests

    private enum Fetch {
        case body(Data)
        /// 401, or a 403 that names an ended session: the server rejected the sign-in.
        case rejected
        /// The cookie expired before the request was sent.
        case expiredLocally
        /// Any other 403 of the Console's own: rejected for the list, possibly "no billing access" for credits.
        case forbidden
        case problem(QuotaProblem)
    }

    /// Sends one request with a sign-in and sorts its reply.
    ///
    /// - Parameters:
    ///   - request: Builds the request for the sign-in's `Cookie` header.
    ///   - session: The sign-in sent. A cookie the reply renews replaces it in place, and in the Keychain item of
    ///     every account that keeps this sign-in (only when `generation`, if supplied, still matches).
    ///   - limit: The longest the request may take.
    ///   - account: The account a 429 wait belongs to, when the request reads a stored account.
    ///   - generation: Monotonic generation token of `account`; when mismatched, rotated cookies and 429 cooldowns
    ///     from this stale request are discarded.
    ///   - recordRetryAfter: Whether a 429 should set `retryAfter[account]` (disabled for optional `/api/bootstrap`).
    ///   - fromStoredAccount: `true` only when `session` was loaded from `account`'s own stored credential (never an
    ///     unstored Chrome session during `recoverExpiredAccounts`), so a mid-request Keychain lock can still retain
    ///     the rotated credential for `account`.
    private func get(_ request: (String) -> URLRequest, with session: inout SiteCookieSession, limit: TimeInterval,
                     account: String? = nil, generation: UInt64? = nil,
                     recordRetryAfter: Bool = true,
                     fromStoredAccount: Bool = false) async -> Fetch {
        // A sign-in whose cookie expired meanwhile is not sent.
        guard let cookie = session.header(now: clock(), requiring: ClaudeConsole.sessionCookieName) else {
            return .expiredLocally
        }
        let reply: HTTPReply
        do { reply = try await transport.send(request(cookie), timeout: limit) }
        catch { return .problem(.offline) }
        let stillCurrent = account.flatMap { id in
            generation.map { storedGeneration(of: id) == $0 }
        } ?? true
        let renewed = session.renewed(by: reply.cookies, now: clock())
        if renewed != session {
            // Always propagate rotated cookies to still-stored sibling organizations sharing `old`, while excluding
            // `account` itself when `!stillCurrent` so a removed-and-readded generation is never overwritten.
            keep(
                renewed,
                replacing: session,
                excluding: stillCurrent ? nil : account,
                originatingAccount: (stillCurrent && fromStoredAccount) ? account : nil
            )
            session = renewed
        }
        // A bot-challenge page says nothing about the sign-in, whatever its status.
        if reply.isBotChallenge { return .problem(.unavailable(status: "challenge")) }
        switch reply.status {
        case 200: return .body(reply.body)
        case 401: return .rejected
        case 403:
            // The Console words its own refusal as JSON. Any other 403 comes from the network in front of it
            // and says nothing about the sign-in.
            guard ClaudeConsole.isRefusal(reply.body) else { return .problem(.unavailable(status: "403")) }
            // A refusal that names an ended session rejects the sign-in, as a 401 does. Any other one may be
            // missing billing access, which only a second request can tell.
            return ClaudeConsole.namesEndedSession(reply.body) ? .rejected : .forbidden
        case 429:
            if let account, stillCurrent, recordRetryAfter {
                retryAfter[account] = CodeRabbitSession.retryDate(reply.header("Retry-After"), now: clock())
            }
            return .problem(.unavailable(status: "429"))
        default: return .problem(.unavailable(status: "\(reply.status)"))
        }
    }

    /// Keeps a cookie the Console renewed: every listed account whose stored sign-in is `old` gets `renewed`.
    ///
    /// One sign-in can be stored for several organizations, and all of them follow, so that none keeps a cookie the
    /// Console may stop accepting. An account removed meanwhile is not listed any more, so nothing is written back
    /// for it. Uses non-interactive ``SecretStore/updateSilently(_:account:label:)`` so a locked Keychain never
    /// triggers a background prompt or loses its item; if Keychain locks mid-request or refuses an update transiently,
    /// retains `renewed` in memory bound to `(generation, replacing)` without allowing stale Keychain bytes to clobber
    /// a newer pending rotation.
    private func keep(_ renewed: SiteCookieSession, replacing old: SiteCookieSession,
                      excluding excludedID: String? = nil, originatingAccount: String? = nil) {
        guard let data = try? JSONEncoder().encode(renewed) else { return }
        for account in list() where account.id != excludedID {
            guard let generation = storedGeneration(of: account.id) else { continue }
            let name = Self.secretName(account.id)
            let originOld: SiteCookieSession
            if let pending = pendingRotatedSessions[account.id], pending.generation == generation {
                // Sole predecessor rule: once a pending rotation exists for this generation, never fall back to
                // stale Keychain bytes or allow an older pre-rotation reply to displace the newer pending cookie.
                guard Self.sameCookieValues(pending.renewed, old) else { continue }
                // Verify the actual stored Keychain session before writing so an externally updated credential is
                // never overwritten while retaining the renewal in memory if Keychain is still locked.
                do {
                    guard let stored = try secrets.load(name),
                          let decoded = try? JSONDecoder().decode(SiteCookieSession.self, from: stored) else {
                        pendingRotatedSessions.removeValue(forKey: account.id)
                        continue
                    }
                    if Self.sameCookieValues(decoded, pending.replacing) {
                        originOld = pending.replacing
                    } else if Self.sameCookieValues(decoded, pending.renewed) {
                        originOld = pending.renewed
                    } else {
                        pendingRotatedSessions.removeValue(forKey: account.id)
                        continue
                    }
                } catch VaultError.locked {
                    pendingRotatedSessions[account.id] = PendingRotation(
                        generation: generation,
                        replacing: pending.replacing,
                        renewed: renewed
                    )
                    continue
                } catch {
                    pendingRotatedSessions[account.id] = PendingRotation(
                        generation: generation,
                        replacing: pending.replacing,
                        renewed: renewed
                    )
                    continue
                }
            } else {
                do {
                    guard let stored = try secrets.load(name),
                          let decoded = try? JSONDecoder().decode(SiteCookieSession.self, from: stored),
                          Self.sameCookieValues(decoded, old) else { continue }
                    originOld = decoded
                } catch VaultError.locked {
                    // Keychain locked while `originatingAccount`'s request was in flight: retain `renewed` without
                    // touching unrelated accounts so unlocking on the next refresh persists the rotated cookie.
                    guard account.id == originatingAccount else { continue }
                    pendingRotatedSessions[account.id] = PendingRotation(
                        generation: generation,
                        replacing: old,
                        renewed: renewed
                    )
                    continue
                } catch {
                    continue
                }
            }
            do {
                try secrets.updateSilently(data, account: name, label: "MyUsage Claude Console session")
                pendingRotatedSessions.removeValue(forKey: account.id)
            } catch {
                pendingRotatedSessions[account.id] = PendingRotation(
                    generation: generation,
                    replacing: originOld,
                    renewed: renewed
                )
            }
        }
    }

    // MARK: The stored list

    /// One entry of the stored list, decoded on its own: the account, or `nil` when this build cannot read it.
    private struct StoredEntry: Decodable {
        let account: StoredAccount?

        init(from decoder: Decoder) throws {
            account = try? StoredAccount(from: decoder)
        }
    }

    /// The accounts of the stored list that this build can read, in the stored order.
    private func list() -> [StoredAccount] { storedList().accounts }

    /// The stored list, read one account at a time.
    ///
    /// An entry this build cannot read, such as one that a later version wrote with a kind of card or problem
    /// this build does not know, leaves out only itself. It comes back as JSON, so that ``update(_:)`` keeps it
    /// for the version that wrote it.
    ///
    /// - Returns: The accounts this build reads, and the entries it cannot read.
    private func storedList() -> (accounts: [StoredAccount], unreadable: [Any]) {
        guard let data = defaults.data(forKey: Self.listKey),
              let entries = try? JSONDecoder().decode([StoredEntry].self, from: data) else { return ([], []) }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [Any] ?? []
        var accounts: [StoredAccount] = []
        var unreadable: [Any] = []
        for (index, entry) in entries.enumerated() {
            if let account = entry.account {
                accounts.append(account)
            } else if json.indices.contains(index) {
                unreadable.append(json[index])
            }
        }
        return (accounts, unreadable)
    }

    /// Whether the account is still listed. A read checks it before each further request, so that a removed
    /// account's sign-in is not sent again.
    private func isStored(_ id: String) -> Bool { list().contains { $0.id == id } }

    /// Whether an isolated Chrome launch is useful: at least one account is stored, AND either an account slot is
    /// still open (`< ProviderLimits.accounts`) or an existing stored account needs repair.
    private var canAddOrRepairAccount: Bool {
        let accounts = list()
        guard !accounts.isEmpty else { return false }
        return accounts.count < ProviderLimits.accounts
            || accounts.contains(where: { $0.problem != nil || $0.card == nil })
    }

    /// Returns the monotonic generation token for a currently stored account (seeding one for legacy defaults entries),
    /// or `nil` when `id` is not stored.
    private func storedGeneration(of id: String) -> UInt64? {
        guard isStored(id) else {
            accountGenerations.removeValue(forKey: id)
            pendingRotatedSessions.removeValue(forKey: id)
            return nil
        }
        if let existing = accountGenerations[id] { return existing }
        let assigned = nextGeneration
        nextGeneration &+= 1
        accountGenerations[id] = assigned
        return assigned
    }

    @discardableResult
    private func bumpGeneration(for id: String) -> UInt64 {
        let assigned = nextGeneration
        nextGeneration &+= 1
        accountGenerations[id] = assigned
        pendingRotatedSessions.removeValue(forKey: id)
        return assigned
    }

    private func clearGeneration(for id: String) {
        accountGenerations.removeValue(forKey: id)
        pendingRotatedSessions.removeValue(forKey: id)
    }

    /// Changes the stored list in one step, so that nothing can run between its read and its write.
    ///
    /// The entries this build cannot read are written back after its own accounts, as they were, except one whose
    /// id this build now keeps an account under: that account takes its place.
    private func update(_ change: (inout [StoredAccount]) -> Void) {
        let stored = storedList()
        var accounts = stored.accounts
        change(&accounts)
        let ids = Set(accounts.map(\.id))
        let kept = stored.unreadable.filter { entry in
            guard let id = (entry as? [String: Any])?["id"] as? String else { return true }
            return !ids.contains(id)
        }
        if accounts.isEmpty, kept.isEmpty {
            defaults.removeObject(forKey: Self.listKey)
            return
        }
        // Each entry is written as JSON of its own and the list is joined around them: an entry this build cannot
        // read has no StoredAccount to be encoded from.
        guard let ours = try? accounts.map({ try JSONEncoder().encode($0) }),
              let theirs = try? kept.map({ try JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) })
        else { return }
        defaults.set(Data("[".utf8) + Data((ours + theirs).joined(separator: Data(",".utf8))) + Data("]".utf8),
                     forKey: Self.listKey)
    }

    /// The cards and problems as the section shows them.
    ///
    /// Two cards with one title are told apart by a line under the title: the name of each organization, and a
    /// part of its id where the name is missing, repeats the title or is shared by another card of the group.
    private func current() -> ProviderSnapshot {
        let accounts = list()
        var cards = accounts.compactMap(\.card)
        let names = Dictionary(accounts.map { ($0.id, $0.name ?? "") }, uniquingKeysWith: { first, _ in first })
        for (title, group) in Dictionary(grouping: cards.indices, by: { cards[$0].title }) where group.count > 1 {
            let groupNames = group.map { names[cards[$0].id] ?? "" }
            for (position, index) in group.enumerated() {
                let name = groupNames[position]
                let id = String(cards[index].id.prefix(4))
                if name.isEmpty || name == title {
                    // A missing name, or one that repeats the title, says nothing: the id stands alone.
                    cards[index].subtitle = id
                } else if groupNames.filter({ $0 == name }).count > 1 {
                    // A name that another card of the group shares stays, and the id tells the two apart.
                    cards[index].subtitle = "\(name) · \(id)"
                } else {
                    cards[index].subtitle = name
                }
            }
        }
        var problems: [String: QuotaProblem] = [:]
        for account in accounts { problems[account.id] = account.problem }
        return ProviderSnapshot(cards: cards, problems: problems, connected: !accounts.isEmpty)
    }

    // MARK: Results

    /// A press that ended before any account was settled.
    private func ended(_ result: ConnectResult) -> ProviderOutcome {
        ProviderOutcome(snapshot: current(), events: [result.event], result: result)
    }

    /// The name of the validation rule behind a decoding failure.
    private static func rule(of error: Error) -> String {
        ((error as? ClaudeConsole.FormatError)?.rule ?? .consoleCredits).rawValue
    }
}
