import AppKit
import Combine
import OSLog
import ServiceManagement

/// The settings switch reads registration and changes it only after an explicit user action.
protocol LoginItemService {
    var status: SMAppService.Status { get }
    func register() throws
    func unregister() throws
}

extension SMAppService: LoginItemService {}

private extension SavedUsage {
    /// Cache restoration and offline display require each panel's retrieval date to be at or before the current time.
    mutating func discardPanelsWithoutValidDates(asOf time: Date) {
        if !hasRefill || rateRetrieved.map({ $0 <= time }) != true {
            rate = nil
            noActivity = nil
            rateRetrieved = nil
        }
        if activity == nil || activityRetrieved.map({ $0 <= time }) != true {
            activity = nil
            activityRetrieved = nil
        }
    }
}

/// How a request to open a page in Google Chrome ended.
///
/// `UsageModel` shows a different sentence for a Chrome that is missing and one that would not open.
enum ChromeOpening: Sendable {
    /// Chrome took the page.
    case opened
    /// Launch Services knows no Google Chrome on this Mac.
    case notInstalled
    /// Chrome is installed, and Launch Services reported an error when asked to open the page.
    case failed
}

/// One local event per read. Its fields cannot contain response text, identities or the session.
struct UsageReadDiagnostic {
    let trigger: ReadTrigger
    let outcome: ReadLogCode
    /// `rule=…`, `status=…` or `error=…` for the three outcomes that name their cause.
    let detail: String?
    let durationMilliseconds: UInt64
    let requestID: UUID
    let version: String
    /// Which provider was read: `coderabbit`, `claude_console` or `muse`.
    var provider = "coderabbit"
    /// The account's position in its section, counted from 1, for a provider with several accounts.
    var account: Int?

    private static let logger = Logger(subsystem: "io.laststance.MyUsage", category: "UsageRead")

    /// The whole log line, for example
    /// `provider=coderabbit trigger=refresh outcome=format_changed rule=band_label duration_ms=412 request_id=… version=1.3.0`.
    var line: String {
        var fields = ["provider=\(provider)"]
        if let account { fields.append("account=\(account)") }
        fields += ["trigger=\(trigger.rawValue)", "outcome=\(outcome.rawValue)"]
        if let detail { fields.append(detail) }
        fields += ["duration_ms=\(durationMilliseconds)", "request_id=\(requestID.uuidString)", "version=\(version)"]
        return fields.joined(separator: " ")
    }

    /// Emits the read's final outcome once. Every field is a code or a number, so the line is public.
    func log() {
        Self.logger.notice("\(line, privacy: .public)")
    }
}

/// Decides when to read, keeps the last verified reading and the rate actually seen on the previous visit,
/// and publishes what the popover shows.
///
/// It reaches the session through one call, ``UsageSession/read(_:)``, and never sees a cookie. Reads start when
/// the popover opens, when the owner presses Refresh or a sign-in button, on the 30-minute schedule, after the Mac
/// wakes, and every 3 seconds while MyUsage waits for a sign-in in Chrome, also the new one of Renew Sign-In…. Only
/// one read runs at a time.
@MainActor final class UsageModel: ObservableObject {
    /// The page CodeRabbit shows the same numbers on.
    static let dashboardURL = URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!
    /// CodeRabbit's sign-in page.
    static let loginURL = URL(string: "https://app.coderabbit.ai/login")!
    /// System Settings, Privacy & Security, Files & Folders: the pane that lists MyUsage with its Google Chrome
    /// switch. Opened by ``openChromeDataSettings()``.
    static let filesAndFoldersSettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders")!
    /// How often the background schedule reads, and how old the last read may be before a wake triggers one.
    static let refreshInterval: TimeInterval = 30 * 60
    /// The pause between two looks into Chrome while waiting for a sign-in.
    static let waitStep: TimeInterval = 3
    /// The number of looks in one wait: two minutes at 3 seconds.
    static let waitChecks = 40
    /// How long MyUsage waits before it reads again after a lone `current_record_date`.
    static let lagRetryDelay: TimeInterval = 60
    /// Preference key set once the leftovers of the 1.1.1 sources have been removed.
    static let legacyCleanupKey = "legacy-sources-removed-v1"
    /// Preference key set while the last valid session Chrome showed belonged to another account or organization.
    /// It keeps the saved reading hidden across a relaunch, until the owner's account is verified again.
    static let otherAccountKey = "reading-hidden-for-other-account-v1"

    @Published private(set) var state: UsageState
    @Published private(set) var busy = false
    /// True while the read that Use Chrome Sign-In started is running.
    @Published private(set) var readingSignIn = false
    /// True while MyUsage looks into Chrome every few seconds for a new sign-in.
    @Published private(set) var waitingForSignIn = false
    /// True while that wait is the one of Renew Sign-In…: its checks take only a session other than the stored one.
    @Published private(set) var renewing = false
    @Published private(set) var rate: RateReading?
    /// True when the reading on screen found no review activity in the window.
    @Published private(set) var noActivity = false
    @Published private(set) var activity: ActivityReading?
    @Published private(set) var rateRetrieved: Date?
    @Published private(set) var activityRetrieved: Date?
    @Published private(set) var previousRate: Double?
    @Published private(set) var account: String?
    @Published private(set) var organization: String?
    /// When the stored sign-in ends, for the menu.
    @Published private(set) var signedInUntil: Date?
    /// A message about something the owner just tried, such as opening Chrome. It lasts until the next visit.
    @Published private(set) var notice = ""
    @Published private var cacheFailure: UsageCache.Failure?
    @Published private(set) var visitID = 0
    @Published private(set) var loginEnabled = false
    @Published private(set) var loginMessage = ""

