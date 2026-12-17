import LocalAuthentication
import Security
import XCTest
@testable import MyUsage

/// A login keychain in memory: generic-password items by service and account, in place of the real one.
///
/// Each item remembers whether this build wrote it. One that a build with another signature wrote cannot be read
/// or changed without macOS asking, as in the real login keychain, so a call that forbids the prompt fails with
/// `errSecInteractionNotAllowed`, and a call that allows it is counted as a prompt. No test reaches the real
/// Keychain through it.
private final class FakeKeychain: KeychainCalls, @unchecked Sendable {
    struct Item: Equatable {
        var data: Data
        var label: String?
        /// Counts up with every item added, as the real item's creation date moves with every add.
        var created: Int
        /// Whether this build wrote the item.
        var ownedByThisBuild: Bool
    }

    private let lock = NSLock()
    private var items: [String: Item] = [:]
    private var log: [String] = []
    private var asked = 0
    private var addCount = 0
    private var failures: [String: OSStatus] = [:]
    private var added: [[String: Any]] = []
    private var unguarded: [String] = []
    private var lenient = false

    /// The operations in the order they ran: `read`, `add`, `update` and `delete`.
    var operations: [String] { lock.withLock { log } }
    /// How many calls would have made macOS show its prompt.
    var prompts: Int { lock.withLock { asked } }
    /// The reads and updates whose query let macOS ask, by operation.
    var callsThatCouldAsk: [String] { lock.withLock { unguarded } }
    /// The attributes of every add so far, the data included.
    var addedAttributes: [[String: Any]] { lock.withLock { added } }

    func item(service: String, account: String) -> Item? { lock.withLock { items["\(service)|\(account)"] } }

    /// Puts an item in place, as an earlier save left it.
    func hold(_ data: Data, service: String, account: String, label: String, ownedByThisBuild: Bool = true) {
        lock.withLock {
            addCount += 1
            items["\(service)|\(account)"] = Item(data: data, label: label, created: addCount,
                                                  ownedByThisBuild: ownedByThisBuild)
        }
    }

    /// Lets an update change an item another signature wrote without asking, and leaves the item theirs. Whether the
    /// real login keychain does that was not checked (#7, #14).
    func letUpdatesChangeForeignItems() { lock.withLock { lenient = true } }

    /// Makes every call of one operation return this status and change nothing, as a failing Keychain does.
    func fail(_ operation: String, with status: OSStatus) { lock.withLock { failures[operation] = status } }

    /// The item a query names, as `service|account`, when it names a generic password.
    private static func key(_ query: [String: Any]) -> String? {
        guard query[kSecClass as String] as? String == kSecClassGenericPassword as String,
              let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String else { return nil }
        return "\(service)|\(account)"
    }

    /// Whether a query forbids macOS's prompt in both ways the store uses.
    private static func forbidsPrompt(_ query: [String: Any]) -> Bool {
        let context = query[kSecUseAuthenticationContext as String] as? LAContext
        return query["u_AuthUI"] as? String == "u_AuthUIF" && context?.interactionNotAllowed == true
    }

    func copyData(_ query: [String: Any]) -> (status: OSStatus, data: Data?) {
        lock.withLock {
            log.append("read")
            if !Self.forbidsPrompt(query) { unguarded.append("read") }
            if let status = failures["read"] { return (status, nil) }
            guard let key = Self.key(query), let item = items[key] else { return (errSecItemNotFound, nil) }
            guard item.ownedByThisBuild else {
                if Self.forbidsPrompt(query) { return (errSecInteractionNotAllowed, nil) }
                asked += 1
                return (errSecUserCanceled, nil)
            }
            return (errSecSuccess, item.data)
        }
    }

