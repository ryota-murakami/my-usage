import AppKit
import Darwin
import Foundation
import LocalAuthentication
import Security
import SQLite3

// MARK: - A stored sign-in

/// One cookie of a stored sign-in. Its value is a credential.
///
/// It describes itself as `<redacted>`, so a value that slips into a log call or a string never shows.
struct SiteCookie: Equatable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let name: String
    let value: String
    /// When the browser would drop the cookie; `nil` for a cookie without an expiry.
    let expires: Date?

    var description: String { "SiteCookie(<redacted>)" }
    var debugDescription: String { description }
}

/// The cookies one Chrome profile would send to one host: the sign-in of a provider other than CodeRabbit.
///
/// ``SiteCookieStore`` produces it inside a press of the provider's button. The provider keeps it in the
/// Keychain through ``SecretStore`` and nowhere else: it never enters preferences, a log or an error.
struct SiteCookieSession: Equatable, Codable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let cookies: [SiteCookie]

    var description: String { "SiteCookieSession(<redacted>)" }
    var debugDescription: String { description }

    /// The `Cookie` header for a request sent at `now`, built from the cookies that have not expired.
    ///
    /// - Parameters:
    ///   - now: The moment the request is sent.
    ///   - required: A cookie the request is useless without. When it has expired the result is `nil`.
    /// - Returns: `name=value; name2=value2`, or `nil` when nothing usable is left, which callers treat as
    ///   signed out.
    func header(now: Date, requiring required: String? = nil) -> String? {
        let live = cookies.filter { cookie in cookie.expires.map { $0 > now } ?? true }
        if let required, !live.contains(where: { $0.name == required }) { return nil }
        guard !live.isEmpty else { return nil }
        return live.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
    }

    /// The sign-in after a reply: each of its cookies that the reply sets anew takes the new value and expiry.
    ///
    /// The Claude Console and muse.ai may renew a session cookie in any reply. MyUsage used to send the value it
    /// took from Chrome until the service stopped accepting it, so a stored sign-in could end before the one in
    /// Chrome. ``ClaudeConsoleAccounts`` and ``MuseSession`` call this after every request that carried the
    /// sign-in, keep the result, and send it from then on, as CodeRabbit's session does with its cookie.
    ///
    /// Only cookies the sign-in holds are taken over: a reply's other cookies are not part of it. A cookie the
    /// reply deletes, with an empty value or an expiry that has passed, is ignored; the next request shows whether
    /// the service still accepts the sign-in. A cookie whose value stays is taken over only when its expiry moves
    /// a day or more later, so that a service that renews the expiry in every reply does not cause a Keychain
    /// write every time.
    ///
    /// - Parameters:
    ///   - cookies: The reply's `Set-Cookie`s, as ``URLSessionTransport`` reduced them.
    ///   - now: The moment an expiry is judged against.
    /// - Returns: The renewed sign-in, or this one when the reply renews nothing.
    func renewed(by cookies: [ReplyCookie], now: Date) -> SiteCookieSession {
        var kept = self.cookies
        for cookie in cookies {
            guard !cookie.value.isEmpty, cookie.expires.map({ $0 > now }) ?? true,
                  let index = kept.firstIndex(where: { $0.name == cookie.name }) else { continue }
            // A cookie without an expiry counts as the latest one.
            let later = (cookie.expires ?? .distantFuture).timeIntervalSince(kept[index].expires ?? .distantFuture)
            guard cookie.value != kept[index].value || later >= 86_400 else { continue }
            kept[index] = SiteCookie(name: cookie.name, value: cookie.value, expires: cookie.expires)
        }
        return SiteCookieSession(cookies: kept)
    }
}

// MARK: - Chrome's cookies for a site

/// One scan of Chrome's cookie store for a site, recording whether any other profile or root failed to read or decrypt.
struct SiteCookieScan: Equatable, Sendable {
    let sessions: [SiteCookieSession]
    /// `true` when at least one profile database or Chrome data folder could not be read or decrypted alongside usable
    /// sessions, so callers avoid caching an incomplete idle stamp.
    let hadPartialFailure: Bool
}

/// Chrome's cookie store for a site other than CodeRabbit. Tests replace it with a scripted store.
///
/// CodeRabbit keeps its own protocol, ``ChromeSessionStore``, which predates this one and belongs to the provider
/// that was verified live: it takes every `cr-session` row, not one sign-in per profile. Both real stores read
/// Chrome through ``ChromeCookieReader``.
protocol SiteCookieStore: Sendable {
    /// Returns one session per Chrome profile that holds cookies for `host`.
    ///
    /// The installed app's store reads on a queue of its own, so the provider's actor waits for it without holding
    /// a thread of the concurrency pool while macOS shows its prompt.
    ///
    /// - Parameters:
    ///   - host: The host the requests go to, such as `platform.claude.com`.
    ///   - required: A cookie a profile must hold to count; `nil` takes any profile with a cookie for the host.
    ///   - only: The cookies to keep; `nil` keeps every cookie a request to `host` would carry.
    ///   - interactive: Whether macOS may show its Keychain prompt. Only a press of the provider's button
    ///     passes `true`.
    ///   - now: The moment expiry is judged against.
    /// - Throws: ``ChromeStoreError``.
    func sessions(host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) async throws -> [SiteCookieSession]

    /// Returns Chrome sessions alongside whether another profile or Chrome root failed to read or decrypt.
    func sessionsWithStatus(host: String, required: String?, only: Set<String>?,
                            interactive: Bool, now: Date) async throws -> SiteCookieScan

    /// A token that changes whenever Chrome writes its cookie files, from the files' sizes and modification times.
    ///
    /// It reads no cookie value and does not ask the Keychain, so a provider may call it while it waits for the
    /// owner to sign in, without the press the Safety rule requires for a cookie read. `nil` means Chrome has no
    /// cookie file to watch.
    func stamp() -> String?

    /// Whether this store supports opening an isolated Chrome `--user-data-dir` window for multi-account sign-in.
    var supportsIsolatedSignIn: Bool { get }

    /// Reads sessions from one specific isolated Chrome `--user-data-dir` only.
    func sessions(in directory: URL, host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) async throws -> [SiteCookieSession]

    /// Cookie-file stamp for one specific isolated Chrome `--user-data-dir`, or `nil` before Chrome writes its cookie file.
    func stamp(in directory: URL) -> String?

    /// Requests macOS Keychain access to Chrome Safe Storage interactively when not yet granted.
    ///
    /// Called on an explicit user press before launching a persistent isolated sign-in browser so any macOS
    /// Keychain prompt appears immediately instead of failing non-interactively during background polling.
    func ensureSafeStorageAccess() async throws
}

