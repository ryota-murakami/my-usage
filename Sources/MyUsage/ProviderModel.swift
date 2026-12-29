import AppKit
import Combine

// MARK: - What a provider reports

/// What one provider has on record: its cards in the order shown, and the problem of each card that has one.
struct ProviderSnapshot: Equatable, Sendable {
    var cards: [QuotaCard] = []
    /// By card id. A card without an entry was read without trouble.
    var problems: [String: QuotaProblem] = [:]
    /// Whether the provider holds a stored sign-in, so that reads without a press may run.
    var connected = false
}

/// How a press of a provider's button ended. ``ProviderModel`` turns it into the section's notice.
enum ConnectResult: Equatable, Sendable {
    /// Claude Console: accounts were added. `overLimit` were left out by the account limit, `unchecked` sign-ins
    /// could not be asked.
    case added(count: Int, overLimit: Int, unchecked: Int)
    /// Claude Console: nothing was added because the account limit is reached.
    case overLimit(count: Int)
    /// Claude Console: no new account, and existing accounts got a fresh sign-in.
    case renewed(count: Int, unchecked: Int)
    /// Muse: a sign-in was stored and read.
    case connected
    /// Nothing was stored, and a request ended in this problem.
    case problem(QuotaProblem)
    /// Chrome holds a sign-in, and the service rejected every one.
    case signInEnded
    /// Claude Console: the sign-in works and can read no organization's billing.
    case noReadableOrganization
    /// Chrome holds no sign-in for the provider.
    case noSignIn
    /// macOS did not release the Chrome Safe Storage key.
    case permissionNeeded
    /// macOS refused the read of Chrome's data folder.
    case chromeDataBlocked
    /// Chrome's store or the Keychain failed in another way.
    case unexpected(code: String)
}

extension ConnectResult {
    /// The log event of a press that settled no account. The providers log it when a press added nothing.
    var event: ProviderEvent {
        switch self {
        case .added, .renewed, .connected:
            return ProviderEvent(account: nil, code: .ready, detail: nil)
        case .overLimit:
            return ProviderEvent(account: nil, code: .unavailable, detail: "status=account_limit")
        case .problem(let problem):
            return ProviderEvent(account: nil, code: problem.logCode, detail: problem.logDetail)
        case .signInEnded:
            return ProviderEvent(account: nil, code: .signInExpired, detail: nil)
        case .noReadableOrganization:
            return ProviderEvent(account: nil, code: .unavailable, detail: "status=no_api_organization")
        case .noSignIn:
            return ProviderEvent(account: nil, code: .noSignIn, detail: nil)
        case .permissionNeeded:
            return ProviderEvent(account: nil, code: .permissionNeeded, detail: nil)
        case .chromeDataBlocked:
            return ProviderEvent(account: nil, code: .chromeDataBlocked, detail: nil)
        case .unexpected(let code):
            return ProviderEvent(account: nil, code: .unexpected, detail: "error=\(code)")
        }
    }
}

/// One finished read of one account, reduced to what the log line says about it.
struct ProviderEvent: Equatable, Sendable {
    /// The account's position in the section, counted from 1; `nil` for a provider with one account and for a
    /// press that settled no account.
    var account: Int?
    var code: ReadLogCode
    /// `rule=…`, `status=…`, `error=…`, or `cost=…` beside a reading that came without the last two days' cost.
    var detail: String?
}

/// How an isolated Chrome sign-in directory is prepared, watched, and retired for a ``QuotaSource``.
enum IsolatedSignInMode: Equatable, Sendable {
    /// Creates a fresh ephemeral `<UUID>` directory per press and deletes it once unlocked (OpenAI).
    case ephemeral
    /// Reuses one named persistent directory across presses, clears only `clearCookieHosts` from its SQLite cookie
    /// stores while unlocked before launch, syncs 1Password Native Messaging, and never deletes the directory
    /// (Claude Console).
    case persistent(name: String, clearCookieHosts: [String], waitLimit: TimeInterval)

    var isPersistent: Bool {
        if case .persistent = self { return true }
        return false
    }
}

/// What a press or a refresh returns: the state to show and the events to log.
struct ProviderOutcome: Sendable {
    var snapshot: ProviderSnapshot
    var events: [ProviderEvent] = []
    /// Set by a press only.
    var result: ConnectResult?
    /// True when the press found no new account and repaired no broken account, so an isolated Chrome sign-in window
    /// should open and watch for a new sign-in without logging out existing accounts.
    var launchIsolatedSignIn = false
}

/// What a Remove or Disconnect came to: the state to show, and why the account stayed when it did.
///
/// ``QuotaSource/remove(_:)`` returns it. The sign-in is deleted before the account's record, so an account
/// whose sign-in the Keychain keeps stays on screen and can be removed again.
struct RemovalOutcome: Sendable {
    var snapshot: ProviderSnapshot
    /// The log event of a sign-in the Keychain would not delete, such as `error=keychain:delete:-25244`;
    /// `nil` when the account went.
    var kept: ProviderEvent?
}

/// What ``ProviderModel`` needs from the owner of a provider's sign-ins.
///
/// ``ClaudeConsoleAccounts`` and ``MuseSession`` implement it. The four calls hide where a sign-in comes from,
/// where it is kept, which requests are sent and how their answers are judged; the model sees cards and
/// problems only, never a cookie.
protocol QuotaSource: Sendable {
    /// The stored cards and problems, without a request and without looking in Chrome.
    func snapshot() async -> ProviderSnapshot
    /// The press of the provider's button: the only call that reads Chrome's cookie store.
    func connect(now: Date) async -> ProviderOutcome
    /// Reads every stored account again with its stored sign-in.
    func refresh(_ trigger: ReadTrigger, now: Date) async -> ProviderOutcome
    /// Reads every stored account again, and hands `progress` the state to show each time one account's read has
    /// ended, so that a slow account does not hold back the cards of the others. ``ProviderModel`` calls it.
    func refresh(_ trigger: ReadTrigger, now: Date,
                 progress: @escaping @MainActor @Sendable (ProviderSnapshot) -> Void) async -> ProviderOutcome
    /// Forgets one account: its sign-in and its card, or neither when the Keychain keeps the sign-in.
    func remove(_ id: String) async -> RemovalOutcome

    /// A token that changes whenever Chrome writes its cookie files, read without a cookie value and without the
    /// Keychain, so that ``ProviderModel`` may watch for the owner's sign-in after a press found none. `nil` means
    /// there is nothing to watch, so the model keeps the old "sign in, then press again" step.
    func signInStamp() async -> String?
    /// Cookie-file stamp for one isolated Chrome `--user-data-dir`, or `nil` before Chrome writes a cookie file there.
    func isolatedSignInStamp(in directory: URL) async -> String?

    /// Imports sign-ins from one specific isolated Chrome `--user-data-dir` only.
    func connectIsolated(in directory: URL, now: Date) async -> ProviderOutcome

    /// Whether isolated Chrome launches for this provider must disable Chrome 158/159+ per-directory `v11` cookie
    /// encryption so `ChromeCookieReader` can decrypt `v10` cookies. Only cookie-backed providers (Claude Console)
    /// opt in; Local Storage providers (OpenAI) leave Chrome's default cookie protection enabled.
    nonisolated var needsLegacyCookieEncryptionForIsolatedSignIn: Bool { get }

    /// Whether isolated Chrome sign-in uses an ephemeral `<UUID>` folder or a persistent named profile.
    nonisolated var isolatedSignInMode: IsolatedSignInMode { get }

    /// Whether the provider's Connect press uses an interactive browser + pasted-code CLI login (Antigravity) rather
    /// than reading Chrome's cookie store.
    nonisolated var supportsInteractiveCodeSignIn: Bool { get }

    /// Interactive CLI sign-in flow: opens/emits a validated browser URL via `prompt`, consumes one pasted code or
    /// callback URL from `pastedCode`, and returns the resulting snapshot and events.
    func connectInteractive(
        now: Date,
        prompt: @escaping @Sendable (URL) async -> Void,
        pastedCode: AsyncStream<String>
    ) async -> ProviderOutcome

    /// Whether the provider connects via a user-pasted API Bearer token (Vercel) rather than Chrome cookies.
    nonisolated var supportsTokenSignIn: Bool { get }

    /// Validates and persists a pasted API Bearer token, returning the resulting snapshot and events.
    func connect(token: String, now: Date) async -> ProviderOutcome
}

extension QuotaSource {
    /// A source with one account has nothing to show before its read ends, so it reads as ``refresh(_:now:)``.
    func refresh(_ trigger: ReadTrigger, now: Date,
                 progress: @escaping @MainActor @Sendable (ProviderSnapshot) -> Void) async -> ProviderOutcome {
        await refresh(trigger, now: now)
    }

    /// A source that does not read Chrome has no stamp, so by default there is nothing to watch.
    func signInStamp() async -> String? { nil }

    func isolatedSignInStamp(in directory: URL) async -> String? { nil }

    func connectIsolated(in directory: URL, now: Date) async -> ProviderOutcome {
        await connect(now: now)
    }

    nonisolated var needsLegacyCookieEncryptionForIsolatedSignIn: Bool { false }

    nonisolated var isolatedSignInMode: IsolatedSignInMode { .ephemeral }

