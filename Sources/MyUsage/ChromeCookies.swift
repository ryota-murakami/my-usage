import CommonCrypto
import CryptoKit
import Foundation
import LocalAuthentication
import Security
import SQLite3

// MyUsage's Chrome cookie reader is adapted from SweetCookieKit 0.6.0 (https://github.com/steipete/SweetCookieKit,
// MIT, Copyright (c) 2026 Peter Steinberger; the notice is in THIRD_PARTY_NOTICES.md): where Chrome's profiles are
// and which folders count, the copy of the locked database, the query, the `v10` decryption and its key, and the
// read of the Chrome Safe Storage item without a prompt. It leaves out the library's key cache, which kept a reset
// key from being picked up until MyUsage relaunched (#6), and it reports cookies that do not decrypt instead of
// skipping them in silence.

/// What listing Chrome's data folders says about MyUsage's access to them.
///
/// ``ChromeCookieReader/profiles()`` reports no profile for a Chrome that never ran, for a folder macOS keeps from
/// MyUsage and for a folder it could not list at all. ``ChromeCookieReader/profilesOrAccessFailure()`` asks for this
/// when no profile was found, to tell the three apart.
enum ChromeDataAccess: Equatable, Sendable {
    /// Every folder could be listed or is not there: Chrome holds no profile.
    case open
    /// macOS refused the listing: on macOS 27 its rule that keeps apps out of other apps' data, or, rarely, the
    /// folder's own permissions.
    case blocked
    /// A listing failed for another reason, such as a disk error.
    case failed
}

/// One cookie database of one Chrome profile. A profile can have two: `Network/Cookies` and `Cookies`.
struct ChromeProfile: Equatable, Sendable {
    /// The profile's folder, such as `…/Google/Chrome/Profile 1`. The two databases of one profile share it.
    let folder: URL
    /// The database file in that folder.
    let database: URL
}

/// One cookie that Chrome stores for a host MyUsage asked for, with its value in the clear.
///
/// The value is a credential. The cookie describes itself as `<redacted>`, so a value that slips into a log call or
/// a string never shows.
struct ChromeCookie: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Whether Chrome sends the cookie to its exact host only, or to that domain and its subdomains.
    enum Scope: Equatable, Sendable {
        case hostOnly
        case domain
    }

    /// The host or domain, without the leading dot Chrome keeps for a domain cookie.
    let domain: String
    let scope: Scope
    let name: String
    let path: String
    /// The value in the clear, or `nil` when Chrome's encrypted value did not decrypt with the key of this read.
    let value: String?
    /// When Chrome drops the cookie; `nil` for a cookie without an expiry.
    let expires: Date?
    /// Whether the encrypted value carried an unsupported Chrome version prefix (such as `v11`) instead of `v10`.
    var unsupportedEncryption: Bool = false

    var description: String { "ChromeCookie(<redacted>)" }
    var debugDescription: String { description }
}

/// MyUsage's reader of Chrome's cookie store: it finds Chrome's profiles, copies a profile's cookie database, reads
/// the rows of the hosts it is asked for and decrypts their values.
///
/// It is the one reader behind both adapters: ``ChromeCookieStore`` takes CodeRabbit's `cr-session` from it, and
/// ``ChromeSiteCookieStore`` the sign-ins of the Claude Console and Muse. The adapters decide when the macOS prompt
/// may appear and which cookies count; this type does the reading, on a queue of its own (``offPool(_:)``).
///
/// Its failures carry no path and no SQLite message: they reach the adapters as ``ChromeStoreError`` or as
/// ``DatabaseUnreadable`` (session rule 8).
struct ChromeCookieReader: Sendable {
    /// What the Keychain answered for Chrome's Safe Storage item.
    struct SafeStorageAnswer: Sendable {
        let status: OSStatus
        /// The password's bytes when `status` is `errSecSuccess`.
        let password: Data?
    }

    /// One profile's cookie database could not be copied, opened or read. It names no path.
    struct DatabaseUnreadable: Error {}

    /// What one read of several profiles found.
    struct Read {
        /// Each profile whose database could be read, with its cookies for the hosts asked for, in profile order.
        var profiles: [(profile: ChromeProfile, cookies: [ChromeCookie])] = []
        /// Whether at least one profile's database could not be read.
        var unreadable = false
    }

