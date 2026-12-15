import Foundation

/// Stored identity of one isolated Antigravity CLI profile (UUID directory name plus optional email reported by `agy`).
///
/// Kept in preferences under ``AntigravityQuota/profileKey``. Holds no OAuth tokens — `agy` stores credentials
/// inside the profile's own `0700` `HOME` directory.
struct AntigravityProfile: Codable, Equatable, Sendable {
    let id: UUID
    let email: String?

    /// Reads the persisted profile from preferences, or `nil` when none is stored or unreadable.
    static func load(from defaults: UserDefaults) -> AntigravityProfile? {
        defaults.data(forKey: AntigravityQuota.profileKey).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }

    /// True when preferences contain an entry under ``AntigravityQuota/profileKey`` that failed to decode.
    static func hasCorruptProfile(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: AntigravityQuota.profileKey) != nil && load(from: defaults) == nil
    }
}

/// Validates the Google OAuth URL, logged-in email and pasted callback code/URL exchanged with `agy acp --login`.
///
/// Follows OpenUsage's `AntigravityLogin` (`robinebers/openusage@a22a1cf6`, MIT) so only strict Google OAuth URLs
/// targeting `https://antigravity.google/oauth-callback` are opened or shown.
enum AntigravityLogin {
    /// Extracts and validates the first complete Google OAuth authorization URL line from `agy` stdout.
    ///
    /// Only lines terminated by `\n` are inspected so a half-written URL is never read prematurely.
    ///
    /// - Parameter output: Accumulated stdout bytes from `agy acp --login --disable-telemetry`.
    /// - Returns: The validated Google OAuth URL, or `nil` if no `/o/oauth2/` line has arrived yet.
    /// - Throws: ``AntigravityCLIError/invalidAuthURL`` when a line contains `/o/oauth2/` but fails strict validation.
    static func authorizationURL(in output: Data) throws -> URL? {
        for line in String(decoding: output, as: UTF8.self).components(separatedBy: "\n").dropLast() {
            let text = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.contains("/o/oauth2/") else { continue }
            guard let url = URL(string: text, encodingInvalidCharacters: false),
                  url.scheme == "https", url.host == "accounts.google.com", url.port == nil,
                  url.user == nil, url.password == nil, url.fragment == nil,
                  ["/o/oauth2/auth", "/o/oauth2/v2/auth"].contains(url.path),
                  let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  items.filter({ $0.name == "redirect_uri" }).map(\.value) == ["https://antigravity.google/oauth-callback"] else {
                throw AntigravityCLIError.invalidAuthURL
            }
            return url
        }
        return nil
    }

    /// Reads the signed-in email from `Logged in as <email>.` in `agy` stdout, or `nil` when absent or malformed.
    static func email(in output: Data) -> String? {
        for line in String(decoding: output, as: UTF8.self).split(whereSeparator: \.isNewline) {
            guard line.hasPrefix("Logged in as "), line.hasSuffix(".") else { continue }
            let address = line.dropFirst("Logged in as ".count).dropLast()
            guard address.count <= 254, !address.contains(where: \.isWhitespace),
                  address.split(separator: "@", omittingEmptySubsequences: false).count == 2,
                  !address.hasPrefix("@"), !address.hasSuffix("@") else { return nil }
            return String(address)
        }
        return nil
    }

    /// Trims and validates a pasted OAuth authorization code or callback URL before sending it verbatim to `agy`.
    ///
    /// - Returns: The trimmed single-line value, or `nil` when empty, multi-line, or longer than 8192 UTF-8 bytes.
    static func validatedCode(_ value: String) -> String? {
        let code = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty, code.utf8.count <= 8192, !code.contains(where: \.isNewline) else { return nil }
        return code
    }
}

/// Parses `agy usage --json` output into Antigravity cards, matching OpenUsage's `AntigravityUsageMapper`
/// (`robinebers/openusage@a22a1cf6`, MIT).
///
/// MyUsage invokes the official `agy` CLI only at sign-in and on manual Refresh (never on timers, launch, wake, or
/// popover open), following Google's official guidance (`google-antigravity/antigravity-cli#2053`).
enum AntigravityUsage {
    /// Status code logged when `agy` is missing or older than 1.5.22.
    static let cliMissing = "cli_missing"
    /// Status code logged when `agy` fails to complete a command or profile setup.
    static let cliFailed = "cli_failed"