    nonisolated var supportsInteractiveCodeSignIn: Bool { false }

    func connectInteractive(
        now: Date,
        prompt: @escaping @Sendable (URL) async -> Void,
        pastedCode: AsyncStream<String>
    ) async -> ProviderOutcome {
        await connect(now: now)
    }

    nonisolated var supportsTokenSignIn: Bool { false }

    func connect(token: String, now: Date) async -> ProviderOutcome {
        await connect(now: now)
    }
}

/// The words and the address of one provider's section.
struct ProviderText: Sendable {
    /// The section's title, such as `Claude Console`.
    let name: String
    /// The provider's value in the log line's `provider=` field.
    let logName: String
    /// What the rows are about, shown beside the title.
    let subtitle: String
    /// The title of the button that reads the sign-in from Chrome.
    let button: String
    /// The sentence shown while the provider is not connected.
    let invitation: String
    /// The line under the button while more than one account is possible; `nil` for a single account.
    let addHint: String?
    /// The title of the button that opens the provider's sign-in page in Chrome.
    let signInTitle: String
    let signInURL: URL
    /// The menu item that forgets an account, from its card's title, such as `Remove <title>`.
    let removeTitle: @Sendable (String) -> String
    /// The sentence after a Remove or Disconnect whose sign-in the Keychain would not delete: what stayed, and
    /// how to try again.
    let removalFailed: String
    /// The title of the link to the service's own page, such as `Open Claude Console`.
    var dashboardTitle: String = ""
    /// The service's own page, opened in Chrome by the section's link; `nil` for a section without one.
    var dashboardURL: URL?
    /// The colour of the section's gauges and of the dot before its title.
    var accent: ProviderAccent = .blue
    /// The menu item that forgets every account at once, offered beside the others while there are several; `nil`
    /// for a provider without one.
    var removeAllTitle: String?
    /// Whether the Settings window offers one item that forgets the whole provider whatever the number of its cards, for a
    /// provider whose cards are not accounts, such as Antigravity's groups of models.
    var removesWholeProvider = false
    /// Whether launch, 30-minute timer, wake and popover-open trigger refreshes automatically. Antigravity sets this
    /// to `false` so unattended background timers and wakes never poll `agy`.
    var refreshesAutomatically = true
    /// Optional cooldown (in seconds) allowing user-initiated popover opens (`willOpen()`) to refresh a provider
    /// whose ``refreshesAutomatically`` is `false` (such as Antigravity's 5-minute popover cooldown).
    var popoverRefreshInterval: TimeInterval? = nil
    /// Whether the section's offered Sign In / Install link opens in the system default browser rather than requiring Google Chrome.
    var usesDefaultBrowserForSignIn = false
    /// Progress line shown while a Connect press is running.
    var pressProgress = "Reading your sign-in from Chrome…"
}

/// The colour a further provider's section draws its gauges in: blue for the Claude Console, violet for Muse,
/// green for Antigravity, teal for Vercel, orange for CodeRabbit CLI, and mint for OpenAI.
enum ProviderAccent: Sendable {
    case blue, violet, green, teal, orange, mint
}

/// Limits every provider with several accounts keeps.
enum ProviderLimits {
    /// The most accounts one provider stores. A press that finds more leaves the rest out and says so.
    static let accounts = 8
}

/// One connection the Settings window's Accounts pane offers to forget. ``ProviderModel/removals`` lists them.
struct ProviderRemoval: Equatable {
    /// What ``ProviderModel/remove(_:)`` is called with: the card's id.
    let id: String
    /// What the removal is called, such as `Remove fake-account@example.invalid`. The question before it asks this.
    let title: String
    /// The account's name for its row, or `nil` for the item that forgets every account of the provider.
    var name: String?
    /// The line that tells this account from another with the same name.
    var detail: String?
    /// Whether the account's stored sign-in has ended.
    var signInEnded = false
    /// Whether the item can be chosen now. It is off while a press of the provider's button runs, which could
    /// store the account again.
    var enabled = true

    /// Tells the rows of one provider apart: two accounts can share a title, and the item that forgets every Muse
    /// account shares its id with the first of them.
    var row: String { "\(id)\n\(title)" }

    /// The word the title begins with, `Remove` or `Disconnect`, for a button that stands beside the name.
    var verb: String { String(title.prefix { $0 != " " }) }
}

/// The button a section offers besides the provider's own, after a press that could not read a sign-in.
enum ProviderOffer: Equatable {
    /// Open the provider's sign-in page in Google Chrome.
    case signIn
    /// Open the Files & Folders pane of System Settings.
    case openSystemSettings
}

// MARK: - One provider's model

/// Publishes one provider's cards and decides when it reads. Used for Claude Console and for Muse.
///
/// It exists so that the rules both providers share sit in one place: a read without a press runs only while the
/// provider is connected, one read runs at a time, a press is never swallowed by a running refresh, and every
/// read writes its log lines. `AppDelegate` creates one per provider and hands them to ``ProviderHub``;
/// ``ProviderSection`` draws it.
@MainActor final class ProviderModel: ObservableObject, Identifiable {
    /// How old the last read may be before opening the popover starts a new one.
    static let freshness: TimeInterval = 60

    nonisolated let id: String
    let text: ProviderText

    @Published private(set) var cards: [QuotaCard] = []
    @Published private(set) var problems: [String: QuotaProblem] = [:]
    @Published private(set) var connected = false
    @Published private(set) var busy = false
    /// True while the read that the provider's button started is running.
    @Published private(set) var pressing = false
    /// True while that press still waits for a refresh that was running when the button was pressed.
    @Published private(set) var pressWaits = false
    /// What the last press came to, or what the owner just tried. It lasts until the next visit.
    @Published private(set) var notice = ""
    /// The step the last press offered beside that sentence. It goes when the sentence goes.
    @Published private(set) var offer: ProviderOffer?
    /// True while a press that found no sign-in waits for the owner to sign in in Chrome. The section then shows a
    /// waiting line and a Cancel button in place of the provider's button, and the account appears without a second
    /// press.
    @Published private(set) var waitingForSignIn = false
    /// True while an interactive CLI login (such as Antigravity's `agy acp --login`) is running.
    @Published private(set) var interactiveSignInActive = false
    /// Validated Google OAuth URL emitted by the interactive CLI login; survives popover close/reopen.
    @Published private(set) var interactiveAuthURL: URL?
    /// True after the owner submits a pasted code/link while the CLI finishes sign-in and fetches initial usage.
    @Published private(set) var submittingInteractiveCode = false
    /// Text bound to the popover's pasted code/callback URL field during interactive CLI sign-in.
    @Published var interactiveCodeInput = ""
    /// Inline validation error for an empty or multi-line paste; cleared on next valid submit or cancel.
    @Published private(set) var interactiveCodeError = ""
    /// True while the inline API-token paste panel (Vercel) is open; survives popover close/reopen.
    @Published private(set) var tokenSignInActive = false
    /// True while a submitted API token is being verified against the provider API.
    @Published private(set) var submittingToken = false
    /// Text bound to the popover's masked token input field; cleared immediately upon submit or cancel.
    @Published var tokenInput = ""
    /// Inline validation or rejection error shown inside the token paste panel.
    @Published private(set) var tokenError = ""
    /// The moment countdowns are computed against: set when the popover opens and after each read.
    @Published private(set) var clock: Date

    /// Set by ``ProviderHub``. Called when a press has finished, because the macOS prompt takes focus and
    /// closes the transient popover.
    var onShowRequested: (() -> Void)?

    private let source: QuotaSource
    private let now: () -> Date
    private let openInChrome: (URL) async -> ChromeOpening
    private let prepareIsolatedDirectory: () throws -> URL
    private let preparePersistentDirectory: (String, [String]) async throws -> URL
    private let openIsolatedInChrome: (URL, URL, Bool) async -> IsolatedChromeOpening
    private let terminateIsolatedChrome: (IsolatedChromeProcess?, URL) -> Void
    private let cleanupIsolatedDirectory: (URL, IsolatedChromeProcess?, Bool) -> Void
    private let openSettings: (URL) -> Bool
    private let openBrowserURL: (URL) -> Bool
    private let copyToPasteboard: (String) -> Void
    private let version: String
    private let recordDiagnostic: (UsageReadDiagnostic) -> Void
    /// How often the sign-in watch reads Chrome's cookie-file token.
    private let signInPollInterval: TimeInterval
    /// Explicit wait limit override (used by tests); `nil` lets persistent profiles use their own wait limit and
    /// defaults all other watches to 5 minutes.
    private let signInWaitLimitOverride: TimeInterval?
    /// Standard wait limit for non-persistent sign-in watches.
    private var signInWaitLimit: TimeInterval { signInWaitLimitOverride ?? 5 * 60 }

