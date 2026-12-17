import CryptoKit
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
        let userID: String?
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
    /// Requires a bounded printable-ASCII `sess-...` session token and a valid `user.orgs.data` array whose
    /// organization IDs match `^[A-Za-z0-9_-]{4,128}$`.
    ///
    /// - Throws: ``FormatError`` with ``ProviderRule/openaiLogin`` on schema mismatch.
    static func login(from body: Data) throws -> LoginResult {
        guard let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let user = root["user"] as? [String: Any],
              let sessionObject = user["session"] as? [String: Any],
              let sensitiveID = sessionObject["sensitive_id"] as? String,
              sensitiveID.hasPrefix("sess-"),
              sensitiveID.count > "sess-".count,
              sensitiveID.utf8.count <= 4_096,
              sensitiveID.utf8.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }),
              let orgsContainer = user["orgs"] as? [String: Any],
              let orgList = orgsContainer["data"] as? [Any] else {
            throw FormatError(rule: .openaiLogin)
        }

        let userID: String?
        if let rawUserID = text(user["id"]), rawUserID.count <= 128 {
            userID = rawUserID
        } else {
            userID = nil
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
        return LoginResult(session: Session(sensitiveID: sensitiveID), userID: userID, email: email,
                           organizations: organizations)
    }

    private struct StrictDecimal: Decodable {
        let value: Decimal

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if (try? container.decode(Bool.self)) != nil {
                throw DecodingError.typeMismatch(
                    Decimal.self,
                    DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Boolean is not a decimal")
                )
            }
            value = try container.decode(Decimal.self)
        }
    }

    private struct RawGrant: Decodable {
        let id: String?
        let grantAmount: Decimal
        let usedAmount: Decimal
        let isScheduled: Bool
        let effectiveAt: Double?
        let expiresAt: Double?

        private enum CodingKeys: String, CodingKey {
            case id
            case grantAmount = "grant_amount"
            case usedAmount = "used_amount"
            case isScheduled = "is_scheduled"
            case effectiveAt = "effective_at"
            case expiresAt = "expires_at"
        }

        init(from decoder: Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys>
            do {
                container = try decoder.container(keyedBy: CodingKeys.self)
            } catch {
                throw FormatError(rule: .openaiCredits)
            }
            guard let grant = try? container.decode(StrictDecimal.self, forKey: .grantAmount),
                  let used = try? container.decode(StrictDecimal.self, forKey: .usedAmount) else {
                throw FormatError(rule: .openaiGrantAmount)
            }
            self.grantAmount = grant.value
            self.usedAmount = used.value
            self.id = try? container.decodeIfPresent(String.self, forKey: .id)
            self.isScheduled = (try? container.decodeIfPresent(Bool.self, forKey: .isScheduled)) ?? false
            self.effectiveAt = Self.optionalTimestamp(from: container, forKey: .effectiveAt)
            self.expiresAt = Self.optionalTimestamp(from: container, forKey: .expiresAt)
        }

        private static func optionalTimestamp(
            from container: KeyedDecodingContainer<CodingKeys>,
            forKey key: CodingKeys
        ) -> Double? {
            if (try? container.decode(Bool.self, forKey: key)) != nil { return nil }
            return try? container.decodeIfPresent(Double.self, forKey: key)
        }
    }

    private struct RawGrantsWrapper: Decodable {
        let data: [RawGrant]?

        private enum CodingKeys: String, CodingKey { case data }

        init(from decoder: Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys>
            do {
                container = try decoder.container(keyedBy: CodingKeys.self)
            } catch {
                throw FormatError(rule: .openaiCredits)
            }
            guard container.contains(.data) else {
                throw FormatError(rule: .openaiCredits)
            }
            if (try? container.decodeNil(forKey: .data)) == true {
                self.data = nil
                return
            }
            var listContainer: UnkeyedDecodingContainer
            do {
                listContainer = try container.nestedUnkeyedContainer(forKey: .data)
            } catch {
                throw FormatError(rule: .openaiCredits)
            }
            var decoded: [RawGrant] = []
            while !listContainer.isAtEnd {
                decoded.append(try listContainer.decode(RawGrant.self))
            }
            self.data = decoded
        }
    }

    private struct RawCreditsPayload: Decodable {
        let totalAvailable: Decimal
        let grants: [RawGrant]

        private enum CodingKeys: String, CodingKey {
            case totalAvailable = "total_available"
            case grants
        }

        init(from decoder: Decoder) throws {
            let container: KeyedDecodingContainer<CodingKeys>
            do {
                container = try decoder.container(keyedBy: CodingKeys.self)
            } catch {
                throw FormatError(rule: .openaiCredits)
            }
            guard let total = try? container.decode(StrictDecimal.self, forKey: .totalAvailable) else {
                throw FormatError(rule: .openaiCredits)
            }
            self.totalAvailable = total.value
            if container.contains(.grants), (try? container.decodeNil(forKey: .grants)) != true {
                let wrapper = try container.decode(RawGrantsWrapper.self, forKey: .grants)
                self.grants = wrapper.data ?? []
            } else {
                self.grants = []
            }
        }
    }

    /// Validates and decodes `GET /v1/dashboard/billing/credit_grants` using exact `Decimal` monetary arithmetic.
    ///
    /// Accepts `grants` as `null`, omitted, or `{"data": []}` (or `{"data": null}`), rendering a balance-only card
    /// from `total_available`. Validates non-negativity and upper bounds before rounding once to nearest cent
    /// (ties away from zero), preventing binary floating-point rounding drift (`1.005 -> $1.01`) and overflow traps.
    ///
    /// - Parameters:
    ///   - body: Raw JSON response body from `credit_grants`.
    ///   - now: Current timestamp used to filter scheduled, not-yet-effective, and expired grants.
    /// - Throws: ``FormatError`` with ``ProviderRule/openaiCredits`` or ``ProviderRule/openaiGrantAmount``.
    static func credits(from body: Data, now: Date) throws -> Credits {
        let payload: RawCreditsPayload
        do {
            payload = try JSONDecoder().decode(RawCreditsPayload.self, from: body)
        } catch let error as FormatError {
            throw error
        } catch {
            throw FormatError(rule: .openaiCredits)
        }

        let totalAvailableCents = try decimalToCents(payload.totalAvailable, rule: .openaiCredits)

        var activeGrants: [Grant] = []
        var cumulativeRemainingCents = 0
        for item in payload.grants {
            // Validate exact sign and bounds BEFORE rounding so sub-cent negative values (e.g. -0.004) are rejected.
            guard !item.grantAmount.isNaN, !item.usedAmount.isNaN,
                  item.grantAmount >= 0, item.usedAmount >= 0 else {
                throw FormatError(rule: .openaiGrantAmount)
            }
            let grantedCents = try decimalToCents(item.grantAmount, rule: .openaiGrantAmount)
            _ = try decimalToCents(item.usedAmount, rule: .openaiGrantAmount)

            // Skip zero-amount stubs (avoiding 0/0 NaN), scheduled grants, not-yet-active grants, and expired grants.
            if item.grantAmount == 0 || grantedCents <= 0 { continue }
            if item.isScheduled { continue }
            let effectiveAt = unixDate(item.effectiveAt)
            if let effectiveAt, effectiveAt > now { continue }
            let expiresAt = unixDate(item.expiresAt)
            if let expiresAt, expiresAt <= now { continue }

            // Compute remaining balance in exact Decimal (clamping overruns at 0) and round once to nearest cent.
            let remainingDecimal = item.grantAmount > item.usedAmount
                ? (item.grantAmount - item.usedAmount)
                : Decimal(0)
            let remainingCents = try decimalToCents(remainingDecimal, rule: .openaiGrantAmount)
            guard remainingCents > 0 else { continue }

            cumulativeRemainingCents += remainingCents
            guard cumulativeRemainingCents < amountBound else {
                throw FormatError(rule: .openaiGrantAmount)
            }

            let grantDouble = NSDecimalNumber(decimal: item.grantAmount).doubleValue
            let usedDouble = NSDecimalNumber(decimal: item.usedAmount).doubleValue
            let usedPercent = grantDouble > 0 ? min(100.0, max(0.0, (usedDouble / grantDouble) * 100.0)) : 0.0
            let grantID = text(item.id) ?? ""
            let (label, promotional) = classifyGrant(id: grantID)
            activeGrants.append(Grant(
                id: grantID,
                label: label,
                grantAmountCents: grantedCents,
                remainingCents: remainingCents,
                usedPercent: usedPercent,
                effectiveAt: effectiveAt,
                expiresAt: expiresAt,
                promotional: promotional
            ))
        }
        return Credits(totalAvailableCents: totalAvailableCents, grants: activeGrants)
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

    private static let maxDollarsDecimal = Decimal(amountBound) / Decimal(100)

    /// Rounds a bounded `Decimal` dollar value once to nearest cent (ties away from zero) without binary float drift.
    private static func decimalToCents(_ dollars: Decimal, rule: ProviderRule) throws -> Int {
        guard !dollars.isNaN, dollars >= -maxDollarsDecimal, dollars <= maxDollarsDecimal else {
            throw FormatError(rule: rule)
        }
        var scaled = dollars * Decimal(100)
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .plain)
        guard !rounded.isNaN,
              rounded >= Decimal(-amountBound),
              rounded <= Decimal(amountBound) else {
            throw FormatError(rule: rule)
        }
        let intValue = NSDecimalNumber(decimal: rounded).intValue
        guard Decimal(intValue) == rounded, abs(intValue) <= amountBound else {
            throw FormatError(rule: rule)
        }
        return intValue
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

    /// Parses a finite numeric Unix timestamp (seconds since 1970); ignores NaN, non-positive, and out-of-range values.
    private static func unixDate(_ seconds: Double?) -> Date? {
        guard let seconds, seconds.isFinite, seconds > 0, seconds < 4_102_444_800 else { return nil } // before year 2100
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
        var userID: String?
        var card: QuotaCard?
        var problem: QuotaProblem?
    }

    /// Maximum extra grace period for best-effort `subscription` metadata after mandatory `credit_grants` completes.
    private static let subscriptionGraceLimit: TimeInterval = 2.5
    /// Backoff window before silently retrying the same Chrome access token after billing rejects a newly minted session.
    private static let freshSessionRejectionBackoff: TimeInterval = 60

    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let localStorage: OpenAILocalStorageStore
    private let transport: HTTPTransport
    private let userAgent: String
    private let clock: @Sendable () -> Date

    /// Active 429 retry-after deadlines by org ID. Non-manual refreshes skip accounts until their deadline passes.
    private var retryAfter: [String: Date] = [:]
    /// Active 429 retry-after deadline for `POST /v1/dashboard/onboarding/login` during silent recovery.
    private var loginRetryAfter: Date?
    /// Orgs removed since the last Add Account press so freed slots go to new accounts first.
    private var removedSinceLastPress: Set<String> = []
    /// Cached Local Storage stamp and unrecovered expired org IDs from the last clean silent recovery pass.
    private var recoveryIdle: (stamp: String, accounts: Set<String>)?
    /// SHA-256 token digests already exchanged during silent recovery mapped to org IDs they did not recover, so
    /// unrelated Chrome browsing changing LevelDB stamps never re-mints sessions for the same unchanged token.
    private var recoveryFailedTokens: [String: Set<String>] = [:]
    /// Consecutive partial-read count for one isolated sign-in directory before surfacing a read error.
    private var isolatedPartialStreak: (directory: URL, count: Int)?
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
        recoveryFailedTokens = [:]
        loginRetryAfter = nil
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
        // Surface an unreadable Chrome Local Storage database directly instead of misreporting it as no sign-in.
        if scan.tokens.isEmpty, scan.expiredCount == 0, scan.hadPartialFailure {
            return ended(.unexpected(code: ChromeCookieReader.loadFailedCode))
        }
        return await importTokens(scan.tokens, expiredCount: scan.expiredCount, fromIsolatedWindow: false, now: now)
    }

    func connectIsolated(in directory: URL, now: Date) async -> ProviderOutcome {
        recoveryIdle = nil
        recoveryFailedTokens = [:]
        loginRetryAfter = nil
        let scan: OpenAILocalStorageScan
        do {
            scan = try await localStorage.tokens(in: directory, origin: OpenAIUsage.origin, key: OpenAIUsage.storageKey,
                                                 now: now)
        } catch ChromeStoreError.permissionNeeded {
            isolatedPartialStreak = nil
            return ended(.permissionNeeded)
        } catch ChromeStoreError.dataBlocked {
            isolatedPartialStreak = nil
            return ended(.chromeDataBlocked)
        } catch {
            isolatedPartialStreak = nil
            return ended(.unexpected(code: storeErrorCode(error)))
        }
        if scan.tokens.isEmpty, scan.hadPartialFailure {
            let normalized = directory.standardizedFileURL
            let nextCount = (isolatedPartialStreak?.directory == normalized ? isolatedPartialStreak!.count : 0) + 1
            if nextCount < 3 {
                isolatedPartialStreak = (normalized, nextCount)
                // Retry transient startup/flush failures on the next poll without latching the stamp.
                return ProviderOutcome(snapshot: current(), events: [],
                                       result: .unexpected(code: ChromeCookieReader.loadFailedCode),
                                       launchIsolatedSignIn: true)
            }
            isolatedPartialStreak = nil
            return ended(.unexpected(code: ChromeCookieReader.loadFailedCode))
        }
        isolatedPartialStreak = nil
        // Keep waiting quietly while the isolated Chrome window is still starting or mid-login.
        guard !scan.tokens.isEmpty else {
            return ProviderOutcome(snapshot: current(), events: [], result: .noSignIn, launchIsolatedSignIn: true)
        }
        return await importTokens(scan.tokens, expiredCount: scan.expiredCount, fromIsolatedWindow: true, now: now)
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
                         credits: OpenAIUsage.Credits, badgeFetch: BadgeFetch,
                         email: String?, userID: String?)] = []

        func keep(
            _ organization: OpenAIUsage.Organization,
            _ session: OpenAIUsage.Session,
            credits: OpenAIUsage.Credits,
            badgeFetch: BadgeFetch,
            email: String?,
            userID: String?
        ) -> String? {
            let known = list().first { $0.id == organization.id }
            let existing = known != nil
            let wasBroken = known?.problem != nil || known?.card == nil
            if !existing, list().count >= ProviderLimits.accounts {
                overLimit += 1
                return nil
            }
            // Write Keychain BEFORE mutating UserDefaults so a failed save never pairs new metadata with an unsaved
            // credential. If KeychainSecretStore.save deleted an existing item before add() failed, reflect the lost
            // credential as signInEnded while keeping prior card/identity metadata intact.
            do {
                try secrets.save(try JSONEncoder().encode(session), account: Self.secretName(organization.id),
                                 label: "MyUsage OpenAI session")
            } catch {
                if existing {
                    do {
                        if try secrets.load(Self.secretName(organization.id)) == nil {
                            update { accounts in
                                if let index = accounts.firstIndex(where: { $0.id == organization.id }) {
                                    accounts[index].problem = .signInEnded
                                }
                            }
                        }
                    } catch let probeError {
                        // Keychain remained locked or unreadable while checking whether the prior item survived;
                        // keep the existing card intact and log the probe error alongside the save failure.
                        let position = list().firstIndex(where: { $0.id == organization.id }).map { $0 + 1 }
                        events.append(ProviderEvent(account: position, code: .unexpected,
                                                    detail: "error=\(storeErrorCode(probeError))"))
                    }
                }
                return storeErrorCode(error)
            }
            // Update (userID, email) atomically as an identity pair: preserve a stored email only when the new login
            // confirms the exact same userID, and clear both fields when the replacement login carries no identity so
            // a prior user's Chrome token can never silently hijack a shared org.
            let nextUserID: String?
            let nextEmail: String?
            if let userID {
                nextUserID = userID
                nextEmail = (known?.userID == userID) ? (email ?? known?.email) : email
            } else if let email {
                nextUserID = nil
                nextEmail = email
            } else {
                nextUserID = nil
                nextEmail = nil
            }
            let title = nextEmail ?? organization.title ?? known?.name ?? OpenAIUsage.text.name
            let resolvedBadge: String?
            switch badgeFetch {
            case .loaded(let fresh): resolvedBadge = fresh
            case .failed: resolvedBadge = known?.card?.badge
            }
            let card = OpenAIUsage.card(id: organization.id, title: title, badge: resolvedBadge,
                                        credits: credits, now: clock())
            update { accounts in
                if let index = accounts.firstIndex(where: { $0.id == organization.id }) {
                    accounts[index].name = organization.title ?? accounts[index].name
                    accounts[index].email = nextEmail
                    accounts[index].userID = nextUserID
                    accounts[index].card = card
                    accounts[index].problem = nil
                } else {
                    accounts.append(StoredAccount(id: organization.id, name: organization.title, email: nextEmail,
                                                  userID: nextUserID, card: card, problem: nil))
                }
            }
            bumpGeneration(for: organization.id)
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
                    returning.append((organization, login.session, reading, badgeFetch, login.email, login.userID))
                    continue
                }
                if let code = keep(organization, login.session, credits: reading, badgeFetch: badgeFetch,
                                   email: login.email, userID: login.userID) {
                    let result: ConnectResult = .unexpected(code: code)
                    return ProviderOutcome(snapshot: current(), events: events + [result.event], result: result)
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
                                   badgeFetch: entry.badgeFetch, email: entry.email, userID: entry.userID) {
                    let result: ConnectResult = .unexpected(code: code)
                    return ProviderOutcome(snapshot: current(), events: events + [result.event], result: result)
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
        if trigger == .refresh {
            recoveryFailedTokens = [:]
            loginRetryAfter = nil
        }
        let stampBeforeRead = localStorage.stamp()
        let remainingIDs = Set(remaining.keys)
        let inLoginBackoff = trigger != .refresh && (loginRetryAfter.map { clock() < $0 } ?? false)
        let skipChrome = inLoginBackoff || (trigger != .refresh
            && stampBeforeRead != nil
            && recoveryIdle?.stamp == stampBeforeRead
            && remainingIDs.isSubset(of: recoveryIdle?.accounts ?? []))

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
                var hitFreshSessionRejection = false

                for chromeToken in uniqueTokens {
                    guard !remaining.isEmpty else { break }
                    // Honor any fresh 429 Retry-After hit earlier in this same pass (even on manual refresh, which
                    // already cleared any prior deadline once before the loop).
                    if let until = loginRetryAfter, clock() < until {
                        hadTransientFailure = true
                        break
                    }
                    let tokenDigest = Self.tokenDigest(chromeToken.accessToken)
                    if trigger != .refresh,
                       let alreadyTried = recoveryFailedTokens[tokenDigest],
                       Set(remaining.keys).isSubset(of: alreadyTried) {
                        // Unrelated Chrome browsing changed the LevelDB stamp while this token stayed unchanged;
                        // skip re-minting an onboarding/login session for the same unmatching token.
                        continue
                    }
                    let loginBudget = deadline.timeIntervalSince(clock())
                    guard loginBudget > 0 else { hadTransientFailure = true; break }

                    // Exactly 1 onboarding/login call per unique Chrome accessToken across all expired orgs.
                    let login: OpenAIUsage.LoginResult
                    switch await send(
                        OpenAIUsage.loginRequest(accessToken: chromeToken.accessToken, userAgent: userAgent),
                        limit: min(Self.pressRequestLimit, loginBudget),
                        recordLoginRetryAfter: true
                    ) {
                    case .rejected, .forbidden:
                        recoveryFailedTokens[tokenDigest, default: []].formUnion(remaining.keys)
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

                    var tokenHadTransientFailure = false
                    for organization in login.organizations {
                        guard let target = remaining[organization.id] else { continue }
                        guard storedGeneration(of: organization.id) == target.generation else {
                            remaining.removeValue(forKey: organization.id)
                            continue
                        }
                        // Bind silent recovery to the same OpenAI user identity so another Chrome profile with
                        // access to the same organization can never silently replace this user's Keychain session.
                        guard Self.loginMatchesIdentity(login, target: target.account) else { continue }
                        let orgBudget = deadline.timeIntervalSince(clock())
                        guard orgBudget > 0 else {
                            hadTransientFailure = true
                            tokenHadTransientFailure = true
                            break
                        }

                        let (creditsOutcome, badgeFetch) = await fetchBilling(session: login.session, organization: organization.id,
                                                                              limit: min(Self.pressRequestLimit, orgBudget),
                                                                              account: organization.id,
                                                                              expectedGeneration: target.generation)
                        let reading: OpenAIUsage.Credits
                        switch creditsOutcome {
                        case .rejected:
                            // Login succeeded but billing rejected the newly minted session (e.g. propagation lag);
                            // treat as transient with backoff so a later refresh can retry the same token without
                            // waiting for Chrome Local Storage to change.
                            hadTransientFailure = true
                            tokenHadTransientFailure = true
                            hitFreshSessionRejection = true
                            break
                        case .forbidden:
                            continue
                        case .problem:
                            hadTransientFailure = true
                            tokenHadTransientFailure = true
                            continue
                        case .body(let body):
                            do { reading = try OpenAIUsage.credits(from: body, now: clock()) }
                            catch {
                                hadTransientFailure = true
                                tokenHadTransientFailure = true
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
                                tokenHadTransientFailure = true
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
                            } catch VaultError.failed(code: "keychain:missing") {
                                // Missing Keychain item requires explicit Add Account reconnect; log once without
                                // looping background login exchanges.
                                if let position = list().firstIndex(where: { $0.id == organization.id }) {
                                    events.append(ProviderEvent(account: position + 1, code: .unexpected,
                                                                detail: "error=keychain:missing"))
                                }
                                continue
                            } catch {
                                // Other Keychain/Security errors may be transient; log and avoid poisoning the
                                // failed-token cache so scheduled recovery retries once Keychain recovers.
                                hadTransientFailure = true
                                tokenHadTransientFailure = true
                                if let position = list().firstIndex(where: { $0.id == organization.id }) {
                                    events.append(ProviderEvent(account: position + 1, code: .unexpected,
                                                                detail: "error=\(storeErrorCode(error))"))
                                }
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
                                accounts[index].userID = login.userID ?? accounts[index].userID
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
                    if !tokenHadTransientFailure, !remaining.isEmpty {
                        recoveryFailedTokens[tokenDigest, default: []].formUnion(remaining.keys)
                    }
                }
                if hitFreshSessionRejection, !remaining.isEmpty {
                    let backoffUntil = clock().addingTimeInterval(Self.freshSessionRejectionBackoff)
                    loginRetryAfter = max(loginRetryAfter ?? .distantPast, backoffUntil)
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
        for digest in Array(recoveryFailedTokens.keys) {
            recoveryFailedTokens[digest]?.remove(id)
            if recoveryFailedTokens[digest]?.isEmpty == true {
                recoveryFailedTokens.removeValue(forKey: digest)
            }
        }
        return RemovalOutcome(snapshot: current())
    }

    /// Returns true only on a positive identity match (matching `userID`, or case-insensitive `email` when no
    /// `userID` was stored). Accounts without either identifier require explicit Add Account reconnect.
    private static func loginMatchesIdentity(_ login: OpenAIUsage.LoginResult, target: StoredAccount) -> Bool {
        if let storedUserID = target.userID {
            return login.userID == storedUserID
        }
        if let storedEmail = target.email {
            return login.email?.caseInsensitiveCompare(storedEmail) == .orderedSame
        }
        return false
    }

    /// Computes a SHA-256 hex digest of a Chrome `accessToken` so raw tokens are never retained in memory caches.
    private static func tokenDigest(_ accessToken: String) -> String {
        SHA256.hash(data: Data(accessToken.utf8)).map { String(format: "%02x", $0) }.joined()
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

        // A missing Keychain item cannot be created by non-interactive updateSilently; surface signInEnded directly
        // so background refreshes never mint unsaveable sessions in an infinite loop.
        guard let stored else { return .problem(.signInEnded) }
        guard let session = try? JSONDecoder().decode(OpenAIUsage.Session.self, from: stored),
              session.sensitiveID.hasPrefix("sess-") else {
            return .signInEnded
        }

        let (creditsOutcome, badgeFetch) = await fetchBilling(session: session, organization: account.id,
                                                              limit: Self.requestLimit, account: account.id,
                                                              expectedGeneration: generation)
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

    private static func badgeFetch(from outcome: Fetch) -> BadgeFetch {
        if case .body(let subBody) = outcome {
            return .loaded(OpenAIUsage.subscription(from: subBody).badge)
        }
        return .failed
    }

    /// Concurrently fetches mandatory `credit_grants` and best-effort `subscription` metadata via structured
    /// concurrency so parent cancellation propagates immediately, `credit_grants` errors cancel `subscription`, and
    /// a stalled `subscription` endpoint cannot starve multi-org Add Account budgets past ``subscriptionGraceLimit``.
    private func fetchBilling(session: OpenAIUsage.Session, organization: String, limit: TimeInterval,
                              account: String?, expectedGeneration: UInt64? = nil) async -> (credits: Fetch, badge: BadgeFetch) {
        let creditsReq = OpenAIUsage.creditGrantsRequest(session: session, organization: organization, userAgent: userAgent)
        let subscriptionReq = OpenAIUsage.subscriptionRequest(session: session, organization: organization, userAgent: userAgent)

        enum Part {
            case credits(Fetch)
            case subscription(Fetch)
            case graceExpired
        }

        return await withTaskGroup(of: Part.self) { group in
            group.addTask {
                .credits(await self.send(creditsReq, limit: limit, account: account,
                                         expectedGeneration: expectedGeneration))
            }
            group.addTask {
                .subscription(await self.send(subscriptionReq, limit: limit, account: nil))
            }

            var creditsOutcome: Fetch?
            var subscriptionOutcome: Fetch?
            var graceStarted = false

            while let part = await group.next() {
                switch part {
                case .credits(let outcome):
                    creditsOutcome = outcome
                    guard case .body = outcome else {
                        group.cancelAll()
                        return (outcome, .failed)
                    }
                    if let sub = subscriptionOutcome {
                        group.cancelAll()
                        return (outcome, Self.badgeFetch(from: sub))
                    }
                    if !graceStarted {
                        graceStarted = true
                        let grace = min(limit, Self.subscriptionGraceLimit)
                        group.addTask {
                            try? await Task.sleep(nanoseconds: UInt64(max(0, grace) * 1_000_000_000))
                            return .graceExpired
                        }
                    }
                case .subscription(let outcome):
                    subscriptionOutcome = outcome
                    if let credits = creditsOutcome {
                        group.cancelAll()
                        return (credits, Self.badgeFetch(from: outcome))
                    }
                case .graceExpired:
                    if let credits = creditsOutcome {
                        group.cancelAll()
                        return (credits, .failed)
                    }
                }
            }
            let finalCredits = creditsOutcome ?? .problem(.offline)
            let finalBadge = subscriptionOutcome.map(Self.badgeFetch(from:)) ?? .failed
            return (finalCredits, finalBadge)
        }
    }

    // MARK: HTTP Transport Classification

    private enum Fetch {
        case body(Data)
        case rejected
        case forbidden
        case problem(QuotaProblem)
    }

    private func send(
        _ request: URLRequest,
        limit: TimeInterval,
        account: String? = nil,
        expectedGeneration: UInt64? = nil,
        recordLoginRetryAfter: Bool = false
    ) async -> Fetch {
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
            let retryDate = CodeRabbitSession.retryDate(reply.header("Retry-After"), now: clock())
            if let account, expectedGeneration == nil || storedGeneration(of: account) == expectedGeneration {
                retryAfter[account] = retryDate
            }
            if recordLoginRetryAfter {
                loginRetryAfter = retryDate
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

    /// Returns the shortest prefix (starting at 4 characters) that uniquely identifies each stripped org ID within
    /// a same-title card group, falling back to the full stripped ID when no shorter prefix is unique.
    private static func uniqueShortIDs(for strippedIDs: [String]) -> [String] {
        strippedIDs.enumerated().map { position, id in
            let maxLen = id.count
            let startLen = min(4, maxLen)
            if startLen == maxLen { return id }
            for len in startLen...maxLen {
                let candidate = String(id.prefix(len))
                let collides = strippedIDs.enumerated().contains { otherPosition, otherID in
                    otherPosition != position && String(otherID.prefix(len)) == candidate
                }
                if !collides { return candidate }
            }
            return id
        }
    }

    /// Builds the current ``ProviderSnapshot``, adding organization subtitles when multiple cards share one title.
    ///
    /// Strips OpenAI's ubiquitous `"org-"` prefix and selects the shortest unique ID prefix (at least 4 characters)
    /// within each same-title group so cards sharing a title and org name never collapse to identical subtitles.
    private func current() -> ProviderSnapshot {
        let accounts = list()
        var cards = accounts.compactMap(\.card)
        let names = Dictionary(accounts.map { ($0.id, $0.name ?? "") }, uniquingKeysWith: { first, _ in first })
        for (title, group) in Dictionary(grouping: cards.indices, by: { cards[$0].title }) where group.count > 1 {
            let groupNames = group.map { names[cards[$0].id] ?? "" }
            let strippedIDs = group.map { index -> String in
                let rawID = cards[index].id
                return rawID.hasPrefix("org-") ? String(rawID.dropFirst(4)) : rawID
            }
            let shortIDs = Self.uniqueShortIDs(for: strippedIDs)
            for (position, index) in group.enumerated() {
                let name = groupNames[position]
                let shortID = shortIDs[position]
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
