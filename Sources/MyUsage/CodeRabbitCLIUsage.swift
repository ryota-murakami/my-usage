import Darwin
import Foundation

/// Closed error set reported by ``CodeRabbitCLI`` so raw subprocess stdout, stderr, or paths never enter logs or UI.
enum CodeRabbitCLIError: Error, Equatable, Sendable {
    /// `coderabbit` executable was not found in any trusted installation path.
    case cliMissing
    /// `coderabbit usage --agent` reported an unauthenticated or expired CLI session.
    case signInExpired
    /// The CLI invocation exceeded its 20-second deadline.
    case timedOut
    /// The CLI exited non-zero for another reason, overflowed its pipe limit, or failed to launch.
    case failed
    /// The caller cancelled the running task.
    case cancelled
}

/// Subprocess and checkout-discovery seam for the independent CodeRabbit CLI usage section.
///
/// ``CodeRabbitCLISession`` talks only to this protocol so unit tests drive deterministic fake outcomes while
/// integration tests execute ``CodeRabbitCLI`` against synthetic `coderabbit` shell scripts.
protocol CodeRabbitCLIRunner: Sendable {
    /// Discovers up to two local git checkouts with distinct GitHub remote owners so repository-scoped
    /// `includedReviews` allowances (organization vs personal/OSS) can be queried.
    func checkouts() -> [URL]
    /// Runs `coderabbit usage --agent` inside `directory` (or the temporary directory when `nil`) and returns stdout.
    func usage(in directory: URL?) async throws -> Data
}

/// Thread-safe registry of active `coderabbit` child processes so app termination stops every subprocess cleanly.
///
/// Tracks teardown state per process with a `DispatchGroup` so blocking `waitid` never holds the registry lock,
/// concurrent `stopAll()` and `defer` callers claim teardown once without racing on the same PID, and launches
/// attempted while `stopAll()` is draining are rejected.
private final class CodeRabbitCLIProcessRegistry: @unchecked Sendable {
    private struct Entry {
        let process: Process
        let stopped = DispatchGroup()
        var stopping = false
    }

    private let lock = NSLock()
    private var entries: [ObjectIdentifier: Entry] = [:]
    private var shutdownCount = 0

    func start(_ process: Process) throws -> ObjectIdentifier {
        lock.lock()
        defer { lock.unlock() }
        if shutdownCount > 0 { throw CodeRabbitCLIError.cancelled }
        do { try process.run() } catch { throw CodeRabbitCLIError.cliMissing }
        let key = ObjectIdentifier(process)
        entries[key] = Entry(process: process)
        return key
    }

    func finish(_ key: ObjectIdentifier, stop: (Process) -> Void) {
        let claimed: (process: Process?, group: DispatchGroup?) = {
            lock.lock()
            defer { lock.unlock() }
            guard var entry = entries[key] else { return (nil, nil) }
            if entry.stopping { return (nil, entry.stopped) }
            entry.stopping = true
            entry.stopped.enter()
            entries[key] = entry
            return (entry.process, entry.stopped)
        }()
        guard let group = claimed.group else { return }
        if let process = claimed.process {
            stop(process)
            lock.lock()
            entries[key] = nil
            lock.unlock()
            group.leave()
        } else {
            group.wait()
        }
    }

    func stopAll(stop: (Process) -> Void) {
        var claimed: [(key: ObjectIdentifier, process: Process, group: DispatchGroup)] = []
        var inFlight: [DispatchGroup] = []
        lock.lock()
        shutdownCount += 1
        for (key, var entry) in entries {
            if entry.stopping {
                inFlight.append(entry.stopped)
            } else {
                entry.stopping = true
                entry.stopped.enter()
                entries[key] = entry
                claimed.append((key, entry.process, entry.stopped))
            }
        }
        lock.unlock()
        defer {
            lock.lock()
            shutdownCount -= 1
            lock.unlock()
        }

        for (key, process, group) in claimed {
            stop(process)
            lock.lock()
            entries[key] = nil
            lock.unlock()
            group.leave()
        }
        for group in inFlight {
            group.wait()
        }
    }
}

/// Runs the official `coderabbit` CLI (`coderabbit usage --agent`) without reading or modifying `~/.coderabbit/auth.json`.
struct CodeRabbitCLI: CodeRabbitCLIRunner {
    /// Maximum bytes drained per pipe (`1 MiB`).
    static let maxPipeBytes = 1_048_576
    /// Maximum subdirectories inspected per workspace root during git checkout discovery.
    static let maxEntriesPerRoot = 60

    private static let registry = CodeRabbitCLIProcessRegistry()

    private let resolveExecutable: @Sendable () -> URL?
    private let workspaceRoots: @Sendable () -> [URL]
    let usageTimeout: Duration