    /// Set by `AppDelegate`. Called when the read that Use Chrome Sign-In started has finished, because the macOS
    /// prompt takes focus and closes the transient popover.
    var onShowRequested: (() -> Void)?

    private let session: UsageSession
    private let defaults: UserDefaults
    private let cache: UsageCache
    private let recordDiagnostic: (UsageReadDiagnostic) -> Void
    private let now: () -> Date
    private let loginItem: LoginItemService
    private let openInChrome: (URL) async -> ChromeOpening
    /// Opens a pane of System Settings and says whether macOS took the request. Tests pass their own.
    private let openSettings: (URL) -> Bool
    private let pause: (TimeInterval) async -> Void
    private let version: String

    private var sessionStatus: SessionStatus
    private var record: SavedUsage?
    private var generation = 0
    private var task: Task<Void, Never>?
    private var runningTrigger: ReadTrigger?
    private var waitTask: Task<Void, Never>?
    private var visitVisible = false
    private var displayedRate: Double?
    private var visitAnchor: Double?
    private var verifiedThisRun = false
    private var canRecordVisibleRate = false
    /// Set by a valid session of another account or organization; only a verified reading clears it.
    /// Mirrored in preferences under ``otherAccountKey``.
    private var hiddenForOtherAccount: Bool
    /// A look into Chrome came due while another read was running; that read gets one fresh check when it ends.
    private var checkAgainAfterRead = false
    /// A read that came for CodeRabbit's numbers while a check of Renew Sign-In… ran. That check asks nothing about
    /// the stored sign-in, so the read follows it when it found nothing new.
    private var readAfterRenewalCheck: ReadTrigger?
    /// End of a 429 wait. The schedule does not read before it.
    private var retryAfter: Date?
    /// Whether the last read that reached the usage history failed the rule `current_record_date`. A lone failure
    /// may be day totals that lag behind the events, so only a second one in a row is a format change (#8).
    private var recordDateLagged = false
    /// The read a minute after a lone `current_record_date`.
    private var lagRetry: Task<Void, Never>?
    /// When the stored sign-in ended as Renew Sign-In… began. A reading whose sign-in ends at another time comes from
    /// a new sign-in, which ends the renewal.
    private var renewingFrom: Date?
    /// True only while `onShowRequested` runs: the popover it reopens shows the result just read.
    private var reopeningAfterSignIn = false
    private var lastReadEnded: Date?
    private var scheduler: NSBackgroundActivityScheduler?
    private var wakeObserver: NSObjectProtocol?

    /// The sentence for the current state, or the waiting line while MyUsage looks for a new sign-in.
    var message: String {
        if waitingForSignIn, state.awaitsSignIn { return UsageState.waitingText }
        // The renewal's wait runs while the stored sign-in still reads, so it says what to do in Chrome.
        if renewing, state == .ready { return Self.renewalText }
        return state.message(showsReading: showsReading, savedThisSession: cacheFailure != nil,
                             enrolled: sessionStatus.enrolled)
    }

    /// Shown while Renew Sign-In… waits for the new sign-in and the stored one still reads.
    static let renewalText = "Sign out of CodeRabbit in Chrome and sign in again. Waiting for the new sign-in…"

    /// Whether the Settings window offers Disconnect CodeRabbit…: MyUsage holds an enrollment or an owner binding to forget.
    var offersDisconnect: Bool { sessionStatus.enrolled || sessionStatus.owner != nil }

    /// Whether a reading is on screen.
    var showsReading: Bool { rate != nil || noActivity || activity != nil }

    /// Whether the reading on screen is drawn dimmed: its state asks for it, or the reading was restored from disk
    /// and no read of this run has verified it yet.
    ///
    /// A restored reading is the last one saved. A save that failed before a restart can leave an older one there
    /// (#8), so a restored reading is never drawn as the current one.
    var dimsReading: Bool { state.reading == .dimmed || (state == .ready && !verifiedThisRun && showsReading) }

    /// The words above a dimmed reading. A reading whose save failed is not a saved one, so the label never stands
    /// beside the warning that it could not be saved (#8).
    var lastReadingLabel: String { cacheFailure == nil ? "Last saved reading" : "Last reading from this session" }

    /// Whether the owner completed Use Chrome Sign-In. Until then Refresh has nothing it may read.
    var enrolled: Bool { sessionStatus.enrolled }