extension SiteCookieStore {
    var supportsIsolatedSignIn: Bool { false }

    func sessionsWithStatus(host: String, required: String?, only: Set<String>?,
                            interactive: Bool, now: Date) async throws -> SiteCookieScan {
        SiteCookieScan(
            sessions: try await sessions(host: host, required: required, only: only,
                                         interactive: interactive, now: now),
            hadPartialFailure: false
        )
    }

    func sessions(in directory: URL, host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) async throws -> [SiteCookieSession] {
        []
    }

    func stamp(in directory: URL) -> String? { nil }

    func ensureSafeStorageAccess() async throws {}
}

/// Failures raised while preparing a persistent isolated Chrome profile before sign-in.
enum IsolatedSignInError: Error, Equatable, Sendable {
    /// The persistent Chrome profile stayed locked because its Chrome window did not exit within the wait window.
    case profileInUse
    /// Deleting previous site cookies or checkpointing SQLite WAL failed while preparing the persistent profile.
    case cookieClearFailed

    var code: String {
        switch self {
        case .profileInUse: return "chrome:profile_in_use"
        case .cookieClearFailed: return "chrome:cookie_clear_failed"
        }
    }
}

/// Exact kernel identity of a launched isolated Google Chrome instance.
///
/// Pairs `processIdentifier` with the kernel's `kinfo_proc.kp_proc.p_starttime` (`sysctl(KERN_PROC_PID)`) so
/// ``IsolatedChromeSignIn/terminateIfOwning(_:userDataDirectory:)`` can defeat PID reuse even if a stale
/// `SingletonLock` remained on disk.
struct IsolatedChromeProcess: Equatable, Sendable {
    let processIdentifier: pid_t
    let startTimeSeconds: Int
    let startTimeMicroseconds: Int32
}

/// Result of launching an isolated Google Chrome instance for multi-account sign-in.
enum IsolatedChromeOpening: Equatable, Sendable {
    /// Chrome launched; carries its kernel-verified handle when available (or `nil` to fail closed on auto-close).
    case opened(IsolatedChromeProcess?)
    case notInstalled
    case failed
}

/// Manages ephemeral isolated Google Chrome `--user-data-dir` directories for multi-account Claude Console sign-in.
///
/// Signing out on `platform.claude.com` inside a shared Chrome profile revokes that `sessionKey` on Anthropic's server
/// (`403 account_session_invalid`). Launching a separate Chrome instance with `--user-data-dir` lets the owner sign in
/// to an additional account (with full Google OAuth, Apple Sign-In, and Passkey support) without touching or logging
/// out any existing Chrome session. Cookie-backed sign-in opts into `--disable-features=KeychainKeyProviderUserDataDirProtection`
/// so Chrome 158/159+ writes `v10` cookies decryptable via `Chrome Safe Storage`.
enum IsolatedChromeSignIn {
    /// Named persistent profile folder under ``defaultRoot`` reused across Claude Console sign-ins.
    static let claudeConsoleProfileName = "ClaudeConsole"
    /// 1Password Chrome Native Messaging host manifest filename.
    static let onePasswordManifestName = "com.1password.1password.json"
    /// SQLite's `SQLITE_TRANSIENT` destructor so SQLite copies bound parameter strings.
    private static let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Root folder under Application Support holding isolated Chrome user-data directories (`<UUID>` ephemeral and
    /// named persistent profiles such as `ClaudeConsole`).
    static var defaultRoot: URL {
        URL.applicationSupportDirectory
            .appending(path: CodeRabbitSession.installedBundleIdentifier)
            .appending(path: "ChromeSignIn")
    }

    /// Default main Google Chrome data root where 1Password writes its user-level Native Messaging host manifest.
    static var defaultMainChromeRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome", isDirectory: true)
    }

    /// Legacy Caches mirror root created by Chrome runs that predated `--disk-cache-dir=<userDataDirectory>/Cache`.
    static var defaultCacheRoot: URL {
        URL.cachesDirectory
            .appending(path: CodeRabbitSession.installedBundleIdentifier)
            .appending(path: "ChromeSignIn")
    }

    /// Builds the command-line arguments passed to a dedicated Google Chrome instance for `userDataDirectory`.
    ///
    /// - Parameters:
    ///   - url: The sign-in page to open.
    ///   - userDataDirectory: `0700` `--user-data-dir` folder owned by this sign-in attempt.
    ///   - disableUserDataDirCookieProtection: Pass `true` only for cookie-backed providers (Claude Console) so Chrome
    ///     158/159+ encrypts isolated cookies as `v10` (`Chrome Safe Storage`) instead of `v11`; Local Storage providers
    ///     (OpenAI) leave this `false`.
    ///   - disableSessionRestore: Pass `true` for persistent profiles so Chrome opens straight to `url` instead of
    ///     restoring prior tabs or session state.
    static func launchArguments(
        url: URL,
        userDataDirectory: URL,
        disableUserDataDirCookieProtection: Bool = false,
        disableSessionRestore: Bool = false
    ) -> [String] {
        var arguments = [
            "--user-data-dir=\(userDataDirectory.path)",
            "--disk-cache-dir=\(userDataDirectory.appendingPathComponent("Cache", isDirectory: true).path)"
        ]
        if disableUserDataDirCookieProtection {
            arguments.append("--disable-features=KeychainKeyProviderUserDataDirProtection")
        }
        if disableSessionRestore {
            arguments.append("--no-restore-session-state")
        }
        arguments += [
            "--no-first-run",
            "--no-default-browser-check",
            url.absoluteString
        ]
        return arguments
    }