    /// Creates a runner that resolves `coderabbit` dynamically on each read across standard macOS install locations.
    init(
        resolveExecutable: @escaping @Sendable () -> URL? = { CodeRabbitCLI.defaultExecutable() },
        workspaceRoots: @escaping @Sendable () -> [URL] = { CodeRabbitCLI.defaultWorkspaceRoots() },
        usageTimeout: Duration = .seconds(20)
    ) {
        self.resolveExecutable = resolveExecutable
        self.workspaceRoots = workspaceRoots
        self.usageTimeout = usageTimeout
    }

    /// Convenience initializer pinning a specific executable URL and workspace roots for integration tests.
    init(
        executable: URL?,
        roots: [URL] = [],
        usageTimeout: Duration = .seconds(20)
    ) {
        self.init(
            resolveExecutable: { executable.flatMap { AntigravityCLI.isTrustedExecutable($0) ? $0 : nil } },
            workspaceRoots: { roots },
            usageTimeout: usageTimeout
        )
    }

    /// Searches trusted installation paths (`~/.local/bin/coderabbit`, `/opt/homebrew/bin/coderabbit`, `/usr/local/bin/coderabbit`).
    static func defaultExecutable() -> URL? {
        AntigravityCLI.defaultExecutable(in: [
            FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/coderabbit"),
            URL(filePath: "/opt/homebrew/bin/coderabbit"),
            URL(filePath: "/usr/local/bin/coderabbit")
        ])
    }