    private var task: Task<Void, Never>?
    private var refreshGeneration = 0
    private var press: Task<Void, Never>?
    /// A cancelled token or interactive sign-in task still draining; awaited by subsequent connect/refresh/remove calls.
    private var cancellingPress: Task<Void, Never>?
    private var cancellingPressGeneration = 0
    private var pressGeneration = 0
    private var activeWatchPress = false
    /// Whether the popover is currently open so a slow startup `restore()` can still run `willOpen()`'s refresh check.
    private var popoverOpen = false
    /// Active removal task so a subsequent connect or refresh waits for Disconnect to finish first.
    private var removal: Task<Void, Never>?
    private var removalGeneration = 0
    private var lastReadEnded: Date?
    /// True only while `onShowRequested` runs: the popover it reopens keeps the notice of the press.
    private var reopening = false
    /// The watch that waits for the owner's sign-in after a press found none; `nil` when none runs.
    private var signInWatch: Task<Void, Never>?
    /// Cancelled sign-in watch still draining (for example an in-flight persistent profile preparation holding `flock`),
    /// awaited before a subsequent persistent prepare starts.
    private var drainingSignInWatch: Task<Void, Never>?
    /// Monotonic token distinguishing isolated watch generations even when a persistent profile reuses one path.
    private var isolatedWatchGeneration: UInt64 = 0
    /// Isolated Chrome `--user-data-dir` currently watched by ``signInWatch``.
    private var activeIsolatedDirectory: URL?
    /// Whether ``activeIsolatedDirectory`` is a persistent named profile (never deleted on finish/cancel/timeout).
    private var activeIsolatedIsPersistent = false
    /// Kernel-verified handle of the isolated Chrome instance currently launched for ``activeIsolatedDirectory``.
    private var activeIsolatedProcess: IsolatedChromeProcess?
    /// Continuation feeding the pasted OAuth code/URL to an active interactive CLI sign-in.
    private var interactiveCodeContinuation: AsyncStream<String>.Continuation?
    /// Counts interactive sign-ins so a cancelled login's late callbacks cannot overwrite a newer attempt.
    private var interactiveGeneration = 0
    /// Counts token sign-in submissions so a cancelled verification never mutates a newer attempt.
    private var tokenGeneration = 0

    /// - Parameters:
    ///   - source: The owner of the provider's sign-ins.
    ///   - text: The section's words.
    ///   - now: The clock; tests pin it.
    ///   - openInChrome: Opens a URL in Google Chrome and reports how that went.
    ///   - openSettings: Opens a pane of System Settings and says whether macOS took the request.
    ///   - openBrowserURL: Opens an OAuth URL in the default browser; tests inject a stub.
    ///   - copyToPasteboard: Copies a link to the pasteboard; tests inject a stub.
    ///   - version: The app version for the log line.
    ///   - recordDiagnostic: Receives one diagnostic per logged event.
    init(source: QuotaSource, text: ProviderText,
         now: @escaping () -> Date = Date.init,
         openInChrome: @escaping (URL) async -> ChromeOpening = UsageModel.openInChrome,
         prepareIsolatedDirectory: @escaping () throws -> URL = {
             // Grace period prevents pruning another launching Chrome window before SingletonLock exists.
             IsolatedChromeSignIn.pruneStaleDirectories(maxAge: 60)
             return try IsolatedChromeSignIn.createDirectory()
         },
         preparePersistentDirectory: @escaping (String, [String]) async throws -> URL = { name, clearCookieHosts in
             IsolatedChromeSignIn.pruneStaleDirectories(maxAge: 60)
             return try await IsolatedChromeSignIn.preparePersistentDirectory(
                 named: name,
                 clearCookieHosts: clearCookieHosts
             )
         },
         openIsolatedInChrome: ((URL, URL, Bool) async -> IsolatedChromeOpening)? = nil,
         terminateIsolatedChrome: @escaping (IsolatedChromeProcess?, URL) -> Void = { process, dir in
             _ = IsolatedChromeSignIn.terminateIfOwning(process, userDataDirectory: dir)
         },
         cleanupIsolatedDirectory: @escaping (URL, IsolatedChromeProcess?, Bool) -> Void = { dir, process, delay in
             IsolatedChromeSignIn.removeDirectoryWhenUnlocked(
                 dir,
                 owningProcess: process,
                 initialDelay: delay ? .seconds(2) : .zero
             )
         },
         openSettings: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         openBrowserURL: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         copyToPasteboard: @escaping (String) -> Void = { text in
             let pasteboard = NSPasteboard.general
             pasteboard.clearContents()
             pasteboard.setString(text, forType: .string)
         },
         version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
         recordDiagnostic: @escaping (UsageReadDiagnostic) -> Void = { $0.log() },
         signInPollInterval: TimeInterval = 2,
         signInWaitLimit: TimeInterval? = nil) {
        self.id = text.logName
        self.source = source
        self.text = text
        self.now = now
        self.openInChrome = openInChrome
        self.prepareIsolatedDirectory = prepareIsolatedDirectory
        self.preparePersistentDirectory = preparePersistentDirectory
        let disableSessionRestore = source.isolatedSignInMode.isPersistent
        self.openIsolatedInChrome = openIsolatedInChrome ?? { url, dir, disableProtection in
            await IsolatedChromeSignIn.open(
                url,
                userDataDirectory: dir,
                disableUserDataDirCookieProtection: disableProtection,
                disableSessionRestore: disableSessionRestore
            )
        }
        self.terminateIsolatedChrome = terminateIsolatedChrome
        self.cleanupIsolatedDirectory = cleanupIsolatedDirectory
        self.openSettings = openSettings
        self.openBrowserURL = openBrowserURL
        self.copyToPasteboard = copyToPasteboard
        self.version = version
        self.recordDiagnostic = recordDiagnostic
        self.signInPollInterval = signInPollInterval
        self.signInWaitLimitOverride = signInWaitLimit
        clock = now()
    }

    /// When the cards that could be refreshed were retrieved, the oldest of them, shown at the end of the section.
    ///
    /// A card that could not be refreshed shows the date of its own last reading, so it is left out here, and a
    /// section with no other card shows no such line.
    var retrieved: Date? { cards.filter { problems[$0.id] == nil }.map(\.retrieved).min() }

    /// The line under the provider's button while its press runs: that it waits for a running refresh, then the
    /// provider's own progress text; `nil` while no press runs. ``ProviderSection`` draws it beside a spinner.
    var pressProgress: String? {
        guard pressing else { return nil }
        return pressWaits ? "Waiting for the refresh to finish…" : text.pressProgress
    }

    /// Whether the Continue button of an active interactive CLI sign-in can be pressed.
    var canSubmitInteractiveCode: Bool {
        interactiveCodeContinuation != nil
            && !interactiveCodeInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !submittingInteractiveCode
    }

    /// Whether the Continue button of an active API-token paste panel can be pressed.
    var canSubmitToken: Bool {
        tokenSignInActive
            && !tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !submittingToken
    }

    /// Whether the section draws the provider's own button: always before a sign-in is stored, always for a
    /// provider with several accounts, for a single account whose card only that button can repair (its
    /// sign-in ended, or the Keychain no longer releases it), because the card then tells the owner to press it,
    /// and while a stored sign-in has no card to show, because only a press brings one.
    var offersButton: Bool {
        !connected || cards.isEmpty || text.addHint != nil || problems.values.contains(where: \.needsPress)
            || (source.supportsTokenSignIn && problems.values.contains(.accessDenied))
    }

    /// The connections the Settings window can forget: one per card, one that forgets them all while there are several
    /// and the provider offers it, and for a provider that holds a sign-in without a card, one that forgets that
    /// sign-in, so that nothing stays stored that the popover cannot reach. The items that are not a card's carry
    /// the provider's id, which names no account. While a press runs the items are off: a removal chosen then would
    /// wait for the press and show nothing until it ended.
    var removals: [ProviderRemoval] {
        if connected, cards.isEmpty || text.removesWholeProvider {
            // The service goes as a whole, so any of its cards tells that its sign-in ended.
            return [ProviderRemoval(id: id, title: text.removeTitle(text.name), name: text.name,
                                    signInEnded: problems.values.contains(.signInEnded), enabled: !pressing)]
        }
        // The question has one line, so the line that tells two cards apart follows the title there.
        let each = cards.map { card in
            ProviderRemoval(id: card.id, title: text.removeTitle(card.subtitle.map { "\(card.title) · \($0)" } ?? card.title),
                            name: card.title.isEmpty ? text.name : card.title, detail: card.subtitle,
                            signInEnded: problems[card.id] == .signInEnded, enabled: !pressing)
        }
        guard cards.count > 1, let all = text.removeAllTitle else { return each }
        return each + [ProviderRemoval(id: id, title: all, enabled: !pressing)]
    }

    // MARK: Reads

    /// Shows what the provider has on record, without a request. Called once at launch by ``ProviderHub``.
    @discardableResult func restore() -> Task<Void, Never> {
        Task { [weak self, source] in
            let snapshot = await source.snapshot()
            guard let self else { return }
            self.show(snapshot)
            // If `--show` or an early menu-bar click opened the popover before restore finished, run the visit
            // refresh check now so providers with `refreshesAutomatically == false` (such as Antigravity) still read.
            if self.popoverOpen, self.connected, !self.text.refreshesAutomatically {
                self.maybeRefreshOnPopoverOpen()
            }
        }
    }

