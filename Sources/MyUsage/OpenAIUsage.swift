import Foundation

/// Builds OpenAI Platform dashboard billing requests and converts responses into a ``QuotaCard``.
///
/// Holds no mutable state: ``OpenAIAccounts`` calls the request builders, sends them via ``HTTPTransport``, and passes
/// each response body to the matching decoder. Decoders throw ``FormatError`` naming a ``ProviderRule`` on schema
/// drift and never leak response text.
enum OpenAIUsage {
    /// API host serving OpenAI Platform dashboard onboarding and billing endpoints.
    static let host = "api.openai.com"
    /// Origin under which Chrome persists `oai-auth:onboard` in Local Storage.
    static let origin = "https://platform.openai.com"
    /// Local Storage key holding the OpenAI Platform OAuth JSON payload (`accessToken`).
    static let storageKey = "oai-auth:onboard"
    /// Billing overview URL on OpenAI Platform where the owner signs in and inspects balances.
    static let billingURL = URL(string: "https://platform.openai.com/settings/organization/billing/overview")!
    /// Allow-listed transport rules: `POST` for session exchange and `GET` for read-only billing queries.
    static let rules = [URLSessionTransport.Rule(host: host, methods: ["GET", "POST"])]
    /// Maximum active credit grant gauges displayed before folding remaining grants into "More grants".
    static let grantRows = 6
    /// Upper bound in cents (`9 × 10¹⁵`) preventing overflow when converting, summing, or negating amounts.
    static let amountBound = 9_000_000_000_000_000

    /// User-facing strings, URLs, and accent color for the OpenAI popover section.
    static let text = ProviderText(
        name: "OpenAI",
        logName: "openai",
        subtitle: "API credit",
        button: "Add Account",
        invitation: "MyUsage can show the API credit of your OpenAI organizations. It reads your OpenAI Platform sign-in from Google Chrome when you press Add Account.",
        addHint: "Press Add Account to sign in to another account in a separate Chrome window without signing out of existing ones.",
        signInTitle: "Sign In to OpenAI",
        signInURL: billingURL,
        removeTitle: { "Remove OpenAI (\($0))" },
        removalFailed: "MyUsage couldn’t delete this account’s sign-in from the Keychain, so the account stays. Choose Remove again, and allow it if macOS asks.",
        dashboardTitle: "Open OpenAI Billing",
        dashboardURL: billingURL,
        accent: .mint
    )

    /// OpenAI-specific error captions guiding multi-account users to reconnect without signing out of Chrome.
    static func caption(for problem: QuotaProblem, button: String, pressed: Bool) -> String? {
        switch problem {
        case .signInEnded:
            return "Sign-in ended (signing out on platform.openai.com ends that session). Press \(button) to sign in again in a separate Chrome window."
        default:
            return nil
        }
    }

    // MARK: Models

    /// Stored OpenAI dashboard session token (`sess-...`) kept exclusively in ``SecretStore``.
    ///
    /// Redacts itself in all string representations so a bearer token never leaks into logs or error output.
    struct Session: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
        let sensitiveID: String

