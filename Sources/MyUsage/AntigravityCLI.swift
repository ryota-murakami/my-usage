import Darwin
import Foundation

/// Closed error set reported by ``AntigravityCLI`` so raw subprocess stdout, stderr or paths never cross into logs
/// or UI messages.
enum AntigravityCLIError: Error, Equatable, Sendable {
    /// `agy` was not found, failed to launch, or is older than 1.5.22.
    case cliMissing
    /// The isolated profile folder failed integrity checks, is missing, or `agy` reported an ended sign-in.
    case signInExpired
    /// A CLI invocation exceeded its deadline.
    case timedOut
    /// The CLI exited non-zero for another reason, overflowed its pipe limit, or failed to set up pipes.
    case failed
    /// The caller cancelled the login or ended the pasted-code stream before supplying a code.
    case cancelled
    /// The pasted code or callback link was empty, contained a newline, or exceeded 8 KB.
    case invalidCode
    /// The CLI printed a Google OAuth line that did not match the strict expected URL shape.
    case invalidAuthURL
    /// Creating the private profile directory or pending marker failed.
    case profileCreateFailed
    /// Removing an existing profile directory failed.
    case profileRemoveFailed
}

/// Subprocess and isolated-profile seam for Antigravity, matching OpenUsage's `agy` CLI integration.
///
/// ``AntigravityQuota`` talks only to this protocol so unit tests can drive fake outcomes while integration tests
/// run ``AntigravityCLI`` against real fake `agy` shell scripts.
protocol AntigravityCLIRunner: Sendable {
    /// Creates the `0700` isolated `HOME` directory for a new sign-in profile.
    func create(profile: UUID) throws
    /// Marks a profile directory as an unfinished sign-in so an interrupted launch cleans it up.
    func markPending(_ profile: UUID) throws
    /// Removes the unfinished marker once the profile has been persisted.
    func accept(_ profile: UUID) throws
    /// Stops any active `agy` subprocess using `profile` and deletes its isolated directory.
    /// An already-absent directory or root counts as removed.
    func remove(profile: UUID) throws
    /// Checks `agy --version` (>= 1.5.22) and runs `agy acp --login --disable-telemetry` inside `profile`.
    func signIn(profile: UUID, prompt: @escaping @Sendable (URL) async -> Void,
                pastedCode: AsyncStream<String>) async throws -> Data
    /// Runs `agy usage --json` inside `profile` and returns stdout bytes.
    func usage(profile: UUID) async throws -> Data
    /// Cleans up unfinished or orphaned profile directories at launch and accepts an active pending profile.
    func recoverInterruptedSignIns(activeProfileID: UUID?)
}

/// Thread-safe registry of running `agy` child processes, keyed by canonical profile directory URL.
///
/// Uses `NSLock` rather than macOS 15's `Synchronization.Mutex` so MyUsage stays compatible with macOS 14 and
/// Swift 5.9 CI runners.
private final class AntigravityProcessRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var processes: [URL: [Process]] = [:]

    func withLock<T>(_ body: (inout [URL: [Process]]) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&processes)
    }
}

/// Runs Google's official `agy` CLI in a private per-profile `HOME` directory, matching OpenUsage `v0.8.2-beta.2`
/// (`robinebers/openusage@a22a1cf6`, MIT).
///
/// Each profile lives under `~/Library/Application Support/<bundleId>/Antigravity/<UUID>` with `0700` permissions
/// and runs `agy` with `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1` and `AGY_CLI_DISABLE_AUTO_UPDATE=true`, keeping MyUsage's
/// sign-in isolated from the user's terminal CLI and the shared macOS Keychain.
struct AntigravityCLI: AntigravityCLIRunner {
    /// Minimum supported `agy` CLI version (`1.5.22`), matching OpenUsage.
    static let minimumVersion = (1, 5, 22)
    /// Maximum bytes drained from each pipe (`4 MiB`), matching OpenUsage.
    static let maxPipeBytes = 4_194_304
    /// Marker file inside a profile home while interactive sign-in is in progress.
    static let pendingMarkerName = ".myusage-pending"

    private static let registry = AntigravityProcessRegistry()

    let root: URL
    let executable: URL?
    let versionTimeout: Duration
    let usageTimeout: Duration
    let loginTimeout: Duration