    /// The provider's button: reads the sign-in from Chrome, the only read that may show the Keychain prompt.
    ///
    /// A refresh that is still running cannot do what the press asks for, so the press waits for it to end and
    /// then runs; it never joins it. The section shows the press from the click on, also while it waits. When
    /// the press has finished, the popover is asked back on screen.
    ///
    /// - Returns: The press. Await it to observe when its result was applied.
    @discardableResult func connect() -> Task<Void, Never> {
        if let press, !activeWatchPress || waitingForSignIn { return press }
        // A watch from a press that found no sign-in is already reading Chrome for this provider, so a re-press
        // joins it rather than starting a second read.
        if let signInWatch { return signInWatch }
        if source.supportsInteractiveCodeSignIn { return startInteractiveSignIn() }
        if source.supportsTokenSignIn { return beginTokenSignIn() }
        return startPress(forWatch: false)
    }

    /// Opens the inline API-token paste panel (used by Vercel) without hitting the network until the owner submits.
    private func beginTokenSignIn() -> Task<Void, Never> {
        tokenSignInActive = true
        submittingToken = false
        tokenInput = ""
        tokenError = ""
        notice = ""
        offer = nil
        return Task {}
    }

    /// Validates and submits the pasted API Bearer token, clearing ``tokenInput`` immediately from UI memory.
    @discardableResult func submitToken() -> Task<Void, Never> {
        guard tokenSignInActive, !submittingToken else { return Task {} }
        guard let validated = VercelUsage.validatedToken(tokenInput) else {
            tokenError = "Paste a single-line Vercel API token."
            return Task {}
        }
        // Clear plaintext token from @Published UI state immediately before network verification begins.
        tokenInput = ""
        tokenError = ""
        submittingToken = true
        pressing = true
        busy = true
        let running = task
        let pendingRemoval = removal
        let drainingPress = cancellingPress
        pressWaits = running != nil || pendingRemoval != nil || drainingPress != nil
        tokenGeneration += 1
        let attempt = tokenGeneration
        let startedRemoval = removalGeneration

        let started = Task { [weak self, source] in
            await pendingRemoval?.value
            await drainingPress?.value
            await running?.value
            guard let self, self.tokenGeneration == attempt else { return }
            defer {
                if self.tokenGeneration == attempt {
                    self.press = nil
                    self.pressing = false
                    self.pressWaits = false
                    self.submittingToken = false
                    self.busy = self.task != nil
                }
            }
            self.pressWaits = false
            let begun = DispatchTime.now().uptimeNanoseconds
            let outcome = await source.connect(token: validated, now: self.now())
            guard self.tokenGeneration == attempt else {
                // Reconcile disk state only if no Disconnect/Remove ran after this attempt began.
                if !self.tokenSignInActive, self.removalGeneration == startedRemoval { self.show(outcome.snapshot) }
                return
            }
            self.show(outcome.snapshot)
            if !outcome.events.isEmpty { self.log(outcome.events, trigger: .signIn, since: begun) }
            if outcome.result != nil { self.lastReadEnded = self.now() }
            if case .connected = outcome.result {
                self.tokenSignInActive = false
                self.tokenError = ""
                self.settle(outcome.result)
                self.reopening = true
                self.onShowRequested?()
                self.reopening = false
            } else if case .problem(let problem) = outcome.result {
                self.tokenError = Self.pressCaption(for: problem, provider: self.text.name, button: self.text.button)
            } else {
                self.tokenSignInActive = false
                self.settle(outcome.result)
            }
        }
        press = started
        return started
    }

    /// Closes the inline API-token paste panel and cancels any in-flight verification.
    func cancelTokenSignIn() {
        guard tokenSignInActive || press != nil else { return }
        tokenGeneration += 1
        if let active = press {
            active.cancel()
            trackCancellingPress(active)
        }
        press = nil
        tokenSignInActive = false
        submittingToken = false
        tokenInput = ""
        tokenError = ""
        pressing = false
        pressWaits = false
        busy = task != nil
        notice = ""
        offer = nil
    }

    /// Opens the provider's token creation settings page in the default browser.
    func openTokenSettings() {
        if !openBrowserURL(text.signInURL) { notice = "Couldn’t open your browser." }
    }

    /// Starts an interactive CLI OAuth login (used by Antigravity) whose code-paste UI stays active across
    /// transient popover closes and reopens.
    private func startInteractiveSignIn() -> Task<Void, Never> {
        let running = task
        let pendingRemoval = removal
        let drainingPress = cancellingPress
        interactiveGeneration += 1
        let attempt = interactiveGeneration
        let startedRemoval = removalGeneration
        pressing = true
        busy = true
        pressWaits = running != nil || pendingRemoval != nil || drainingPress != nil
        interactiveSignInActive = true
        interactiveAuthURL = nil
        submittingInteractiveCode = false
        interactiveCodeInput = ""
        interactiveCodeError = ""
        notice = ""
        offer = nil

        var captured: AsyncStream<String>.Continuation?
        let stream = AsyncStream<String> { continuation in
            captured = continuation
        }
        interactiveCodeContinuation = captured

        let started = Task { [weak self, source] in
            await pendingRemoval?.value
            await drainingPress?.value
            await running?.value
            guard let self, self.interactiveGeneration == attempt else { return }
            defer {
                if self.interactiveGeneration == attempt {
                    self.press = nil
                    self.clearInteractiveState()
                }
            }
            self.pressWaits = false
            let begun = DispatchTime.now().uptimeNanoseconds
            let outcome = await source.connectInteractive(
                now: self.now(),
                prompt: { [weak self] url in
                    await MainActor.run { [weak self] in
                        guard let self, self.interactiveGeneration == attempt, self.interactiveSignInActive else { return }
                        self.interactiveAuthURL = url
                        // Waiting for the user to sign in and paste the code is idle, not a live refresh.
                        self.busy = false
                    }
                },
                pastedCode: stream
            )
            // If Cancel raced after credentials were already committed to disk, reconcile only when no Remove ran since.
            guard self.interactiveGeneration == attempt else {
                if !self.interactiveSignInActive, self.removalGeneration == startedRemoval { self.show(outcome.snapshot) }
                return
            }
            self.show(outcome.snapshot)
            if !outcome.events.isEmpty { self.log(outcome.events, trigger: .signIn, since: begun) }
            if outcome.result != nil { self.lastReadEnded = self.now() }
            self.clearInteractiveState()
            self.settle(outcome.result)
            if outcome.result != nil {
                self.reopening = true
                self.onShowRequested?()
                self.reopening = false
            }
        }
        press = started
        return started
    }

    /// Sends the pasted authorization code or callback URL to the running interactive CLI sign-in.
    func submitInteractiveCode() {
        guard interactiveSignInActive, let continuation = interactiveCodeContinuation else { return }
        guard let validated = AntigravityLogin.validatedCode(interactiveCodeInput) else {
            interactiveCodeError = "Paste a single-line code or callback link."
            return
        }
        interactiveCodeError = ""
        submittingInteractiveCode = true
        busy = true
        interactiveCodeContinuation = nil
        continuation.yield(validated)
        continuation.finish()
    }

    /// Stops an in-progress interactive CLI sign-in, terminating its child process and clearing the paste UI.
    func cancelInteractiveSignIn() {
        guard interactiveSignInActive || press != nil else { return }
        interactiveGeneration += 1
        interactiveCodeContinuation?.finish()
        interactiveCodeContinuation = nil
        if let active = press {
            active.cancel()
            trackCancellingPress(active)
        }
        press = nil
        clearInteractiveState()
        notice = ""
        offer = nil
    }

    /// Retains a cancelled sign-in task until it finishes draining so subsequent refresh/connect/remove serialize behind it.
    private func trackCancellingPress(_ cancelled: Task<Void, Never>) {
        let previous = cancellingPress
        cancellingPressGeneration += 1
        let generation = cancellingPressGeneration
        let draining = Task { [weak self] in
            await previous?.value
            await cancelled.value
            guard let self, self.cancellingPressGeneration == generation else { return }
            self.cancellingPress = nil
        }
        cancellingPress = draining
    }

    /// Opens the validated OAuth authorization URL in the default browser.
    func openInteractiveAuthURL() {
        guard let url = interactiveAuthURL else { return }
        if !openBrowserURL(url) { notice = "Couldn’t open your browser." }
    }

    /// Copies the validated OAuth authorization URL to the system pasteboard.
    func copyInteractiveAuthURL() {
        guard let url = interactiveAuthURL else { return }
        copyToPasteboard(url.absoluteString)
    }

    private func clearInteractiveState() {
        interactiveCodeContinuation?.finish()
        interactiveCodeContinuation = nil
        interactiveSignInActive = false
        interactiveAuthURL = nil
        submittingInteractiveCode = false
        interactiveCodeInput = ""
        interactiveCodeError = ""
        pressing = false
        pressWaits = false
        busy = task != nil
    }

