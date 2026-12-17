import CryptoKit
import Foundation

/// One OpenAI Platform OAuth access token read from a Chrome profile's Local Storage LevelDB store.
///
/// Carries `accessToken` only (Chrome's `refreshToken` and `idToken` are never extracted or retained). Its
/// descriptions redact the token so a credential never leaks into logs or error strings.
struct OpenAIChromeToken: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Raw OAuth access token from `localStorage["oai-auth:onboard"]`.
    let accessToken: String
    /// Parsed numeric JWT `exp` timestamp when present and well-formed, or `nil` when absent/opaque.
    let expiresAt: Date?
    /// Profile directory label (`Default`, `Profile 1`, …) used strictly for deterministic multi-profile ordering.
    let profileName: String

    var description: String { "OpenAIChromeToken(<redacted>)" }
    var debugDescription: String { description }
}

/// Result of scanning Chrome's Local Storage LevelDB stores for an origin/key pair.
struct OpenAILocalStorageScan: Equatable, Sendable {
    /// Candidate tokens sorted deterministically: newest JWT `exp` first (`nil` last), then profile folder order.
    let tokens: [OpenAIChromeToken]
    /// Number of profiles whose latest stored token carried a numeric JWT `exp <= now`.
    let expiredCount: Int
    /// Whether any profile or LevelDB block failed to read or decode while scanning.
    let hadPartialFailure: Bool
}

/// Reads OpenAI Platform sign-in tokens from Chrome's Local Storage without touching Keychain or Chrome cookies.
///
/// ``OpenAIAccounts`` depends on this protocol so installed builds use ``ChromeLocalStorageReader``, `DEV_STORES`
/// development runs use ``EmptyOpenAILocalStorageStore``, and unit tests inject deterministic in-memory stores.
protocol OpenAILocalStorageStore: Sendable {
    /// Scans all discovered Chrome profiles for `(origin, key)`.
    func tokens(origin: String, key: String, now: Date) async throws -> OpenAILocalStorageScan
    /// Scans one isolated Chrome `--user-data-dir` directory for `(origin, key)`.
    func tokens(in directory: URL, origin: String, key: String, now: Date) async throws -> [OpenAIChromeToken]
    /// Change stamp covering Chrome's Local Storage LevelDB files, or `nil` when no readable profile folder exists.
    func stamp() -> String?
    /// Change stamp for one isolated Chrome `--user-data-dir`, or `nil` before a readable profile folder exists there.
    func stamp(in directory: URL) -> String?
    /// Whether pressing Add Account may open an isolated Chrome window (`IsolatedChromeSignIn`).
    var supportsIsolatedSignIn: Bool { get }
}

/// Local Storage store that returns no tokens and touches neither disk nor Chrome. Used in `DEV_STORES` runs.
struct EmptyOpenAILocalStorageStore: OpenAILocalStorageStore {
    let supportsIsolatedSignIn = false

    func tokens(origin: String, key: String, now: Date) async throws -> OpenAILocalStorageScan {
        OpenAILocalStorageScan(tokens: [], expiredCount: 0, hadPartialFailure: false)
    }

    func tokens(in directory: URL, origin: String, key: String, now: Date) async throws -> [OpenAIChromeToken] { [] }
    func stamp() -> String? { nil }
    func stamp(in directory: URL) -> String? { nil }
}

/// Pure-Swift read-only reader of Google Chrome's Local Storage LevelDB stores (`CURRENT`, `MANIFEST`, `.ldb`, `.log`).
///
/// Chrome persists `localStorage` entries unencrypted in `<profile>/Local Storage/leveldb/`, so reading
/// `oai-auth:onboard` needs only macOS Files & Folders access to Google Chrome and never prompts for
/// `Chrome Safe Storage`. Each `.ldb` SSTable is queried directly via read-only `FileHandle` full-key index seeks
/// (never copying the multi-megabyte database directory), while `CURRENT` + `MANIFEST` `(size, mtime)` checks detect
/// concurrent Chrome compaction and retry up to ``maxSnapshotRetries`` times.
struct ChromeLocalStorageReader: OpenAILocalStorageStore {
    /// Upper bound on any single `.ldb`, `.log`, or `MANIFEST` file read into memory (64 MiB).
    static let maxFileBytes = 64 * 1024 * 1024
    /// Upper bound on any single uncompressed or Snappy-decompressed SSTable block (4 MiB).
    static let maxBlockBytes = 4 * 1024 * 1024
    /// Maximum attempts to capture a consistent `CURRENT`/`MANIFEST` snapshot during concurrent compaction.
    static let maxSnapshotRetries = 3
    /// LevelDB write-ahead log framing block size (32 KiB).
    static let logBlockSize = 32 * 1024
    /// Fixed trailing footer size of a LevelDB SSTable (`.ldb`).
    static let sstableFooterSize = 48
    /// Little-endian 8-byte LevelDB table magic (`0xdb4775248b80fb57`).
    static let sstableMagic: [UInt8] = [0x57, 0xfb, 0x80, 0x8b, 0x24, 0x75, 0x47, 0xdb]

    /// Internal decoding error for malformed SSTable, Snappy, or Manifest payloads.
    enum DecodeError: Error, Equatable {
        case truncated
        case badMagic
        case badChecksum
        case unknownCompression
        case blockTooLarge
        case malformedSnappy
        case malformedBlock
        case malformedManifest
    }