        var description: String { "OpenAISession(<redacted>)" }
        var debugDescription: String { description }
    }

    /// One OpenAI organization returned by `POST /v1/dashboard/onboarding/login`.
    struct Organization: Equatable, Sendable {
        let id: String
        let title: String?
        let isDefault: Bool
    }

    /// Validated payload of `POST /v1/dashboard/onboarding/login`.
    struct LoginResult: Equatable, Sendable {
        let session: Session
        let email: String?
        let organizations: [Organization]
    }

    /// One active credit grant with positive remaining balance from `GET /v1/dashboard/billing/credit_grants`.
    struct Grant: Equatable, Sendable {
        let id: String
        let label: String
        let grantAmountCents: Int
        let remainingCents: Int
        let usedPercent: Double
        let effectiveAt: Date?
        let expiresAt: Date?
        let promotional: Bool
    }

    /// Validated reading of `GET /v1/dashboard/billing/credit_grants`.
    struct Credits: Equatable, Sendable {
        /// Net available balance in USD cents; negative when the organization carries an unpaid balance.
        let totalAvailableCents: Int
        /// Active grants with remaining credit > 0.
        let grants: [Grant]
    }

    /// Best-effort badge metadata from `GET /v1/dashboard/billing/subscription`.
    struct Subscription: Equatable, Sendable {
        let badge: String?
    }

    /// Validation failure thrown when an OpenAI response breaks a documented ``ProviderRule``.
    struct FormatError: Error, Equatable {
        let rule: ProviderRule
    }

    // MARK: Requests

    /// Builds `POST /v1/dashboard/onboarding/login` (`{"app":"api"}`) to exchange a Chrome OAuth `accessToken` for
    /// an independent `sess-...` session token without touching Chrome's `refreshToken`.
    static func loginRequest(accessToken: String, userAgent: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://\(host)/v1/dashboard/onboarding/login")!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{\"app\":\"api\"}".utf8)
        return request
    }

    /// Builds `GET /v1/dashboard/billing/credit_grants` scoped to `organization` via `OpenAI-Organization`.
    static func creditGrantsRequest(session: Session, organization: String, userAgent: String) -> URLRequest {
        billingRequest(path: "/v1/dashboard/billing/credit_grants", session: session,
                       organization: organization, userAgent: userAgent)
    }

    /// Builds `GET /v1/dashboard/billing/subscription` scoped to `organization` for best-effort tier/plan badge lookup.
    static func subscriptionRequest(session: Session, organization: String, userAgent: String) -> URLRequest {
        billingRequest(path: "/v1/dashboard/billing/subscription", session: session,
                       organization: organization, userAgent: userAgent)
    }

    private static func billingRequest(
        path: String,
        session: Session,
        organization: String,
        userAgent: String
    ) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://\(host)\(path)")!)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("Bearer \(session.sensitiveID)", forHTTPHeaderField: "Authorization")
        request.setValue(organization, forHTTPHeaderField: "OpenAI-Organization")
        return request
    }

    // MARK: Decoders

    /// Validates and decodes `POST /v1/dashboard/onboarding/login`.
    ///
    /// Requires a whitespace-free `sess-...` session token and a valid `user.orgs.data` array whose organization IDs
    /// match `^[A-Za-z0-9_-]{4,128}$`.
    ///
    /// - Throws: ``FormatError`` with ``ProviderRule/openaiLogin`` on schema mismatch.
    static func login(from body: Data) throws -> LoginResult {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let user = root["user"] as? [String: Any],
              let sessionObject = user["session"] as? [String: Any],
              let sensitiveID = sessionObject["sensitive_id"] as? String,
              sensitiveID.hasPrefix("sess-"),
              sensitiveID.count > "sess-".count,
              sensitiveID.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let orgsContainer = user["orgs"] as? [String: Any],
              let orgList = orgsContainer["data"] as? [Any] else {
            throw FormatError(rule: .openaiLogin)
        }

        let email: String?
        if let rawEmail = text(user["email"]), rawEmail.contains("@"), rawEmail.count <= 254 {
            email = rawEmail
        } else {
            email = nil
        }

        var organizations: [Organization] = []
        var seenIDs: Set<String> = []
        for entry in orgList {
            guard let item = entry as? [String: Any],
                  let id = item["id"] as? String,
                  id.range(of: #"^[A-Za-z0-9_-]{4,128}$"#, options: .regularExpression) != nil else {
                throw FormatError(rule: .openaiLogin)
            }
            guard seenIDs.insert(id).inserted else { continue }
            let title = text(item["title"])
            let isDefault = (item["is_default"] as? Bool) ?? false
            organizations.append(Organization(id: id, title: title, isDefault: isDefault))
        }
        return LoginResult(session: Session(sensitiveID: sensitiveID), email: email, organizations: organizations)
    }

    /// Validates and decodes `GET /v1/dashboard/billing/credit_grants` into bounded cent values and active grants.
    ///
    /// Accepts `grants` as `null`, omitted, or `{"data": []}` (or `{"data": null}`), rendering a balance-only card
    /// from `total_available`. Rejects non-finite or out-of-range dollar floats before converting to `Int`.
    ///
    /// - Parameters:
    ///   - body: Raw JSON response body from `credit_grants`.
    ///   - now: Current timestamp used to filter scheduled, not-yet-effective, and expired grants.
    /// - Throws: ``FormatError`` with ``ProviderRule/openaiCredits`` or ``ProviderRule/openaiGrantAmount``.
    static func credits(from body: Data, now: Date) throws -> Credits {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw FormatError(rule: .openaiCredits)
        }
        let totalAvailable = try boundedDollars(object["total_available"], rule: .openaiCredits)

        let rawGrantEntries: [Any]
        if let grantsField = object["grants"], !(grantsField is NSNull) {
            guard let grantsObject = grantsField as? [String: Any] else {
                throw FormatError(rule: .openaiCredits)
            }
            if let dataField = grantsObject["data"], !(dataField is NSNull) {
                guard let list = dataField as? [Any] else {
                    throw FormatError(rule: .openaiCredits)
                }
                rawGrantEntries = list
            } else {
                rawGrantEntries = []
            }
        } else {
            rawGrantEntries = []
        }

        var activeGrants: [Grant] = []
        var cumulativeRemainingCents = 0
        for entry in rawGrantEntries {
            guard let item = entry as? [String: Any] else {
                throw FormatError(rule: .openaiCredits)
            }
            let granted = try boundedDollars(item["grant_amount"], rule: .openaiGrantAmount)
            let used = try boundedDollars(item["used_amount"], rule: .openaiGrantAmount)
            guard granted.cents >= 0, used.cents >= 0 else {
                throw FormatError(rule: .openaiGrantAmount)
            }

            // Skip zero-amount stubs (avoiding 0/0 NaN), scheduled grants, not-yet-active grants, and expired grants.
            if granted.cents <= 0 { continue }
            if (item["is_scheduled"] as? Bool) == true { continue }
            let effectiveAt = unixDate(item["effective_at"])
            if let effectiveAt, effectiveAt > now { continue }
            let expiresAt = unixDate(item["expires_at"])
            if let expiresAt, expiresAt <= now { continue }

            // Clamp floating-point overrun where `used_amount` slightly exceeds `grant_amount`.
            let remainingDollars = max(0.0, granted.dollars - used.dollars)
            guard let remainingCents = Int(exactly: (remainingDollars * 100.0).rounded()),
                  remainingCents <= amountBound else {
                throw FormatError(rule: .openaiGrantAmount)
            }
            guard remainingCents > 0 else { continue }

            cumulativeRemainingCents += remainingCents
            guard cumulativeRemainingCents < amountBound else {
                throw FormatError(rule: .openaiGrantAmount)
            }

            let usedPercent = min(100.0, max(0.0, (used.dollars / granted.dollars) * 100.0))
            let grantID = text(item["id"]) ?? ""
            let (label, promotional) = classifyGrant(id: grantID)
            activeGrants.append(Grant(
                id: grantID,
                label: label,
                grantAmountCents: granted.cents,
                remainingCents: remainingCents,
                usedPercent: usedPercent,
                effectiveAt: effectiveAt,
                expiresAt: expiresAt,
                promotional: promotional
            ))
        }
        return Credits(totalAvailableCents: totalAvailable.cents, grants: activeGrants)
    }

    /// Best-effort decoder for `GET /v1/dashboard/billing/subscription`, returning a `Tier N` or `plan.title` badge.
    static func subscription(from body: Data) -> Subscription {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return Subscription(badge: nil)
        }
        if let tier = text(object["trust_tier"]),
           let match = tier.firstMatch(of: #/(?i)^tier(\d+)$/#) {
            return Subscription(badge: "Tier \(match.1)")
        }
        if let plan = object["plan"] as? [String: Any],
           let title = text(plan["title"]) {
            return Subscription(badge: title)
        }
        return Subscription(badge: nil)
    }

    /// Converts a JSON dollar amount into validated `(dollars, cents)` strictly bounding the float before scaling,
    /// rounding, converting via `Int(exactly:)`, or negating so huge/non-finite inputs can never trap.
    static func cents(fromDollars value: Any?, rule: ProviderRule) throws -> Int {
        try boundedDollars(value, rule: rule).cents
    }

    private static func boundedDollars(_ value: Any?, rule: ProviderRule) throws -> (dollars: Double, cents: Int) {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else {
            throw FormatError(rule: rule)
        }
        let dollars = number.doubleValue
        let maxDollars = Double(amountBound) / 100.0
        guard dollars.isFinite, abs(dollars) <= maxDollars else {
            throw FormatError(rule: rule)
        }
        let scaled = (dollars * 100.0).rounded()
        guard let cents = Int(exactly: scaled), abs(cents) <= amountBound else {
            throw FormatError(rule: rule)
        }
        return (dollars, cents)
    }

    /// Classifies an OpenAI credit grant ID into a concise label and promotional flag.
    private static func classifyGrant(id: String) -> (label: String, promotional: Bool) {
        if id.hasPrefix("chatgpt_api_credits_promo_") {
            return ("ChatGPT credit", true)
        }
        if id.hasPrefix("in_") {
            return ("Purchased credit", false)
        }
        return ("Promotional credit", true)
    }

    // MARK: Card Formatting

    /// Builds a ``QuotaCard`` listing active credit grants (soonest expiry first, up to ``grantRows``) followed by
    /// the net balance row (`Total balance` or `Unpaid balance`).
    static func card(id: String, title: String, badge: String?, credits: Credits, now: Date) -> QuotaCard {
        let ordered = credits.grants.sorted { lhs, rhs in
            let leftExpiry = lhs.expiresAt ?? .distantFuture
            let rightExpiry = rhs.expiresAt ?? .distantFuture
            if leftExpiry != rightExpiry { return leftExpiry < rightExpiry }
            if lhs.promotional != rhs.promotional { return lhs.promotional && !rhs.promotional }
            let leftEffective = lhs.effectiveAt ?? .distantFuture
            let rightEffective = rhs.effectiveAt ?? .distantFuture
            if leftEffective != rightEffective { return leftEffective < rightEffective }
            return lhs.id < rhs.id
        }

        func money(_ cents: Int) -> String {
            Quota.money(minor: cents, exponent: 2, currency: "USD")
        }

        var lines: [QuotaLine] = ordered.prefix(grantRows).map { grant in
            .meter(
                label: grant.label,
                usedPercent: grant.usedPercent,
                value: "\(money(grant.remainingCents)) left",
                ends: grant.expiresAt,
                kind: .credit
            )
        }
        if ordered.count > grantRows {
            lines.append(.amount(label: "More grants", value: "+\(ordered.count - grantRows)"))
        }
        let balanceLine: QuotaLine = credits.totalAvailableCents < 0
            ? .amount(label: "Unpaid balance", value: money(-credits.totalAvailableCents))
            : .amount(label: "Total balance", value: money(credits.totalAvailableCents))
        lines.append(balanceLine)

        return QuotaCard(id: id, title: title, badge: badge, lines: lines, retrieved: now)
    }

    // MARK: Helpers

    static func text(_ value: Any?) -> String? {
        guard let string = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !string.isEmpty else {
            return nil
        }
        return string
    }

    /// Parses a finite numeric Unix timestamp (seconds since 1970); ignores booleans, strings, NaN, and huge sentinels.
    private static func unixDate(_ value: Any?) -> Date? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let seconds = number.doubleValue
        guard seconds.isFinite, seconds > 0, seconds < 4_102_444_800 else { return nil } // before year 2100
        return Date(timeIntervalSince1970: seconds)
    }

    /// Whether a 403 response body is a JSON error object from OpenAI's API (as opposed to an edge/WAF HTML block).
    static func isJSONRefusal(_ body: Data) -> Bool {
        (try? JSONSerialization.jsonObject(with: body)) is [String: Any]
    }

    /// Whether a 403 JSON error body indicates an expired or invalid session token rather than missing billing role.
    static func namesEndedSession(_ body: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let error = object["error"] as? [String: Any] else { return false }
        let candidates = [error["code"] as? String, error["type"] as? String]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        let endedCodes: Set<String> = ["invalid_api_key", "session_expired", "invalid_session"]
        return candidates.contains { endedCodes.contains($0) }
    }
}