    /// The words and behaviour flags of the Antigravity section.
    static let text = ProviderText(
        name: "Antigravity", logName: "antigravity", subtitle: "Usage limits", button: "Connect Antigravity",
        invitation: "MyUsage reads your Antigravity limits through Google’s official agy CLI when you open MyUsage and when you press Refresh.",
        addHint: nil, signInTitle: "Install Antigravity CLI",
        signInURL: URL(string: "https://antigravity.google/docs/cli/getting-started")!,
        removeTitle: { _ in "Disconnect Antigravity" },
        removalFailed: "MyUsage couldn’t remove the private Antigravity sign-in folder, so the connection stays. Choose Disconnect Antigravity again.",
        accent: .green, removesWholeProvider: true, refreshesAutomatically: false,
        popoverRefreshInterval: 5 * 60,
        pressProgress: "Starting Antigravity sign-in…")

    /// The two quota windows reported by `agy usage --json`.
    enum Window: String, CaseIterable, Sendable {
        case weekly
        case fiveHour = "5h"
    }

    /// One of the five known Antigravity quota metrics supported by OpenUsage (`AntigravityMetric.all`).
    struct Metric: Equatable, Sendable {
        let id: String
        let window: Window
        let groupID: String
        let groupName: String
        let rowLabel: String

        static let all: [Metric] = [
            Metric(id: "gemini-weekly", window: .weekly, groupID: "gemini", groupName: "Gemini Models", rowLabel: "Weekly"),
            Metric(id: "gemini-5h", window: .fiveHour, groupID: "gemini", groupName: "Gemini Models", rowLabel: "5-hour"),
            Metric(id: "gemini-argon-wtu-weekly", window: .weekly, groupID: "argon", groupName: "Gemini 4 Argon", rowLabel: "Argon Weekly"),
            Metric(id: "3p-weekly", window: .weekly, groupID: "3p", groupName: "Claude and GPT models", rowLabel: "Weekly"),
            Metric(id: "3p-5h", window: .fiveHour, groupID: "3p", groupName: "Claude and GPT models", rowLabel: "5-hour")
        ]
    }

    /// One decoded limit of one group.
    struct Bucket: Equatable, Sendable {
        let metricID: String
        let window: Window
        let label: String
        /// Share left, 0 to 1.
        let remaining: Double
        /// When the limit resets; `nil` when absent or Unix epoch (`1970-01-01T00:00:00Z` for unused windows).
        let resets: Date?
    }

    /// A card group of Antigravity limits in deterministic display order.
    struct Group: Equatable, Sendable {
        /// Card id suffix after `antigravity:` (`gemini`, `argon`, or `3p`).
        let id: String
        let name: String
        let buckets: [Bucket]
    }

    // MARK: Reply decoding