    /// Resolved newest LevelDB record for a target key within one Chrome profile.
    struct ResolvedEntry: Equatable {
        let sequence: UInt64
        /// LevelDB value type (`1` = Put, `0` = Deletion tombstone).
        let valueType: UInt8
        let value: Data
    }

    let homes: [URL]
    private let resolveFolders: @Sendable () -> [URL]
    let access: @Sendable () -> ChromeDataAccess
    let supportsIsolatedSignIn: Bool
    /// Internal test hook invoked after each profile scan and before `CURRENT`/`MANIFEST` verification.
    private let onAfterScanBeforeVerify: (@Sendable (_ leveldb: URL, _ attempt: Int) -> Void)?

    /// Creates a Chrome Local Storage reader backed by the user's Chrome data directories.
    ///
    /// - Parameters:
    ///   - homes: Home directories whose Chrome data folders are searched; defaults to ``ChromeCookieReader/defaultHomes()``.
    ///   - extraDataFolders: Dynamic supplier for additional Chrome `--user-data-dir` roots.
    ///   - access: Evaluates Chrome data-folder access when no profile is discovered; tests inject their own.
    ///   - supportsIsolatedSignIn: Whether isolated Chrome sign-in windows are enabled.
    ///   - onAfterScanBeforeVerify: Optional test seam firing between scan and snapshot verification to deterministically
    ///     exercise compaction retries.
    init(
        homes: [URL] = ChromeCookieReader.defaultHomes(),
        extraDataFolders: @escaping @Sendable () -> [URL] = { [] },
        access: (@Sendable () -> ChromeDataAccess)? = nil,
        supportsIsolatedSignIn: Bool = true,
        onAfterScanBeforeVerify: (@Sendable (_ leveldb: URL, _ attempt: Int) -> Void)? = nil
    ) {
        self.homes = homes
        let primaryFolders = ChromeCookieReader.dataFolders(homes: homes)
        self.resolveFolders = { ChromeCookieReader.unique(primaryFolders + extraDataFolders()) }
        self.access = access ?? { ChromeCookieReader.dataAccess(folders: primaryFolders) }
        self.supportsIsolatedSignIn = supportsIsolatedSignIn
        self.onAfterScanBeforeVerify = onAfterScanBeforeVerify
    }

    func tokens(origin: String, key: String, now: Date) async throws -> OpenAILocalStorageScan {
        try await ChromeCookieReader.offPool {
            try self.scan(roots: self.resolveFolders(), checkAccess: self.access, origin: origin, key: key, now: now)
        }
    }

    func tokens(in directory: URL, origin: String, key: String, now: Date) async throws -> [OpenAIChromeToken] {
        try await ChromeCookieReader.offPool {
            let result = try self.scan(roots: [directory], checkAccess: nil, origin: origin, key: key, now: now)
            return result.tokens
        }
    }

    func stamp() -> String? {
        Self.computeStamp(in: resolveFolders())
    }

    func stamp(in directory: URL) -> String? {
        Self.computeStamp(in: [directory])
    }

    // MARK: Scanning & Stamps

    /// Builds both Chromium Local Storage LevelDB user keys (UTF-8 `0x01` and UTF-16LE `0x00`) for `(origin, key)`.
    ///
    /// Chromium encodes Local Storage keys as `"_" + origin + 0x00 + encodingByte + encodedKey`, where `0x01` marks
    /// Latin-1/UTF-8 and `0x00` marks UTF-16LE.
    static func targetKeys(origin: String, key: String) -> [Data] {
        let prefix = Data("_".utf8) + Data(origin.utf8) + Data([0x00])
        var utf16Key = Data()
        utf16Key.reserveCapacity(key.utf16.count * 2)
        for unit in key.utf16 {
            let le = unit.littleEndian
            utf16Key.append(UInt8(le & 0xFF))
            utf16Key.append(UInt8(le >> 8))
        }
        let keyUTF16 = prefix + Data([0x00]) + utf16Key
        let keyUTF8 = prefix + Data([0x01]) + Data(key.utf8)
        return [keyUTF16, keyUTF8]
    }

    /// Scans all profiles under `roots` for `(origin, key)` and returns deterministically ordered tokens.
    private func scan(
        roots: [URL],
        checkAccess: (@Sendable () -> ChromeDataAccess)?,
        origin: String,
        key: String,
        now: Date
    ) throws -> OpenAILocalStorageScan {
        let discovered = ChromeCookieReader.profileFolders(in: roots)
        if discovered.folders.isEmpty, let checkAccess {
            switch checkAccess() {
            case .open: break
            case .blocked: throw ChromeStoreError.dataBlocked
            case .failed: throw ChromeStoreError.unreadable(code: ChromeCookieReader.folderUnreadableCode)
            }
        }
        let targets = Self.targetKeys(origin: origin, key: key)
        var hadPartialFailure = discovered.hadUnreadableFolder
        var expiredCount = 0
        var found: [(profileOrder: Int, token: OpenAIChromeToken)] = []

        for (index, profileFolder) in discovered.folders.enumerated() {
            let leveldb = profileFolder
                .appendingPathComponent("Local Storage", isDirectory: true)
                .appendingPathComponent("leveldb", isDirectory: true)
            let read = readProfile(leveldb: leveldb, targets: targets)
            if read.hadPartialFailure { hadPartialFailure = true }
            // Deletion tombstone (valueType == 0) or absent key produces no token for this profile.
            guard let entry = read.entry, entry.valueType == 1 else { continue }
            guard let accessToken = Self.extractAccessToken(fromLocalStorageValue: entry.value) else { continue }
            let expDate = Self.jwtExpirationDate(of: accessToken)
            if let expDate, expDate <= now {
                expiredCount += 1
                continue
            }
            let token = OpenAIChromeToken(
                accessToken: accessToken,
                expiresAt: expDate,
                profileName: profileFolder.lastPathComponent
            )
            found.append((index, token))
        }

        // Order deterministically: tokens with a later numeric JWT `exp` first (`nil` last), breaking ties by
        // profile discovery order (`Default`, then lexicographical `Profile *` / `user-*`).
        found.sort { lhs, rhs in
            switch (lhs.token.expiresAt, rhs.token.expiresAt) {
            case let (left?, right?) where left != right:
                return left > right
            case (.some, .none):
                return true
            case (.none, .some):
                return false
            default:
                return lhs.profileOrder < rhs.profileOrder
            }
        }
        return OpenAILocalStorageScan(
            tokens: found.map(\.token),
            expiredCount: expiredCount,
            hadPartialFailure: hadPartialFailure
        )
    }

