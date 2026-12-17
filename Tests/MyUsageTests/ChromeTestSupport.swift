import CommonCrypto
import CryptoKit
import Foundation
import SQLite3
import XCTest
@testable import MyUsage

/// Stands in for the Keychain's Chrome Safe Storage item, so that no test reaches the real Keychain.
///
/// It answers with the password the test set, and records each request with whether macOS could have shown its
/// prompt and the dispatch queue the request ran on.
final class FakeSafeStorage: @unchecked Sendable {
    private let lock = NSLock()
    private var password: String?
    private var promptStatus = errSecSuccess
    private var silentStatus = errSecSuccess
    private var asked: [Bool] = []
    private var queues: [String] = []
    private var whileAnswering: (@Sendable (_ allowInteraction: Bool) -> Void)?

    /// - Parameter password: Chrome's Safe Storage password, or `nil` for a Mac that has no such item.
    init(password: String?) { self.password = password }

    /// For every request, oldest first, whether macOS could have shown its prompt.
    var requests: [Bool] { lock.withLock { asked } }

    /// The label of the dispatch queue each request ran on, oldest first.
    var queueLabels: [String] { lock.withLock { queues } }

    /// Gives the item a new password, as Chrome does after its item was deleted; `nil` deletes the item.
    func setPassword(_ password: String?) { lock.withLock { self.password = password } }

    /// Makes a request with the prompt allowed end in `status`, as when the owner denies the prompt.
    func answerPrompt(with status: OSStatus) { lock.withLock { promptStatus = status } }

    /// Makes a request with the prompt forbidden end in `status`, as when macOS would have had to ask.
    func answerSilentRead(with status: OSStatus) { lock.withLock { silentStatus = status } }

    /// Runs `hook` during each request before it is answered, for example to let a profile appear while the
    /// prompt is open, or to look at the reader's copy while the read runs.
    func whileAnswering(_ hook: @escaping @Sendable (_ allowInteraction: Bool) -> Void) {
        lock.withLock { whileAnswering = hook }
    }

    /// The reader's ``ChromeCookieReader/keychain``.
    func answer(allowInteraction: Bool) -> ChromeCookieReader.SafeStorageAnswer {
        let label = String(cString: __dispatch_queue_get_label(nil))
        let (status, password, hook) = lock.withLock {
            () -> (OSStatus, String?, (@Sendable (_ allowInteraction: Bool) -> Void)?) in
            asked.append(allowInteraction)
            queues.append(label)
            // `self.` because the tuple this closure fills declares a `password` of its own, which Swift 6.2
            // would otherwise see here.
            return (allowInteraction ? promptStatus : silentStatus, self.password, whileAnswering)
        }
        hook?(allowInteraction)
        guard status == errSecSuccess else { return .init(status: status, password: nil) }
        guard let password else { return .init(status: errSecItemNotFound, password: nil) }
        return .init(status: errSecSuccess, password: Data(password.utf8))
    }
}

/// A fake Chrome in a temporary folder: a home folder holding Chrome's data folder, whose profiles have cookie
/// databases of Chrome's shape, and a fake Safe Storage item.
///
/// It writes encrypted values the way Chrome does on macOS with code of its own, so the reader's decryption is
/// checked against an encryption it did not write. Every value and password in it is obviously fake.
final class FakeChrome: @unchecked Sendable {
    /// The fake home folder the reader searches.
    let home: URL
    /// The reader's temporary directory, where it copies databases.
    let copies: URL
    /// The fake Safe Storage item.
    let keychain: FakeSafeStorage

    /// `<home>/Library/Application Support/Google/Chrome`.
    var dataFolder: URL { home.appendingPathComponent("Library/Application Support/Google/Chrome") }

