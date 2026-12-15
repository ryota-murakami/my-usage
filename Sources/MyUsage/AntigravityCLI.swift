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
    /// Marks a profile directory as an unfinished sign-in owned by the current process so an interrupted launch
    /// cleans it up without disturbing another live instance.
    func markPending(_ profile: UUID) throws
    /// Removes the unfinished marker once the profile has been persisted.
    func accept(_ profile: UUID) throws
    /// Stops any active `agy` subprocess using `profile` and deletes its isolated directory.
    /// Only a confirmed `ENOENT` counts as already removed; permission errors throw ``AntigravityCLIError/profileRemoveFailed``.
    func remove(profile: UUID) throws
    /// Checks `agy --version` (>= 1.5.22) and runs `agy acp --login --disable-telemetry` inside `profile`.
    func signIn(profile: UUID, prompt: @escaping @Sendable (URL) async -> Void,
                pastedCode: AsyncStream<String>) async throws -> Data
    /// Runs `agy usage --json` inside `profile` and returns stdout bytes.
    func usage(profile: UUID) async throws -> Data
    /// Cleans up unfinished pending sign-ins (whose owning process exited) and previously retired profiles, returning
    /// any retired profile IDs that still failed to delete.
    @discardableResult
    func recoverInterruptedSignIns(activeProfileID: UUID?, retiredProfileIDs: [UUID], skipPruning: Bool) -> [UUID]
}

/// Thread-safe registry of running `agy` child processes, keyed by canonical profile directory URL.
///
/// Tracks per-process teardown with a `DispatchGroup` so blocking `waitid` runs outside the lock, entries remain
/// visible until the child exits (preventing premature profile pruning), and launches in a directory being removed or
/// during `stopAll()` are rejected cleanly.
private final class AntigravityProcessRegistry: @unchecked Sendable {
    private struct Entry {
        let process: Process
        let stopped = DispatchGroup()
        var stopping = false
    }

    private let lock = NSLock()
    private var entries: [URL: [ObjectIdentifier: Entry]] = [:]
    private var removingDirectories: [URL: Int] = [:]
    private var shutdownCount = 0

    func start(_ process: Process, in directory: URL) throws -> ObjectIdentifier {
        lock.lock()
        defer { lock.unlock() }
        if shutdownCount > 0 || (removingDirectories[directory] ?? 0) > 0 {
            throw AntigravityCLIError.cancelled
        }
        do {
            try process.run()
        } catch {
            if !FileManager.default.fileExists(atPath: directory.path) {
                throw AntigravityCLIError.signInExpired
            }
            throw AntigravityCLIError.cliMissing
        }
        let key = ObjectIdentifier(process)
        entries[directory, default: [:]][key] = Entry(process: process)
        return key
    }

    func finish(_ key: ObjectIdentifier, in directory: URL, stop: (Process) -> Void) {
        let claimed: (process: Process?, group: DispatchGroup?) = {
            lock.lock()
            defer { lock.unlock() }
            guard var entry = entries[directory]?[key] else { return (nil, nil) }
            if entry.stopping { return (nil, entry.stopped) }
            entry.stopping = true
            entry.stopped.enter()
            entries[directory]?[key] = entry
            return (entry.process, entry.stopped)
        }()
        guard let group = claimed.group else { return }
        if let process = claimed.process {
            stop(process)
            removeEntry(key, from: directory)
            group.leave()
        } else {
            group.wait()
        }
    }

