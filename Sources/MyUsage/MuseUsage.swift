import Foundation

/// Builds the muse.ai requests MyUsage sends and turns their responses into a card.
///
/// muse.ai has no usage API. Its settings dialog gets the numbers from a Next.js server action,
/// `fetchSubscriptionAction`, posted to the site's root with an id that changes with every deploy. This type
/// holds that wire format in one file: the request, the patterns that find the id in the site's script files,
/// and the reading of the answer. It holds no state; ``MuseSession`` sends the requests.
///
/// The patterns and the headers follow CodexBar's open-source provider (`museai.js`, MIT). They describe a
/// site that changes without notice, so a search that read its script files and found no action ends as the
/// rule `muse_action`.
enum MuseUsage {
    /// Host of the Muse web app.
    static let host = "muse.ai"
    static let origin = "https://muse.ai"
    /// The host muse.ai redirects a signed-out visitor to.
    static let signInHostPrefix = "https://auth.muse.ai/"
    /// What Muse's transport may do: reads of the page and its script files, and the action's POST.
    static let rules = [URLSessionTransport.Rule(host: host, methods: ["GET", "POST"])]
    /// The `User-Agent` of a current desktop Chrome. muse.ai answers 403 to a server action that does not look
    /// like a same-origin browser request, so these requests do not carry MyUsage's own name.
    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"
    /// An action id that no build of muse.ai has.
    ///
    /// muse.ai checks the sign-in before it looks an action up: a visitor it does not know gets 401 for any id.
    /// A request with this id therefore shows whether a sign-in is accepted while the real id is not known yet.
    static let unknownAction = String(repeating: "0", count: 40)
    /// How many of the page's script files a discovery reads at most. The signed-in page of 2026-12-24 names 120.
    static let pageChunkLimit = 192
    /// How many script files of the settings module a discovery reads at most.
    static let settingsChunkLimit = 32
    /// How many script files are fetched at a time.
    static let batchSize = 8
    /// The longest script file a discovery accepts. A longer one is cut off while it arrives and skipped, so
    /// eight files fetched together hold 16 MB at most.
    static let chunkByteLimit = 2 * 1024 * 1024
    /// The longest signed-in page a discovery accepts. A longer one is cut off while it arrives, and the search
    /// ends as `muse_action`: no build's page is that long.
    static let pageByteLimit = 2 * 1024 * 1024
    /// The script text after which a discovery gives up, the settings module's files included. It is checked
    /// after each batch, before the batch is searched, so a search downloads at most this much and one more batch
    /// of 16 MB. A stricter cap would have to split it among the files fetched together and skip files of a
    /// normal size. The 120 files of 2026-12-24 hold 6.4 MB.
    static let discoveryByteLimit = 12 * 1024 * 1024

    /// The words of the Muse section.
    static let text = ProviderText(
        name: "Muse", logName: "muse", subtitle: "Weekly usage", button: "Connect Muse",
        invitation: "MyUsage can show your weekly Muse usage. It reads your muse.ai sign-in from Google Chrome when you press Connect Muse.",
        addHint: nil,
        signInTitle: "Sign In to Muse", signInURL: URL(string: "https://muse.ai")!,
        // A card's title is its plan; the section's own name stands for a sign-in without a card.
        removeTitle: { title in title.isEmpty || title == "Muse" ? "Disconnect Muse" : "Disconnect Muse (\(title))" },
        removalFailed: "MyUsage couldn’t delete this Muse sign-in from the Keychain, so the account stays connected. Choose Disconnect again, and allow it if macOS asks.",
        dashboardTitle: "Open Muse", dashboardURL: URL(string: origin)!, accent: .violet,
        removeAllTitle: "Disconnect All Muse Accounts")

    // MARK: Results

    /// A validated reading of the subscription action's answer.
    struct Subscription: Equatable, Sendable {
        /// The used share of the weekly allowance, from 0 to 100.
        let percentUsed: Double
        /// When the allowance resets; `nil` when the answer names none or one that cannot be right.
        let resetsAt: Date?
        /// The plan's name without the product's, such as `Free`.
        let plan: String?
        /// The tokens left, as muse.ai words them for paid plans, such as `2.8B`.
        let tokensLeft: String?
        /// Tokens bought on top of the plan; `nil` when the answer names none.
        var topUp: TopUp? = nil
    }

    /// Tokens bought on top of the plan, which muse.ai keeps apart from the weekly allowance.
    ///
    /// ``subscription(fromFlight:now:)`` reads them from `topupBalance`, `topupTotal`, `topupRowLabel` and
    /// `topupRowValueLabel`, as CodexBar's provider does; ``card(_:now:)`` shows them as their own row.
    struct TopUp: Equatable, Sendable {
        /// The row's name, muse.ai's own when it gives one, such as `Additional tokens`.
        let label: String
        /// The share of the bought tokens that is used, from 0 to 100.
        let usedPercent: Double
        /// What is left, as muse.ai words it, such as `1.5B tokens left`, or the balance in dollars, such as
        /// `$60.00 left`.
        let value: String
    }

    /// The single failure the decoder throws when the answer is not what MyUsage expects. It carries the rule
    /// only, never text from the answer.
    struct FormatError: Error, Equatable {
        let rule: ProviderRule
    }

    // MARK: Requests