    /// Reads the sign-ins from Chrome as the section's press: it waits for a running refresh, and while it runs a
    /// refresh joins it, a removal waits for it and the Accounts pane's buttons are off. Called by ``connect()`` for the
    /// owner's press, and by ``watchForSignIn(baseline:)`` each time Chrome has written its cookie files.
    ///
    /// - Parameter forWatch: Whether the sign-in watch started the read. Its result then keeps the wait going or
    ///   ends it. An owner's press that finds no sign-in starts the wait instead.
    /// - Returns: The press. Await it to observe when its result was applied.
    private func startPress(forWatch: Bool) -> Task<Void, Never> {
        let running = task
        let pendingRemoval = removal
        let priorPress = press
        pressGeneration += 1
        let token = pressGeneration
        activeWatchPress = forWatch
        // The click shows at once: a press that waits for a running read would otherwise look like no press.
        pressing = true
        busy = true
        pressWaits = running != nil || pendingRemoval != nil || priorPress != nil
        let started = Task { [weak self, source] in
            await pendingRemoval?.value
            await running?.value
            await priorPress?.value
            guard let self else { return }
            defer {
                if self.pressGeneration == token {
                    self.press = nil
                    self.activeWatchPress = false
                    self.pressWaits = false
                    self.pressing = false
                    self.busy = self.task != nil
                }
            }
            // If the owner pressed Cancel while this watch press was queued behind a refresh/removal, stop before Chrome.
            if forWatch, !self.waitingForSignIn || Task.isCancelled { return }
            if self.pressGeneration == token { self.pressWaits = false }
            // The watch's baseline is taken before the read, so a sign-in Chrome saves while the read runs still
            // changes the token the watch compares against. The watch takes its own token before each of its reads.
            var baseline: String?
            // Persistent isolated profiles take their own post-clear stamp baseline inside the dedicated profile, so
            // skip scanning main Chrome's cookie-file metadata on Add Account.
            if !forWatch, !self.source.isolatedSignInMode.isPersistent { baseline = await source.signInStamp() }
            let begun = DispatchTime.now().uptimeNanoseconds
            let outcome = await source.connect(now: self.now())
            self.show(outcome.snapshot)
            self.log(outcome.events, trigger: .signIn, since: begun)
            self.lastReadEnded = self.now()
            if self.pressGeneration == token {
                self.pressing = false
                self.busy = self.task != nil
            }
            if forWatch {
                // Cancel while the read ran: its accounts are shown above, and the wait stays ended.
                guard self.waitingForSignIn else { return }
                // Chrome's write was not the sign-in MyUsage waits for, so the watch keeps going.
                if case .noSignIn = outcome.result { return }
                self.finishWaiting(settling: outcome.result)
                return
            }
            if outcome.launchIsolatedSignIn {
                switch self.source.isolatedSignInMode {
                case .ephemeral:
                    do {
                        let isolatedDir = try self.prepareIsolatedDirectory()
                        // Leave macOS focus with the launching isolated Chrome window instead of reactivating MyUsage.
                        self.beginWaitingForIsolatedSignIn(
                            in: isolatedDir,
                            waitLimit: self.signInWaitLimit,
                            isPersistent: false,
                            initialStamp: nil
                        )
                    } catch {
                        let code = storeErrorCode(error)
                        self.log([ProviderEvent(account: nil, code: .unexpected, detail: "error=\(code)")],
                                 trigger: .signIn, since: begun)
                        self.settle(.unexpected(code: code))
                        self.reopening = true
                        self.onShowRequested?()
                        self.reopening = false
                    }
                case .persistent(let name, let clearCookieHosts, let persistentWaitLimit):
                    let effectiveWaitLimit = self.signInWaitLimitOverride ?? persistentWaitLimit
                    self.beginWaitingForPersistentIsolatedSignIn(
                        name: name,
                        clearCookieHosts: clearCookieHosts,
                        waitLimit: effectiveWaitLimit,
                        begun: begun
                    )
                }
                return
            }
            // A press that found no sign-in opens the page in Chrome and watches for the owner to sign in there, so
            // the account appears without a second press. A store with no cookie file to watch keeps the old step.
            if case .noSignIn = outcome.result, let baseline {
                self.beginWaitingForSignIn(baseline: baseline)
                self.reopening = true
                self.onShowRequested?()
                self.reopening = false
                return
            }
            self.settle(outcome.result)
            // The macOS prompt closed the popover; show the result without another click.
            self.reopening = true
            self.onShowRequested?()
            self.reopening = false
        }
        press = started
        return started
    }

    /// Shows the waiting line and starts the watch for the owner's sign-in. Called by the owner's press when it found
    /// no sign-in and the cookie store had a file to watch.
    ///
    /// - Parameter baseline: The store's token from before the press read Chrome.
    private func beginWaitingForSignIn(baseline: String) {
        waitingForSignIn = true
        notice = ""
        offer = nil
        signInWatch = Task { [weak self] in
            await self?.watchForSignIn(baseline: baseline)
        }
    }