    /// The button the popover offers. Before enrollment it is Use Chrome Sign-In, whatever the last read ended
    /// in, because that press is the only read allowed then. A blocked data folder is the one exception, enrolled
    /// or not: its button opens System Settings, and ``offersChromeSignInRetry`` keeps Use Chrome Sign-In under it
    /// for an owner who is not enrolled.
    var action: UsageAction? {
        // macOS has to let MyUsage into the folder first, so the way on starts in System Settings.
        if state == .chromeDataBlocked { return state.action }
        return sessionStatus.enrolled ? state.action : .useChromeSignIn
    }

    /// Whether the blocked state also offers Use Chrome Sign-In, as the step after Open System Settings.
    ///
    /// An owner who is blocked at the first press has no other control that reads again: Refresh works only
    /// after a first read got through, and nothing reads by itself in this state. Without this button such an
    /// owner would have to quit MyUsage to try again. ``PopoverView`` draws it under Open System Settings. An
    /// owner who completed a read tries again with Refresh.
    var offersChromeSignInRetry: Bool { state == .chromeDataBlocked && !sessionStatus.enrolled }

    /// Whether the section offers Open Personal Usage. A state whose own button already leads into Chrome, Open
    /// CodeRabbit or Sign In to CodeRabbit, shows that one route there and not a second. ``PopoverView`` draws the
    /// link at the bottom of the section while the owner shows links to each service.
    var showsPersonalUsageLink: Bool { action != .openCodeRabbit && action != .signIn }

    /// Whether the footer's small indicator stands for CodeRabbit's read: a read runs over a reading on screen.
    /// Without a reading the section shows its own progress line, and the read that Use Chrome Sign-In started
    /// shows its row under that button, so the footer stays quiet then. ``PopoverView`` also shows the indicator
    /// while a further provider reads.
    var showsFooterProgress: Bool { busy && showsReading && !readingSignIn }

    /// Whether the different-account state also offers Open System Settings, under Open CodeRabbit.
    ///
    /// It does when macOS kept MyUsage out of Chrome's data in the same read: the stored sign-in decided the state,
    /// and MyUsage could not look in Chrome for one that passes (#8). ``PopoverView`` draws the second button.
    var offersChromeDataSettings: Bool {
        if case .differentAccount(_, chromeDataBlocked: true) = state { return true }
        return false
    }

    /// The cue above the blocked state's second button, or `nil` while that button is not offered.
    ///
    /// Without it, Use Chrome Sign-In under Open System Settings did not say that it is the step after the switch
    /// (#8). ``PopoverView`` draws it above that button.
    var chromeSignInRetryCue: String? { offersChromeSignInRetry ? UsageState.chromeSignInRetryCue : nil }

    /// A warning that the reading on screen could not be saved for the next visit.
    var cacheWarning: String? {
        guard let cacheFailure, account != nil else { return nil }
        return cacheFailure == .markerUnavailable
            ? "Couldn’t save this reading. Check that MyUsage can write to its Application Support folder."
            : "Couldn’t save this reading for the next visit."
    }