    /// Decodes `agy usage --json` stdout into ordered model-group cards.
    ///
    /// Matches OpenUsage's `AntigravityUsageMapper`: unknown bucket IDs and `disabled == true` buckets are skipped;
    /// enabled known buckets require `remaining_fraction` in `0...1`, a matching `window`, and a valid ISO 8601
    /// `reset_time` if present (with Unix epoch mapped to `nil`). Duplicate known IDs or zero known buckets return
    /// `nil` (`formatChanged(rule: "antigravity_response")`).
    ///
    /// - Parameter body: Raw stdout bytes from `agy usage --json`.
    /// - Returns: Ordered groups with at least one bucket each, or `nil` if the payload is invalid.
    static func groups(from body: Data) -> [Group]? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let response = try? decoder.decode(CLIResponse.self, from: body),
              response.status == "SUCCESS", response.command.name == "usage" else {
            return nil
        }
        let reported = response.command.data.groups.flatMap(\.buckets).compactMap(\.bucket)
        var byID: [String: Bucket] = [:]
        for bucket in reported {
            // Reject duplicate known metric IDs, matching OpenUsage's lines.count == reported.count check.
            if byID[bucket.metricID] != nil { return nil }
            byID[bucket.metricID] = bucket
        }
        guard !byID.isEmpty else { return nil }
        let orderedGroups: [(id: String, name: String)] = [
            ("gemini", "Gemini Models"),
            ("argon", "Gemini 4 Argon"),
            ("3p", "Claude and GPT models")
        ]
        var groups: [Group] = []
        for spec in orderedGroups {
            let buckets = Metric.all
                .filter { $0.groupID == spec.id }
                .compactMap { byID[$0.id] }
            if !buckets.isEmpty {
                groups.append(Group(id: spec.id, name: spec.name, buckets: buckets))
            }
        }
        return groups.isEmpty ? nil : groups
    }

    /// Builds the card of one group: one allowance meter row per bucket with share left and reset countdown
    /// (or `"5h window"` when a 5-hour rolling window has not been started yet).
    static func card(_ group: Group, now: Date) -> QuotaCard {
        let lines = group.buckets.map { bucket in
            let idleChip: String? = (bucket.window == .fiveHour && bucket.resets == nil && bucket.remaining == 1)
                ? "5h window" : nil
            return QuotaLine.meter(label: bucket.label, usedPercent: (1 - bucket.remaining) * 100,
                                   value: "\(Quota.percent(bucket.remaining * 100)) left", ends: bucket.resets,
                                   kind: .allowance, idleChip: idleChip)
        }
        return QuotaCard(id: "antigravity:\(group.id)", title: group.name, badge: nil, lines: lines, retrieved: now)
    }

    /// Antigravity-specific error captions so Chrome/website wording never appears for CLI failures.
    ///
    /// - Parameters:
    ///   - problem: The failure to explain.
    ///   - button: Section button title (`Connect Antigravity`).
    ///   - pressed: Whether this follows a press of Connect Antigravity (as opposed to Refresh).
    static func caption(for problem: QuotaProblem, button: String, pressed: Bool) -> String? {
        switch problem {
        case .signInEnded:
            return "Antigravity sign-in ended. Press \(button) to sign in again."
        case .unavailable(let status) where status == cliMissing:
            return pressed
                ? "Install Antigravity CLI (agy) 1.5.22 or later, then press \(button) again."
                : "Install Antigravity CLI (agy) 1.5.22 or later, then press Refresh."
        case .unavailable(let status) where status == cliFailed:
            return pressed
                ? "Antigravity CLI couldn’t complete the request. Press \(button) again."
                : "Antigravity CLI couldn’t complete the request. Showing the last reading. Press Refresh to try again."
        case .offline:
            return pressed
                ? "Antigravity CLI timed out. Press \(button) again."
                : "Antigravity CLI timed out. Showing the last reading. Press Refresh to try again."
        default:
            return nil
        }
    }

    // MARK: Wire shapes

    private struct CLIResponse: Decodable {
        let status: String
        let command: Command

        struct Command: Decodable {
            let name: String
            let data: Usage
        }

        struct Usage: Decodable { let groups: [RawGroup] }
        struct RawGroup: Decodable { let buckets: [RawBucket] }
    }

    private struct RawBucket: Decodable {
        let bucket: Bucket?

        private enum Key: CodingKey { case id, disabled, window, remainingFraction, resetTime }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Key.self)
            let id = try fields.decode(String.self, forKey: .id)
            // Unknown IDs and disabled buckets are skipped before reading any other field (OpenUsage contract).
            guard let metric = Metric.all.first(where: { $0.id == id }),
                  try fields.decodeIfPresent(Bool.self, forKey: .disabled) != true else {
                bucket = nil
                return
            }
            let remaining = try fields.decode(Double.self, forKey: .remainingFraction)
            guard remaining.isFinite, (0...1).contains(remaining),
                  try fields.decode(String.self, forKey: .window) == metric.window.rawValue else {
                throw DecodingError.dataCorrupted(.init(codingPath: fields.codingPath, debugDescription: "invalid bucket"))
            }
            let reset = try fields.decodeIfPresent(String.self, forKey: .resetTime).flatMap(Self.resetDate)
            bucket = Bucket(metricID: metric.id, window: metric.window, label: metric.rowLabel,
                            remaining: remaining, resets: reset)
        }

        private static func resetDate(_ text: String) throws -> Date? {
            let timestamp = #/([0-9]{4})-([0-9]{2})-([0-9]{2})T(?:[01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](?:\.[0-9]+)?(?:Z|[+-](?:[01][0-9]|2[0-3]):[0-5][0-9])/#
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.timeZone = TimeZone(secondsFromGMT: 0)!
            guard let match = text.wholeMatch(of: timestamp),
                  DateComponents(year: Int(match.1), month: Int(match.2), day: Int(match.3))
                    .isValidDate(in: gregorian),
                  let date = Quota.timestamp(text) else {
                throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "invalid reset_time"))
            }
            // agy reports the Unix epoch (1970-01-01T00:00:00Z) for an unused window.
            return date.timeIntervalSince1970 > 0 ? date : nil
        }
    }
}