    func add(_ attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            log.append("add")
            if let status = failures["add"] { return status }
            guard let key = Self.key(attributes) else { return errSecParam }
            guard items[key] == nil else { return errSecDuplicateItem }
            addCount += 1
            added.append(attributes)
            items[key] = Item(data: attributes[kSecValueData as String] as? Data ?? Data(),
                              label: attributes[kSecAttrLabel as String] as? String, created: addCount,
                              ownedByThisBuild: true)
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], _ changes: [String: Any]) -> OSStatus {
        lock.withLock {
            log.append("update")
            if !Self.forbidsPrompt(query) { unguarded.append("update") }
            if let status = failures["update"] { return status }
            guard let key = Self.key(query), var item = items[key] else { return errSecItemNotFound }
            guard item.ownedByThisBuild || lenient else {
                if Self.forbidsPrompt(query) { return errSecInteractionNotAllowed }
                asked += 1
                return errSecUserCanceled
            }
            if let data = changes[kSecValueData as String] as? Data { item.data = data }
            if let label = changes[kSecAttrLabel as String] as? String { item.label = label }
            items[key] = item
            return errSecSuccess
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            log.append("delete")
            if let status = failures["delete"] { return status }
            guard let key = Self.key(query), items[key] != nil else { return errSecItemNotFound }
            items[key] = nil
            return errSecSuccess
        }
    }
}

/// Where MyUsage keeps its sign-ins: one Keychain store for CodeRabbit, the Claude Console and Muse.
///
/// The login keychain is a stand-in in memory, and every identity and cookie value is fake. The service is the
/// app's own on purpose: the tests show that the item stays where earlier versions put it.
final class KeychainStoreTests: XCTestCase {
    private let service = "io.laststance.MyUsage"
    private let expiry = Date(timeIntervalSince1970: 1_796_259_200)

    private func credentialData(_ value: String) throws -> Data {
        try JSONEncoder().encode(SessionCredential(value: value, expires: expiry))
    }

    // MARK: CodeRabbit's item

    // Value: protects=a CodeRabbit sign-in that an earlier version stored is found after the update;
    //   fails_when=the vault looks under another service, account or class and the owner has to press Use Chrome
    //   Sign-In again; why_new=CodeRabbit's vault stores through the shared store since #16; seam=KeychainCalls;
    //   no_claim=the real login keychain
    func testCodeRabbitsSignInStoredBeforeTheUpdateIsFoundAfterIt() throws {
        // Arrange: the item as the earlier vault wrote it.
        let keychain = FakeKeychain()
        keychain.hold(try credentialData("sess_fake_stored"), service: service, account: "cr-session",
                      label: "MyUsage CodeRabbit session")
        let vault = KeychainSessionVault(store: KeychainSecretStore(keychain: keychain))

        // Act
        let loaded = try vault.load()

        // Assert
        XCTAssertEqual(loaded, SessionCredential(value: "sess_fake_stored", expires: expiry))
        XCTAssertEqual(keychain.prompts, 0)
    }

    // Value: protects=CodeRabbit's sign-in is written to the item it always had: the same service, account,
    //   class and label, and no other attribute; fails_when=a save creates a second item, or Keychain Access shows
    //   another name; why_new=CodeRabbit's vault stores through the shared store since #16; seam=KeychainCalls;
    //   no_claim=the real login keychain
    func testCodeRabbitsSignInIsSavedToItsOwnItemUnderItsOwnLabel() throws {
        // Arrange
        let keychain = FakeKeychain()
        let vault = KeychainSessionVault(store: KeychainSecretStore(keychain: keychain))

        // Act
        try vault.save(SessionCredential(value: "sess_fake_new", expires: expiry))

        // Assert
        let attributes = try XCTUnwrap(keychain.addedAttributes.first)
        XCTAssertEqual(Set(attributes.keys), [kSecClass as String, kSecAttrService as String,
                                              kSecAttrAccount as String, kSecValueData as String,
                                              kSecAttrLabel as String])
        XCTAssertEqual(attributes[kSecClass as String] as? String, kSecClassGenericPassword as String)
        XCTAssertEqual(attributes[kSecAttrService as String] as? String, "io.laststance.MyUsage")
        XCTAssertEqual(attributes[kSecAttrAccount as String] as? String, "cr-session")
        XCTAssertEqual(attributes[kSecAttrLabel as String] as? String, "MyUsage CodeRabbit session")
        XCTAssertEqual(try vault.load(), SessionCredential(value: "sess_fake_new", expires: expiry))
    }