    /// Reads Chrome's cookie-file token every ``signInPollInterval`` and, each time it changes, does one real read
    /// to see whether the sign-in is there. It ends on the first read that stores an account or hits a problem, when
    /// the owner cancels, or after ``signInWaitLimit``.
    ///
    /// The token read looks at file sizes and times only, so the loop touches no cookie and shows no Keychain
    /// prompt between the owner's writes; a cookie is read only when Chrome has written something new.
    private func watchForSignIn(baseline: String) async {
        // Opening the page is best-effort: the owner can open it themselves, and the watch still catches the sign-in.
        _ = await openInChrome(text.signInURL)
        var seen: String? = baseline
        // The wait is a real-time cap, so it reads a monotonic clock, not the model's injectable one.
        let deadline = ContinuousClock.now + .seconds(signInWaitLimit)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: UInt64(signInPollInterval * 1_000_000_000))
            guard !Task.isCancelled else { return }
            let current = await source.signInStamp()
            guard !Task.isCancelled, waitingForSignIn else { return }
            guard current != seen else { continue }
            seen = current
            // Chrome wrote something: one read, run as a press so that it never overlaps a refresh or a removal. It
            // is its own task, so Cancel does not stop it halfway: what it stores is shown.
            await startPress(forWatch: true).value
            // That read ended the wait, or Cancel did while it ran.
            guard !Task.isCancelled, waitingForSignIn else { return }
        }
        if !Task.isCancelled { finishWaitingTimedOut() }
    }

    /// Ends the wait with a read's result: the section shows what the press came to, as after an ordinary press.
    private func finishWaiting(settling result: ConnectResult?) {
        isolatedWatchGeneration &+= 1
        waitingForSignIn = false
        signInWatch = nil
        // Clear isolated ownership immediately so a Cancel call between here and `watchIsolatedSignIn`'s defer cannot
        // invoke a second `cleanupIsolatedDirectory` with `owningProcess: nil`.
        activeIsolatedDirectory = nil
        activeIsolatedProcess = nil
        activeIsolatedIsPersistent = false
        settle(result)
        reopening = true
        onShowRequested?()
        reopening = false
    }

    /// Ends the wait after the limit: the section shows the old step, so a later press still works.
    private func finishWaitingTimedOut() {
        isolatedWatchGeneration &+= 1
        waitingForSignIn = false
        signInWatch = nil
        activeIsolatedDirectory = nil
        activeIsolatedProcess = nil
        activeIsolatedIsPersistent = false
        if source.isolatedSignInMode.isPersistent {
            notice = "MyUsage didn’t find a \(text.name) sign-in in its dedicated Chrome profile. Press \(text.button) to try again."
            offer = nil
        } else {
            notice = "MyUsage didn’t find a \(text.name) sign-in in Chrome. Sign in there, then press \(text.button)."
            offer = .signIn
        }
    }

    /// Launches an ephemeral isolated Chrome `--user-data-dir` window and watches ONLY that directory's cookie
    /// database so the owner can sign in to an additional account without logging out existing Chrome sessions.
    private func beginWaitingForIsolatedSignIn(
        in directory: URL,
        waitLimit: TimeInterval,
        isPersistent: Bool,
        initialStamp: String?
    ) {
        isolatedWatchGeneration &+= 1
        let watchToken = isolatedWatchGeneration
        waitingForSignIn = true
        activeIsolatedDirectory = directory
        activeIsolatedProcess = nil
        activeIsolatedIsPersistent = isPersistent
        notice = ""
        offer = nil
        signInWatch = Task { [weak self] in
            await self?.watchIsolatedSignIn(
                in: directory,
                watchToken: watchToken,
                waitLimit: waitLimit,
                isPersistent: isPersistent,
                initialStamp: initialStamp
            )
        }
    }

    /// Prepares a named persistent Chrome profile off the main actor (awaiting any draining watch, terminating any
    /// lingering dedicated Chrome, clearing only target site cookies, and syncing 1Password Native Messaging), then
    /// captures the post-clear stamp baseline and launches the persistent Chrome window.
    private func beginWaitingForPersistentIsolatedSignIn(
        name: String,
        clearCookieHosts: [String],
        waitLimit: TimeInterval,
        begun: UInt64
    ) {
        let priorWatch = drainingSignInWatch
        drainingSignInWatch = nil
        isolatedWatchGeneration &+= 1
        let watchToken = isolatedWatchGeneration
        waitingForSignIn = true
        activeIsolatedDirectory = nil
        activeIsolatedProcess = nil
        activeIsolatedIsPersistent = true
        notice = ""
        offer = nil
        signInWatch = Task { [weak self] in
            await priorWatch?.value
            guard let self, !Task.isCancelled, self.waitingForSignIn, self.isolatedWatchGeneration == watchToken else {
                return
            }
            let isolatedDir: URL
            do {
                isolatedDir = try await self.preparePersistentDirectory(name, clearCookieHosts)
            } catch {
                guard !Task.isCancelled, self.isolatedWatchGeneration == watchToken else { return }
                let code = storeErrorCode(error)
                self.isolatedWatchGeneration &+= 1
                self.waitingForSignIn = false
                self.signInWatch = nil
                self.activeIsolatedDirectory = nil
                self.activeIsolatedProcess = nil
                self.activeIsolatedIsPersistent = false
                self.log([ProviderEvent(account: nil, code: .unexpected, detail: "error=\(code)")],
                         trigger: .signIn, since: begun)
                self.settle(.unexpected(code: code))
                self.reopening = true
                self.onShowRequested?()
                self.reopening = false
                return
            }
            guard !Task.isCancelled, self.waitingForSignIn, self.isolatedWatchGeneration == watchToken else { return }
            self.activeIsolatedDirectory = isolatedDir
            let initialStamp = await self.source.isolatedSignInStamp(in: isolatedDir)
            guard !Task.isCancelled, self.waitingForSignIn, self.isolatedWatchGeneration == watchToken else { return }
            await self.watchIsolatedSignIn(
                in: isolatedDir,
                watchToken: watchToken,
                waitLimit: waitLimit,
                isPersistent: true,
                initialStamp: initialStamp
            )
        }
    }

    private func watchIsolatedSignIn(
        in directory: URL,
        watchToken: UInt64,
        waitLimit: TimeInterval,
        isPersistent: Bool,
        initialStamp: String?
    ) async {
        var delayCleanup = false
        var launchedProcess: IsolatedChromeProcess? = nil
        defer {
            if isolatedWatchGeneration == watchToken {
                activeIsolatedDirectory = nil
                activeIsolatedProcess = nil
                activeIsolatedIsPersistent = false
            }
            if !isPersistent {
                cleanupIsolatedDirectory(directory, launchedProcess, delayCleanup)
            }
        }
        guard !Task.isCancelled, waitingForSignIn, isolatedWatchGeneration == watchToken else { return }
        // Delay cleanup if Chrome begins booting (including cancel mid-launch) so Chrome can claim/release SingletonLock.
        delayCleanup = true
        let launchResult = await openIsolatedInChrome(
            text.signInURL,
            directory,
            source.needsLegacyCookieEncryptionForIsolatedSignIn
        )
        switch launchResult {
        case .notInstalled, .failed:
            delayCleanup = false
        case .opened(let process):
            // Retain the launched handle even across mid-launch cancellation so cleanup never deletes the directory
            // while a slow cold-boot Chrome process is still alive before creating `SingletonLock`.
            launchedProcess = process
        }
        guard !Task.isCancelled, waitingForSignIn, isolatedWatchGeneration == watchToken else { return }
        switch launchResult {
        case .opened(let process):
            activeIsolatedProcess = process
        case .notInstalled:
            isolatedWatchGeneration &+= 1
            waitingForSignIn = false
            signInWatch = nil
            activeIsolatedDirectory = nil
            activeIsolatedProcess = nil
            activeIsolatedIsPersistent = false
            notice = "Google Chrome isn’t installed."
            reopening = true
            onShowRequested?()
            reopening = false
            return
        case .failed:
            isolatedWatchGeneration &+= 1
            waitingForSignIn = false
            signInWatch = nil
            activeIsolatedDirectory = nil
            activeIsolatedProcess = nil
            activeIsolatedIsPersistent = false
            notice = "Couldn’t open Google Chrome."
            reopening = true
            onShowRequested?()
            reopening = false
            return
        }
        var seen: String? = initialStamp
        let deadline = ContinuousClock.now + .seconds(waitLimit)
        while !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(nanoseconds: UInt64(signInPollInterval * 1_000_000_000))
            guard !Task.isCancelled, waitingForSignIn, isolatedWatchGeneration == watchToken else { return }
            let current = await source.isolatedSignInStamp(in: directory)
            guard !Task.isCancelled, waitingForSignIn, isolatedWatchGeneration == watchToken else { return }
            guard current != nil, current != seen else { continue }
            let latched = await startIsolatedWatchPress(in: directory, watchToken: watchToken).value
            if latched { seen = current }
            guard !Task.isCancelled, waitingForSignIn, isolatedWatchGeneration == watchToken else { return }
        }
        if !Task.isCancelled, waitingForSignIn, isolatedWatchGeneration == watchToken { finishWaitingTimedOut() }
    }

    /// Performs one serialized sign-in check inside `directory` for ``watchIsolatedSignIn(in:watchToken:waitLimit:isPersistent:initialStamp:)``.
    ///
    /// Returns `true` when the observed stamp settled (clean empty or completed sign-in) and `false` when a
    /// transient read failure asked the watcher to retry the same stamp on the next poll.
    private func startIsolatedWatchPress(in directory: URL, watchToken: UInt64) -> Task<Bool, Never> {
        let running = task
        let pendingRemoval = removal
        let priorPress = press
        pressGeneration += 1
        let token = pressGeneration
        activeWatchPress = true
        pressing = true
        busy = true
        pressWaits = running != nil || pendingRemoval != nil || priorPress != nil
        let started = Task<Bool, Never> { [weak self, source] in
            await pendingRemoval?.value
            await running?.value
            await priorPress?.value
            guard let self else { return true }
            defer {
                if self.pressGeneration == token {
                    self.press = nil
                    self.activeWatchPress = false
                    self.pressWaits = false
                    self.pressing = false
                    self.busy = self.task != nil
                }
            }
            // Recheck watch generation after queued waits so Cancel or a newer persistent launch never lets a
            // superseded child read the profile or terminate the newer launch's Chrome instance.
            guard self.waitingForSignIn, self.isolatedWatchGeneration == watchToken, !Task.isCancelled else { return true }
            if self.pressGeneration == token { self.pressWaits = false }
            let begun = DispatchTime.now().uptimeNanoseconds
            let outcome = await source.connectIsolated(in: directory, now: self.now())
            self.show(outcome.snapshot)
            if !outcome.events.isEmpty { self.log(outcome.events, trigger: .signIn, since: begun) }
            self.lastReadEnded = self.now()
            if self.pressGeneration == token {
                self.pressing = false
                self.busy = self.task != nil
            }
            guard self.waitingForSignIn, self.isolatedWatchGeneration == watchToken else { return true }
            if case .noSignIn = outcome.result { return true }
            if outcome.launchIsolatedSignIn {
                // Retryable transient partial read: do not latch `seen` so the next poll retries the settled directory.
                if case .unexpected = outcome.result { return false }
                return true
            }
            // Close ONLY the verified isolated Chrome instance after a sign-in is captured (`.added` or `.renewed`)
            // because `finishWaiting` ends the watch immediately and leaves no retry handle for an open window.
            if case .added = outcome.result {
                let process = self.activeIsolatedProcess
                self.activeIsolatedProcess = nil
                self.terminateIsolatedChrome(process, directory)
            } else if case .renewed = outcome.result {
                let process = self.activeIsolatedProcess
                self.activeIsolatedProcess = nil
                self.terminateIsolatedChrome(process, directory)
            }
            self.finishWaiting(settling: outcome.result)
            return true
        }
        press = Task { _ = await started.value }
        return started
    }

    /// Stops waiting for a sign-in and clears the waiting line. Called by the section's Cancel button.
    func cancelWaiting() {
        let activeWatch = signInWatch
        let wasPersistent = activeIsolatedIsPersistent
        isolatedWatchGeneration &+= 1
        signInWatch?.cancel()
        if wasPersistent, let activeWatch {
            drainingSignInWatch = activeWatch
        }
        signInWatch = nil
        // Clear ownership immediately so queued watch presses exit before touching Chrome; let `watchIsolatedSignIn`
        // clean up ephemeral `dir` in its defer once any in-flight isolated read finishes (or clean up now if no watch runs).
        if let dir = activeIsolatedDirectory {
            let process = activeIsolatedProcess
            activeIsolatedDirectory = nil
            activeIsolatedProcess = nil
            if !wasPersistent, activeWatch == nil {
                cleanupIsolatedDirectory(dir, process, false)
            }
        }
        activeIsolatedIsPersistent = false
        waitingForSignIn = false
        notice = ""
        offer = nil
    }

    /// Refresh, pressed by the owner.
    @discardableResult func refresh() -> Task<Void, Never>? { read(.refresh) }

    /// One read by the schedule, at launch or after the Mac woke.
    @discardableResult func scheduledRead() -> Task<Void, Never>? {
        guard text.refreshesAutomatically else { return nil }
        return read(.scheduled)
    }

    /// Starts a visit: the notice of the last visit and the step it offered go, and a reading older than a
    /// minute is read again (only for providers that refresh automatically).
    func willOpen() {
        popoverOpen = true
        clock = now()
        // The popover that comes back after a press shows what that press came to, and an interactive CLI or token
        // sign-in must survive the popover closing while the owner visits their browser.
        guard !reopening, !interactiveSignInActive, !tokenSignInActive else { return }
        notice = ""
        // The offered step belongs to that sentence: alone it would be a button that nothing explains.
        offer = nil
        maybeRefreshOnPopoverOpen()
    }

    /// Records that the popover closed so a delayed startup restore does not trigger a popover-open read later.
    func didClose() {
        popoverOpen = false
    }

    private func maybeRefreshOnPopoverOpen() {
        if text.refreshesAutomatically {
            if let lastReadEnded {
                let elapsed = now().timeIntervalSince(lastReadEnded)
                if elapsed >= 0, elapsed < Self.freshness { return }
            }
            read(.popover)
        } else if let interval = text.popoverRefreshInterval {
            // Refresh immediately if any meter expired since the last read attempt; otherwise enforce `interval`
            // so a failed offline refresh cannot re-run on every rapid reopen.
            let expiredSinceLastRead = cards.contains { card in
                card.lines.contains { line in
                    guard case .meter(_, _, _, let ends, _, _, _) = line, let ends else { return false }
                    return ends <= clock && (lastReadEnded.map { ends > $0 } ?? true)
                }
            }
            if !expiredSinceLastRead, let lastReadEnded {
                let elapsed = now().timeIntervalSince(lastReadEnded)
                if elapsed >= 0, elapsed < interval { return }
            }
            read(.popover)
        }
    }

    /// One catch-up read after the Mac wakes, when the last read is older than `interval`.
    @discardableResult func didWake(interval: TimeInterval) -> Task<Void, Never>? {
        guard text.refreshesAutomatically else { return nil }
        if let lastReadEnded {
            let elapsed = now().timeIntervalSince(lastReadEnded)
            if elapsed >= 0, elapsed < interval { return nil }
        }
        return read(.scheduled)
    }

    /// Reads every stored account with its stored sign-in, or joins the read that is running.
    ///
    /// - Returns: The read, or `nil` when the provider is not connected: without a stored sign-in nothing may
    ///   be read before the owner presses the provider's button.
    @discardableResult private func read(_ trigger: ReadTrigger) -> Task<Void, Never>? {
        guard connected else { return nil }
        // One read at a time: a press reads everything a refresh would, so a refresh joins it.
        if let press { return press }
        if let task { return task }
        let pendingRemoval = removal
        let drainingPress = cancellingPress
        let startedRemoval = removalGeneration
        refreshGeneration += 1
        let token = refreshGeneration
        busy = true
        let started = Task { [weak self, source] in
            defer {
                if let self, self.refreshGeneration == token {
                    self.task = nil
                    // A press that waited for this read keeps the section busy.
                    if self.press == nil { self.busy = false }
                }
            }
            await pendingRemoval?.value
            await drainingPress?.value
            guard let self, !Task.isCancelled, self.removalGeneration == startedRemoval, self.connected else { return }
            let begun = DispatchTime.now().uptimeNanoseconds
            let outcome = await source.refresh(trigger, now: self.now()) { [weak self] snapshot in
                guard let self, !Task.isCancelled, self.removalGeneration == startedRemoval else { return }
                // Each account's card changes as soon as its own read has ended.
                self.show(snapshot)
            }
            guard !Task.isCancelled else { return }
            if self.removalGeneration == startedRemoval {
                self.show(outcome.snapshot)
            } else if self.removal == nil {
                // One account was removed during a multi-account refresh: reload the authoritative snapshot so
                // remaining accounts still display their newly refreshed cards without resurrecting the removed one.
                let currentRemoval = self.removalGeneration
                let latest = await source.snapshot()
                guard !Task.isCancelled, self.removalGeneration == currentRemoval else { return }
                self.show(latest)
            }
            self.log(outcome.events, trigger: trigger, since: begun)
            if self.connected { self.lastReadEnded = self.now() }
        }
        task = started
        return started
    }

    // MARK: Accounts

    /// Forgets one card and its sign-in. Called by the Accounts pane's Remove… and Disconnect… buttons.
    ///
    /// A press that is still running would store the account again when it ends, so the removal waits for that
    /// press: what the owner chose last is what stays. When the Keychain keeps the sign-in the account stays
    /// too, the pane and the section say so, and one log line names the Keychain's status. The popover is not asked
    /// back: the owner is in the Settings window, and it would take the keyboard away from there.
    @discardableResult func remove(_ id: String) -> Task<Void, Never> {
        // Cancel an interactive CLI or token sign-in right away so Disconnect never stalls waiting for input.
        let runningPress = press
        if interactiveSignInActive { cancelInteractiveSignIn() }
        if tokenSignInActive { cancelTokenSignIn() }
        let drainingPress = cancellingPress
        // Cancel an in-flight CLI or whole-provider refresh so its subprocess stops before credentials are removed.
        let runningRefresh = task
        let cancelsRefresh = source.supportsInteractiveCodeSignIn || text.removesWholeProvider
        if cancelsRefresh { runningRefresh?.cancel() }
        let priorRemoval = removal
        removalGeneration += 1
        let token = removalGeneration
        let started = Task { [weak self, source] in
            await priorRemoval?.value
            await runningPress?.value
            await drainingPress?.value
            if cancelsRefresh { await runningRefresh?.value }
            let begun = DispatchTime.now().uptimeNanoseconds
            let outcome = await source.remove(id)
            guard let self else { return }
            if self.removalGeneration == token { self.removal = nil }
            self.show(outcome.snapshot)
            self.offer = nil
            if let kept = outcome.kept {
                self.log([kept], trigger: .remove, since: begun)
                self.notice = self.text.removalFailed
            } else {
                self.notice = ""
            }
        }
        removal = started
        return started
    }

    /// Opens the provider's sign-in page (or CLI install guide for interactive CLI providers). Called by the section's
    /// offered Sign In / Install button.
    @discardableResult func signIn() -> Task<Void, Never> {
        if source.supportsInteractiveCodeSignIn || text.usesDefaultBrowserForSignIn {
            if !openBrowserURL(text.signInURL) { notice = "Couldn’t open your browser." }
            return Task {}
        }
        return Task { [weak self] in
            guard let self else { return }
            switch await self.openInChrome(self.text.signInURL) {
            case .opened: break
            case .notInstalled: self.notice = "Google Chrome isn’t installed."
            case .failed: self.notice = "Couldn’t open Google Chrome."
            }
        }
    }

    /// Opens the service's own page in Google Chrome (for Chrome-backed providers) or the default browser (for CLI
    /// and token-authenticated providers). Called by the section's link.
    ///
    /// - Returns: The opening, or `nil` for a provider without a page. Await it to observe the notice it may set.
    @discardableResult func openDashboard() -> Task<Void, Never>? {
        guard let url = text.dashboardURL else { return nil }
        if source.supportsInteractiveCodeSignIn || source.supportsTokenSignIn || text.usesDefaultBrowserForSignIn {
            if !openBrowserURL(url) { notice = "Couldn’t open your browser." }
            return Task {}
        }
        return Task { [weak self] in
            guard let self else { return }
            switch await self.openInChrome(url) {
            case .opened: break
            case .notInstalled: self.notice = "Google Chrome isn’t installed."
            case .failed: self.notice = "Couldn’t open Google Chrome."
            }
        }
    }

    /// Opens the Files & Folders pane of System Settings. Called by the section's Open System Settings button.
    func openChromeDataSettings() {
        if !openSettings(UsageModel.filesAndFoldersSettingsURL) { notice = "Couldn’t open System Settings." }
    }

    // MARK: Presentation

    private func show(_ snapshot: ProviderSnapshot) {
        cards = snapshot.cards
        problems = snapshot.problems
        connected = snapshot.connected
        clock = now()
    }

    /// Turns the result of a press into the section's notice and the button it offers.
    private func settle(_ result: ConnectResult?) {
        guard let result else { return }
        offer = nil
        switch result {
        case .added(let count, let overLimit, let unchecked):
            notice = (count == 1 ? "Added 1 account." : "Added \(count) accounts.")
                + (overLimit > 0 ? " \(overLimit) more \(overLimit == 1 ? "was" : "were") not added: the limit is \(ProviderLimits.accounts) accounts." : "")
                + Self.uncheckedText(unchecked)
        case .overLimit:
            notice = "No account was added: the limit is \(ProviderLimits.accounts) accounts. Remove one, then press \(text.button)."
        case .renewed(let count, let unchecked):
            notice = "No new account was found. The sign-in of \(count) account\(count == 1 ? "" : "s") was renewed."
                + Self.uncheckedText(unchecked)
        case .connected:
            notice = ""
        case .problem(let problem):
            notice = Self.pressCaption(for: problem, provider: text.name, button: text.button)
            if case .unavailable(let status) = problem,
               status == AntigravityUsage.cliMissing || status == CodeRabbitCLIUsage.cliMissing {
                offer = .signIn
            }
        case .signInEnded:
            if source.isolatedSignInMode.isPersistent {
                notice = "Sign-in ended. Press \(text.button) to sign in again in MyUsage’s dedicated Chrome profile."
            } else {
                notice = "The \(text.name) sign-in in Chrome has ended. Sign in again in Chrome, then press \(text.button)."
                offer = .signIn
            }
        case .noReadableOrganization:
            let host = text.signInURL.host ?? text.signInURL.absoluteString
            notice = "This sign-in has no \(text.name) organization whose billing it can read. Create one at \(host), or sign in to the account that has one."
        case .noSignIn:
            if source.isolatedSignInMode.isPersistent {
                notice = "No \(text.name) sign-in was found in MyUsage’s dedicated Chrome profile. Press \(text.button) to try again."
            } else {
                notice = "No \(text.name) sign-in was found in Chrome. Sign in there, then press \(text.button)."
                offer = .signIn
            }
        case .permissionNeeded:
            notice = "MyUsage needs your permission to read the \(text.name) sign-in from Chrome. Press \(text.button) and choose Always Allow."
        case .chromeDataBlocked:
            notice = "macOS blocked MyUsage from Google Chrome’s data. In System Settings, open Privacy & Security, then Files & Folders, and turn on Google Chrome under MyUsage."
            offer = .openSystemSettings
        case .unexpected(let code):
            notice = Self.pressCaption(for: .unexpected(code: code), provider: text.name, button: text.button)
        }
    }

    private static func uncheckedText(_ count: Int) -> String {
        count > 0 ? " \(count) sign-in\(count == 1 ? "" : "s") could not be checked." : ""
    }

    /// The one sentence under a card that could not be refreshed, saying what to do next.
    ///
    /// - Parameters:
    ///   - problem: Why the card could not be refreshed.
    ///   - provider: The provider's name, such as `Muse`.
    ///   - button: The title of the provider's button.
    static func caption(for problem: QuotaProblem, provider: String, button: String) -> String {
        // Antigravity and Vercel have their own auth mechanisms, so Chrome wording would be wrong for them.
        if provider == ClaudeConsole.text.name,
           let sentence = ClaudeConsole.caption(for: problem, button: button, pressed: false) { return sentence }
        if provider == CodeRabbitCLIUsage.text.name,
           let sentence = CodeRabbitCLIUsage.caption(for: problem, button: button, pressed: false) { return sentence }
        if provider == AntigravityUsage.text.name,
           let sentence = AntigravityUsage.caption(for: problem, button: button, pressed: false) { return sentence }
        if provider == VercelUsage.text.name,
           let sentence = VercelUsage.caption(for: problem, button: button, pressed: false) { return sentence }
        if provider == OpenAIUsage.text.name,
           let sentence = OpenAIUsage.caption(for: problem, button: button, pressed: false) { return sentence }
        switch problem {
        case .signInEnded:
            return "Sign-in ended. Sign in in Chrome, then press \(button)."
        case .accessDenied:
            return "This sign-in cannot read billing. Ask the organization’s owner for billing access, or remove this account."
        case .formatChanged(let rule):
            return "\(provider) changed its data. MyUsage needs an update. Rule: \(rule)"
        case .unavailable:
            return "\(provider) couldn’t be read right now. Showing the last reading. Press Refresh to try again later."
        case .offline:
            return "Couldn’t reach \(provider). Showing the last reading. Check the connection, then press Refresh."
        case .keychainLocked:
            // Refresh helps only once the login keychain is unlocked, so the sentence says that step first.
            return "The Keychain didn’t release this sign-in. Showing the last reading. Unlock the login keychain and press Refresh, or press \(button) to read it from Chrome again."
        case .unexpected:
            return "Unexpected error. The log has the details. Press Refresh to try again."
        }
    }

    /// The one sentence under the provider's button when a press could not read, saying what to do next.
    ///
    /// It differs from ``caption(for:provider:button:)`` where a card's sentence would be wrong after a press:
    /// there may be no reading to show yet, and the way to try again is the button, not Refresh.
    ///
    /// - Parameters:
    ///   - problem: Why the press could not read.
    ///   - provider: The provider's name, such as `Muse`.
    ///   - button: The title of the provider's button.
    static func pressCaption(for problem: QuotaProblem, provider: String, button: String) -> String {
        if provider == ClaudeConsole.text.name,
           let sentence = ClaudeConsole.caption(for: problem, button: button, pressed: true) { return sentence }
        if provider == CodeRabbitCLIUsage.text.name,
           let sentence = CodeRabbitCLIUsage.caption(for: problem, button: button, pressed: true) { return sentence }
        if provider == AntigravityUsage.text.name,
           let sentence = AntigravityUsage.caption(for: problem, button: button, pressed: true) { return sentence }
        if provider == VercelUsage.text.name,
           let sentence = VercelUsage.caption(for: problem, button: button, pressed: true) { return sentence }
        if provider == OpenAIUsage.text.name,
           let sentence = OpenAIUsage.caption(for: problem, button: button, pressed: true) { return sentence }
        switch problem {
        case .offline:
            return "Couldn’t reach \(provider). Check the connection, then press \(button) again."
        case .unavailable(let status):
            return "\(provider) didn’t answer the request (\(status)). Press \(button) again later."
        case .unexpected:
            return "Unexpected error. The log has the details. Press \(button) to try again."
        case .signInEnded, .accessDenied, .formatChanged, .keychainLocked:
            return caption(for: problem, provider: provider, button: button)
        }
    }

    /// Writes one log line per event of a read. Every field is a code or a number.
    private func log(_ events: [ProviderEvent], trigger: ReadTrigger, since begun: UInt64) {
        let elapsed = (DispatchTime.now().uptimeNanoseconds - begun) / 1_000_000
        let requestID = UUID()
        for event in events {
            recordDiagnostic(UsageReadDiagnostic(trigger: trigger, outcome: event.code, detail: event.detail,
                                                 durationMilliseconds: elapsed, requestID: requestID, version: version,
                                                 provider: text.logName, account: event.account))
        }
    }
}