    /// Creates a CLI runner targeting the given profile root and executable.
    ///
    /// - Parameters:
    ///   - root: Parent directory holding UUID profile homes. Defaults to Application Support for MyUsage.
    ///   - executable: Path to the `agy` binary. Defaults to checking `~/.local/bin/agy`, `/opt/homebrew/bin/agy`,
    ///     and `/usr/local/bin/agy` in order.
    ///   - versionTimeout: Deadline for `agy --version`.
    ///   - usageTimeout: Deadline for `agy usage --json`.
    ///   - loginTimeout: Deadline for interactive `agy acp --login --disable-telemetry`.
    init(
        root: URL = URL.applicationSupportDirectory
            .appending(path: CodeRabbitSession.installedBundleIdentifier)
            .appending(path: "Antigravity"),
        executable: URL? = AntigravityCLI.defaultExecutable(),
        versionTimeout: Duration = .seconds(5),
        usageTimeout: Duration = .seconds(30),
        loginTimeout: Duration = .seconds(600)
    ) {
        self.root = root.standardizedFileURL
        self.executable = executable
        self.versionTimeout = versionTimeout
        self.usageTimeout = usageTimeout
        self.loginTimeout = loginTimeout
    }

    /// Searches the three standard installation paths OpenUsage checks for `agy`.
    static func defaultExecutable() -> URL? {
        [
            FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/agy"),
            URL(filePath: "/opt/homebrew/bin/agy"),
            URL(filePath: "/usr/local/bin/agy")
        ].first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Terminates every active `agy` child process started by MyUsage. Called on normal app termination.
    static func stopAll() {
        registry.withLock { running in
            for list in running.values {
                for process in list { stop(process) }
            }
            running.removeAll()
        }
    }

    // MARK: Profile directories

    /// Canonical directory URL for one profile's isolated `HOME`.
    func home(_ profile: UUID) -> URL {
        root.appending(path: profile.uuidString, directoryHint: .isDirectory).standardizedFileURL
    }

    private func pendingMarker(_ profile: UUID) -> URL {
        home(profile).appending(path: Self.pendingMarkerName)
    }

    /// Verifies that both the app support parent and the `Antigravity` root are owned directories not writable by
    /// group or others.
    ///
    /// Uses `attributesOfItem(atPath:)` so symlinks are never traversed.
    func checkRoot(create: Bool = false) throws {
        let fm = FileManager.default
        for directory in [root.deletingLastPathComponent(), root] {
            if create {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            }
            let attributes = try fm.attributesOfItem(atPath: directory.path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory,
                  attributes[.ownerAccountID] as? UInt32 == getuid(),
                  let mode = attributes[.posixPermissions] as? Int, mode & 0o022 == 0 else {
                throw AntigravityCLIError.signInExpired
            }
        }
    }

    /// Verifies that `directory` is an owned `0700` directory containing only subdirectories and single-link regular
    /// files (rejecting symlinks, hard-linked regular files, FIFOs, and sockets).
    func checkHome(_ directory: URL) throws {
        try checkRoot()
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.posixPermissions] as? Int == 0o700,
              attributes[.ownerAccountID] as? UInt32 == getuid() else {
            throw AntigravityCLIError.signInExpired
        }
        var directories = [directory]
        while let parent = directories.popLast() {
            for entry in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
                let info = try fm.attributesOfItem(atPath: entry.path)
                switch info[.type] as? FileAttributeType {
                case .typeDirectory:
                    directories.append(entry)
                case .typeRegular where info[.referenceCount] as? Int == 1:
                    break
                default:
                    throw AntigravityCLIError.signInExpired
                }
            }
        }
    }

    func create(profile: UUID) throws {
        do {
            try checkRoot(create: true)
            try FileManager.default.createDirectory(
                at: home(profile), withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw AntigravityCLIError.profileCreateFailed
        }
    }

    func markPending(_ profile: UUID) throws {
        do {
            try checkHome(home(profile))
            try Data().write(to: pendingMarker(profile), options: .withoutOverwriting)
        } catch {
            throw AntigravityCLIError.profileCreateFailed
        }
    }

    func accept(_ profile: UUID) throws {
        do {
            try checkHome(home(profile))
            try FileManager.default.removeItem(at: pendingMarker(profile))
        } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
            return
        } catch {
            throw AntigravityCLIError.failed
        }
    }