    // Value: protects=a Keychain that would have to ask keeps CodeRabbit's sign-in back as locked, which the
    //   popover shows as permission needed, and never asks; fails_when=the shared store reads it as another error,
    //   or lets macOS show its prompt during a background read; why_new=CodeRabbit's vault stores through the
    //   shared store since #16; seam=KeychainCalls; no_claim=which status macOS returns for a locked keychain
    func testAnItemAnotherSignatureWroteKeepsCodeRabbitsSignInBackAsLockedWithoutAPrompt() throws {
        // Arrange
        let keychain = FakeKeychain()
        keychain.hold(try credentialData("sess_fake_stored"), service: service, account: "cr-session",
                      label: "MyUsage CodeRabbit session", ownedByThisBuild: false)
        let vault = KeychainSessionVault(store: KeychainSecretStore(keychain: keychain))

        // Act
        var thrown: Error?
        do { _ = try vault.load() } catch { thrown = error }

        // Assert
        XCTAssertEqual(thrown as? VaultError, .locked)
        XCTAssertEqual(keychain.prompts, 0)
    }

    // Value: protects=a failed Keychain call still names its operation and status in the log, as
    //   keychain:read:…, keychain:add:… and keychain:delete:…, which the README explains; fails_when=the shared
    //   store names them otherwise; why_new=CodeRabbit's vault stores through the shared store since #16;
    //   seam=KeychainCalls; no_claim=which statuses macOS returns
    func testCodeRabbitsKeychainFailuresKeepTheirLogNames() {
        // Arrange
        let reading = FakeKeychain()
        reading.fail("read", with: errSecIO)
        let adding = FakeKeychain()
        adding.fail("add", with: errSecDuplicateItem)
        let deleting = FakeKeychain()
        deleting.fail("delete", with: errSecWrPerm)
        func code(_ work: () throws -> Void) -> String? {
            do { try work() } catch VaultError.failed(let code) { return code } catch { return "other" }
            return nil
        }

        // Act
        let codes = [
            code { _ = try KeychainSessionVault(store: KeychainSecretStore(keychain: reading)).load() },
            code { try KeychainSessionVault(store: KeychainSecretStore(keychain: adding))
                .save(SessionCredential(value: "sess_fake_new", expires: nil)) },
            code { try KeychainSessionVault(store: KeychainSecretStore(keychain: deleting)).delete() }
        ]

        // Assert
        XCTAssertEqual(codes, ["keychain:read:-36", "keychain:add:-25299", "keychain:delete:-61"])
    }

    // Value: protects=an item MyUsage cannot understand reads as no stored sign-in and is deleted, so the next
    //   Use Chrome Sign-In stores a working one; fails_when=a damaged item ends every read as an error;
    //   why_new=the rule moved with the vault onto the shared store (#16); seam=KeychainCalls; no_claim=the real
    //   login keychain
    func testACodeRabbitItemThatCannotBeUnderstoodReadsAsNoneAndIsDeleted() throws {
        // Arrange
        let keychain = FakeKeychain()
        keychain.hold(Data("not-json".utf8), service: service, account: "cr-session", label: "MyUsage CodeRabbit session")
        let vault = KeychainSessionVault(store: KeychainSecretStore(keychain: keychain))

        // Act
        let loaded = try vault.load()

        // Assert
        XCTAssertNil(loaded)
        XCTAssertNil(keychain.item(service: service, account: "cr-session"))
    }