    /// Creates a fresh `0700` `<UUID>` directory inside `root` for one ephemeral isolated sign-in window.
    static func createDirectory(in root: URL = defaultRoot) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return directory
    }

    /// Ensures a named persistent `0700` directory exists inside `root` (never a UUID, so stale ephemeral pruning skips it).
    static func persistentDirectory(named name: String, in root: URL = defaultRoot) throws -> URL {
        precondition(!name.isEmpty && !name.contains("/") && name != "." && name != ".." && UUID(uuidString: name) == nil,
                     "Persistent profile name must be a non-UUID single path component.")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return directory
    }

    /// Returns existing isolated `<UUID>` directories under `root`, oldest first.
    static func existingDirectories(in root: URL = defaultRoot) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.filter { entry in
            UUID(uuidString: entry.lastPathComponent) != nil
                && (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }.sorted { lhs, rhs in
            let leftDate = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rightDate = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return leftDate < rightDate
        }
    }

    /// Extracts the positive PID recorded in Chromium's `SingletonLock` symlink (`<host>-<pid>`), or `nil` if absent or malformed.
    static func singletonLockPID(in directory: URL) -> pid_t? {
        let lockPath = directory.appendingPathComponent("SingletonLock").path
        guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: lockPath),
              let dash = target.lastIndex(of: "-"),
              let pid = pid_t(target[target.index(after: dash)...]),
              pid > 0 else {
            return nil
        }
        return pid
    }

    /// Reads the kernel process start timestamp (`kinfo_proc.kp_proc.p_un.__p_starttime`) for `pid` via `sysctl(KERN_PROC_PID)`.
    static func processStartTime(for pid: pid_t) -> (seconds: Int, microseconds: Int32)? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let status = sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0)
        guard status == 0, size == MemoryLayout<kinfo_proc>.size, info.kp_proc.p_pid == pid else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return (Int(start.tv_sec), start.tv_usec)
    }

    /// Whether a live Chrome instance currently holds `SingletonLock` inside `directory`.
    ///
    /// On macOS, Chromium creates `SingletonLock` as a symlink whose target ends in `-<pid>` (which appears broken to
    /// `fileExists(atPath:)`), so `attributesOfItem(atPath:)` (`lstat`) and `kill(pid, 0)` liveness are used.
    static func isLocked(_ directory: URL) -> Bool {
        let lockPath = directory.appendingPathComponent("SingletonLock").path
        guard (try? FileManager.default.attributesOfItem(atPath: lockPath)) != nil else { return false }
        guard let pid = singletonLockPID(in: directory) else { return true }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// Gracefully terminates `process` ONLY when it is verified to be the exact Chrome instance owning `userDataDirectory`.
    ///
    /// Enforces four fail-closed checks so neither the user's main Google Chrome nor a recycled PID after a stale
    /// `SingletonLock` can ever be closed: positive non-self PID, exact `SingletonLock` PID match, exact kernel
    /// `p_starttime` match, and a live `com.google.Chrome` `NSRunningApplication`. Never calls `forceTerminate()`.
    @discardableResult
    static func terminateIfOwning(_ process: IsolatedChromeProcess?, userDataDirectory: URL) -> Bool {
        guard let process,
              process.processIdentifier > 0,
              process.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return false
        }
        guard singletonLockPID(in: userDataDirectory) == process.processIdentifier else { return false }
        guard let liveStart = processStartTime(for: process.processIdentifier),
              liveStart.seconds == process.startTimeSeconds,
              liveStart.microseconds == process.startTimeMicroseconds else {
            return false
        }
        guard let app = NSRunningApplication(processIdentifier: process.processIdentifier),
              app.bundleIdentifier == "com.google.Chrome",
              !app.isTerminated else {
            return false
        }
        return app.terminate()
    }

    private static let ownersLock = NSLock()
    /// Live launched Chrome process handles keyed by standardized directory path so app-quit pruning cannot delete a
    /// booting profile before Chrome writes `SingletonLock`.
    private static var activeOwners: [String: IsolatedChromeProcess] = [:]

    /// Records `process` as the live owner of `directory` until it exits.
    static func registerOwner(_ process: IsolatedChromeProcess, for directory: URL) {
        let key = directory.standardizedFileURL.path
        ownersLock.withLock { activeOwners[key] = process }
    }

    /// Removes any tracked owner entry for `directory` (used by tests to clean up synthetic registrations).
    static func unregisterOwner(for directory: URL) {
        let key = directory.standardizedFileURL.path
        ownersLock.withLock { _ = activeOwners.removeValue(forKey: key) }
    }

    /// Returns `true` when `directory` has a registered launched Chrome process that is still alive.
    private static func hasLiveOwner(for directory: URL) -> Bool {
        let key = directory.standardizedFileURL.path
        let registered = ownersLock.withLock { activeOwners[key] }
        guard let registered else { return false }
        if isProcessAlive(registered) { return true }
        ownersLock.withLock {
            if activeOwners[key] == registered { activeOwners.removeValue(forKey: key) }
        }
        return false
    }

    /// Returns `true` when `process` still refers to the same live OS process (matching kernel `p_starttime`).
    static func isProcessAlive(_ process: IsolatedChromeProcess) -> Bool {
        guard process.processIdentifier > 0,
              let liveStart = processStartTime(for: process.processIdentifier) else {
            return false
        }
        return liveStart.seconds == process.startTimeSeconds
            && liveStart.microseconds == process.startTimeMicroseconds
    }

    /// Reads `argv[0..<argc]` for `pid` via `sysctl(KERN_PROCARGS2)` (never scanning `envp`) and returns whether any
    /// argument equals `exactArgument` (exact match so sibling profile paths like `ClaudeConsole-Backup` never match).
    static func processCommandLineHasArgument(_ pid: pid_t, exactArgument: String) -> Bool {
        guard pid > 0, !exactArgument.isEmpty else { return false }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return false
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return false
        }
        let argc = buffer.withUnsafeBytes { raw -> Int32 in
            raw.loadUnaligned(as: Int32.self)
        }
        guard argc > 0 else { return false }
        var index = MemoryLayout<Int32>.size
        // Skip the executable path C string and trailing NUL padding before argv[0].
        while index < size, buffer[index] != 0 { index += 1 }
        while index < size, buffer[index] == 0 { index += 1 }
        var parsedArgs = 0
        while index < size, parsedArgs < argc {
            let start = index
            while index < size, buffer[index] != 0 { index += 1 }
            if let arg = String(bytes: buffer[start..<index], encoding: .utf8), arg == exactArgument {
                return true
            }
            parsedArgs += 1
            index += 1
        }
        return false
    }

    /// Gracefully terminates any verified dedicated Google Chrome instance currently holding `directory`, including
    /// an instance left open across a MyUsage restart.
    ///
    /// Fails closed on main Chrome or any non-Chrome/recycled PID by verifying `SingletonLock` PID, `com.google.Chrome`
    /// bundle ID, and either a matching registered `IsolatedChromeProcess` start time or exact `--user-data-dir=<directory>`
    /// in kernel `KERN_PROCARGS2` `argv`. Never calls `forceTerminate()`.
    @discardableResult
    static func terminatePersistentOwnerIfRunning(in directory: URL) -> Bool {
        let key = directory.standardizedFileURL.path
        if let registered = ownersLock.withLock({ activeOwners[key] }) {
            if terminateIfOwning(registered, userDataDirectory: directory) {
                return true
            }
            // Handle a booting dedicated Chrome instance that has not written SingletonLock yet by verifying its
            // kernel start time, bundle ID, and exact `--user-data-dir` argv before terminating.
            if registered.processIdentifier != ProcessInfo.processInfo.processIdentifier,
               isProcessAlive(registered),
               let app = NSRunningApplication(processIdentifier: registered.processIdentifier),
               app.bundleIdentifier == "com.google.Chrome",
               !app.isTerminated,
               processCommandLineHasArgument(registered.processIdentifier, exactArgument: "--user-data-dir=\(key)")
                || processCommandLineHasArgument(registered.processIdentifier, exactArgument: "--user-data-dir=\(directory.path)") {
                return app.terminate()
            }
        }
        guard let pid = singletonLockPID(in: directory),
              pid > 0,
              pid != ProcessInfo.processInfo.processIdentifier else {
            return false
        }
        guard let app = NSRunningApplication(processIdentifier: pid),
              app.bundleIdentifier == "com.google.Chrome",
              !app.isTerminated else {
            return false
        }
        // Match both standardized and raw path forms so `/var` vs `/private/var` symlinks never miss a legitimate owner.
        let matchesFlag = processCommandLineHasArgument(pid, exactArgument: "--user-data-dir=\(key)")
            || processCommandLineHasArgument(pid, exactArgument: "--user-data-dir=\(directory.path)")
        guard matchesFlag else { return false }
        return app.terminate()
    }

    /// Deletes cookies for `domains` (exact and subdomains) from every Chrome profile SQLite database under
    /// `userDataDirectory`, removes Chrome session-restore folders (`Sessions`, `Session Storage`), and checkpoints
    /// SQLite WAL strictly while unlocked so no HTTP logout request is ever sent to the remote site.
    ///
    /// Preserves all unrelated cookies (Google accounts, Apple ID), installed extensions, and browser preferences.
    /// Never reads, logs, or prints any cookie value or `encrypted_value`.
    static func clearCookies(forBaseDomains domains: [String], in userDataDirectory: URL) throws {
        guard !isLocked(userDataDirectory), !hasLiveOwner(for: userDataDirectory) else {
            throw IsolatedSignInError.profileInUse
        }
        let normalizedDomains = Array(Set(
            domains.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
                .filter { !$0.isEmpty }
        ))
        guard !normalizedDomains.isEmpty else { return }

        let fm = FileManager.default
        let discovered = ChromeCookieReader.profileFolders(in: [userDataDirectory])
        guard !discovered.hadUnreadableFolder else {
            throw IsolatedSignInError.cookieClearFailed
        }
        for profileFolder in discovered.folders {
            // Recheck profile ownership before mutating session folders or opening each cookie SQLite database
            // because advisory flock only serializes MyUsage callers, not an externally launched Chrome process.
            guard !isLocked(userDataDirectory), !hasLiveOwner(for: userDataDirectory) else {
                throw IsolatedSignInError.profileInUse
            }
            // Remove Chrome's tab/session-restore state so reopening never resurrects a prior Anthropic tab or
            // sessionStorage entry while preserving Extensions, Local Extension Settings, Preferences, and Google cookies.
            for sessionFolder in ["Sessions", "Session Storage"] {
                let target = profileFolder.appendingPathComponent(sessionFolder, isDirectory: true)
                if fm.fileExists(atPath: target.path) {
                    do {
                        try fm.removeItem(at: target)
                    } catch {
                        if fm.fileExists(atPath: target.path) {
                            throw IsolatedSignInError.cookieClearFailed
                        }
                    }
                }
            }
            let candidates = [
                profileFolder.appendingPathComponent("Network/Cookies"),
                profileFolder.appendingPathComponent("Cookies")
            ]
            for dbURL in candidates where fm.fileExists(atPath: dbURL.path) {
                guard !isLocked(userDataDirectory), !hasLiveOwner(for: userDataDirectory) else {
                    throw IsolatedSignInError.profileInUse
                }
                try clearCookies(inSQLiteDatabase: dbURL, baseDomains: normalizedDomains)
            }
        }
    }

    /// Executes a transactional `DELETE` + verified `SQLITE_CHECKPOINT_TRUNCATE` against one Chrome `Cookies` database.
    private static func clearCookies(inSQLiteDatabase dbURL: URL, baseDomains: [String]) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw IsolatedSignInError.cookieClearFailed
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 1_000)

        // Brand-new or partially initialized DB without a `cookies` table has nothing to delete; any SQLite error
        // (SQLITE_BUSY, SQLITE_IOERR, corrupt schema) must fail closed instead of looking like a missing table.
        var tableCheck: OpaquePointer?
        guard sqlite3_prepare_v2(
            db,
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='cookies' LIMIT 1;",
            -1, &tableCheck, nil
        ) == SQLITE_OK else {
            throw IsolatedSignInError.cookieClearFailed
        }
        let tableStepRC = sqlite3_step(tableCheck)
        sqlite3_finalize(tableCheck)
        switch tableStepRC {
        case SQLITE_ROW:
            break
        case SQLITE_DONE:
            return
        default:
            throw IsolatedSignInError.cookieClearFailed
        }

        guard sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil) == SQLITE_OK else {
            throw IsolatedSignInError.cookieClearFailed
        }
        var committed = false
        defer {
            if !committed { _ = sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
        }

        let sql = "DELETE FROM cookies WHERE lower(host_key) = ?1 OR lower(host_key) = ?2 OR lower(host_key) LIKE ?3;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw IsolatedSignInError.cookieClearFailed
        }
        defer { sqlite3_finalize(statement) }

        for domain in baseDomains {
            sqlite3_reset(statement)
            sqlite3_clear_bindings(statement)
            let exact = domain
            let dotted = ".\(domain)"
            let subdomainPattern = "%.\(domain)"
            guard sqlite3_bind_text(statement, 1, exact, -1, sqliteTransient) == SQLITE_OK,
                  sqlite3_bind_text(statement, 2, dotted, -1, sqliteTransient) == SQLITE_OK,
                  sqlite3_bind_text(statement, 3, subdomainPattern, -1, sqliteTransient) == SQLITE_OK,
                  sqlite3_step(statement) == SQLITE_DONE else {
                throw IsolatedSignInError.cookieClearFailed
            }
        }

        guard sqlite3_exec(db, "COMMIT;", nil, nil, nil) == SQLITE_OK else {
            throw IsolatedSignInError.cookieClearFailed
        }
        committed = true

        // Verify full WAL checkpoint on `"main"` (macOS SQLite docs leave pnLog/pnCkpt undefined when zDb is NULL)
        // so stale WAL frames can never resurrect deleted session cookies on Chrome launch.
        var logFrames: Int32 = 0
        var checkpointedFrames: Int32 = 0
        let checkpointRC = sqlite3_wal_checkpoint_v2(
            db, "main", SQLITE_CHECKPOINT_TRUNCATE, &logFrames, &checkpointedFrames
        )
        // Non-WAL databases return SQLITE_OK with logFrames == -1; WAL databases must checkpoint every frame.
        guard checkpointRC == SQLITE_OK, logFrames <= 0 || checkpointedFrames == logFrames else {
            throw IsolatedSignInError.cookieClearFailed
        }
    }

    /// Best-effort copies 1Password's Chrome Native Messaging manifest from `chromeRoot` into `userDataDirectory` so
    /// the 1Password extension inside the persistent sign-in Chrome profile unlocks via the 1Password desktop app.
    static func syncOnePasswordNativeMessagingHost(
        into userDataDirectory: URL,
        chromeRoot: URL = defaultMainChromeRoot
    ) {
        let source = chromeRoot
            .appendingPathComponent("NativeMessagingHosts", isDirectory: true)
            .appendingPathComponent(onePasswordManifestName)
        guard let sourceData = try? Data(contentsOf: source), !sourceData.isEmpty else { return }
        let targetDir = userDataDirectory.appendingPathComponent("NativeMessagingHosts", isDirectory: true)
        let target = targetDir.appendingPathComponent(onePasswordManifestName)
        let fm = FileManager.default
        guard (try? fm.createDirectory(at: targetDir, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])) != nil else { return }
        if let existing = try? Data(contentsOf: target), existing == sourceData { return }
        try? sourceData.write(to: target, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target.path)
    }

    /// Prepares a persistent isolated Chrome profile off the main actor under an advisory `flock` lock:
    /// ensures `0700` directory, terminates any lingering dedicated Chrome instance and waits for unlock, clears only
    /// `clearCookieHosts` cookies + Chrome session-restore folders, and syncs 1Password Native Messaging.
    static func preparePersistentDirectory(
        named name: String,
        clearCookieHosts: [String],
        in root: URL = defaultRoot,
        chromeRoot: URL = defaultMainChromeRoot,
        unlockTimeout: Duration = .seconds(5),
        unlockPollInterval: Duration = .milliseconds(100)
    ) async throws -> URL {
        let worker = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            let directory = try persistentDirectory(named: name, in: root)
            let lockFile = root.appendingPathComponent(".\(name)-prepare.lock")
            let fd = Darwin.open(lockFile.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
            guard fd >= 0 else {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
                let lockErrno = errno
                close(fd)
                if lockErrno == EWOULDBLOCK || lockErrno == EAGAIN {
                    throw IsolatedSignInError.profileInUse
                }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(lockErrno))
            }
            defer {
                flock(fd, LOCK_UN)
                close(fd)
            }

            if isLocked(directory) || hasLiveOwner(for: directory) {
                _ = terminatePersistentOwnerIfRunning(in: directory)
                let deadline = ContinuousClock.now + unlockTimeout
                var lastTerminateAttempt = ContinuousClock.now
                while isLocked(directory) || hasLiveOwner(for: directory) {
                    try Task.checkCancellation()
                    guard ContinuousClock.now < deadline else {
                        throw IsolatedSignInError.profileInUse
                    }
                    try await Task.sleep(for: unlockPollInterval)
                    try Task.checkCancellation()
                    if ContinuousClock.now - lastTerminateAttempt >= .milliseconds(500) {
                        _ = terminatePersistentOwnerIfRunning(in: directory)
                        lastTerminateAttempt = ContinuousClock.now
                    }
                }
            }

            try Task.checkCancellation()
            try clearCookies(forBaseDomains: clearCookieHosts, in: directory)
            try Task.checkCancellation()
            syncOnePasswordNativeMessagingHost(into: directory, chromeRoot: chromeRoot)
            return directory
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// Deletes `directory` (and any matching legacy cache mirror under ``defaultCacheRoot``) immediately if no live
    /// Chrome process holds `SingletonLock` and neither `owningProcess` nor a registered owner is still alive.
    ///
    /// Named persistent profiles under ``defaultRoot`` (such as `ClaudeConsole`) are never deleted.
    static func removeDirectoryIfUnlocked(_ directory: URL, owningProcess: IsolatedChromeProcess? = nil) {
        if directory.deletingLastPathComponent().standardizedFileURL.path == defaultRoot.standardizedFileURL.path,
           UUID(uuidString: directory.lastPathComponent) == nil {
            return
        }
        guard !isLocked(directory) else { return }
        if let owningProcess, isProcessAlive(owningProcess) { return }
        guard !hasLiveOwner(for: directory) else { return }
        let fm = FileManager.default
        try? fm.removeItem(at: directory)
        if directory.deletingLastPathComponent().standardizedFileURL.path == defaultRoot.standardizedFileURL.path,
           UUID(uuidString: directory.lastPathComponent) != nil {
            let cacheMirror = defaultCacheRoot.appendingPathComponent(directory.lastPathComponent, isDirectory: true)
            try? fm.removeItem(at: cacheMirror)
        }
    }

    /// Deletes `directory` once unlocked (and once `owningProcess` exits, if supplied), optionally waiting
    /// `initialDelay` first so a booting or terminating Chrome instance has time to claim or release `SingletonLock`.
    static func removeDirectoryWhenUnlocked(
        _ directory: URL,
        owningProcess: IsolatedChromeProcess? = nil,
        initialDelay: Duration = .zero,
        pollInterval: Duration = .seconds(5),
        maxAttempts: Int = 720
    ) {
        if initialDelay == .zero {
            removeDirectoryIfUnlocked(directory, owningProcess: owningProcess)
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
        }
        Task.detached(priority: .background) {
            if initialDelay > .zero {
                try? await Task.sleep(for: initialDelay)
                guard !Task.isCancelled, FileManager.default.fileExists(atPath: directory.path) else { return }
                removeDirectoryIfUnlocked(directory, owningProcess: owningProcess)
                if !FileManager.default.fileExists(atPath: directory.path) { return }
            }
            for _ in 0..<maxAttempts {
                try? await Task.sleep(for: pollInterval)
                guard !Task.isCancelled, FileManager.default.fileExists(atPath: directory.path) else { return }
                removeDirectoryIfUnlocked(directory, owningProcess: owningProcess)
                if !FileManager.default.fileExists(atPath: directory.path) { return }
            }
        }
    }

    /// Removes unlocked isolated sign-in directories (and any orphaned legacy cache mirrors) older than `maxAge`.
    ///
    /// When `cacheRoot` is `nil` and `root` is ``defaultRoot``, also prunes ``defaultCacheRoot`` so legacy cache
    /// directories left before `--disk-cache-dir` are cleaned up without touching real caches during custom-root tests.
    static func pruneStaleDirectories(
        in root: URL = defaultRoot,
        cacheRoot: URL? = nil,
        keeping active: URL? = nil,
        maxAge: TimeInterval = 600,
        now: Date = Date()
    ) {
        let fm = FileManager.default
        let activeUUID = active?.standardizedFileURL.lastPathComponent
        for directory in existingDirectories(in: root) {
            if let active, directory.standardizedFileURL == active.standardizedFileURL { continue }
            guard !isLocked(directory), !hasLiveOwner(for: directory) else { continue }
            let modified = (try? directory.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard now.timeIntervalSince(modified) >= maxAge else { continue }
            try? fm.removeItem(at: directory)
        }
        let resolvedCacheRoot = cacheRoot ?? (root.standardizedFileURL.path == defaultRoot.standardizedFileURL.path ? defaultCacheRoot : nil)
        guard let resolvedCacheRoot else { return }
        for cacheDir in existingDirectories(in: resolvedCacheRoot) {
            let uuid = cacheDir.lastPathComponent
            if let activeUUID, uuid == activeUUID { continue }
            // Never delete a cache folder if its matching user-data directory is still locked or owned by a live Chrome instance.
            let matchingDataDir = root.appendingPathComponent(uuid, isDirectory: true)
            guard !isLocked(matchingDataDir), !hasLiveOwner(for: matchingDataDir) else { continue }
            let modified = (try? cacheDir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard now.timeIntervalSince(modified) >= maxAge else { continue }
            try? fm.removeItem(at: cacheDir)
        }
    }

    /// Launches a separate Google Chrome instance pointed at `userDataDirectory` opening `url`.
    static func open(
        _ url: URL,
        userDataDirectory: URL,
        disableUserDataDirCookieProtection: Bool = false,
        disableSessionRestore: Bool = false
    ) async -> IsolatedChromeOpening {
        guard let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            return .notInstalled
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.activates = true
        configuration.arguments = launchArguments(
            url: url,
            userDataDirectory: userDataDirectory,
            disableUserDataDirCookieProtection: disableUserDataDirCookieProtection,
            disableSessionRestore: disableSessionRestore
        )
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.openApplication(at: chrome, configuration: configuration) { app, error in
                guard error == nil else {
                    continuation.resume(returning: .failed)
                    return
                }
                if let pid = app?.processIdentifier, pid > 0, let start = processStartTime(for: pid) {
                    let process = IsolatedChromeProcess(
                        processIdentifier: pid,
                        startTimeSeconds: start.seconds,
                        startTimeMicroseconds: start.microseconds
                    )
                    registerOwner(process, for: userDataDirectory)
                    continuation.resume(returning: .opened(process))
                } else {
                    continuation.resume(returning: .opened(nil))
                }
            }
        }
    }
}

/// Stands in for Chrome outside the installed bundle: it holds no sign-in and reads nothing.
struct EmptySiteCookieStore: SiteCookieStore {
    func sessions(host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) throws -> [SiteCookieSession] { [] }
    func stamp() -> String? { nil }
}

/// Reads a site's cookies from every Chrome profile, for the Claude Console and Muse.
///
/// It reads through ``ChromeCookieReader``, as ``ChromeCookieStore`` does for CodeRabbit: how profiles are found,
/// how a data folder that macOS keeps from the app is told apart from a Chrome without profiles, how the Chrome
/// Safe Storage key is asked for, and the cleanup of copies an interrupted read left behind are the reader's. This
/// type chooses, per profile, the cookies a request to the site would carry.
struct ChromeSiteCookieStore: SiteCookieStore {
    /// Reads Chrome's main store. Isolated sign-in windows are read only through ``sessions(in:host:required:only:interactive:now:)``.
    var reader = ChromeCookieReader()
    var supportsIsolatedSignIn = true

    func sessions(host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) async throws -> [SiteCookieSession] {
        try await sessionsWithStatus(host: host, required: required, only: only,
                                     interactive: interactive, now: now).sessions
    }

    func sessionsWithStatus(host: String, required: String?, only: Set<String>?,
                            interactive: Bool, now: Date) async throws -> SiteCookieScan {
        // The read runs on the reader's queue, so the macOS prompt keeps no thread of the concurrency pool waiting.
        try await ChromeCookieReader.offPool { [reader] in
            try Self.sessionsWithStatus(reading: reader, host: host, required: required, only: only,
                                        interactive: interactive, now: now)
        }
    }

    func sessions(in directory: URL, host: String, required: String?, only: Set<String>?,
                  interactive: Bool, now: Date) async throws -> [SiteCookieSession] {
        let isolatedReader = reader.scoped(to: [directory])
        return try await ChromeCookieReader.offPool {
            try Self.sessionsWithStatus(reading: isolatedReader, host: host, required: required, only: only,
                                        interactive: interactive, now: now).sessions
        }
    }

    func stamp() -> String? { reader.stamp() }

    func stamp(in directory: URL) -> String? { reader.scoped(to: [directory]).stamp() }

    func ensureSafeStorageAccess() async throws {
        try await ChromeCookieReader.offPool { [reader] in
            try reader.requestKey()
        }
    }

    /// The read itself, on the reader's queue.
    private static func sessionsWithStatus(reading reader: ChromeCookieReader, host: String, required: String?,
                                           only: Set<String>?, interactive: Bool, now: Date) throws -> SiteCookieScan {
        // An empty result is checked first: a folder macOS keeps from the app must not read as "no sign-in".
        var scan = try reader.profilesWithAccessStatus()
        guard !scan.profiles.isEmpty else {
            return SiteCookieScan(sessions: [], hadPartialFailure: scan.hadUnreadableFolder)
        }
        reader.removeLeftoverCopies()
        if interactive {
            // Ask for the key before looking for rows, so the prompt appears on this press.
            try reader.requestKey()
            // Chrome's profiles are looked for again: one that appeared while the prompt was open is read too.
            scan = try reader.profilesWithAccessStatus()
        }
        let read = try reader.read(scan.profiles, hosts: domains(for: host), now: now)
        var order: [String] = []
        var byProfile: [String: [ChromeCookie]] = [:]
        for (profile, cookies) in read.profiles {
            // One profile can have more than one cookie database; its cookies are judged together.
            let folder = profile.folder.path
            if byProfile[folder] == nil { order.append(folder) }
            byProfile[folder, default: []] += cookies
        }
        var sessions: [SiteCookieSession] = []
        for profile in order {
            guard let session = session(for: host, required: required, only: only,
                                        records: byProfile[profile] ?? [], now: now),
                  !sessions.contains(session) else { continue }
            sessions.append(session)
        }
        if sessions.isEmpty, read.unreadable {
            throw ChromeStoreError.unreadable(code: ChromeCookieReader.loadFailedCode)
        }
        // Chrome holds a cookie of the sign-in and the key of this read decrypts none of it: not a missing sign-in.
        let lowercased = host.lowercased()
        let matchingUndecrypted = read.profiles.flatMap(\.cookies).filter { cookie in
            cookie.value == nil && carries(cookie, to: lowercased, only: only, now: now)
                && (required.map { cookie.name == $0 } ?? true)
        }
        if sessions.isEmpty, !matchingUndecrypted.isEmpty {
            let code = matchingUndecrypted.allSatisfy(\.unsupportedEncryption)
                ? ChromeCookieReader.unsupportedEncryptionCode
                : ChromeCookieReader.decryptCode
            throw ChromeStoreError.unreadable(code: code)
        }
        return SiteCookieScan(sessions: sessions,
                              hadPartialFailure: scan.hadUnreadableFolder || read.unreadable || !matchingUndecrypted.isEmpty)
    }

    /// The host and its parent domains, the names a cookie for that host can be stored under.
    ///
    /// `platform.claude.com` gives `platform.claude.com` and `claude.com`; a name with two labels gives itself.
    static func domains(for host: String) -> [String] {
        let labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count > 2 else { return [host.lowercased()] }
        // Stop before the last label alone: a cookie is never set for a bare top-level domain.
        return (0...(labels.count - 2)).map { labels[$0...].joined(separator: ".") }
    }

    /// Picks, from one profile's records, the cookies a request to `https://<host>/` would carry.
    ///
    /// A record counts when ``carries(_:to:only:now:)`` says so and it has a value. Of two records with one name
    /// the one set for the host itself wins, then the one that lasts longer.
    ///
    /// - Parameters:
    ///   - host: The host the requests go to.
    ///   - required: A cookie the profile must hold; without it the profile gives no session.
    ///   - only: The cookies to keep, or `nil` for all of them.
    ///   - records: The records of one Chrome profile.
    ///   - now: The moment expiry is judged against.
    /// - Returns: The session, with its cookies in name order, or `nil` when the profile holds nothing usable.
    static func session(for host: String, required: String?, only: Set<String>?,
                        records: [ChromeCookie], now: Date) -> SiteCookieSession? {
        let host = host.lowercased()
        var chosen: [String: (record: ChromeCookie, value: String)] = [:]
        for record in records {
            guard let value = record.value, !value.isEmpty, carries(record, to: host, only: only, now: now) else {
                continue
            }
            if let existing = chosen[record.name]?.record {
                let existingIsHost = existing.domain.lowercased() == host
                let recordIsHost = record.domain.lowercased() == host
                // The cookie of the host itself is the more specific one.
                if existingIsHost, !recordIsHost { continue }
                if existingIsHost == recordIsHost,
                   (existing.expires ?? .distantFuture) >= (record.expires ?? .distantFuture) { continue }
            }
            chosen[record.name] = (record, value)
        }
        if let required, chosen[required] == nil { return nil }
        guard !chosen.isEmpty else { return nil }
        let cookies = chosen.keys.sorted().compactMap { name in
            chosen[name].map { SiteCookie(name: name, value: $0.value, expires: $0.record.expires) }
        }
        return SiteCookieSession(cookies: cookies)
    }

    /// Whether a request to `https://<host>/` would carry `cookie`, its value left aside.
    ///
    /// It does when the cookie is set for exactly this host, or for this host or a parent of it as a domain
    /// cookie; when its path is `/`; when it has not expired; and when it is one of `only`, if that is given.
    /// ``session(for:required:only:records:now:)`` applies it to the cookies that decrypted, and the read applies it
    /// to those that did not, to tell a sign-in it cannot decrypt from none.
    ///
    /// - Parameter host: The host in lower case.
    static func carries(_ cookie: ChromeCookie, to host: String, only: Set<String>?, now: Date) -> Bool {
        guard cookie.path.isEmpty || cookie.path == "/" else { return false }
        if let expires = cookie.expires, expires <= now { return false }
        let domain = cookie.domain.lowercased()
        let applies = cookie.scope == .hostOnly
            ? domain == host
            : domain == host || host.hasSuffix("." + domain)
        guard applies else { return false }
        if let only, !only.contains(cookie.name) { return false }
        return true
    }
}

// MARK: - Where sign-ins are kept

/// The place the providers keep their sign-ins: named items that hold opaque data.
///
/// The installed app uses the login keychain through ``KeychainSecretStore``; every other run and every test
/// uses ``MemorySecretStore``. CodeRabbit keeps its ``SessionVault``, whose Keychain item ``KeychainSessionVault``
/// stores through the same ``KeychainSecretStore``.
protocol SecretStore: Sendable {
    /// - Returns: The item's data, or `nil` when there is no such item.
    /// - Throws: ``VaultError/locked`` when macOS would have to ask, ``VaultError/failed(code:)`` otherwise.
    func load(_ account: String) throws -> Data?
    /// Stores the data under `account`, replacing an item of that name.
    func save(_ data: Data, account: String, label: String) throws
    /// Updates an existing item in place without prompting macOS, never deleting or creating an item.
    ///
    /// Used by background silent recovery so a locked login keychain or an item written by another signature is
    /// preserved intact instead of triggering a prompt or a delete+add fallback.
    ///
    /// - Throws: ``VaultError/locked`` when macOS would have to ask, or ``VaultError/failed(code:)`` when the item
    ///   is missing (`keychain:missing`) or update fails otherwise.
    func updateSilently(_ data: Data, account: String, label: String) throws
    func delete(_ account: String) throws
}

/// Keeps items in memory. Used by runs outside the installed bundle and by tests.
final class MemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: Data] = [:]

    func load(_ account: String) throws -> Data? { lock.withLock { items[account] } }
    func save(_ data: Data, account: String, label: String) throws { lock.withLock { items[account] = data } }
    func updateSilently(_ data: Data, account: String, label: String) throws {
        try lock.withLock {
            guard items[account] != nil else { throw VaultError.failed(code: "keychain:missing") }
            items[account] = data
        }
    }
    func delete(_ account: String) throws { lock.withLock { items[account] = nil } }
}

