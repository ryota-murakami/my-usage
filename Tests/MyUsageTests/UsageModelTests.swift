import ServiceManagement
import XCTest
@testable import MyUsage

/// A Launch at Login registration the test controls, so the settings switch never touches the real login items.
///
/// Used by the three Launch at Login tests and as the default of every model the suite builds.
private final class ControlledLoginItem: LoginItemService {
    var status: SMAppService.Status = .notRegistered
    var registration: Result<SMAppService.Status, Error> = .success(.requiresApproval)
    var registrations = 0
    var cancellations = 0

    func register() throws {
        registrations += 1
        status = try registration.get()
    }

    func unregister() throws {
        cancellations += 1
        status = .notRegistered
    }
}

/// A clock the test moves by hand, for freshness, retrieval dates, the 429 wait and the wake rule.
private final class TestClock {
    var now: Date
    init(_ now: Date) { self.now = now }
}

/// The pause of the two-minute sign-in wait, stepped by hand: each ``step()`` lets one pending pause end.
///
/// `UsageModel` calls it from its wait task, off the main actor, so the state sits behind a lock.
private final class ControlledPause: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []

    /// The number of pauses that wait for ``step()``.
    var pendingCount: Int { lock.withLock { waiting.count } }

    /// Waits for ``step()``. A pause whose task is cancelled ends at once, as the real sleep does, so a wait the
    /// model cancelled leaves no suspended task behind.
    func pause(_ seconds: TimeInterval) async {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelled: Bool = lock.withLock {
                    // A pause that starts already cancelled never waits.
                    if Task.isCancelled { return true }
                    waiting.append((id, continuation))
                    return false
                }
                if cancelled { continuation.resume() }
            }
        } onCancel: {
            // Removal happens under the lock, so either this path or step() resumes the continuation, never both.
            let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                guard let index = waiting.firstIndex(where: { $0.id == id }) else { return nil }
                return waiting.remove(at: index).continuation
            }
            continuation?.resume()
        }
    }

    /// Ends the oldest pending pause, as if its 3 seconds had passed.
    func step() {
        let continuation = lock.withLock { waiting.removeFirst().continuation }
        continuation.resume()
    }
}

/// Stands in for opening a page in Google Chrome: records each URL and reports success or failure as set.
private final class ChromeOpener: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    private let result: ChromeOpening
    private var held: Bool
    private var gate: CheckedContinuation<Void, Never>?

    /// - Parameters:
    ///   - result: How every open ends.
    ///   - held: Whether an open waits for ``release()`` before it answers, as Launch Services takes a moment.
    init(result: ChromeOpening = .opened, held: Bool = false) {
        self.result = result
        self.held = held
    }

    /// Every URL MyUsage asked Chrome to open, oldest first.
    var opened: [URL] { lock.withLock { urls } }

    func open(_ url: URL) async -> ChromeOpening {
        await withCheckedContinuation { continuation in
            let waits: Bool = lock.withLock {
                urls.append(url)
                if held { gate = continuation }
                return held
            }
            if !waits { continuation.resume() }
        }
        return result
    }

    /// Lets a held open answer, and lets later opens answer at once.
    func release() {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Never>? in
            held = false
            defer { gate = nil }
            return gate
        }
        continuation?.resume()
    }
}

/// Stands in for System Settings: records the panes the model asks for and answers as the test says.
private final class SettingsOpener {
    private(set) var urls: [URL] = []
    private let opens: Bool

    /// - Parameter opens: Whether macOS takes the request.
    init(opens: Bool = true) { self.opens = opens }

    func open(_ url: URL) -> Bool {
        urls.append(url)
        return opens
    }
}

/// Collects the diagnostics the model emits, one per read.
private final class DiagnosticLog {
    var entries: [UsageReadDiagnostic] = []
}

@MainActor final class UsageModelTests: XCTestCase {
    nonisolated private static let owner = "github:1001"
    nonisolated private static let launchDate = Date(timeIntervalSince1970: 1_764_300_000)

    /// Builds a model wired only to test doubles: no Keychain, no Chrome, no System Settings, no real login item,
    /// an isolated cache.
    ///
    /// Relaunch tests pass the same `defaults` and `markers` to a second model so both share one cache.
    private func makeModel(session: UsageSession, defaults: UserDefaults, clock: TestClock = TestClock(UsageModelTests.launchDate),
                           loginItem: LoginItemService = ControlledLoginItem(), markers: URL? = nil,
                           legacyFiles: [URL] = [], opener: ChromeOpener = ChromeOpener(),
                           settings: SettingsOpener = SettingsOpener(),
                           pause: ControlledPause = ControlledPause(), log: DiagnosticLog = DiagnosticLog()) -> UsageModel {
        UsageModel(session: session, defaults: defaults, now: { clock.now }, loginItem: loginItem,
                   cacheFailureDirectory: markers ?? testCacheDirectory(for: defaults), legacyFiles: legacyFiles,
                   openInChrome: { await opener.open($0) }, openSettings: { settings.open($0) },
                   pause: { await pause.pause($0) },
                   version: "9.9.9", recordDiagnostic: { log.entries.append($0) })
    }