    /// Builds a change stamp over readable Chrome profiles' Local Storage LevelDB files.
    ///
    /// Returns `"empty:<readableProfileCount>"` when at least one profile folder is readable but contains zero
    /// LevelDB files yet, so ``ProviderModel/beginWaitingForSignIn`` starts watching instead of giving up. Returns
    /// `nil` only when no readable profile folder exists.
    static func computeStamp(in roots: [URL]) -> String? {
        let discovered = ChromeCookieReader.profileFolders(in: roots)
        guard !discovered.folders.isEmpty else { return nil }
        let manager = FileManager.default
        var parts: [String] = []
        for (index, profile) in discovered.folders.enumerated() {
            let leveldb = profile
                .appendingPathComponent("Local Storage", isDirectory: true)
                .appendingPathComponent("leveldb", isDirectory: true)
            guard let entries = try? manager.contentsOfDirectory(
                at: leveldb,
                includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            let tracked = entries.filter { url in
                let name = url.lastPathComponent
                return name == "CURRENT"
                    || name.hasPrefix("MANIFEST-")
                    || name.hasSuffix(".ldb")
                    || name.hasSuffix(".sst")
                    || name.hasSuffix(".log")
            }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for file in tracked {
                guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                      let modified = values.contentModificationDate else { continue }
                let size = values.fileSize ?? 0
                parts.append("\(index):\(file.lastPathComponent):\(modified.timeIntervalSince1970):\(size)")
            }
        }
        guard !parts.isEmpty else { return "empty:\(discovered.folders.count)" }
        let digest = SHA256.hash(data: Data(parts.joined(separator: "|").utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: Per-Profile Consistent Snapshot

    private struct ProfileRead {
        let entry: ResolvedEntry?
        let hadPartialFailure: Bool
    }

    private struct ManifestSnapshot {
        let name: String
        let size: Int64
        let mtime: TimeInterval
        let liveTableNumbers: [UInt64]
        let logNumber: UInt64
        let prevLogNumber: UInt64
    }

    /// Reads one profile's `leveldb` folder with up to ``maxSnapshotRetries`` consistency retries against compaction.
    private func readProfile(leveldb: URL, targets: [Data]) -> ProfileRead {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: leveldb.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return ProfileRead(entry: nil, hadPartialFailure: false)
        }

        for attempt in 0..<Self.maxSnapshotRetries {
            var best: ResolvedEntry?
            var partialFailure = false
            var needsRetry = false
            let manifest: ManifestSnapshot?

            let currentURL = leveldb.appendingPathComponent("CURRENT")
            if manager.fileExists(atPath: currentURL.path) {
                switch loadManifestSnapshot(leveldb: leveldb, currentURL: currentURL) {
                case .loaded(let snap, let manifestPartial):
                    manifest = snap
                    if manifestPartial { partialFailure = true }
                case .retry:
                    // CURRENT or MANIFEST rotated mid-read; retry the snapshot.
                    continue
                case .failed:
                    return ProfileRead(entry: nil, hadPartialFailure: true)
                }
            } else {
                // Freshly created profile without CURRENT/MANIFEST yet: fall back to listing .ldb/.sst/.log directly.
                manifest = nil
            }

            let tables: [URL]
            let logs: [URL]
            if let manifest {
                tables = manifest.liveTableNumbers.compactMap { number in
                    let ldb = leveldb.appendingPathComponent(String(format: "%06llu.ldb", number))
                    if manager.fileExists(atPath: ldb.path) { return ldb }
                    let sst = leveldb.appendingPathComponent(String(format: "%06llu.sst", number))
                    if manager.fileExists(atPath: sst.path) { return sst }
                    // A live table listed in MANIFEST disappeared under compaction.
                    needsRetry = true
                    return nil
                }
                logs = activeLogFiles(in: leveldb, logNumber: manifest.logNumber, prevLogNumber: manifest.prevLogNumber)
            } else {
                let listed = listFallbackFiles(in: leveldb)
                if listed.failed { return ProfileRead(entry: nil, hadPartialFailure: true) }
                tables = listed.tables
                logs = listed.logs
            }

            if !needsRetry {
                for table in tables {
                    do {
                        let scan = try Self.scanSSTable(url: table, targets: targets)
                        if scan.hadPartialFailure { partialFailure = true }
                        if let candidate = scan.best {
                            best = Self.newer(best, candidate)
                        }
                    } catch where ChromeCookieReader.isMissing(error) {
                        needsRetry = true
                        break
                    } catch {
                        partialFailure = true
                    }
                }
            }

            if !needsRetry {
                for logFile in logs {
                    do {
                        let scan = try Self.scanWAL(url: logFile, targets: targets)
                        if let candidate = scan {
                            best = Self.newer(best, candidate)
                        }
                    } catch where ChromeCookieReader.isMissing(error) {
                        needsRetry = true
                        break
                    } catch {
                        partialFailure = true
                    }
                }
            }

            onAfterScanBeforeVerify?(leveldb, attempt)

            // Verify CURRENT content AND MANIFEST (size, mtime) did not change in place while scanning.
            if !needsRetry, let manifest {
                let currentAfter = Self.readCurrentManifestName(at: currentURL)
                let manifestURL = leveldb.appendingPathComponent(manifest.name)
                let statAfter = Self.fileSizeAndMtime(at: manifestURL)
                if currentAfter != manifest.name
                    || statAfter?.size != manifest.size
                    || statAfter?.mtime != manifest.mtime {
                    needsRetry = true
                }
            }

            if !needsRetry {
                return ProfileRead(entry: best, hadPartialFailure: partialFailure)
            }
        }
        // Exhausted retries amid continuous compaction; mark profile unreadable rather than returning stale data.
        return ProfileRead(entry: nil, hadPartialFailure: true)
    }

    private enum ManifestLoad {
        case loaded(ManifestSnapshot, hadPartialFailure: Bool)
        case retry
        case failed
    }

    private func loadManifestSnapshot(leveldb: URL, currentURL: URL) -> ManifestLoad {
        // Treat transiently empty/missing CURRENT during Chrome rename/rewrite as retryable up to maxSnapshotRetries.
        guard let manifestName = Self.readCurrentManifestName(at: currentURL) else { return .retry }
        let manifestURL = leveldb.appendingPathComponent(manifestName)
        guard let stat = Self.fileSizeAndMtime(at: manifestURL) else {
            return FileManager.default.fileExists(atPath: manifestURL.path) ? .failed : .retry
        }
        guard stat.size >= 0, stat.size <= Int64(Self.maxFileBytes) else { return .failed }
        let data: Data
        do {
            data = try Self.readBoundedData(at: manifestURL, maxBytes: Self.maxFileBytes)
        } catch where ChromeCookieReader.isMissing(error) {
            return .retry
        } catch {
            return .failed
        }
        let parsed = Self.parseManifest(data)
        let snapshot = ManifestSnapshot(
            name: manifestName,
            size: stat.size,
            mtime: stat.mtime,
            liveTableNumbers: parsed.liveTableNumbers,
            logNumber: parsed.logNumber,
            prevLogNumber: parsed.prevLogNumber
        )
        return .loaded(snapshot, hadPartialFailure: parsed.hadPartialFailure)
    }

    /// Reads and validates the `MANIFEST-*` filename inside `CURRENT`, rejecting path traversal.
    private static func readCurrentManifestName(at url: URL) -> String? {
        guard let raw = try? Data(contentsOf: url), raw.count <= 256,
              let text = String(data: raw, encoding: .utf8) else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("MANIFEST-"),
              !trimmed.contains("/"),
              !trimmed.contains(".."),
              trimmed.count > "MANIFEST-".count else { return nil }
        return trimmed
    }

    private static func fileSizeAndMtime(at url: URL) -> (size: Int64, mtime: TimeInterval)? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = (attrs[.size] as? NSNumber)?.int64Value,
              let modified = attrs[.modificationDate] as? Date else { return nil }
        return (size, modified.timeIntervalSince1970)
    }

    private func activeLogFiles(in leveldb: URL, logNumber: UInt64, prevLogNumber: UInt64) -> [URL] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: leveldb, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return [] }
        return entries.compactMap { url -> (UInt64, URL)? in
            guard url.pathExtension == "log",
                  let number = UInt64(url.deletingPathExtension().lastPathComponent) else { return nil }
            guard number >= logNumber || (prevLogNumber > 0 && number == prevLogNumber) else { return nil }
            return (number, url)
        }.sorted { $0.0 < $1.0 }.map(\.1)
    }