/// The four calls into the login keychain that ``KeychainSecretStore`` makes.
///
/// It exists so that the store's tests can stand a keychain in memory in for the real one: each test sees every
/// query, including whether it let macOS ask, and scripts every status, and no test reads or writes the login
/// keychain. The installed app uses ``SystemKeychain``.
protocol KeychainCalls: Sendable {
    /// `SecItemCopyMatching` for one item's data.
    func copyData(_ query: [String: Any]) -> (status: OSStatus, data: Data?)
    /// `SecItemAdd`.
    func add(_ attributes: [String: Any]) -> OSStatus
    /// `SecItemUpdate`: changes the item the query finds.
    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus
    /// `SecItemDelete`.
    func delete(_ query: [String: Any]) -> OSStatus
}

/// The login keychain itself, through the Security framework.
struct SystemKeychain: KeychainCalls {
    func copyData(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        return (status, result as? Data)
    }

    func add(_ attributes: [String: Any]) -> OSStatus { SecItemAdd(attributes as CFDictionary, nil) }

    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        SecItemUpdate(query as CFDictionary, changes as CFDictionary)
    }

    func delete(_ query: [String: Any]) -> OSStatus { SecItemDelete(query as CFDictionary) }
}

/// Generic-password items in the login keychain, service `io.laststance.MyUsage`, one per stored sign-in.
///
/// All three providers keep their sign-ins here: the Claude Console and Muse directly, CodeRabbit through
/// ``KeychainSessionVault``. Reads never prompt and report ``VaultError/locked`` instead. A save replaces an item
/// that this build can already read in place, without a prompt and without a moment in which no item exists. An
/// item this build cannot read, such as one an earlier build signed ad hoc wrote, is deleted and added anew, so
/// that it belongs to the build that wrote it and the next read gets it; every save worked that way before.
/// Whether the real login keychain lets a build change its own item without asking was not checked on a real
/// Keychain (#7, #14); an update it refuses falls back to the delete and add.
struct KeychainSecretStore: SecretStore {
    /// The calls into the login keychain. Tests pass a keychain in memory.
    var keychain: KeychainCalls = SystemKeychain()