// MARK: - Multi-Account Source

/// Owns connected OpenAI organizations, their Keychain-stored `sess-...` sessions, and their cached ``QuotaCard``s.
///
/// Pressing **Add Account** reads `oai-auth:onboard` from Chrome Local Storage (never touching `refreshToken`),
/// exchanges `accessToken` via `POST /v1/dashboard/onboarding/login`, and stores `sess-...` in ``SecretStore`` under
/// `openai:<orgID>`. Normal refreshes run with Chrome closed. When a stored account hits `.signInEnded`, a silent
/// recovery pass checks Chrome Local Storage (deduplicating to 1 `onboarding/login` per unique token, updating the
/// Keychain non-interactively via ``SecretStore/updateSilently(_:account:label:)``, and guarding against ABA
/// remove/re-add races via per-account monotonic generations).
actor OpenAIAccounts: QuotaSource {
    /// Preference key storing the account list (cards and metadata only; never credentials).
    static let listKey = "openai-accounts-v1"
    /// Timeout for one request during a background or manual refresh.
    static let requestLimit: TimeInterval = 20
    /// Timeout for one request during an Add Account press.
    static let pressRequestLimit: TimeInterval = 10
    /// Total time budget for all network calls in a single Add Account press or recovery pass.
    static let pressLimit: TimeInterval = 45

    /// Persisted metadata and last card for one OpenAI organization. Never holds a credential.
    struct StoredAccount: Codable, Equatable {
        let id: String
        var name: String?
        var email: String?
        var card: QuotaCard?
        var problem: QuotaProblem?
    }

    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let localStorage: OpenAILocalStorageStore
    private let transport: HTTPTransport
    private let userAgent: String
    private let clock: @Sendable () -> Date

    /// Active 429 retry-after deadlines by org ID. Non-manual refreshes skip accounts until their deadline passes.
    private var retryAfter: [String: Date] = [:]
    /// Orgs removed since the last Add Account press so freed slots go to new accounts first.
    private var removedSinceLastPress: Set<String> = []
    /// Cached Local Storage stamp and unrecovered expired org IDs from the last clean silent recovery pass.
    private var recoveryIdle: (stamp: String, accounts: Set<String>)?
    /// Monotonic per-org generation counter catching ABA remove-and-readd races across `await` boundaries.
    private var nextGeneration: UInt64 = 1
    private var accountGenerations: [String: UInt64] = [:]

    /// Creates an OpenAI multi-account source.
    ///
    /// - Parameters:
    ///   - defaults: UserDefaults suite holding `openai-accounts-v1`.
    ///   - secrets: Credential store (`KeychainSecretStore` for installed builds, `MemorySecretStore` for dev/tests).
    ///   - localStorage: Chrome Local Storage reader (`ChromeLocalStorageReader` for installed builds).
    ///   - transport: Allow-listed HTTPS transport for `api.openai.com`.
    ///   - userAgent: `User-Agent` header sent to OpenAI.
    ///   - clock: Injectable clock for budgets, retry windows, and grant expiry checks.
    init(
        defaults: UserDefaults,
        secrets: SecretStore,
        localStorage: OpenAILocalStorageStore,
        transport: HTTPTransport,
        userAgent: String = CodeRabbitSession.defaultUserAgent,
        clock: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.defaults = defaults
        self.secrets = secrets
        self.localStorage = localStorage
        self.transport = transport
        self.userAgent = userAgent
        self.clock = clock
    }

    /// Keychain account identifier for one OpenAI organization.
    static func secretName(_ id: String) -> String { "openai:\(id)" }

    // MARK: QuotaSource

    func snapshot() async -> ProviderSnapshot { current() }

    func signInStamp() async -> String? { localStorage.stamp() }

    func isolatedSignInStamp(in directory: URL) async -> String? { localStorage.stamp(in: directory) }

    func connect(now: Date) async -> ProviderOutcome {
        recoveryIdle = nil
        let scan: OpenAILocalStorageScan
        do {
            scan = try await localStorage.tokens(origin: OpenAIUsage.origin, key: OpenAIUsage.storageKey, now: now)
        } catch ChromeStoreError.permissionNeeded {
            return ended(.permissionNeeded)
        } catch ChromeStoreError.dataBlocked {
            return ended(.chromeDataBlocked)
        } catch {
            return ended(.unexpected(code: storeErrorCode(error)))
        }
        return await importTokens(scan.tokens, expiredCount: scan.expiredCount, fromIsolatedWindow: false, now: now)
    }

    func connectIsolated(in directory: URL, now: Date) async -> ProviderOutcome {
        recoveryIdle = nil
        let tokens: [OpenAIChromeToken]
        do {
            tokens = try await localStorage.tokens(in: directory, origin: OpenAIUsage.origin, key: OpenAIUsage.storageKey,
                                                   now: now)
        } catch ChromeStoreError.permissionNeeded {
            return ended(.permissionNeeded)
        } catch ChromeStoreError.dataBlocked {
            return ended(.chromeDataBlocked)
        } catch {
            return ended(.unexpected(code: storeErrorCode(error)))
        }
        // Keep waiting quietly while the isolated Chrome window is still starting or mid-login.
        guard !tokens.isEmpty else {
            return ProviderOutcome(snapshot: current(), events: [], result: .noSignIn, launchIsolatedSignIn: true)
        }
        return await importTokens(tokens, expiredCount: 0, fromIsolatedWindow: true, now: now)
    }

    private func importTokens(
        _ tokens: [OpenAIChromeToken],
        expiredCount: Int,
        fromIsolatedWindow: Bool,
        now: Date
    ) async -> ProviderOutcome {
        guard !tokens.isEmpty else {
            let emptyResult: ConnectResult = expiredCount > 0 ? .signInEnded : .noSignIn
            var outcome = ended(emptyResult)
            outcome.launchIsolatedSignIn = localStorage.supportsIsolatedSignIn && !fromIsolatedWindow && !list().isEmpty
            return outcome
        }

        let removed = removedSinceLastPress
        if !fromIsolatedWindow {
            removedSinceLastPress = []
        }

        let deadline = clock().addingTimeInterval(Self.pressLimit)
        var added = 0, renewed = 0, repaired = 0, overLimit = 0, unchecked = 0, worked = 0
        var rejectedLate = false
        var firstProblem: QuotaProblem?
        var settled: Set<String> = []
        var events: [ProviderEvent] = []
        var returning: [(organization: OpenAIUsage.Organization, session: OpenAIUsage.Session,
                         credits: OpenAIUsage.Credits, badge: String?, email: String?)] = []

        func keep(
            _ organization: OpenAIUsage.Organization,
            _ session: OpenAIUsage.Session,
            credits: OpenAIUsage.Credits,
            badge: String?,
            email: String?
        ) -> String? {
            let known = list().first { $0.id == organization.id }
            let existing = known != nil
            let wasBroken = known?.problem != nil || known?.card == nil
            if !existing, list().count >= ProviderLimits.accounts {
                overLimit += 1
                return nil
            }
            let title = email ?? known?.email ?? organization.title ?? OpenAIUsage.text.name
            let card = OpenAIUsage.card(id: organization.id, title: title, badge: badge, credits: credits, now: clock())
            update { accounts in
                if let index = accounts.firstIndex(where: { $0.id == organization.id }) {
                    accounts[index].name = organization.title ?? accounts[index].name
                    accounts[index].email = email ?? accounts[index].email
                    accounts[index].card = card
                    accounts[index].problem = nil
                } else {
                    accounts.append(StoredAccount(id: organization.id, name: organization.title, email: email,
                                                  card: card, problem: nil))
                }
            }
            bumpGeneration(for: organization.id)
            do {
                try secrets.save(try JSONEncoder().encode(session), account: Self.secretName(organization.id),
                                 label: "MyUsage OpenAI session")
            } catch {
                update { accounts in
                    if existing {
                        if let index = accounts.firstIndex(where: { $0.id == organization.id }) {
                            accounts[index].problem = .signInEnded
                        }
                    } else {
                        accounts.removeAll { $0.id == organization.id }
                    }
                }
                if !existing { clearGeneration(for: organization.id) }
                return storeErrorCode(error)
            }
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
            return nil
        }

        // Deduplicate identical accessTokens while preserving deterministic order (descending exp, then profile order).
        var seenAccessTokens: Set<String> = []
        let uniqueTokens = tokens.filter { seenAccessTokens.insert($0.accessToken).inserted }

        for chromeToken in uniqueTokens {
            let loginBudget = deadline.timeIntervalSince(clock())
            guard loginBudget > 0 else { unchecked += 1; continue }

            let login: OpenAIUsage.LoginResult
            switch await send(
                OpenAIUsage.loginRequest(accessToken: chromeToken.accessToken, userAgent: userAgent),
                limit: min(Self.pressRequestLimit, loginBudget)
            ) {
            case .rejected, .forbidden:
                continue
            case .problem(let problem):
                unchecked += 1
                firstProblem = firstProblem ?? problem
                continue
            case .body(let body):
                do { login = try OpenAIUsage.login(from: body) }
                catch {
                    unchecked += 1
                    firstProblem = firstProblem ?? .formatChanged(rule: Self.rule(of: error, fallback: .openaiLogin))
                    continue
                }
            }

            worked += 1
            var tokenUnchecked = false
            for organization in login.organizations where !settled.contains(organization.id) {
                let orgBudget = deadline.timeIntervalSince(clock())
                guard orgBudget > 0 else { tokenUnchecked = true; break }
                let orgLimit = min(Self.pressRequestLimit, orgBudget)

                let (creditsOutcome, badgeFetch) = await fetchBilling(session: login.session, organization: organization.id,
                                                                      limit: orgLimit, account: nil)
                let badge: String?
                if case .loaded(let value) = badgeFetch { badge = value } else { badge = nil }
                let reading: OpenAIUsage.Credits
                switch creditsOutcome {
                case .forbidden:
                    continue
                case .rejected:
                    rejectedLate = true
                    continue
                case .problem(let problem):
                    tokenUnchecked = true
                    firstProblem = firstProblem ?? problem
                    continue
                case .body(let body):
                    do { reading = try OpenAIUsage.credits(from: body, now: clock()) }
                    catch {
                        tokenUnchecked = true
                        firstProblem = firstProblem ?? .formatChanged(rule: Self.rule(of: error, fallback: .openaiCredits))
                        continue
                    }
                }
                settled.insert(organization.id)

                // Let new organizations claim any freed slot before re-importing an organization just removed.
                if removed.contains(organization.id), !isStored(organization.id) {
                    returning.append((organization, login.session, reading, badge, login.email))
                    continue
                }
                if let code = keep(organization, login.session, credits: reading, badge: badge, email: login.email) {
                    return ended(.unexpected(code: code))
                }
            }
            if tokenUnchecked { unchecked += 1 }
        }

        // Launch an isolated Chrome window instead of re-importing a just-removed account when the user clicks Add Account.
        let skipReturningForIsolatedLaunch = localStorage.supportsIsolatedSignIn && !fromIsolatedWindow
            && !list().isEmpty && added == 0 && repaired == 0 && overLimit == 0
            && firstProblem == nil && unchecked == 0 && !returning.isEmpty
        if !skipReturningForIsolatedLaunch {
            for entry in returning {
                if let code = keep(entry.organization, entry.session, credits: entry.credits,
                                   badge: entry.badge, email: entry.email) {
                    return ended(.unexpected(code: code))
                }
            }
        }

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
            result = .signInEnded
        }

        let shouldLaunchIsolated: Bool
        if fromIsolatedWindow {
            shouldLaunchIsolated = (result == .noSignIn || result == .signInEnded) && !rejectedLate
        } else {
            shouldLaunchIsolated = localStorage.supportsIsolatedSignIn && !list().isEmpty
                && added == 0 && repaired == 0 && overLimit == 0 && firstProblem == nil && unchecked == 0
        }

        if events.isEmpty {
            events = shouldLaunchIsolated ? [] : [result.event]
        } else if let firstProblem {
            events.append(ProviderEvent(account: nil, code: firstProblem.logCode, detail: firstProblem.logDetail))
        }
        return ProviderOutcome(snapshot: current(), events: events, result: result,
                               launchIsolatedSignIn: shouldLaunchIsolated)
    }

    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        await refresh(trigger, now: now, progress: { _ in })
    }

    func refresh(
        _ trigger: ReadTrigger,
        now: Date,
        progress: @escaping @MainActor @Sendable (ProviderSnapshot) -> Void
    ) async -> ProviderOutcome {
        var events: [ProviderEvent] = []
        var expiredAccounts: [(account: StoredAccount, generation: UInt64)] = []

        await withTaskGroup(of: (StoredAccount, UInt64, Reading?).self) { group in
            for account in list() {
                if let until = retryAfter[account.id], clock() < until, trigger != .refresh {
                    if let position = list().firstIndex(where: { $0.id == account.id }) {
                        events.append(ProviderEvent(account: position + 1, code: .unavailable, detail: "status=429"))
                    }
                    continue
                }
                guard let snapshotGen = storedGeneration(of: account.id) else { continue }
                group.addTask { (account, snapshotGen, await self.read(account, generation: snapshotGen)) }
            }

            while let (account, snapshotGen, outcome) = await group.next() {
                // Drop stale results if the account was removed or removed-and-readded during the in-flight request.
                guard let outcome,
                      storedGeneration(of: account.id) == snapshotGen,
                      let position = list().firstIndex(where: { $0.id == account.id }) else { continue }
                switch outcome {
                case .card(let card):
                    update { accounts in
                        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
                        accounts[index].card = card
                        accounts[index].problem = nil
                    }
                    events.append(ProviderEvent(account: position + 1, code: .ready, detail: nil))
                    await progress(current())
                case .signInEnded:
                    expiredAccounts.append((account, snapshotGen))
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
            events += await recoverExpiredAccounts(expiredAccounts, trigger: trigger, progress: progress)
        }

        events.sort { ($0.account ?? 0) < ($1.account ?? 0) }
        return ProviderOutcome(snapshot: current(), events: events)
    }

    /// Silently checks Chrome Local Storage for fresh `accessToken` values matching stored accounts whose `sess-...`
    /// ended during ``refresh(_:now:progress:)``.
    ///
    /// Deduplicates `POST /v1/dashboard/onboarding/login` to 1 call per unique Chrome `accessToken`, evaluates tokens
    /// in deterministic order (descending JWT `exp`, then profile order), guards every commit with per-account
    /// monotonic generations against ABA remove/re-add races, and updates Keychain items strictly via
    /// ``SecretStore/updateSilently(_:account:label:)`` with zero `await` between Keychain and preference updates.
    private func recoverExpiredAccounts(
        _ expired: [(account: StoredAccount, generation: UInt64)],
        trigger: ReadTrigger,
        progress: @escaping @MainActor @Sendable (ProviderSnapshot) -> Void
    ) async -> [ProviderEvent] {
        var remaining: [String: (account: StoredAccount, generation: UInt64)] = [:]
        for item in expired where storedGeneration(of: item.account.id) == item.generation {
            remaining[item.account.id] = item
        }
        guard !remaining.isEmpty else { return [] }

        var events: [ProviderEvent] = []
        let stampBeforeRead = localStorage.stamp()
        let remainingIDs = Set(remaining.keys)
        let skipChrome = trigger != .refresh
            && stampBeforeRead != nil
            && recoveryIdle?.stamp == stampBeforeRead
            && remainingIDs.isSubset(of: recoveryIdle?.accounts ?? [])

        if !skipChrome {
            var chromeReadSucceeded = false
            var hadTransientFailure = false
            var chromeTokens: [OpenAIChromeToken] = []
            do {
                let scan = try await localStorage.tokens(
                    origin: OpenAIUsage.origin, key: OpenAIUsage.storageKey, now: clock()
                )
                chromeTokens = scan.tokens
                if scan.hadPartialFailure { hadTransientFailure = true }
                chromeReadSucceeded = true
            } catch {
                recoveryIdle = nil
            }

            remaining = remaining.filter { storedGeneration(of: $0.key) == $0.value.generation }

            if chromeReadSucceeded, !remaining.isEmpty {
                let deadline = clock().addingTimeInterval(Self.pressLimit)
                var seenTokens: Set<String> = []
                let uniqueTokens = chromeTokens.filter { seenTokens.insert($0.accessToken).inserted }

                for chromeToken in uniqueTokens {
                    guard !remaining.isEmpty else { break }
                    let loginBudget = deadline.timeIntervalSince(clock())
                    guard loginBudget > 0 else { hadTransientFailure = true; break }

                    // Exactly 1 onboarding/login call per unique Chrome accessToken across all expired orgs.
                    let login: OpenAIUsage.LoginResult
                    switch await send(
                        OpenAIUsage.loginRequest(accessToken: chromeToken.accessToken, userAgent: userAgent),
                        limit: min(Self.pressRequestLimit, loginBudget)
                    ) {
                    case .rejected, .forbidden:
                        continue
                    case .problem:
                        hadTransientFailure = true
                        continue
                    case .body(let body):
                        do { login = try OpenAIUsage.login(from: body) }
                        catch {
                            hadTransientFailure = true
                            continue
                        }
                    }

                    for organization in login.organizations {
                        guard let target = remaining[organization.id] else { continue }
                        guard storedGeneration(of: organization.id) == target.generation else {
                            remaining.removeValue(forKey: organization.id)
                            continue
                        }
                        let orgBudget = deadline.timeIntervalSince(clock())
                        guard orgBudget > 0 else { hadTransientFailure = true; break }

                        let (creditsOutcome, badgeFetch) = await fetchBilling(session: login.session, organization: organization.id,
                                                                              limit: min(Self.pressRequestLimit, orgBudget),
                                                                              account: organization.id)
                        let reading: OpenAIUsage.Credits
                        switch creditsOutcome {
                        case .rejected:
                            break
                        case .forbidden:
                            continue
                        case .problem:
                            hadTransientFailure = true
                            continue
                        case .body(let body):
                            do { reading = try OpenAIUsage.credits(from: body, now: clock()) }
                            catch {
                                hadTransientFailure = true
                                continue
                            }
                            // Recheck generation with zero `await` between Keychain write and preference commit.
                            guard storedGeneration(of: organization.id) == target.generation else {
                                remaining.removeValue(forKey: organization.id)
                                continue
                            }
                            do {
                                let encoded = try JSONEncoder().encode(login.session)
                                try secrets.updateSilently(encoded, account: Self.secretName(organization.id),
                                                           label: "MyUsage OpenAI session")
                            } catch VaultError.locked {
                                // Preserve the locked Keychain item untouched and surface `.keychainLocked` cleanly.
                                hadTransientFailure = true
                                remaining.removeValue(forKey: organization.id)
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
                            } catch {
                                hadTransientFailure = true
                                continue
                            }

                            retryAfter[organization.id] = nil
                            let latestAccount = list().first(where: { $0.id == organization.id }) ?? target.account
                            let resolvedEmail = login.email ?? latestAccount.email
                            let title = resolvedEmail ?? organization.title ?? latestAccount.name ?? OpenAIUsage.text.name
                            let resolvedBadge: String?
                            switch badgeFetch {
                            case .loaded(let fresh): resolvedBadge = fresh
                            case .failed: resolvedBadge = latestAccount.card?.badge
                            }
                            let card = OpenAIUsage.card(id: organization.id, title: title, badge: resolvedBadge,
                                                        credits: reading, now: clock())
                            update { accounts in
                                guard let index = accounts.firstIndex(where: { $0.id == organization.id }) else { return }
                                accounts[index].name = organization.title ?? accounts[index].name
                                accounts[index].email = resolvedEmail ?? accounts[index].email
                                accounts[index].card = card
                                accounts[index].problem = nil
                            }
                            remaining.removeValue(forKey: organization.id)
                            if let position = list().firstIndex(where: { $0.id == organization.id }) {
                                events.append(ProviderEvent(account: position + 1, code: .ready, detail: nil))
                            }
                            await progress(current())
                            continue
                        }
                        // Server rejected the freshly exchanged session; move on to the next Chrome token.
                        break
                    }
                }
            }

            remaining = remaining.filter { storedGeneration(of: $0.key) == $0.value.generation }
            if remaining.isEmpty {
                recoveryIdle = nil
            } else if chromeReadSucceeded, !hadTransientFailure, let stampBeforeRead {
                recoveryIdle = (stamp: stampBeforeRead, accounts: Set(remaining.keys))
            } else {
                recoveryIdle = nil
            }
        }

        var wroteProblem = false
        for item in expired where remaining[item.account.id] != nil {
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
        do {
            try secrets.delete(Self.secretName(id))
        } catch {
            let position = list().firstIndex { $0.id == id }.map { $0 + 1 }
            return RemovalOutcome(
                snapshot: current(),
                kept: ProviderEvent(account: position, code: .unexpected, detail: "error=\(storeErrorCode(error))")
            )
        }
        update { $0.removeAll { $0.id == id } }
        clearGeneration(for: id)
        retryAfter[id] = nil
        removedSinceLastPress.insert(id)
        if var idle = recoveryIdle {
            idle.accounts.remove(id)
            recoveryIdle = idle.accounts.isEmpty ? nil : idle
        }
        return RemovalOutcome(snapshot: current())
    }

    // MARK: Single-Account Fetch

    private enum Reading {
        case card(QuotaCard)
        case signInEnded
        case problem(QuotaProblem)
    }

    private func read(_ account: StoredAccount, generation: UInt64) async -> Reading? {
        let stored: Data?
        do { stored = try secrets.load(Self.secretName(account.id)) }
        catch VaultError.locked { return .problem(.keychainLocked) }
        catch { return .problem(.unexpected(code: storeErrorCode(error))) }

        guard let stored, let session = try? JSONDecoder().decode(OpenAIUsage.Session.self, from: stored),
              session.sensitiveID.hasPrefix("sess-") else {
            return .signInEnded
        }

        let (creditsOutcome, badgeFetch) = await fetchBilling(
            session: session, organization: account.id, limit: Self.requestLimit, account: account.id
        )
        guard storedGeneration(of: account.id) == generation else { return nil }

        switch creditsOutcome {
        case .rejected:
            return .signInEnded
        case .forbidden:
            return .problem(.accessDenied)
        case .problem(let problem):
            return .problem(problem)
        case .body(let body):
            let credits: OpenAIUsage.Credits
            do { credits = try OpenAIUsage.credits(from: body, now: clock()) }
            catch { return .problem(.formatChanged(rule: Self.rule(of: error, fallback: .openaiCredits))) }
            retryAfter[account.id] = nil
            let title = account.email ?? account.name ?? OpenAIUsage.text.name
            let resolvedBadge: String?
            switch badgeFetch {
            case .loaded(let fresh): resolvedBadge = fresh
            case .failed: resolvedBadge = account.card?.badge
            }
            return .card(OpenAIUsage.card(id: account.id, title: title, badge: resolvedBadge, credits: credits, now: clock()))
        }
    }

    private enum BadgeFetch {
        case loaded(String?)
        case failed
    }

    /// Concurrently fetches mandatory `credit_grants` and best-effort `subscription` metadata for one organization.
    ///
    /// Cancels the best-effort `subscription` task immediately when `credit_grants` fails (e.g. `401`) so a slow
    /// subscription endpoint never delays error handling or silent recovery.
    private func fetchBilling(session: OpenAIUsage.Session, organization: String, limit: TimeInterval,
                              account: String?) async -> (credits: Fetch, badge: BadgeFetch) {
        let creditsReq = OpenAIUsage.creditGrantsRequest(session: session, organization: organization, userAgent: userAgent)
        let subscriptionReq = OpenAIUsage.subscriptionRequest(session: session, organization: organization, userAgent: userAgent)
        let subscriptionTask = Task { await self.send(subscriptionReq, limit: limit, account: nil) }
        let creditsOutcome = await send(creditsReq, limit: limit, account: account)

        guard case .body = creditsOutcome else {
            subscriptionTask.cancel()
            return (creditsOutcome, .failed)
        }
        let subOutcome = await subscriptionTask.value
        if case .body(let subBody) = subOutcome {
            return (creditsOutcome, .loaded(OpenAIUsage.subscription(from: subBody).badge))
        }
        return (creditsOutcome, .failed)
    }

    // MARK: HTTP Transport Classification

    private enum Fetch {
        case body(Data)
        case rejected
        case forbidden
        case problem(QuotaProblem)
    }

    private func send(_ request: URLRequest, limit: TimeInterval, account: String? = nil) async -> Fetch {
        let reply: HTTPReply
        do { reply = try await transport.send(request, timeout: limit) }
        catch { return .problem(.offline) }

        if reply.isBotChallenge { return .problem(.unavailable(status: "challenge")) }
        switch reply.status {
        case 200:
            return .body(reply.body)
        case 401:
            return .rejected
        case 403:
            guard OpenAIUsage.isJSONRefusal(reply.body) else { return .problem(.unavailable(status: "403")) }
            return OpenAIUsage.namesEndedSession(reply.body) ? .rejected : .forbidden
        case 429:
            if let account {
                retryAfter[account] = CodeRabbitSession.retryDate(reply.header("Retry-After"), now: clock())
            }
            return .problem(.unavailable(status: "429"))
        default:
            return .problem(.unavailable(status: "\(reply.status)"))
        }
    }

    // MARK: Generation Tracking & Persistence

    private func storedGeneration(of id: String) -> UInt64? {
        guard isStored(id) else {
            accountGenerations.removeValue(forKey: id)
            return nil
        }
        if let existing = accountGenerations[id] { return existing }
        nextGeneration &+= 1
        accountGenerations[id] = nextGeneration
        return nextGeneration
    }

    private func bumpGeneration(for id: String) {
        nextGeneration &+= 1
        accountGenerations[id] = nextGeneration
    }

    private func clearGeneration(for id: String) {
        accountGenerations.removeValue(forKey: id)
    }

    private struct StoredEntry: Decodable {
        let account: StoredAccount?

        init(from decoder: Decoder) throws {
            account = try? StoredAccount(from: decoder)
        }
    }

    private func list() -> [StoredAccount] { storedList().accounts }

    /// Reads `openai-accounts-v1` entry by entry so unreadable future-version entries are preserved untouched.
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

    private func isStored(_ id: String) -> Bool { list().contains { $0.id == id } }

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
        guard let ours = try? accounts.map({ try JSONEncoder().encode($0) }),
              let theirs = try? kept.map({ try JSONSerialization.data(withJSONObject: $0, options: .fragmentsAllowed) })
        else { return }
        defaults.set(Data("[".utf8) + Data((ours + theirs).joined(separator: Data(",".utf8))) + Data("]".utf8),
                     forKey: Self.listKey)
    }

    /// Builds the current ``ProviderSnapshot``, adding organization subtitles when multiple cards share one title.
    ///
    /// Strips OpenAI's ubiquitous `"org-"` prefix before taking 4 disambiguating ID characters so two organizations
    /// sharing a title never collapse to `"org-"`.
    private func current() -> ProviderSnapshot {
        let accounts = list()
        var cards = accounts.compactMap(\.card)
        let names = Dictionary(accounts.map { ($0.id, $0.name ?? "") }, uniquingKeysWith: { first, _ in first })
        for (title, group) in Dictionary(grouping: cards.indices, by: { cards[$0].title }) where group.count > 1 {
            let groupNames = group.map { names[cards[$0].id] ?? "" }
            for (position, index) in group.enumerated() {
                let name = groupNames[position]
                let rawID = cards[index].id
                let shortID = rawID.hasPrefix("org-") ? String(rawID.dropFirst(4).prefix(4)) : String(rawID.prefix(4))
                if name.isEmpty || name == title {
                    cards[index].subtitle = shortID
                } else if groupNames.filter({ $0 == name }).count > 1 {
                    cards[index].subtitle = "\(name) · \(shortID)"
                } else {
                    cards[index].subtitle = name
                }
            }
        }
        var problems: [String: QuotaProblem] = [:]
        for account in accounts { problems[account.id] = account.problem }
        return ProviderSnapshot(cards: cards, problems: problems, connected: !accounts.isEmpty)
    }

    private func ended(_ result: ConnectResult) -> ProviderOutcome {
        ProviderOutcome(snapshot: current(), events: [result.event], result: result)
    }

    private static func rule(of error: Error, fallback: ProviderRule) -> String {
        ((error as? OpenAIUsage.FormatError)?.rule ?? fallback).rawValue
    }
}