    /// Standard workspace folders scanned (depth 1) for active git checkouts.
    static func defaultWorkspaceRoots() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["laststance", "repository", "Developer", "Projects", "Code"].map {
            home.appending(path: $0, directoryHint: .isDirectory)
        }
    }

    /// Terminates every running `coderabbit` subprocess spawned by MyUsage. Called on normal app quit.
    static func stopAll() {
        registry.stopAll(stop: stop)
    }

    func checkouts() -> [URL] {
        Self.discoverCheckouts(in: workspaceRoots())
    }

    /// Picks up to two most-recently-active git checkouts with distinct GitHub remote owners.
    ///
    /// Reads only `.git/config` (`<= 64 KiB`) and `.git` modification timestamps — never repository source files.
    static func discoverCheckouts(in roots: [URL]) -> [URL] {
        let fm = FileManager.default
        var candidates: [(directory: URL, owner: String, modified: Date)] = []
        for root in roots {
            guard let entries = try? fm.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            let recentDirectories = entries.prefix(512).compactMap { entry -> (url: URL, modified: Date)? in
                guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey]),
                      values.isDirectory == true else { return nil }
                return (entry, values.contentModificationDate ?? .distantPast)
            }.sorted { $0.modified > $1.modified }
            for item in recentDirectories.prefix(maxEntriesPerRoot) {
                let entry = item.url
                let gitURL = entry.appendingPathComponent(".git")
                guard let gitDirs = resolveGitDirectories(for: entry, gitURL: gitURL),
                      let owner = remoteOwner(fromGitConfig: gitDirs.commonDir.appendingPathComponent("config")) else {
                    continue
                }
                let indexURL = gitDirs.gitDir.appendingPathComponent("index")
                let modified = (try? fm.attributesOfItem(atPath: indexURL.path)[.modificationDate] as? Date)
                    ?? (try? fm.attributesOfItem(atPath: gitDirs.gitDir.path)[.modificationDate] as? Date)
                    ?? (try? fm.attributesOfItem(atPath: gitURL.path)[.modificationDate] as? Date)
                    ?? item.modified
                candidates.append((entry, owner.lowercased(), modified))
            }
        }
        candidates.sort { $0.modified > $1.modified }
        var chosen: [URL] = []
        var seenOwners: Set<String> = []
        for candidate in candidates where seenOwners.insert(candidate.owner).inserted {
            chosen.append(candidate.directory)
            if chosen.count == 2 { break }
        }
        return chosen
    }

    /// Resolves both ordinary `.git` directories and linked Git worktree `.git` files (`gitdir: ...` + `commondir`).
    private static func resolveGitDirectories(for checkout: URL, gitURL: URL) -> (gitDir: URL, commonDir: URL)? {
        let fm = FileManager.default
        guard let attributes = try? fm.attributesOfItem(atPath: gitURL.path),
              let type = attributes[.type] as? FileAttributeType else { return nil }
        if type == .typeDirectory {
            return (gitURL, gitURL)
        }
        guard type == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size > 0, size <= 4_096,
              let data = try? Data(contentsOf: gitURL),
              let firstLine = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).first else {
            return nil
        }
        let trimmed = firstLine.trimmingCharacters(in: .whitespaces)
        guard trimmed.lowercased().hasPrefix("gitdir:") else { return nil }
        let rawGitDir = trimmed.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        guard !rawGitDir.isEmpty else { return nil }
        let gitDir: URL
        if rawGitDir.hasPrefix("/") {
            gitDir = URL(fileURLWithPath: rawGitDir, isDirectory: true).standardizedFileURL
        } else {
            gitDir = URL(fileURLWithPath: rawGitDir, isDirectory: true, relativeTo: checkout).standardizedFileURL
        }
        guard (try? fm.attributesOfItem(atPath: gitDir.path)[.type] as? FileAttributeType) == .typeDirectory else {
            return nil
        }
        var commonDir = gitDir
        let commonFile = gitDir.appendingPathComponent("commondir")
        if let commonAttrs = try? fm.attributesOfItem(atPath: commonFile.path),
           commonAttrs[.type] as? FileAttributeType == .typeRegular,
           let commonSize = (commonAttrs[.size] as? NSNumber)?.intValue, commonSize > 0, commonSize <= 4_096,
           let commonData = try? Data(contentsOf: commonFile) {
            let rawCommon = String(decoding: commonData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rawCommon.isEmpty {
                if rawCommon.hasPrefix("/") {
                    commonDir = URL(fileURLWithPath: rawCommon, isDirectory: true).standardizedFileURL
                } else {
                    commonDir = URL(fileURLWithPath: rawCommon, isDirectory: true, relativeTo: gitDir).standardizedFileURL
                }
            }
        }
        guard (try? fm.attributesOfItem(atPath: commonDir.path)[.type] as? FileAttributeType) == .typeDirectory else {
            return nil
        }
        return (gitDir, commonDir)
    }

    /// Extracts the remote owner from `.git/config` only when the remote host is `github.com`.
    static func remoteOwner(fromGitConfig configURL: URL) -> String? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: configURL.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size > 0, size <= 65_536,
              let handle = try? FileHandle(forReadingFrom: configURL) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65_536) else { return nil }
        let text = String(decoding: data, as: UTF8.self)
        for line in text.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("url") else { continue }
            guard let equals = trimmed.firstIndex(of: "=") else { continue }
            let raw = trimmed[trimmed.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            let pathPart: Substring
            if raw.lowercased().hasPrefix("git@github.com:") {
                pathPart = raw.dropFirst("git@github.com:".count)
            } else if let url = URL(string: raw), url.host?.lowercased() == "github.com" {
                pathPart = url.path.drop { $0 == "/" }
            } else {
                continue
            }
            let segments = pathPart.split(separator: "/", omittingEmptySubsequences: true)
            guard segments.count >= 2 else { continue }
            let owner = String(segments[0])
            if owner.wholeMatch(of: #/[A-Za-z0-9_.-]+/#) != nil {
                return owner
            }
        }
        return nil
    }

    func usage(in directory: URL?) async throws -> Data {
        if Task.isCancelled { throw CodeRabbitCLIError.cancelled }
        guard let executable = resolveExecutable() else { throw CodeRabbitCLIError.cliMissing }
        let workingDirectory = directory ?? FileManager.default.temporaryDirectory
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        let process = Process()
        process.executableURL = executable
        process.arguments = ["usage", "--agent"]
        process.currentDirectoryURL = workingDirectory
        process.environment = [
            "HOME": home,
            "PATH": "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
            "NO_COLOR": "1",
            "TERM": "dumb"
        ]
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        for handle in [output.fileHandleForReading, errors.fileHandleForReading] {
            guard fcntl(handle.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw CodeRabbitCLIError.failed }
        }

        let key = try Self.registry.start(process)
        defer { Self.registry.finish(key, stop: Self.stop) }

        let deadline = ContinuousClock.now + usageTimeout
        var stdout = Data(), stderr = Data()
        while true {
            if Task.isCancelled { throw CodeRabbitCLIError.cancelled }
            guard ContinuousClock.now < deadline else { throw CodeRabbitCLIError.timedOut }
            let exited = !process.isRunning
            try Self.drain(output.fileHandleForReading, into: &stdout)
            try Self.drain(errors.fileHandleForReading, into: &stderr)
            if exited { break }
            do { try await Task.sleep(for: .milliseconds(40)) } catch { throw CodeRabbitCLIError.cancelled }
        }

        guard process.terminationStatus == 0 else {
            if CodeRabbitCLIUsage.indicatesAuthFailure(stdout: stdout, stderr: stderr) {
                throw CodeRabbitCLIError.signInExpired
            }
            throw CodeRabbitCLIError.failed
        }
        return stdout
    }

    private static func drain(_ handle: FileHandle, into data: inout Data) throws {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(handle.fileDescriptor, &bytes, bytes.count)
            if count == 0 || (count < 0 && errno == EAGAIN) { return }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, data.count + count <= maxPipeBytes else { throw CodeRabbitCLIError.failed }
            data.append(contentsOf: bytes.prefix(count))
        }
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard pid > 0 else { return }
        let pgid = getpgid(pid)
        if pgid == pid {
            _ = kill(-pgid, SIGKILL)
        } else {
            guard kill(pid, SIGKILL) == 0 else { return }
        }
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
    }
}