    func hasActiveProcesses(in directory: URL) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !(entries[directory]?.isEmpty ?? true)
    }

    func withDirectoryRemoval<T>(_ directory: URL, stop: (Process) -> Void, body: () throws -> T) rethrows -> T {
        var claimed: [(key: ObjectIdentifier, process: Process, group: DispatchGroup)] = []
        var inFlight: [DispatchGroup] = []
        lock.lock()
        removingDirectories[directory, default: 0] += 1
        if var bucket = entries[directory] {
            for (key, var entry) in bucket {
                if entry.stopping {
                    inFlight.append(entry.stopped)
                } else {
                    entry.stopping = true
                    entry.stopped.enter()
                    bucket[key] = entry
                    claimed.append((key, entry.process, entry.stopped))
                }
            }
            entries[directory] = bucket
        }
        lock.unlock()
        defer {
            lock.lock()
            let next = (removingDirectories[directory] ?? 1) - 1
            removingDirectories[directory] = next > 0 ? next : nil
            lock.unlock()
        }

        for (key, process, group) in claimed {
            stop(process)
            removeEntry(key, from: directory)
            group.leave()
        }
        for group in inFlight {
            group.wait()
        }
        return try body()
    }

    func stopAll(stop: (Process) -> Void) {
        var claimed: [(directory: URL, key: ObjectIdentifier, process: Process, group: DispatchGroup)] = []
        var inFlight: [DispatchGroup] = []
        lock.lock()
        shutdownCount += 1
        for directory in Array(entries.keys) {
            guard var bucket = entries[directory] else { continue }
            for (key, var entry) in bucket {
                if entry.stopping {
                    inFlight.append(entry.stopped)
                } else {
                    entry.stopping = true
                    entry.stopped.enter()
                    bucket[key] = entry
                    claimed.append((directory, key, entry.process, entry.stopped))
                }
            }
            entries[directory] = bucket
        }
        lock.unlock()
        defer {
            lock.lock()
            shutdownCount -= 1
            lock.unlock()
        }

        for (directory, key, process, group) in claimed {
            stop(process)
            removeEntry(key, from: directory)
            group.leave()
        }
        for group in inFlight {
            group.wait()
        }
    }

    private func removeEntry(_ key: ObjectIdentifier, from directory: URL) {
        lock.lock()
        entries[directory]?[key] = nil
        if entries[directory]?.isEmpty == true { entries[directory] = nil }
        lock.unlock()
    }
}

/// Sendable liveness probe for one running `Process` so `waitForCode` avoids capturing non-`Sendable` `Process`
/// directly in a `@Sendable` task group closure.
private final class ProcessProbe: @unchecked Sendable {
    private let process: Process
    init(_ process: Process) { self.process = process }
    var isRunning: Bool { process.isRunning }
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
    private let resolveExecutable: @Sendable () -> URL?
    let versionTimeout: Duration
    let usageTimeout: Duration
    let loginTimeout: Duration

    /// Creates a CLI runner that resolves `agy` dynamically on every invocation so installing or moving `agy`
    /// after launch recovers without restarting MyUsage.
    init(
        root: URL = URL.applicationSupportDirectory
            .appending(path: CodeRabbitSession.installedBundleIdentifier)
            .appending(path: "Antigravity"),
        resolveExecutable: @escaping @Sendable () -> URL? = { AntigravityCLI.defaultExecutable() },
        versionTimeout: Duration = .seconds(5),
        usageTimeout: Duration = .seconds(30),
        loginTimeout: Duration = .seconds(600)
    ) {
        self.root = root.standardizedFileURL
        self.resolveExecutable = resolveExecutable
        self.versionTimeout = versionTimeout
        self.usageTimeout = usageTimeout
        self.loginTimeout = loginTimeout
    }

    /// Convenience initializer pinning a fixed executable URL (primarily for tests with fake `agy` scripts).
    init(
        root: URL = URL.applicationSupportDirectory
            .appending(path: CodeRabbitSession.installedBundleIdentifier)
            .appending(path: "Antigravity"),
        executable: URL?,
        versionTimeout: Duration = .seconds(5),
        usageTimeout: Duration = .seconds(30),
        loginTimeout: Duration = .seconds(600)
    ) {
        self.init(
            root: root,
            resolveExecutable: { executable.flatMap { Self.isTrustedExecutable($0) ? $0 : nil } },
            versionTimeout: versionTimeout,
            usageTimeout: usageTimeout,
            loginTimeout: loginTimeout
        )
    }