    func remove(profile: UUID) throws {
        try Self.registry.withLock { running in
            let directory = home(profile)
            for process in running.removeValue(forKey: directory) ?? [] { Self.stop(process) }
            // Treat an absent root or already-deleted profile directory as removed so recovery buttons never jam.
            if !FileManager.default.fileExists(atPath: root.path) { return }
            do {
                try checkRoot()
                try FileManager.default.removeItem(at: directory)
            } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
                return
            } catch {
                throw AntigravityCLIError.profileRemoveFailed
            }
        }
    }

    func recoverInterruptedSignIns(activeProfileID: UUID?) {
        let fm = FileManager.default
        do {
            try checkRoot()
            for name in try fm.contentsOfDirectory(atPath: root.path) {
                guard let id = UUID(uuidString: name), name == id.uuidString,
                      (try? fm.attributesOfItem(atPath: home(id).path)[.type] as? FileAttributeType) == .typeDirectory else {
                    continue
                }
                if id == activeProfileID {
                    if (try? fm.attributesOfItem(atPath: pendingMarker(id).path)[.type] as? FileAttributeType) == .typeRegular {
                        try? accept(id)
                    }
                } else {
                    // Any UUID directory other than the persisted active profile is either an interrupted sign-in
                    // or a retired profile left behind by a crash after saving its replacement.
                    try? remove(profile: id)
                }
            }
        } catch {
            return
        }
    }

    // MARK: CLI execution

    func usage(profile: UUID) async throws -> Data {
        try await run(["usage", "--json"], profile: profile, timeout: usageTimeout)
    }

    func signIn(
        profile: UUID, prompt: @escaping @Sendable (URL) async -> Void, pastedCode: AsyncStream<String>
    ) async throws -> Data {
        let versionOutput = try await run(["--version"], profile: profile, timeout: versionTimeout)
        guard Self.isSupportedVersion(versionOutput) else { throw AntigravityCLIError.cliMissing }
        return try await run(
            ["acp", "--login", "--disable-telemetry"], profile: profile, timeout: loginTimeout,
            pastedCode: pastedCode, prompt: prompt
        )
    }

    /// Whether `agy --version` stdout names a three-part semver `>= 1.5.22`.
    static func isSupportedVersion(_ data: Data) -> Bool {
        let parts = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]) else {
            return false
        }
        return (major, minor, patch) >= minimumVersion
    }

    private func run(
        _ arguments: [String], profile: UUID, timeout: Duration,
        pastedCode: AsyncStream<String>? = nil, prompt: @escaping @Sendable (URL) async -> Void = { _ in }
    ) async throws -> Data {
        if Task.isCancelled { throw AntigravityCLIError.cancelled }
        guard let executable else { throw AntigravityCLIError.cliMissing }
        let directory = home(profile)
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = directory
        // Both agy commands store tokens under HOME/.gemini/antigravity-cli; file storage keeps them out of the shared Keychain.
        process.environment = [
            "HOME": directory.path,
            "PATH": "/usr/bin:/bin",
            "AGY_CLI_FORCE_FILE_TOKEN_STORAGE": "1",
            "AGY_CLI_DISABLE_AUTO_UPDATE": "true"
        ]
        let input = Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = pastedCode == nil ? FileHandle.nullDevice : input
        process.standardOutput = output
        process.standardError = errors
        for handle in [output.fileHandleForReading, errors.fileHandleForReading, input.fileHandleForWriting] {
            guard fcntl(handle.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw AntigravityCLIError.failed }
        }
        guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw AntigravityCLIError.failed
        }

        try Self.registry.withLock { running in
            do { try checkHome(directory) } catch { throw AntigravityCLIError.signInExpired }
            do { try process.run() } catch { throw AntigravityCLIError.cliMissing }
            running[directory, default: []].append(process)
        }
        defer {
            Self.registry.withLock { running in
                Self.stop(process)
                running[directory]?.removeAll { $0 === process }
                if running[directory]?.isEmpty == true { running[directory] = nil }
            }
        }

        let deadline = ContinuousClock.now + timeout
        var stdout = Data(), stderr = Data()
        var sentCode = false
        while true {
            if Task.isCancelled { throw AntigravityCLIError.cancelled }
            guard ContinuousClock.now < deadline else { throw AntigravityCLIError.timedOut }
            let exited = !process.isRunning
            try Self.drain(output.fileHandleForReading, into: &stdout)
            try Self.drain(errors.fileHandleForReading, into: &stderr)
            if exited { break }
            if let pastedCode, !sentCode, let url = try AntigravityLogin.authorizationURL(in: stdout) {
                await prompt(url)
                let code = try await Self.waitForCode(pastedCode, process: process, deadline: deadline)
                try Self.writeAll(Data((code + "\n").utf8), to: input.fileHandleForWriting, deadline: deadline)
                do { try input.fileHandleForWriting.close() } catch { throw AntigravityCLIError.failed }
                sentCode = true
            }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { throw AntigravityCLIError.cancelled }
        }

        guard process.terminationStatus == 0 else {
            let message = String(decoding: stderr, as: UTF8.self)
            if message.contains(#"unexpected argument "usage""#) { throw AntigravityCLIError.cliMissing }
            if message.contains("Please sign in to view account usage") { throw AntigravityCLIError.signInExpired }
            throw AntigravityCLIError.failed
        }
        guard pastedCode == nil || sentCode else { throw AntigravityCLIError.failed }
        return stdout
    }

    private static func stop(_ process: Process) {
        guard process.isRunning else { return }
        let pid = process.processIdentifier
        guard kill(pid, SIGKILL) == 0 else { return }
        // Process.waitUntilExit can stall a worker run loop; waitid(WNOWAIT) waits for exit and leaves reaping to Foundation.
        var info = siginfo_t()
        while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1 && errno == EINTR {}
    }

    private static func drain(_ handle: FileHandle, into data: inout Data) throws {
        var bytes = [UInt8](repeating: 0, count: 16_384)
        while true {
            let count = read(handle.fileDescriptor, &bytes, bytes.count)
            if count == 0 || (count < 0 && errno == EAGAIN) { return }
            if count < 0 && errno == EINTR { continue }
            guard count > 0, data.count + count <= maxPipeBytes else { throw AntigravityCLIError.failed }
            data.append(contentsOf: bytes.prefix(count))
        }
    }

    /// Writes the full payload to a non-blocking stdin pipe before `deadline`, handling partial writes and `EAGAIN`.
    private static func writeAll(_ payload: Data, to handle: FileHandle, deadline: ContinuousClock.Instant) throws {
        var offset = 0
        try payload.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            while offset < payload.count {
                guard ContinuousClock.now < deadline else { throw AntigravityCLIError.timedOut }
                let written = write(handle.fileDescriptor, base.advanced(by: offset), payload.count - offset)
                if written > 0 {
                    offset += written
                } else if written < 0 && errno == EINTR {
                    continue
                } else if written < 0 && errno == EAGAIN {
                    usleep(10_000)
                } else {
                    throw AntigravityCLIError.failed
                }
            }
        }
    }

    private static func waitForCode(
        _ input: AsyncStream<String>, process: Process, deadline: ContinuousClock.Instant
    ) async throws -> String {
        try await withThrowingTaskGroup(of: String.self) { tasks in
            defer { tasks.cancelAll() }
            tasks.addTask {
                var iterator = input.makeAsyncIterator()
                guard let value = await iterator.next() else {
                    throw AntigravityCLIError.cancelled
                }
                guard let code = AntigravityLogin.validatedCode(value) else {
                    throw AntigravityCLIError.invalidCode
                }
                return code
            }
            tasks.addTask {
                while process.isRunning {
                    guard ContinuousClock.now < deadline else { throw AntigravityCLIError.timedOut }
                    do { try await Task.sleep(for: .milliseconds(200)) } catch { throw AntigravityCLIError.cancelled }
                }
                throw AntigravityCLIError.failed
            }
            guard let code = try await tasks.next() else { throw AntigravityCLIError.cancelled }
            return code
        }
    }
}

/// Runner used outside the installed bundle (`swift run MyUsage`), so development runs never invoke `agy` or touch
/// the installed app's Antigravity profile folder.
struct DisabledAntigravityCLI: AntigravityCLIRunner {
    func create(profile: UUID) throws { throw AntigravityCLIError.cliMissing }
    func markPending(_ profile: UUID) throws { throw AntigravityCLIError.cliMissing }
    func accept(_ profile: UUID) throws { throw AntigravityCLIError.cliMissing }
    func remove(profile: UUID) throws {}
    func signIn(profile: UUID, prompt: @escaping @Sendable (URL) async -> Void,
                pastedCode: AsyncStream<String>) async throws -> Data { throw AntigravityCLIError.cliMissing }
    func usage(profile: UUID) async throws -> Data { throw AntigravityCLIError.cliMissing }
    func recoverInterruptedSignIns(activeProfileID: UUID?) {}
}