    // MARK: Replacing a stored sign-in

    // Value: protects=a renewed sign-in replaces the stored one in place, without a prompt and without a moment in
    //   which no item exists, for all three services; fails_when=every save deletes the item and adds it again;
    //   why_new=issue #8; seam=KeychainCalls; no_claim=that the real login keychain lets a build change its own
    //   item without asking (the live check of #7 and #14)
    func testARenewedSignInReplacesTheStoredOneInPlaceWithoutAPrompt() throws {
        // Arrange
        let keychain = FakeKeychain()
        keychain.hold(Data("fake-old".utf8), service: service, account: "muse", label: "MyUsage Muse session")
        let store = KeychainSecretStore(keychain: keychain)

        // Act
        try store.save(Data("fake-new".utf8), account: "muse", label: "MyUsage Muse session")

        // Assert
        XCTAssertEqual(keychain.operations, ["read", "update"])
        XCTAssertEqual(keychain.item(service: service, account: "muse"),
                       FakeKeychain.Item(data: Data("fake-new".utf8), label: "MyUsage Muse session", created: 1,
                                         ownedByThisBuild: true))
        XCTAssertEqual(keychain.callsThatCouldAsk, [])
        XCTAssertEqual(keychain.prompts, 0)
    }

    // Value: protects=an item that a build with another signature wrote is deleted and added anew, also when the
    //   keychain would let an update through, so the item belongs to this build and the next background read gets
    //   it; fails_when=the store changes the earlier signature's item in place and every later read reports the
    //   Keychain as locked; why_new=issue #8; seam=KeychainCalls; no_claim=the real keychain's access lists
    func testASignInThatAnotherSignatureStoredIsReplacedByDeleteAndAdd() throws {
        // Arrange
        let keychain = FakeKeychain()
        keychain.hold(Data("fake-old".utf8), service: service, account: "claude-console:fake-org",
                      label: "MyUsage Claude Console session", ownedByThisBuild: false)
        keychain.letUpdatesChangeForeignItems()
        let store = KeychainSecretStore(keychain: keychain)

        // Act
        try store.save(Data("fake-new".utf8), account: "claude-console:fake-org", label: "MyUsage Claude Console session")

        // Assert
        XCTAssertEqual(keychain.operations, ["read", "delete", "add"])
        XCTAssertEqual(try store.load("claude-console:fake-org"), Data("fake-new".utf8))
        XCTAssertEqual(keychain.prompts, 0)
    }

    // Value: protects=the first save of a sign-in adds its item; fails_when=a save without an item fails or tries
    //   to change nothing; why_new=issue #8; seam=KeychainCalls; no_claim=the real login keychain
    func testTheFirstSaveOfASignInAddsItsItem() throws {
        // Arrange
        let keychain = FakeKeychain()
        let store = KeychainSecretStore(keychain: keychain)

        // Act
        try store.save(Data("fake-new".utf8), account: "muse", label: "MyUsage Muse session")

        // Assert
        XCTAssertEqual(keychain.operations, ["read", "add"])
        XCTAssertEqual(try store.load("muse"), Data("fake-new".utf8))
    }

    // Value: protects=an update the keychain refuses falls back to the delete and add every save used before, so
    //   the sign-in is still stored; fails_when=a refused update ends the press as a Keychain error;
    //   why_new=issue #8; seam=KeychainCalls; no_claim=which statuses the real keychain returns for a refused update
    func testAnUpdateTheKeychainRefusesFallsBackToDeleteAndAdd() throws {
        // Arrange
        let keychain = FakeKeychain()
        keychain.hold(Data("fake-old".utf8), service: service, account: "muse", label: "MyUsage Muse session")
        keychain.fail("update", with: errSecInteractionNotAllowed)
        let store = KeychainSecretStore(keychain: keychain)

        // Act
        try store.save(Data("fake-new".utf8), account: "muse", label: "MyUsage Muse session")

        // Assert
        XCTAssertEqual(keychain.operations, ["read", "update", "delete", "add"])
        XCTAssertEqual(try store.load("muse"), Data("fake-new".utf8))
    }