    /// The log name of a read that found no profile because a data folder could not be listed for a reason other
    /// than a refused read. The README's troubleshooting table explains it.
    static let folderUnreadableCode = "chrome:folder_unreadable"
    /// The log name of a read that found no sign-in while at least one profile's database could not be read.
    static let loadFailedCode = "chrome:load_failed"
    /// The log name of a read that found the sign-in's cookies in Chrome and could decrypt none of them.
    static let decryptCode = "chrome:decrypt"
    /// The log name of a read whose matching sign-in cookies used an unsupported Chrome encryption prefix (e.g. `v11`).
    static let unsupportedEncryptionCode = "chrome:unsupported_encryption"
    /// Name prefix of the folder a read copies a database into.
    static let copyPrefix = "myusage-chrome-cookies-"
    /// Name prefix of the folder SweetCookieKit copied into. Earlier versions of MyUsage left such folders behind
    /// when a read was cut off, and other apps that use the library still do.
    static let libraryCopyPrefix = "sweet-cookie-kit-chrome-cookies-"
    /// A copy younger than this may belong to a read that is still running, here or in another app.
    static let leftoverAge: TimeInterval = 60
    /// The label of the queue every read of Chrome's store runs on.
    static let queueLabel = "io.laststance.MyUsage.chrome-cookies"

    /// The queue of ``offPool(_:)``. Concurrent, so that one owner sitting at the prompt holds up no other read.
    private static let queue = DispatchQueue(label: queueLabel, qos: .userInitiated, attributes: .concurrent)
    /// SQLite's `SQLITE_TRANSIENT`, which the C macro defines and Swift does not import: SQLite copies the text.
    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// The home folders whose Chrome data folder is searched.
    let homes: [URL]
    /// Supplies Chrome user-data directories dynamically on each profile scan so newly created isolated sign-in
    /// folders are discovered without recreating the reader.
    private let resolveFolders: @Sendable () -> [URL]
    /// The folder copies are made in: the user's temporary directory. Tests pass a folder of their own.
    let temporaryDirectory: URL
    /// Reads Chrome's Safe Storage item; the argument says whether macOS may show its prompt. Tests pass their
    /// own, so that no test reaches the Keychain.
    let keychain: @Sendable (_ allowInteraction: Bool) -> SafeStorageAnswer
    /// Says whether MyUsage can list Chrome's data folders. Asked only when no profile was found.
    let access: @Sendable () -> ChromeDataAccess

    /// - Parameters:
    ///   - homes: The home folders to search. The default is SweetCookieKit's list, ``defaultHomes()``.
    ///   - extraDataFolders: Dynamic supplier of additional Chrome `--user-data-dir` roots.
    ///   - temporaryDirectory: Where copies of a database are made and leftovers are looked for.
    ///   - keychain: Reads the Chrome Safe Storage item. The default asks the login keychain.
    ///   - access: Tells a Chrome without profiles from a data folder that could not be listed. The default lists
    ///     the data folders of `homes`; tests pass their own, because macOS's refusal cannot be staged.
    init(homes: [URL] = ChromeCookieReader.defaultHomes(),
         extraDataFolders: @escaping @Sendable () -> [URL] = { [] },
         temporaryDirectory: URL = FileManager.default.temporaryDirectory,
         keychain: @escaping @Sendable (_ allowInteraction: Bool) -> SafeStorageAnswer = {
             ChromeCookieReader.lookUpSafeStorage(allowInteraction: $0)
         },
         access: (@Sendable () -> ChromeDataAccess)? = nil) {
        self.homes = homes
        let primaryFolders = Self.dataFolders(homes: homes)
        self.resolveFolders = { Self.unique(primaryFolders + extraDataFolders()) }
        self.temporaryDirectory = temporaryDirectory
        self.keychain = keychain
        self.access = access ?? { ChromeCookieReader.dataAccess(folders: primaryFolders) }
    }

    /// Returns a copy of this reader restricted to specific Chrome `--user-data-dir` folders while keeping the same
    /// Keychain reader and temporary directory.
    func scoped(to dataFolders: [URL]) -> ChromeCookieReader {
        ChromeCookieReader(
            homes: [],
            extraDataFolders: { dataFolders },
            temporaryDirectory: temporaryDirectory,
            keychain: keychain,
            access: { ChromeCookieReader.dataAccess(folders: dataFolders) }
        )
    }