    /// - Parameters:
    ///   - root: An empty temporary folder that the test removes at teardown.
    ///   - password: Chrome's Safe Storage password, or `nil` for a Mac that has no such item.
    init(root: URL, password: String?) throws {
        home = root.appendingPathComponent("home")
        copies = root.appendingPathComponent("copies")
        keychain = FakeSafeStorage(password: password)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: copies, withIntermediateDirectories: true)
    }

    /// A reader of this fake Chrome: its home, its temporary directory and its Safe Storage item.
    ///
    /// - Parameter access: The check of the data folder; the default lists the fake data folder.
    func reader(access: (@Sendable () -> ChromeDataAccess)? = nil) -> ChromeCookieReader {
        let keychain = self.keychain
        return ChromeCookieReader(homes: [home], temporaryDirectory: copies,
                                  keychain: { keychain.answer(allowInteraction: $0) }, access: access)
    }

    /// The cookie database of a profile, created with Chrome's tables when it is not there yet.
    ///
    /// - Parameters:
    ///   - profile: The profile folder, such as `Default` or `Profile 1`.
    ///   - network: Whether the database is `Network/Cookies`, where newer Chrome keeps it, or `Cookies`.
    ///   - version: The version the `meta` table names. From 24 on a value starts with a hash of its host.
    @discardableResult
    func database(_ profile: String, network: Bool = false, version: Int = 24) throws -> URL {
        let folder = dataFolder.appendingPathComponent(profile)
        let url = network ? folder.appendingPathComponent("Network/Cookies") : folder.appendingPathComponent("Cookies")
        guard !FileManager.default.fileExists(atPath: url.path) else { return url }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let connection = try Self.open(url)
        defer { sqlite3_close(connection) }
        try Self.execute("""
            CREATE TABLE meta(key LONGVARCHAR NOT NULL UNIQUE PRIMARY KEY, value LONGVARCHAR);
            INSERT INTO meta VALUES('mmap_status', '-1'), ('version', '\(version)'),
                ('last_compatible_version', '\(version)');
            CREATE TABLE cookies(creation_utc INTEGER NOT NULL, host_key TEXT NOT NULL,
                top_frame_site_key TEXT NOT NULL, name TEXT NOT NULL, value TEXT NOT NULL,
                encrypted_value BLOB NOT NULL, path TEXT NOT NULL, expires_utc INTEGER NOT NULL,
                is_secure INTEGER NOT NULL, is_httponly INTEGER NOT NULL, last_access_utc INTEGER NOT NULL,
                has_expires INTEGER NOT NULL, is_persistent INTEGER NOT NULL, priority INTEGER NOT NULL,
                samesite INTEGER NOT NULL, source_scheme INTEGER NOT NULL, source_port INTEGER NOT NULL,
                last_update_utc INTEGER NOT NULL, source_type INTEGER NOT NULL,
                has_cross_site_ancestor INTEGER NOT NULL);
            CREATE UNIQUE INDEX cookies_unique_index ON cookies(host_key, top_frame_site_key,
                has_cross_site_ancestor, name, path, source_scheme, source_port);
            """, on: connection)
        return url
    }

    /// Writes a cookie as Chrome does, in place of one with the same host, name and path.
    ///
    /// - Parameters:
    ///   - hostKey: Chrome's `host_key`, with a leading dot for a domain cookie.
    ///   - expires: The expiry, or `nil` for a cookie without one, which Chrome writes as zero.
    ///   - password: The Safe Storage password the value is encrypted with; `nil` writes it in the clear in
    ///     `value`, as Chrome did before it encrypted cookies.
    ///   - connection: An open connection to write with, such as one that keeps a write-ahead log; by default
    ///     the database is opened for this write.
    func setCookie(profile: String = "Default", network: Bool = false, hostKey: String, name: String, value: String,
                   path: String = "/", expires: Date?, encryptedWith password: String?,
                   encryptionPrefix: String = "v10",
                   connection: OpaquePointer? = nil) throws {
        let url = try database(profile, network: network)
        let database = try connection ?? Self.open(url)
        defer { if connection == nil { sqlite3_close(database) } }
        let version = try Self.version(of: database)
        let encrypted = password.map {
            Self.chromeEncrypted(value, hostKey: hostKey, password: $0, version: version, prefix: encryptionPrefix)
        }
        var statement: OpaquePointer?
        let sql = """
            INSERT OR REPLACE INTO cookies (creation_utc, host_key, top_frame_site_key, name, value, encrypted_value,
                path, expires_utc, is_secure, is_httponly, last_access_utc, has_expires, is_persistent, priority,
                samesite, source_scheme, source_port, last_update_utc, source_type, has_cross_site_ancestor)
            VALUES (13400000000000000, ?, '', ?, ?, ?, ?, ?, 1, 1, 13400000000000000, ?, ?, 1, 0, 2, 443,
                13400000000000000, 0, 0)
            """
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw FakeChromeError.sql }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, hostKey, -1, transient)
        sqlite3_bind_text(statement, 2, name, -1, transient)
        // Chrome leaves `value` empty when it encrypts.
        sqlite3_bind_text(statement, 3, encrypted == nil ? value : "", -1, transient)
        if let encrypted {
            _ = encrypted.withUnsafeBytes { sqlite3_bind_blob(statement, 4, $0.baseAddress, Int32($0.count), transient) }
        } else {
            sqlite3_bind_zeroblob(statement, 4, 0)
        }
        sqlite3_bind_text(statement, 5, path, -1, transient)
        sqlite3_bind_int64(statement, 6, Self.chromeTime(expires))
        sqlite3_bind_int(statement, 7, expires == nil ? 0 : 1)
        sqlite3_bind_int(statement, 8, expires == nil ? 0 : 1)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw FakeChromeError.sql }
    }

    /// Opens a connection that keeps what it writes in the database's write-ahead log, as a running Chrome
    /// does: the log is never moved into the main file while the connection is open. The test closes it.
    func writeAheadLogWriter(profile: String = "Default") throws -> OpaquePointer {
        let connection = try Self.open(try database(profile))
        try Self.execute("PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0;", on: connection)
        return connection
    }

    /// Replaces a profile's database with bytes that are not SQLite, as a broken file on disk would be.
    func breakDatabase(_ profile: String) throws {
        let url = try database(profile)
        try Data(repeating: 0x5A, count: 4096).write(to: url)
    }

    // MARK: Chrome's encryption, written apart from the reader

    /// Chrome's key for a Safe Storage password on macOS: PBKDF2 with HMAC-SHA1, salt `saltysalt`, 1003 rounds,
    /// 16 bytes.
    static func chromeKey(for password: String) -> Data {
        let secret = Array(password.utf8)
        let salt = Array("saltysalt".utf8)
        var key = [UInt8](repeating: 0, count: kCCKeySizeAES128)
        let status = secret.withUnsafeBufferPointer { secretBytes in
            secretBytes.withMemoryRebound(to: Int8.self) { password in
                CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), password.baseAddress, secret.count, salt, salt.count,
                                     CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1), 1003, &key, kCCKeySizeAES128)
            }
        }
        precondition(status == kCCSuccess)
        return Data(key)
    }

    /// A value as Chrome writes it on macOS: `v10`, then AES-128-CBC with an IV of 16 spaces and PKCS#7 padding,
    /// over SHA-256 of the cookie's `host_key` and the value from database version 24 on, over the value before.
    static func chromeEncrypted(_ value: String, hostKey: String, password: String, version: Int,
                                prefix: String = "v10") -> Data {
        var clear = Array(value.utf8)
        if version >= 24 { clear = Array(SHA256.hash(data: Data(hostKey.utf8))) + clear }
        let key = Array(chromeKey(for: password))
        let iv = [UInt8](repeating: 0x20, count: kCCBlockSizeAES128)
        let capacity = clear.count + kCCBlockSizeAES128
        var cipher = [UInt8](repeating: 0, count: capacity)
        var length = 0
        let status = CCCrypt(CCOperation(kCCEncrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionPKCS7Padding),
                             key, key.count, iv, clear, clear.count, &cipher, capacity, &length)
        precondition(status == kCCSuccess)
        return Data(prefix.utf8) + Data(cipher.prefix(length))
    }

    /// Chrome's `expires_utc` for a moment: microseconds since 1601; zero for a cookie without an expiry.
    static func chromeTime(_ date: Date?) -> Int64 {
        guard let date else { return 0 }
        return Int64((date.timeIntervalSince1970 + 11_644_473_600) * 1_000_000)
    }

    // MARK: SQLite

    private enum FakeChromeError: Error { case sql }

    private static func open(_ url: URL) throws -> OpaquePointer {
        var connection: OpaquePointer?
        guard sqlite3_open(url.path, &connection) == SQLITE_OK, let connection else {
            sqlite3_close(connection)
            throw FakeChromeError.sql
        }
        return connection
    }

    private static func execute(_ sql: String, on connection: OpaquePointer) throws {
        guard sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK else { throw FakeChromeError.sql }
    }

    private static func version(of connection: OpaquePointer) throws -> Int {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(connection, "SELECT value FROM meta WHERE key = 'version'", -1, &statement,
                                 nil) == SQLITE_OK else { throw FakeChromeError.sql }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW else { throw FakeChromeError.sql }
        return Int(sqlite3_column_int(statement, 0))
    }
}

/// Counts the calls a stand-in receives, from any thread.
final class CallCount: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0

    var count: Int { lock.withLock { calls } }

    func increment() { lock.withLock { calls += 1 } }
}

extension XCTestCase {
    /// A fake Chrome in a temporary folder of its own, removed at teardown.
    ///
    /// - Parameter password: Chrome's Safe Storage password, or `nil` for a Mac that has no such item.
    func makeFakeChrome(password: String? = "fake-safe-storage-password") throws -> FakeChrome {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MyUsageTests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return try FakeChrome(root: root, password: password)
    }
}