    /// Searches the three standard installation paths OpenUsage checks for `agy`, validating each resolved target.
    static func defaultExecutable() -> URL? {
        defaultExecutable(in: [
            FileManager.default.homeDirectoryForCurrentUser.appending(path: ".local/bin/agy"),
            URL(filePath: "/opt/homebrew/bin/agy"),
            URL(filePath: "/usr/local/bin/agy")
        ])
    }

    /// Returns the first candidate whose resolved path is a trusted, non-world-writable executable regular file.
    static func defaultExecutable(in candidates: [URL]) -> URL? {
        candidates.first { isTrustedExecutable($0) }
    }

    /// Verifies that `candidate` resolves to an existing executable regular file owned by the current user or root
    /// and not writable by others (rejecting directories and world-writable binaries).
    static func isTrustedExecutable(_ candidate: URL) -> Bool {
        let fm = FileManager.default
        let resolved = candidate.resolvingSymlinksInPath()
        guard let attributes = try? fm.attributesOfItem(atPath: resolved.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let owner = attributes[.ownerAccountID] as? UInt32, owner == getuid() || owner == 0,
              let mode = attributes[.posixPermissions] as? Int, mode & 0o002 == 0,
              fm.isExecutableFile(atPath: resolved.path) else {
            return false
        }
        return true
    }

    /// Terminates every active `agy` child process started by MyUsage. Called on normal app termination.
    static func stopAll() {
        registry.stopAll(stop: stop)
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

    /// Verifies that `directory` is an owned `0700` directory containing only owned subdirectories, single-link
    /// regular files, and internal symlinks whose resolved target is an owned single-link regular file inside
    /// `directory` (such as `agy`'s `.gemini/antigravity-cli/cli.log -> log/cli-*.log`).
    ///
    /// Rejects external symlinks, dangling symlinks, symlinks to directories, hard-linked regular files, FIFOs, and
    /// sockets. Called by `markPending`, `accept`, and `run` before every `agy` invocation.
    func checkHome(_ directory: URL) throws {
        try checkRoot()
        let fm = FileManager.default
        let attributes = try fm.attributesOfItem(atPath: directory.path)
        guard attributes[.type] as? FileAttributeType == .typeDirectory,
              attributes[.posixPermissions] as? Int == 0o700,
              attributes[.ownerAccountID] as? UInt32 == getuid(),
              let canonicalHome = Self.canonicalPath(directory.path) else {
            throw AntigravityCLIError.signInExpired
        }
        let homePrefix = canonicalHome.hasSuffix("/") ? canonicalHome : canonicalHome + "/"
        var directories = [directory]
        while let parent = directories.popLast() {
            for entry in try fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) {
                let info = try fm.attributesOfItem(atPath: entry.path)
                // Every entry inside the isolated profile must remain owned by the current user.
                guard info[.ownerAccountID] as? UInt32 == getuid() else {
                    throw AntigravityCLIError.signInExpired
                }
                switch info[.type] as? FileAttributeType {
                case .typeDirectory:
                    directories.append(entry)
                case .typeRegular where info[.referenceCount] as? Int == 1:
                    break
                case .typeSymbolicLink:
                    // agy maintains `.gemini/antigravity-cli/cli.log -> log/cli-*.log`; allow only owned symlinks
                    // resolving to an owned single-link regular file strictly inside this profile directory.
                    guard let target = Self.canonicalPath(entry.path),
                          target.hasPrefix(homePrefix),
                          let targetInfo = try? fm.attributesOfItem(atPath: target),
                          targetInfo[.type] as? FileAttributeType == .typeRegular,
                          targetInfo[.ownerAccountID] as? UInt32 == getuid(),
                          targetInfo[.referenceCount] as? Int == 1 else {
                        throw AntigravityCLIError.signInExpired
                    }
                default:
                    throw AntigravityCLIError.signInExpired
                }
            }
        }
    }

    /// Resolves `path` with `realpath(3)` so containment checks compare canonical paths (handling `/var` vs
    /// `/private/var` and rejecting dangling or cyclic symlinks).
    private static func canonicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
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
            // Stamp the owning PID so a second app instance never prunes an active in-progress sign-in.
            try Data("\(getpid())\n".utf8).write(to: pendingMarker(profile), options: .withoutOverwriting)
        } catch {
            throw AntigravityCLIError.profileCreateFailed
        }
    }

    func accept(_ profile: UUID) throws {
        // Verify the profile directory first so a missing profile never looks like a missing pending marker.
        do {
            try checkHome(home(profile))
        } catch {
            throw AntigravityCLIError.signInExpired
        }
        do {
            try FileManager.default.removeItem(at: pendingMarker(profile))
        } catch let error where Self.isNotFoundError(error) {
            return
        } catch {
            throw AntigravityCLIError.failed
        }
    }

    func remove(profile: UUID) throws {
        let directory = home(profile)
        // Stop active processes and block concurrent launches in `directory` while deleting it outside the lock.
        try Self.registry.withDirectoryRemoval(directory, stop: Self.stop) {
            let fm = FileManager.default
            // Confirm root existence via attributesOfItem (not fileExists, which returns false on EACCES).
            do {
                _ = try fm.attributesOfItem(atPath: root.path)
            } catch let error where Self.isNotFoundError(error) {
                return
            } catch {
                throw AntigravityCLIError.profileRemoveFailed
            }
            do {
                try checkRoot()
                try fm.removeItem(at: directory)
            } catch let error where Self.isNotFoundError(error) {
                return
            } catch {
                throw AntigravityCLIError.profileRemoveFailed
            }
        }
    }

    @discardableResult
    func recoverInterruptedSignIns(activeProfileID: UUID?, retiredProfileIDs: [UUID], skipPruning: Bool) -> [UUID] {
        // If stored profile metadata exists but failed to decode, keep every directory intact rather than pruning blind.
        guard !skipPruning else { return retiredProfileIDs }
        let fm = FileManager.default
        var remainingRetired: [UUID] = []
        let retiredSet = Set(retiredProfileIDs)
        do {
            try checkRoot()
            for name in try fm.contentsOfDirectory(atPath: root.path) {
                guard let id = UUID(uuidString: name), name == id.uuidString,
                      (try? fm.attributesOfItem(atPath: home(id).path)[.type] as? FileAttributeType) == .typeDirectory else {
                    continue
                }
                let markerURL = pendingMarker(id)
                let hasPendingMarker = (try? fm.attributesOfItem(atPath: markerURL.path)[.type] as? FileAttributeType) == .typeRegular
                if id == activeProfileID {
                    if hasPendingMarker { try? accept(id) }
                    continue
                }
                if retiredSet.contains(id) {
                    if (try? remove(profile: id)) == nil { remainingRetired.append(id) }
                } else if hasPendingMarker, !Self.isPendingOwnerAlive(markerURL) {
                    // Only prune unreferenced directories explicitly marked pending whose owning process has exited.
                    if !Self.registry.hasActiveProcesses(in: home(id)) { try? remove(profile: id) }
                }
            }
            // Retry any retired IDs whose directories might still exist or need removal confirmation.
            for id in retiredProfileIDs where id != activeProfileID && !remainingRetired.contains(id) {
                if (try? remove(profile: id)) == nil { remainingRetired.append(id) }
            }
        } catch {
            return retiredProfileIDs
        }
        return remainingRetired
    }

    private static func isPendingOwnerAlive(_ markerURL: URL) -> Bool {
        guard let text = try? String(contentsOf: markerURL, encoding: .utf8),
              let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0 else {
            return false
        }
        // kill(pid, 0) returns 0 or EPERM when a live process owns the PID; ESRCH means it has exited.
        return kill(pid, 0) == 0 || errno == EPERM
    }

    private static func isNotFoundError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain {
            return nsError.code == CocoaError.fileNoSuchFile.rawValue
                || nsError.code == CocoaError.fileReadNoSuchFile.rawValue
        }
        if nsError.domain == NSPOSIXErrorDomain {
            return nsError.code == Int(ENOENT)
        }
        return false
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

    /// Whether `agy --version` stdout names a three-part non-negative semver `>= 1.5.22`.
    static func isSupportedVersion(_ data: Data) -> Bool {
        let parts = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              let major = Int(parts[0]), let minor = Int(parts[1]), let patch = Int(parts[2]) else {
            return false
        }
        return (major, minor, patch) >= minimumVersion
    }

    private func run(
        _ arguments: [String], profile: UUID, timeout: Duration,
        pastedCode: AsyncStream<String>? = nil, prompt: @escaping @Sendable (URL) async -> Void = { _ in }
    ) async throws -> Data {
        if Task.isCancelled { throw AntigravityCLIError.cancelled }
        guard let executable = resolveExecutable() else { throw AntigravityCLIError.cliMissing }
        let directory = home(profile)
        // Validate profile directory integrity before taking the process-registry lock.
        do { try checkHome(directory) } catch { throw AntigravityCLIError.signInExpired }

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
        let input: Pipe? = pastedCode == nil ? nil : Pipe()
        let output = Pipe()
        let errors = Pipe()
        process.standardInput = input ?? FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = errors
        var nonBlockingHandles = [output.fileHandleForReading, errors.fileHandleForReading]
        if let input {
            nonBlockingHandles.append(input.fileHandleForWriting)
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw AntigravityCLIError.failed
            }
        }
        for handle in nonBlockingHandles {
            guard fcntl(handle.fileDescriptor, F_SETFL, O_NONBLOCK) == 0 else { throw AntigravityCLIError.failed }
        }

        let key = try Self.registry.start(process, in: directory)
        defer { Self.registry.finish(key, in: directory, stop: Self.stop) }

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
            if let pastedCode, let input, !sentCode, let url = try AntigravityLogin.authorizationURL(in: stdout) {
                await prompt(url)
                let code = try await Self.waitForCode(pastedCode, probe: ProcessProbe(process), deadline: deadline)
                try await Self.writeAll(Data((code + "\n").utf8), to: input.fileHandleForWriting, deadline: deadline)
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
        // Guard against pid <= 0 so kill() can never signal MyUsage's own process group or all user processes.
        guard pid > 0 else { return }
        let pgid = getpgid(pid)
        if pgid == pid {
            _ = kill(-pgid, SIGKILL)
        } else {
            guard kill(pid, SIGKILL) == 0 else { return }
        }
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

    /// Writes the full payload to a non-blocking stdin pipe before `deadline`, suspending cleanly on `EAGAIN`.
    private static func writeAll(_ payload: Data, to handle: FileHandle, deadline: ContinuousClock.Instant) async throws {
        var offset = 0
        while offset < payload.count {
            if Task.isCancelled { throw AntigravityCLIError.cancelled }
            guard ContinuousClock.now < deadline else { throw AntigravityCLIError.timedOut }
            let written: Int = payload.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return 0 }
                return write(handle.fileDescriptor, base.advanced(by: offset), payload.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0 && errno == EINTR {
                continue
            } else if written < 0 && errno == EAGAIN {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { throw AntigravityCLIError.cancelled }
            } else {
                throw AntigravityCLIError.failed
            }
        }
    }

    private static func waitForCode(
        _ input: AsyncStream<String>, probe: ProcessProbe, deadline: ContinuousClock.Instant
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
                while probe.isRunning {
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
    @discardableResult
    func recoverInterruptedSignIns(activeProfileID: UUID?, retiredProfileIDs: [UUID], skipPruning: Bool) -> [UUID] { [] }
}