/// Stand-in runner for `DEV_STORES` (`swift run MyUsage`) so non-bundle runs never spawn external CLIs.
struct DisabledCodeRabbitCLI: CodeRabbitCLIRunner {
    func checkouts() -> [URL] { [] }
    func usage(in directory: URL?) async throws -> Data { throw CodeRabbitCLIError.cliMissing }
}

/// Parses `coderabbit usage --agent` NDJSON output and builds the independent **CodeRabbit CLI** popover card.
enum CodeRabbitCLIUsage {
    /// Status code logged when `coderabbit` is missing from trusted paths.
    static let cliMissing = "cli_missing"
    /// Status code logged when `coderabbit` exits non-zero or overflows its pipe cap.
    static let cliFailed = "cli_failed"

    /// Section metadata for the independent CodeRabbit CLI panel.
    static let text = ProviderText(
        name: "CodeRabbit CLI",
        logName: "coderabbit_cli",
        subtitle: "CLI limits",
        button: "Connect CodeRabbit CLI",
        invitation: "MyUsage reads your CodeRabbit CLI limits and billing-period usage through the official coderabbit CLI.",
        addHint: nil,
        signInTitle: "Install CodeRabbit CLI",
        signInURL: URL(string: "https://docs.coderabbit.ai/cli/overview")!,
        removeTitle: { _ in "Disconnect CodeRabbit CLI" },
        removalFailed: "MyUsage couldn’t disconnect CodeRabbit CLI. Choose Disconnect CodeRabbit CLI again.",
        dashboardTitle: "Open Subscription & Billing",
        dashboardURL: URL(string: "https://app.coderabbit.ai/settings/subscription")!,
        accent: .orange,
        removesWholeProvider: true,
        usesDefaultBrowserForSignIn: true,
        pressProgress: "Reading CodeRabbit CLI usage…"
    )

    /// Rolling repository-scoped CLI review allowance reported under `includedReviews`.
    struct IncludedWindow: Equatable, Sendable {
        let repository: String?
        let limit: Int
        let remaining: Int
        let rollingWindowMs: Int?
        let nextAvailableInMs: Int?
        let fullCapacityInMs: Int?
        /// Timestamp when this specific CLI response arrived so sequential checkout queries anchor countdowns accurately.
        var capturedAt: Date? = nil
    }

    /// Billing-period summary reported under `billingPeriod`.
    struct BillingPeriod: Equatable, Sendable {
        var scope: String? = nil
        let usageBillingStatus: String?
        let user: String?
        let reviewsCount: Int
        let spendCents: Int
        var capScope: String? = nil
        let capLimitCents: Int?
        var capSpendCents: Int? = nil
        let capIsActive: Bool
        let resetsAt: Date?
    }

    /// Optional prepaid or legacy CLI credit balance reported under `reviewCredits`.
    struct CreditBucket: Equatable, Sendable {
        let label: String
        let value: String
    }

    /// Validated `coderabbit usage --agent` reading across one or two local repositories.
    struct Reading: Equatable, Sendable {
        let organization: String?
        var included: [IncludedWindow]
        let billing: BillingPeriod?
        let credits: [CreditBucket]
    }

    /// Result of decoding `coderabbit usage --agent` stdout.
    enum ParseOutcome: Equatable, Sendable {
        case reading(Reading)
        case signInEnded
        case invalidFormat
    }

    /// Checks non-zero exit output for CLI authentication expiry signals without exposing raw text.
    static func indicatesAuthFailure(stdout: Data, stderr: Data) -> Bool {
        let combined = (String(decoding: stdout, as: UTF8.self) + "\n" + String(decoding: stderr, as: UTF8.self))
            .lowercased()
        let markers = [
            "not logged in",
            "not_logged_in",
            "unauthenticated",
            "unauthorized",
            "authentication required",
            "authentication failed",
            "auth login",
            "session expired",
            "token expired"
        ]
        return markers.contains { combined.contains($0) }
    }

