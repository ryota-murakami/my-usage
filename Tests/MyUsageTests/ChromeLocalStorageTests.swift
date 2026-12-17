import Foundation
import XCTest
@testable import MyUsage

/// Verifies pure-Swift Chrome Local Storage LevelDB reading: `CURRENT`/`MANIFEST` snapshots, compaction retries,
/// full-key multi-block `.ldb` seeks, hardened Snappy decompression, bounded `.log` WAL framing, per-profile
/// tombstones, JWT expiry filtering, empty-store stamps, and macOS `EPERM` handling.
final class ChromeLocalStorageTests: XCTestCase {
    private let origin = "https://platform.openai.com"
    private let storageKey = "oai-auth:onboard"
    private let now = Date(timeIntervalSince1970: 1_797_000_000)

    // MARK: Synthetic LevelDB Fixture Builder

    private func makeTempRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("myusage-ldb-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return root
    }

    private func makeProfileLevelDB(root: URL, name: String = "Default") throws -> URL {
        let leveldb = root
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent("Local Storage", isDirectory: true)
            .appendingPathComponent("leveldb", isDirectory: true)
        try FileManager.default.createDirectory(at: leveldb, withIntermediateDirectories: true)
        return leveldb
    }

    private func makeFakeJWT(exp: TimeInterval?) -> String {
        let header = Data("{\"alg\":\"RS256\",\"typ\":\"JWT\"}".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let payloadJSON = exp.map { "{\"exp\":\(Int($0)),\"sub\":\"user-fake\"}" } ?? "{\"sub\":\"user-fake\"}"
        let payload = Data(payloadJSON.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(header).\(payload).fakesig"
    }

    private func localStorageValueUTF8(accessToken: String, refreshToken: String? = "fake-refresh-never-read") -> Data {
        var json: [String: Any] = ["accessToken": accessToken]
        if let refreshToken { json["refreshToken"] = refreshToken }
        let payload = (try? JSONSerialization.data(withJSONObject: json)) ?? Data()
        return Data([0x01]) + payload
    }

    private func localStorageValueUTF16LE(accessToken: String) -> Data {
        let json = "{\"accessToken\":\"\(accessToken)\"}"
        var data = Data([0x00])
        for unit in json.utf16 {
            let le = unit.littleEndian
            data.append(UInt8(le & 0xFF))
            data.append(UInt8(le >> 8))
        }
        return data
    }

    private func appendVarint(_ value: UInt64, to data: inout Data) {
        var v = value
        while true {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            data.append(byte)
            if v == 0 { break }
        }
    }

    private func appendUInt16LE(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    private func appendUInt32LE(_ value: UInt32, to data: inout Data) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    private func appendUInt64LE(_ value: UInt64, to data: inout Data) {
        appendUInt32LE(UInt32(value & 0xFFFF_FFFF), to: &data)
        appendUInt32LE(UInt32(value >> 32), to: &data)
    }

    private func encodeInternalKey(userKey: Data, seq: UInt64, valueType: UInt8) -> Data {
        var key = userKey
        appendUInt64LE((seq << 8) | UInt64(valueType), to: &key)
        return key
    }

    private func encodeBlock(entries: [(key: Data, value: Data)]) -> Data {
        var out = Data()
        for (key, value) in entries {
            appendVarint(0, to: &out) // shared = 0
            appendVarint(UInt64(key.count), to: &out)
            appendVarint(UInt64(value.count), to: &out)
            out.append(key)
            out.append(value)
        }
        appendUInt32LE(0, to: &out) // restart offset 0
        appendUInt32LE(1, to: &out) // num_restarts = 1
        return out
    }

    /// Minimal valid Snappy compressor encoding `input` as literals (supports arbitrary payloads for fixtures).
    private func snappyCompressLiterals(_ input: Data) -> Data {
        var out = Data()
        appendVarint(UInt64(input.count), to: &out)
        var pos = 0
        while pos < input.count {
            let chunk = min(input.count - pos, 60)
            out.append(UInt8((chunk - 1) << 2))
            out.append(input[pos..<(pos + chunk)])
            pos += chunk
        }
        return out
    }

    private func encodeSSTableBlock(_ payload: Data, compression: UInt8 = 0, corruptCRC: Bool = false) -> Data {
        let body = compression == 1 ? snappyCompressLiterals(payload) : payload
        var withType = body
        withType.append(compression)
        var crc = ChromeLocalStorageReader.maskCRC32C(ChromeLocalStorageReader.crc32c(withType))
        if corruptCRC { crc ^= 0xFFFF }
        var out = withType
        appendUInt32LE(crc, to: &out)
        return out
    }

    /// Builds a valid `.ldb` SSTable with explicit data blocks and optional custom index separators.
    private func buildSSTable(
        blocks: [(entries: [(key: Data, value: Data)], compression: UInt8, corruptCRC: Bool)],
        separators: [Data?] = []
    ) -> Data {
        var file = Data()
        var indexEntries: [(key: Data, value: Data)] = []

        for (index, block) in blocks.enumerated() {
            let rawBlock = encodeBlock(entries: block.entries)
            let offset = UInt64(file.count)
            let encoded = encodeSSTableBlock(rawBlock, compression: block.compression, corruptCRC: block.corruptCRC)
            let size = UInt64(encoded.count - 5)
            file.append(encoded)

            var handle = Data()
            appendVarint(offset, to: &handle)
            appendVarint(size, to: &handle)
            let customSeparator = index < separators.count ? separators[index] : nil
            let separator = customSeparator ?? block.entries.last?.key ?? Data()
            indexEntries.append((key: separator, value: handle))
        }

        let metaindexOffset = UInt64(file.count)
        let metaindexRaw = encodeBlock(entries: [])
        let metaindexEncoded = encodeSSTableBlock(metaindexRaw, compression: 0)
        file.append(metaindexEncoded)
        let metaindexSize = UInt64(metaindexEncoded.count - 5)

        let indexOffset = UInt64(file.count)
        let indexRaw = encodeBlock(entries: indexEntries)
        let indexEncoded = encodeSSTableBlock(indexRaw, compression: 1)
        file.append(indexEncoded)
        let indexSize = UInt64(indexEncoded.count - 5)

        var footer = Data()
        appendVarint(metaindexOffset, to: &footer)
        appendVarint(metaindexSize, to: &footer)
        appendVarint(indexOffset, to: &footer)
        appendVarint(indexSize, to: &footer)
        while footer.count < 40 { footer.append(0) }
        footer.append(contentsOf: ChromeLocalStorageReader.sstableMagic)
        file.append(footer)
        return file
    }

    /// Encodes one LevelDB WAL/MANIFEST logical record across 32 KiB blocks (`FULL` or `FIRST`/`MIDDLE`/`LAST`).
    private func appendLogRecord(_ payload: Data, to log: inout Data) {
        var remaining = payload[...]
        var isFirst = true
        repeat {
            let blockRem = ChromeLocalStorageReader.logBlockSize - (log.count % ChromeLocalStorageReader.logBlockSize)
            if blockRem < 7 {
                log.append(Data(repeating: 0, count: blockRem))
                continue
            }
            let avail = blockRem - 7
            let chunkLen = min(avail, remaining.count)
            let isLast = chunkLen == remaining.count
            let recordType: UInt8
            if isFirst && isLast { recordType = 1 }
            else if isFirst { recordType = 2 }
            else if isLast { recordType = 4 }
            else { recordType = 3 }

            let chunk = remaining.prefix(chunkLen)
            remaining = remaining.dropFirst(chunkLen)
            var crcInput = Data([recordType])
            crcInput.append(chunk)
            let masked = ChromeLocalStorageReader.maskCRC32C(ChromeLocalStorageReader.crc32c(crcInput))
            appendUInt32LE(masked, to: &log)
            appendUInt16LE(UInt16(chunkLen), to: &log)
            log.append(recordType)
            log.append(chunk)
            isFirst = false
        } while !remaining.isEmpty
    }

    private func buildWriteBatch(sequence: UInt64, ops: [(put: Bool, key: Data, value: Data)]) -> Data {
        var batch = Data()
        appendUInt64LE(sequence, to: &batch)
        appendUInt32LE(UInt32(ops.count), to: &batch)
        for op in ops {
            if op.put {
                batch.append(1)
                appendVarint(UInt64(op.key.count), to: &batch)
                batch.append(op.key)
                appendVarint(UInt64(op.value.count), to: &batch)
                batch.append(op.value)
            } else {
                batch.append(0)
                appendVarint(UInt64(op.key.count), to: &batch)
                batch.append(op.key)
            }
        }
        return batch
    }

    private func buildVersionEdit(
        logNumber: UInt64? = nil,
        prevLogNumber: UInt64? = nil,
        deletedFiles: [(level: UInt64, number: UInt64)] = [],
        newFiles: [(level: UInt64, number: UInt64, size: UInt64)] = []
    ) -> Data {
        var edit = Data()
        if let logNumber {
            appendVarint(2, to: &edit) // kLogNumber
            appendVarint(logNumber, to: &edit)
        }
        if let prevLogNumber {
            appendVarint(9, to: &edit) // kPrevLogNumber
            appendVarint(prevLogNumber, to: &edit)
        }
        for file in deletedFiles {
            appendVarint(6, to: &edit) // kDeletedFile
            appendVarint(file.level, to: &edit)
            appendVarint(file.number, to: &edit)
        }
        for file in newFiles {
            appendVarint(7, to: &edit) // kNewFile
            appendVarint(file.level, to: &edit)
            appendVarint(file.number, to: &edit)
            appendVarint(file.size, to: &edit)
            appendVarint(1, to: &edit); edit.append(0x61) // smallest
            appendVarint(1, to: &edit); edit.append(0x7A) // largest
        }
        return edit
    }

    private func writeManifest(
        in leveldb: URL,
        name: String = "MANIFEST-000001",
        edits: [Data]
    ) throws {
        var log = Data()
        for edit in edits { appendLogRecord(edit, to: &log) }
        try log.write(to: leveldb.appendingPathComponent(name))
        try Data("\(name)\n".utf8).write(to: leveldb.appendingPathComponent("CURRENT"))
    }

    // MARK: 1. CURRENT / MANIFEST Live-File Resolution & Compaction Retries

    // Value: protects=CURRENT/MANIFEST resolution reads only live .ldb files and active/prev .log WALs while
    //   ignoring deleted stale .ldb files and obsolete .log files; fails_when=stale unreferenced .ldb or old .log
    //   overrides live LevelDB state; no_claim=real Chrome compaction timing (synthetic LevelDB fixture)
    func testCurrentAndManifestSnapshotReadsOnlyLiveSSTablesAndActiveWAL() async throws {
        // Arrange
        let root = try makeTempRoot()
        let leveldb = try makeProfileLevelDB(root: root)
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let liveToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)
        let staleDeletedToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 7200)
        let oldLogToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 9000)

        // File 000005 is live (seq 10); file 000006 has higher seq (seq 99) but was deleted in MANIFEST!
        let liveTable = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 10, valueType: 1), localStorageValueUTF8(accessToken: liveToken))],
            compression: 1, corruptCRC: false
        )])
        let deletedTable = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 99, valueType: 1), localStorageValueUTF8(accessToken: staleDeletedToken))],
            compression: 0, corruptCRC: false
        )])
        try liveTable.write(to: leveldb.appendingPathComponent("000005.ldb"))
        try deletedTable.write(to: leveldb.appendingPathComponent("000006.ldb"))

        // Obsolete log 000003 (< logNumber 10, != prevLogNumber 8) holds seq 150 and MUST be ignored.
        var obsoleteLog = Data()
        appendLogRecord(buildWriteBatch(sequence: 150, ops: [(true, keyUTF8, localStorageValueUTF8(accessToken: oldLogToken))]), to: &obsoleteLog)
        try obsoleteLog.write(to: leveldb.appendingPathComponent("000003.log"))

        // prevLogNumber 000008 IS active (seq 20 > liveTable seq 10) and MUST be read!
        let prevLogToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 4800)
        var prevLog = Data()
        appendLogRecord(buildWriteBatch(sequence: 20, ops: [(true, keyUTF8, localStorageValueUTF8(accessToken: prevLogToken))]), to: &prevLog)
        try prevLog.write(to: leveldb.appendingPathComponent("000008.log"))

        try writeManifest(in: leveldb, edits: [
            buildVersionEdit(logNumber: 10, prevLogNumber: 8, newFiles: [(0, 5, UInt64(liveTable.count)), (0, 6, UInt64(deletedTable.count))]),
            buildVersionEdit(deletedFiles: [(0, 6)])
        ])
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens.map(\.accessToken), [prevLogToken])
        XCTAssertFalse(scan.hadPartialFailure)
    }

    // Value: protects=compaction rotating CURRENT mid-scan triggers a retry and returns the new consistent snapshot;
    //   fails_when=reader returns stale data from before CURRENT changed; no_claim=OS scheduler races (deterministic hook)
    func testCompactionRetryRecoversWhenCurrentChangesMidScan() async throws {
        // Arrange
        let root = try makeTempRoot()
        let leveldb = try makeProfileLevelDB(root: root)
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let oldToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 1800)
        let newToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 7200)

        let table1 = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 1, valueType: 1), localStorageValueUTF8(accessToken: oldToken))],
            compression: 0, corruptCRC: false
        )])
        let table2 = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 2, valueType: 1), localStorageValueUTF8(accessToken: newToken))],
            compression: 0, corruptCRC: false
        )])
        try table1.write(to: leveldb.appendingPathComponent("000001.ldb"))
        try table2.write(to: leveldb.appendingPathComponent("000002.ldb"))
        try writeManifest(in: leveldb, name: "MANIFEST-000001", edits: [
            buildVersionEdit(logNumber: 3, newFiles: [(0, 1, UInt64(table1.count))])
        ])
        let newEdit = buildVersionEdit(logNumber: 4, newFiles: [(0, 2, UInt64(table2.count))])
        var newManifestLog = Data()
        appendLogRecord(newEdit, to: &newManifestLog)
        let manifest2Bytes = newManifestLog

        let reader = ChromeLocalStorageReader(
            homes: [],
            extraDataFolders: { [root] },
            onAfterScanBeforeVerify: { dir, attempt in
                guard attempt == 0 else { return }
                try? manifest2Bytes.write(to: dir.appendingPathComponent("MANIFEST-000002"))
                try? Data("MANIFEST-000002\n".utf8).write(to: dir.appendingPathComponent("CURRENT"))
            }
        )

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens.map(\.accessToken), [newToken])
        XCTAssertFalse(scan.hadPartialFailure)
    }

    // Value: protects=a live .ldb listed in MANIFEST disappearing (ENOENT) under compaction triggers a snapshot retry
    //   and succeeds once the replacement table and MANIFEST land; fails_when=missing live .ldb is silently skipped
    //   or fails permanently on the first attempt; why_new=existing compaction tests mutated CURRENT/MANIFEST after
    //   reading an existing file rather than hitting missing-table ENOENT; seam=none; no_claim=real OS compaction races
    func testCompactionDeletingLiveLdbTriggersRetryAndReadsReplacement() async throws {
        // Arrange: MANIFEST initially references 000001.ldb which has already been unlinked by compaction.
        let root = try makeTempRoot()
        let leveldb = try makeProfileLevelDB(root: root)
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let replacementToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 7200)
        let replacementTable = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 8, valueType: 1), localStorageValueUTF8(accessToken: replacementToken))],
            compression: 0, corruptCRC: false
        )])
        try writeManifest(in: leveldb, name: "MANIFEST-000001", edits: [
            buildVersionEdit(logNumber: 3, newFiles: [(0, 1, 128)])
        ])
        let edit2 = buildVersionEdit(logNumber: 4, deletedFiles: [(0, 1)], newFiles: [(0, 2, UInt64(replacementTable.count))])
        var manifest2 = Data()
        appendLogRecord(edit2, to: &manifest2)
        let manifest2Bytes = manifest2

        let reader = ChromeLocalStorageReader(
            homes: [],
            extraDataFolders: { [root] },
            onAfterScanBeforeVerify: { dir, attempt in
                guard attempt == 0 else { return }
                try? replacementTable.write(to: dir.appendingPathComponent("000002.ldb"))
                try? manifest2Bytes.write(to: dir.appendingPathComponent("MANIFEST-000002"))
                try? Data("MANIFEST-000002\n".utf8).write(to: dir.appendingPathComponent("CURRENT"))
            }
        )

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens.map(\.accessToken), [replacementToken])
        XCTAssertFalse(scan.hadPartialFailure)
    }

    // Value: protects=append-only in-place MANIFEST growth while CURRENT stays unchanged triggers a retry and reads
    //   the newly appended table; fails_when=reader checks only CURRENT and misses in-place MANIFEST edits;
    //   no_claim=real Chrome compaction timing (deterministic hook)
    func testCompactionRetryRecoversWhenManifestGrowsInPlaceMidScan() async throws {
        // Arrange
        let root = try makeTempRoot()
        let leveldb = try makeProfileLevelDB(root: root)
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let oldToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 1800)
        let newToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 7200)

        let table1 = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 1, valueType: 1), localStorageValueUTF8(accessToken: oldToken))],
            compression: 0, corruptCRC: false
        )])
        let table2 = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 5, valueType: 1), localStorageValueUTF8(accessToken: newToken))],
            compression: 0, corruptCRC: false
        )])
        try table1.write(to: leveldb.appendingPathComponent("000001.ldb"))
        try table2.write(to: leveldb.appendingPathComponent("000002.ldb"))
        let edit1 = buildVersionEdit(logNumber: 3, newFiles: [(0, 1, UInt64(table1.count))])
        let edit2 = buildVersionEdit(deletedFiles: [(0, 1)], newFiles: [(0, 2, UInt64(table2.count))])
        try writeManifest(in: leveldb, name: "MANIFEST-000001", edits: [edit1])

        var updatedManifest = Data()
        appendLogRecord(edit1, to: &updatedManifest)
        appendLogRecord(edit2, to: &updatedManifest)
        let grownManifest = updatedManifest

        let reader = ChromeLocalStorageReader(
            homes: [],
            extraDataFolders: { [root] },
            onAfterScanBeforeVerify: { dir, attempt in
                guard attempt == 0 else { return }
                try? grownManifest.write(to: dir.appendingPathComponent("MANIFEST-000001"))
            }
        )

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens.map(\.accessToken), [newToken])
        XCTAssertFalse(scan.hadPartialFailure)
    }

    // Value: protects=exhausting all 3 compaction retries marks the profile unreadable instead of returning stale
    //   snapshot data; fails_when=reader returns stale data after 3 concurrent manifest mutations;
    //   no_claim=real Chrome compaction timing (deterministic hook)
    func testExhaustingAllThreeCompactionRetriesMarksProfileUnreadableWithoutReturningStaleData() async throws {
        // Arrange
        let root = try makeTempRoot()
        let leveldb = try makeProfileLevelDB(root: root)
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let token = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)
        let table1 = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 1, valueType: 1), localStorageValueUTF8(accessToken: token))],
            compression: 0, corruptCRC: false
        )])
        try table1.write(to: leveldb.appendingPathComponent("000001.ldb"))
        let baseEdit = buildVersionEdit(logNumber: 2, newFiles: [(0, 1, UInt64(table1.count))])
        try writeManifest(in: leveldb, name: "MANIFEST-000001", edits: [baseEdit])

        var rotationLog = Data()
        appendLogRecord(baseEdit, to: &rotationLog)
        let noopEdit = buildVersionEdit(logNumber: 2)
        var extra = Data()
        appendLogRecord(noopEdit, to: &extra)
        let appendChunk = extra

        let reader = ChromeLocalStorageReader(
            homes: [],
            extraDataFolders: { [root] },
            onAfterScanBeforeVerify: { dir, _ in
                let url = dir.appendingPathComponent("MANIFEST-000001")
                if let existing = try? Data(contentsOf: url) {
                    try? (existing + appendChunk).write(to: url)
                }
            }
        )

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens, [])
        XCTAssertTrue(scan.hadPartialFailure)
    }

    // MARK: 2. Full-Key Multi-Block SSTable Seek (UTF-8 & UTF-16LE)

    // Value: protects=SSTable full-key seek continues across block boundaries when identical user keys span multiple
    //   data blocks; fails_when=reader stops at the first block matching a prefix or misses a newer/tombstone entry
    //   in a neighboring block; no_claim=none beyond protects
    func testFullKeyMultiBlockSeekFindsUTF8RecordAcrossSSTableBlockBoundaries() async throws {
        // Arrange
        let root = try makeTempRoot()
        let leveldb = try makeProfileLevelDB(root: root)
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let olderToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 1800)
        let newerToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 7200)
        let beforeKey = Data("_https://a.example.invalid\u{00}\u{01}k".utf8)
        let afterKey = Data("_https://z.example.invalid\u{00}\u{01}k".utf8)

        // Block 0: unrelated beforeKey with index separator (keyUTF8, seq 99) — valid LevelDB internal-key order
        //   (beforeKey, 1) < (keyUTF8, 99) < (keyUTF8, 20), routing the seek to Block 0 first with zero matches;
        // Block 1: first actual match (keyUTF8, seq 20);
        // Block 2: older Put (keyUTF8, seq 10) + afterKey. Stopping after Block 0 returns [] and fails this test.
        let sstable = buildSSTable(
            blocks: [
                (entries: [(encodeInternalKey(userKey: beforeKey, seq: 1, valueType: 1), Data([0x01]))], compression: 1, corruptCRC: false),
                (entries: [(encodeInternalKey(userKey: keyUTF8, seq: 20, valueType: 1), localStorageValueUTF8(accessToken: newerToken))], compression: 1, corruptCRC: false),
                (entries: [
                    (encodeInternalKey(userKey: keyUTF8, seq: 10, valueType: 1), localStorageValueUTF8(accessToken: olderToken)),
                    (encodeInternalKey(userKey: afterKey, seq: 2, valueType: 1), Data([0x01]))
                ], compression: 1, corruptCRC: false)
            ],
            separators: [encodeInternalKey(userKey: keyUTF8, seq: 99, valueType: 1), nil, nil]
        )
        try sstable.write(to: leveldb.appendingPathComponent("000001.ldb"))
        try writeManifest(in: leveldb, edits: [
            buildVersionEdit(logNumber: 2, newFiles: [(0, 1, UInt64(sstable.count))])
        ])
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens.map(\.accessToken), [newerToken])
        XCTAssertFalse(scan.hadPartialFailure)
    }

    // Value: protects=UTF-16LE (0x00) Local Storage key and value encodings are decoded identically to UTF-8 (0x01);
    //   fails_when=Chromium storing oai-auth:onboard in UTF-16LE returns no token; no_claim=none beyond protects
    func testFullKeyMultiBlockSeekFindsUTF16LERecordAndValueEncoding() async throws {
        // Arrange
        let root = try makeTempRoot()
        let leveldb = try makeProfileLevelDB(root: root)
        let keyUTF16 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[0]
        let token = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)
        let sstable = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF16, seq: 7, valueType: 1), localStorageValueUTF16LE(accessToken: token))],
            compression: 0, corruptCRC: false
        )])
        try sstable.write(to: leveldb.appendingPathComponent("000001.ldb"))
        try writeManifest(in: leveldb, edits: [
            buildVersionEdit(logNumber: 2, newFiles: [(0, 1, UInt64(sstable.count))])
        ])
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens.map(\.accessToken), [token])
    }

    // Value: protects=missing CURRENT with .ldb tables on disk never scans potentially obsolete compacted tables,
    //   and CURRENT path-traversal/oversize values are rejected while transiently empty CURRENT recovers on retry;
    //   fails_when=stale deleted credentials revive when CURRENT is missing or CURRENT escapes leveldb/;
    //   seam=none; no_claim=none beyond protects
    func testMissingCurrentWithTablesAndPathTraversalCurrentRejectWhileEmptyCurrentRetries() async throws {
        // Arrange 1: .ldb on disk without CURRENT -> must NOT scan potentially obsolete table.
        let rootNoCurrent = try makeTempRoot()
        let dbNoCurrent = try makeProfileLevelDB(root: rootNoCurrent)
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let staleToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)
        let table = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 1, valueType: 1), localStorageValueUTF8(accessToken: staleToken))],
            compression: 0, corruptCRC: false
        )])
        try table.write(to: dbNoCurrent.appendingPathComponent("000001.ldb"))
        let noCurrentReader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [rootNoCurrent] })

        // Arrange 2: CURRENT path traversal pointing to a valid manifest outside leveldb/ -> rejected.
        let rootTraversal = try makeTempRoot()
        let dbTraversal = try makeProfileLevelDB(root: rootTraversal)
        try table.write(to: dbTraversal.appendingPathComponent("000001.ldb"))
        var outsideManifest = Data()
        appendLogRecord(buildVersionEdit(logNumber: 2, newFiles: [(0, 1, UInt64(table.count))]), to: &outsideManifest)
        try outsideManifest.write(to: dbTraversal.deletingLastPathComponent().appendingPathComponent("MANIFEST-000001"))
        try Data("../MANIFEST-000001\n".utf8).write(to: dbTraversal.appendingPathComponent("CURRENT"))
        let traversalReader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [rootTraversal] })

        // Arrange 3: CURRENT transiently empty on attempt 0, populated before attempt 1 -> recovers cleanly.
        let rootEmpty = try makeTempRoot()
        let dbEmpty = try makeProfileLevelDB(root: rootEmpty)
        try table.write(to: dbEmpty.appendingPathComponent("000001.ldb"))
        try outsideManifest.write(to: dbEmpty.appendingPathComponent("MANIFEST-000001"))
        try Data().write(to: dbEmpty.appendingPathComponent("CURRENT"))
        let emptyCurrentReader = ChromeLocalStorageReader(
            homes: [],
            extraDataFolders: { [rootEmpty] },
            onAfterScanBeforeVerify: { dir, attempt in
                guard attempt == 0 else { return }
                try? Data("MANIFEST-000001\n".utf8).write(to: dir.appendingPathComponent("CURRENT"))
            }
        )

        // Act
        let noCurrentScan = try await noCurrentReader.tokens(origin: origin, key: storageKey, now: now)
        let traversalScan = try await traversalReader.tokens(origin: origin, key: storageKey, now: now)
        let emptyRetryScan = try await emptyCurrentReader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(noCurrentScan.tokens, [])
        XCTAssertTrue(noCurrentScan.hadPartialFailure)
        XCTAssertEqual(traversalScan.tokens, [])
        XCTAssertTrue(traversalScan.hadPartialFailure)
        XCTAssertEqual(emptyRetryScan.tokens.map(\.accessToken), [staleToken])
        XCTAssertFalse(emptyRetryScan.hadPartialFailure)
    }

    // Value: protects=prefix-compression memory amplification in decodeBlockEntries is bounded by maxDecodedBytes;
    //   fails_when=a small block with many entries sharing a long prefix expands unboundedly and OOMs the app;
    //   seam=none; no_claim=none beyond protects
    func testDecodeBlockEntriesRejectsPrefixCompressionMemoryAmplification() {
        // Arrange: 1 initial 200-byte key + 20 entries sharing 199 bytes (> 4 KiB expanded) under a 1 KiB test cap.
        let baseKey = Data(repeating: 0x61, count: 200)
        var block = Data()
        appendVarint(0, to: &block)
        appendVarint(UInt64(baseKey.count), to: &block)
        appendVarint(1, to: &block)
        block.append(baseKey)
        block.append(0x5A)
        for index in 0..<20 {
            appendVarint(199, to: &block)
            appendVarint(1, to: &block)
            appendVarint(1, to: &block)
            block.append(UInt8(0x61 + (index % 20)))
            block.append(0x5A)
        }
        appendUInt32LE(0, to: &block)
        appendUInt32LE(1, to: &block)

        // Act & Assert
        XCTAssertThrowsError(try ChromeLocalStorageReader.decodeBlockEntries(block, maxDecodedBytes: 1_024)) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .blockTooLarge)
        }
    }

    // Value: protects=LevelDB SSTable block decoding reconstructs prefix-compressed keys (shared > 0) across
    //   consecutive entries and restart points, and rejects shared > previousKey.count with malformedBlock;
    //   fails_when=real Chrome .ldb blocks using prefix compression miss oai-auth:onboard or trap on bad shared length;
    //   why_new=existing SSTable fixtures always wrote shared=0; seam=none; no_claim=none beyond protects
    func testDecodeBlockEntriesReconstructsPrefixCompressedKeysAndRejectsInvalidSharedLength() throws {
        // Arrange: two prefix-compressed keys sharing "_https://platform.openai.com\0\x01" + a restart entry (shared=0).
        let prefix = Data("_https://platform.openai.com\u{00}\u{01}".utf8)
        let firstKey = prefix + Data("a-first".utf8)
        let secondSuffix = Data("oai-auth:onboard".utf8)
        let thirdKey = Data("_https://z.example.invalid\u{00}\u{01}k".utf8)

        var block = Data()
        // Entry 0 (restart): shared=0
        appendVarint(0, to: &block)
        appendVarint(UInt64(firstKey.count), to: &block)
        appendVarint(2, to: &block)
        block.append(firstKey)
        block.append(Data("v1".utf8))
        // Entry 1: shared=prefix.count, nonShared=secondSuffix.count
        appendVarint(UInt64(prefix.count), to: &block)
        appendVarint(UInt64(secondSuffix.count), to: &block)
        appendVarint(2, to: &block)
        block.append(secondSuffix)
        block.append(Data("v2".utf8))
        // Entry 2 (restart): shared=0
        let secondRestartOffset = UInt32(block.count)
        appendVarint(0, to: &block)
        appendVarint(UInt64(thirdKey.count), to: &block)
        appendVarint(2, to: &block)
        block.append(thirdKey)
        block.append(Data("v3".utf8))
        // Restart array [0, secondRestartOffset] + restart count 2
        appendUInt32LE(0, to: &block)
        appendUInt32LE(secondRestartOffset, to: &block)
        appendUInt32LE(2, to: &block)

        // Malformed block whose first entry claims shared=5 while previousKey is empty.
        var badBlock = Data()
        appendVarint(5, to: &badBlock)
        appendVarint(1, to: &badBlock)
        appendVarint(1, to: &badBlock)
        badBlock.append(Data("kv".utf8))
        appendUInt32LE(0, to: &badBlock)
        appendUInt32LE(1, to: &badBlock)

        // Act
        let entries = try ChromeLocalStorageReader.decodeBlockEntries(block)

        // Assert
        XCTAssertEqual(entries.map(\.key), [
            Data("_https://platform.openai.com\u{00}\u{01}a-first".utf8),
            Data("_https://platform.openai.com\u{00}\u{01}oai-auth:onboard".utf8),
            Data("_https://z.example.invalid\u{00}\u{01}k".utf8)
        ])
        XCTAssertEqual(entries.map(\.value), [Data("v1".utf8), Data("v2".utf8), Data("v3".utf8)])
        XCTAssertThrowsError(try ChromeLocalStorageReader.decodeBlockEntries(badBlock)) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .malformedBlock)
        }
    }

    // MARK: 3. Hardened Pure-Swift Snappy Decompressor

    // Value: protects=Snappy decompressor expands overlapping RLE back-references (offset < length) accurately;
    //   fails_when=slice copy corrupts or traps on overlapping RLE runs; no_claim=none beyond protects
    func testSnappyDecompressorHandlesOverlappingRLECopyAndLiterals() throws {
        // Arrange: uncompressed "ABABABABAB" (10 bytes): varint(10), literal "AB" (tag 0x04), copy1 len=8 offset=2 (tag ((8-4)<<2)|1 = 0x11, 0x02)
        let compressed = Data([10, 0x04, 0x41, 0x42, 0x11, 0x02])

        // Act
        let decoded = try ChromeLocalStorageReader.decompressSnappy(compressed)

        // Assert
        XCTAssertEqual(String(data: decoded, encoding: .utf8), "ABABABABAB")
    }

    // Value: protects=Snappy decompressor handles 1-byte and 2-byte extra-length literals (> 60 bytes) and 2-byte /
    //   4-byte copy offsets, while rejecting truncated tags cleanly; fails_when=real >2 KiB Chrome LevelDB blocks with
    //   JWT payloads fail Snappy decompression; why_new=existing Snappy tests only covered <=60B literals and 1-byte
    //   copy offsets; seam=none; no_claim=none beyond protects
    func testSnappyDecompressorHandlesLongLiteralsAndTwoAndFourByteCopyOffsets() throws {
        // Arrange: 70-byte literal (1-byte length) + 300-byte literal (2-byte length) + 12-byte copy2 (offset 300) +
        // 8-byte copy4 (offset 382) = 390 bytes total.
        let part1 = Data("HEADER-70:".utf8) + Data(repeating: 0x41, count: 60) // 70 bytes
        let part2 = Data("PAYLOAD-300:".utf8) + Data(repeating: 0x42, count: 288) // 300 bytes
        let expected = part1 + part2 + part2.prefix(12) + part1.prefix(8) // 390 bytes

        var compressed = Data()
        appendVarint(390, to: &compressed)
        // Literal 70 bytes: shortLength=60 (1 extra byte), encoded=69 (0x45)
        compressed.append(UInt8(60 << 2))
        compressed.append(69)
        compressed.append(part1)
        // Literal 300 bytes: shortLength=61 (2 extra bytes), encoded=299 (0x012B LE)
        compressed.append(UInt8(61 << 2))
        appendUInt16LE(299, to: &compressed)
        compressed.append(part2)
        // Copy2: length=12 -> ((12-1) << 2) | 2 = 46, offset=300 (points to start of part2)
        compressed.append(UInt8(((12 - 1) << 2) | 2))
        appendUInt16LE(300, to: &compressed)
        // Copy4: length=8 -> ((8-1) << 2) | 3 = 31, offset=382 (points to start of part1: 70+300+12 = 382)
        compressed.append(UInt8(((8 - 1) << 2) | 3))
        appendUInt32LE(382, to: &compressed)

        // Truncated 2-byte copy offset (only 1 offset byte available)
        let truncatedCopy2 = Data([10, 0x04, 0x41, 0x42, UInt8(((8 - 1) << 2) | 2), 0x01])

        // Act
        let decoded = try ChromeLocalStorageReader.decompressSnappy(compressed)

        // Assert
        XCTAssertEqual(decoded, expected)
        XCTAssertThrowsError(try ChromeLocalStorageReader.decompressSnappy(truncatedCopy2)) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .malformedSnappy)
        }
    }

    // Value: protects=Snappy decompressor rejects blocks claiming > 4 MiB uncompressed size before allocating;
    //   fails_when=corrupt varint triggers excessive allocation or trap; no_claim=none beyond protects
    func testSnappyDecompressorRejectsBlocksExceedingFourMiBCapWithoutTrapping() {
        // Arrange: declared length 5_000_000 (> 4 MiB)
        var malicious = Data()
        appendVarint(5_000_000, to: &malicious)

        // Act & Assert
        XCTAssertThrowsError(try ChromeLocalStorageReader.decompressSnappy(malicious)) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .blockTooLarge)
        }
    }

    // Value: protects=Snappy decompressor rejects offset == 0 and offset > output.count cleanly without out-of-bounds
    //   trapping; fails_when=malformed copy tag crashes the process; no_claim=none beyond protects
    func testSnappyDecompressorRejectsZeroAndOutOfBoundsCopyOffsetsWithoutTrapping() {
        // Arrange
        let zeroOffset = Data([6, 0x04, 0x41, 0x42, 0x01, 0x00]) // len=4, offset=0
        let oobOffset = Data([6, 0x04, 0x41, 0x42, 0x01, 0x05])  // len=4, offset=5 (> 2)

        // Act & Assert
        XCTAssertThrowsError(try ChromeLocalStorageReader.decompressSnappy(zeroOffset)) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .malformedSnappy)
        }
        XCTAssertThrowsError(try ChromeLocalStorageReader.decompressSnappy(oobOffset)) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .malformedSnappy)
        }
    }

    // Value: protects=a corrupt SSTable block sets hadPartialFailure without crashing or hiding valid tokens in
    //   another Chrome profile; fails_when=one corrupt block aborts the scan of healthy profiles; no_claim=none beyond protects
    func testCorruptSSTableDataBlockSetsHadPartialFailureWithoutCrashingOrHidingOtherProfiles() async throws {
        // Arrange
        let root = try makeTempRoot()
        let corruptDB = try makeProfileLevelDB(root: root, name: "Default")
        let healthyDB = try makeProfileLevelDB(root: root, name: "Profile 1")
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let healthyToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)

        let badTable = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 1, valueType: 1), localStorageValueUTF8(accessToken: "ignored"))],
            compression: 1, corruptCRC: true
        )])
        let olderValidTable = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 1, valueType: 1), localStorageValueUTF8(accessToken: makeFakeJWT(exp: now.timeIntervalSince1970 + 1800)))],
            compression: 0, corruptCRC: false
        )])
        let goodTable = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 1, valueType: 1), localStorageValueUTF8(accessToken: healthyToken))],
            compression: 1, corruptCRC: false
        )])
        try olderValidTable.write(to: corruptDB.appendingPathComponent("000001.ldb"))
        try badTable.write(to: corruptDB.appendingPathComponent("000002.ldb"))
        try writeManifest(in: corruptDB, edits: [
            buildVersionEdit(logNumber: 3, newFiles: [(0, 1, UInt64(olderValidTable.count)), (0, 2, UInt64(badTable.count))])
        ])
        try goodTable.write(to: healthyDB.appendingPathComponent("000001.ldb"))
        try writeManifest(in: healthyDB, edits: [
            buildVersionEdit(logNumber: 2, newFiles: [(0, 1, UInt64(goodTable.count))])
        ])
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert: corrupt profile discards its older candidate (cannot revive superseded sign-in); healthy profile wins.
        XCTAssertEqual(scan.tokens.map(\.accessToken), [healthyToken])
        XCTAssertTrue(scan.hadPartialFailure)
    }

    // MARK: 4. Bounded .log WAL Reader (Multi-Fragment + Truncated Tail + Corruption)

    // Value: protects=WAL reader reassembles FIRST/MIDDLE/LAST fragments spanning multiple 32 KiB blocks;
    //   fails_when=large WriteBatches (> 64 KiB) fail to reassemble or truncate; no_claim=none beyond protects
    func testWALReassemblesMultiFragmentFirstMiddleLastRecordsExceeding64KiB() throws {
        // Arrange: pad batch with a 70 KiB unrelated entry followed by our target key so it spans 3 blocks (FIRST, MIDDLE, LAST).
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let token = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)
        let bigValue = Data(repeating: 0x42, count: 70_000)
        let batch = buildWriteBatch(sequence: 100, ops: [
            (true, Data("_https://big.example.invalid\u{00}\u{01}pad".utf8), bigValue),
            (true, keyUTF8, localStorageValueUTF8(accessToken: token))
        ])
        var log = Data()
        appendLogRecord(batch, to: &log)

        // Act
        let entry = try ChromeLocalStorageReader.scanWALData(log, targets: [keyUTF8])

        // Assert
        XCTAssertEqual(entry?.sequence, 101)
        XCTAssertEqual(entry?.valueType, 1)
        XCTAssertEqual(entry.flatMap { ChromeLocalStorageReader.extractAccessToken(fromLocalStorageValue: $0.value) }, token)
    }

    // Value: protects=WAL reader stops cleanly at a truncated mid-write tail without discarding earlier committed
    //   records, while throwing on mid-file CRC corruption or malformed WriteBatches; fails_when=mid-WAL corruption
    //   silently skips a later Delete tombstone or publishes partial matches from an invalid WriteBatch;
    //   seam=none; no_claim=none beyond protects
    func testWALStopsGracefullyAtTruncatedMidWriteTailWithoutLosingEarlierRecords() throws {
        // Arrange
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let committedToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)
        var log = Data()
        appendLogRecord(buildWriteBatch(sequence: 42, ops: [
            (true, keyUTF8, localStorageValueUTF8(accessToken: committedToken))
        ]), to: &log)
        // Append partial half-written header + garbage bytes simulating Chrome mid-write at EOF.
        log.append(contentsOf: [0xDE, 0xAD, 0xBE, 0xEF, 0x50, 0x00, 0x01, 0xAA, 0xBB])

        // Arrange 2: mid-file bad checksum followed by a valid Delete tombstone -> must throw badChecksum!
        var corruptMidWAL = Data()
        appendLogRecord(buildWriteBatch(sequence: 1, ops: [
            (true, keyUTF8, localStorageValueUTF8(accessToken: committedToken))
        ]), to: &corruptMidWAL)
        let badStart = corruptMidWAL.count
        appendLogRecord(buildWriteBatch(sequence: 2, ops: [(true, Data("k".utf8), Data("v".utf8))]), to: &corruptMidWAL)
        corruptMidWAL[badStart] ^= 0xFF // corrupt CRC in middle record
        appendLogRecord(buildWriteBatch(sequence: 3, ops: [(false, keyUTF8, Data())]), to: &corruptMidWAL)

        // Arrange 3: WriteBatch declaring 2 ops where op 1 matches target and op 2 is missing -> must throw malformedBlock!
        var shortBatch = buildWriteBatch(sequence: 10, ops: [
            (true, keyUTF8, localStorageValueUTF8(accessToken: committedToken))
        ])
        shortBatch[8] = 2 // declaredCount = 2, only 1 op encoded
        var shortBatchWAL = Data()
        appendLogRecord(shortBatch, to: &shortBatchWAL)

        // Act
        let entry = try ChromeLocalStorageReader.scanWALData(log, targets: [keyUTF8])

        // Assert
        XCTAssertEqual(entry?.sequence, 42)
        XCTAssertEqual(entry.flatMap { ChromeLocalStorageReader.extractAccessToken(fromLocalStorageValue: $0.value) }, committedToken)
        XCTAssertThrowsError(try ChromeLocalStorageReader.scanWALData(corruptMidWAL, targets: [keyUTF8])) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .badChecksum)
        }
        XCTAssertThrowsError(try ChromeLocalStorageReader.scanWALData(shortBatchWAL, targets: [keyUTF8])) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .malformedBlock)
        }
        // Control characters in accessToken are rejected before header interpolation.
        let badTokenValue = localStorageValueUTF8(accessToken: "tok\r\nX-Injected: 1")
        XCTAssertNil(ChromeLocalStorageReader.extractAccessToken(fromLocalStorageValue: badTokenValue))

        // Complete final record with bad checksum MUST throw badChecksum (never drop a corrupted final Delete).
        var corruptFinalWAL = Data()
        appendLogRecord(buildWriteBatch(sequence: 1, ops: [
            (true, keyUTF8, localStorageValueUTF8(accessToken: committedToken))
        ]), to: &corruptFinalWAL)
        let finalStart = corruptFinalWAL.count
        appendLogRecord(buildWriteBatch(sequence: 2, ops: [(false, keyUTF8, Data())]), to: &corruptFinalWAL)
        corruptFinalWAL[finalStart] ^= 0xFF
        XCTAssertThrowsError(try ChromeLocalStorageReader.scanWALData(corruptFinalWAL, targets: [keyUTF8])) { error in
            XCTAssertEqual(error as? ChromeLocalStorageReader.DecodeError, .badChecksum)
        }
    }

    // Value: protects=0-byte MANIFEST, missing prevLogNumber WAL, and inaccessible isolated directories fail closed
    //   (retrying/failing rather than accepting stale data or stalling isolated sign-in); fails_when=empty MANIFEST or
    //   missing prevLog skips a Delete tombstone or unreadable isolated dir returns nil stamp; seam=none; no_claim=none
    func testEmptyManifestMissingPrevLogAndBlockedIsolatedStampFailClosed() async throws {
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let staleToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)
        let table = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 1, valueType: 1), localStorageValueUTF8(accessToken: staleToken))],
            compression: 0, corruptCRC: false
        )])

        // 1. 0-byte MANIFEST must fail profile read (never accept empty liveTableNumbers/logNumber=0).
        let rootEmptyManifest = try makeTempRoot()
        let dbEmptyManifest = try makeProfileLevelDB(root: rootEmptyManifest)
        try Data().write(to: dbEmptyManifest.appendingPathComponent("MANIFEST-000001"))
        try Data("MANIFEST-000001\n".utf8).write(to: dbEmptyManifest.appendingPathComponent("CURRENT"))
        var obsoleteLog = Data()
        appendLogRecord(buildWriteBatch(sequence: 1, ops: [(true, keyUTF8, localStorageValueUTF8(accessToken: staleToken))]), to: &obsoleteLog)
        try obsoleteLog.write(to: dbEmptyManifest.appendingPathComponent("000001.log"))
        let emptyManifestScan = try await ChromeLocalStorageReader(homes: [], extraDataFolders: { [rootEmptyManifest] })
            .tokens(origin: origin, key: storageKey, now: now)
        XCTAssertEqual(emptyManifestScan.tokens, [])
        XCTAssertTrue(emptyManifestScan.hadPartialFailure)

        // 2. Nonzero prevLogNumber missing from directory triggers retry and fails profile read instead of returning table token.
        let rootMissingPrev = try makeTempRoot()
        let dbMissingPrev = try makeProfileLevelDB(root: rootMissingPrev)
        try table.write(to: dbMissingPrev.appendingPathComponent("000005.ldb"))
        try writeManifest(in: dbMissingPrev, edits: [
            buildVersionEdit(logNumber: 10, prevLogNumber: 8, newFiles: [(0, 5, UInt64(table.count))])
        ])
        let missingPrevScan = try await ChromeLocalStorageReader(homes: [], extraDataFolders: { [rootMissingPrev] })
            .tokens(origin: origin, key: storageKey, now: now)
        XCTAssertEqual(missingPrevScan.tokens, [])
        XCTAssertTrue(missingPrevScan.hadPartialFailure)

        // 3. Inaccessible isolated directory returns non-nil stamp ("blocked"/"unreadable") so watcher surfaces EPERM immediately.
        let blockedDir = try makeTempRoot()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: blockedDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: blockedDir.path) }
        let blockedStamp = ChromeLocalStorageReader(homes: []).stamp(in: blockedDir)
        XCTAssertNotNil(blockedStamp)
    }

    // MARK: 5. Per-Profile Sequence Numbers, Tombstones, Redaction & JWT Filtering

    // Value: protects=sequence numbers and Delete tombstones are resolved strictly within each profile and never
    //   cross-contaminate another profile; fails_when=a sign-out tombstone in Profile 1 hides Profile 2's active sign-in;
    //   no_claim=none beyond protects
    func testPerProfileSequenceNumbersAndDeleteTombstoneAreIsolatedPerProfile() async throws {
        // Arrange
        let root = try makeTempRoot()
        let db1 = try makeProfileLevelDB(root: root, name: "Default")
        let db2 = try makeProfileLevelDB(root: root, name: "Profile 1")
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let signedOutToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 7200)
        let activeToken = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)

        // Default: Put seq 10 in .ldb, then Delete tombstone seq 500 in .log -> signed out!
        let table1 = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 10, valueType: 1), localStorageValueUTF8(accessToken: signedOutToken))],
            compression: 0, corruptCRC: false
        )])
        try table1.write(to: db1.appendingPathComponent("000001.ldb"))
        try writeManifest(in: db1, edits: [
            buildVersionEdit(logNumber: 2, newFiles: [(0, 1, UInt64(table1.count))])
        ])
        var log1 = Data()
        appendLogRecord(buildWriteBatch(sequence: 500, ops: [(false, keyUTF8, Data())]), to: &log1)
        try log1.write(to: db1.appendingPathComponent("000002.log"))

        // Profile 1: lower sequence Put seq 5 in .ldb -> still signed in!
        let table2 = buildSSTable(blocks: [(
            entries: [(encodeInternalKey(userKey: keyUTF8, seq: 5, valueType: 1), localStorageValueUTF8(accessToken: activeToken))],
            compression: 0, corruptCRC: false
        )])
        try table2.write(to: db2.appendingPathComponent("000001.ldb"))
        try writeManifest(in: db2, edits: [
            buildVersionEdit(logNumber: 2, newFiles: [(0, 1, UInt64(table2.count))])
        ])
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens.map(\.accessToken), [activeToken])
        XCTAssertEqual(scan.tokens.map(\.profileName), ["Profile 1"])
    }

    // Value: protects=expired JWTs (exp <= now) increment expiredCount and are skipped while valid tokens redact
    //   themselves and never expose refreshToken; fails_when=expired JWTs are sent to onboarding/login or tokens print
    //   in description; no_claim=none beyond protects
    func testExtractsOnlyAccessTokenIgnoringRefreshTokenAndSkipsExpiredJWT() async throws {
        // Arrange
        let root = try makeTempRoot()
        let dbExpired = try makeProfileLevelDB(root: root, name: "Default")
        let dbValid = try makeProfileLevelDB(root: root, name: "Profile 1")
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let expiredJWT = makeFakeJWT(exp: now.timeIntervalSince1970 - 60)
        let validJWT = makeFakeJWT(exp: now.timeIntervalSince1970 + 3600)

        var log1 = Data()
        appendLogRecord(buildWriteBatch(sequence: 1, ops: [(true, keyUTF8, localStorageValueUTF8(accessToken: expiredJWT, refreshToken: "rt_secret"))]), to: &log1)
        try log1.write(to: dbExpired.appendingPathComponent("000001.log"))

        var log2 = Data()
        appendLogRecord(buildWriteBatch(sequence: 1, ops: [(true, keyUTF8, localStorageValueUTF8(accessToken: validJWT, refreshToken: "rt_secret"))]), to: &log2)
        try log2.write(to: dbValid.appendingPathComponent("000001.log"))

        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.expiredCount, 1)
        XCTAssertEqual(scan.tokens.count, 1)
        XCTAssertEqual(scan.tokens[0].accessToken, validJWT)
        XCTAssertEqual("\(scan.tokens[0])", "OpenAIChromeToken(<redacted>)")
        XCTAssertEqual(String(reflecting: scan.tokens[0]), "OpenAIChromeToken(<redacted>)")
    }

    // Value: protects=opaque tokens, JWTs missing exp, and malformed JWT payloads are passed through with expiresAt == nil
    //   so onboarding/login validates them authoritatively; fails_when=future opaque OpenAI tokens get silently dropped;
    //   no_claim=none beyond protects
    func testPassesThroughOpaqueMissingExpAndMalformedJWTTokensForServerValidation() async throws {
        // Arrange
        let root = try makeTempRoot()
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let opaqueToken = "opaque_fake_token_no_dots"
        let missingExpJWT = makeFakeJWT(exp: nil)
        let malformedJWT = "hdr.%%%not-base64%%%.sig"

        for (profile, tok) in [("Default", opaqueToken), ("Profile 1", missingExpJWT), ("Profile 2", malformedJWT)] {
            let db = try makeProfileLevelDB(root: root, name: profile)
            var log = Data()
            appendLogRecord(buildWriteBatch(sequence: 1, ops: [(true, keyUTF8, localStorageValueUTF8(accessToken: tok))]), to: &log)
            try log.write(to: db.appendingPathComponent("000001.log"))
        }
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.expiredCount, 0)
        XCTAssertEqual(scan.tokens.map(\.accessToken), [opaqueToken, missingExpJWT, malformedJWT])
        XCTAssertTrue(scan.tokens.allSatisfy { $0.expiresAt == nil })
    }

    // Value: protects=multi-profile token ordering deterministically prefers later JWT expiry first (nil exp last),
    //   breaking ties by profile order (Default before Profile 1 before Profile 2); fails_when=nondeterministic
    //   profile ordering chooses an older token over a fresher one; no_claim=none beyond protects
    func testMultiProfileTokenOrderingPrefersLaterJWTExpiryThenProfileOrder() async throws {
        // Arrange
        let root = try makeTempRoot()
        let keyUTF8 = ChromeLocalStorageReader.targetKeys(origin: origin, key: storageKey)[1]
        let older = makeFakeJWT(exp: now.timeIntervalSince1970 + 1000)
        let newer = makeFakeJWT(exp: now.timeIntervalSince1970 + 9000)
        let opaque = "opaque_fake_last"

        for (profile, tok) in [("Default", older), ("Profile 1", opaque), ("Profile 2", newer)] {
            let db = try makeProfileLevelDB(root: root, name: profile)
            var log = Data()
            appendLogRecord(buildWriteBatch(sequence: 1, ops: [(true, keyUTF8, localStorageValueUTF8(accessToken: tok))]), to: &log)
            try log.write(to: db.appendingPathComponent("000001.log"))
        }
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens.map(\.accessToken), [newer, older, opaque])
    }

    // MARK: 6. Empty-Store Stamp & macOS EPERM Handling

    // Value: protects=a readable profile with zero LevelDB files emits a non-nil "empty:<count>" stamp that changes
    //   as soon as Chrome writes its first LevelDB file, while zero readable profiles returns nil;
    //   fails_when=first-time Add Account refuses to watch for sign-in because stamp() returned nil;
    //   no_claim=ProviderModel polling cadence (stamp contract only)
    func testEmptyReadableProfileProducesExplicitNonNilStampThatChangesOnFirstWrite() throws {
        // Arrange
        let root = try makeTempRoot()
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act 1: no profile folder exists yet -> nil
        let beforeProfile = reader.stamp()

        // Act 2: empty readable Default profile exists with zero LevelDB files -> "empty:1"
        let leveldb = try makeProfileLevelDB(root: root, name: "Default")
        let emptyStamp = reader.stamp()

        // Act 3: Chrome writes its first .log file -> SHA-256 stamp distinct from emptyStamp
        try Data("hello".utf8).write(to: leveldb.appendingPathComponent("000001.log"))
        let afterWriteStamp = reader.stamp()

        // Assert
        XCTAssertNil(beforeProfile)
        XCTAssertEqual(emptyStamp, "empty:1")
        XCTAssertNotNil(afterWriteStamp)
        XCTAssertNotEqual(afterWriteStamp, emptyStamp)
    }

    // Value: protects=macOS 27 EPERM on Chrome data folders maps to ChromeStoreError.dataBlocked using the shared
    //   ChromeCookieReader access check; fails_when=blocked Chrome folder silently reports "no sign-in";
    //   no_claim=real macOS 27 TCC dialog (access closure seam)
    func testBlockedChromeDataAccessThrowsChromeStoreErrorDataBlocked() async throws {
        // Arrange
        let root = try makeTempRoot()
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] }, access: { .blocked })

        // Act & Assert
        do {
            _ = try await reader.tokens(origin: origin, key: storageKey, now: now)
            XCTFail("Expected ChromeStoreError.dataBlocked")
        } catch let error as ChromeStoreError {
            XCTAssertEqual(error, .dataBlocked)
        }
    }

    // Value: protects=an unreadable/non-traversable Local Storage directory inside a visible profile reports
    //   hadPartialFailure=true instead of collapsing into a clean miss via FileManager.fileExists;
    //   fails_when=chmod 000 on Local Storage silently returns empty tokens with hadPartialFailure=false;
    //   seam=none; no_claim=real macOS TCC denial on parent root
    func testNonTraversableLocalStorageDirectoryReportsPartialFailure() async throws {
        // Arrange
        let root = try makeTempRoot()
        let leveldb = try makeProfileLevelDB(root: root, name: "Default")
        let localStorageDir = leveldb.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: localStorageDir.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: localStorageDir.path) }
        let reader = ChromeLocalStorageReader(homes: [], extraDataFolders: { [root] })

        // Act
        let scan = try await reader.tokens(origin: origin, key: storageKey, now: now)

        // Assert
        XCTAssertEqual(scan.tokens, [])
        XCTAssertTrue(scan.hadPartialFailure)
    }
}