    private func listFallbackFiles(in leveldb: URL) -> (tables: [URL], logs: [URL], failed: Bool) {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: leveldb, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        ) else { return ([], [], true) }
        let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
        let tables = sorted.filter { $0.pathExtension == "ldb" || $0.pathExtension == "sst" }
        let logs = sorted.filter { $0.pathExtension == "log" }
        return (tables, logs, false)
    }

    /// Reads up to `maxBytes` from `url` via read-only `FileHandle`, rejecting oversized files cleanly.
    private static func readBoundedData(at url: URL, maxBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize <= UInt64(maxBytes) else { throw DecodeError.blockTooLarge }
        try handle.seek(toOffset: 0)
        return try handle.readToEnd() ?? Data()
    }

    private static func newer(_ current: ResolvedEntry?, _ candidate: ResolvedEntry) -> ResolvedEntry {
        guard let current else { return candidate }
        if candidate.sequence != current.sequence {
            return candidate.sequence > current.sequence ? candidate : current
        }
        return candidate.valueType > current.valueType ? candidate : current
    }

    // MARK: MANIFEST Parsing (VersionEdit)

    struct ManifestState: Equatable {
        let liveTableNumbers: [UInt64]
        let logNumber: UInt64
        let prevLogNumber: UInt64
        let hadPartialFailure: Bool
    }

    /// Replays LevelDB `VersionEdit` log records from `MANIFEST` bytes to compute the exact live `.ldb` file set
    /// and active `.log` file floor (`kLogNumber` tag 2, `kPrevLogNumber` tag 9, `kDeletedFile` tag 6, `kNewFile` tag 7).
    static func parseManifest(_ data: Data) -> ManifestState {
        struct FileKey: Hashable {
            let level: UInt64
            let number: UInt64
        }
        var liveFiles: Set<FileKey> = []
        var logNumber: UInt64 = 0
        var prevLogNumber: UInt64 = 0
        var partialFailure = false

        for record in readLogRecords(data) {
            var pos = 0
            while pos < record.count {
                guard let tag = readVarint64(record, &pos) else {
                    partialFailure = true
                    break
                }
                switch tag {
                case 1: // kComparator (length-prefixed bytes)
                    guard skipLengthPrefixed(record, &pos) else { partialFailure = true; pos = record.count; break }
                case 2: // kLogNumber
                    guard let value = readVarint64(record, &pos) else { partialFailure = true; pos = record.count; break }
                    logNumber = value
                case 3: // kNextFileNumber
                    guard readVarint64(record, &pos) != nil else { partialFailure = true; pos = record.count; break }
                case 4: // kLastSequence
                    guard readVarint64(record, &pos) != nil else { partialFailure = true; pos = record.count; break }
                case 5: // kCompactPointer (level + internal key)
                    guard readVarint64(record, &pos) != nil,
                          skipLengthPrefixed(record, &pos) else { partialFailure = true; pos = record.count; break }
                case 6: // kDeletedFile (level + fileNumber)
                    guard let level = readVarint64(record, &pos),
                          let number = readVarint64(record, &pos) else { partialFailure = true; pos = record.count; break }
                    liveFiles.remove(FileKey(level: level, number: number))
                case 7: // kNewFile (level + fileNumber + fileSize + smallest + largest)
                    guard let level = readVarint64(record, &pos),
                          let number = readVarint64(record, &pos),
                          readVarint64(record, &pos) != nil,
                          skipLengthPrefixed(record, &pos),
                          skipLengthPrefixed(record, &pos) else { partialFailure = true; pos = record.count; break }
                    liveFiles.insert(FileKey(level: level, number: number))
                case 9: // kPrevLogNumber
                    guard let value = readVarint64(record, &pos) else { partialFailure = true; pos = record.count; break }
                    prevLogNumber = value
                default:
                    // Unknown tag: stop parsing this VersionEdit record safely.
                    partialFailure = true
                    pos = record.count
                }
            }
        }

        let sortedNumbers = Array(Set(liveFiles.map(\.number))).sorted()
        return ManifestState(
            liveTableNumbers: sortedNumbers,
            logNumber: logNumber,
            prevLogNumber: prevLogNumber,
            hadPartialFailure: partialFailure
        )
    }

    // MARK: Direct Read-Only SSTable (.ldb) Full-Key Multi-Block Seek

    struct SSTableScan {
        let best: ResolvedEntry?
        let hadPartialFailure: Bool
    }

    private struct BlockHandle: Hashable {
        let offset: UInt64
        let size: UInt64
    }

    /// Queries one `.ldb` SSTable directly via read-only `FileHandle` using full-key seeks across index block
    /// boundaries, without copying the file or decompressing unrelated origins' blocks.
    static func scanSSTable(url: URL, targets: [Data]) throws -> SSTableScan {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let fileSize = try handle.seekToEnd()
        guard fileSize >= UInt64(sstableFooterSize), fileSize <= UInt64(maxFileBytes) else {
            throw DecodeError.truncated
        }
        try handle.seek(toOffset: fileSize - UInt64(sstableFooterSize))
        guard let footer = try handle.read(upToCount: sstableFooterSize), footer.count == sstableFooterSize else {
            throw DecodeError.truncated
        }
        guard footer.suffix(8).elementsEqual(sstableMagic) else { throw DecodeError.badMagic }

        var footerPos = 0
        guard readVarint64(footer, &footerPos) != nil, // metaindex offset
              readVarint64(footer, &footerPos) != nil, // metaindex size
              let indexOffset = readVarint64(footer, &footerPos),
              let indexSize = readVarint64(footer, &footerPos) else {
            throw DecodeError.malformedBlock
        }

        let indexBlock = try readTableBlock(from: handle, fileSize: fileSize,
                                            block: BlockHandle(offset: indexOffset, size: indexSize))
        let indexEntries = try decodeBlockEntries(indexBlock)

        // For each full target user key, seek to the first separator >= target and continue across subsequent blocks
        // while separator == target, stopping right after the first block whose separator > target (inclusive).
        var blocksToRead: [BlockHandle] = []
        var seenBlocks: Set<BlockHandle> = []
        for target in targets {
            for entry in indexEntries {
                let sepUser = entry.key.count >= 8 ? entry.key.dropLast(8) : entry.key[...]
                let ordering = lexCompare(sepUser, target)
                if ordering < 0 { continue }
                var valPos = 0
                if let blockOffset = readVarint64(entry.value, &valPos),
                   let blockSize = readVarint64(entry.value, &valPos) {
                    let blockHandle = BlockHandle(offset: blockOffset, size: blockSize)
                    if seenBlocks.insert(blockHandle).inserted {
                        blocksToRead.append(blockHandle)
                    }
                }
                if ordering > 0 {
                    // Any subsequent block's first user key is strictly greater than sepUser > target.
                    break
                }
            }
        }

        let targetSet = Set(targets)
        var best: ResolvedEntry?
        var hadPartialFailure = false
        for blockHandle in blocksToRead {
            do {
                let dataBlock = try readTableBlock(from: handle, fileSize: fileSize, block: blockHandle)
                let entries = try decodeBlockEntries(dataBlock)
                for entry in entries where entry.key.count >= 8 {
                    let userKey = entry.key.prefix(entry.key.count - 8)
                    guard targetSet.contains(Data(userKey)) else { continue }
                    let trailer = readUInt64LE(entry.key, at: entry.key.count - 8)
                    let valueType = UInt8(trailer & 0xFF)
                    let sequence = trailer >> 8
                    best = newer(best, ResolvedEntry(sequence: sequence, valueType: valueType, value: entry.value))
                }
            } catch {
                // Treat corrupt or unsupported individual data blocks as non-fatal partial failures.
                hadPartialFailure = true
            }
        }
        return SSTableScan(best: best, hadPartialFailure: hadPartialFailure)
    }

    /// Reads, CRC32C-verifies, and decompresses one LevelDB SSTable block at `block`.
    private static func readTableBlock(from handle: FileHandle, fileSize: UInt64, block: BlockHandle) throws -> Data {
        guard block.size <= UInt64(maxBlockBytes),
              block.offset <= fileSize,
              block.size + 5 <= fileSize - block.offset else {
            throw DecodeError.blockTooLarge
        }
        let readLength = Int(block.size) + 5
        try handle.seek(toOffset: block.offset)
        guard let raw = try handle.read(upToCount: readLength), raw.count == readLength else {
            throw DecodeError.truncated
        }
        let payloadEnd = Int(block.size)
        let compression = raw[payloadEnd]
        let storedCRC = readUInt32LE(raw, at: payloadEnd + 1)
        // LevelDB's SSTable block checksum masks CRC32C over (payload + compressionType).
        let computedCRC = maskCRC32C(crc32c(raw.prefix(payloadEnd + 1)))
        guard computedCRC == storedCRC else { throw DecodeError.badChecksum }

        let payload = raw.prefix(payloadEnd)
        switch compression {
        case 0:
            return Data(payload)
        case 1:
            return try decompressSnappy(Data(payload))
        default:
            throw DecodeError.unknownCompression
        }
    }

    struct BlockEntry: Equatable {
        let key: Data
        let value: Data
    }

    /// Decodes prefix-compressed `(key, value)` entries from an uncompressed LevelDB block.
    static func decodeBlockEntries(_ block: Data) throws -> [BlockEntry] {
        guard block.count >= 4 else { throw DecodeError.malformedBlock }
        let restartCount = Int(readUInt32LE(block, at: block.count - 4))
        let trailerBytes = 4 + restartCount * 4
        guard restartCount >= 0, trailerBytes <= block.count else { throw DecodeError.malformedBlock }
        let limit = block.count - trailerBytes

        var entries: [BlockEntry] = []
        var pos = 0
        var previousKey = Data()
        while pos < limit {
            guard let shared = readVarintInt(block, &pos),
                  let nonShared = readVarintInt(block, &pos),
                  let valueLength = readVarintInt(block, &pos),
                  shared <= previousKey.count,
                  nonShared <= limit - pos else {
                throw DecodeError.malformedBlock
            }
            let keySuffix = block[pos..<(pos + nonShared)]
            pos += nonShared
            guard valueLength <= limit - pos else { throw DecodeError.malformedBlock }
            let value = Data(block[pos..<(pos + valueLength)])
            pos += valueLength

            var fullKey = Data()
            fullKey.reserveCapacity(shared + nonShared)
            if shared > 0 { fullKey.append(previousKey.prefix(shared)) }
            fullKey.append(keySuffix)
            previousKey = fullKey
            entries.append(BlockEntry(key: fullKey, value: value))
        }
        return entries
    }

    // MARK: Hardened Pure-Swift Snappy Decompressor

    /// Decompresses a Snappy-encoded LevelDB block with strict bounds checks (`maxBlockBytes = 4 MiB`),
    /// offset validation, and byte-by-byte overlapping RLE copy support.
    static func decompressSnappy(_ input: Data) throws -> Data {
        var pos = 0
        guard let declaredLength = readVarintInt(input, &pos) else { throw DecodeError.malformedSnappy }
        guard declaredLength >= 0, declaredLength <= maxBlockBytes else { throw DecodeError.blockTooLarge }

        var output = Data()
        output.reserveCapacity(min(declaredLength, 65_536))

        while pos < input.count {
            let tag = input[pos]
            pos += 1
            switch tag & 0x03 {
            case 0: // Literal
                let shortLength = Int(tag >> 2)
                let length: Int
                if shortLength < 60 {
                    length = shortLength + 1
                } else {
                    let extraBytes = shortLength - 59 // 1...4
                    guard extraBytes <= input.count - pos else { throw DecodeError.malformedSnappy }
                    var encoded: UInt64 = 0
                    for byteIndex in 0..<extraBytes {
                        encoded |= UInt64(input[pos + byteIndex]) << (byteIndex * 8)
                    }
                    pos += extraBytes
                    guard encoded < UInt64(maxBlockBytes) else { throw DecodeError.blockTooLarge }
                    length = Int(encoded) + 1
                }
                guard length <= input.count - pos,
                      length <= declaredLength - output.count else {
                    throw DecodeError.malformedSnappy
                }
                output.append(input[pos..<(pos + length)])
                pos += length

            case 1: // Copy with 1-byte offset
                let length = Int((tag >> 2) & 0x07) + 4
                guard pos < input.count else { throw DecodeError.malformedSnappy }
                let offset = (Int(tag & 0xE0) << 3) | Int(input[pos])
                pos += 1
                try appendSnappyCopy(to: &output, offset: offset, length: length, declaredLength: declaredLength)

            case 2: // Copy with 2-byte offset
                let length = Int(tag >> 2) + 1
                guard 2 <= input.count - pos else { throw DecodeError.malformedSnappy }
                let offset = Int(input[pos]) | (Int(input[pos + 1]) << 8)
                pos += 2
                try appendSnappyCopy(to: &output, offset: offset, length: length, declaredLength: declaredLength)

            default: // Copy with 4-byte offset (tag & 0x03 == 3)
                let length = Int(tag >> 2) + 1
                guard 4 <= input.count - pos else { throw DecodeError.malformedSnappy }
                let rawOffset = readUInt32LE(input, at: pos)
                pos += 4
                guard rawOffset <= UInt32(maxBlockBytes) else { throw DecodeError.malformedSnappy }
                try appendSnappyCopy(to: &output, offset: Int(rawOffset), length: length, declaredLength: declaredLength)
            }
        }
        guard output.count == declaredLength else { throw DecodeError.malformedSnappy }
        return output
    }

    /// Executes a bounds-checked Snappy back-reference copy byte-by-byte so overlapping RLE runs (`offset < length`)
    /// expand accurately without ever indexing out of range.
    private static func appendSnappyCopy(
        to output: inout Data,
        offset: Int,
        length: Int,
        declaredLength: Int
    ) throws {
        guard offset >= 1, offset <= output.count, length <= declaredLength - output.count else {
            throw DecodeError.malformedSnappy
        }
        for _ in 0..<length {
            output.append(output[output.count - offset])
        }
    }

    // MARK: Bounded .log WAL Reader & WriteBatch Decoder

    /// Scans one active `.log` WAL file (capped at `maxFileBytes`) and returns the highest-sequence record matching
    /// any key in `targets`, gracefully stopping at truncated mid-write tails without losing earlier committed records.
    static func scanWAL(url: URL, targets: [Data]) throws -> ResolvedEntry? {
        let data = try readBoundedData(at: url, maxBytes: maxFileBytes)
        return scanWALData(data, targets: targets)
    }

    /// Parses framed 32 KiB LevelDB log records and `WriteBatch` payloads from in-memory WAL bytes.
    static func scanWALData(_ data: Data, targets: [Data]) -> ResolvedEntry? {
        let targetSet = Set(targets)
        var best: ResolvedEntry?
        for record in readLogRecords(data) {
            for entry in parseWriteBatch(record, matching: targetSet) {
                best = newer(best, entry)
            }
        }
        return best
    }

    /// Reassembles 32 KiB LevelDB log fragments (`FULL=1`, `FIRST=2`, `MIDDLE=3`, `LAST=4`), validating each fragment's
    /// masked CRC32C and stopping cleanly at a truncated or mid-write tail without discarding earlier records.
    static func readLogRecords(_ data: Data) -> [Data] {
        var records: [Data] = []
        var pos = 0
        var fragment = Data()
        var assembling = false

        while pos < data.count {
            let blockRemainder = logBlockSize - (pos % logBlockSize)
            if blockRemainder < 7 {
                // Zero-filled trailer at the end of a 32 KiB block.
                pos += blockRemainder
                continue
            }
            guard pos + 7 <= data.count else { break }
            let storedCRC = readUInt32LE(data, at: pos)
            let length = Int(readUInt16LE(data, at: pos + 4))
            let recordType = data[pos + 6]

            // Zero-padded block trailer (unwritten space at the end of a block).
            if storedCRC == 0 && length == 0 && recordType == 0 {
                pos += blockRemainder
                continue
            }
            // Stop cleanly on a truncated or invalid length that crosses the current 32 KiB block boundary.
            guard length <= blockRemainder - 7, pos + 7 + length <= data.count else { break }

            let payloadStart = pos + 7
            let payloadEnd = payloadStart + length
            // LevelDB WAL checksum covers [recordType] + payload.
            let computedCRC = maskCRC32C(crc32c(data[(pos + 6)..<payloadEnd]))
            guard computedCRC == storedCRC else {
                // Stop gracefully at a mid-write corrupt tail while keeping all earlier committed records.
                break
            }
            pos = payloadEnd

            let payload = data[payloadStart..<payloadEnd]
            switch recordType {
            case 1: // FULL
                assembling = false
                fragment.removeAll(keepingCapacity: true)
                records.append(Data(payload))
            case 2: // FIRST
                assembling = true
                fragment = Data(payload)
            case 3: // MIDDLE
                guard assembling, fragment.count + payload.count <= maxFileBytes else {
                    assembling = false
                    fragment.removeAll(keepingCapacity: true)
                    continue
                }
                fragment.append(payload)
            case 4: // LAST
                guard assembling, fragment.count + payload.count <= maxFileBytes else {
                    assembling = false
                    fragment.removeAll(keepingCapacity: true)
                    continue
                }
                fragment.append(payload)
                records.append(fragment)
                assembling = false
                fragment.removeAll(keepingCapacity: true)
            default:
                // Unknown or corrupted record type: stop cleanly.
                return records
            }
        }
        return records
    }

    /// Decodes a LevelDB `WriteBatch` (`sequence: UInt64`, `count: UInt32`, followed by `Put(1)`/`Delete(0)` ops).
    private static func parseWriteBatch(_ batch: Data, matching targets: Set<Data>) -> [ResolvedEntry] {
        guard batch.count >= 12 else { return [] }
        let baseSequence = readUInt64LE(batch, at: 0)
        let declaredCount = readUInt32LE(batch, at: 8)
        var pos = 12
        var matched: [ResolvedEntry] = []

        for index in 0..<UInt64(declaredCount) {
            guard pos < batch.count else { break }
            let opType = batch[pos]
            pos += 1
            guard let keyLength = readVarintInt(batch, &pos), keyLength <= batch.count - pos else { break }
            let key = Data(batch[pos..<(pos + keyLength)])
            pos += keyLength

            let entrySeq = baseSequence &+ index
            switch opType {
            case 1: // Put
                guard let valueLength = readVarintInt(batch, &pos), valueLength <= batch.count - pos else {
                    return matched
                }
                let value = Data(batch[pos..<(pos + valueLength)])
                pos += valueLength
                if targets.contains(key) {
                    matched.append(ResolvedEntry(sequence: entrySeq, valueType: 1, value: value))
                }
            case 0: // Delete tombstone
                if targets.contains(key) {
                    matched.append(ResolvedEntry(sequence: entrySeq, valueType: 0, value: Data()))
                }
            default:
                return matched
            }
        }
        return matched
    }

    // MARK: Local Storage Value & JWT Parsing

    /// Decodes Chromium's Local Storage value prefix (`0x01` UTF-8/Latin-1, `0x00` UTF-16LE) as JSON and extracts
    /// only the non-empty `accessToken` string (never touching `refreshToken` or `idToken`).
    static func extractAccessToken(fromLocalStorageValue raw: Data) -> String? {
        guard raw.count > 1 else { return nil }
        let prefix = raw[raw.startIndex]
        let payload = Data(raw.dropFirst())
        let text: String?
        switch prefix {
        case 0x01:
            text = String(data: payload, encoding: .utf8) ?? String(data: payload, encoding: .isoLatin1)
        case 0x00:
            text = String(data: payload, encoding: .utf16LittleEndian)
        default:
            return nil
        }
        guard let text,
              let jsonData = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let token = (object["accessToken"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else {
            return nil
        }
        return token
    }

    /// Parses the numeric `exp` claim from a JWT's base64url payload when present and well-formed.
    ///
    /// Returns `nil` for opaque tokens, malformed JWT segments, or missing/non-numeric `exp` claims so the caller
    /// passes them through to `POST /v1/dashboard/onboarding/login` for authoritative server validation.
    static func jwtExpirationDate(of token: String) -> Date? {
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count == 3 else { return nil }
        var base64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 { base64 += String(repeating: "=", count: 4 - remainder) }
        guard let payloadData = Data(base64Encoded: base64),
              let object = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let number = object["exp"] as? NSNumber,
              CFGetTypeID(number) != CFBooleanGetTypeID() else {
            return nil
        }
        let seconds = number.doubleValue
        guard seconds.isFinite else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    // MARK: Low-Level Primitives (Varint, Little-Endian, CRC32C)

    private static func readVarint64(_ data: Data, _ pos: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while pos < data.count {
            let byte = data[pos]
            pos += 1
            if shift == 63 && byte > 1 { return nil }
            result |= UInt64(byte & 0x7F) << shift
            if (byte & 0x80) == 0 { return result }
            shift += 7
            if shift >= 64 { return nil }
        }
        return nil
    }

    private static func readVarintInt(_ data: Data, _ pos: inout Int) -> Int? {
        guard let value = readVarint64(data, &pos), value <= UInt64(Int.max) else { return nil }
        return Int(value)
    }

    private static func skipLengthPrefixed(_ data: Data, _ pos: inout Int) -> Bool {
        guard let length = readVarintInt(data, &pos), length <= data.count - pos else { return false }
        pos += length
        return true
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        let low = UInt64(readUInt32LE(data, at: offset))
        let high = UInt64(readUInt32LE(data, at: offset + 4))
        return low | (high << 32)
    }

    private static func lexCompare<S1: Collection, S2: Collection>(_ lhs: S1, _ rhs: S2) -> Int
        where S1.Element == UInt8, S2.Element == UInt8 {
        var i1 = lhs.startIndex
        var i2 = rhs.startIndex
        while i1 != lhs.endIndex && i2 != rhs.endIndex {
            let a = lhs[i1]
            let b = rhs[i2]
            if a != b { return a < b ? -1 : 1 }
            i1 = lhs.index(after: i1)
            i2 = rhs.index(after: i2)
        }
        if i1 == lhs.endIndex && i2 == rhs.endIndex { return 0 }
        return i1 == lhs.endIndex ? -1 : 1
    }

    /// Castagnoli CRC32C lookup table (polynomial `0x82F63B78`) matching LevelDB's `crc32c`.
    private static let crc32cTable: [UInt32] = {
        (0..<256).map { index in
            var value = UInt32(index)
            for _ in 0..<8 {
                value = (value & 1) != 0 ? ((value >> 1) ^ 0x82F63B78) : (value >> 1)
            }
            return value
        }
    }()

    /// Computes unmasked Castagnoli CRC32C over `bytes`.
    static func crc32c(_ bytes: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in bytes {
            let idx = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32cTable[idx] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    /// Applies LevelDB's CRC32C masking (`((crc >> 15) | (crc << 17)) + 0xa282ead8`).
    static func maskCRC32C(_ crc: UInt32) -> UInt32 {
        (((crc >> 15) | (crc << 17)) &+ 0xA282_EAD8)
    }
}