    /// Decodes NDJSON (or single multi-line JSON) output from `coderabbit usage --agent` into a validated ``Reading``.
    static func parse(_ data: Data) -> ParseOutcome {
        let lines = String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline)
        for line in lines.reversed() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("{"),
                  let lineData = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else {
                continue
            }
            if let outcome = evaluateTopLevelObject(object, rawData: lineData) {
                return outcome
            }
        }
        if let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let outcome = evaluateTopLevelObject(object, rawData: data) {
            return outcome
        }
        return .invalidFormat
    }

    private static func evaluateTopLevelObject(_ object: [String: Any], rawData: Data) -> ParseOutcome? {
        let type = ClaudeConsole.text(object["type"])
        if type == "error" || (object["error"] != nil && !(object["error"] is NSNull)) {
            return indicatesAuthFailure(stdout: rawData, stderr: Data()) ? .signInEnded : .invalidFormat
        }
        guard type == "status", ClaudeConsole.text(object["phase"]) == "usage" else { return nil }
        return decodeUsageObject(object)
    }

    private static func decodeUsageObject(_ object: [String: Any]) -> ParseOutcome {
        let organization = ClaudeConsole.text(object["organization"])

        var included: [IncludedWindow] = []
        if let rawIncluded = object["includedReviews"], !(rawIncluded is NSNull) {
            guard let inc = rawIncluded as? [String: Any] else { return .invalidFormat }
            let state = ClaudeConsole.text(inc["state"]) ?? "available"
            if state == "available" {
                guard let limit = ClaudeConsole.integer(inc["limit"]),
                      let remaining = ClaudeConsole.integer(inc["remaining"]),
                      limit > 0, remaining >= 0 else {
                    return .invalidFormat
                }
                included.append(IncludedWindow(
                    repository: ClaudeConsole.text(inc["repository"]),
                    limit: limit,
                    remaining: min(remaining, limit),
                    rollingWindowMs: ClaudeConsole.integer(inc["rollingWindowMs"]),
                    nextAvailableInMs: ClaudeConsole.integer(inc["nextAvailableInMs"]),
                    fullCapacityInMs: ClaudeConsole.integer(inc["fullCapacityInMs"])
                ))
            } else if state == "unavailable" {
                if let reason = ClaudeConsole.text(inc["reason"])?.lowercased(),
                   ["not_logged_in", "unauthenticated", "unauthorized", "auth_required"].contains(reason) {
                    return .signInEnded
                }
            } else {
                return .invalidFormat
            }
        }

        var billing: BillingPeriod?
        if let rawBilling = object["billingPeriod"], !(rawBilling is NSNull) {
            guard let bill = rawBilling as? [String: Any] else { return .invalidFormat }
            let state = ClaudeConsole.text(bill["state"]) ?? "available"
            if state == "available" {
                guard let reviewsCount = ClaudeConsole.integer(bill["reviewsCount"]),
                      let spendCents = ClaudeConsole.integer(bill["spendCents"]),
                      reviewsCount >= 0, spendCents >= 0 else {
                    return .invalidFormat
                }
                var capScope: String?
                var capLimitCents: Int?
                var capSpendCents: Int?
                var capIsActive = false
                if let rawCap = bill["reviewSpendingCap"], !(rawCap is NSNull) {
                    guard let cap = rawCap as? [String: Any] else { return .invalidFormat }
                    capScope = ClaudeConsole.text(cap["scope"])
                    capIsActive = (cap["isActive"] as? Bool) == true
                    if let limitField = cap["limitCents"], !(limitField is NSNull) {
                        guard let parsedCap = ClaudeConsole.integer(limitField), parsedCap >= 0 else {
                            return .invalidFormat
                        }
                        capLimitCents = parsedCap
                    }
                    if let parsedCapSpend = ClaudeConsole.integer(cap["spendCents"]) ?? ClaudeConsole.integer(cap["usedCents"]),
                       parsedCapSpend >= 0 {
                        capSpendCents = parsedCapSpend
                    }
                }
                let resetsAt = ClaudeConsole.text(bill["resetsAt"]).flatMap(Quota.timestamp)
                billing = BillingPeriod(
                    scope: ClaudeConsole.text(bill["scope"]),
                    usageBillingStatus: ClaudeConsole.text(bill["usageBillingStatus"]),
                    user: ClaudeConsole.text(bill["user"]),
                    reviewsCount: reviewsCount,
                    spendCents: spendCents,
                    capScope: capScope,
                    capLimitCents: capLimitCents,
                    capSpendCents: capSpendCents,
                    capIsActive: capIsActive,
                    resetsAt: resetsAt
                )
            } else if state == "unavailable" {
                if let reason = ClaudeConsole.text(bill["reason"])?.lowercased(),
                   ["not_logged_in", "unauthenticated", "unauthorized", "auth_required"].contains(reason) {
                    return .signInEnded
                }
            } else {
                return .invalidFormat
            }
        }

        var credits: [CreditBucket] = []
        if let rawCredits = object["reviewCredits"] as? [String: Any] {
            for (key, label) in [("prepaid", "Prepaid credits"), ("legacyCli", "Legacy CLI credits")] {
                guard let bucket = rawCredits[key] as? [String: Any],
                      ClaudeConsole.text(bucket["state"]) == "available" else { continue }
                if let cents = ClaudeConsole.integer(bucket["balanceCents"]) ?? ClaudeConsole.integer(bucket["remainingCents"]),
                   cents >= 0 {
                    credits.append(CreditBucket(
                        label: label,
                        value: "\(Quota.money(minor: cents, exponent: 2, currency: "USD")) left"
                    ))
                } else if let remaining = ClaudeConsole.integer(bucket["remaining"]), remaining >= 0 {
                    credits.append(CreditBucket(label: label, value: "\(remaining) left"))
                }
            }
        }

        guard !included.isEmpty || billing != nil || !credits.isEmpty else {
            return .invalidFormat
        }
        return .reading(Reading(organization: organization, included: included, billing: billing, credits: credits))
    }

    /// Formats a rolling window length in milliseconds into a compact chip label such as `"1h window"`.
    static func windowChip(ms: Int?) -> String {
        guard let ms, ms > 0 else { return "1h window" }
        let minutes = max(1, Int((Double(ms) / 60_000.0).rounded()))
        if minutes % 60 == 0 { return "\(minutes / 60)h window" }
        return "\(minutes)m window"
    }

    /// Builds the `QuotaCard` rendered in the **CodeRabbit CLI** section.
    static func card(from reading: Reading, now: Date) -> QuotaCard {
        let title: String
        if let org = reading.organization, let user = reading.billing?.user,
           org.caseInsensitiveCompare(user) != .orderedSame {
            title = "\(org) · \(user)"
        } else {
            title = reading.organization ?? reading.billing?.user ?? text.name
        }

        let badge: String?
        if let status = reading.billing?.usageBillingStatus {
            badge = status.lowercased() == "active" ? "Active" : status.capitalized
        } else {
            badge = nil
        }

        var lines: [QuotaLine] = []
        for window in reading.included {
            let label = window.repository.map { "Included (\($0))" } ?? "Included reviews"
            let used = max(0, window.limit - window.remaining)
            let usedPercent = Double(used) / Double(window.limit) * 100.0
            let waitMs: Int?
            if window.remaining == 0 {
                waitMs = window.nextAvailableInMs ?? window.fullCapacityInMs
            } else if window.remaining < window.limit {
                waitMs = window.fullCapacityInMs ?? window.nextAvailableInMs
            } else {
                waitMs = nil
            }
            let ends: Date?
            let idleChip: String?
            if let waitMs, waitMs > 0 {
                let anchor = window.capturedAt ?? now
                ends = anchor.addingTimeInterval(Double(waitMs) / 1000.0)
                idleChip = nil
            } else {
                ends = nil
                idleChip = windowChip(ms: window.rollingWindowMs)
            }
            lines.append(.meter(
                label: label,
                usedPercent: usedPercent,
                value: "\(window.remaining) of \(window.limit) left",
                ends: ends,
                kind: .allowance,
                idleChip: idleChip
            ))
        }

        if let billing = reading.billing {
            let scopesMatch = billing.scope != nil && billing.capScope != nil
                && billing.scope?.caseInsensitiveCompare(billing.capScope ?? "") == .orderedSame
            let effectiveCapSpend: Int?
            if let explicitCapSpend = billing.capSpendCents {
                effectiveCapSpend = explicitCapSpend
            } else if scopesMatch {
                effectiveCapSpend = billing.spendCents
            } else {
                effectiveCapSpend = nil
            }

            if billing.capIsActive, let cap = billing.capLimitCents, cap > 0, let capSpend = effectiveCapSpend {
                if !scopesMatch {
                    lines.append(.amount(
                        label: "Period spend",
                        value: Quota.money(minor: billing.spendCents, exponent: 2, currency: "USD")
                    ))
                }
                let usedPercent = min(100.0, Double(capSpend) / Double(cap) * 100.0)
                let remainingCents = max(0, cap - capSpend)
                lines.append(.meter(
                    label: "Spending cap",
                    usedPercent: usedPercent,
                    value: "\(Quota.money(minor: remainingCents, exponent: 2, currency: "USD")) left",
                    ends: billing.resetsAt,
                    kind: .allowance
                ))
                lines.append(.amount(label: "Period reviews", value: "\(billing.reviewsCount)"))
            } else {
                lines.append(.amount(
                    label: "Period spend",
                    value: Quota.money(minor: billing.spendCents, exponent: 2, currency: "USD")
                ))
                if billing.capIsActive, let cap = billing.capLimitCents, cap > 0 {
                    lines.append(.amount(
                        label: "Spending cap",
                        value: Quota.money(minor: cap, exponent: 2, currency: "USD")
                    ))
                }
                lines.append(.amount(label: "Period reviews", value: "\(billing.reviewsCount)"))
                if let resetsAt = billing.resetsAt {
                    lines.append(.amount(label: "Period resets", value: Quota.countdown(to: resetsAt, now: now), ends: resetsAt))
                }
            }
        }

        for credit in reading.credits {
            lines.append(.amount(label: credit.label, value: credit.value))
        }

        return QuotaCard(id: "coderabbit_cli", title: title, badge: badge, lines: lines, retrieved: now)
    }

    /// CodeRabbit CLI-specific error captions so Chrome wording never appears on CLI errors.
    static func caption(for problem: QuotaProblem, button: String, pressed: Bool) -> String? {
        switch problem {
        case .signInEnded:
            return "CodeRabbit CLI sign-in ended. Run coderabbit auth login in Terminal, then press \(button)."
        case .unavailable(let status) where status == cliMissing:
            return pressed
                ? "Install the CodeRabbit CLI (coderabbit) and run coderabbit auth login, then press \(button) again."
                : "Install the CodeRabbit CLI (coderabbit) and run coderabbit auth login, then press Refresh."
        case .unavailable(let status) where status == cliFailed:
            return pressed
                ? "CodeRabbit CLI couldn’t complete the request. Run coderabbit auth status in Terminal, then press \(button) again."
                : "CodeRabbit CLI couldn’t complete the request. Showing the last reading. Press Refresh to try again."
        case .offline:
            return pressed
                ? "CodeRabbit CLI timed out. Check your connection, then press \(button) again."
                : "CodeRabbit CLI timed out. Showing the last reading. Press Refresh to try again."
        default:
            return nil
        }
    }
}

