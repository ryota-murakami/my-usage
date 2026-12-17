import LocalAuthentication
import SQLite3
import XCTest
@testable import MyUsage

/// Covers MyUsage's own reader of Chrome's cookie store, mostly through CodeRabbit's store over it.
///
/// Every test builds databases of Chrome's shape in a temporary folder, encrypts values with a fake Safe Storage
/// password and gives the reader a fake Keychain, so no test reads the real Chrome or the real Keychain.
final class ChromeCookieReaderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)
    private let password = "fake-safe-storage-password"

    /// When a cookie written now ends: CodeRabbit's 72 hours.
    private var inThreeDays: Date { now.addingTimeInterval(72 * 3600) }

    /// CodeRabbit's store over a fake Chrome.
    private func codeRabbitStore(_ chrome: FakeChrome) -> ChromeCookieStore {
        ChromeCookieStore(reader: chrome.reader())
    }

    // MARK: Decrypting a value

    // Value: protects=a sign-in Chrome wrote into a database of version 24 is found, its host hash checked and
    //   dropped; fails_when=the 32-byte prefix is kept or not checked; why_new=MyUsage decrypts Chrome's values
    //   itself instead of SweetCookieKit; seam=ChromeCookieReader over a fake Chrome; no_claim=a real Chrome's file
    func testASignInInADatabaseOfVersion24IsFoundWithoutItsHostHash() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.database("Default", version: 24)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session-v24",
                             expires: inThreeDays, encryptedWith: password)

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(sessions, [SessionCredential(value: "fake-session-v24", expires: inThreeDays)])
    }

    // Value: protects=a sign-in in an older database, whose values have no host hash, is found whole;
    //   fails_when=32 bytes are cut from every value whatever the version; why_new=own decryption;
    //   seam=ChromeCookieReader over a fake Chrome; no_claim=which Chrome versions still write version 23
    func testASignInInAnOlderDatabaseIsFoundWhole() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.database("Default", version: 23)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session-v23",
                             expires: inThreeDays, encryptedWith: password)

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(sessions, [SessionCredential(value: "fake-session-v23", expires: inThreeDays)])
    }

    // Value: protects=a cookie Chrome keeps in the clear is used as it is, without a Keychain read;
    //   fails_when=the plain value is ignored or the key is read for it; why_new=own reader;
    //   seam=ChromeCookieReader over a fake Chrome; no_claim=when Chrome writes plain values
    func testAPlainValueIsUsedAsItIsWithoutReadingTheKey() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-plain-session",
                             expires: inThreeDays, encryptedWith: nil)

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(sessions, [SessionCredential(value: "fake-plain-session", expires: inThreeDays)])
        XCTAssertEqual(chrome.keychain.requests, [])
    }

    // Value: protects=the key, salt, rounds, cipher, IV and host hash are Chrome's, as two independent tools
    //   compute them (Python's hashlib for the key, OpenSSL for the cipher text); fails_when=a parameter of the
    //   scheme drifts in the reader and in the fake together; why_new=own decryption; seam=none;
    //   no_claim=a value a real Chrome wrote
    func testTheKeyAndTheDecryptionMatchWhatPythonAndOpenSSLComputeForChromesScheme() throws {
        // Arrange
        let cipherText = Self.bytes(fromHex: """
            c76699e938db4e4e7237f6f646f75d4fe21df7ca7a2a099316f1d1368e9e79bd\
            a7167fc32bb34027f210ea6b83c9fc83c6f97c16d9ff09938778060f5bd5ae0c
            """)

        // Act
        let key = try XCTUnwrap(ChromeCookieReader.derivedKey(password: "fake-chrome-safe-storage-password"))
        let value = ChromeCookieReader.decrypt(Data("v10".utf8) + cipherText, key: key, hostKey: ".app.coderabbit.ai",
                                               databaseVersion: 24)

        // Assert
        XCTAssertEqual(Self.hex(key), "cb4e6f17dfdd31e76da26025494929ba")
        XCTAssertEqual(value, "fake-cr-session-value")
    }

    // Value: protects=a value whose host hash names another host is not used; fails_when=the hash is dropped
    //   without being compared; why_new=own decryption; seam=none; no_claim=how Chrome itself reacts
    func testAValueWhoseHostHashNamesAnotherHostIsNotUsed() throws {
        // Arrange
        let key = try XCTUnwrap(ChromeCookieReader.derivedKey(password: "fake-chrome-safe-storage-password"))
        let cipherText = Self.bytes(fromHex: """
            c76699e938db4e4e7237f6f646f75d4fe21df7ca7a2a099316f1d1368e9e79bd\
            a7167fc32bb34027f210ea6b83c9fc83c6f97c16d9ff09938778060f5bd5ae0c
            """)

        // Act: the hash was made for ".app.coderabbit.ai", the domain cookie's host_key.
        let value = ChromeCookieReader.decrypt(Data("v10".utf8) + cipherText, key: key, hostKey: "app.coderabbit.ai",
                                               databaseVersion: 24)

        // Assert
        XCTAssertNil(value)
    }

    // MARK: Which rows count

    // Value: protects=only rows of the exact host count, with or without Chrome's leading dot, and another host's
    //   encrypted rows read no key; fails_when=a suffix or substring match lets a lookalike host in, or rows of
    //   other hosts read the Keychain; why_new=own query; seam=ChromeCookieReader.read over a fake Chrome;
    //   no_claim=Chrome's own matching
    func testOnlyRowsOfTheExactHostCountAndOtherHostsReadNoKey() throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-exact-host",
                             expires: inThreeDays, encryptedWith: nil)
        try chrome.setCookie(hostKey: ".app.coderabbit.ai", name: "cr-session", value: "fake-exact-domain",
                             expires: inThreeDays, encryptedWith: nil)
        for host in [".coderabbit.ai", "evil-app.coderabbit.ai", "app.coderabbit.ai.example.com", "example.com"] {
            try chrome.setCookie(hostKey: host, name: "cr-session", value: "fake-other-host", expires: inThreeDays,
                                 encryptedWith: password)
        }
        let reader = chrome.reader()

        // Act
        let read = try reader.read(reader.profiles(), hosts: ["app.coderabbit.ai"], now: now)

        // Assert
        XCTAssertEqual(read.profiles.flatMap(\.cookies).compactMap(\.value).sorted(),
                       ["fake-exact-domain", "fake-exact-host"])
        XCTAssertEqual(chrome.keychain.requests, [])
    }

    // Value: protects=a cookie without an expiry stays and one whose expiry has passed is dropped, as SweetCookieKit
    //   judged them; fails_when=Chrome's zero is read as 1601 and drops the cookie, or a passed one is kept;
    //   why_new=own expiry rule; seam=ChromeCookieReader over a fake Chrome; no_claim=Chrome's own clean-up
    func testACookieWithoutAnExpiryStaysAndOneWhoseExpiryHasPassedIsDropped() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-live", path: "/",
                             expires: inThreeDays, encryptedWith: password)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-no-expiry", path: "/a",
                             expires: nil, encryptedWith: password)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-expired", path: "/b",
                             expires: now.addingTimeInterval(-60), encryptedWith: password)

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(sessions, [SessionCredential(value: "fake-live", expires: inThreeDays),
                                  SessionCredential(value: "fake-no-expiry", expires: nil)])
    }

    // Value: protects=Chrome's expires_utc is read as microseconds since 1601, and zero or a moment before 1970 as
    //   no expiry; fails_when=the epoch or the unit is wrong; why_new=own expiry rule; seam=none;
    //   no_claim=dates Chrome writes for session cookies today
    func testChromesExpiryIsMicrosecondsSince1601AndZeroIsNone() {
        // Arrange
        let times: [Int64] = [13_440_732_800_000_000, 0, -1, 11_644_473_600_000_000]

        // Act
        let dates = times.map { ChromeCookieReader.expiry(chromeTime: $0) }

        // Assert
        XCTAssertEqual(dates, [Date(timeIntervalSince1970: 1_796_259_200), nil, nil, nil])
    }

    // MARK: Which profiles are read

    // Value: protects=profiles are found by SweetCookieKit's rules: Default, Profile … and user-… folders in name
    //   order, Network/Cookies before Cookies, other folders and missing databases left out; fails_when=a profile
    //   or the newer Network/Cookies place is missed, or System Profile is read; why_new=own profile search;
    //   seam=ChromeCookieReader.profiles over a fake data folder; no_claim=every Chrome's folder names
    func testProfilesAreDefaultProfileAndUserFoldersInNameOrderWithNetworkCookiesFirst() throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.database("Profile 2")
        try chrome.database("Profile 2", network: true)
        try chrome.database("user-fake")
        try chrome.database("Profile 10")
        try chrome.database("Default")
        try chrome.database("System Profile")
        try chrome.database("Guest Profile")
        try FileManager.default.createDirectory(at: chrome.dataFolder.appendingPathComponent("Profile 3"),
                                                withIntermediateDirectories: true)
        try Data("fake".utf8).write(to: chrome.dataFolder.appendingPathComponent("Profile 4"))

        // Act
        let profiles = chrome.reader().profiles()

        // Assert
        XCTAssertEqual(profiles.map { $0.folder.lastPathComponent + $0.database.path.dropFirst($0.folder.path.count) },
                       ["Default/Cookies", "Profile 10/Cookies", "Profile 2/Network/Cookies", "Profile 2/Cookies",
                        "user-fake/Cookies"])
    }

    // Value: protects=every profile's sign-in is read, also from Network/Cookies, newest first; fails_when=only
    //   the first profile or only Cookies is read; why_new=own reader; seam=ChromeCookieStore over a fake Chrome;
    //   no_claim=which place a real Chrome uses
    func testEveryProfileIsReadAlsoOneWhoseDatabaseIsNetworkCookies() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(profile: "Default", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-default", expires: inThreeDays.addingTimeInterval(-3600),
                             encryptedWith: password)
        try chrome.setCookie(profile: "Profile 1", network: true, hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-profile-1", expires: inThreeDays, encryptedWith: password)
        try chrome.setCookie(profile: "Profile 2", network: true, hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-profile-2-network", expires: inThreeDays.addingTimeInterval(-7200),
                             encryptedWith: password)
        try chrome.setCookie(profile: "Profile 2", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-profile-2", expires: inThreeDays.addingTimeInterval(-10800),
                             encryptedWith: password)

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(sessions.map(\.value), ["fake-profile-1", "fake-default", "fake-profile-2-network",
                                               "fake-profile-2"])
    }

    // MARK: The copy

    // Value: protects=a sign-in Chrome wrote to its write-ahead log and not yet to the main file is found;
    //   fails_when=only the main file is copied; why_new=own copy of the locked database; seam=a fake Chrome
    //   whose writer keeps the log open; no_claim=Chrome's own checkpoint timing
    func testASignInThatIsStillOnlyInTheWriteAheadLogIsFound() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        let writer = try chrome.writeAheadLogWriter()
        defer { sqlite3_close(writer) }
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session-in-log",
                             expires: inThreeDays, encryptedWith: password, connection: writer)

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(sessions, [SessionCredential(value: "fake-session-in-log", expires: inThreeDays)])
    }

    // Value: protects=a read changes none of Chrome's files, also while Chrome keeps a write-ahead log;
    //   fails_when=the reader opens Chrome's own database instead of its copy; why_new=own copy;
    //   seam=a fake Chrome; no_claim=file locks of a running Chrome
    func testAReadLeavesChromesDatabaseAndItsLogAsTheyWere() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        let writer = try chrome.writeAheadLogWriter()
        defer { sqlite3_close(writer) }
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session",
                             expires: inThreeDays, encryptedWith: password, connection: writer)
        let folder = chrome.dataFolder.appendingPathComponent("Default")
        let database = folder.appendingPathComponent("Cookies")
        let before = [try Data(contentsOf: database), try Data(contentsOf: URL(fileURLWithPath: database.path + "-wal"))]
        let filesBefore = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()

        // Act
        _ = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        let after = [try Data(contentsOf: database), try Data(contentsOf: URL(fileURLWithPath: database.path + "-wal"))]
        XCTAssertEqual(after, before)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted(), filesBefore)
    }

    // Value: protects=the copy of Chrome's database sits in a folder only the owner can open and is gone after
    //   the read; fails_when=the copy is left behind or readable by other users; why_new=own copy;
    //   seam=the reader's temporary directory and the fake Keychain, which runs while the copy exists;
    //   no_claim=what macOS does with the temporary directory
    func testTheCopyIsInAFolderOnlyTheOwnerCanOpenAndIsGoneAfterTheRead() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session",
                             expires: inThreeDays, encryptedWith: password)
        let copies = chrome.copies
        let seen = SeenCopies()
        chrome.keychain.whileAnswering { _ in seen.record(in: copies) }

        // Act
        _ = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(seen.folders.map { $0.name.hasPrefix("myusage-chrome-cookies-") }, [true])
        XCTAssertEqual(seen.folders.map(\.permissions), [0o700])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copies.path), [])
    }

    // MARK: The key of each read

    // Value: protects=after Chrome's Safe Storage password was reset, the same reader finds the session Chrome
    //   wrote with the new password, without a relaunch; fails_when=the key of an earlier read is kept, as
    //   SweetCookieKit kept it for the life of the process; why_new=issue #6; seam=one ChromeCookieStore over a
    //   fake Chrome whose Safe Storage item gets a new password; no_claim=how Chrome resets the item
    func testASignInIsFoundAgainAfterChromesSafeStoragePasswordWasReset() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: "fake-password-before-reset")
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session-before-reset",
                             expires: inThreeDays, encryptedWith: "fake-password-before-reset")
        let store = codeRabbitStore(chrome)
        let before = try await store.sessions(interactive: false, now: now)
        chrome.keychain.setPassword("fake-password-after-reset")
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session-after-reset",
                             expires: inThreeDays, encryptedWith: "fake-password-after-reset")

        // Act
        let after = try await store.sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(before.map(\.value), ["fake-session-before-reset"])
        XCTAssertEqual(after.map(\.value), ["fake-session-after-reset"])
    }

    // Value: protects=a sign-in Chrome holds that the key decrypts in none of its copies ends as chrome:decrypt,
    //   not as "no sign-in" or "sign-in ended"; fails_when=rows that do not decrypt are skipped in silence;
    //   why_new=issue #6; seam=ChromeCookieStore over a fake Chrome; no_claim=why a real key differs
    func testASignInNoneOfWhoseCopiesDecryptsIsChromeDecryptAndNotAMissingSignIn() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: "fake-password-of-today")
        try chrome.setCookie(profile: "Default", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-session", expires: inThreeDays, encryptedWith: "fake-password-of-yesterday")
        try chrome.setCookie(profile: "Profile 1", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-session", expires: inThreeDays, encryptedWith: "fake-password-of-yesterday")
        var thrown: Error?

        // Act
        do { _ = try await codeRabbitStore(chrome).sessions(interactive: false, now: now) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .unreadable(code: "chrome:decrypt"))
    }

    // Value: protects=encrypted cookies while Chrome has no Safe Storage item end as chrome:decrypt, not as a
    //   permission the owner could grant; fails_when=the missing item is reported as permission_needed, whose
    //   press shows no prompt; why_new=own key read, decided for issue #6; seam=the fake Keychain without the item;
    //   no_claim=when Chrome makes its item again
    func testEncryptedCookiesWhileChromeHasNoSafeStorageItemAreChromeDecrypt() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: nil)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session",
                             expires: inThreeDays, encryptedWith: "fake-password-of-a-deleted-item")
        var thrown: Error?

        // Act
        do { _ = try await codeRabbitStore(chrome).sessions(interactive: false, now: now) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .unreadable(code: "chrome:decrypt"))
    }

    // Value: protects=a profile whose sign-in does not decrypt does not hide the session in another profile;
    //   fails_when=one undecryptable cookie ends the read as chrome:decrypt; why_new=new chrome:decrypt rule;
    //   seam=ChromeCookieStore over a fake Chrome; no_claim=real profiles
    func testAProfileWhoseSignInDoesNotDecryptDoesNotHideTheSessionInAnother() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(profile: "Default", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-old-session", expires: inThreeDays, encryptedWith: "fake-older-password")
        try chrome.setCookie(profile: "Profile 1", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-session", expires: inThreeDays, encryptedWith: password)

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(sessions, [SessionCredential(value: "fake-session", expires: inThreeDays)])
    }

    // Value: protects=a profile whose database cannot be read does not hide the session in another profile;
    //   fails_when=the first broken file ends the read; why_new=own reader; seam=ChromeCookieStore over a fake
    //   Chrome with a broken file; no_claim=which disk errors happen
    func testAProfileWhoseDatabaseCannotBeReadDoesNotHideTheSessionInAnother() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.breakDatabase("Default")
        try chrome.setCookie(profile: "Profile 1", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-session", expires: inThreeDays, encryptedWith: password)

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(sessions, [SessionCredential(value: "fake-session", expires: inThreeDays)])
    }

    // Value: protects=a Chrome whose every profile is broken reports chrome:load_failed and not a missing
    //   sign-in; fails_when=an empty list comes back; why_new=own reader; seam=ChromeCookieStore over a fake
    //   Chrome with broken files; no_claim=which disk errors happen
    func testAChromeWhoseEveryDatabaseIsBrokenIsChromeLoadFailed() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.breakDatabase("Default")
        try chrome.breakDatabase("Profile 1")
        var thrown: Error?

        // Act
        do { _ = try await codeRabbitStore(chrome).sessions(interactive: false, now: now) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .unreadable(code: "chrome:load_failed"))
    }

    // MARK: When the prompt may appear

    // Value: protects=a read that is not a press reads the key with the prompt forbidden, and only once for all
    //   profiles; fails_when=a background read can raise the macOS prompt; why_new=own Keychain read;
    //   seam=the fake Keychain; no_claim=the real login keychain
    func testAReadThatIsNotAPressReadsTheKeyOnceWithThePromptForbidden() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(profile: "Default", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-session-one", expires: inThreeDays, encryptedWith: password)
        try chrome.setCookie(profile: "Profile 1", hostKey: "app.coderabbit.ai", name: "cr-session",
                             value: "fake-session-two", expires: inThreeDays, encryptedWith: password)

        // Act
        _ = try await codeRabbitStore(chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(chrome.keychain.requests, [false])
    }

    // Value: protects=a press asks for the key with the prompt allowed before it reads any row, and then reads
    //   the rows with it forbidden (session rule 1); fails_when=the prompt comes during the row read, or the rows
    //   are read with the prompt allowed; why_new=own reader; seam=the fake Keychain; no_claim=the real prompt
    func testAPressAsksWithThePromptAllowedBeforeItReadsTheRows() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session",
                             expires: inThreeDays, encryptedWith: password)
        let copies = chrome.copies
        let seen = SeenCopies()
        chrome.keychain.whileAnswering { interactive in if interactive { seen.record(in: copies) } }

        // Act
        _ = try await codeRabbitStore(chrome).sessions(interactive: true, now: now)

        // Assert
        XCTAssertEqual(chrome.keychain.requests, [true, false])
        XCTAssertEqual(seen.folders.count, 0)
    }

    // Value: protects=a key macOS keeps from a read without a prompt reads as permission needed;
    //   fails_when=it ends as no sign-in or as unexpected; why_new=own Keychain read; seam=the fake Keychain;
    //   no_claim=which status a real refusal returns
    func testAKeyMacOSWouldHaveToAskForIsPermissionNeeded() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        chrome.keychain.answerSilentRead(with: errSecInteractionNotAllowed)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session",
                             expires: inThreeDays, encryptedWith: password)
        var thrown: Error?

        // Act
        do { _ = try await codeRabbitStore(chrome).sessions(interactive: false, now: now) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .permissionNeeded)
    }

    // Value: protects=a press whose prompt the owner denies reads as permission needed and reads no row;
    //   fails_when=the denial is ignored or ends as no sign-in; why_new=own Keychain read; seam=the fake Keychain;
    //   no_claim=which status a real denial returns
    func testAPressWhosePromptIsDeniedIsPermissionNeeded() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        chrome.keychain.answerPrompt(with: errSecUserCanceled)
        try chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-session",
                             expires: inThreeDays, encryptedWith: password)
        var thrown: Error?

        // Act
        do { _ = try await codeRabbitStore(chrome).sessions(interactive: true, now: now) } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? ChromeStoreError, .permissionNeeded)
        XCTAssertEqual(chrome.keychain.requests, [true])
    }

    // Value: protects=the silent query forbids the prompt in both ways the file-based keychain needs, and the
    //   press's query allows it; fails_when=a background read could raise the prompt; why_new=own Keychain read,
    //   as SweetCookieKit's; seam=none; no_claim=how securityd treats the keys
    func testTheSilentQueryForbidsThePromptAndThePressQueryAllowsIt() {
        // Act
        let silent = ChromeCookieReader.safeStorageQuery(allowInteraction: false)
        let press = ChromeCookieReader.safeStorageQuery(allowInteraction: true)

        // Assert
        XCTAssertEqual(silent[kSecAttrService as String] as? String, "Chrome Safe Storage")
        XCTAssertEqual(silent[kSecAttrAccount as String] as? String, "Chrome")
        XCTAssertEqual((silent[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed, true)
        XCTAssertEqual(silent["u_AuthUI"] as? String, "u_AuthUIF")
        XCTAssertNil(press[kSecUseAuthenticationContext as String])
        XCTAssertNil(press["u_AuthUI"])
    }

    // Value: protects=the prompt is asked for on the reader's own queue, so no thread of the concurrency pool
    //   waits while it is open; fails_when=the read runs on the session actor's thread; why_new=issue #8;
    //   seam=the fake Keychain records its queue; no_claim=the real dialog's timing
    func testThePromptIsAskedForOnTheReadersOwnQueueAndNotOnTheConcurrencyPool() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)

        // Act
        _ = try await codeRabbitStore(chrome).sessions(interactive: true, now: now)

        // Assert
        XCTAssertEqual(chrome.keychain.queueLabels, ["io.laststance.MyUsage.chrome-cookies"])
    }

    // Value: protects=a profile that appears while the prompt is open is read at that press; fails_when=the
    //   press reads the profiles it found before the prompt; why_new=issue #8; seam=the fake Keychain lets the
    //   profile appear while it answers; no_claim=how long a real owner takes
    func testAProfileThatAppearsWhileThePromptIsOpenIsReadAtThatPress() async throws {
        // Arrange
        let chrome = try makeFakeChrome(password: password)
        let expires = inThreeDays
        let password = self.password
        chrome.keychain.whileAnswering { interactive in
            guard interactive else { return }
            try? chrome.setCookie(hostKey: "app.coderabbit.ai", name: "cr-session", value: "fake-new-profile-session",
                                  expires: expires, encryptedWith: password)
        }

        // Act
        let sessions = try await codeRabbitStore(chrome).sessions(interactive: true, now: now)

        // Assert
        XCTAssertEqual(sessions, [SessionCredential(value: "fake-new-profile-session", expires: inThreeDays)])
    }

    // MARK: Isolated Chrome sign-in directories (#69)

    // Value: protects=IsolatedChromeSignIn creates 0700 UUID directories, detects broken SingletonLock symlinks via
    //   lstat + PID liveness (never fileExists), prunes only unlocked stale folders, and ChromeSiteCookieStore
    //   reads scoped isolated directories without leaking main Chrome cookies; fails_when=FileManager.fileExists misses
    //   broken SingletonLock symlinks and deletes a live Chrome user-data-dir, or scoped reads pull from main Chrome;
    //   why_new=isolated Claude Console multi-account sign-in (#69); seam=FakeChrome + temp folder; no_claim=live Chrome
    func testIsolatedChromeSignInDetectsLiveSingletonLockPrunesStaleFoldersAndScopesCookieReads() async throws {
        // Arrange 1: IsolatedChromeSignIn directory permissions, SingletonLock symlink PID check, and pruning.
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("MyUsageIsolatedTests-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let liveDir = try IsolatedChromeSignIn.createDirectory(in: root)
        let staleUnlockedDir = try IsolatedChromeSignIn.createDirectory(in: root)
        let youngUnlockedDir = try IsolatedChromeSignIn.createDirectory(in: root)

        let livePermissions = (try fm.attributesOfItem(atPath: liveDir.path)[.posixPermissions] as? NSNumber)?.intValue
        // Chrome's SingletonLock is an intentionally broken symlink whose target ends in "-<pid>".
        try fm.createSymbolicLink(
            atPath: liveDir.appendingPathComponent("SingletonLock").path,
            withDestinationPath: "fake-host-\(getpid())"
        )
        try fm.createSymbolicLink(
            atPath: staleUnlockedDir.appendingPathComponent("SingletonLock").path,
            withDestinationPath: "fake-host-999999"
        )
        let twoHoursAgo = now.addingTimeInterval(-7_200)
        try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: liveDir.path)
        try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: staleUnlockedDir.path)
        try fm.setAttributes([.modificationDate: now], ofItemAtPath: youngUnlockedDir.path)

        // Arrange 2: Scoped cookie reader reads ONLY the isolated directory while extraDataFolders discovers it too.
        let mainChrome = try makeFakeChrome(password: password)
        try mainChrome.setCookie(hostKey: ".platform.claude.com", name: "sessionKey", value: "fake-main-session",
                                 expires: inThreeDays, encryptedWith: password)
        let isolatedRoot = try makeFakeChrome(password: password)
        try isolatedRoot.setCookie(hostKey: ".platform.claude.com", name: "sessionKey", value: "fake-isolated-session",
                                   expires: inThreeDays, encryptedWith: password)
        let isolatedDataDir = isolatedRoot.dataFolder
        let keychain = mainChrome.keychain
        let reader = ChromeCookieReader(
            homes: [mainChrome.home],
            temporaryDirectory: mainChrome.copies,
            keychain: { keychain.answer(allowInteraction: $0) }
        )
        let store = ChromeSiteCookieStore(reader: reader)
        let blockedHome = root.appendingPathComponent("blocked-home", isDirectory: true)
        let blockedStore = ChromeSiteCookieStore(reader: ChromeCookieReader(
            homes: [blockedHome],
            temporaryDirectory: mainChrome.copies,
            keychain: { keychain.answer(allowInteraction: $0) },
            access: { .blocked }
        ))

        // Act
        let liveLockedBefore = IsolatedChromeSignIn.isLocked(liveDir)
        let deadLockedBefore = IsolatedChromeSignIn.isLocked(staleUnlockedDir)
        IsolatedChromeSignIn.pruneStaleDirectories(in: root, maxAge: 3_600, now: now)
        IsolatedChromeSignIn.removeDirectoryIfUnlocked(liveDir)
        let remainingDirs = Set(IsolatedChromeSignIn.existingDirectories(in: root).map(\.lastPathComponent))

        let scopedSessions = try await store.sessions(
            in: isolatedDataDir, host: "platform.claude.com", required: "sessionKey",
            only: ["sessionKey"], interactive: false, now: now
        )
        let unscopedSessions = try await store.sessions(
            host: "platform.claude.com", required: "sessionKey",
            only: ["sessionKey"], interactive: false, now: now
        )
        var blockedError: Error?
        do {
            _ = try await blockedStore.sessions(
                host: "platform.claude.com", required: "sessionKey",
                only: ["sessionKey"], interactive: false, now: now
            )
        } catch {
            blockedError = error
        }
        let isolatedStamp = store.stamp(in: isolatedDataDir)

        // Assert: unscoped reads ignore isolated sign-in directories (no resurrection, no masking of TCC blocks).
        XCTAssertEqual(livePermissions, 0o700)
        XCTAssertTrue(liveLockedBefore)
        XCTAssertFalse(deadLockedBefore)
        XCTAssertEqual(remainingDirs, [liveDir.lastPathComponent, youngUnlockedDir.lastPathComponent])
        XCTAssertEqual(scopedSessions.flatMap(\.cookies).map(\.value), ["fake-isolated-session"])
        XCTAssertEqual(unscopedSessions.flatMap(\.cookies).map(\.value), ["fake-main-session"])
        XCTAssertEqual(blockedError as? ChromeStoreError, .dataBlocked)
        XCTAssertNotNil(isolatedStamp)
    }

    // Value: protects=IsolatedChromeSignIn.launchArguments routes disk cache inside userDataDirectory/Cache and opts
    //   into --disable-features=KeychainKeyProviderUserDataDirProtection strictly when requested; fails_when=cache
    //   leaks to ~/Library/Caches, Claude Console lacks the v10 flag, or OpenAI weakens cookie protection;
    //   why_new=Chrome 159 v11 isolated sign-in fix (#85); seam=none; no_claim=live Chrome flag parsing
    func testIsolatedChromeLaunchArgumentsContainDiskCacheAndOptInLegacyCookieProtectionFlag() {
        // Arrange
        let url = URL(string: "https://platform.claude.com/settings/billing")!
        let dir = URL(fileURLWithPath: "/tmp/myusage-isolated-args-test", isDirectory: true)

        // Act
        let cookieArgs = IsolatedChromeSignIn.launchArguments(
            url: url, userDataDirectory: dir, disableUserDataDirCookieProtection: true
        )
        let localStorageArgs = IsolatedChromeSignIn.launchArguments(
            url: url, userDataDirectory: dir, disableUserDataDirCookieProtection: false
        )

        // Assert
        XCTAssertEqual(cookieArgs, [
            "--user-data-dir=/tmp/myusage-isolated-args-test",
            "--disk-cache-dir=/tmp/myusage-isolated-args-test/Cache",
            "--disable-features=KeychainKeyProviderUserDataDirProtection",
            "--no-first-run",
            "--no-default-browser-check",
            "https://platform.claude.com/settings/billing"
        ])
        XCTAssertEqual(localStorageArgs, [
            "--user-data-dir=/tmp/myusage-isolated-args-test",
            "--disk-cache-dir=/tmp/myusage-isolated-args-test/Cache",
            "--no-first-run",
            "--no-default-browser-check",
            "https://platform.claude.com/settings/billing"
        ])
    }

    // Value: protects=IsolatedChromeSignIn.terminateIfOwning fails closed for nil, invalid PID, current PID,
    //   mismatched SingletonLock, wrong kernel start time (stale lock / PID reuse), and non-Chrome bundle ID;
    //   fails_when=any missing invariant lets auto-close terminate an unrelated process or main Chrome;
    //   why_new=verified auto-close safety (#85); seam=none; no_claim=NSRunningApplication.terminate on live Chrome
    func testIsolatedChromeTerminateIfOwningFailsClosedOnEverySafetyMismatch() throws {
        // Arrange: spawn a harmless non-Chrome helper process (`/bin/sleep 30`) so we have a real live non-self PID
        // and real kernel `p_starttime` without ever touching Chrome.
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("MyUsageTerminateSafety-" + UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/sleep")
        helper.arguments = ["30"]
        try helper.run()
        addTeardownBlock {
            if helper.isRunning { helper.terminate(); helper.waitUntilExit() }
        }
        let helperPID = helper.processIdentifier
        let helperStart = try XCTUnwrap(IsolatedChromeSignIn.processStartTime(for: helperPID))
        let selfPID = ProcessInfo.processInfo.processIdentifier
        let selfStart = try XCTUnwrap(IsolatedChromeSignIn.processStartTime(for: selfPID))

        // Lock pointing to selfPID first.
        let lockPath = dir.appendingPathComponent("SingletonLock").path
        try fm.createSymbolicLink(atPath: lockPath, withDestinationPath: "fake-host-\(selfPID)")

        // Act & Assert 1: nil, invalid PID, and current process PID are rejected.
        XCTAssertFalse(IsolatedChromeSignIn.terminateIfOwning(nil, userDataDirectory: dir))
        XCTAssertFalse(IsolatedChromeSignIn.terminateIfOwning(
            IsolatedChromeProcess(processIdentifier: 0, startTimeSeconds: 0, startTimeMicroseconds: 0),
            userDataDirectory: dir
        ))
        XCTAssertFalse(IsolatedChromeSignIn.terminateIfOwning(
            IsolatedChromeProcess(processIdentifier: selfPID, startTimeSeconds: selfStart.seconds,
                                  startTimeMicroseconds: selfStart.microseconds),
            userDataDirectory: dir
        ))
        // Mismatched SingletonLock (lock holds selfPID, handle names helperPID) is rejected.
        XCTAssertFalse(IsolatedChromeSignIn.terminateIfOwning(
            IsolatedChromeProcess(processIdentifier: helperPID, startTimeSeconds: helperStart.seconds,
                                  startTimeMicroseconds: helperStart.microseconds),
            userDataDirectory: dir
        ))

        // Point SingletonLock to helperPID: wrong kernel start time (simulating stale lock + PID reuse) is rejected,
        // and exact start time on non-Chrome `/bin/sleep` is rejected by bundleIdentifier check.
        try fm.removeItem(atPath: lockPath)
        try fm.createSymbolicLink(atPath: lockPath, withDestinationPath: "fake-host-\(helperPID)")
        XCTAssertEqual(IsolatedChromeSignIn.singletonLockPID(in: dir), helperPID)
        XCTAssertFalse(IsolatedChromeSignIn.terminateIfOwning(
            IsolatedChromeProcess(processIdentifier: helperPID, startTimeSeconds: helperStart.seconds - 1,
                                  startTimeMicroseconds: helperStart.microseconds),
            userDataDirectory: dir
        ))
        XCTAssertFalse(IsolatedChromeSignIn.terminateIfOwning(
            IsolatedChromeProcess(processIdentifier: helperPID, startTimeSeconds: helperStart.seconds,
                                  startTimeMicroseconds: helperStart.microseconds == 0 ? 1 : helperStart.microseconds - 1),
            userDataDirectory: dir
        ))
        XCTAssertFalse(IsolatedChromeSignIn.terminateIfOwning(
            IsolatedChromeProcess(processIdentifier: helperPID, startTimeSeconds: helperStart.seconds,
                                  startTimeMicroseconds: helperStart.microseconds),
            userDataDirectory: dir
        ))
        // Missing SingletonLock is rejected even with valid PID and start time.
        try fm.removeItem(atPath: lockPath)
        XCTAssertNil(IsolatedChromeSignIn.singletonLockPID(in: dir))
        XCTAssertFalse(IsolatedChromeSignIn.terminateIfOwning(
            IsolatedChromeProcess(processIdentifier: helperPID, startTimeSeconds: helperStart.seconds,
                                  startTimeMicroseconds: helperStart.microseconds),
            userDataDirectory: dir
        ))
        XCTAssertTrue(helper.isRunning, "Safety rejections must never signal the non-Chrome helper process.")
    }

    // Value: protects=pruneStaleDirectories cleans unlocked stale UUID folders in legacy cacheRoot while keeping
    //   cache folders whose matching user-data dir is active or locked or whose age is below maxAge;
    //   fails_when=legacy ~/Library/Caches/io.laststance.MyUsage/ChromeSignIn folders leak forever or active cache is deleted;
    //   why_new=legacy cache cleanup (#85); seam=temp directories; no_claim=real ~/Library/Caches permissions
    func testPruneStaleDirectoriesRemovesUnlockedStaleLegacyCacheFoldersOnly() throws {
        // Arrange
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent("MyUsageLegacyCache-" + UUID().uuidString, isDirectory: true)
        let dataRoot = base.appendingPathComponent("Data", isDirectory: true)
        let cacheRoot = base.appendingPathComponent("Caches", isDirectory: true)
        try fm.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: base) }

        let lockedUUID = UUID().uuidString
        let activeUUID = UUID().uuidString
        let staleOrphanUUID = UUID().uuidString
        let youngOrphanUUID = UUID().uuidString
        let twoHoursAgo = now.addingTimeInterval(-7_200)

        let lockedData = dataRoot.appendingPathComponent(lockedUUID, isDirectory: true)
        let activeData = dataRoot.appendingPathComponent(activeUUID, isDirectory: true)
        try fm.createDirectory(at: lockedData, withIntermediateDirectories: true)
        try fm.createDirectory(at: activeData, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            atPath: lockedData.appendingPathComponent("SingletonLock").path,
            withDestinationPath: "fake-host-\(getpid())"
        )
        try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: lockedData.path)
        try fm.setAttributes([.modificationDate: twoHoursAgo], ofItemAtPath: activeData.path)

        for (uuid, date) in [(lockedUUID, twoHoursAgo), (activeUUID, twoHoursAgo),
                             (staleOrphanUUID, twoHoursAgo), (youngOrphanUUID, now)] {
            let cacheDir = cacheRoot.appendingPathComponent(uuid, isDirectory: true)
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            try fm.setAttributes([.modificationDate: date], ofItemAtPath: cacheDir.path)
        }

        // Act
        IsolatedChromeSignIn.pruneStaleDirectories(
            in: dataRoot, cacheRoot: cacheRoot, keeping: activeData, maxAge: 3_600, now: now
        )
        let remainingCache = Set(IsolatedChromeSignIn.existingDirectories(in: cacheRoot).map(\.lastPathComponent))

        // Assert: only stale unlocked orphan cache folder was removed.
        XCTAssertEqual(remainingCache, [lockedUUID, activeUUID, youngOrphanUUID])
    }

    // Value: protects=ChromeCookieReader and CodeRabbitSession distinguish Chrome v11 cookies as
    //   chrome:unsupported_encryption while keeping wrong-key v10 and mixed v10+v11 as chrome:decrypt;
    //   fails_when=v11 cookies collapse into chrome:decrypt or hide valid v10 sessions in another profile;
    //   why_new=Chrome 158/159 v11 prefix detection (#85); seam=FakeChrome; no_claim=real Chrome OS-crypt key derivation
    func testUnsupportedV11CookiesThrowUnsupportedEncryptionWhileMixedOrWrongKeyV10ThrowsDecrypt() async throws {
        // Arrange 1: Pure v11 prefix checks + CodeRabbit single-profile v11.
        XCTAssertTrue(ChromeCookieReader.isUnsupportedEncryptionPrefix(Data("v11xxxx".utf8)))
        XCTAssertTrue(ChromeCookieReader.isUnsupportedEncryptionPrefix(Data("v20xxxx".utf8)))
        XCTAssertFalse(ChromeCookieReader.isUnsupportedEncryptionPrefix(Data("v10xxxx".utf8)))
        XCTAssertFalse(ChromeCookieReader.isUnsupportedEncryptionPrefix(Data("v11".utf8)))
        XCTAssertFalse(ChromeCookieReader.isUnsupportedEncryptionPrefix(Data("rawxxxx".utf8)))

        let v11Chrome = try makeFakeChrome(password: password)
        try v11Chrome.setCookie(profile: "Default", hostKey: "app.coderabbit.ai", name: "cr-session",
                                value: "fake-v11-session", expires: inThreeDays, encryptedWith: password,
                                encryptionPrefix: "v11")
        // Arrange 2: Mixed v11 + wrong-key v10 -> must fall back to chrome:decrypt (not unsupported_encryption).
        let mixedChrome = try makeFakeChrome(password: password)
        try mixedChrome.setCookie(profile: "Default", hostKey: "app.coderabbit.ai", name: "cr-session",
                                  value: "fake-v11-session", expires: inThreeDays, encryptedWith: password,
                                  encryptionPrefix: "v11")
        try mixedChrome.setCookie(profile: "Profile 1", hostKey: "app.coderabbit.ai", name: "cr-session",
                                  value: "fake-v10-wrong-key", expires: inThreeDays, encryptedWith: "fake-other-password",
                                  encryptionPrefix: "v10")
        // Arrange 3: Valid v10 beside v11 -> returns valid v10 session without failing.
        let validBesideV11Chrome = try makeFakeChrome(password: password)
        try validBesideV11Chrome.setCookie(profile: "Default", hostKey: "app.coderabbit.ai", name: "cr-session",
                                           value: "fake-v11-session", expires: inThreeDays, encryptedWith: password,
                                           encryptionPrefix: "v11")
        try validBesideV11Chrome.setCookie(profile: "Profile 1", hostKey: "app.coderabbit.ai", name: "cr-session",
                                           value: "fake-v10-valid", expires: inThreeDays, encryptedWith: password,
                                           encryptionPrefix: "v10")

        // Act
        var v11Error: Error?
        do { _ = try await codeRabbitStore(v11Chrome).sessions(interactive: false, now: now) } catch { v11Error = error }
        var mixedError: Error?
        do { _ = try await codeRabbitStore(mixedChrome).sessions(interactive: false, now: now) } catch { mixedError = error }
        let validSessions = try await codeRabbitStore(validBesideV11Chrome).sessions(interactive: false, now: now)

        // Assert
        XCTAssertEqual(v11Error as? ChromeStoreError, .unreadable(code: "chrome:unsupported_encryption"))
        XCTAssertEqual(mixedError as? ChromeStoreError, .unreadable(code: "chrome:decrypt"))
        XCTAssertEqual(validSessions, [SessionCredential(value: "fake-v10-valid", expires: inThreeDays)])
    }

    // MARK: Helpers

    /// The copies of a database the reader had made at the moments it was looked at.
    private final class SeenCopies: @unchecked Sendable {
        private let lock = NSLock()
        private var seen: [(name: String, permissions: Int)] = []

        var folders: [(name: String, permissions: Int)] { lock.withLock { seen } }

        /// Notes every folder in `directory` with its POSIX permissions.
        func record(in directory: URL) {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            let found = names.map { name -> (name: String, permissions: Int) in
                let path = directory.appendingPathComponent(name).path
                let mode = (try? FileManager.default.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber
                return (name, mode?.intValue ?? -1)
            }
            lock.withLock { seen += found }
        }
    }

    /// The bytes a string of hexadecimal digits spells.
    private static func bytes(fromHex hex: String) -> Data {
        let digits = Array(hex)
        return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
    }

    /// Hexadecimal digits for some bytes.
    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}