    private func item(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: CodeRabbitSession.installedBundleIdentifier,
         kSecAttrAccount as String: account]
    }

    /// The item's query with macOS's prompt forbidden: a call that would need it fails instead of asking.
    private func silent(_ account: String) -> [String: Any] {
        var query = item(account)
        // The two string keys are `kSecUseAuthenticationUI` and `kSecUseAuthenticationUIFail`; their symbols are
        // deprecated, while the file-based keychain needs them.
        let context = LAContext()
        context.interactionNotAllowed = true
        query[kSecUseAuthenticationContext as String] = context
        query["u_AuthUI"] = "u_AuthUIF"
        return query
    }

    func load(_ account: String) throws -> Data? {
        // A background read must fail instead of asking.
        var query = silent(account)
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecReturnData as String] = true
        let (status, data) = keychain.copyData(query)
        switch status {
        case errSecSuccess:
            return data
        case errSecItemNotFound:
            return nil
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
            throw VaultError.locked
        default:
            throw VaultError.failed(code: "keychain:read:\(status)")
        }
    }

    /// Stores the data under `account`: in place when this build can read the item, otherwise by delete and add.
    ///
    /// Called by the presses of Add Account and Connect Muse, by CodeRabbit's session whenever its cookie changes,
    /// and when a service renews a cookie of a stored sign-in. It lets macOS ask nowhere a save did not ask
    /// before: the read and the update forbid the prompt, and the delete and add are what every save did.
    func save(_ data: Data, account: String, label: String) throws {
        let readable: Bool
        do {
            readable = try load(account) != nil
        } catch {
            // This build may not read the item: an earlier signature wrote it, or the keychain is locked. Only a
            // delete and add makes it this build's.
            try delete(account)
            try add(data, account: account, label: label)
            return
        }
        if readable {
            let status = keychain.update(silent(account), [kSecValueData as String: data, kSecAttrLabel as String: label])
            if status == errSecSuccess { return }
            // An update the keychain refuses falls back to the delete and add; an item gone since the read is added.
            if status != errSecItemNotFound { try delete(account) }
        }
        try add(data, account: account, label: label)
    }

    /// Updates an existing Keychain item in place with macOS prompts forbidden.
    ///
    /// Unlike ``save(_:account:label:)``, this never falls back to `delete` + `add`, so a background silent recovery
    /// pass can neither prompt macOS nor destroy an item belonging to a locked keychain or another build.
    ///
    /// - Parameters:
    ///   - data: New opaque credential bytes to store.
    ///   - account: The Keychain account identifier to update.
    ///   - label: Human-readable Keychain label.
    /// - Throws: ``VaultError/locked`` when macOS forbids silent update, `keychain:missing` when no item exists, or
    ///   `keychain:update:<status>` for any other Security framework status.
    func updateSilently(_ data: Data, account: String, label: String) throws {
        let status = keychain.update(silent(account), [kSecValueData as String: data, kSecAttrLabel as String: label])
        switch status {
        case errSecSuccess:
            return
        case errSecInteractionNotAllowed, errSecAuthFailed, errSecUserCanceled:
            throw VaultError.locked
        case errSecItemNotFound:
            throw VaultError.failed(code: "keychain:missing")
        default:
            throw VaultError.failed(code: "keychain:update:\(status)")
        }
    }

    private func add(_ data: Data, account: String, label: String) throws {
        var attributes = item(account)
        attributes[kSecValueData as String] = data
        attributes[kSecAttrLabel as String] = label
        let status = keychain.add(attributes)
        guard status == errSecSuccess else { throw VaultError.failed(code: "keychain:add:\(status)") }
    }

    func delete(_ account: String) throws {
        let status = keychain.delete(item(account))
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw VaultError.failed(code: "keychain:delete:\(status)")
        }
    }
}

extension HTTPReply {
    /// Whether the reply is a bot-challenge page of the host's edge network and not an answer of the service.
    ///
    /// Cloudflare marks such a reply with `cf-mitigated` and Vercel with `x-vercel-mitigated`, whatever the
    /// status. The new providers report it as unavailable: it says nothing about the sign-in.
    var isBotChallenge: Bool {
        header("cf-mitigated") != nil || header("x-vercel-mitigated") != nil
    }
}

/// A log-safe name for a failure of Chrome's store or of the Keychain: a seam's own code, never a description.
///
/// The new providers call it to fill ``QuotaProblem/unexpected(code:)``.
func storeErrorCode(_ error: Error) -> String {
    switch error {
    case VaultError.locked: return "keychain:locked"
    case VaultError.failed(let code): return code
    case let error as IsolatedSignInError: return error.code
    case ChromeStoreError.unreadable(let code): return code
    case ChromeStoreError.permissionNeeded: return "chrome:permission"
    case ChromeStoreError.dataBlocked: return "chrome:data_blocked"
    default:
        let underlying = error as NSError
        return "\(underlying.domain):\(underlying.code)"
    }
}