// MARK: - All new providers together

/// Owns the models of the providers other than CodeRabbit and reads them on a schedule.
///
/// `AppDelegate` creates it beside ``UsageModel`` and calls it at the same moments: once at launch, when the
/// popover opens, and when the owner presses Refresh. It keeps its own 30-minute schedule and its own wake rule,
/// so ``UsageModel`` stays as it is.
@MainActor final class ProviderHub: ObservableObject {
    /// How often the background schedule reads, and how old the last read may be before a wake triggers one.
    static let refreshInterval: TimeInterval = 30 * 60
    /// The room the popover leaves between itself and the edges of the screen.
    static let screenMargin: CGFloat = 120
    /// The height of the popover's header and footer, which do not scroll.
    static let chromeHeight: CGFloat = 100
    /// The sections never get less room than this, however small the screen.
    static let smallestSectionsHeight: CGFloat = 240

    let models: [ProviderModel]
    /// The visible height of the main screen, set by `AppDelegate` each time the popover opens.
    @Published var visibleHeight: CGFloat?

    /// Set by `AppDelegate`: shows the popover again after a press.
    var onShowRequested: (() -> Void)? {
        didSet { models.forEach { $0.onShowRequested = onShowRequested } }
    }

    private var scheduler: NSBackgroundActivityScheduler?
    private var wakeObserver: NSObjectProtocol?
    private var relays: [AnyCancellable] = []