    // MARK: Non-interactive silent update (background recovery)

    // Value: protects=updateSilently updates an unlocked item owned by this build in place without prompting;
    //   fails_when=updateSilently prompts macOS, deletes the item, or fails to replace the stored bytes;
    //   no_claim=real macOS login keychain ACLs (FakeKeychain seam)
    func testUpdateSilentlyReplacesExistingOwnedItemInPlaceWithoutPrompting() throws {
        // Arrange
        let keychain = FakeKeychain()
        keychain.hold(Data("sess-fake-old".utf8), service: service, account: "openai:org-fake1234",
                      label: "MyUsage OpenAI session")
        let store = KeychainSecretStore(keychain: keychain)

        // Act
        try store.updateSilently(Data("sess-fake-new".utf8), account: "openai:org-fake1234",
                                 label: "MyUsage OpenAI session")

        // Assert
        XCTAssertEqual(keychain.operations, ["update"])
        XCTAssertEqual(keychain.item(service: service, account: "openai:org-fake1234"),
                       FakeKeychain.Item(data: Data("sess-fake-new".utf8), label: "MyUsage OpenAI session",
                                         created: 1, ownedByThisBuild: true))
        XCTAssertEqual(keychain.callsThatCouldAsk, [])
        XCTAssertEqual(keychain.prompts, 0)
    }

    // Value: protects=updateSilently throws VaultError.locked without deleting, re-adding, or prompting when an item
    //   is locked or owned by another signature; fails_when=silent recovery deletes the locked Keychain item or shows
    //   a macOS password prompt; no_claim=real macOS login keychain lock states (FakeKeychain seam)
    func testUpdateSilentlyThrowsLockedWithoutDeletingOrPromptingForLockedItem() throws {
        // Arrange
        let keychain = FakeKeychain()
        keychain.hold(Data("sess-fake-old".utf8), service: service, account: "openai:org-fake1234",
                      label: "MyUsage OpenAI session", ownedByThisBuild: false)
        let store = KeychainSecretStore(keychain: keychain)

        // Act
        var thrown: Error?
        do {
            try store.updateSilently(Data("sess-fake-new".utf8), account: "openai:org-fake1234",
                                     label: "MyUsage OpenAI session")
        } catch {
            thrown = error
        }

        // Assert
        XCTAssertEqual(thrown as? VaultError, .locked)
        XCTAssertEqual(keychain.operations, ["update"])
        XCTAssertEqual(keychain.prompts, 0)
        XCTAssertEqual(keychain.callsThatCouldAsk, [])
        XCTAssertEqual(keychain.item(service: service, account: "openai:org-fake1234")?.data,
                       Data("sess-fake-old".utf8))
    }

    // Value: protects=updateSilently throws keychain:missing and never creates a new item when the account was
    //   removed; fails_when=silent recovery creates an orphaned Keychain item for a removed account;
    //   no_claim=real macOS login keychain (FakeKeychain seam)
    func testUpdateSilentlyThrowsKeychainMissingWithoutCreatingItemWhenAbsent() {
        // Arrange
        let keychain = FakeKeychain()
        let store = KeychainSecretStore(keychain: keychain)

        // Act
        var thrown: Error?
        do {
            try store.updateSilently(Data("sess-fake-new".utf8), account: "openai:org-removed",
                                     label: "MyUsage OpenAI session")
        } catch {
            thrown = error
        }

        // Assert
        XCTAssertEqual(thrown as? VaultError, .failed(code: "keychain:missing"))
        XCTAssertEqual(keychain.operations, ["update"])
        XCTAssertNil(keychain.item(service: service, account: "openai:org-removed"))
        XCTAssertEqual(keychain.prompts, 0)
    }
}