    // MARK: Where Chrome's profiles are

    /// The home folders SweetCookieKit searched: the current user's home, the home of the user name and `HOME`,
    /// each once. For an app that macOS starts these are one folder.
    static func defaultHomes() -> [URL] {
        var homes = [FileManager.default.homeDirectoryForCurrentUser]
        if let home = NSHomeDirectoryForUser(NSUserName()) { homes.append(URL(fileURLWithPath: home)) }
        if let home = ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            homes.append(URL(fileURLWithPath: home))
        }
        return unique(homes)
    }

    /// Chrome's data folder in each home, `<home>/Library/Application Support/Google/Chrome`, each home once.
    ///
    /// Called by ``profiles()`` and by the default access check.
    static func dataFolders(homes: [URL]) -> [URL] {
        unique(homes).map {
            $0.appendingPathComponent("Library").appendingPathComponent("Application Support")
                .appendingPathComponent("Google/Chrome")
        }
    }

    /// The URLs in their order, each path once.
    static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }

    /// Lists Chrome profile folders (`Default`, `Profile *`, `user-*`) across `folders` in deterministic order
    /// (`Default` first, then lexicographical name order within each root), recording whether any existing root
    /// failed to enumerate.
    ///
    /// Shared by ``ChromeCookieReader`` and ``ChromeLocalStorageReader`` so both apply identical profile filtering
    /// and missing-vs-unreadable error classification.
    static func profileFolders(in folders: [URL]) -> (folders: [URL], hadUnreadableFolder: Bool) {
        var found: [URL] = []
        var hadUnreadableFolder = false
        for folder in folders {
            do {
                let entries = try FileManager.default.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
                let profileFolders = entries.filter { entry in
                    guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return false }
                    let name = entry.lastPathComponent
                    return name == "Default" || name.hasPrefix("Profile ") || name.hasPrefix("user-")
                }.sorted { lhs, rhs in
                    let leftName = lhs.lastPathComponent
                    let rightName = rhs.lastPathComponent
                    if leftName == "Default", rightName != "Default" { return true }
                    if rightName == "Default", leftName != "Default" { return false }
                    return leftName < rightName
                }
                found.append(contentsOf: profileFolders)
            } catch {
                if !isMissing(error) { hadUnreadableFolder = true }
            }
        }
        return (found, hadUnreadableFolder)
    }

    /// Every cookie database of every Chrome profile, found by SweetCookieKit's rules.
    ///
    /// A profile is a folder named `Default`, or one whose name starts with `Profile ` or `user-`, in a data folder;
    /// hidden entries and files are left out. Profiles come home by home in name order, and a profile's
    /// `Network/Cookies` before its `Cookies`. A database file that is not there is left out. A data folder that
    /// cannot be listed gives no profile: ``profilesOrAccessFailure()`` tells that apart from a Chrome without
    /// profiles. The adapters call this before the prompt and again after it; ``ChromeCookieStore/stamp()`` too.
    /// Discovers Chrome profiles while recording whether any existing root folder failed to enumerate.
    private func discoverProfiles() -> (profiles: [ChromeProfile], hadUnreadableFolder: Bool) {
        let discovered = Self.profileFolders(in: resolveFolders())
        var found: [ChromeProfile] = []
        for profile in discovered.folders {
            let databases = [profile.appendingPathComponent("Network").appendingPathComponent("Cookies"),
                             profile.appendingPathComponent("Cookies")]
            for database in databases where FileManager.default.fileExists(atPath: database.path) {
                found.append(ChromeProfile(folder: profile, database: database))
            }
        }
        return (found, discovered.hadUnreadableFolder)
    }

    func profiles() -> [ChromeProfile] {
        discoverProfiles().profiles
    }

    /// A token that changes whenever Chrome writes to any profile's cookie database or one of its journals, built
    /// from each file's size and modification time.
    ///
    /// It opens no database and reads no cookie value and no key, and it never asks the Keychain, so a watch that
    /// waits for the owner to sign in may call it on a timer and outside a press. The Safety rule reads cookies only
    /// inside a press; this reads none. ``ChromeCookieStore`` and ``ChromeSiteCookieStore`` share it.
    ///
    /// - Returns: The token, or `nil` when Chrome has no cookie file, so a caller can tell "nothing to watch" from a
    ///   real reading.
    func stamp() -> String? {
        var parts: [String] = []
        for (index, profile) in profiles().enumerated() {
            // Chrome writes the change to the database or to one of its journals.
            for suffix in ["", "-wal", "-journal"] {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: profile.database.path + suffix),
                      let modified = attributes[.modificationDate] as? Date else { continue }
                let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
                parts.append("\(index)\(suffix):\(modified.timeIntervalSince1970):\(size)")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: "|")
    }

    /// Chrome's profiles, or why there is none when a data folder could not be listed.
    ///
    /// Only an empty result asks ``access``: a read that found profiles was let in, so a blocked press can still
    /// end before the Keychain is asked, and a read that works never lists the folders twice.
    /// - Throws: ``ChromeStoreError/dataBlocked`` when macOS refused a listing, and
    ///   ``ChromeStoreError/unreadable(code:)`` with ``folderUnreadableCode`` when a listing failed otherwise.
    func profilesOrAccessFailure() throws -> [ChromeProfile] {
        try profilesWithAccessStatus().profiles
    }

    /// Chrome's profiles plus whether another existing root failed to list alongside readable profiles.
    func profilesWithAccessStatus() throws -> (profiles: [ChromeProfile], hadUnreadableFolder: Bool) {
        let discovered = discoverProfiles()
        guard discovered.profiles.isEmpty else { return discovered }
        switch access() {
        case .open: return ([], discovered.hadUnreadableFolder)
        case .blocked: throw ChromeStoreError.dataBlocked
        case .failed: throw ChromeStoreError.unreadable(code: Self.folderUnreadableCode)
        }
    }

    // MARK: Telling a Chrome without profiles from a folder that could not be listed

    /// Tells a Chrome without profiles from a folder that could not be listed.
    ///
    /// ``profiles()`` takes a failed listing for a Chrome without profiles, as SweetCookieKit did. macOS 27 refuses
    /// an app's read of another app's data folder without asking, so that case ended as a missing sign-in. The
    /// default ``access`` calls this when no profile was found.
    ///
    /// - Parameters:
    ///   - folders: The folders to list, from ``dataFolders(homes:)``.
    ///   - list: Lists one folder. Tests pass their own; the default asks the file system.
    /// - Returns: `.blocked` as soon as macOS refuses to list one folder, `.failed` when a listing failed for
    ///   another reason, and `.open` when every folder could be listed or is not there.
    static func dataAccess(
        folders: [URL],
        list: (URL) throws -> Void = { _ = try FileManager.default.contentsOfDirectory(atPath: $0.path) }
    ) -> ChromeDataAccess {
        var failed = false
        for folder in folders {
            do {
                try list(folder)
            } catch {
                // Chrome never ran in this home.
                if isMissing(error) { continue }
                // One refused folder is enough: it may hold the sign-in that the profile search could not see.
                if isRefusal(error) { return .blocked }
                failed = true
            }
        }
        return failed ? .failed : .open
    }

    /// Whether a listing failed because the folder is not there.
    ///
    /// Called by ``dataAccess(folders:list:)``. Foundation names a missing file in two ways, with or without the
    /// POSIX code underneath; all of them count.
    static func isMissing(_ error: Error) -> Bool {
        if let code = posixCode(of: error) { return code == ENOENT }
        let failure = error as NSError
        return failure.domain == NSCocoaErrorDomain
            && (failure.code == NSFileReadNoSuchFileError || failure.code == NSFileNoSuchFileError)
    }

    /// Whether a listing failed because macOS refused the read.
    ///
    /// Called by ``dataAccess(folders:list:)``. Earlier versions of macOS answer a read their privacy rules forbid
    /// with `EPERM` ("Operation not permitted") and a read the folder's own permissions forbid with `EACCES`;
    /// Foundation wraps both in `fileReadNoPermission`. Which of them macOS 27 returns for Chrome's folder was not
    /// observed, so both count: missing the block would bring the missing sign-in back, and the README says what
    /// to check in the rare case that the folder's own permissions are the cause.
    static func isRefusal(_ error: Error) -> Bool {
        if let code = posixCode(of: error) { return code == EPERM || code == EACCES }
        let failure = error as NSError
        // Without a POSIX code underneath, Foundation's own word for a refused read is all there is.
        return failure.domain == NSCocoaErrorDomain && failure.code == NSFileReadNoPermissionError
    }

    /// The POSIX code of a file error: its own, or the one Foundation keeps underneath.
    private static func posixCode(of error: Error) -> Int32? {
        let failure = error as NSError
        if failure.domain == NSPOSIXErrorDomain { return Int32(failure.code) }
        guard let cause = failure.userInfo[NSUnderlyingErrorKey] as? NSError,
              cause.domain == NSPOSIXErrorDomain else { return nil }
        return Int32(cause.code)
    }

    // MARK: The Chrome Safe Storage key

    /// Asks macOS for the Chrome Safe Storage password with its prompt allowed, and drops it at once.
    ///
    /// Only a press calls it, before any row is read (session rule 1). Requesting the key is what makes macOS
    /// record Always Allow for MyUsage; the rows are then read with the prompt forbidden, as before. A missing item
    /// means Chrome never ran on this Mac, which the read then reports as nothing found.
    /// - Throws: ``ChromeStoreError/permissionNeeded`` when macOS did not release the key.
    func requestKey() throws {
        let status = keychain(true).status
        guard status == errSecSuccess || status == errSecItemNotFound else { throw ChromeStoreError.permissionNeeded }
    }

    /// Reads the Chrome Safe Storage password with the prompt forbidden, and derives Chrome's key from it.
    ///
    /// ``read(_:hosts:now:)`` calls it once per read, when the first row needs decrypting, so a password Chrome
    /// was given anew is used by the next read (#6). SweetCookieKit kept its first key for the life of the process.
    /// - Returns: The key, or `nil` when Chrome has no Safe Storage item: then no encrypted value can decrypt.
    /// - Throws: ``ChromeStoreError/permissionNeeded`` when macOS would have had to ask, or refused.
    func silentKey() throws -> Data? {
        let answer = keychain(false)
        switch answer.status {
        case errSecSuccess:
            guard let data = answer.password, let password = String(data: data, encoding: .utf8),
                  let key = Self.derivedKey(password: password) else { throw ChromeStoreError.permissionNeeded }
            return key
        case errSecItemNotFound:
            // The item was deleted after Chrome wrote its cookies; Chrome makes a new one when it starts again.
            return nil
        default:
            throw ChromeStoreError.permissionNeeded
        }
    }

    /// Chrome's cookie key on macOS: PBKDF2 with HMAC-SHA1 over the Safe Storage password, the salt `saltysalt`,
    /// 1003 rounds and 16 bytes, as SweetCookieKit derived it.
    ///
    /// - Returns: The key, or `nil` when CommonCrypto refused the derivation.
    static func derivedKey(password: String) -> Data? {
        let salt = Data("saltysalt".utf8)
        var key = Data(count: kCCKeySizeAES128)
        let keyLength = key.count
        let status = key.withUnsafeMutableBytes { keyBytes in
            password.utf8CString.withUnsafeBytes { passwordBytes in
                salt.withUnsafeBytes { saltBytes in
                    // The C string's closing zero is not part of the password.
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2),
                                         passwordBytes.bindMemory(to: Int8.self).baseAddress, passwordBytes.count - 1,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003,
                                         keyBytes.bindMemory(to: UInt8.self).baseAddress, keyLength)
                }
            }
        }
        return status == kCCSuccess ? key : nil
    }

    /// The query for Chrome's Safe Storage item.
    ///
    /// Without interaction it carries a context that forbids the prompt and the string keys of
    /// `kSecUseAuthenticationUI` and `kSecUseAuthenticationUIFail`, whose symbols are deprecated while the
    /// file-based keychain still needs them, as SweetCookieKit's silent read did.
    static func safeStorageQuery(allowInteraction: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Chrome Safe Storage",
            kSecAttrAccount as String: "Chrome",
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnData as String: true
        ]
        if !allowInteraction {
            let context = LAContext()
            context.interactionNotAllowed = true
            query[kSecUseAuthenticationContext as String] = context
            query["u_AuthUI"] = "u_AuthUIF"
        }
        return query
    }

    /// Reads Chrome's Safe Storage item from the login keychain. The default ``keychain`` of the installed app.
    static func lookUpSafeStorage(allowInteraction: Bool) -> SafeStorageAnswer {
        var result: CFTypeRef?
        let status = SecItemCopyMatching(safeStorageQuery(allowInteraction: allowInteraction) as CFDictionary, &result)
        return SafeStorageAnswer(status: status, password: status == errSecSuccess ? result as? Data : nil)
    }

    // MARK: Reading the cookies

    /// Reads the cookies of `hosts` from every profile, with one key for the whole read.
    ///
    /// The adapters call it once per read. The key is read when the first row needs decrypting and is dropped
    /// when this read ends.
    /// - Throws: ``ChromeStoreError/permissionNeeded`` when the key was needed and macOS did not release it: no
    ///   other profile could be decrypted either.
    func read(_ profiles: [ChromeProfile], hosts: [String], now: Date) throws -> Read {
        // The key of this read only: `nil` until a row needs it; `.some(nil)` when Chrome has no Safe Storage item.
        var key: Data??
        func keyOfThisRead() throws -> Data? {
            if let key { return key }
            let fresh = try silentKey()
            key = .some(fresh)
            return fresh
        }
        var read = Read()
        for profile in profiles {
            do {
                let found = try cookies(in: profile, hosts: hosts, now: now, key: keyOfThisRead)
                read.profiles.append((profile, found))
            } catch let error as ChromeStoreError {
                throw error
            } catch {
                // One unreadable profile must not hide a usable sign-in in another.
                read.unreadable = true
            }
        }
        return read
    }

    /// Reads one profile's cookies for `hosts` from a copy of its database.
    ///
    /// A row counts when its `host_key` is one of the hosts, with or without Chrome's leading dot, in any case. Its
    /// value is the plain `value` when that is set, otherwise the decrypted `encrypted_value`; a row with neither
    /// is left out, and so is a row whose expiry has passed. A row without an expiry stays.
    /// - Parameter key: The key of the read, called only once a row needs decrypting.
    /// - Throws: ``DatabaseUnreadable`` when the copy cannot be made or read, and what `key` throws.
    func cookies(in profile: ChromeProfile, hosts: [String], now: Date,
                 key: () throws -> Data?) throws -> [ChromeCookie] {
        try withCopy(of: profile.database) { path in
            try Self.query(databaseAt: path, hosts: hosts, now: now, key: key)
        }
    }

    /// Copies a database with its journals into a folder of its own, runs `body` on the copy and removes the
    /// folder, also when `body` throws.
    ///
    /// Chrome keeps the database open and locked, and may hold rows in its write-ahead log or its rollback journal
    /// that the main file does not have yet, so the journals beside it are copied too. The folder is open to the
    /// owner only.
    private func withCopy<T>(of database: URL, _ body: (String) throws -> T) throws -> T {
        let manager = FileManager.default
        let folder = temporaryDirectory.appendingPathComponent(Self.copyPrefix + UUID().uuidString, isDirectory: true)
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
        } catch { throw DatabaseUnreadable() }
        defer { try? manager.removeItem(at: folder) }
        let copy = folder.appendingPathComponent("Cookies")
        do { try manager.copyItem(at: database, to: copy) } catch { throw DatabaseUnreadable() }
        for suffix in ["-wal", "-shm", "-journal"] {
            let journal = database.path + suffix
            guard manager.fileExists(atPath: journal) else { continue }
            // A journal that vanished in between was merged into the main file by Chrome.
            try? manager.copyItem(atPath: journal, toPath: copy.path + suffix)
        }
        return try body(copy.path)
    }

    /// Runs the query on the copy at `path`.
    private static func query(databaseAt path: String, hosts: [String], now: Date,
                              key: () throws -> Data?) throws -> [ChromeCookie] {
        var database: OpaquePointer?
        // Only the private copy is opened, and writable, so that SQLite can replay its journals there.
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
            sqlite3_close(database)
            throw DatabaseUnreadable()
        }
        defer { sqlite3_close(database) }
        let version = try databaseVersion(database)
        let domains = hosts.map(normalizedDomain)
        guard !domains.isEmpty else { return [] }
        let condition = Array(repeating: "(host_key = ? COLLATE NOCASE OR host_key = ? COLLATE NOCASE)",
                              count: domains.count).joined(separator: " OR ")
        let sql = "SELECT host_key, name, path, expires_utc, value, encrypted_value FROM cookies WHERE \(condition)"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw DatabaseUnreadable()
        }
        defer { sqlite3_finalize(statement) }
        for (index, domain) in domains.enumerated() {
            sqlite3_bind_text(statement, Int32(2 * index + 1), domain, -1, transient)
            sqlite3_bind_text(statement, Int32(2 * index + 2), "." + domain, -1, transient)
        }

        var cookies: [ChromeCookie] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            // A copy that breaks off in the middle is unreadable, not a store with fewer cookies.
            guard step == SQLITE_ROW else { throw DatabaseUnreadable() }
            let hostKey = text(statement, 0) ?? ""
            let plain = text(statement, 4)
            let encrypted = blob(statement, 5)
            let value: String?
            var unsupportedEncryption = false
            if let plain, !plain.isEmpty {
                value = plain
            } else if let encrypted, !encrypted.isEmpty {
                if isUnsupportedEncryptionPrefix(encrypted) {
                    // Non-`v10` Chrome OS-crypt prefixes (e.g. `v11`) cannot decrypt with `Chrome Safe Storage`.
                    value = nil
                    unsupportedEncryption = true
                } else {
                    // Only a row of the hosts asked for that needs decrypting reads the key.
                    value = try key().flatMap { decrypt(encrypted, key: $0, hostKey: hostKey, databaseVersion: version) }
                }
            } else {
                // A cookie without a value is no sign-in.
                continue
            }
            let expires = expiry(chromeTime: sqlite3_column_int64(statement, 3))
            // A cookie whose expiry has passed is left out; one without an expiry stays.
            if let expires, expires < now { continue }
            let stored = hostKey.trimmingCharacters(in: .whitespacesAndNewlines)
            cookies.append(ChromeCookie(domain: normalizedDomain(hostKey),
                                        scope: stored.hasPrefix(".") ? .domain : .hostOnly,
                                        name: text(statement, 1) ?? "", path: text(statement, 2) ?? "",
                                        value: value, expires: expires,
                                        unsupportedEncryption: unsupportedEncryption))
        }
        return cookies
    }

    /// The version of Chrome's cookie database, which decides whether a value starts with a hash of its host.
    ///
    /// - Throws: ``DatabaseUnreadable`` when the database names none: it is not Chrome's.
    private static func databaseVersion(_ database: OpaquePointer?) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, "SELECT value FROM meta WHERE key = 'version'", -1, &statement,
                                 nil) == SQLITE_OK else {
            sqlite3_finalize(statement)
            throw DatabaseUnreadable()
        }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw DatabaseUnreadable() }
        return Int(sqlite3_column_int(statement, 0))
    }

    /// A text column, or `nil` for SQL `NULL`.
    private static func text(_ statement: OpaquePointer?, _ index: Int32) -> String? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let characters = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: characters)
    }

    /// A blob column, or `nil` for SQL `NULL` and an empty blob.
    private static func blob(_ statement: OpaquePointer?, _ index: Int32) -> Data? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL,
              let bytes = sqlite3_column_blob(statement, index) else { return nil }
        return Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, index)))
    }

    /// A host or domain without surrounding white space and without one leading dot.
    private static func normalizedDomain(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.hasPrefix(".") ? String(trimmed.dropFirst()) : trimmed
    }

    /// When Chrome drops a cookie, from its `expires_utc`: microseconds since 1601.
    ///
    /// Zero, which Chrome writes for a cookie without an expiry, gives `nil`, and so does a moment before 1970, as
    /// SweetCookieKit read it.
    static func expiry(chromeTime: Int64) -> Date? {
        guard chromeTime > 0 else { return nil }
        let seconds = Double(chromeTime) / 1_000_000 - 11_644_473_600
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    /// Whether an `encrypted_value` blob carries a versioned Chrome OS-crypt prefix other than `v10` (such as `v11`).
    ///
    /// Chrome 158/159+ writes `v11` cookies in non-default `--user-data-dir` folders when
    /// `KeychainKeyProviderUserDataDirProtection` is enabled. Recognizing `"v"` followed by two ASCII digits other than
    /// `"v10"` lets callers report `chrome:unsupported_encryption` instead of a misleading Safe Storage reset error.
    static func isUnsupportedEncryptionPrefix(_ encrypted: Data) -> Bool {
        guard encrypted.count > 3 else { return false }
        let b0 = encrypted[encrypted.startIndex]
        let b1 = encrypted[encrypted.index(encrypted.startIndex, offsetBy: 1)]
        let b2 = encrypted[encrypted.index(encrypted.startIndex, offsetBy: 2)]
        // Match ASCII `v` + two digits (`0`...`9`), excluding `v10`.
        guard b0 == 0x76, (0x30...0x39).contains(b1), (0x30...0x39).contains(b2) else { return false }
        return !(b1 == 0x31 && b2 == 0x30)
    }

    /// Decrypts one `encrypted_value` as Chrome writes it on macOS.
    ///
    /// The value is `v10`, then AES-128-CBC with an IV of 16 spaces and PKCS#7 padding. From database version 24
    /// on, the clear text starts with the 32-byte SHA-256 of the row's `host_key`, which must match and is dropped.
    /// - Returns: The value, or `nil` when it does not decrypt with `key`, is of another kind or is not UTF-8.
    static func decrypt(_ encrypted: Data, key: Data, hostKey: String, databaseVersion: Int) -> String? {
        guard encrypted.count > 3, String(data: encrypted.prefix(3), encoding: .utf8) == "v10" else { return nil }
        let iv = Data(repeating: 0x20, count: kCCBlockSizeAES128)
        guard let clear = decryptCBC(Data(encrypted.dropFirst(3)), iv: iv, key: key) else { return nil }
        var value = clear
        if databaseVersion >= 24 {
            let hostHash = Data(SHA256.hash(data: Data(hostKey.utf8)))
            guard clear.starts(with: hostHash) else { return nil }
            value = Data(clear.dropFirst(hostHash.count))
        }
        return String(data: value, encoding: .utf8)
    }

    /// AES-128-CBC with PKCS#7 padding, or `nil` when the cipher text is not whole blocks or does not decrypt.
    private static func decryptCBC(_ cipherText: Data, iv: Data, key: Data) -> Data? {
        guard !cipherText.isEmpty, cipherText.count.isMultiple(of: kCCBlockSizeAES128) else { return nil }
        var clear = Data(count: cipherText.count + kCCBlockSizeAES128)
        let capacity = clear.count
        var length = 0
        let status = clear.withUnsafeMutableBytes { clearBytes in
            cipherText.withUnsafeBytes { cipherBytes in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                cipherBytes.baseAddress, cipherText.count,
                                clearBytes.baseAddress, capacity, &length)
                    }
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        clear.count = length
        return clear
    }

    // MARK: Running a read off the concurrency pool

    /// Runs one read of Chrome's store on the reader's own queue, and waits for it without holding a thread.
    ///
    /// The macOS prompt for the Chrome Safe Storage key blocks the thread that asked for it until the owner
    /// answers. On a thread of Swift's concurrency pool, that thread would wait as long as the dialog is open (#8).
    /// Both adapters call this, so the actor that awaits a read is suspended instead.
    static func offPool<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result { try work() }) }
        }
    }

    // MARK: Copies an interrupted read left behind

    /// Removes the copies of Chrome's cookie database that an interrupted read left in ``temporaryDirectory``.
    ///
    /// Called at launch and before each read (session rule 10).
    func removeLeftoverCopies() {
        Self.removeLeftoverCopies(in: temporaryDirectory, now: Date())
    }

    /// Removes copies of Chrome's cookie database that an interrupted read left in a directory: MyUsage's own, and
    /// those named as SweetCookieKit names them.
    ///
    /// Other apps use the library and the same directory, so a copy is removed only once it is older than
    /// ``leftoverAge``: a read in progress finishes in well under a second.
    /// - Parameters:
    ///   - directory: The user's temporary directory.
    ///   - now: The current time.
    static func removeLeftoverCopies(in directory: URL, now: Date) {
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for entry in entries {
            let name = entry.lastPathComponent
            guard name.hasPrefix(copyPrefix) || name.hasPrefix(libraryCopyPrefix) else { continue }
            let modified = (try? entry.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            // A copy without a readable date is treated as old.
            guard now.timeIntervalSince(modified ?? .distantPast) >= leftoverAge else { continue }
            try? FileManager.default.removeItem(at: entry)
        }
    }
}