    /// Builds the subscription request: the server action's POST, as the page itself sends it.
    ///
    /// - Parameters:
    ///   - action: The action id of the current deploy.
    ///   - cookie: The `Cookie` header value of the muse.ai sign-in.
    static func subscriptionRequest(action: String, cookie: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(origin)/")!)
        request.httpMethod = "POST"
        request.httpBody = Data(#"[{"includeAgreement":true}]"#.utf8)
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("text/x-component", forHTTPHeaderField: "Accept")
        request.setValue(action, forHTTPHeaderField: "Next-Action")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        request.setValue("same-origin", forHTTPHeaderField: "Sec-Fetch-Site")
        request.setValue("cors", forHTTPHeaderField: "Sec-Fetch-Mode")
        request.setValue("empty", forHTTPHeaderField: "Sec-Fetch-Dest")
        request.setValue("text/plain;charset=UTF-8", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Builds the request for the signed-in page, whose HTML names the script files to search.
    static func pageRequest(cookie: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(origin)/")!)
        request.httpMethod = "GET"
        request.setValue(cookie, forHTTPHeaderField: "Cookie")
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    /// Builds the request for one script file. Script files are public, so it carries no sign-in.
    ///
    /// - Parameter path: A path as ``chunkPaths(in:)`` returns it, such as `static/chunks/app.js`.
    static func chunkRequest(path: String) -> URLRequest {
        var request = URLRequest(url: URL(string: "\(origin)/_next/\(path)")!)
        request.httpMethod = "GET"
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    // MARK: Replies

    /// Whether muse.ai treats the request as signed out: 401, or a redirect to its sign-in host.
    ///
    /// A 403 is not a sign-out. muse.ai answers a visitor it does not know with 401, and refuses with 403 a
    /// request whose shape it does not accept, which no sign-in in Chrome can repair; ``MuseSession`` reports
    /// that as the status it is. A bot-challenge page is not a sign-out either.
    static func isSignedOut(_ reply: HTTPReply) -> Bool {
        guard !reply.isBotChallenge else { return false }
        return reply.status == 401 || (reply.header("Location") ?? "").hasPrefix(signInHostPrefix)
    }

    /// Whether the answer means that the action id belongs to an earlier deploy: 400, 404 or 409.
    static func isStale(_ reply: HTTPReply) -> Bool {
        !isSignedOut(reply) && !reply.isBotChallenge && [400, 404, 409].contains(reply.status)
    }

    // MARK: Finding the action

    /// The script files a text names, once each and in the order they appear.
    ///
    /// - Parameters:
    ///   - text: A page or a script file.
    ///   - limit: How many paths to collect at most. The scan of the text stops at the last one.
    /// - Returns: Paths below `/_next/`, such as `static/immutable/chunks/0_r6bk9hmz9bl.js`.
    static func chunkPaths(in text: String, limit: Int = .max) -> [String] {
        guard limit > 0, let expression = try? NSRegularExpression(pattern: #"static/(?:immutable/)?chunks/[\w~.-]+\.js"#) else {
            return []
        }
        var seen: Set<String> = []
        var paths: [String] = []
        expression.enumerateMatches(in: text, options: [], range: NSRange(text.startIndex..., in: text)) { match, _, stop in
            guard let match, let range = Range(match.range, in: text) else { return }
            let path = String(text[range])
            if seen.insert(path).inserted { paths.append(path) }
            if paths.count >= limit { stop.pointee = true }
        }
        return paths
    }

    /// The number of the module whose import preloads the settings dialog's data.
    ///
    /// The page's scripts hold `….A(<module>).then(({preloadHatchSettingsData…`; the number is what the loader
    /// table is searched for.
    static func settingsModule(in text: String) -> String? {
        matches(of: #"\.A\((\d+)\)\.then\(\(\{[^}]*Settings"#, in: text, group: 1).first
    }

    /// The script files the loader table lists for one module.
    ///
    /// - Returns: The paths of that module's entry, or `nil` when the text holds no entry for the module.
    static func loaderPaths(for module: String, in text: String) -> [String]? {
        let entry = #"[,{\[]"# + NSRegularExpression.escapedPattern(for: module)
            + #",\w+=>\{\w+\.v\(\w+=>Promise\.all\(\[([^\]]*)"#
        return matches(of: entry, in: text, group: 1).first.map { chunkPaths(in: $0) }
    }

    /// The id of the subscription action, from the script file that creates its server reference.
    static func actionID(in text: String) -> String? {
        matches(of: #""([0-9a-f]{40,})",[^"]{0,200}"fetchSubscriptionAction""#, in: text, group: 1).first
    }

    private static func matches(of pattern: String, in text: String, group: Int) -> [String] {
        guard let expression = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return expression.matches(in: text, range: range).compactMap { match in
            Range(match.range(at: group), in: text).map { String(text[$0]) }
        }
    }

    // MARK: Reading the answer

    /// Reads the subscription from the action's answer.
    ///
    /// The answer is a list of rows of the form `<hex>:<json>`. The subscription is in the row whose JSON has
    /// `"success": true`.
    ///
    /// - Parameters:
    ///   - body: The body of the action's answer.
    ///   - now: The moment a reset time is judged against.
    /// - Throws: ``FormatError`` with `muse_response` when no such row carries a percentage.
    static func subscription(fromFlight body: Data, now: Date) throws -> Subscription {
        var found: [String: Any]?
        for line in String(decoding: body, as: UTF8.self).split(separator: "\n") {
            guard let colon = line.firstIndex(of: ":"),
                  line[..<colon].allSatisfy({ $0.isHexDigit }), !line[..<colon].isEmpty,
                  let row = try? JSONSerialization.jsonObject(with: Data(line[line.index(after: colon)...].utf8)) as? [String: Any],
                  row["success"] as? Bool == true,
                  let subscription = row["subscription"] as? [String: Any] else { continue }
            found = subscription
        }
        guard let found, let usage = found["usage"] as? [String: Any],
              let percent = number(usage["percentUsed"]) else {
            throw FormatError(rule: .museResponse)
        }
        // A reset time outside this window cannot be a weekly reset, for example one given in milliseconds.
        var resetsAt: Date?
        if let seconds = number(usage["resetsAt"]) {
            let date = Date(timeIntervalSince1970: seconds)
            if date > now.addingTimeInterval(-86_400), date < now.addingTimeInterval(60 * 86_400) { resetsAt = date }
        }
        var plan = ClaudeConsole.text((found["tier"] as? [String: Any])?["name"])
        if let name = plan, name.hasPrefix("Muse ") { plan = String(name.dropFirst(5)) }
        if plan == nil, let label = ClaudeConsole.text(found["usageRowLabel"]) {
            plan = label.hasSuffix(" plan") ? String(label.dropLast(5)) : label
        }
        // `3% used (2.8B tokens left)` names the only absolute amount muse.ai reports: `2.8B`.
        let tokensLeft = ClaudeConsole.text(found["usageRowValueLabel"]).flatMap {
            matches(of: #"\(([^()]+) tokens left\)"#, in: $0, group: 1).first
        }
        return Subscription(percentUsed: min(100, max(0, percent)), resetsAt: resetsAt, plan: plan, tokensLeft: tokensLeft,
                            topUp: topUp(in: found))
    }

    /// The tokens bought on top of the plan, when the subscription gives both amounts and a total above zero.
    ///
    /// `topupRowValueLabel` such as `25% used (1.5B tokens left)` names what is left. Without that wording the
    /// balance is in millionths of a dollar, as CodexBar reads it. Called by ``subscription(fromFlight:now:)``.
    private static func topUp(in subscription: [String: Any]) -> TopUp? {
        guard let balance = number(subscription["topupBalance"]), let total = number(subscription["topupTotal"]),
              total > 0 else { return nil }
        let wording = ClaudeConsole.text(subscription["topupRowValueLabel"])
        let tokens = wording.flatMap { matches(of: #"\(([^()]+ tokens left)\)"#, in: $0, group: 1).first }
        // A balance too large for any account is not shown as money.
        let dollars = Int(exactly: max(0, balance).rounded()).map { "\(Quota.money(minor: $0, exponent: 6, currency: "USD")) left" }
        guard let value = tokens ?? wording ?? dollars else { return nil }
        return TopUp(label: ClaudeConsole.text(subscription["topupRowLabel"]) ?? "Additional tokens",
                     usedPercent: min(100, max(0, (total - balance) / total * 100)), value: value)
    }

    /// Builds the Muse card: the weekly allowance, the tokens left when muse.ai names them, and the tokens bought on
    /// top of the plan when there are any.
    ///
    /// The section is already headed "Muse", so the card is titled with the plan, such as `Free plan`, and has
    /// no title while the plan is not known.
    ///
    /// - Parameter id: The card's id: ``MuseSession/cardID(slot:)`` of the account's place. Without one the card has
    ///   the provider's id, as the popover's snapshot tests draw it.
    static func card(_ subscription: Subscription, id: String = "muse", now: Date) -> QuotaCard {
        var lines: [QuotaLine] = [.meter(label: "Weekly", usedPercent: subscription.percentUsed,
                                         value: "\(Quota.percent(subscription.percentUsed)) used",
                                         ends: subscription.resetsAt, kind: .allowance)]
        if let tokensLeft = subscription.tokensLeft { lines.append(.amount(label: "Tokens left", value: tokensLeft)) }
        // Bought tokens do not reset, so their row has no countdown; like a credit it names what is left.
        if let topUp = subscription.topUp {
            lines.append(.meter(label: topUp.label, usedPercent: topUp.usedPercent, value: topUp.value, ends: nil,
                                kind: .credit))
        }
        return QuotaCard(id: id, title: subscription.plan.map { "\($0) plan" } ?? "", badge: nil, lines: lines,
                         retrieved: now)
    }

    /// A JSON number, as a `Double`. Booleans and text are not.
    private static func number(_ value: Any?) -> Double? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
              number.doubleValue.isFinite else { return nil }
        return number.doubleValue
    }
}

// MARK: - Session

/// Owns the Muse accounts: their sign-ins, where they are kept, and the action id of muse.ai's current deploy.
///
/// It exists so that every rule about these sign-ins sits behind ``QuotaSource``. A press of Connect Muse is the
/// only moment it looks in Chrome; it then keeps one sign-in per account in the Keychain, up to eight, and reads
/// with those. One account's failure never changes another account's card. When muse.ai
/// has deployed, the stored action id is refused, and the session finds the new one in the site's script files:
/// once per read, and after a failed search not again for six hours unless the owner asks.
actor MuseSession: QuotaSource {
    /// Name of the Keychain item that holds the sign-in.
    static let secretName = "muse"
    /// Preference keys: the last card with its problem, whether a sign-in is stored, the action id that last
    /// worked, until when reads the owner did not ask for leave the search for the action alone, and what the
    /// search that set that wait ended with.
    static let readingKey = "muse-reading-v1"
    static let connectedKey = "muse-connected-v1"
    static let actionKey = "muse-action-id-v1"
    static let searchHeldUntilKey = "muse-search-held-until-v1"
    static let searchProblemKey = "muse-search-problem-v1"
    /// The accounts with their last cards and problems, each encoded on its own. Versions with one account kept
    /// that account under ``readingKey``.
    static let accountsKey = "muse-accounts-v1"
    /// The longest one request may take.
    static let requestLimit: TimeInterval = 20
    /// The longest a whole search for the action may take.
    static let discoveryLimit: TimeInterval = 60
    /// How long reads the owner did not ask for leave the search alone after one that showed that muse.ai
    /// changed: its scripts no longer name the action, or muse.ai refuses the action they name.
    static let discoveryWait: TimeInterval = 6 * 3600
    /// How long they leave it alone after a search that the network cut short. It is the schedule's own
    /// interval, so a popover that opens in between does not download the script files again.
    static let searchRetryWait: TimeInterval = 30 * 60

    /// The last card and what kept it from being refreshed, as versions with one Muse account kept them under
    /// ``readingKey``. It is read as the account in place 1 until the list of accounts is first written.
    private struct StoredReading: Codable {
        var card: QuotaCard?
        var problem: QuotaProblem?
    }

    /// One Muse account as preferences keep it: its place, its last card and what kept the card from being
    /// refreshed. It has no field for a sign-in, on purpose.
    struct StoredAccount: Codable, Equatable {
        /// The account's place, 1 to 8. Its card's id and its Keychain item follow from it.
        let slot: Int
        var card: QuotaCard?
        var problem: QuotaProblem?
    }

    /// An account a press found in Chrome: the sign-in to store, muse.ai's answer, and the profiles that hold it.
    private struct Found {
        var session: SiteCookieSession
        let subscription: MuseUsage.Subscription
        /// The sign-in of every profile that muse.ai answered alike, as Chrome holds it.
        var profiles: [SiteCookieSession]
    }

    private let defaults: UserDefaults
    private let secrets: SecretStore
    private let cookies: SiteCookieStore
    private let transport: HTTPTransport
    private let clock: @Sendable () -> Date
    /// End of a 429 wait. Reads the owner did not ask for wait until then.
    private var retryAfter: Date?
    /// Counts the Disconnects. A read remembers the count it began with and sends nothing more once it moved on,
    /// so a forgotten sign-in is not used by a read that was already on its way.
    private var generation = 0
    /// Counts the searches for the action that failed, so that a press or a refresh of several accounts searches
    /// once.
    private var searchFailures = 0

    /// - Parameters:
    ///   - defaults: Preferences holding the accounts with their last cards, the action id and the marks.
    ///   - secrets: Where the sign-ins are kept.
    ///   - cookies: Chrome's cookie store, read only inside a press.
    ///   - transport: The connection to muse.ai.
    ///   - clock: The current time, for limits and waits; tests pin it.
    init(defaults: UserDefaults, secrets: SecretStore, cookies: SiteCookieStore, transport: HTTPTransport,
         clock: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.secrets = secrets
        self.cookies = cookies
        self.transport = transport
        self.clock = clock
    }

    /// The card id of the account in a place: `muse:1` to `muse:8`.
    static func cardID(slot: Int) -> String { "muse:\(slot)" }

    /// The Keychain item of the account in a place: `muse` for the first, the item of versions with one account,
    /// and `muse:2` to `muse:8` for the others.
    static func secretName(slot: Int) -> String { slot == 1 ? secretName : "muse:\(slot)" }

    /// The place a card id names, or `nil` for an id that names no account, such as the provider's own.
    private static func slot(ofCardID id: String) -> Int? {
        guard id.hasPrefix("muse:"), let slot = Int(id.dropFirst(5)),
              (1...ProviderLimits.accounts).contains(slot) else { return nil }
        return slot
    }

    // MARK: QuotaSource

    func snapshot() async -> ProviderSnapshot { current() }

    /// The Chrome cookie-file token, so ``ProviderModel`` can watch for a sign-in after a press found none. It reads
    /// no cookie, so it carries no `interactive` flag and shows no Keychain prompt.
    func signInStamp() async -> String? { cookies.stamp() }

    /// The press of Connect Muse: each Chrome profile's sign-in is asked, and every account muse.ai accepts gets a
    /// card of its own, up to eight.
    ///
    /// Two sign-ins that muse.ai answers alike, moments apart, belong to one account; the first profile's is kept.
    /// ``places(for:since:)`` decides which account each found one renews or whether it is new. An account that no
    /// profile holds any more stays as it is.
    func connect(now: Date) async -> ProviderOutcome {
        let sessions: [SiteCookieSession]
        do {
            sessions = try await cookies.sessions(host: MuseUsage.host, required: nil, only: nil, interactive: true,
                                                  now: now)
        } catch ChromeStoreError.permissionNeeded {
            return ended(.permissionNeeded)
        } catch ChromeStoreError.dataBlocked {
            return ended(.chromeDataBlocked)
        } catch {
            return ended(.unexpected(code: storeErrorCode(error)))
        }
        let started = generation
        var found: [Found] = []
        var firstProblem: QuotaProblem?
        var unchecked = 0
        var mayDiscover = true
        // Each profile's sign-in is tried in turn; a signed-out one does not hide a working one.
        for chrome in sessions {
            guard chrome.header(now: clock()) != nil else { continue }
            // The sign-in in hand: a cookie a reply renews replaces the one Chrome gave, and that is what is stored.
            var session = chrome
            let failures = searchFailures
            let reading = await read(&session, mayDiscover: mayDiscover, since: started, otherwise: nil)
            // One failed search is enough for a press: the next profile's would find the same.
            if searchFailures != failures { mayDiscover = false }
            switch reading {
            case .signedOut:
                continue
            case .stopped:
                // Disconnect Muse ran while the press read: nothing is stored.
                return ProviderOutcome(snapshot: current())
            case .problem(let problem):
                firstProblem = firstProblem ?? problem
                unchecked += 1
            case .subscription(let subscription):
                if let index = found.firstIndex(where: { $0.subscription == subscription }) {
                    found[index].profiles.append(chrome)
                } else {
                    found.append(Found(session: session, subscription: subscription, profiles: [chrome]))
                }
            }
        }
        guard !found.isEmpty else { return ended(firstProblem.map { .problem($0) } ?? .noSignIn) }
        guard let places = await places(for: found, since: started) else { return ProviderOutcome(snapshot: current()) }

        var added = 0, renewed = 0, overLimit = 0
        var events: [ProviderEvent] = []
        for (index, account) in found.enumerated() {
            guard let slot = places[index] else { overLimit += 1; continue }
            let earlier = accounts().first { $0.slot == slot }
            // The record is written first and the sign-in second, so no sign-in is kept that nothing shows.
            update { accounts in
                accounts.removeAll { $0.slot == slot }
                accounts.append(StoredAccount(slot: slot, card: MuseUsage.card(account.subscription, id: Self.cardID(slot: slot),
                                                                               now: clock()), problem: nil))
            }
            do {
                try secrets.save(try JSONEncoder().encode(account.session), account: Self.secretName(slot: slot),
                                 label: "MyUsage Muse session")
            } catch {
                // Nothing of the new sign-in is kept, so neither is its reading. An account that was there keeps its
                // last card and shows that its sign-in ended, as an existing Console account does: the card belongs
                // to whatever the Keychain still holds, and its Disconnect can remove that. A new place stays free.
                update { accounts in
                    accounts.removeAll { $0.slot == slot }
                    if let earlier { accounts.append(StoredAccount(slot: slot, card: earlier.card, problem: .signInEnded)) }
                }
                return ended(.unexpected(code: storeErrorCode(error)))
            }
            if earlier == nil { added += 1 } else { renewed += 1 }
            if let position = position(of: slot) { events.append(ProviderEvent(account: position, code: .ready, detail: nil)) }
        }
        // muse.ai answered, so a wait that an earlier 429 asked for is over.
        if added + renewed > 0 { retryAfter = nil }
        // The press ends in exactly one result: the first of this list that applies.
        let result: ConnectResult
        if added + renewed == 0 {
            result = .overLimit(count: overLimit)
        } else if overLimit == 0, unchecked == 0 {
            result = .connected
        } else if added > 0 {
            result = .added(count: added, overLimit: overLimit, unchecked: unchecked)
        } else if overLimit > 0 {
            result = .overLimit(count: overLimit)
        } else {
            result = .renewed(count: renewed, unchecked: unchecked)
        }
        if events.isEmpty {
            events = [result.event]
        } else if let firstProblem {
            // A press that stored accounts still says why another sign-in could not be checked.
            events.append(ProviderEvent(account: nil, code: firstProblem.logCode, detail: firstProblem.logDetail))
        }
        return ProviderOutcome(snapshot: current(), events: events, result: result)
    }

    /// Decides the place of each account a press found.
    ///
    /// A found account renews the stored account whose cookies a profile of it holds, or whose stored sign-in
    /// muse.ai still answers alike. Failing that it takes the place of an account whose sign-in ended, as the one
    /// account did before, so a renewal adds no second card; then a free place. A stored account whose read fails
    /// otherwise keeps its place, because whose account it is cannot be told. Called by ``connect(now:)``.
    ///
    /// - Returns: The place of each found account in their order, `nil` for one the limit of eight leaves out, or
    ///   `nil` as a whole when Disconnect ran meanwhile.
    private func places(for found: [Found], since started: Int) async -> [Int?]? {
        var places = [Int?](repeating: nil, count: found.count)
        var free: [Int] = []
        func unplaced(_ matches: (Found) -> Bool) -> Int? { found.indices.first { places[$0] == nil && matches(found[$0]) } }
        for account in accounts() {
            // An item that is gone, cannot be read or holds only expired cookies is a sign-in that ended.
            guard let data = try? secrets.load(Self.secretName(slot: account.slot)),
                  var stored = try? JSONDecoder().decode(SiteCookieSession.self, from: data),
                  stored.header(now: clock()) != nil else { free.append(account.slot); continue }
            // The same sign-in: a profile holds the cookies this account stores.
            let cookies = stored.cookies.map { [$0.name, $0.value] }
            if let index = unplaced({ $0.profiles.contains { $0.cookies.map { [$0.name, $0.value] } == cookies } }) {
                places[index] = account.slot
                continue
            }
            // The same account: muse.ai still accepts the stored sign-in and answers as for a found one.
            let kept = stored
            let reading = await read(&stored, mayDiscover: false, since: started, otherwise: account.problem)
            guard generation == started else { return nil }
            if stored != kept { keep(stored, slot: account.slot) }
            switch reading {
            case .subscription(let subscription):
                if let index = unplaced({ $0.subscription == subscription }) {
                    places[index] = account.slot
                } else {
                    // Another account, which no profile holds any more: its card is brought up to date.
                    update { accounts in
                        guard let at = accounts.firstIndex(where: { $0.slot == account.slot }) else { return }
                        accounts[at].card = MuseUsage.card(subscription, id: Self.cardID(slot: account.slot), now: clock())
                        accounts[at].problem = nil
                    }
                }
            case .signedOut:
                free.append(account.slot)
            case .problem, .stopped:
                break
            }
        }
        let taken = Set(accounts().map(\.slot))
        free += (1...ProviderLimits.accounts).filter { !taken.contains($0) }
        for index in found.indices where places[index] == nil && !free.isEmpty {
            places[index] = free.removeFirst()
        }
        return places
    }

    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderOutcome(snapshot: current()) }
        var events: [ProviderEvent] = []
        // After a failed search the schedule and the popover wait; Refresh always may search, once.
        var mayDiscover = trigger == .refresh || searchIsDue()
        for account in accounts() {
            let slot = account.slot
            // A 429 holds back every read the owner did not ask for.
            if let retryAfter, clock() < retryAfter, trigger != .refresh {
                events += finish(slot, .unavailable(status: "429"))
                continue
            }
            let stored: Data?
            do { stored = try secrets.load(Self.secretName(slot: slot)) }
            // Only Connect Muse stores the sign-in anew; Refresh cannot get past a Keychain that would have to ask.
            catch VaultError.locked { events += finish(slot, .keychainLocked); continue }
            catch { events += finish(slot, .unexpected(code: storeErrorCode(error))); continue }
            // An item that is gone, cannot be understood or holds only expired cookies is a sign-in that ended.
            guard let stored, let kept = try? JSONDecoder().decode(SiteCookieSession.self, from: stored),
                  kept.header(now: clock()) != nil else { events += finish(slot, .signInEnded); continue }
            let started = generation
            var session = kept
            let failures = searchFailures
            let reading = await read(&session, mayDiscover: mayDiscover, since: started, otherwise: account.problem)
            // One failed search is enough for a refresh: the next account's would find the same.
            if searchFailures != failures { mayDiscover = false }
            // A cookie muse.ai renewed is kept whatever the read came to, so the stored sign-in lasts as Chrome's does.
            // A Disconnect of another account during the read does not drop it; this account's own forgot its sign-in.
            if session != kept, accounts().contains(where: { $0.slot == slot }) { keep(session, slot: slot) }
            // A Disconnect may have run while a request was on its way; then the read stopped and its result is
            // dropped.
            guard generation == started else { continue }
            switch reading {
            case .subscription(let subscription):
                // muse.ai answered, so a wait that an earlier 429 asked for is over.
                retryAfter = nil
                update { accounts in
                    guard let at = accounts.firstIndex(where: { $0.slot == slot }) else { return }
                    accounts[at].card = MuseUsage.card(subscription, id: Self.cardID(slot: slot), now: clock())
                    accounts[at].problem = nil
                }
                if let position = position(of: slot) { events.append(ProviderEvent(account: position, code: .ready, detail: nil)) }
            case .signedOut:
                events += finish(slot, .signInEnded)
            case .problem(let problem):
                events += finish(slot, problem)
            case .stopped:
                continue
            }
        }
        return ProviderOutcome(snapshot: current(), events: events)
    }

    /// Forgets one account, or every account for an id that names none, such as the provider's own.
    ///
    /// The sign-in goes first: an account whose sign-in the Keychain keeps stays, so that its Disconnect is still
    /// offered. Forgetting all also deletes the items of places no readable record names.
    func remove(_ id: String) async -> RemovalOutcome {
        let slots = Self.slot(ofCardID: id).map { [$0] } ?? Array(1...ProviderLimits.accounts)
        for slot in slots {
            do {
                try secrets.delete(Self.secretName(slot: slot))
            } catch {
                return RemovalOutcome(snapshot: current(),
                                      kept: ProviderEvent(account: position(of: slot), code: .unexpected,
                                                          detail: "error=\(storeErrorCode(error))"))
            }
            // A read that is on its way stops at its next request.
            generation += 1
            update { $0.removeAll { $0.slot == slot } }
        }
        if accounts().isEmpty { retryAfter = nil }
        return RemovalOutcome(snapshot: current())
    }

    // MARK: One read

    private enum Reading {
        case subscription(MuseUsage.Subscription)
        case signedOut
        case problem(QuotaProblem)
        /// Muse was disconnected while the read was on its way, and the read sent nothing more.
        case stopped
    }

    /// Asks for the subscription with the stored action id, and finds the action again when that id is stale.
    ///
    /// - Parameters:
    ///   - session: The sign-in sent. A cookie a reply renews replaces it in place.
    ///   - mayDiscover: Whether a search for the action may run when the stored id is refused or missing.
    ///   - started: The count of Disconnects when the read began. Once it moved on, the read sends nothing more.
    ///   - fallback: The account's own problem. A read that may not search repeats it when the held-back search
    ///     stored none, for a wait an earlier version set, and when it is an ended sign-in and no id is known.
    private func read(_ session: inout SiteCookieSession, mayDiscover: Bool, since started: Int,
                      otherwise fallback: QuotaProblem?) async -> Reading {
        let changed = QuotaProblem.formatChanged(rule: ProviderRule.museAction.rawValue)
        // While a failed search holds the next one back, a read repeats what that search ended with. A wait that an
        // earlier version set has no problem beside it; the card's own stands in for it.
        let cannotSearch = Reading.problem(heldSearchProblem() ?? fallback ?? changed)
        if let action = defaults.string(forKey: Self.actionKey) {
            switch await ask(action: action, session: &session, since: started) {
            case .stale: break
            case .settled(let reading): return reading
            }
            guard mayDiscover else { return cannotSearch }
        } else {
            // Without an id and a search nothing is asked, so a sign-in that ended stays ended. Naming the search
            // instead would take away Connect Muse, the only button that renews the sign-in.
            guard mayDiscover else { return fallback == .signInEnded ? .signedOut : cannotSearch }
            // No id is known yet. A visitor muse.ai does not know gets its public page with status 200, in which
            // a search finds nothing and would end as "changed its data". So the sign-in is checked first, with
            // an id no build has: only a sign-in muse.ai accepts gets past the 401.
            switch await ask(action: MuseUsage.unknownAction, session: &session, since: started) {
            case .settled(.signedOut):
                return .signedOut
            case .settled(.stopped):
                return .stopped
            case .settled(.problem(.offline)):
                return .problem(.offline)
            case .settled(.problem(.unavailable(let status))) where status == "challenge" || status == "429":
                return .problem(.unavailable(status: status))
            default:
                // Refused as unknown, as expected, or answered in any other way: the search decides.
                break
            }
        }
        // Disconnect may have run while the request was on its way: the search would go on with a forgotten sign-in.
        guard generation == started else { return .stopped }
        defaults.removeObject(forKey: Self.actionKey)
        let action: String
        switch await discover(session: &session, since: started) {
        case .signedOut: return .signedOut
        case .stopped: return .stopped
        case .problem(let problem):
            // A search that failed holds the next one back, whatever made it fail.
            holdSearch(after: problem)
            return .problem(problem)
        case .action(let found): action = found
        }
        switch await ask(action: action, session: &session, since: started) {
        case .stale, .settled(.problem(.unavailable(status: "403"))):
            // The action that was just found is refused as well: the site changed more than its id.
            holdSearch(after: changed)
            return .problem(changed)
        case .settled(let reading):
            switch reading {
            case .subscription:
                // The id is kept only once a subscription came back with it.
                defaults.set(action, forKey: Self.actionKey)
                defaults.removeObject(forKey: Self.searchHeldUntilKey)
                defaults.removeObject(forKey: Self.searchProblemKey)
            case .problem(let problem):
                // The id was found and its answer was not: without a kept id the next read would search again.
                holdSearch(after: problem)
            case .signedOut, .stopped:
                break
            }
            return reading
        }
    }

    /// Holds back the next search that the owner does not ask for.
    ///
    /// Without it every scheduled read and every opening of the popover would download muse.ai's script files
    /// again for as long as the search keeps failing. The wait is six hours after a search that showed that
    /// muse.ai changed, and half an hour after one that the network cut short. The search's own problem is kept
    /// beside the wait, because the card's problem may come from somewhere else: a press does not store its
    /// problem on the card, and a Keychain problem during the wait replaces it.
    private func holdSearch(after problem: QuotaProblem) {
        var wait = Self.searchRetryWait
        if case .formatChanged = problem { wait = Self.discoveryWait }
        searchFailures += 1
        defaults.set(clock().addingTimeInterval(wait), forKey: Self.searchHeldUntilKey)
        if let data = try? JSONEncoder().encode(problem) { defaults.set(data, forKey: Self.searchProblemKey) }
    }

    /// What the search that holds the next one back ended with; `nil` when no search stored its problem.
    private func heldSearchProblem() -> QuotaProblem? {
        defaults.data(forKey: Self.searchProblemKey).flatMap { try? JSONDecoder().decode(QuotaProblem.self, from: $0) }
    }

    /// Whether a read the owner did not ask for may search for the action: not while a failed search holds it back.
    private func searchIsDue() -> Bool {
        guard let until = defaults.object(forKey: Self.searchHeldUntilKey) as? Date else { return true }
        return clock() >= until
    }

    /// Holds back the reads the owner did not ask for until the wait a 429 asked for has passed.
    ///
    /// Of two waits the later end holds. A read that gets a subscription ends the wait, in
    /// ``refresh(_:now:)`` and ``connect(now:)``.
    private func holdReads(until end: Date?) {
        guard let end else { return }
        retryAfter = max(retryAfter ?? end, end)
    }

    private enum Asked {
        /// The action id belongs to an earlier deploy.
        case stale
        case settled(Reading)
    }

    /// Sends the subscription request with one action id and sorts its reply.
    ///
    /// - Parameters:
    ///   - session: The sign-in sent. A cookie the reply renews replaces it in place.
    ///   - started: The count of Disconnects when the read began; a Disconnect since then sends nothing.
    private func ask(action: String, session: inout SiteCookieSession, since started: Int) async -> Asked {
        guard generation == started else { return .settled(.stopped) }
        // A sign-in whose cookies expired meanwhile is one muse.ai would not accept.
        guard let cookie = session.header(now: clock()) else { return .settled(.signedOut) }
        let reply: HTTPReply
        do { reply = try await transport.send(MuseUsage.subscriptionRequest(action: action, cookie: cookie),
                                              timeout: Self.requestLimit) }
        catch { return .settled(.problem(.offline)) }
        session = session.renewed(by: reply.cookies, now: clock())
        if reply.isBotChallenge { return .settled(.problem(.unavailable(status: "challenge"))) }
        if MuseUsage.isSignedOut(reply) { return .settled(.signedOut) }
        if MuseUsage.isStale(reply) { return .stale }
        switch reply.status {
        case 200:
            do { return .settled(.subscription(try MuseUsage.subscription(fromFlight: reply.body, now: clock()))) }
            catch { return .settled(.problem(.formatChanged(rule: ProviderRule.museResponse.rawValue))) }
        case 429:
            holdReads(until: CodeRabbitSession.retryDate(reply.header("Retry-After"), now: clock()))
            return .settled(.problem(.unavailable(status: "429")))
        default:
            return .settled(.problem(.unavailable(status: "\(reply.status)")))
        }
    }

    // MARK: Finding the action

    private enum Discovery {
        case action(String)
        case signedOut
        case problem(QuotaProblem)
        /// Muse was disconnected during the search, which then fetched nothing more.
        case stopped
    }

    /// Finds the action id of muse.ai's current deploy in the site's script files.
    ///
    /// ```
    /// GET / (signed in) ──▶ the page's script files, 8 at a time ──▶ the id beside "fetchSubscriptionAction"
    ///        └─ in none of them ──▶ the settings module's number ──▶ its entry in the loader table
    ///                           ──▶ that entry's script files ──▶ the id
    /// ```
    ///
    /// muse.ai's builds since December 2026 name the action in one of the page's own files. Earlier builds named it
    /// in the settings module, which is loaded later, so its files are fetched only when the page's files lack it.
    ///
    /// A search that read every file and found no action ends as `muse_action`, and so does one that met a page
    /// longer than 2 MB or read more than 12 MB of script text. A search that the network kept
    /// a file from ends as that network problem: it says nothing about muse.ai's build. Either way
    /// ``read(_:mayDiscover:since:)`` holds the next search back for a while. A Disconnect during the search
    /// stops it before its next batch of script files.
    private func discover(session: inout SiteCookieSession, since started: Int) async -> Discovery {
        let failed = Discovery.problem(.formatChanged(rule: ProviderRule.museAction.rawValue))
        let deadline = clock().addingTimeInterval(Self.discoveryLimit)
        // The latest end of a wait that a 429 on the page or on a script file asked for. It holds back the reads
        // the owner did not ask for, as one on the action does, whatever the search ends with.
        var waitAsked: Date?
        defer { holdReads(until: waitAsked) }
        guard let cookie = session.header(now: clock()) else { return .signedOut }
        let page: HTTPReply
        do {
            page = try await transport.send(MuseUsage.pageRequest(cookie: cookie), timeout: Self.requestLimit,
                                            maxBytes: MuseUsage.pageByteLimit)
        } catch TransportError.tooLarge {
            return failed
        } catch {
            return .problem(.offline)
        }
        session = session.renewed(by: page.cookies, now: clock())
        if page.isBotChallenge { return .problem(.unavailable(status: "challenge")) }
        if MuseUsage.isSignedOut(page) { return .signedOut }
        if page.status == 429 { waitAsked = CodeRabbitSession.retryDate(page.header("Retry-After"), now: clock()) }
        guard page.status == 200 else { return .problem(.unavailable(status: "\(page.status)")) }

        let paths = MuseUsage.chunkPaths(in: String(decoding: page.body, as: UTF8.self), limit: MuseUsage.pageChunkLimit)
        var text = ""
        // What the search has read of script files, the settings module's included.
        var bytesRead = 0
        // The first script file the network kept back. With one, a search that finds nothing proves nothing.
        var keptBack: QuotaProblem?
        for start in stride(from: 0, to: paths.count, by: MuseUsage.batchSize) {
            guard clock() < deadline else { return .problem(.offline) }
            guard generation == started else { return .stopped }
            let batch = await chunks(Array(paths[start..<min(start + MuseUsage.batchSize, paths.count)]))
            keptBack = keptBack ?? batch.keptBack
            waitAsked = [waitAsked, batch.retryAfter].compactMap { $0 }.max()
            bytesRead += batch.bodies.reduce(0) { $0 + $1.utf8.count }
            // More text than any build's scripts hold means the search has gone wrong.
            guard bytesRead <= MuseUsage.discoveryByteLimit else { return failed }
            for body in batch.bodies {
                if let action = MuseUsage.actionID(in: body) { return .action(action) }
            }
            text += "\n" + batch.bodies.joined(separator: "\n")
        }
        // No file of the page names the action: it may be in the settings module, as in earlier builds.
        let settings = MuseUsage.settingsModule(in: text).flatMap { MuseUsage.loaderPaths(for: $0, in: text) } ?? []
        let settingsPaths = Array(settings.prefix(MuseUsage.settingsChunkLimit))
        for start in stride(from: 0, to: settingsPaths.count, by: MuseUsage.batchSize) {
            guard clock() < deadline else { return .problem(.offline) }
            guard generation == started else { return .stopped }
            let batch = await chunks(Array(settingsPaths[start..<min(start + MuseUsage.batchSize, settingsPaths.count)]))
            keptBack = keptBack ?? batch.keptBack
            waitAsked = [waitAsked, batch.retryAfter].compactMap { $0 }.max()
            bytesRead += batch.bodies.reduce(0) { $0 + $1.utf8.count }
            // A batch that takes the search past its limit is not searched, as with the page's files.
            guard bytesRead <= MuseUsage.discoveryByteLimit else { return failed }
            for body in batch.bodies {
                if let action = MuseUsage.actionID(in: body) { return .action(action) }
            }
        }
        // Nothing was found. With every file read, the site changed; with a file kept back, that is not known.
        guard let keptBack else { return failed }
        return .problem(keptBack)
    }

    /// A batch of script files: their texts in the order asked for, why one is missing when the network kept
    /// it back, and until when a 429 among them asked MyUsage to wait.
    private struct Batch {
        var bodies: [String]
        var keptBack: QuotaProblem?
        var retryAfter: Date?
    }

    /// Fetches script files together, without the sign-in.
    ///
    /// A file that is too long, or that muse.ai does not have, counts as empty and the search goes on without
    /// it. A file the network kept back (no reply, a robot check, 429 or a server error) is empty too and is
    /// reported, because a search that missed a file for such a reason says nothing about muse.ai's build.
    private func chunks(_ paths: [String]) async -> Batch {
        await withTaskGroup(of: (Int, String, QuotaProblem?, Date?).self) { group in
            for (index, path) in paths.enumerated() {
                group.addTask { [transport, clock] in
                    let reply: HTTPReply
                    do {
                        reply = try await transport.send(MuseUsage.chunkRequest(path: path), timeout: Self.requestLimit,
                                                         maxBytes: MuseUsage.chunkByteLimit)
                    } catch TransportError.tooLarge {
                        return (index, "", nil, nil)
                    } catch {
                        return (index, "", .offline, nil)
                    }
                    if reply.isBotChallenge { return (index, "", .unavailable(status: "challenge"), nil) }
                    switch reply.status {
                    case 200:
                        return (index, String(decoding: reply.body, as: UTF8.self), nil, nil)
                    case 429:
                        return (index, "", .unavailable(status: "429"),
                                CodeRabbitSession.retryDate(reply.header("Retry-After"), now: clock()))
                    case 500...599:
                        return (index, "", .unavailable(status: "\(reply.status)"), nil)
                    default:
                        return (index, "", nil, nil)
                    }
                }
            }
            var batch = Batch(bodies: Array(repeating: "", count: paths.count), keptBack: nil, retryAfter: nil)
            var failures: [Int: QuotaProblem] = [:]
            for await (index, body, failure, wait) in group {
                batch.bodies[index] = body
                failures[index] = failure
                batch.retryAfter = [batch.retryAfter, wait].compactMap { $0 }.max()
            }
            // The first in the order of the paths, so that the same replies always name the same failure.
            batch.keptBack = failures.keys.min().flatMap { failures[$0] }
            return batch
        }
    }

    // MARK: What is kept

    /// Keeps the sign-in of one account after muse.ai renewed one of its cookies.
    ///
    /// A Keychain that fails here changes nothing: the stored sign-in works for as long as muse.ai accepts it.
    private func keep(_ session: SiteCookieSession, slot: Int) {
        guard let data = try? JSONEncoder().encode(session) else { return }
        try? secrets.save(data, account: Self.secretName(slot: slot), label: "MyUsage Muse session")
    }

    /// The stored accounts in the order of their places.
    ///
    /// Each is decoded on its own, so one that this version cannot read does not hide the others. Before the first
    /// list is written, the one account of earlier versions stands in place 1, with its card under the place's id.
    private func accounts() -> [StoredAccount] {
        if let list = defaults.array(forKey: Self.accountsKey) as? [Data] {
            return list.compactMap { try? JSONDecoder().decode(StoredAccount.self, from: $0) }.sorted { $0.slot < $1.slot }
        }
        guard defaults.bool(forKey: Self.connectedKey) else { return [] }
        let legacy = defaults.data(forKey: Self.readingKey).flatMap { try? JSONDecoder().decode(StoredReading.self, from: $0) }
        let card = legacy?.card.map {
            QuotaCard(id: Self.cardID(slot: 1), title: $0.title, badge: $0.badge, lines: $0.lines, retrieved: $0.retrieved)
        }
        return [StoredAccount(slot: 1, card: card, problem: legacy?.problem)]
    }

    /// Changes the stored accounts in one step, so that nothing can run between their read and their write.
    ///
    /// The mark that Muse is connected follows the list: it is set while any account is stored. The reading of
    /// versions with one account goes once the list holds it.
    private func update(_ change: (inout [StoredAccount]) -> Void) {
        var accounts = accounts()
        change(&accounts)
        if accounts.isEmpty {
            // The mark goes first: a stop in between leaves Muse disconnected, not connected without a card.
            defaults.removeObject(forKey: Self.connectedKey)
            defaults.removeObject(forKey: Self.accountsKey)
        } else {
            defaults.set(accounts.compactMap { try? JSONEncoder().encode($0) }, forKey: Self.accountsKey)
            defaults.set(true, forKey: Self.connectedKey)
        }
        defaults.removeObject(forKey: Self.readingKey)
    }

    /// The account's position in the section, counted from 1, for the log line.
    private func position(of slot: Int) -> Int? { accounts().firstIndex { $0.slot == slot }.map { $0 + 1 } }

    /// The cards and problems as the section shows them. Cards of one plan carry their place, as `Free plan · 2`.
    private func current() -> ProviderSnapshot {
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderSnapshot() }
        var cards: [QuotaCard] = []
        var problems: [String: QuotaProblem] = [:]
        for account in accounts() {
            guard let card = account.card else { continue }
            cards.append(card)
            problems[card.id] = account.problem
        }
        for (title, group) in Dictionary(grouping: cards.indices, by: { cards[$0].title }) where group.count > 1 {
            for index in group {
                cards[index].title = (title.isEmpty ? MuseUsage.text.name : title) + " · " + cards[index].id.dropFirst(5)
            }
        }
        return ProviderSnapshot(cards: cards, problems: problems, connected: true)
    }

    /// A press that ended before any account was stored: its result, the state to show and its log event.
    private func ended(_ result: ConnectResult) -> ProviderOutcome {
        ProviderOutcome(snapshot: current(), events: [result.event], result: result)
    }

    /// A read of one account that could not refresh it: the card keeps its last reading and gets this problem.
    ///
    /// - Returns: The read's log event.
    private func finish(_ slot: Int, _ problem: QuotaProblem) -> [ProviderEvent] {
        update { accounts in
            guard let at = accounts.firstIndex(where: { $0.slot == slot }) else { return }
            accounts[at].problem = problem
        }
        return position(of: slot).map { [ProviderEvent(account: $0, code: problem.logCode, detail: problem.logDetail)] } ?? []
    }
}