    /// - Parameter models: One model per provider, in the order their sections are drawn.
    init(models: [ProviderModel] = []) {
        self.models = models
        // The footer shows whether any provider is busy or may read, so their changes are passed on.
        relays = models.map { model in
            model.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        }
    }

    /// Whether any provider is reading.
    var busy: Bool { models.contains { $0.busy } }

    /// The most the sections may take, so that the whole popover stays on screen; `nil` before the first open.
    var sectionsCap: CGFloat? {
        visibleHeight.map { Self.sectionsCap(forVisibleHeight: $0) }
    }

    /// The room for the sections on a screen of the given visible height.
    ///
    /// The popover keeps ``screenMargin`` free, and its header and footer take ``chromeHeight`` of what is left.
    static func sectionsCap(forVisibleHeight height: CGFloat) -> CGFloat {
        max(smallestSectionsHeight, height - screenMargin - chromeHeight)
    }

    /// Shows the stored cards, starts the schedule and the wake observer, and reads once. Called once at launch.
    func activate() {
        guard !models.isEmpty else { return }
        let background = NSBackgroundActivityScheduler(identifier: "io.laststance.MyUsage.providers")
        background.repeats = true
        background.interval = Self.refreshInterval
        background.tolerance = 5 * 60
        background.qualityOfService = .utility
        background.schedule { [weak self] completion in
            // The completion handler runs on every path, or macOS stops scheduling the activity.
            Task { @MainActor in
                for task in self?.scheduledRead() ?? [] { await task.value }
                completion(.finished)
            }
        }
        scheduler = background
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.didWake() }
        }
        Task { [weak self] in
            // The stored cards come first, so a provider knows whether it is connected before it reads.
            for model in self?.models ?? [] { await model.restore().value }
            self?.scheduledRead()
        }
    }

    /// One background read of every connected provider.
    @discardableResult func scheduledRead() -> [Task<Void, Never>] {
        models.compactMap { $0.scheduledRead() }
    }

    /// The popover opens: every provider starts its visit.
    func willOpen() {
        models.forEach { $0.willOpen() }
    }

    /// The popover closes: clear open state so delayed startup restores do not trigger popover reads after close.
    func didClose() {
        models.forEach { $0.didClose() }
    }

    /// Refresh, pressed by the owner: every connected provider reads.
    @discardableResult func refresh() -> [Task<Void, Never>] {
        models.compactMap { $0.refresh() }
    }

    /// The Mac woke: every provider whose last read is older than the schedule's interval reads once.
    func didWake() {
        models.forEach { $0.didWake(interval: Self.refreshInterval) }
    }
}