/// Manages the independent **CodeRabbit CLI** section (`QuotaSource`), querying `coderabbit usage --agent` across
/// representative local git checkouts and caching the last `QuotaCard` in preferences.
actor CodeRabbitCLISession: QuotaSource {
    static let connectedKey = "coderabbit-cli-connected-v1"
    static let readingKey = "coderabbit-cli-reading-v1"

    private struct StoredReading: Codable, Equatable {
        var cards: [QuotaCard] = []
        var problem: QuotaProblem?
    }

    private let defaults: UserDefaults
    private let cli: CodeRabbitCLIRunner
    private let clock: (@Sendable () -> Date)?
    private var generation = 0

    init(defaults: UserDefaults, cli: CodeRabbitCLIRunner, clock: (@Sendable () -> Date)? = nil) {
        self.defaults = defaults
        self.cli = cli
        self.clock = clock
    }

    func snapshot() async -> ProviderSnapshot { current() }

    func connect(now: Date) async -> ProviderOutcome {
        let started = generation
        switch await queryCLI(now: now) {
        case .card(let card):
            guard generation == started else { return ProviderOutcome(snapshot: current()) }
            defaults.set(true, forKey: Self.connectedKey)
            save(StoredReading(cards: [card], problem: nil))
            return ProviderOutcome(
                snapshot: current(),
                events: [ProviderEvent(account: nil, code: .ready, detail: nil)],
                result: .connected
            )
        case .cancelled:
            return ProviderOutcome(snapshot: current())
        case .problem(let problem):
            guard generation == started else { return ProviderOutcome(snapshot: current()) }
            if defaults.bool(forKey: Self.connectedKey) {
                var stored = loadReading()
                stored.problem = problem
                save(stored)
            }
            let result = ConnectResult.problem(problem)
            return ProviderOutcome(snapshot: current(), events: [result.event], result: result)
        }
    }

    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome {
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderOutcome(snapshot: current()) }
        let started = generation
        switch await queryCLI(now: now) {
        case .card(let card):
            guard generation == started else { return ProviderOutcome(snapshot: current()) }
            save(StoredReading(cards: [card], problem: nil))
            return ProviderOutcome(
                snapshot: current(),
                events: [ProviderEvent(account: nil, code: .ready, detail: nil)]
            )
        case .cancelled:
            return ProviderOutcome(snapshot: current())
        case .problem(let problem):
            guard generation == started else { return ProviderOutcome(snapshot: current()) }
            var stored = loadReading()
            stored.problem = problem
            save(stored)
            return ProviderOutcome(
                snapshot: current(),
                events: [ProviderEvent(account: nil, code: problem.logCode, detail: problem.logDetail)]
            )
        }
    }

    func remove(_ id: String) async -> RemovalOutcome {
        generation += 1
        defaults.removeObject(forKey: Self.connectedKey)
        defaults.removeObject(forKey: Self.readingKey)
        return RemovalOutcome(snapshot: current())
    }

    private enum QueryResult {
        case card(QuotaCard)
        case problem(QuotaProblem)
        case cancelled
    }

    private func queryCLI(now: Date) async -> QueryResult {
        let directories = cli.checkouts()
        let firstDirectory = directories.first
        let secondDirectory = directories.count >= 2 ? directories[1] : nil
        // Run primary and secondary distinct-owner checkout queries concurrently so two repos don't double latency.
        async let primaryAttempt = runSingleQuery(in: firstDirectory, defaultTimestamp: now)
        async let secondaryAttempt = runOptionalSecondaryQuery(in: secondDirectory, defaultTimestamp: now)
        switch await primaryAttempt {
        case .cancelled:
            return .cancelled
        case .reading(var reading):
            if let secondary = await secondaryAttempt {
                guard mergeSecondary(secondary, into: &reading) else { return .cancelled }
            }
            return .card(CodeRabbitCLIUsage.card(from: reading, now: clock?() ?? now))
        case .problem(let primaryProblem):
            // If querying inside a discovered git checkout failed for repository-specific reasons (e.g. unauthorized
            // remote or broken `.git`), verify global CLI usage outside any repository before reporting a session error.
            let blocksFallback: Bool
            switch primaryProblem {
            case .unavailable(status: CodeRabbitCLIUsage.cliMissing), .offline:
                blocksFallback = true
            default:
                blocksFallback = firstDirectory == nil
            }
            guard !blocksFallback else { return .problem(primaryProblem) }
            switch await runSingleQuery(in: nil, defaultTimestamp: now) {
            case .cancelled:
                return .cancelled
            case .reading(var fallbackReading):
                if let secondary = await secondaryAttempt {
                    guard mergeSecondary(secondary, into: &fallbackReading) else { return .cancelled }
                }
                return .card(CodeRabbitCLIUsage.card(from: fallbackReading, now: clock?() ?? now))
            case .problem(let fallbackProblem):
                return .problem(fallbackProblem)
            }
        }
    }

    private func runOptionalSecondaryQuery(in directory: URL?, defaultTimestamp: Date) async -> SingleQueryOutcome? {
        guard let directory else { return nil }
        return await runSingleQuery(in: directory, defaultTimestamp: defaultTimestamp)
    }

    private enum SingleQueryOutcome {
        case reading(CodeRabbitCLIUsage.Reading)
        case problem(QuotaProblem)
        case cancelled
    }

    private func runSingleQuery(in directory: URL?, defaultTimestamp: Date) async -> SingleQueryOutcome {
        if Task.isCancelled { return .cancelled }
        do {
            let data = try await cli.usage(in: directory)
            if Task.isCancelled { return .cancelled }
            let stampedAt = clock?() ?? defaultTimestamp
            switch CodeRabbitCLIUsage.parse(data) {
            case .signInEnded:
                return .problem(.signInEnded)
            case .invalidFormat:
                return .problem(.formatChanged(rule: ProviderRule.codeRabbitCLIResponse.rawValue))
            case .reading(var reading):
                reading.included = reading.included.map { window in
                    var copy = window
                    copy.capturedAt = stampedAt
                    return copy
                }
                return .reading(reading)
            }
        } catch let error as CodeRabbitCLIError {
            switch error {
            case .cancelled:
                return .cancelled
            case .cliMissing:
                return .problem(.unavailable(status: CodeRabbitCLIUsage.cliMissing))
            case .signInExpired:
                return .problem(.signInEnded)
            case .timedOut:
                return .problem(.offline)
            case .failed:
                return .problem(.unavailable(status: CodeRabbitCLIUsage.cliFailed))
            }
        } catch {
            if Task.isCancelled { return .cancelled }
            return .problem(.unavailable(status: CodeRabbitCLIUsage.cliFailed))
        }
    }

    /// Merges best-effort second-checkout `includedReviews` windows into `reading`; returns `false` only when cancelled.
    private func mergeSecondary(
        _ outcome: SingleQueryOutcome, into reading: inout CodeRabbitCLIUsage.Reading
    ) -> Bool {
        if Task.isCancelled { return false }
        switch outcome {
        case .cancelled:
            return false
        case .problem:
            return true
        case .reading(let secondReading):
            let seenRepos = Set(reading.included.compactMap { $0.repository?.lowercased() })
            for extra in secondReading.included {
                if let repo = extra.repository?.lowercased(), seenRepos.contains(repo) { continue }
                if extra.repository == nil, !reading.included.isEmpty { continue }
                reading.included.append(extra)
            }
            return true
        }
    }

    private func loadReading() -> StoredReading {
        guard let data = defaults.data(forKey: Self.readingKey),
              let decoded = try? JSONDecoder().decode(StoredReading.self, from: data) else {
            return StoredReading()
        }
        return decoded
    }

    private func save(_ reading: StoredReading) {
        if let data = try? JSONEncoder().encode(reading) {
            defaults.set(data, forKey: Self.readingKey)
        }
    }

    private func current() -> ProviderSnapshot {
        guard defaults.bool(forKey: Self.connectedKey) else { return ProviderSnapshot() }
        let reading = loadReading()
        var problems: [String: QuotaProblem] = [:]
        if let problem = reading.problem {
            for card in reading.cards { problems[card.id] = problem }
        }
        return ProviderSnapshot(cards: reading.cards, problems: problems, connected: true)
    }
}