    /// A verified reading with a bounded band at the given hourly refill rate.
    private func reading(_ hourly: Double) -> CodeRabbitUsage.UsageReading {
        CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: hourly, used: 45, threshold: 50, percent: 90,
                             observed: Date(timeIntervalSince1970: 0), observedText: "Nov 28, 2026 at 18:51"),
            activity: ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)]))
    }

    /// A `ready` outcome for the bound owner of ``ControlledSession``'s default status.
    private func ready(_ hourly: Double) -> UsageOutcome {
        .ready(reading: reading(hourly), account: Self.owner, organization: "laststance")
    }

    /// A saved record for `account`, written straight to the cache, as an earlier run or version would have left it.
    private func saveRecord(account: String, hourly: Double, retrieved: Date, previousVisitRate: Double?,
                            defaults: UserDefaults, markers: URL) throws {
        let record = SavedUsage(account: account, organization: "laststance",
                                rate: RateReading(hourly: hourly, used: 45, threshold: 50, percent: 90,
                                                  observed: "Nov 28, 2026 at 18:51"),
                                rateRetrieved: retrieved,
                                activity: ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                                          days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)]),
                                activityRetrieved: retrieved, previousVisitRate: previousVisitRate)
        try UsageCache(defaults: defaults, failureDirectory: markers).save(record)
    }

    /// Polls until a condition holds, because reads and wait steps complete on later main-actor turns.
    private func waitUntil(_ condition: () -> Bool, line: UInt = #line) async throws {
        let limit = ContinuousClock.now + .seconds(3)
        while !condition() {
            guard ContinuousClock.now < limit else {
                XCTFail("The expected state did not become observable", line: line)
                throw CancellationError()
            }
            try await Task.sleep(nanoseconds: 500_000)
        }
    }

    /// Gives a read that should not start a chance to start, before asserting that none did.
    private func settle() async throws {
        // gstack-timing-ok: the wait backs a negative assertion (nothing started), so a slower machine can only pass.
        try await Task.sleep(nanoseconds: 50_000_000)
    }

    // MARK: Carried over

    func testOpeningAndRefreshingDuringOneReadShareThatRead() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        model.willOpen()
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await refresh.value

        // Assert
        XCTAssertEqual(session.triggers, [.popover])
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.rate?.hourly, 10)
    }

    func testARefreshFinishingAfterThePopoverClosedDoesNotAdvanceTheLastVisitRate() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        model.willOpen()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        try await waitUntil { !model.busy }
        model.didShow()
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }

        // Act
        model.willClose()
        model.didClose()
        session.complete(ready(8))
        await refresh.value
        model.notePresentedRate(try XCTUnwrap(model.rate))
        model.willOpen()

        // Assert
        XCTAssertEqual(model.rate?.hourly, 8)
        XCTAssertEqual(model.previousRate, 10)
    }

    func testAVisitWithoutReviewActivityKeepsTheLastDisplayedRateForTheNextComparison() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock)
        model.willOpen()
        model.didShow()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(12))
        try await waitUntil { !model.busy }
        model.notePresentedRate(try XCTUnwrap(model.rate))
        model.willClose()
        model.didClose()
        let quiet = CodeRabbitUsage.UsageReading(
            refill: .noActivity,
            activity: ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-27", within: 0, limited: 0, credits: 0)]))

        // Act
        clock.now = Date(timeIntervalSince1970: 1_100)
        model.willOpen()
        model.didShow()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.ready(reading: quiet, account: "github:1001", organization: "laststance"))
        try await waitUntil { !model.busy }
        model.notePresentedRate(try XCTUnwrap(model.rate))
        XCTAssertTrue(model.noActivity)
        XCTAssertEqual(model.rate, RateReading(hourly: 10, used: 0, threshold: 50, percent: 0, observed: nil))
        XCTAssertNil(model.previousRate)
        model.willClose()
        model.didClose()
        clock.now = Date(timeIntervalSince1970: 1_200)
        model.willOpen()
        model.didShow()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(8))
        try await waitUntil { !model.busy }

        // Assert
        XCTAssertEqual(model.rate?.hourly, 8)
        XCTAssertEqual(model.previousRate, 12)
    }

    func testAnotherAccountHidesBothPanelsAndAnOfflineReadCannotBringThemBack() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let other = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.differentAccount(.anotherAccount))
        await other.value
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        let offline = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.offline)
        await offline.value

        // Assert
        XCTAssertEqual(model.state, .offline)
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertFalse(model.showsReading)
        XCTAssertEqual(model.message, "Couldn’t reach CodeRabbit. Check your connection, then press Refresh.")
    }

    func testTheOwnersVerifiedReadingBringsThePanelsBackAfterAnotherAccount() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value
        let other = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.differentAccount(.anotherAccount))
        await other.value

        // Act
        let back = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(7))
        await back.value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.account, "github:1001")
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertNotNil(model.activity)
    }

    func testSignInPressedDuringAReadThatEndsExpiredGetsOneFreshCheckThatShowsTheNumbers() async throws {
        // Arrange
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), pause: pause)
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        await model.signInToCodeRabbit().value
        try await waitUntil { pause.pendingCount == 1 }
        // A wait step comes due while the refresh is still running.
        pause.step()
        try await waitUntil { pause.pendingCount == 1 }

        // Act
        session.complete(.signInExpired)
        await refresh.value
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(12))
        try await waitUntil { model.state == .ready && !model.busy }

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .waiting])
        XCTAssertEqual(pause.pendingCount, 0)
        XCTAssertEqual(model.rate?.hourly, 12)
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(model.message, "")
    }

    func testSignInPressedDuringARefreshThatFailsOfflineStillGetsOneFreshCheck() async throws {
        // Arrange
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        await model.signInToCodeRabbit().value
        try await waitUntil { pause.pendingCount == 1 }
        // A wait step comes due while the refresh is still running.
        pause.step()
        try await waitUntil { pause.pendingCount == 1 }

        // Act
        session.complete(.offline)
        await refresh.value
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(12))
        try await waitUntil { model.state == .ready && !model.busy }

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .refresh, .waiting])
        XCTAssertEqual(pause.pendingCount, 0)
        XCTAssertEqual(model.rate?.hourly, 12)
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(model.message, "")
    }

    func testLaunchAtLoginCanBeCancelledWhileMacOSApprovalIsPending() {
        // Arrange
        let item = ControlledLoginItem()
        let model = makeModel(session: ControlledSession(), defaults: isolatedDefaults(), loginItem: item)
        model.toggleLogin(true)
        XCTAssertTrue(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "Allow this app in System Settings → General → Login Items & Extensions.")

        // Act
        model.toggleLogin(!model.loginEnabled)

        // Assert
        XCTAssertEqual(item.registrations, 1)
        XCTAssertEqual(item.cancellations, 1)
        XCTAssertFalse(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "")
    }

    func testFailedLaunchAtLoginRegistrationLeavesTheSwitchOffAndShowsTheSystemSettingsRecovery() {
        // Arrange
        let item = ControlledLoginItem()
        item.registration = .failure(CocoaError(.fileWriteNoPermission))
        let model = makeModel(session: ControlledSession(), defaults: isolatedDefaults(), loginItem: item)

        // Act
        model.toggleLogin(true)

        // Assert
        XCTAssertEqual(item.registrations, 1)
        XCTAssertEqual(item.cancellations, 0)
        XCTAssertFalse(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "Check this app in System Settings → General → Login Items & Extensions.")
    }

    func testLaunchAtLoginReflectsEnabledRegistrationAndExternalChangesWhenThePopoverReopens() async throws {
        // Arrange
        let item = ControlledLoginItem()
        item.registration = .success(.enabled)
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), loginItem: item)
        model.willOpen()
        model.didShow()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        try await waitUntil { !model.busy }
        XCTAssertFalse(model.loginEnabled)
        XCTAssertEqual(item.registrations, 0)

        // Act
        model.toggleLogin(true)
        XCTAssertTrue(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "")
        model.willClose()
        model.didClose()
        item.status = .requiresApproval
        model.willOpen()
        model.didShow()
        XCTAssertTrue(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "Allow this app in System Settings → General → Login Items & Extensions.")
        model.willClose()
        model.didClose()
        item.status = .notRegistered
        model.willOpen()

        // Assert
        XCTAssertFalse(model.loginEnabled)
        XCTAssertEqual(model.loginMessage, "")
        XCTAssertEqual(item.registrations, 1)
        XCTAssertEqual(item.cancellations, 0)
    }

    func testAFailedOpenInChromeKeepsTheReadingAndSaysChromeIsNotInstalled() async throws {
        // Arrange
        let session = ControlledSession()
        let opener = ChromeOpener(result: .notInstalled)
        let model = makeModel(session: session, defaults: isolatedDefaults(), opener: opener)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(7))
        await first.value

        // Act
        await model.openDashboard().value

        // Assert
        XCTAssertEqual(opener.opened, [URL(string: "https://app.coderabbit.ai/dashboard/review-capacity?view=my")!])
        XCTAssertEqual(model.rate?.hourly, 7)
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.notice, "Google Chrome isn’t installed.")
    }

    func testOpeningThePopoverKeepsTheLastReadingOnScreenWhileTheNewReadRuns() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        clock.now = Date(timeIntervalSince1970: 1_120)
        model.willOpen()
        try await waitUntil { session.pendingCount == 1 }

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .popover])
        XCTAssertTrue(model.busy)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Date(timeIntervalSince1970: 1_000))
        XCTAssertFalse(model.dimsReading)
        session.complete(ready(9))
        try await waitUntil { !model.busy }
    }

    // MARK: One state per outcome

    func testNoSignInFoundHidesTheReadingAndOffersSignIn() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.noSignIn)
        await read.value

        // Assert
        XCTAssertEqual(model.state, .noSignIn)
        XCTAssertEqual(model.state.action, .signIn)
        XCTAssertFalse(model.showsReading)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertEqual(model.message, "No CodeRabbit sign-in was found in Chrome.")
    }

    func testAnExpiredSignInKeepsTheDatedReadingDimmedAndOffersSignIn() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await read.value

        // Assert
        XCTAssertEqual(model.state, .signInExpired)
        XCTAssertEqual(model.state.action, .signIn)
        XCTAssertTrue(model.showsReading)
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Self.launchDate)
        XCTAssertEqual(model.message, "Your CodeRabbit sign-in has ended. Sign in again in Chrome.")
    }

    func testPermissionNeededKeepsTheDatedReadingDimmedAndOffersUseChromeSignIn() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.permissionNeeded)
        await read.value

        // Assert
        XCTAssertEqual(model.state, .permissionNeeded)
        XCTAssertEqual(model.state.action, .useChromeSignIn)
        XCTAssertTrue(model.showsReading)
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Self.launchDate)
        XCTAssertEqual(model.message, "MyUsage needs your permission to read the CodeRabbit sign-in from Chrome. If you chose Allow before, that let it in for one read only.")
    }

    func testAnotherAccountOrOrganizationHidesTheReadingAndOffersOpenCodeRabbit() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.differentAccount(.anotherAccount))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .differentAccount(.anotherAccount))
        XCTAssertEqual(model.state.action, .openCodeRabbit)
        XCTAssertFalse(model.showsReading)
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
        XCTAssertEqual(model.message, "Chrome is signed in to another CodeRabbit account. Sign in to your own account there, then press Refresh.")
    }

    func testAChangedDataFormatShowsNoPartialNumbersAndKeepsTheEarlierReadingDimmed() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.formatChanged(rule: "band_label"))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .formatChanged(rule: "band_label"))
        XCTAssertNil(model.state.action)
        XCTAssertTrue(model.showsReading)
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Self.launchDate)
        XCTAssertNil(model.previousRate)
        XCTAssertEqual(model.message, "CodeRabbit changed its usage data. MyUsage needs an update before it can read it.")
    }

    func testAnUnavailableServerKeepsTheDatedReadingAndSaysTheRefreshFailed() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unavailable(status: "503", retryAfter: nil))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .unavailable(status: "503"))
        XCTAssertNil(model.state.action)
        XCTAssertTrue(model.showsReading)
        XCTAssertFalse(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Self.launchDate)
        XCTAssertEqual(model.message, "Couldn’t refresh Personal Usage · Showing the last saved reading. Refresh to retry.")
    }

    func testOfflineKeepsTheDatedReadingAndSaysItIsTheLastSavedOne() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.offline)
        await read.value

        // Assert
        XCTAssertEqual(model.state, .offline)
        XCTAssertNil(model.state.action)
        XCTAssertTrue(model.showsReading)
        XCTAssertFalse(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Self.launchDate)
        XCTAssertEqual(model.message, "Offline · Showing the last saved reading. Refresh to retry.")
    }

    func testAnUnexpectedErrorKeepsTheDatedReadingAndPointsToTheLog() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unexpected(code: "keychain:-1"))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .unexpected(code: "keychain:-1"))
        XCTAssertNil(model.state.action)
        XCTAssertTrue(model.showsReading)
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Self.launchDate)
        XCTAssertEqual(model.message, "MyUsage hit an unexpected error. The log has the details. Press Refresh to try again.")
    }

    // MARK: First launch, upgrade and relaunch

    func testFirstLaunchWaitsForUseChromeSignInAndStartsNoReadOnItsOwn() async throws {
        // Arrange
        let session = ControlledSession(launchStatus: SessionStatus(enrolled: false, owner: nil, signedInUntil: nil))
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        model.willOpen()
        await model.refresh().value
        let scheduled = model.scheduledRead()
        try await settle()

        // Assert
        XCTAssertEqual(model.state, .firstLaunch)
        XCTAssertEqual(model.state.action, .useChromeSignIn)
        XCTAssertNil(scheduled)
        XCTAssertEqual(session.triggers, [])
        XCTAssertFalse(model.busy)
        XCTAssertEqual(model.message, "MyUsage reads your CodeRabbit sign-in from Google Chrome, so your usage appears here even when Chrome is closed.")
    }

    func testAnUpgradeShowsNoNumbersUntilUseChromeSignInThenComparesWithTheSavedVisitRate() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try saveRecord(account: "github:1001", hourly: 10, retrieved: Date(timeIntervalSince1970: 1_764_200_000),
                       previousVisitRate: 10, defaults: defaults, markers: markers)
        let session = ControlledSession(launchStatus: SessionStatus(enrolled: false, owner: "github:1001", signedInUntil: nil))
        let model = makeModel(session: session, defaults: defaults, markers: markers)
        XCTAssertEqual(model.state, .firstLaunch)
        XCTAssertFalse(model.showsReading)
        XCTAssertNil(model.rate)

        // Act
        let signIn = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(8), status: SessionStatus(enrolled: true, owner: "github:1001", signedInUntil: nil))
        await signIn.value

        // Assert
        XCTAssertEqual(session.triggers, [.signIn])
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 8)
        XCTAssertEqual(model.previousRate, 10)
    }

    func testARelaunchShowsTheOwnersSavedReadingWithItsDateBeforeAnyRead() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let firstSession = ControlledSession()
        let first = makeModel(session: firstSession, defaults: defaults, markers: markers)
        let read = first.refresh()
        try await waitUntil { firstSession.pendingCount == 1 }
        firstSession.complete(ready(10))
        await read.value

        // Act
        let secondSession = ControlledSession()
        let relaunched = makeModel(session: secondSession, defaults: defaults, markers: markers)

        // Assert
        XCTAssertEqual(secondSession.triggers, [])
        XCTAssertEqual(relaunched.state, .ready)
        XCTAssertEqual(relaunched.account, "github:1001")
        XCTAssertEqual(relaunched.rate?.hourly, 10)
        XCTAssertEqual(relaunched.rateRetrieved, Self.launchDate)
        XCTAssertEqual(relaunched.activityRetrieved, Self.launchDate)
        XCTAssertNil(relaunched.previousRate)
    }

    func testARelaunchWithoutAStoredSessionShowsTheDatedReadingDimmedAfterTheLaunchRead() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let firstSession = ControlledSession()
        let first = makeModel(session: firstSession, defaults: defaults, markers: markers)
        let read = first.refresh()
        try await waitUntil { firstSession.pendingCount == 1 }
        firstSession.complete(ready(10))
        await read.value
        let secondSession = ControlledSession()
        let relaunched = makeModel(session: secondSession, defaults: defaults, markers: markers)

        // Act
        let launchRead = try XCTUnwrap(relaunched.scheduledRead())
        try await waitUntil { secondSession.pendingCount == 1 }
        secondSession.complete(.signInExpired)
        await launchRead.value

        // Assert
        XCTAssertEqual(secondSession.triggers, [.scheduled])
        XCTAssertEqual(relaunched.state, .signInExpired)
        XCTAssertTrue(relaunched.dimsReading)
        XCTAssertEqual(relaunched.rate?.hourly, 10)
        XCTAssertEqual(relaunched.rateRetrieved, Self.launchDate)
        XCTAssertEqual(relaunched.message, "Your CodeRabbit sign-in has ended. Sign in again in Chrome.")
    }

    func testALaunchWithoutABoundOwnerDiscardsTheSavedReading() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try saveRecord(account: "github:1001", hourly: 10, retrieved: Date(timeIntervalSince1970: 1_764_200_000),
                       previousVisitRate: 9, defaults: defaults, markers: markers)

        // Act
        _ = makeModel(session: ControlledSession(launchStatus: SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)),
                      defaults: defaults, markers: markers)
        let later = makeModel(session: ControlledSession(), defaults: defaults, markers: markers)

        // Assert
        XCTAssertNil(defaults.data(forKey: "verified-chrome-personal-usage-v1"))
        XCTAssertFalse(later.showsReading)
        XCTAssertNil(later.account)
        XCTAssertNil(later.rate)
        XCTAssertNil(later.activity)
    }

    func testTheSavedReadingOfAnotherAccountIsNeverShown() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try saveRecord(account: "github:2002", hourly: 10, retrieved: Date(timeIntervalSince1970: 1_764_200_000),
                       previousVisitRate: nil, defaults: defaults, markers: markers)
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: defaults, markers: markers)
        XCTAssertFalse(model.showsReading)

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.offline)
        await read.value

        // Assert
        XCTAssertEqual(model.state, .offline)
        XCTAssertFalse(model.showsReading)
        XCTAssertNil(model.account)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.activity)
    }

    // MARK: Schedule and wake

    func testTheScheduleReadsOnceTheOwnerEnrolled() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let read = try XCTUnwrap(model.scheduledRead())
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await read.value

        // Assert
        XCTAssertEqual(session.triggers, [.scheduled])
        XCTAssertEqual(model.rate?.hourly, 10)
    }

    func testChromeDataBlockedByMacOSKeepsTheDatedReadingDimmedAndSaysWhereToAllowTheAccess() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.chromeDataBlocked)
        await read.value

        // Assert
        XCTAssertEqual(model.state, .chromeDataBlocked)
        XCTAssertEqual(model.action, .openSystemSettings)
        XCTAssertFalse(model.offersChromeSignInRetry)
        XCTAssertNil(model.chromeSignInRetryCue)
        XCTAssertTrue(model.showsReading)
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.message, "macOS blocked MyUsage from Google Chrome’s data. In Files & Folders, turn on Google Chrome under MyUsage.")
    }

    func testChromeDataBlockedAtTheFirstPressOffersOpenSystemSettingsFirstAndUseChromeSignInAsTheNextStep() async throws {
        // Arrange
        let notEnrolled = SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)
        let session = ControlledSession(launchStatus: notEnrolled)
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let press = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.chromeDataBlocked, status: notEnrolled)
        await press.value

        // Assert
        XCTAssertEqual(model.state, .chromeDataBlocked)
        XCTAssertEqual(model.action, .openSystemSettings)
        XCTAssertTrue(model.offersChromeSignInRetry)
    }

    func testAnOwnerBlockedAtTheFirstPressCanUseChromeSignInAgainWithoutQuittingMyUsage() async throws {
        // Arrange
        let notEnrolled = SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)
        let session = ControlledSession(launchStatus: notEnrolled)
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let press = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.chromeDataBlocked, status: notEnrolled)
        await press.value

        // Act: the owner allowed the access and presses the second button.
        let again = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10), status: SessionStatus(enrolled: true, owner: "github:1001", signedInUntil: nil))
        await again.value

        // Assert
        XCTAssertEqual(session.triggers, [.signIn, .signIn])
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertFalse(model.offersChromeSignInRetry)
    }

    func testOpenSystemSettingsOpensTheFilesAndFoldersPaneOfPrivacyAndSecurity() async throws {
        // Arrange
        let session = ControlledSession()
        let settings = SettingsOpener()
        let model = makeModel(session: session, defaults: isolatedDefaults(), settings: settings)
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.chromeDataBlocked)
        await read.value

        // Act
        model.openChromeDataSettings()

        // Assert
        XCTAssertEqual(settings.urls.map(\.absoluteString),
                       ["x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders"])
        XCTAssertEqual(model.notice, "")
    }

    func testASystemSettingsThatDoesNotOpenIsSaidInThePopover() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), settings: SettingsOpener(opens: false))
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.chromeDataBlocked)
        await read.value

        // Act
        model.openChromeDataSettings()

        // Assert
        XCTAssertEqual(model.notice, "Couldn’t open System Settings. Open it and go to Privacy & Security → Files & Folders.")
    }

    func testTheScheduleDoesNotReadWhileMacOSBlocksChromesData() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.chromeDataBlocked)
        await first.value

        // Act
        let scheduled = model.scheduledRead()
        try await settle()

        // Assert
        XCTAssertNil(scheduled)
        XCTAssertEqual(session.triggers, [.refresh])
        XCTAssertEqual(model.state, .chromeDataBlocked)
    }

    func testTheSignInWaitEndsWhenALookFindsChromesDataBlockedSoMacOSIsNotAskedEveryThreeSeconds() async throws {
        // Arrange
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await first.value
        await model.signInToCodeRabbit().value
        try await waitUntil { pause.pendingCount == 1 }

        // Act
        pause.step()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.chromeDataBlocked)
        try await waitUntil { !model.busy }
        try await settle()

        // Assert
        XCTAssertEqual(model.state, .chromeDataBlocked)
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(pause.pendingCount, 0)
        XCTAssertEqual(session.triggers, [.refresh, .waiting])
    }

    func testTheScheduleDoesNotReadWhilePermissionIsNeeded() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.permissionNeeded)
        await first.value

        // Act
        let scheduled = model.scheduledRead()
        try await settle()

        // Assert
        XCTAssertNil(scheduled)
        XCTAssertEqual(session.triggers, [.refresh])
        XCTAssertEqual(model.state, .permissionNeeded)
    }

    func testTheScheduleHoldsBackDuringA429WaitAndReadsOnceItHasPassed() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unavailable(status: "429", retryAfter: Date(timeIntervalSince1970: 1_600)))
        await first.value

        // Act
        clock.now = Date(timeIntervalSince1970: 1_599)
        let duringWait = model.scheduledRead()
        clock.now = Date(timeIntervalSince1970: 1_601)
        let afterWait = model.scheduledRead()
        try await waitUntil { session.pendingCount == 1 }

        // Assert
        XCTAssertNil(duringWait)
        XCTAssertNotNil(afterWait)
        XCTAssertEqual(session.triggers, [.refresh, .scheduled])
        session.complete(ready(10))
        await afterWait?.value
    }

    func testRefreshPressedDuringA429WaitStillReads() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unavailable(status: "429", retryAfter: Date(timeIntervalSince1970: 1_600)))
        await first.value

        // Act
        clock.now = Date(timeIntervalSince1970: 1_100)
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await refresh.value

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .refresh])
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 10)
    }

    func testWakingMoreThanThirtyMinutesAfterTheLastReadReadsOnce() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 10_000))
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        clock.now = Date(timeIntervalSince1970: 10_000 + 31 * 60)
        let wake = model.didWake()
        try await waitUntil { session.pendingCount == 1 }

        // Assert
        XCTAssertNotNil(wake)
        XCTAssertEqual(session.triggers, [.refresh, .scheduled])
        session.complete(ready(9))
        await wake?.value
    }

    func testWakingSoonAfterTheLastReadDoesNotRead() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 10_000))
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        clock.now = Date(timeIntervalSince1970: 10_000 + 10 * 60)
        let wake = model.didWake()
        try await settle()

        // Assert
        XCTAssertNil(wake)
        XCTAssertEqual(session.triggers, [.refresh])
    }

    // MARK: Use Chrome Sign-In

    func testUseChromeSignInAsksForThePopoverOnceItsReadFinished() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        var showRequests = 0
        model.onShowRequested = { showRequests += 1 }

        // Act
        let signIn = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        XCTAssertTrue(model.readingSignIn)
        XCTAssertEqual(showRequests, 0)
        session.complete(ready(10))
        await signIn.value
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(11))
        await refresh.value

        // Assert
        XCTAssertEqual(session.triggers, [.signIn, .refresh])
        XCTAssertEqual(showRequests, 1)
        XCTAssertFalse(model.readingSignIn)
        XCTAssertEqual(model.rate?.hourly, 11)
    }

    func testUseChromeSignInDropsASilentReadAndStartsOnlyOnceThatReadHasLeftTheSession() async throws {
        // Arrange
        let session = ControlledSession()
        let log = DiagnosticLog()
        let model = makeModel(session: session, defaults: isolatedDefaults(), log: log)
        let silent = model.refresh()
        try await waitUntil { session.pendingCount == 1 }

        // Act
        let signIn = model.useChromeSignIn()
        // The dropped read is cancelled, so the session ends it by itself; its result changes nothing.
        await silent.value
        XCTAssertNil(model.rate)
        XCTAssertTrue(model.busy)
        XCTAssertTrue(model.readingSignIn)
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await signIn.value

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .signIn])
        XCTAssertEqual(session.mostPendingAtOnce, 1)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(log.entries.map(\.trigger), [.refresh, .signIn])
        XCTAssertEqual(log.entries.map(\.outcome), [.cancelled, .ready])
    }

    func testAnUnexpectedErrorBeforeEnrollmentStillOffersUseChromeSignIn() async throws {
        // Arrange
        let notEnrolled = SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)
        let session = ControlledSession(launchStatus: notEnrolled)
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let press = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unexpected(code: "chrome:load_failed"), status: notEnrolled)
        await press.value
        let refresh = model.refresh()
        await refresh.value
        try await settle()

        // Assert
        XCTAssertEqual(model.state, .unexpected(code: "chrome:load_failed"))
        XCTAssertEqual(model.action, .useChromeSignIn)
        XCTAssertFalse(model.enrolled)
        XCTAssertEqual(session.triggers, [.signIn])
    }

    // MARK: The two-minute wait

    func testSignInToCodeRabbitOpensTheLoginPageAndWaitsWithOneCheckPerStepUntilASessionIsFound() async throws {
        // Arrange
        let session = ControlledSession()
        let opener = ChromeOpener()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), opener: opener, pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await first.value

        // Act
        await model.signInToCodeRabbit().value
        XCTAssertEqual(opener.opened, [URL(string: "https://app.coderabbit.ai/login")!])
        XCTAssertTrue(model.waitingForSignIn)
        XCTAssertEqual(model.message, "Waiting for your sign-in in Chrome…")
        try await waitUntil { pause.pendingCount == 1 }
        pause.step()
        try await waitUntil { session.pendingCount == 1 }
        XCTAssertEqual(session.triggers, [.refresh, .waiting])
        session.complete(.signInExpired)
        try await waitUntil { pause.pendingCount == 1 }
        XCTAssertTrue(model.waitingForSignIn)
        pause.step()
        try await waitUntil { session.pendingCount == 1 }
        XCTAssertEqual(session.triggers, [.refresh, .waiting, .waiting])
        session.complete(ready(10))
        try await waitUntil { !model.waitingForSignIn }
        try await settle()

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .waiting, .waiting])
        XCTAssertEqual(pause.pendingCount, 0)
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.message, "")
    }

    func testTheSignInWaitStopsAfterFortyChecks() async throws {
        // Arrange
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await first.value
        await model.signInToCodeRabbit().value

        // Act
        for _ in 1...40 {
            try await waitUntil { pause.pendingCount == 1 }
            pause.step()
            try await waitUntil { session.pendingCount == 1 }
            session.complete(.signInExpired)
        }
        try await waitUntil { !model.waitingForSignIn }
        try await settle()

        // Assert
        XCTAssertEqual(session.triggers.count, 41)
        XCTAssertEqual(session.triggers.filter { $0 == .waiting }.count, 40)
        XCTAssertEqual(pause.pendingCount, 0)
        XCTAssertEqual(model.state, .signInExpired)
        XCTAssertEqual(model.message, "Your CodeRabbit sign-in has ended. Sign in again in Chrome.")
    }

    // MARK: Diagnostics

    func testEveryReadLogsOneLineWithItsOwnRequestIDAndTrigger() async throws {
        // Arrange
        let session = ControlledSession()
        let log = DiagnosticLog()
        let model = makeModel(session: session, defaults: isolatedDefaults(), log: log)

        // Act
        model.willOpen()
        model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        try await waitUntil { !model.busy }
        let second = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.offline)
        await second.value

        // Assert
        XCTAssertEqual(log.entries.map(\.trigger), [.popover, .refresh])
        XCTAssertEqual(log.entries.map(\.outcome), [.ready, .offline])
        XCTAssertEqual(log.entries.map(\.detail), [nil, nil])
        XCTAssertEqual(Set(log.entries.map(\.requestID)).count, 2)
        XCTAssertEqual(log.entries.map(\.version), ["9.9.9", "9.9.9"])
    }

    func testAChangedDataFormatIsLoggedWithTheRuleThatBroke() async throws {
        // Arrange
        let session = ControlledSession()
        let log = DiagnosticLog()
        let model = makeModel(session: session, defaults: isolatedDefaults(), log: log)

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.formatChanged(rule: "day_total"))
        await read.value

        // Assert
        let entry = try XCTUnwrap(log.entries.first)
        XCTAssertEqual(log.entries.count, 1)
        XCTAssertEqual(entry.trigger, .refresh)
        XCTAssertEqual(entry.outcome, .formatChanged)
        XCTAssertEqual(entry.detail, "rule=day_total")
        XCTAssertEqual(entry.line, "provider=coderabbit trigger=refresh outcome=format_changed rule=day_total duration_ms=\(entry.durationMilliseconds) request_id=\(entry.requestID.uuidString) version=9.9.9")
    }

    func testAnUnavailableServerIsLoggedWithItsStatus() async throws {
        // Arrange
        let session = ControlledSession()
        let log = DiagnosticLog()
        let model = makeModel(session: session, defaults: isolatedDefaults(), log: log)

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unavailable(status: "503", retryAfter: nil))
        await read.value

        // Assert
        XCTAssertEqual(log.entries.map(\.outcome), [.unavailable])
        XCTAssertEqual(log.entries.map(\.detail), ["status=503"])
    }

    func testAnUnexpectedErrorIsLoggedWithItsErrorCode() async throws {
        // Arrange
        let session = ControlledSession()
        let log = DiagnosticLog()
        let model = makeModel(session: session, defaults: isolatedDefaults(), log: log)

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unexpected(code: "keychain:-1"))
        await read.value

        // Assert
        XCTAssertEqual(log.entries.map(\.outcome), [.unexpected])
        XCTAssertEqual(log.entries.map(\.detail), ["error=keychain:-1"])
    }

    func testASupersededReadLeavesTheStateAndReadingAsTheyWereAndIsLogged() async throws {
        // Arrange
        let session = ControlledSession()
        let log = DiagnosticLog()
        let model = makeModel(session: session, defaults: isolatedDefaults(), log: log)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.superseded)
        await read.value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.rateRetrieved, Self.launchDate)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(log.entries.map(\.outcome), [.ready, .superseded])
    }

    // MARK: Refill forms

    func testAReadingWithoutReviewActivityShowsBaseBandRateAndBothRetrievalDates() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let quiet = CodeRabbitUsage.UsageReading(
            refill: .noActivity,
            activity: ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-27", within: 0, limited: 0, credits: 0)]))

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.ready(reading: quiet, account: "github:1001", organization: "laststance"))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertTrue(model.noActivity)
        XCTAssertEqual(model.rate, RateReading(hourly: 10, used: 0, threshold: 50, percent: 0, observed: nil))
        XCTAssertTrue(model.showsReading)
        XCTAssertEqual(model.rateRetrieved, Self.launchDate)
        XCTAssertEqual(model.activityRetrieved, Self.launchDate)
    }

    func testAnOpenEndedBandShowsTheCountWithoutThresholdOrPercentage() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let openEnded = CodeRabbitUsage.UsageReading(
            refill: .openEnded(hourly: 12, used: 84, observed: Date(timeIntervalSince1970: 0),
                               observedText: "Nov 28, 2026 at 18:51"),
            activity: ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-27", within: 84, limited: 0, credits: 0)]))

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.ready(reading: openEnded, account: "github:1001", organization: "laststance"))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertEqual(model.rate?.hourly, 12)
        XCTAssertNil(model.rate?.threshold)
        XCTAssertNil(model.rate?.percent)
        XCTAssertEqual(model.rate?.usedText, "84 reviews used in the past 7 days")
        XCTAssertFalse(model.noActivity)
    }

    // MARK: Upgrade cleanup

    func testTheFirstLaunchAfterTheUpgradeRemovesTheOldSourcesLeftoversOnce() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let leftovers = FileManager.default.temporaryDirectory.appendingPathComponent("MyUsageTests-" + UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: leftovers) }
        let webKitFolder = leftovers.appendingPathComponent("WebKit/com.example.previous")
        try FileManager.default.createDirectory(at: webKitFolder, withIntermediateDirectories: true)
        try Data("site data".utf8).write(to: webKitFolder.appendingPathComponent("data.db"))
        let looseFile = leftovers.appendingPathComponent("leftover.plist")
        try Data("old".utf8).write(to: looseFile)
        defaults.set("chrome", forKey: "personal-usage-browser")
        defaults.set(42, forKey: "confirmed-chrome-personal-tab-v1")
        defaults.set(Data("{}".utf8), forKey: "verified-personal-usage-v1")

        // Act
        _ = makeModel(session: ControlledSession(), defaults: defaults, markers: markers,
                      legacyFiles: [webKitFolder, looseFile])
        XCTAssertNil(defaults.object(forKey: "personal-usage-browser"))
        XCTAssertNil(defaults.object(forKey: "confirmed-chrome-personal-tab-v1"))
        XCTAssertNil(defaults.object(forKey: "verified-personal-usage-v1"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: webKitFolder.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: looseFile.path))
        XCTAssertTrue(defaults.bool(forKey: UsageModel.legacyCleanupKey))
        defaults.set("app", forKey: "personal-usage-browser")
        try Data("new".utf8).write(to: looseFile)
        _ = makeModel(session: ControlledSession(), defaults: defaults, markers: markers, legacyFiles: [looseFile])

        // Assert
        XCTAssertEqual(defaults.string(forKey: "personal-usage-browser"), "app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: looseFile.path))
        XCTAssertEqual(UsageModel.legacyCleanupKey, "legacy-sources-removed-v1")
    }

    // MARK: Found in review

    func testTheSignInWaitEndsWhenACheckFailsOfflineSoCodeRabbitIsNotAskedEveryThreeSeconds() async throws {
        // Arrange
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await first.value
        await model.signInToCodeRabbit().value
        try await waitUntil { pause.pendingCount == 1 }

        // Act
        pause.step()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.offline)
        try await waitUntil { !model.busy }
        try await settle()

        // Assert
        XCTAssertEqual(model.state, .offline)
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(pause.pendingCount, 0)
        XCTAssertEqual(session.triggers, [.refresh, .waiting])
    }

    func testACheckThatCameDueDuringAReadIsDroppedWhenThatReadEndsInPermissionNeeded() async throws {
        // Arrange
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await first.value
        await model.signInToCodeRabbit().value
        try await waitUntil { pause.pendingCount == 1 }
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        // A wait step comes due while the refresh is still running.
        pause.step()
        try await waitUntil { pause.pendingCount == 1 }

        // Act
        session.complete(.permissionNeeded)
        await refresh.value
        try await settle()

        // Assert
        XCTAssertEqual(model.state, .permissionNeeded)
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertFalse(model.busy)
        XCTAssertEqual(session.triggers, [.refresh, .refresh])
    }

    func testARelaunchKeepsTheReadingHiddenAfterAnotherAccountUntilTheOwnerIsVerifiedAgain() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let firstSession = ControlledSession()
        let first = makeModel(session: firstSession, defaults: defaults, markers: markers)
        let read = first.refresh()
        try await waitUntil { firstSession.pendingCount == 1 }
        firstSession.complete(ready(10))
        await read.value
        let other = first.refresh()
        try await waitUntil { firstSession.pendingCount == 1 }
        firstSession.complete(.differentAccount(.anotherAccount))
        await other.value

        // Act
        let secondSession = ControlledSession()
        let second = makeModel(session: secondSession, defaults: defaults, markers: markers)
        let stateAtLaunch = second.state
        let rateAtLaunch = second.rate
        let offline = second.refresh()
        try await waitUntil { secondSession.pendingCount == 1 }
        secondSession.complete(.offline)
        await offline.value
        let rateWhileOffline = second.rate
        let verified = second.refresh()
        try await waitUntil { secondSession.pendingCount == 1 }
        secondSession.complete(ready(8))
        await verified.value
        let third = makeModel(session: ControlledSession(), defaults: defaults, markers: markers)

        // Assert
        XCTAssertEqual(stateAtLaunch, .differentAccount(nil))
        XCTAssertNil(rateAtLaunch)
        XCTAssertNil(rateWhileOffline)
        XCTAssertEqual(second.rate?.hourly, 8)
        XCTAssertEqual(third.state, .ready)
        XCTAssertEqual(third.rate?.hourly, 8)
    }

    // MARK: Findings of the pull request review

    func testAChromeThatFailsToOpenIsNotReportedAsMissing() async throws {
        // Arrange
        let opener = ChromeOpener(result: .failed)
        let model = makeModel(session: ControlledSession(), defaults: isolatedDefaults(), opener: opener)

        // Act
        await model.openDashboard().value

        // Assert
        XCTAssertEqual(model.notice, "Couldn’t open Google Chrome.")
    }

    func testARefreshThatEndsOfflineAfterA429NoLongerHoldsTheScheduleBack() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 1_000))
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unavailable(status: "429", retryAfter: Date(timeIntervalSince1970: 1_600)))
        await first.value
        clock.now = Date(timeIntervalSince1970: 1_100)
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.offline)
        await refresh.value

        // Act
        clock.now = Date(timeIntervalSince1970: 1_200)
        let scheduled = model.scheduledRead()
        try await waitUntil { session.pendingCount == 1 }

        // Assert
        XCTAssertNotNil(scheduled)
        XCTAssertEqual(session.triggers, [.refresh, .refresh, .scheduled])
        session.complete(ready(10))
        await scheduled?.value
    }

    func testNoSignInWaitStartsWhenAReadNeededPermissionWhileChromeWasOpening() async throws {
        // Arrange
        let session = ControlledSession()
        let opener = ChromeOpener(held: true)
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), opener: opener, pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await first.value
        let signIn = model.signInToCodeRabbit()
        try await waitUntil { opener.opened.count == 1 }
        let refresh = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.permissionNeeded)
        await refresh.value

        // Act
        opener.release()
        await signIn.value
        try await settle()

        // Assert
        XCTAssertEqual(model.state, .permissionNeeded)
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(pause.pendingCount, 0)
        XCTAssertEqual(session.triggers, [.refresh, .refresh])
    }

    func testTheSignInWaitEndsAfterTwoMinutesHoweverLongEachLookTakes() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 5_000))
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock, pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await first.value
        await model.signInToCodeRabbit().value

        // Act: every look takes 50 seconds, so the third pause ends 150 seconds after the wait began.
        for elapsed in [50.0, 100.0] {
            try await waitUntil { pause.pendingCount == 1 }
            clock.now = Date(timeIntervalSince1970: 5_000 + elapsed)
            pause.step()
            try await waitUntil { session.pendingCount == 1 }
            session.complete(.signInExpired)
        }
        try await waitUntil { pause.pendingCount == 1 }
        clock.now = Date(timeIntervalSince1970: 5_150)
        pause.step()
        try await waitUntil { !model.waitingForSignIn }
        try await settle()

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .waiting, .waiting])
        XCTAssertEqual(pause.pendingCount, 0)
        XCTAssertEqual(model.state, .signInExpired)
    }

    func testAnUpgradeCleanupThatCouldNotRemoveTheOldSignInDataIsTriedAgainAtTheNextLaunch() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let leftovers = FileManager.default.temporaryDirectory.appendingPathComponent("MyUsageTests-" + UUID().uuidString)
        let webKitFolder = leftovers.appendingPathComponent("com.example.previous")
        try FileManager.default.createDirectory(at: webKitFolder, withIntermediateDirectories: true)
        try Data("site data".utf8).write(to: webKitFolder.appendingPathComponent("data.db"))
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leftovers.path)
            try? FileManager.default.removeItem(at: leftovers)
        }
        // A folder that may not be written to refuses the removal of what it holds.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: leftovers.path)

        // Act
        _ = makeModel(session: ControlledSession(), defaults: defaults, markers: markers, legacyFiles: [webKitFolder])
        let markedAfterTheFailedRemoval = defaults.bool(forKey: UsageModel.legacyCleanupKey)
        let presentAfterTheFailedRemoval = FileManager.default.fileExists(atPath: webKitFolder.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: leftovers.path)
        _ = makeModel(session: ControlledSession(), defaults: defaults, markers: markers, legacyFiles: [webKitFolder])

        // Assert
        XCTAssertFalse(markedAfterTheFailedRemoval)
        XCTAssertTrue(presentAfterTheFailedRemoval)
        XCTAssertFalse(FileManager.default.fileExists(atPath: webKitFolder.path))
        XCTAssertTrue(defaults.bool(forKey: UsageModel.legacyCleanupKey))
    }

    // MARK: Follow-ups of the 1.2.0 review (#8)

    // Value: protects=a reading whose band CodeRabbit did not name shows the chart and no rate, and does not say
    //   there was no activity; fails_when=the card reads "No review activity" beside a busy chart;
    //   why_new=decision on #8; seam=none; no_claim=the decoder's rule (CodeRabbitUsageTests)
    func testAReadingWithoutANamedBandShowsTheChartAndNoRateWithoutClaimingNoActivity() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let unnamed = CodeRabbitUsage.UsageReading(
            refill: .bandUnknown,
            activity: ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-28", within: 3, limited: 0, credits: 0)]))

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.ready(reading: unnamed, account: "github:1001", organization: "laststance"))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertFalse(model.noActivity)
        XCTAssertNil(model.rate)
        XCTAssertNil(model.rateRetrieved)
        XCTAssertEqual(model.activityRetrieved, Self.launchDate)
        XCTAssertTrue(model.showsReading)
    }

    // Value: protects=a reading whose band CodeRabbit did not name stays fresh for a minute, as every other reading
    //   does, so opening the popover again asks CodeRabbit nothing; fails_when=every opening sends the three requests
    //   and shows the footer's progress; why_new=found by the review of #37 (the band decision of #8 left the refill
    //   panel without a date); seam=none; no_claim=the decoder's rule (CodeRabbitUsageTests)
    func testAReadingWithoutANamedBandIsNotReadAgainWhenThePopoverOpensWithinAMinute() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let unnamed = CodeRabbitUsage.UsageReading(
            refill: .bandUnknown,
            activity: ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                      days: [UsageDay(date: "2026-11-28", within: 3, limited: 0, credits: 0)]))
        model.willOpen()
        model.didShow()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.ready(reading: unnamed, account: "github:1001", organization: "laststance"))
        try await waitUntil { !model.busy }
        model.willClose()
        model.didClose()

        // Act
        model.willOpen()

        // Assert
        XCTAssertFalse(model.busy)
        XCTAssertEqual(session.triggers, [.popover])
    }

    // Value: protects=day totals that lag behind the events once keep the reading and say CodeRabbit is still
    //   updating, logged as unavailable with the rule's name; fails_when=a lone current_record_date shows the
    //   format change; why_new=decision on #8; seam=none; no_claim=the live server's lag (scripted outcomes)
    func testALoneCurrentRecordDateKeepsTheReadingAndSaysCodeRabbitIsStillUpdating() async throws {
        // Arrange
        let session = ControlledSession()
        let log = DiagnosticLog()
        let model = makeModel(session: session, defaults: isolatedDefaults(), log: log)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.formatChanged(rule: "current_record_date"))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .unavailable(status: "current_record_date"))
        XCTAssertFalse(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 10)
        XCTAssertEqual(model.message, "CodeRabbit’s numbers are still being updated · Showing the last saved reading. MyUsage reads again in a minute.")
        XCTAssertEqual(log.entries.map(\.detail), [nil, "status=current_record_date"])
    }

    // Value: protects=after a lone current_record_date MyUsage reads again a minute later by itself;
    //   fails_when=the next read waits for the 30-minute schedule; why_new=decision on #8; seam=ControlledPause;
    //   no_claim=the length of the real pause
    func testALoneCurrentRecordDateReadsAgainAMinuteLater() async throws {
        // Arrange
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.formatChanged(rule: "current_record_date"))
        await first.value

        // Act
        try await waitUntil { pause.pendingCount == 1 }
        pause.step()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(11))
        try await waitUntil { model.state == .ready && !model.busy }

        // Assert
        XCTAssertEqual(session.triggers, [.refresh, .scheduled])
        XCTAssertEqual(model.rate?.hourly, 11)
    }

    // Value: protects=current_record_date twice in a row is shown as the format change it then is;
    //   fails_when=a lasting break is read again every minute without ever being named; why_new=decision on #8;
    //   seam=none; no_claim=how long CodeRabbit's lag can last
    func testCurrentRecordDateTwiceInARowIsShownAsAFormatChange() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.formatChanged(rule: "current_record_date"))
        await first.value

        // Act
        let second = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.formatChanged(rule: "current_record_date"))
        await second.value

        // Assert
        XCTAssertEqual(model.state, .formatChanged(rule: "current_record_date"))
    }

    // Value: protects=before the first Use Chrome Sign-In got through, an unexpected error names the button that
    //   reads, Use Chrome Sign-In, and not the Refresh that is off; fails_when=the sentence says "Press Refresh";
    //   why_new=finding of #8; seam=none; no_claim=the enrolled sentence, which the state tests above pin
    func testAnUnexpectedErrorBeforeTheFirstSignInNamesUseChromeSignInNotTheDisabledRefresh() async throws {
        // Arrange
        let notEnrolled = SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)
        let session = ControlledSession(launchStatus: notEnrolled)
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let press = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unexpected(code: "chrome:load_failed"), status: notEnrolled)
        await press.value

        // Assert
        XCTAssertFalse(model.enrolled)
        XCTAssertEqual(model.message, "MyUsage hit an unexpected error. The log has the details. Press Use Chrome Sign-In to try again.")
    }

    // Value: protects=the permission sentence says why it came back after Allow, as the README does;
    //   fails_when=the popover asks again without the reason; why_new=finding of #8; seam=none;
    //   no_claim=what macOS shows at the prompt
    func testPermissionNeededSaysThatAllowLetMyUsageInForOneReadOnly() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.permissionNeeded)
        await read.value

        // Assert
        XCTAssertEqual(model.message, "MyUsage needs your permission to read the CodeRabbit sign-in from Chrome. If you chose Allow before, that let it in for one read only.")
        XCTAssertEqual(model.action, .useChromeSignIn)
    }

    // Value: protects=after an unexpected error the earlier numbers are dimmed and called the last saved reading,
    //   as in the other states that keep them; fails_when=they stay at full strength with no word that they are
    //   old; why_new=finding of #8; seam=none; no_claim=the retrieval date, which the section always shows
    func testAnUnexpectedErrorDimsTheEarlierNumbersAndCallsThemTheLastSavedReading() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.unexpected(code: "chrome:load_failed"))
        await read.value

        // Assert
        XCTAssertTrue(model.dimsReading)
        XCTAssertEqual(model.lastReadingLabel, "Last saved reading")
        XCTAssertEqual(model.rate?.hourly, 10)
    }

    // Value: protects=a reading restored from disk is never drawn as the current one: dimmed and called the last
    //   saved reading until a read of this run verifies the account, so a save that failed before a restart cannot
    //   pass an older reading off as the latest; fails_when=the restored reading is drawn at full strength before
    //   any read, or stays dimmed after a verified one; why_new=decision on #8; seam=the cache shared by two models;
    //   no_claim=which record the cache returns after a restart (UsagePersistenceTests)
    func testAReadingRestoredAtLaunchIsDrawnAsTheLastSavedReadingUntilAReadVerifiesIt() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        try saveRecord(account: "github:1001", hourly: 10, retrieved: Date(timeIntervalSince1970: 1_764_200_000),
                       previousVisitRate: nil, defaults: defaults, markers: markers)
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: defaults, markers: markers)
        let restoredDimmed = model.dimsReading
        let restoredLabel = model.lastReadingLabel

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(11))
        await read.value

        // Assert
        XCTAssertEqual(model.state, .ready)
        XCTAssertTrue(restoredDimmed)
        XCTAssertEqual(restoredLabel, "Last saved reading")
        XCTAssertFalse(model.dimsReading)
        XCTAssertEqual(model.rate?.hourly, 11)
    }

    // Value: protects=a state whose own button leads into Chrome shows that one route, and a reading keeps Open
    //   Personal Usage; fails_when=the link stands beside Sign In to CodeRabbit or Open CodeRabbit, or leaves a
    //   reading; why_new=the rule lived only in the view (#8); seam=none; no_claim=the owner's choice to hide links
    func testOpenPersonalUsageGivesWayToTheStatesOwnButtonIntoChrome() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value
        let besideAReading = model.showsPersonalUsageLink

        // Act
        let expired = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.signInExpired)
        await expired.value
        let besideSignIn = model.showsPersonalUsageLink
        let other = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.differentAccount(.anotherAccount))
        await other.value
        let besideOpenCodeRabbit = model.showsPersonalUsageLink

        // Assert
        XCTAssertTrue(besideAReading)
        XCTAssertFalse(besideSignIn)
        XCTAssertFalse(besideOpenCodeRabbit)
    }

    // Value: protects=one progress indicator per read: the footer's only while a read runs over a reading;
    //   fails_when=the footer spins beside the "Reading Personal Usage…" line or the Use Chrome Sign-In row, or not
    //   at all over a reading; why_new=the rule lived only in the view (#8); seam=none; no_claim=further providers
    func testTheFooterShowsCodeRabbitsProgressOnlyWhileAReadRunsOverAReading() async throws {
        // Arrange
        let session = ControlledSession(launchStatus: SessionStatus(enrolled: false, owner: nil, signedInUntil: nil))
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let press = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        let duringTheSignInRead = model.showsFooterProgress
        session.complete(.noSignIn, status: SessionStatus(enrolled: true, owner: nil, signedInUntil: nil))
        await press.value
        let withoutAReading = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        let overNoReading = model.showsFooterProgress
        session.complete(ready(10), status: SessionStatus(enrolled: true, owner: "github:1001", signedInUntil: nil))
        await withoutAReading.value
        let overAReading = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        let overTheReading = model.showsFooterProgress
        session.complete(ready(11))
        await overAReading.value

        // Assert
        XCTAssertFalse(duringTheSignInRead)
        XCTAssertFalse(overNoReading)
        XCTAssertTrue(overTheReading)
        XCTAssertFalse(model.showsFooterProgress)
    }

    // Value: protects=the blocked state's second button says when to press it; fails_when=Use Chrome Sign-In
    //   under Open System Settings has no cue above it; why_new=the cue is new (#8); seam=none;
    //   no_claim=where the cue is drawn, and the enrolled case, which the blocked-state test above pins
    func testTheBlockedFirstPressAsksAlreadyTurnedOnGoogleChromeAboveItsSecondButton() async throws {
        // Arrange
        let notEnrolled = SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)
        let session = ControlledSession(launchStatus: notEnrolled)
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let press = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.chromeDataBlocked, status: notEnrolled)
        await press.value

        // Assert
        XCTAssertTrue(model.offersChromeSignInRetry)
        XCTAssertEqual(model.chromeSignInRetryCue, "Already turned on Google Chrome?")
    }

    // Value: protects=another organization asks for laststance and nothing else; fails_when=the sentence of
    //   another account or of two accounts shows instead; why_new=one sentence served three cases (#8); seam=none;
    //   no_claim=how the session tells the cases apart (CodeRabbitSessionTests)
    func testAnotherOrganizationAsksTheOwnerToSwitchToLaststance() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.differentAccount(.anotherOrganization))
        await read.value

        // Assert
        XCTAssertEqual(model.message, "CodeRabbit has another organization selected. Switch to laststance in CodeRabbit, then press Refresh.")
        XCTAssertFalse(model.offersChromeDataSettings)
    }

    // Value: protects=two accounts at the first sign-in ask the owner to sign out of the other one;
    //   fails_when=the popover asks for laststance, which both accounts already have; why_new=one sentence served
    //   three cases (#8); seam=none; no_claim=which account the owner keeps
    func testTwoAccountsAtTheFirstSignInAskTheOwnerToSignOutOfTheOtherOne() async throws {
        // Arrange
        let session = ControlledSession(launchStatus: SessionStatus(enrolled: false, owner: nil, signedInUntil: nil))
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let press = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.differentAccount(.twoAccounts), status: SessionStatus(enrolled: true, owner: nil, signedInUntil: nil))
        await press.value

        // Assert
        XCTAssertEqual(model.message, "Chrome is signed in to two CodeRabbit accounts, so MyUsage can’t tell which is yours. Sign out of the other one, then press Refresh.")
        XCTAssertEqual(model.action, .openCodeRabbit)
    }

    // Value: protects=a relaunch that only remembers another account or organization does not guess which, and
    //   asks for a read; fails_when=the remembered state names one case as if it had been checked; why_new=the
    //   cases are told apart now and the memory keeps none of them (#8); seam=the preferences;
    //   no_claim=the launch read that follows
    func testARelaunchThatRemembersAnotherAccountAsksForARefreshWithoutNamingACase() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let markers = testCacheDirectory(for: defaults)
        let firstSession = ControlledSession()
        let first = makeModel(session: firstSession, defaults: defaults, markers: markers)
        let read = first.refresh()
        try await waitUntil { firstSession.pendingCount == 1 }
        firstSession.complete(.differentAccount(.anotherOrganization))
        await read.value

        // Act
        let relaunched = makeModel(session: ControlledSession(), defaults: defaults, markers: markers)

        // Assert
        XCTAssertEqual(relaunched.state, .differentAccount(nil))
        XCTAssertEqual(relaunched.message, "When MyUsage last read it, CodeRabbit was signed in to another account or organization. Press Refresh to check again.")
    }

    // Value: protects=another organization found while macOS blocks Chrome's data says that MyUsage could not
    //   look in Chrome, and offers Open System Settings under Open CodeRabbit; fails_when=the block goes unsaid or
    //   the second button is missing; why_new=proposal of #8; seam=none; no_claim=the buttons' look
    func testAnotherOrganizationWhileMacOSBlocksChromesDataSaysSoAndOffersOpenSystemSettingsToo() async throws {
        // Arrange
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults())

        // Act
        let read = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.differentAccount(.anotherOrganization, chromeDataBlocked: true))
        await read.value

        // Assert
        XCTAssertEqual(model.message, "CodeRabbit has another organization selected. Switch to laststance in CodeRabbit, then press Refresh. macOS also blocks MyUsage from Google Chrome’s data, so it can’t look there for another sign-in. In Files & Folders, turn on Google Chrome under MyUsage.")
        XCTAssertEqual(model.action, .openCodeRabbit)
        XCTAssertTrue(model.offersChromeDataSettings)
    }

    // Value: protects=waking after a backward system clock jump triggers a catch-up read instead of suppressing wake
    //   reads until the old timestamp is passed; fails_when=elapsed < 0 skips didWake; why_new=backward clock guard;
    //   seam=TestClock; no_claim=NSWorkspace.didWakeNotification
    func testWakingAfterABackwardClockStepTriggersACatchUpRead() async throws {
        // Arrange
        let clock = TestClock(Date(timeIntervalSince1970: 20_000))
        let session = ControlledSession()
        let model = makeModel(session: session, defaults: isolatedDefaults(), clock: clock)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(ready(10))
        await first.value

        // Act: system clock jumps back 2 hours before wake.
        clock.now = Date(timeIntervalSince1970: 20_000 - 2 * 3_600)
        let wake = model.didWake()
        try await waitUntil { session.pendingCount == 1 }

        // Assert
        XCTAssertNotNil(wake)
        XCTAssertEqual(session.triggers, [.refresh, .scheduled])
        session.complete(ready(10))
        await wake?.value
    }

    // Value: protects=Disconnect cancels any scheduled 60s lagRetry task and clears recordDateLagged so a reconnect
    //   starts clean instead of inheriting stale lag state; fails_when=lagRetry fires after Disconnect or a single
    //   current_record_date immediately shows formatChanged after reconnect; why_new=disconnect cleanup fix;
    //   seam=ControlledPause; no_claim=real Keychain
    func testDisconnectCancelsPendingLagRetryAndResetsRecordDateLaggedState() async throws {
        // Arrange
        let session = ControlledSession()
        let pause = ControlledPause()
        let model = makeModel(session: session, defaults: isolatedDefaults(), pause: pause)
        let first = model.refresh()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.formatChanged(rule: UsageState.recordDateRule))
        await first.value
        try await waitUntil { pause.pendingCount == 1 }

        // Act: disconnect while lagRetry is sleeping; disconnect cancels the pending pause cleanly.
        await model.disconnect().value
        try await waitUntil { pause.pendingCount == 0 }
        try await settle()
        let reEnroll = model.useChromeSignIn()
        try await waitUntil { session.pendingCount == 1 }
        session.complete(.formatChanged(rule: UsageState.recordDateRule),
                         status: SessionStatus(enrolled: true, owner: "github:1001", signedInUntil: nil))
        await reEnroll.value

        // Assert: first current_record_date after reconnect is treated as unavailable (not immediate formatChanged).
        XCTAssertEqual(model.state, .unavailable(status: UsageState.recordDateRule))
        XCTAssertEqual(session.triggers, [.refresh, .signIn])
    }
}