    /// Creates the model and settles what is on screen before the first read.
    ///
    /// Three things happen here, in this order. The leftovers of the 1.1.1 sources are removed once. Without a
    /// bound owner the saved reading is discarded, because MyUsage keeps nothing without one. With an owner and
    /// the enrollment mark, the saved reading of that owner is shown with its date, after a restart too.
    ///
    /// - Parameters:
    ///   - session: The owner of the CodeRabbit session.
    ///   - defaults: Preferences for the cache. An injected suite stays isolated; reopen it with the same marker
    ///     directory to model a relaunch.
    ///   - now: The clock.
    ///   - loginItem: The Launch at Login registration.
    ///   - cacheFailureDirectory: Where the cache keeps its markers and receipt.
    ///   - legacyFiles: Files and folders the 1.1.1 sources left on disk, removed with the upgrade cleanup.
    ///   - openInChrome: Opens a URL in Google Chrome and reports how that went.
    ///   - openSettings: Opens a pane of System Settings and says whether macOS took the request.
    ///   - pause: Waits between two looks into Chrome, and before the read again after a lone `current_record_date`;
    ///     tests step it by hand.
    ///   - version: The app version for the log line.
    ///   - recordDiagnostic: Receives one diagnostic per read.
    init(session: UsageSession, defaults: UserDefaults,
         now: @escaping () -> Date = Date.init, loginItem: LoginItemService = SMAppService.mainApp,
         cacheFailureDirectory: URL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString),
         legacyFiles: [URL] = [],
         openInChrome: @escaping (URL) async -> ChromeOpening = UsageModel.openInChrome,
         openSettings: @escaping (URL) -> Bool = { NSWorkspace.shared.open($0) },
         pause: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
         version: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
         recordDiagnostic: @escaping (UsageReadDiagnostic) -> Void = { $0.log() }) {
        self.session = session
        self.defaults = defaults
        self.cache = UsageCache(defaults: defaults, failureDirectory: cacheFailureDirectory)
        self.recordDiagnostic = recordDiagnostic
        self.now = now
        self.loginItem = loginItem
        self.openInChrome = openInChrome
        self.openSettings = openSettings
        self.pause = pause
        self.version = version
        let launch = session.launchStatus
        sessionStatus = launch
        signedInUntil = launch.signedInUntil
        // Another account's session was the last thing Chrome showed: the reading stays hidden after a relaunch.
        hiddenForOtherAccount = launch.owner != nil && defaults.bool(forKey: Self.otherAccountKey)
        if !launch.enrolled {
            state = .firstLaunch
        } else {
            // Which account or organization it was is not kept; the launch read finds out again.
            state = hiddenForOtherAccount ? .differentAccount(nil) : .ready
        }

        removeLegacyState(files: legacyFiles)
        if launch.owner == nil {
            // The reset rule: without a bound owner MyUsage keeps no reading and no memory of another account.
            cache.discard()
            defaults.removeObject(forKey: Self.otherAccountKey)
        } else if var saved = cache.snapshot(), saved.account == launch.owner,
                  saved.organization.lowercased() == CodeRabbitSession.organization {
            saved.discardPanelsWithoutValidDates(asOf: now())
            if saved.rate?.isValid != false, saved.activity?.isValid != false { record = saved }
        }
        visitAnchor = record?.previousVisitRate
        // First launch shows no numbers, also after an upgrade that kept the 1.1.1 record.
        present()
    }

    /// Removes what the 1.1.1 sources left behind: the browser choice, the bound tab, the App Window record and the
    /// WebKit data of the app-owned session. It runs at every launch until every file is gone, and never after.
    private func removeLegacyState(files: [URL]) {
        guard !defaults.bool(forKey: Self.legacyCleanupKey) else { return }
        defaults.removeObject(forKey: "personal-usage-browser")
        defaults.removeObject(forKey: "confirmed-chrome-personal-tab-v1")
        cache.discardAppWindowRecord()
        var everyFileGone = true
        for file in files {
            do {
                try FileManager.default.removeItem(at: file)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                // Nothing was left at this path, which is what the cleanup is for.
                continue
            } catch {
                everyFileGone = false
            }
        }
        // The mark says the old sign-in data is gone. A removal that failed is tried again at the next launch.
        if everyFileGone { defaults.set(true, forKey: Self.legacyCleanupKey) }
    }

    // MARK: Schedule

    /// Starts the 30-minute schedule and the wake observer, and reads once. Called once by `AppDelegate`.
    ///
    /// The schedule is an `NSBackgroundActivityScheduler`, so macOS may move a run by some minutes. A plain timer
    /// stops during sleep and can be slowed by App Nap.
    func activate() {
        let background = NSBackgroundActivityScheduler(identifier: "io.laststance.MyUsage.refresh")
        background.repeats = true
        background.interval = Self.refreshInterval
        background.tolerance = 5 * 60
        background.qualityOfService = .utility
        background.schedule { [weak self] completion in
            // The completion handler runs on every path, or macOS stops scheduling the activity.
            Task { @MainActor in
                await self?.scheduledRead()?.value
                completion(.finished)
            }
        }
        scheduler = background
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.didWake() }
        }
        scheduledRead()
    }

    /// One background read, when one may run: not at first launch, not while permission is needed, and not
    /// during a 429 wait. The schedule, the launch and the wake call it.
    ///
    /// - Returns: The read, or `nil` when none was started.
    @discardableResult func scheduledRead() -> Task<Void, Never>? {
        // Only the owner's press of Use Chrome Sign-In reads in these two states.
        guard readsWithoutThePress else { return nil }
        // A 429 holds back every read the owner did not ask for.
        if let retryAfter, now() < retryAfter { return nil }
        return load(.scheduled)
    }

    /// One catch-up read after the Mac wakes, when the last read is older than the schedule's interval or when the
    /// system clock moved backwards.
    @discardableResult func didWake() -> Task<Void, Never>? {
        if let lastReadEnded {
            let elapsed = now().timeIntervalSince(lastReadEnded)
            if elapsed >= 0 && elapsed < Self.refreshInterval { return nil }
        }
        return scheduledRead()
    }

    /// Whether a read may start without the owner pressing Use Chrome Sign-In.
    private var readsWithoutThePress: Bool {
        // A read that macOS has to be asked about, or that it refuses, waits for the owner's press.
        sessionStatus.enrolled && state != .permissionNeeded && state != .chromeDataBlocked
    }

    // MARK: Visits

    /// AppKit starts a visit here. The last reading stays on screen while a new read runs.
    func willOpen() {
        visitID += 1
        visitAnchor = record?.previousVisitRate
        displayedRate = nil
        notice = ""
        // The system clock may have moved back since the reading was saved.
        present()
        updateLoginState()
        // The popover that comes back after the Keychain prompt shows the read that just finished.
        guard readsWithoutThePress, !isFresh, !reopeningAfterSignIn else { return }
        load(.popover)
    }

    func didShow() {
        visitVisible = true
        if let rate { notePresentedRate(rate) }
    }

    /// SwiftUI reports the reading it put on screen. Results delivered after willClose cannot advance it.
    func notePresentedRate(_ presented: RateReading) {
        guard visitVisible, canRecordVisibleRate, rate == presented else { return }
        displayedRate = presented.hourly
    }

    func willClose() { visitVisible = false }

    func didClose() { saveDisplayedRate() }

    /// Closing records only the verified rate the owner actually saw.
    private func saveDisplayedRate() {
        if let displayedRate, var saved = record {
            saved.previousVisitRate = displayedRate
            record = saved
            persist()
        }
        displayedRate = nil
    }

    // MARK: Reads

    /// Refresh, pressed by the owner. It ends a 429 wait once. Coalesces with a read already running.
    ///
    /// - Returns: The read. Await it to observe when the result was applied.
    @discardableResult func refresh() -> Task<Void, Never> {
        // Before the owner pressed Use Chrome Sign-In there is nothing a refresh may read.
        guard sessionStatus.enrolled else { return Task {} }
        return load(.refresh)
    }

    /// Use Chrome Sign-In: the only read that may show the Keychain prompt.
    ///
    /// A silent read that is still running cannot do what the press asks for, so it is cancelled and logged as
    /// `cancelled`. When the read finishes, the popover is asked back on screen.
    ///
    /// - Returns: The read.
    @discardableResult func useChromeSignIn() -> Task<Void, Never> {
        guard let running = task, runningTrigger != .signIn else { return load(.signIn) }
        cancelRead()
        // The dropped read ends at its next request. The pressed read starts once it has left the session, so
        // the two never overlap there and the dropped one cannot overtake the session the press imports.
        return load(.signIn, after: running)
    }

    /// Drops the running read: its result will change nothing.
    private func cancelRead() {
        generation += 1
        task?.cancel()
        task = nil
        runningTrigger = nil
        busy = false
        readingSignIn = false
        checkAgainAfterRead = false
        readAfterRenewalCheck = nil
    }

    /// Starts a read, or returns the one already running.
    ///
    /// - Parameters:
    ///   - trigger: Why the read starts.
    ///   - predecessor: A read this one replaces. It is awaited first, so the session never runs two reads at once.
    @discardableResult private func load(_ trigger: ReadTrigger,
                                         after predecessor: Task<Void, Never>? = nil) -> Task<Void, Never> {
        // One read at a time: opening and refreshing during a read share it.
        if let task {
            // A check of Renew Sign-In… brings no numbers, so a read that wants them is kept for after it.
            if runningTrigger == .renew, [.refresh, .popover, .scheduled].contains(trigger) {
                readAfterRenewalCheck = trigger
            }
            return task
        }
        busy = true
        readingSignIn = trigger == .signIn
        runningTrigger = trigger
        let owner = generation
        let started = Task { [weak self, session] in
            await predecessor?.value
            guard let self else { return }
            let requestID = UUID()
            let start = DispatchTime.now().uptimeNanoseconds
            var code = ReadLogCode.cancelled
            var detail: String?
            var writesLine = true
            // A cancelled read still performed a read. Coalesced callers never create another event.
            defer {
                let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
                if writesLine {
                    self.recordDiagnostic(UsageReadDiagnostic(trigger: trigger, outcome: code, detail: detail,
                                                              durationMilliseconds: elapsed, requestID: requestID,
                                                              version: self.version))
                }
            }
            let result = await session.read(trigger)
            guard owner == self.generation else { return }
            if let fields = self.receive(result) { (code, detail) = fields } else { writesLine = false }
            self.lastReadEnded = self.now()
            self.busy = false
            self.readingSignIn = false
            self.task = nil
            self.runningTrigger = nil
            // The macOS prompt closed the popover; show the result without another click.
            if trigger == .signIn {
                self.reopeningAfterSignIn = true
                self.onShowRequested?()
                self.reopeningAfterSignIn = false
            }
            // A look into Chrome that came due during this read still happens once, unless this read settled the
            // matter: it found the session, or it ended in a state that waits for the owner.
            let again = self.checkAgainAfterRead && self.mayLookAgain
            self.checkAgainAfterRead = false
            // A read that came during a check of Renew Sign-In… that found nothing new still brings the numbers.
            let following = self.readAfterRenewalCheck
            self.readAfterRenewalCheck = nil
            if let following, case .noNewSession = result.outcome {
                self.load(following)
            } else if again {
                self.load(self.renewing ? .renew : .waiting)
            }
        }
        task = started
        return started
    }

    /// Applies one read's outcome and returns what the log line says about it, or `nil` for a read that writes none.
    private func receive(_ result: SessionRead) -> (ReadLogCode, String?)? {
        // A read that ended makes the read again after a lone `current_record_date` moot. A check of Renew
        // Sign-In… that found nothing new asked CodeRabbit nothing, so that read stays planned.
        if case .noNewSession = result.outcome {} else {
            lagRetry?.cancel()
            lagRetry = nil
        }
        sessionStatus = result.status
        signedInUntil = result.status.signedInUntil
        switch result.outcome {
        case .superseded:
            // The session changed under this read, so it wrote nothing and what is on screen stays.
            return (.superseded, nil)
        case .noNewSession:
            // A check of Renew Sign-In… found nothing new: it changed nothing and writes no line.
            return nil
        case .ready(let reading, let account, let organization):
            recordDateLagged = false
            return (accept(reading, account: account, organization: organization), nil)
        case .noSignIn: settle(.noSignIn)
        case .signInExpired: settle(.signInExpired)
        case .permissionNeeded: settle(.permissionNeeded)
        case .chromeDataBlocked: settle(.chromeDataBlocked)
        case .differentAccount(let mismatch, let blocked):
            settle(.differentAccount(mismatch, chromeDataBlocked: blocked))
        case .formatChanged(let rule) where rule == UsageState.recordDateRule && !recordDateLagged:
            // The reading stays and MyUsage reads again in a minute; a second one in a row is the format change.
            recordDateLagged = true
            settle(.unavailable(status: rule))
            readAgainSoon()
        case .formatChanged(let rule):
            recordDateLagged = rule == UsageState.recordDateRule
            settle(.formatChanged(rule: rule))
        case .unavailable(let status, let until):
            settle(.unavailable(status: status))
            // Set after settling: this outcome is the one that carries a wait.
            retryAfter = until
        case .offline: settle(.offline)
        case .unexpected(let code): settle(.unexpected(code: code))
        }
        return (state.logCode ?? .unexpected, state.logDetail)
    }

    /// Enters a state that carries no new reading and draws the saved one the way that state asks for.
    private func settle(_ next: UsageState) {
        state = next
        // The session owns the 429 wait. A read that got an answer other than the wait itself ended it, so the
        // schedule is not held back by a deadline the session has already dropped.
        retryAfter = nil
        // Another account's session hides the reading until the owner's account is verified again.
        if case .differentAccount = next {
            hiddenForOtherAccount = true
            defaults.set(true, forKey: Self.otherAccountKey)
        }
        // A saved reading on screen is not the rate of this visit, and it carries no comparison.
        canRecordVisibleRate = false
        present()
        previousRate = nil
        // The wait looks for a missing sign-in. In any other state it ends, and the normal schedule goes on:
        // a failing server or network is not asked again every 3 seconds.
        if !next.awaitsSignIn { endWait() }
    }

    /// Reads again a minute after a lone `current_record_date`, as the schedule would, unless another read ended
    /// first. Called by ``receive(_:)``.
    private func readAgainSoon() {
        lagRetry = Task { [weak self] in
            await self?.pause(Self.lagRetryDelay)
            guard let self, !Task.isCancelled else { return }
            self.scheduledRead()
        }
    }

    /// Whether one more look into Chrome may follow by itself: a sign-in is still missing, or the network was in
    /// the way. A state that needs the owner (permission, another account, a changed format) gets none.
    private var mayLookAgain: Bool {
        switch state {
        case .noSignIn, .signInExpired, .offline, .unavailable: return true
        default: return false
        }
    }

    /// Takes a verified reading: saves it, shows it and keeps the previous-visit comparison for the same person.
    private func accept(_ reading: CodeRabbitUsage.UsageReading, account: String, organization: String) -> ReadLogCode {
        // Keep a prior-visit comparison only across observations of precisely the same person and organization.
        let same = record?.account == account && record?.organization.lowercased() == organization.lowercased()
        if !same { visitAnchor = nil; displayedRate = nil }
        let timestamp = now()
        let rate = reading.refill.rate
        // A band CodeRabbit did not name leaves the refill panel out; only an empty week is "no activity" (#8).
        let noActivity = reading.refill.isNoActivity
        let snapshot = SavedUsage(account: account, organization: organization,
                                  rate: rate, rateRetrieved: rate != nil || noActivity ? timestamp : nil,
                                  activity: reading.activity, activityRetrieved: timestamp,
                                  previousVisitRate: same ? record?.previousVisitRate : nil,
                                  noActivity: noActivity ? true : nil)
        record = snapshot
        verifiedThisRun = true
        hiddenForOtherAccount = false
        defaults.removeObject(forKey: Self.otherAccountKey)
        retryAfter = nil
        // Exclude quiet-week base-band estimates from visit-to-visit rate comparisons so deltas require observed events.
        canRecordVisibleRate = rate != nil && !noActivity
        state = .ready
        // A renewal waits on while the reading comes from the sign-in it set out to replace.
        if !renewing || signedInUntil != renewingFrom { endWait() }
        // A failed commit clears the old comparison before the new reading becomes visible.
        persist()
        show(snapshot)
        switch cacheFailure {
        case .markerUnavailable: return .cacheMarkerUnavailable
        case .write: return .cacheWriteFailed
        case nil: return .ready
        }
    }

    private var isFresh: Bool {
        // A panel the reading does not have, such as the refill panel of a band CodeRabbit did not name, has no date
        // and does not count.
        guard verifiedThisRun, state == .ready, cacheFailure == nil,
              let retrieved = [rateRetrieved, activityRetrieved].compactMap({ $0 }).min() else { return false }
        let elapsed = now().timeIntervalSince(retrieved)
        return (0...60).contains(elapsed)
    }

    // MARK: Chrome

    /// Opens CodeRabbit's sign-in page in Google Chrome and looks for the new session every 3 seconds for two
    /// minutes. Called by Sign In to CodeRabbit.
    ///
    /// - Returns: The task that opens Chrome. The wait runs on after it.
    @discardableResult func signInToCodeRabbit() -> Task<Void, Never> {
        Task { [weak self] in
            guard let self, await self.open(Self.loginURL) else { return }
            // A read may have ended while Chrome was opening. If it left a state that only Use Chrome Sign-In may
            // read in, the wait would look into Chrome without that press, so it does not start.
            guard self.readsWithoutThePress else { return }
            self.beginWait()
        }
    }

    /// Renew Sign-In…, after the owner confirmed it: opens CodeRabbit in Google Chrome, where the owner signs out and
    /// signs in again, and checks every 3 seconds for two minutes for the new sign-in. Called by the … menu.
    ///
    /// It is the manual form of issue #5: MyUsage sends no sign-out of its own, because the round trip after one was
    /// never tested by hand. Each check takes only a session whose value differs from the stored one, so the stored
    /// sign-in, which keeps reading meanwhile, does not end the wait. The wait ends at its deadline as after Sign In to
    /// CodeRabbit.
    ///
    /// - Returns: The task that opens Chrome. The wait runs on after it.
    @discardableResult func renewSignIn() -> Task<Void, Never> {
        Task { [weak self] in
            guard let self, await self.open(Self.dashboardURL) else { return }
            // As after Sign In to CodeRabbit: a state that only Use Chrome Sign-In may read in gets no checks.
            guard self.readsWithoutThePress else { return }
            self.beginWait(.renew)
        }
    }

    /// Disconnect CodeRabbit…, after the owner confirmed it: forgets MyUsage's stored sign-in, the owner binding and
    /// the saved reading, and shows the first launch again. CodeRabbit stays signed in, in Chrome too.
    ///
    /// It does what the README's reset command does, without a relaunch (issue #5). The running read is dropped
    /// first, and reads asked for meanwhile join the disconnect. When the Keychain keeps the sign-in nothing is
    /// forgotten, the notice says so and one log line names the Keychain's status. The popover is asked back on
    /// screen afterwards, because the alert that asked may have closed it.
    ///
    /// - Returns: The disconnect. Await it to observe when its result was applied.
    @discardableResult func disconnect() -> Task<Void, Never> {
        let running = task
        cancelRead()
        endWait()
        lagRetry?.cancel()
        lagRetry = nil
        busy = true
        runningTrigger = .remove
        let owner = generation
        let started = Task { [weak self, session] in
            await running?.value
            guard let self else { return }
            let begun = DispatchTime.now().uptimeNanoseconds
            var kept: String?
            do { try await session.disconnect() } catch { kept = CodeRabbitSession.code(of: error) }
            // What the session forgot is forgotten here too, even if a press took the read's place meanwhile.
            if let kept {
                let elapsed = (DispatchTime.now().uptimeNanoseconds - begun) / 1_000_000
                self.recordDiagnostic(UsageReadDiagnostic(trigger: .remove, outcome: .unexpected,
                                                          detail: "error=\(kept)", durationMilliseconds: elapsed,
                                                          requestID: UUID(), version: self.version))
            } else {
                self.forgetSignIn()
            }
            guard owner == self.generation else { return }
            self.busy = false
            self.task = nil
            self.runningTrigger = nil
            // The Accounts pane shows it. The popover stays closed: the owner is in the Settings window.
            self.notice = kept == nil ? "" : Self.disconnectKeptText
        }
        task = started
        return started
    }

    /// The notice after a Disconnect CodeRabbit… whose sign-in the Keychain kept.
    static let disconnectKeptText = "The Keychain kept the CodeRabbit sign-in, so nothing was disconnected. Choose Disconnect CodeRabbit… again, and allow the change if macOS asks."

    /// Returns to the first launch after the session forgot its sign-in: the saved reading, the memory of another
    /// account and every comparison go, as at a launch without a bound owner. Called by ``disconnect()``.
    private func forgetSignIn() {
        cache.discard()
        defaults.removeObject(forKey: Self.otherAccountKey)
        record = nil
        visitAnchor = nil
        displayedRate = nil
        verifiedThisRun = false
        hiddenForOtherAccount = false
        cacheFailure = nil
        retryAfter = nil
        lagRetry?.cancel()
        lagRetry = nil
        recordDateLagged = false
        lastReadEnded = nil
        checkAgainAfterRead = false
        readAfterRenewalCheck = nil
        sessionStatus = SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)
        signedInUntil = nil
        state = .firstLaunch
        endWait()
        present()
    }

    /// Opens the official Personal Usage page in Google Chrome. Called by Open Personal Usage and Open CodeRabbit.
    @discardableResult func openDashboard() -> Task<Void, Never> {
        Task { [weak self] in _ = await self?.open(Self.dashboardURL) }
    }

    /// Opens the Files & Folders pane of System Settings, where the owner turns on Google Chrome under MyUsage.
    /// Called by Open System Settings, the button of the state in which macOS blocks Chrome's data.
    func openChromeDataSettings() {
        // The state's sentence starts at Files & Folders. Without the button the owner needs the whole way there.
        notice = openSettings(Self.filesAndFoldersSettingsURL)
            ? "" : "Couldn’t open System Settings. Open it and go to Privacy & Security → Files & Folders."
    }

    /// Opens a page in Google Chrome, the only browser whose store MyUsage reads. A failure keeps what is on
    /// screen and says why.
    private func open(_ url: URL) async -> Bool {
        switch await openInChrome(url) {
        case .opened:
            notice = ""
            return true
        case .notInstalled:
            notice = "Google Chrome isn’t installed."
            return false
        case .failed:
            notice = "Couldn’t open Google Chrome."
            return false
        }
    }

    /// Asks Launch Services to open a URL with Google Chrome. No Apple event is sent, so macOS never asks for
    /// permission to control Chrome.
    ///
    /// - Parameter url: The page to open.
    /// - Returns: Whether Chrome opened the page, is not installed, or could not be opened.
    static func openInChrome(_ url: URL) async -> ChromeOpening {
        guard let chrome = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome") else {
            return .notInstalled
        }
        return await withCheckedContinuation { continuation in
            NSWorkspace.shared.open([url], withApplicationAt: chrome, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                continuation.resume(returning: error == nil ? .opened : .failed)
            }
        }
    }

    /// Looks into Chrome every 3 seconds for two minutes, until a session is found or the state stops waiting for
    /// one. After that, opening the popover and the schedule keep looking.
    ///
    /// - Parameter look: The trigger of each check: `waiting`, or `renew` for the wait of Renew Sign-In….
    private func beginWait(_ look: ReadTrigger = .waiting) {
        waitTask?.cancel()
        waitingForSignIn = true
        renewing = look == .renew
        renewingFrom = signedInUntil
        // Each look takes as long as its read, so the looks are counted and the time is measured as well.
        let deadline = now().addingTimeInterval(Self.waitStep * Double(Self.waitChecks))
        waitTask = Task { [weak self] in
            for _ in 0..<Self.waitChecks {
                await self?.pause(Self.waitStep)
                guard let self, !Task.isCancelled else { return }
                // Two minutes have passed: the wait ends here, whatever the count says.
                guard self.now() <= deadline else { break }
                if self.task != nil {
                    // Another read is running; it gets one fresh check when it ends without a session.
                    self.checkAgainAfterRead = true
                    continue
                }
                await self.load(look).value
                guard !Task.isCancelled else { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.waitingForSignIn = false
            self.renewing = false
            self.waitTask = nil
        }
    }

    private func endWait() {
        waitTask?.cancel()
        waitTask = nil
        waitingForSignIn = false
        renewing = false
    }

    // MARK: Settings

    func quit() { NSApp.terminate(nil) }

    /// Changes the login item only from the user's switch. Read back macOS's effective setting.
    func toggleLogin(_ enabled: Bool) {
        do {
            if enabled { try loginItem.register() }
            else { try loginItem.unregister() }
            updateLoginState()
        } catch {
            updateLoginState()
            loginMessage = "Check this app in System Settings → General → Login Items & Extensions."
        }
    }

    /// Reads macOS's login item state. Called when the popover opens, after the switch, and when the Settings window
    /// comes to the front, because an approval is given in System Settings.
    func updateLoginState() {
        let value = loginItem.status
        // A pending login item is already registered and its switch must still allow cancellation.
        loginEnabled = value == .enabled || value == .requiresApproval
        loginMessage = value == .requiresApproval
            ? "Allow this app in System Settings → General → Login Items & Extensions." : ""
    }

    // MARK: Presentation

    /// Draws the last verified reading the way the current state asks for, or clears it.
    ///
    /// A saved reading appears only after the owner enrolled, only for the bound owner, and never while another
    /// account's session is the last thing Chrome showed.
    private func present() {
        // The system clock may have moved back since this record was restored or read.
        record?.discardPanelsWithoutValidDates(asOf: now())
        guard state.reading != .hidden, !hiddenForOtherAccount, sessionStatus.enrolled,
              let record, record.account == sessionStatus.owner,
              record.hasRefill || record.activity != nil else {
            clearPresentation()
            return
        }
        show(record)
    }

    private func show(_ snapshot: SavedUsage) {
        account = snapshot.account
        organization = snapshot.organization
        rate = snapshot.rate
        noActivity = snapshot.noActivity == true
        rateRetrieved = snapshot.rateRetrieved
        activity = snapshot.activity
        activityRetrieved = snapshot.activityRetrieved
        updateDelta()
    }

    /// The comparison belongs to an observed reading verified in this run; saved or quiet-week readings show none.
    private func updateDelta() {
        let live = state == .ready && verifiedThisRun && !noActivity
        previousRate = live && rate != nil && rate?.hourly != visitAnchor ? visitAnchor : nil
    }

    private func clearPresentation() {
        account = nil
        organization = nil
        rate = nil
        noActivity = false
        activity = nil
        rateRetrieved = nil
        activityRetrieved = nil
        previousRate = nil
        canRecordVisibleRate = false
    }

    private func persist() {
        guard let record else { return }
        do {
            try cache.save(record)
            cacheFailure = nil
        } catch {
            // Keep the verified live reading, but a failed save cannot vouch for the preceding visit.
            self.record?.previousVisitRate = nil
            visitAnchor = nil
            previousRate = nil
            cacheFailure = error as? UsageCache.Failure ?? .write
        }
    }
}