// MARK: - Source

/// Manages MyUsage's isolated Antigravity CLI profile, interactive OAuth sign-in, and manual-only quota refreshes.
///
/// Replaces the previous local language-server `hub_*.json` reader. Follows OpenUsage `v0.8.2-beta.2`:
/// - Sign-in creates a fresh `0700` UUID profile, runs `agy acp --login --disable-telemetry`, and immediately runs
///   `agy usage --json`.
/// - Persists the new profile before retiring any previous profile, so a crash never destroys both credentials and
///   launch recovery cleans up any unreferenced profile directory.
/// - Only `.refresh` (manual Refresh button) invokes `agy usage --json`; `.scheduled` and `.popover` return the
///   last saved snapshot without running `agy`.
actor AntigravityQuota: QuotaSource {
    /// Preference key holding the active ``AntigravityProfile`` JSON.
    static let profileKey = "antigravity-profile-v1"
    /// Preference key holding the last CLI cards bound to their owning profile UUID (distinct from v1.9.0's hub cache).
    static let readingKey = "antigravity-cli-reading-v1"
    /// Preference key tracking retired or failed-cleanup profile UUIDs until deletion succeeds.
    static let retiredProfilesKey = "antigravity-retired-profiles-v1"
    /// Preference keys written by 1.9.0 (hub-server reader), cleared on CLI connect or disconnect.
    static let legacyConnectedKey = "antigravity-connected-v1"
    static let legacyReadingKey = "antigravity-reading-v1"

    private struct StoredReading: Codable, Equatable {
        var profileID: UUID
        var cards: [QuotaCard] = []
        var problem: QuotaProblem?
    }

    private let defaults: UserDefaults
    private let cli: AntigravityCLIRunner
    private let clock: @Sendable () -> Date
    /// Incremented on Disconnect so an in-flight connect or refresh drops its result.
    private var generation = 0

    nonisolated var supportsInteractiveCodeSignIn: Bool { true }

    /// - Parameters:
    ///   - defaults: Preferences holding the profile metadata and last reading.
    ///   - cli: Official `agy` CLI runner (or ``DisabledAntigravityCLI`` in dev runs).
    ///   - clock: Supplies the post-fetch timestamp for newly decoded cards; defaults to ``Date/init()``.
    init(defaults: UserDefaults, cli: AntigravityCLIRunner, clock: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.cli = cli
        self.clock = clock
    }

    /// Runs startup recovery for abandoned pending profiles and previously retired profile directories.
    static func recoverInterruptedSignIns(defaults: UserDefaults, cli: AntigravityCLIRunner) {
        let active = AntigravityProfile.load(from: defaults)?.id
        let skipPruning = AntigravityProfile.hasCorruptProfile(in: defaults)
        let retired = loadRetiredProfiles(from: defaults)
        let remaining = cli.recoverInterruptedSignIns(
            activeProfileID: active, retiredProfileIDs: retired, skipPruning: skipPruning
        )
        saveRetiredProfiles(remaining, to: defaults)
    }

    /// Runs startup recovery on the actor so directory pruning and preference writes serialize with sign-in and disconnect.
    func recoverInterruptedSignIns() {
        Self.recoverInterruptedSignIns(defaults: defaults, cli: cli)
    }

    func snapshot() async -> ProviderSnapshot { current() }

    /// Non-interactive fallback: immediately returns the current snapshot without touching disk or launching `agy`.
    func connect(now: Date) async -> ProviderOutcome {
        ProviderOutcome(snapshot: current())
    }

    /// Runs OpenUsage's interactive `agy acp --login --disable-telemetry` + `agy usage --json` flow in a fresh
    /// isolated profile directory.
    ///
    /// Persists the replacement profile and cards before retiring an earlier profile so a crash never loses both
    /// sign-ins; retired or failed-cleanup UUIDs are tracked until deletion succeeds.
    func connectInteractive(
        now: Date,
        prompt: @escaping @Sendable (URL) async -> Void,
        pastedCode: AsyncStream<String>
    ) async -> ProviderOutcome {
        let started = generation
        let candidateID = UUID()
        var created = false
        do {
            try cli.create(profile: candidateID)
            created = true
            try cli.markPending(candidateID)
            let loginOutput = try await cli.signIn(profile: candidateID, prompt: prompt, pastedCode: pastedCode)
            let email = AntigravityLogin.email(in: loginOutput)
            let usageData = try await cli.usage(profile: candidateID)
            let fetchedAt = max(now, clock())
            guard generation == started, !Task.isCancelled else {
                removeOrTrackRetired(candidateID)
                return ProviderOutcome(snapshot: current())
            }
            guard let groups = AntigravityUsage.groups(from: usageData) else {
                removeOrTrackRetired(candidateID)
                let problem = QuotaProblem.formatChanged(rule: ProviderRule.antigravityResponse.rawValue)
                let result = ConnectResult.problem(problem)
                return ProviderOutcome(snapshot: current(), events: [result.event], result: result)
            }
            let previous = storedProfile()
            // Persist the new profile, cards, and any retired predecessor before attempting directory cleanup.
            save(profile: AntigravityProfile(id: candidateID, email: email))
            save(reading: StoredReading(profileID: candidateID,
                                        cards: groups.map { AntigravityUsage.card($0, now: fetchedAt) },
                                        problem: nil))
            if let previous, previous.id != candidateID {
                trackRetired(previous.id)
            }
            defaults.removeObject(forKey: Self.legacyConnectedKey)
            defaults.removeObject(forKey: Self.legacyReadingKey)
            defaults.synchronize()
            try? cli.accept(candidateID)
            if let previous, previous.id != candidateID {
                removeOrTrackRetired(previous.id)
            }
            return ProviderOutcome(snapshot: current(), events: [ProviderEvent(account: nil, code: .ready, detail: nil)],
                                   result: .connected)
        } catch let error as AntigravityCLIError {
            if created { removeOrTrackRetired(candidateID) }
            if error == .cancelled || generation != started {
                return ProviderOutcome(snapshot: current())
            }
            let problem = Self.problem(for: error)
            let result = ConnectResult.problem(problem)
            return ProviderOutcome(snapshot: current(), events: [result.event], result: result)
        } catch {
            if created { removeOrTrackRetired(candidateID) }
            if Task.isCancelled || generation != started {
                return ProviderOutcome(snapshot: current())
            }
            let result = ConnectResult.problem(.unavailable(status: AntigravityUsage.cliFailed))
            return ProviderOutcome(snapshot: current(), events: [result.event], result: result)
        }
    }

    /// Runs `agy usage --json` on user-initiated `.refresh` and `.popover` opens, while skipping unattended `.scheduled` timers/wakes.
    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        guard (trigger == .refresh || trigger == .popover), let profile = storedProfile() else {
            return ProviderOutcome(snapshot: current())
        }
        let started = generation
        let problem: QuotaProblem?
        let groups: [AntigravityUsage.Group]?
        do {
            let data = try await cli.usage(profile: profile.id)
            if let decoded = AntigravityUsage.groups(from: data) {
                groups = decoded
                problem = nil
            } else {
                groups = nil
                problem = .formatChanged(rule: ProviderRule.antigravityResponse.rawValue)
            }
        } catch let error as AntigravityCLIError {
            if error == .cancelled || generation != started {
                return ProviderOutcome(snapshot: current())
            }
            groups = nil
            problem = Self.problem(for: error)
        } catch {
            if Task.isCancelled || generation != started {
                return ProviderOutcome(snapshot: current())
            }
            groups = nil
            problem = .unavailable(status: AntigravityUsage.cliFailed)
        }
        guard generation == started else { return ProviderOutcome(snapshot: current()) }
        var stored = storedReading(for: profile.id)
        let event: ProviderEvent
        if let groups {
            stored = StoredReading(profileID: profile.id,
                                   cards: groups.map { AntigravityUsage.card($0, now: now) },
                                   problem: nil)
            event = ProviderEvent(account: nil, code: .ready, detail: nil)
        } else if let problem {
            // Keep the last cards visible and dimmed with the refresh problem.
            stored.problem = problem
            event = ProviderEvent(account: nil, code: problem.logCode, detail: problem.logDetail)
        } else {
            return ProviderOutcome(snapshot: current())
        }
        save(reading: stored)
        return ProviderOutcome(snapshot: current(), events: [event])
    }

    /// Stops any active subprocess, removes the isolated CLI profile folder plus any leftover retired folders,
    /// and forgets stored preferences only once every folder deletion succeeds.
    func remove(_ id: String) async -> RemovalOutcome {
        generation += 1
        var remainingRetired: [UUID] = []
        for retiredID in Self.loadRetiredProfiles(from: defaults) {
            if (try? cli.remove(profile: retiredID)) == nil {
                remainingRetired.append(retiredID)
            }
        }
        Self.saveRetiredProfiles(remainingRetired, to: defaults)
        if let profile = storedProfile() {
            do {
                try cli.remove(profile: profile.id)
            } catch {
                return RemovalOutcome(
                    snapshot: current(),
                    kept: ProviderEvent(account: nil, code: .unexpected, detail: "error=antigravity:profile_remove")
                )
            }
        }
        guard remainingRetired.isEmpty else {
            return RemovalOutcome(
                snapshot: current(),
                kept: ProviderEvent(account: nil, code: .unexpected, detail: "error=antigravity:profile_remove")
            )
        }
        defaults.removeObject(forKey: Self.profileKey)
        defaults.removeObject(forKey: Self.readingKey)
        defaults.removeObject(forKey: Self.retiredProfilesKey)
        defaults.removeObject(forKey: Self.legacyConnectedKey)
        defaults.removeObject(forKey: Self.legacyReadingKey)
        return RemovalOutcome(snapshot: current())
    }

    // MARK: Error mapping & preferences

    private static func problem(for error: AntigravityCLIError) -> QuotaProblem {
        switch error {
        case .cliMissing:
            return .unavailable(status: AntigravityUsage.cliMissing)
        case .signInExpired:
            return .signInEnded
        case .timedOut:
            return .offline
        case .failed, .cancelled, .invalidCode, .invalidAuthURL, .profileCreateFailed, .profileRemoveFailed:
            return .unavailable(status: AntigravityUsage.cliFailed)
        }
    }

    private func storedProfile() -> AntigravityProfile? {
        AntigravityProfile.load(from: defaults)
    }

    private func save(profile: AntigravityProfile) {
        if let data = try? JSONEncoder().encode(profile) { defaults.set(data, forKey: Self.profileKey) }
    }

    private func storedReading(for profileID: UUID) -> StoredReading {
        guard let data = defaults.data(forKey: Self.readingKey),
              let decoded = try? JSONDecoder().decode(StoredReading.self, from: data),
              decoded.profileID == profileID else {
            return StoredReading(profileID: profileID)
        }
        return decoded
    }

    private func save(reading: StoredReading) {
        if let data = try? JSONEncoder().encode(reading) { defaults.set(data, forKey: Self.readingKey) }
    }

    private func trackRetired(_ id: UUID) {
        var list = Self.loadRetiredProfiles(from: defaults)
        if !list.contains(id) {
            list.append(id)
            Self.saveRetiredProfiles(list, to: defaults)
        }
    }

    private func removeOrTrackRetired(_ id: UUID) {
        if (try? cli.remove(profile: id)) != nil {
            var list = Self.loadRetiredProfiles(from: defaults)
            list.removeAll { $0 == id }
            Self.saveRetiredProfiles(list, to: defaults)
        } else {
            trackRetired(id)
        }
    }

    private static func loadRetiredProfiles(from defaults: UserDefaults) -> [UUID] {
        (defaults.stringArray(forKey: retiredProfilesKey) ?? []).compactMap(UUID.init(uuidString:))
    }

    private static func saveRetiredProfiles(_ ids: [UUID], to defaults: UserDefaults) {
        if ids.isEmpty {
            defaults.removeObject(forKey: retiredProfilesKey)
        } else {
            defaults.set(ids.map(\.uuidString), forKey: retiredProfilesKey)
        }
    }

    private func current() -> ProviderSnapshot {
        guard let profile = storedProfile() else { return ProviderSnapshot() }
        let reading = storedReading(for: profile.id)
        var problems: [String: QuotaProblem] = [:]
        if let problem = reading.problem { for card in reading.cards { problems[card.id] = problem } }
        return ProviderSnapshot(cards: reading.cards, problems: problems, connected: true)
    }
}
