import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// Collects the diagnostics a model records, in place of the unified log.
private final class DiagnosticSink {
    var entries: [UsageReadDiagnostic] = []
}

/// When a further provider reads, what it shows after a press, and what it writes to the log.
@MainActor final class ProviderModelTests: XCTestCase {
    private let text = ProviderText(
        name: "Fake Provider", logName: "fake_provider", subtitle: "Credit", button: "Add Account",
        invitation: "Fake Provider can be shown here.", addHint: "To add another account, sign in to it in Chrome.",
        signInTitle: "Sign In to Fake Provider", signInURL: URL(string: "https://example.invalid/sign-in")!,
        removeTitle: { "Remove \($0)" },
        removalFailed: "The Keychain kept this fake sign-in, so the account stays.")

    /// A card of an obviously fake account.
    private func card(_ id: String, title: String = "fake-account@example.invalid") -> QuotaCard {
        QuotaCard(id: id, title: title, badge: "Fake",
                  lines: [.meter(label: "Fake credit", usedPercent: 25, value: "$75.00 left", ends: nil, kind: .credit)],
                  retrieved: Date(timeIntervalSince1970: 1_796_000_000))
    }

    private func connected(_ ids: [String] = ["a"]) -> ProviderSnapshot {
        ProviderSnapshot(cards: ids.map { card($0) }, problems: [:], connected: true)
    }

    private func makeModel(_ source: ControlledSource, clock: ManualClock = ManualClock(),
                           log: DiagnosticSink = DiagnosticSink()) -> ProviderModel {
        ProviderModel(source: source, text: text, now: { clock.now }, openInChrome: { _ in .opened },
                      openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { log.entries.append($0) })
    }

    // Value: protects=without a stored sign-in nothing is read before a press; fails_when=opening, Refresh or
    //   the schedule start a read; why_new=new model; seam=none; no_claim=the real stores (scripted source)
    func testAProviderWithoutAStoredSignInReadsNothingByItself() async {
        // Arrange
        let source = ControlledSource()
        let model = makeModel(source)
        await model.restore().value

        // Act
        model.willOpen()
        let refresh = model.refresh()
        let scheduled = model.scheduledRead()

        // Assert
        XCTAssertNil(refresh)
        XCTAssertNil(scheduled)
        XCTAssertEqual(source.calls, ["snapshot"])
        XCTAssertFalse(model.connected)
    }

    // Value: protects=after a relaunch the stored cards are on screen before any request; fails_when=the
    //   section starts empty until the first read ends; why_new=new model; seam=none; no_claim=preferences on disk
    func testTheStoredCardsAreShownAtLaunchWithoutARequest() async {
        // Arrange
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source)

        // Act
        await model.restore().value

        // Assert
        XCTAssertEqual(model.cards.map(\.id), ["a", "b"])
        XCTAssertTrue(model.connected)
        XCTAssertEqual(source.calls, ["snapshot"])
    }

    // Value: protects=two refreshes at once share one read; fails_when=a second request is sent while one runs;
    //   why_new=new model; seam=none; no_claim=the network (scripted source)
    func testTwoRefreshesWhileOneIsRunningShareOneRead() async throws {
        // Arrange
        let source = ControlledSource(connected())
        let model = makeModel(source)
        await model.restore().value

        // Act
        let first = try XCTUnwrap(model.refresh())
        _ = model.refresh()
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await first.value

        // Assert
        XCTAssertEqual(source.calls, ["snapshot", "refresh:refresh"])
        XCTAssertFalse(model.busy)
    }

    // Value: protects=a press during a refresh waits for it and then reads Chrome; fails_when=the press joins
    //   the refresh and never scans; why_new=found by the outside review; seam=none; no_claim=Chrome itself
    func testAPressDuringARefreshWaitsForItAndThenReadsChrome() async throws {
        // Arrange
        let source = ControlledSource(connected())
        let model = makeModel(source)
        await model.restore().value
        _ = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }

        // Act
        let press = model.connect()
        let connectsBeforeTheRefreshEnded = source.pendingConnects
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["a", "b"]),
                                             result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await press.value

        // Assert
        XCTAssertEqual(connectsBeforeTheRefreshEnded, 0)
        XCTAssertEqual(source.calls, ["snapshot", "refresh:refresh", "connect"])
        XCTAssertEqual(model.cards.map(\.id), ["a", "b"])
        XCTAssertEqual(model.notice, "Added 1 account.")
    }

    // Value: protects=a read the schedule or the popover starts while a press runs joins the press and sends no
    //   read of its own; fails_when=read() loses its press guard, so a refresh with the old sign-in runs beside
    //   the press that renews it; why_new=only a press that starts during a refresh is tested, not a read that
    //   starts during a press; seam=none; no_claim=the real actors' interleaving (scripted source)
    func testAReadThatStartsDuringAPressJoinsThePressAndSendsNothingOfItsOwn() async {
        // Arrange
        let source = ControlledSource(connected())
        let model = makeModel(source)
        await model.restore().value
        let press = model.connect()
        await settle { source.pendingConnects == 1 }

        // Act
        let scheduled = model.scheduledRead()
        model.willOpen()
        source.finishConnect(ProviderOutcome(snapshot: connected(["a", "b"]),
                                             result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await press.value
        // A read of its own would reach the source on a later turn, off the main actor; give it every chance to.
        for _ in 0..<2_000 where source.pendingRefreshes == 0 { await Task.yield() }

        // Assert
        XCTAssertNotNil(scheduled)
        XCTAssertEqual(source.calls, ["snapshot", "connect"])
        XCTAssertEqual(model.cards.map(\.id), ["a", "b"])
        XCTAssertFalse(model.busy)
    }

    // Value: protects=a section's Sign In opens the provider's own page and Open System Settings the Files &
    //   Folders pane, and each says so when Chrome or System Settings could not be opened; fails_when=another
    //   address opens, or a failure is silent; why_new=every other test stubs both to succeed; seam=none;
    //   no_claim=Launch Services and System Settings (stub closures)
    func testASectionsButtonsOpenTheirOwnAddressesAndSayWhenTheyCouldNot() async {
        // Arrange
        final class Opened { var addresses: [String] = [] }
        let opened = Opened()
        func model(chrome: ChromeOpening, settings: Bool) -> ProviderModel {
            ProviderModel(source: ControlledSource(), text: text,
                          openInChrome: { address in
                              opened.addresses.append(address.absoluteString)
                              return chrome
                          },
                          openSettings: { address in
                              opened.addresses.append(address.absoluteString)
                              return settings
                          },
                          version: "9.9.9", recordDiagnostic: { _ in })
        }
        let working = model(chrome: .opened, settings: true)
        let missing = model(chrome: .notInstalled, settings: false)
        let failing = model(chrome: .failed, settings: true)

        // Act
        await working.signIn().value
        working.openChromeDataSettings()
        let afterWorking = working.notice
        await missing.signIn().value
        let afterMissingChrome = missing.notice
        missing.openChromeDataSettings()
        let afterRefusedSettings = missing.notice
        await failing.signIn().value

        // Assert
        XCTAssertEqual(Array(opened.addresses.prefix(2)), [
            "https://example.invalid/sign-in",
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_FilesAndFolders"])
        XCTAssertEqual([afterWorking, afterMissingChrome, afterRefusedSettings, failing.notice],
                       ["", "Google Chrome isn’t installed.", "Couldn’t open System Settings.", "Couldn’t open Google Chrome."])
    }

    // Value: protects=a press that adds an account takes away the sign-in step an earlier press offered;
    //   fails_when=the stale "Sign In to …" button stays beside the new card; why_new=offers were checked
    //   after single presses only; seam=none; no_claim=the drawn button
    func testAPressThatSucceedsTakesAwayTheStepAnEarlierPressOffered() async {
        // Arrange
        let source = ControlledSource()
        let model = makeModel(source)
        await model.restore().value
        let first = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await first.value
        let offeredAfterTheFirstPress = model.offer

        // Act
        let second = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(), result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await second.value

        // Assert
        XCTAssertEqual(offeredAfterTheFirstPress, .signIn)
        XCTAssertNil(model.offer)
        XCTAssertEqual(model.notice, "Added 1 account.")
    }

    // Value: protects=a new visit takes the step a failed press offered away together with its sentence;
    //   fails_when=Open System Settings or Sign In stays beside the invitation with nothing that explains it;
    //   why_new=found by the outside design review: only the sentence was cleared; seam=none; no_claim=the drawn button
    func testANewVisitTakesAwayTheStepAFailedPressOfferedWithItsSentence() async {
        // Arrange
        let model = await press(endingIn: .chromeDataBlocked)
        let offeredAfterThePress = model.offer

        // Act
        model.willOpen()

        // Assert
        XCTAssertEqual(offeredAfterThePress, .openSystemSettings)
        XCTAssertNil(model.offer)
        XCTAssertEqual(model.notice, "")
    }

    // Value: protects=Remove or Disconnect chosen while a press runs is what stays: the account is gone once
    //   the press has ended; fails_when=the press stores the account again after the owner removed it;
    //   why_new=found by the pre-landing review: the removal ran at once and the press wrote the account
    //   back; seam=none; no_claim=the real actors' interleaving (scripted source)
    func testARemovalChosenDuringAPressIsAppliedAfterThePress() async {
        // Arrange
        let source = ControlledSource(connected())
        let model = makeModel(source)
        await model.restore().value
        let press = model.connect()
        await settle { source.pendingConnects == 1 }

        // Act
        let removal = model.remove("a")
        // A removal that did not wait would reach the source on a later turn; give it every chance to.
        for _ in 0..<2_000 { await Task.yield() }
        let callsWhileThePressRuns = source.calls
        source.finishConnect(ProviderOutcome(snapshot: connected(), result: .renewed(count: 1, unchecked: 0)))
        await press.value
        await removal.value

        // Assert
        XCTAssertEqual(callsWhileThePressRuns, ["snapshot", "connect"])
        XCTAssertEqual(source.calls, ["snapshot", "connect", "remove:a"])
        XCTAssertEqual(model.cards, [])
        XCTAssertFalse(model.connected)
    }

    // Value: protects=the … menu's Remove items are off while a press runs and on again once it has ended;
    //   fails_when=a Remove chosen during a press waits unseen, and the card and the item look unchanged until the
    //   press ends; why_new=issue #16, from the outside design review of #15; seam=none; no_claim=the drawn menu
    func testTheRemoveItemsAreOffWhileAPressRuns() async {
        // Arrange
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source)
        await model.restore().value

        // Act
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        let whileThePressRuns = model.removals.map(\.enabled)
        source.finishConnect(ProviderOutcome(snapshot: connected(["a", "b"]), result: .renewed(count: 2, unchecked: 0)))
        await press.value

        // Assert
        XCTAssertEqual(whileThePressRuns, [false, false])
        XCTAssertEqual(model.removals.map(\.enabled), [true, true])
    }

    // Value: protects=a press shows in the section from the click on, also while it waits for a refresh that
    //   is still running; fails_when=the click looks as if nothing happened and the macOS prompt appears much
    //   later; why_new=found by the pre-landing review: the press showed only once the refresh had ended;
    //   seam=none; no_claim=the drawn progress line
    func testAPressShowsFromTheClickOnWhileItWaitsForARunningRefresh() async throws {
        // Arrange
        let source = ControlledSource(connected())
        let model = makeModel(source)
        await model.restore().value
        let refresh = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }

        // Act
        let press = model.connect()
        let pressingWhileTheRefreshRuns = model.pressing
        let callsWhileTheRefreshRuns = source.calls
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await refresh.value
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(), result: .renewed(count: 1, unchecked: 0)))
        await press.value

        // Assert
        XCTAssertTrue(pressingWhileTheRefreshRuns)
        XCTAssertEqual(callsWhileTheRefreshRuns, ["snapshot", "refresh:refresh"])
        XCTAssertFalse(model.pressing)
    }

    // Value: protects=a press that waits for a running refresh says that it waits, and says that it reads the
    //   sign-in from Chrome once it does; fails_when=a waiting press already claims to read Chrome, where no macOS
    //   prompt comes yet; why_new=issue #16, from the outside design review of #15; seam=none; no_claim=the drawn line
    func testAPressThatWaitsForARunningRefreshSaysThatItWaits() async throws {
        // Arrange
        let source = ControlledSource(connected())
        let model = makeModel(source)
        await model.restore().value
        let refresh = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }

        // Act
        let press = model.connect()
        let whileTheRefreshRuns = model.pressProgress
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await refresh.value
        await settle { source.pendingConnects == 1 }
        let whileThePressReads = model.pressProgress
        source.finishConnect(ProviderOutcome(snapshot: connected(), result: .renewed(count: 1, unchecked: 0)))
        await press.value

        // Assert
        XCTAssertEqual(whileTheRefreshRuns, "Waiting for the refresh to finish…")
        XCTAssertEqual(whileThePressReads, "Reading your sign-in from Chrome…")
        XCTAssertNil(model.pressProgress)
    }

    // Value: protects=a grant's long name takes a second line and stays whole; fails_when=two grants that
    //   differ at the end of a long name look the same, because both are cut after one line;
    //   why_new=found by the outside design review; seam=none; no_claim=the drawn text itself (its height only)
    func testALongGrantNameTakesASecondLineInsteadOfBeingCutShort() {
        // Arrange
        let clock = Date(timeIntervalSince1970: 1_796_000_000)
        func height(ofACardWithTheGrant label: String) -> CGFloat {
            let card = QuotaCard(id: "a", title: "fake-account@example.invalid", badge: "Fake",
                                 lines: [.meter(label: label, usedPercent: 25, value: "$75.00 left",
                                                ends: Date(timeIntervalSince1970: 1_796_600_000), kind: .credit)],
                                 retrieved: clock)
            let view = QuotaCardView(card: card, problem: nil, clock: clock, provider: "Fake Provider",
                                     button: "Add Account")
                .frame(width: 316)
            return NSHostingView(rootView: view).fittingSize.height
        }

        // Act
        let short = height(ofACardWithTheGrant: "Fake credit")
        let long = height(ofACardWithTheGrant: "Fake credit granted for a very long fake promotion (Fake 20x)")

        // Assert: the card grows by one line of 12 pt text.
        XCTAssertGreaterThanOrEqual(long - short, 12)
        XCTAssertLessThanOrEqual(long - short, 20)
    }

    /// What VoiceOver reads of a view, element by element in its order, taken from SwiftUI's accessibility tree.
    ///
    /// SwiftUI builds the tree only while an assistive app asks for it, so the helper sets the attribute that
    /// VoiceOver sets on an app, and takes it back at teardown. A date of the last reading reads `Last reading …`,
    /// because its words depend on the Mac's time zone.
    private func spokenOrder(of view: some View) -> [String] {
        _ = NSApplication.shared
        // The setter is deprecated in name only; it is what an assistive app still sends.
        let setter = NSSelectorFromString("accessibilitySetValue:forAttribute:")
        NSApp.perform(setter, with: NSNumber(value: true), with: "AXEnhancedUserInterface")
        addTeardownBlock { @MainActor in
            NSApp.perform(setter, with: NSNumber(value: false), with: "AXEnhancedUserInterface")
        }
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        var spoken: [String] = []
        func walk(_ element: NSObject) {
            // SwiftUI's nodes answer the accessibility messages without declaring the protocol, so they are sent by name.
            func ask(_ message: String) -> Any? { element.perform(NSSelectorFromString(message))?.takeUnretainedValue() }
            let label = ask("accessibilityLabel") as? String ?? ""
            let words = label.isEmpty ? (ask("accessibilityValue") as? String ?? "") : label
            if !words.isEmpty { spoken.append(words.hasPrefix("Last reading ") ? "Last reading …" : words) }
            for case let child as NSObject in ask("accessibilityChildren") as? [Any] ?? [] { walk(child) }
        }
        walk(hosting)
        return spoken
    }

    // Value: protects=VoiceOver reads that a card could not be refreshed, what to do and the date of its last
    //   reading before its amounts; fails_when=the amounts are read first, as if they were current; why_new=issue
    //   #16, from the outside design review of #15; seam=SwiftUI's accessibility tree; no_claim=VoiceOver's own
    //   speech and the drawn colours
    func testACardThatCouldNotBeRefreshedSaysSoBeforeItsAmounts() {
        // Arrange
        let clock = Date(timeIntervalSince1970: 1_796_000_000)
        let card = QuotaCard(id: "a", title: "fake-account@example.invalid", badge: "Fake",
                             lines: [.meter(label: "Fake credit", usedPercent: 25, value: "$75.00 left",
                                            ends: Date(timeIntervalSince1970: 1_796_600_000), kind: .credit),
                                     .amount(label: "Balance", value: "$1.00")],
                             retrieved: clock)
        let view = QuotaCardView(card: card, problem: .signInEnded, clock: clock, provider: "Fake Provider",
                                 button: "Add Account")
            .frame(width: 300)

        // Act
        let spoken = spokenOrder(of: view)

        // Assert
        XCTAssertEqual(spoken, ["fake-account@example.invalid", "Not refreshed", "Fake",
                                "Sign-in ended. Sign in in Chrome, then press Add Account.", "Last reading …",
                                "Fake credit, $75.00 left, 25% used, ends in 6d 22h", "Balance, $1.00"])
    }

    // Value: protects=an organization's name has a line of its own under a long address, so it is not cut short with
    //   it; fails_when=the line is not drawn, or shares the title's line; why_new=issue #16; seam=none; no_claim=the
    //   drawn text itself (its height only)
    func testTheLineThatTellsTwoCardsApartHasALineOfItsOwn() {
        // Arrange
        let clock = Date(timeIntervalSince1970: 1_796_000_000)
        func height(ofACardWithTheLine subtitle: String?) -> CGFloat {
            let card = QuotaCard(id: "a", title: "a-very-long-fake-account-name@example.invalid", subtitle: subtitle,
                                 badge: "Fake", lines: [.amount(label: "Balance", value: "$1.00")], retrieved: clock)
            let view = QuotaCardView(card: card, problem: nil, clock: clock, provider: "Fake Provider",
                                     button: "Add Account")
                .frame(width: 300)
            return NSHostingView(rootView: view).fittingSize.height
        }

        // Act
        let without = height(ofACardWithTheLine: nil)
        let with = height(ofACardWithTheLine: "Fake Organization With A Long Name")

        // Assert: the card grows by one line of 11 pt text.
        XCTAssertGreaterThanOrEqual(with - without, 11)
        XCTAssertLessThanOrEqual(with - without, 20)
    }

    // Value: protects=the … menu's Remove items name the organization of each card that shares its title with
    //   another; fails_when=two Remove items read alike; why_new=issue #16: the name left the title for a line of
    //   its own; seam=none; no_claim=the drawn menu
    func testTheRemoveItemsNameTheLineThatTellsTwoCardsApart() async {
        // Arrange
        var first = card("a", title: "fake-account@example.invalid")
        first.subtitle = "Fake Org One"
        var second = card("b", title: "fake-account@example.invalid")
        second.subtitle = "Fake Org Two"
        let model = makeModel(ControlledSource(ProviderSnapshot(cards: [first, second], problems: [:], connected: true)))

        // Act
        await model.restore().value

        // Assert
        XCTAssertEqual(model.removals.map(\.title), ["Remove fake-account@example.invalid · Fake Org One",
                                                     "Remove fake-account@example.invalid · Fake Org Two"])
    }

    // Value: protects=after a press of any provider the popover is asked back through the hub, once;
    //   fails_when=the hub stops handing its callback to its models, so the result of a press stays unseen
    //   behind the macOS prompt; why_new=only the model's own callback was tested; seam=none;
    //   no_claim=AppDelegate.showPopover and the real NSPopover
    func testAfterAPressThePopoverIsAskedBackThroughTheHub() async {
        // Arrange
        let source = ControlledSource()
        let model = makeModel(source)
        let hub = ProviderHub(models: [model])
        var asked = 0
        hub.onShowRequested = { asked += 1 }

        // Act
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await press.value

        // Assert
        XCTAssertEqual(asked, 1)
    }

    // Value: protects=after a press the popover comes back and still says what the press did;
    //   fails_when=the reopened popover clears the notice or reads again; why_new=found by the outside review;
    //   seam=none; no_claim=the real NSPopover
    func testAfterAPressThePopoverIsAskedBackAndKeepsThePressNotice() async {
        // Arrange
        let source = ControlledSource()
        let model = makeModel(source)
        await model.restore().value
        var shows = 0
        model.onShowRequested = {
            shows += 1
            // AppDelegate starts a visit whenever it shows the popover.
            model.willOpen()
        }

        // Act
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(), result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await press.value

        // Assert
        XCTAssertEqual(shows, 1)
        XCTAssertEqual(model.notice, "Added 1 account.")
        XCTAssertEqual(source.calls, ["snapshot", "connect"])
        XCTAssertFalse(model.pressing)
    }

    /// Runs one press that ends in `result` and returns the model afterwards.
    private func press(endingIn result: ConnectResult) async -> ProviderModel {
        let source = ControlledSource()
        let model = makeModel(source)
        await model.restore().value
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: result))
        await press.value
        return model
    }

    // Value: protects=the notice says what was added, what the limit left out and what could not be checked;
    //   fails_when=a mixed press hides skipped accounts; why_new=found by the outside review; seam=none; no_claim=none beyond protects
    func testThePressNoticeSaysWhatWasAddedLeftOutAndNotChecked() async {
        // Arrange
        let results: [ConnectResult] = [.added(count: 2, overLimit: 1, unchecked: 1), .renewed(count: 1, unchecked: 0),
                                        .overLimit(count: 1)]

        // Act
        var notices: [String] = []
        for result in results { notices.append(await press(endingIn: result).notice) }

        // Assert
        XCTAssertEqual(notices, [
            "Added 2 accounts. 1 more was not added: the limit is 8 accounts. 1 sign-in could not be checked.",
            "No new account was found. The sign-in of 1 account was renewed.",
            "No account was added: the limit is 8 accounts. Remove one, then press Add Account."
        ])
    }

    // Value: protects=a press that finds no sign-in offers the sign-in page, and a blocked data folder offers
    //   System Settings; fails_when=the owner is left without a next step; why_new=new model; seam=none; no_claim=none beyond protects
    func testAPressThatCannotReadASignInOffersTheNextStep() async {
        // Arrange
        let results: [ConnectResult] = [.noSignIn, .signInEnded, .chromeDataBlocked, .permissionNeeded]

        // Act
        var offers: [ProviderOffer?] = []
        var notices: [String] = []
        for result in results {
            let model = await press(endingIn: result)
            offers.append(model.offer)
            notices.append(model.notice)
        }

        // Assert
        XCTAssertEqual(offers, [.signIn, .signIn, .openSystemSettings, nil])
        XCTAssertEqual(notices, [
            "No Fake Provider sign-in was found in Chrome. Sign in there, then press Add Account.",
            "The Fake Provider sign-in in Chrome has ended. Sign in again in Chrome, then press Add Account.",
            "macOS blocked MyUsage from Google Chrome’s data. In System Settings, open Privacy & Security, then Files & Folders, and turn on Google Chrome under MyUsage.",
            "MyUsage needs your permission to read the Fake Provider sign-in from Chrome. Press Add Account and choose Always Allow."
        ])
    }

    // Value: protects=opening the popover reads again only when the last read is older than a minute, and
    //   clears the notice of the last visit; fails_when=every open sends requests; why_new=new model; seam=none; no_claim=the network
    func testOpeningThePopoverReadsAgainOnlyWhenTheLastReadIsOlderThanAMinute() async throws {
        // Arrange
        let clock = ManualClock()
        let source = ControlledSource(connected())
        let model = makeModel(source, clock: clock)
        await model.restore().value
        let first = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await first.value

        // Act
        clock.advance(30)
        model.willOpen()
        let readsAfterThirtySeconds = source.calls.filter { $0.hasPrefix("refresh") }.count
        clock.advance(31)
        model.willOpen()
        await settle { source.pendingRefreshes == 1 }

        // Assert
        XCTAssertEqual(readsAfterThirtySeconds, 1)
        XCTAssertEqual(source.calls, ["snapshot", "refresh:refresh", "refresh:popover"])
        XCTAssertEqual(model.notice, "")
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
    }

    // Value: protects=after a wake a provider reads only when its last read is older than the schedule;
    //   fails_when=every wake sends requests; why_new=new model; seam=none; no_claim=the real wake notification
    func testAfterTheMacWakesAProviderReadsOnlyWhenItsLastReadIsOlderThanTheSchedule() async throws {
        // Arrange
        let clock = ManualClock()
        let source = ControlledSource(connected())
        let model = makeModel(source, clock: clock)
        await model.restore().value
        let first = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
        await first.value

        // Act
        clock.advance(10 * 60)
        let soon = model.didWake(interval: 30 * 60)
        clock.advance(21 * 60)
        let late = model.didWake(interval: 30 * 60)
        await settle { source.pendingRefreshes == 1 }

        // Assert
        XCTAssertNil(soon)
        XCTAssertNotNil(late)
        XCTAssertEqual(source.calls, ["snapshot", "refresh:refresh", "refresh:scheduled"])
        source.finishRefresh(ProviderOutcome(snapshot: connected()))
    }

    // Value: protects=Remove takes exactly that account's card away; fails_when=another card goes or the card
    //   stays; why_new=new model; seam=none; no_claim=the Keychain (scripted source)
    func testRemovingAnAccountTakesItsCardAway() async {
        // Arrange
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source)
        await model.restore().value

        // Act
        await model.remove("b").value

        // Assert
        XCTAssertEqual(model.cards.map(\.id), ["a"])
        XCTAssertEqual(source.calls, ["snapshot", "remove:b"])
    }

    // Value: protects=a Remove whose sign-in the Keychain keeps leaves the card, says what stayed and how to
    //   try again, and writes one line with trigger=remove and the Keychain's status; fails_when=the card goes
    //   while its sign-in stays in the Keychain with nothing on screen to remove it; why_new=issue #17, found
    //   by the review of #15; seam=none; no_claim=the real Keychain (scripted source)
    func testARemovalTheKeychainRefusesKeepsTheCardSaysWhatToDoAndWritesOneLine() async {
        // Arrange
        let log = DiagnosticSink()
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source, log: log)
        await model.restore().value
        source.keepSignIns(reporting: ProviderEvent(account: 2, code: .unexpected, detail: "error=keychain:delete:-25244"))

        // Act
        await model.remove("b").value

        // Assert
        XCTAssertEqual(model.cards.map(\.id), ["a", "b"])
        XCTAssertEqual(model.notice, "The Keychain kept this fake sign-in, so the account stays.")
        XCTAssertEqual(log.entries.map(\.trigger), [.remove])
        XCTAssertEqual(log.entries.map(\.outcome), [.unexpected])
        XCTAssertEqual(log.entries.map(\.detail), ["error=keychain:delete:-25244"])
        XCTAssertEqual(log.entries.map(\.account), [2])
    }

    // Value: protects=after a Remove the Keychain refused, the popover is asked back and keeps the sentence,
    //   because the Keychain's prompt can close it; fails_when=the owner reopens the popover and the sentence
    //   that says why the account stayed is gone; why_new=found by Devin Review on #23; seam=none;
    //   no_claim=the real prompt (the reopening runs in the closure)
    func testARemovalTheKeychainRefusedAsksThePopoverBackAndKeepsItsSentence() async {
        // Arrange
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source)
        await model.restore().value
        source.keepSignIns(reporting: ProviderEvent(account: 2, code: .unexpected, detail: "error=keychain:delete:-128"))
        var shows = 0
        model.onShowRequested = {
            shows += 1
            // AppDelegate starts a visit whenever it shows the popover.
            model.willOpen()
        }

        // Act
        await model.remove("b").value

        // Assert
        XCTAssertEqual(shows, 1)
        XCTAssertEqual(model.notice, "The Keychain kept this fake sign-in, so the account stays.")
    }

    // Value: protects=each account's read writes one line that starts with provider= and names nothing that
    //   identifies the owner; fails_when=a title, an id or a cookie reaches the log; why_new=new log fields;
    //   seam=none; no_claim=the unified log itself
    func testEveryReadWritesOneLineForEachAccountWithNothingIdentifying() async throws {
        // Arrange
        let log = DiagnosticSink()
        let source = ControlledSource(connected(["a", "b"]))
        let model = makeModel(source, log: log)
        await model.restore().value
        let read = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }

        // Act
        source.finishRefresh(ProviderOutcome(
            snapshot: ProviderSnapshot(cards: [card("a"), card("b")], problems: ["b": .signInEnded], connected: true),
            events: [ProviderEvent(account: 1, code: .ready, detail: nil),
                     ProviderEvent(account: 2, code: .signInExpired, detail: nil)]))
        await read.value

        // Assert
        let lines = log.entries.map(\.line)
        let pattern = #"^provider=fake_provider account=[12] trigger=refresh outcome=(ready|sign_in_expired) duration_ms=\d+ request_id=[0-9A-F-]{36} version=9\.9\.9$"#
        XCTAssertEqual(lines.count, 2)
        for line in lines { XCTAssertNotNil(line.range(of: pattern, options: .regularExpression), line) }
        XCTAssertEqual(log.entries.map(\.account), [1, 2])
        XCTAssertFalse(lines.joined().contains("fake-account@example.invalid"))
        XCTAssertEqual(Set(log.entries.map(\.requestID)).count, 1)
    }

    // Value: protects=a card that could not be refreshed says what to do next, and a Keychain that kept the sign-in
    //   back says to unlock the login keychain before Refresh; fails_when=a problem shows no next step, as the
    //   access-denied caption first did, or the Keychain row sends the owner to a Refresh that cannot help yet;
    //   why_new=found by the DX review; the unlock step by issue #16; seam=none; no_claim=popover layout
    func testACardThatCouldNotBeRefreshedSaysWhatToDoNext() {
        // Arrange
        let problems: [QuotaProblem] = [.signInEnded, .accessDenied, .formatChanged(rule: "muse_action"),
                                        .unavailable(status: "503"), .offline, .keychainLocked,
                                        .unexpected(code: "keychain:read:-25291")]

        // Act
        let captions = problems.map { ProviderModel.caption(for: $0, provider: "Muse", button: "Connect Muse") }

        // Assert
        XCTAssertEqual(captions, [
            "Sign-in ended. Sign in in Chrome, then press Connect Muse.",
            "This sign-in cannot read billing. Ask the organization’s owner for billing access, or remove this account.",
            "Muse changed its data. MyUsage needs an update. Rule: muse_action",
            "Muse couldn’t be read right now. Showing the last reading. Press Refresh to try again later.",
            "Couldn’t reach Muse. Showing the last reading. Check the connection, then press Refresh.",
            "The Keychain didn’t release this sign-in. Showing the last reading. Unlock the login keychain and press Refresh, or press Connect Muse to read it from Chrome again.",
            "Unexpected error. The log has the details. Press Refresh to try again."
        ])
    }

    // MARK: All providers together

    // Value: protects=a press that could not read says how to try again with the button, and never claims a
    //   "last reading" that a first press does not have; fails_when=a first press while offline reads
    //   "Showing the last reading", or points at Refresh, which is off before the first account;
    //   why_new=found while reading the drawn notices; seam=none; no_claim=the drawn text
    func testAPressThatCouldNotReadSaysHowToTryAgainWithTheButton() async {
        // Arrange
        let results: [ConnectResult] = [.problem(.offline), .problem(.unavailable(status: "503")),
                                        .unexpected(code: "keychain:add:-25299"),
                                        .problem(.formatChanged(rule: "console_amount"))]

        // Act
        var notices: [String] = []
        for result in results { notices.append(await press(endingIn: result).notice) }

        // Assert
        XCTAssertEqual(notices, [
            "Couldn’t reach Fake Provider. Check the connection, then press Add Account again.",
            "Fake Provider didn’t answer the request (503). Press Add Account again later.",
            "Unexpected error. The log has the details. Press Add Account to try again.",
            "Fake Provider changed its data. MyUsage needs an update. Rule: console_amount"
        ])
    }

    // Value: protects=a single-account provider shows its button again when its card says the sign-in ended
    //   or that the Keychain did not release it, and hides it while the card reads; a provider with several
    //   accounts always shows it; fails_when=a Muse card names Connect Muse and the button is not there, as
    //   after an install signed ad hoc, when no Refresh can read the stored sign-in; why_new=named by the
    //   outside review of the plan (O10); the Keychain row by the pre-landing review; seam=none; no_claim=the drawn section
    func testACardThatOnlyAPressCanRepairBringsTheProvidersButtonBack() async {
        // Arrange: Muse has one account and no hint for adding more; the fake provider has several.
        let single = ProviderText(
            name: "Fake Single", logName: "fake_single", subtitle: "Usage", button: "Connect Fake Single",
            invitation: "Fake Single can be shown here.", addHint: nil, signInTitle: "Sign In to Fake Single",
            signInURL: URL(string: "https://example.invalid/sign-in")!, removeTitle: { _ in "Disconnect Fake Single" },
            removalFailed: "The Keychain kept the fake single sign-in.")
        func model(_ text: ProviderText, _ snapshot: ProviderSnapshot) async -> ProviderModel {
            let model = ProviderModel(source: ControlledSource(snapshot), text: text, openInChrome: { _ in .opened },
                                      openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in })
            await model.restore().value
            return model
        }
        let ended = ProviderSnapshot(cards: [card("a")], problems: ["a": .signInEnded], connected: true)
        let offline = ProviderSnapshot(cards: [card("a")], problems: ["a": .offline], connected: true)
        let locked = ProviderSnapshot(cards: [card("a")], problems: ["a": .keychainLocked], connected: true)

        // Act
        let offers = [await model(single, ProviderSnapshot()).offersButton,
                      await model(single, connected()).offersButton,
                      await model(single, offline).offersButton,
                      await model(single, ended).offersButton,
                      await model(single, locked).offersButton,
                      await model(text, connected()).offersButton]

        // Assert
        XCTAssertEqual(offers, [true, false, false, true, true, true])
    }

    // Value: protects=a Muse that is marked connected and whose last reading cannot be read back still offers
    //   Connect Muse and Disconnect Muse, and Disconnect forgets the stored sign-in; fails_when=the section shows
    //   the invitation without a button and the menu has no Disconnect Muse, so the stored sign-in cannot be
    //   reached from the popover; why_new=issue #18, found by the review of #15; seam=none; no_claim=damaged
    //   preferences on disk (an undecodable value stands in)
    func testAMuseConnectedWithoutAReadableReadingOffersConnectAndDisconnect() async throws {
        // Arrange: the mark is set, the reading is damaged, and the sign-in is in the Keychain.
        let defaults = isolatedDefaults()
        defaults.set(true, forKey: MuseSession.connectedKey)
        defaults.set(Data("{".utf8), forKey: MuseSession.readingKey)
        let secrets = CountingSecretStore()
        try secrets.save(Data("fake-muse-session".utf8), account: MuseSession.secretName, label: "Fake")
        let transport = ScriptedSiteTransport()
        let muse = MuseSession(defaults: defaults, secrets: secrets, cookies: ScriptedSiteCookieStore(), transport: transport)
        let model = ProviderModel(source: muse, text: MuseUsage.text, openInChrome: { _ in .opened },
                                  openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in })

        // Act: the popover opens, and the owner chooses the menu's only removal.
        await model.restore().value
        let offered = (button: model.offersButton, menu: model.removals.map(\.title))
        await model.remove(try XCTUnwrap(model.removals.first).id).value

        // Assert
        XCTAssertTrue(offered.button)
        XCTAssertEqual(offered.menu, ["Disconnect Muse"])
        XCTAssertFalse(model.connected)
        XCTAssertEqual(secrets.accounts, [])
        XCTAssertEqual(transport.requests.count, 0)
    }

    // Value: protects=the section's "Retrieved" line speaks for the cards that were refreshed; a card that
    //   could not be refreshed shows its own date once; fails_when=a stale card's date is shown twice, or the
    //   section claims a retrieval no card had; why_new=seen in the drawn popover; seam=none; no_claim=the drawn text
    func testTheRetrievedLineLeavesOutCardsThatCouldNotBeRefreshed() async {
        // Arrange: card a was read an hour before card b; one section has both, in the other b is stale.
        let early = Date(timeIntervalSince1970: 1_796_000_000)
        let late = Date(timeIntervalSince1970: 1_796_003_600)
        let cards = [QuotaCard(id: "a", title: "fake-a@example.invalid", badge: nil, lines: [], retrieved: early),
                     QuotaCard(id: "b", title: "fake-b@example.invalid", badge: nil, lines: [], retrieved: late)]
        let healthy = makeModel(ControlledSource(ProviderSnapshot(cards: cards, problems: [:], connected: true)))
        let mixed = makeModel(ControlledSource(ProviderSnapshot(cards: cards, problems: ["a": .signInEnded], connected: true)))
        let stale = makeModel(ControlledSource(ProviderSnapshot(cards: cards, problems: ["a": .offline, "b": .offline],
                                                                connected: true)))

        // Act
        for model in [healthy, mixed, stale] { await model.restore().value }

        // Assert
        XCTAssertEqual([healthy.retrieved, mixed.retrieved, stale.retrieved], [early, late, nil])
    }

    // Value: protects=Refresh is off while nothing holds a sign-in and on as soon as one provider does, also
    //   without CodeRabbit; fails_when=a Console-only owner cannot refresh, or Refresh reads at first launch;
    //   why_new=found by the outside review; seam=none; no_claim=the drawn button
    func testRefreshIsOfferedAsSoonAsAnyProviderHoldsASignIn() async {
        // Arrange
        let model = makeModel(ControlledSource(connected()))
        let hub = ProviderHub(models: [model])
        func providers() -> [(connected: Bool, busy: Bool)] { hub.models.map { ($0.connected, $0.busy) } }
        let before = providers()

        // Act
        await model.restore().value
        let enabled = [
            PopoverView.refreshEnabled(codeRabbit: (enrolled: false, busy: false), providers: before),
            PopoverView.refreshEnabled(codeRabbit: (enrolled: false, busy: false), providers: providers()),
            PopoverView.refreshEnabled(codeRabbit: (enrolled: true, busy: false), providers: []),
            PopoverView.refreshEnabled(codeRabbit: (enrolled: true, busy: true), providers: [(connected: true, busy: true)])
        ]

        // Assert
        XCTAssertEqual(enabled, [false, true, true, false])
    }

    // Value: protects=one service that is still reading does not switch Refresh off for the others;
    //   fails_when=a slow Console read keeps the owner from refreshing CodeRabbit, as it did while any busy
    //   provider disabled the button; why_new=found by the pre-landing review; seam=none; no_claim=the drawn button
    func testRefreshStaysOnWhileOneProviderThatHoldsASignInIsIdle() {
        // Arrange
        let busyConsole: [(connected: Bool, busy: Bool)] = [(connected: true, busy: true)]
        let idleConsole: [(connected: Bool, busy: Bool)] = [(connected: true, busy: false)]
        let idleWithoutSignIn: [(connected: Bool, busy: Bool)] = [(connected: false, busy: false)]

        // Act
        let enabled = [
            PopoverView.refreshEnabled(codeRabbit: (enrolled: true, busy: false), providers: busyConsole),
            PopoverView.refreshEnabled(codeRabbit: (enrolled: true, busy: true), providers: idleConsole),
            PopoverView.refreshEnabled(codeRabbit: (enrolled: true, busy: true), providers: idleWithoutSignIn),
            PopoverView.refreshEnabled(codeRabbit: (enrolled: false, busy: false), providers: busyConsole)
        ]

        // Assert
        XCTAssertEqual(enabled, [true, true, false, false])
    }

    // Value: protects=on a screen 700 pt high the sections get 480 pt, and never less than 240 pt;
    //   fails_when=the popover grows past the screen; why_new=new cap; seam=none; no_claim=the drawn popover
    func testTheSectionsGetTheScreenHeightMinusItsMarginAndTheFixedParts() {
        // Arrange
        let heights: [CGFloat] = [700, 1_116, 300]

        // Act
        let caps = heights.map { ProviderHub.sectionsCap(forVisibleHeight: $0) }

        // Assert
        XCTAssertEqual(caps, [480, 896, 240])
    }

    // Value: protects=with all three providers showing data on a screen 700 pt high the popover stays within
    //   580 pt and its sections scroll; fails_when=the popover is taller than the screen allows, or the cap
    //   holds only while CodeRabbit shows nothing; why_new=new sections; seam=none;
    //   no_claim=a real NSPopover on a real screen (off-screen hosting view)
    func testWithThreeProvidersShowingDataThePopoverStaysWithinTheScreen() async {
        // Arrange: CodeRabbit shows a reading with its chart, the first provider eight accounts, the second one card.
        _ = NSApplication.shared
        let moment = Date(timeIntervalSince1970: 1_795_859_520)
        let enrolled = SessionStatus(enrolled: true, owner: "github:1001",
                                     signedInUntil: Date(timeIntervalSince1970: 1_796_058_960))
        let session = ControlledSession(launchStatus: enrolled)
        let defaults = isolatedDefaults()
        let codeRabbit = UsageModel(session: session, defaults: defaults, now: { moment },
                                    cacheFailureDirectory: testCacheDirectory(for: defaults),
                                    openInChrome: { _ in .opened }, version: "9.9.9", recordDiagnostic: { _ in })
        let week = [("2026-11-26", 6), ("2026-11-27", 2), ("2026-11-28", 22)]
        let reading = CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: 10, used: 45, threshold: 50, percent: 90, observed: moment,
                             observedText: "Nov 28, 2026 at 18:51"),
            activity: ActivityReading(period: "Nov 21, 2026 at 18:51 – Nov 28, 2026 at 18:51 (Asia/Tokyo)",
                                      timezone: "Asia/Tokyo",
                                      days: week.map { UsageDay(date: $0.0, within: $0.1, limited: 0, credits: 0) }))
        codeRabbit.willOpen()
        codeRabbit.didShow()
        let read = codeRabbit.refresh()
        await settle { session.pendingCount == 1 }
        session.complete(.ready(reading: reading, account: "github:1001", organization: "laststance"), status: enrolled)
        await read.value
        let accounts = makeModel(ControlledSource(connected((1...8).map { "account-\($0)" })))
        await accounts.restore().value
        let single = makeModel(ControlledSource(connected(["single"])))
        await single.restore().value
        let hub = ProviderHub(models: [accounts, single])
        hub.visibleHeight = 700

        // Act
        let height = laidOutHeight(of: PopoverView(model: codeRabbit, hub: hub))

        // Assert
        XCTAssertEqual(codeRabbit.state, .ready)
        XCTAssertEqual([accounts.cards.count, single.cards.count], [8, 1])
        XCTAssertLessThanOrEqual(height, 580)
        XCTAssertGreaterThan(height, 480)
    }

    // MARK: Waiting for a sign-in after a press found none

    /// Records the URLs a model opened in Chrome, so a waiting test can check the sign-in page opened.
    private final class OpenedURLs {
        var urls: [URL] = []
    }

    /// A model whose sign-in watch polls fast, for the waiting tests. `limit` caps how long it waits.
    private func makeWaitingModel(_ source: ControlledSource, opened: OpenedURLs,
                                  clock: ManualClock = ManualClock(), log: DiagnosticSink = DiagnosticSink(),
                                  limit: TimeInterval = 5) -> ProviderModel {
        ProviderModel(source: source, text: text, now: { clock.now },
                      openInChrome: { opened.urls.append($0); return .opened },
                      openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { log.entries.append($0) },
                      signInPollInterval: 0.01, signInWaitLimit: limit)
    }

    /// The number of real cookie reads so far: one per `connect` in the source's call log.
    private func connectReads(_ source: ControlledSource) -> Int {
        source.calls.filter { $0 == "connect" }.count
    }

    // Value: protects=after a press finds no sign-in, the account appears once the owner signs in in Chrome, with
    //   no second press; fails_when=the press ends at "sign in, then press again"; why_new=new waiting flow;
    //   seam=signInStamp; no_claim=the real Chrome store
    func testAPressWithNoSignInAddsTheAccountOnceChromeHasIt() async {
        // Arrange
        let source = ControlledSource()
        source.setStamp("before")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)

        // Act
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { model.waitingForSignIn }
        // The owner signs in: Chrome writes its cookie files, so the token changes.
        source.setStamp("after")
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["a"]),
                                             result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await settle { !model.waitingForSignIn }

        // Assert
        XCTAssertEqual(model.notice, "Added 1 account.")
        XCTAssertTrue(model.connected)
        XCTAssertEqual(opened.urls, [self.text.signInURL])
    }

    // Value: protects=while waiting, MyUsage reads Chrome's cookies only after Chrome writes, not on every poll;
    //   fails_when=the watch reads cookies on a timer; why_new=Safety; seam=signInStamp; no_claim=the real store
    func testTheWatchReadsChromeOnlyAfterAWriteNotOnEveryPoll() async {
        // Arrange
        let source = ControlledSource()
        source.setStamp("v1")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)

        // Act
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { model.waitingForSignIn }
        // Many poll intervals pass with the token unchanged.
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Assert
        XCTAssertEqual(connectReads(source), 1, "Only the press read Chrome; the idle polls read no cookie.")
        XCTAssertTrue(model.waitingForSignIn)
    }

    // Value: protects=a second press while waiting starts no second, orphaned watch that would read Chrome on its
    //   own; fails_when=re-entering the wait leaves a watch nobody can cancel; why_new=race fix; seam=signInStamp;
    //   no_claim=the real store
    func testASecondPressWhileWaitingStartsNoSecondWatch() async {
        // Arrange
        let source = ControlledSource()
        source.setStamp("v1")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { model.waitingForSignIn }

        // Act: a second press while the wait is on.
        model.connect()
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Assert: the second press read no cookie, and one write wakes exactly one watch, not two.
        XCTAssertEqual(connectReads(source), 1, "The re-press did not start a second read.")
        source.setStamp("v2")
        await settle { source.pendingConnects == 1 }
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(source.pendingConnects, 1, "Only one watch reacted to the write.")
    }

    // Value: protects=a Chrome write that is not the sign-in does not end the wait; fails_when=any write ends it;
    //   why_new=new waiting flow; seam=signInStamp; no_claim=the real store
    func testAnUnrelatedChromeWriteKeepsTheWaitGoing() async {
        // Arrange
        let source = ControlledSource()
        source.setStamp("v1")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)

        // Act
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { model.waitingForSignIn }
        source.setStamp("v2")
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))

        // Assert
        await settle { connectReads(source) == 2 }
        XCTAssertTrue(model.waitingForSignIn, "A write without the sign-in left the wait running.")
    }

    // Value: protects=Cancel stops the wait and reads Chrome no more; fails_when=the watch keeps reading after
    //   Cancel; why_new=new waiting flow; seam=signInStamp; no_claim=the real store
    func testCancelStopsTheWaitAndReadsChromeNoMore() async {
        // Arrange
        let source = ControlledSource()
        source.setStamp("v1")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { model.waitingForSignIn }

        // Act
        model.cancelWaiting()
        source.setStamp("v2")
        try? await Task.sleep(nanoseconds: 100_000_000)

        // Assert
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(model.notice, "")
        XCTAssertEqual(connectReads(source), 1, "No cookie was read after Cancel.")
    }

    // Value: protects=a store with nothing to watch keeps the old step; fails_when=a dev run or a Mac without
    //   Chrome spins a watch that never detects anything; why_new=new waiting flow; seam=signInStamp; no_claim=none
    func testAPressWithNothingToWatchKeepsTheOldStep() async {
        // Arrange
        let source = ControlledSource()
        // No stamp set: signInStamp() is nil, as for a dev run or a Mac without Chrome.
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)

        // Act
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { !model.notice.isEmpty }

        // Assert
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(model.notice, "No Fake Provider sign-in was found in Chrome. Sign in there, then press Add Account.")
        XCTAssertEqual(model.offer, .signIn)
        XCTAssertEqual(opened.urls, [], "Nothing to watch, so the page was not opened.")
    }

    // Value: protects=after the limit with no sign-in, the section shows the old step; fails_when=it waits
    //   forever; why_new=new waiting flow; seam=signInStamp; no_claim=the real store
    func testTheWaitEndsWithTheOldStepAfterTheLimit() async {
        // Arrange
        let source = ControlledSource()
        source.setStamp("v1")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened, limit: 0.05)

        // Act
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        // The timeout sets the offered step, which is nil while the model waits, so it marks the end without a race.
        await settle { model.offer == .signIn }

        // Assert
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(model.notice, "MyUsage didn’t find a Fake Provider sign-in in Chrome. Sign in there, then press Add Account.")
    }

    // Value: protects=an account the watch's read stored shows even when the owner pressed Cancel while that read
    //   ran; fails_when=Cancel drops the read's result, so the stored account stays hidden and no refresh reads it;
    //   why_new=CodeRabbit CLI review of #48; seam=signInStamp; no_claim=the real store
    func testCancelDuringAWatchReadStillShowsTheAccountItStored() async {
        // Arrange
        let source = ControlledSource()
        source.setStamp("v1")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { model.waitingForSignIn }
        source.setStamp("v2")
        await settle { source.pendingConnects == 1 }

        // Act: Cancel while the watch reads Chrome, then the read stores the account.
        model.cancelWaiting()
        source.finishConnect(ProviderOutcome(snapshot: connected(["a"]),
                                             result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await settle { model.connected }

        // Assert
        XCTAssertEqual(model.cards.map(\.id), ["a"])
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(model.notice, "")
    }

    // Value: protects=Remove chosen while the watch reads Chrome is what stays; fails_when=the removal runs at once
    //   and the watch's read stores the removed account again; why_new=CodeRabbit CLI review of #48;
    //   seam=signInStamp; no_claim=the real actors' interleaving (scripted source)
    func testARemovalChosenDuringAWatchReadIsAppliedAfterIt() async {
        // Arrange: one account is shown, and a press for another found no sign-in, so the section waits.
        let source = ControlledSource(connected(["a"]))
        source.setStamp("v1")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)
        await model.restore().value
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["a"]), result: .noSignIn))
        await settle { model.waitingForSignIn }
        source.setStamp("v2")
        await settle { source.pendingConnects == 1 }

        // Act
        let removalsWhileTheWatchReads = model.removals.map(\.enabled)
        let removal = model.remove("a")
        // A removal that did not wait would reach the source on a later turn; give it every chance to.
        for _ in 0..<2_000 { await Task.yield() }
        let removedWhileTheWatchReads = source.calls.contains("remove:a")
        source.finishConnect(ProviderOutcome(snapshot: connected(["a", "b"]),
                                             result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await removal.value

        // Assert
        XCTAssertEqual(removalsWhileTheWatchReads, [false])
        XCTAssertFalse(removedWhileTheWatchReads)
        XCTAssertEqual(model.cards.map(\.id), ["b"])
    }

    // Value: protects=a sign-in Chrome saves while the press reads is still caught by the watch; fails_when=the
    //   watch's starting token already holds that save, so only a later write would wake it and the wait times out;
    //   why_new=CodeRabbit CLI review of #48; seam=signInStamp; no_claim=the real store
    func testASignInSavedWhileThePressReadsIsStillCaught() async {
        // Arrange
        let source = ControlledSource()
        source.setStamp("before")
        let opened = OpenedURLs()
        let model = makeWaitingModel(source, opened: opened)

        // Act: Chrome saves the sign-in after the press read its cookies, and writes nothing more.
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.setStamp("after")
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))

        // Assert
        await settle { source.pendingConnects == 1 }
        XCTAssertEqual(connectReads(source), 2, "The watch read Chrome again without a later write.")
    }

    // Value: protects=the link to the service's page stays while the section waits for a sign-in; fails_when=the
    //   waiting line replaces the button row and takes the link with it; why_new=CodeRabbit CLI review of #48;
    //   seam=SwiftUI's accessibility tree; no_claim=the drawn layout
    func testTheDashboardLinkStaysWhileTheSectionWaits() async {
        // Arrange: one account is shown, and a press for another found no sign-in.
        var linked = text
        linked.dashboardTitle = "Open Fake Dashboard"
        linked.dashboardURL = URL(string: "https://example.invalid/dashboard")!
        let source = ControlledSource(connected(["a"]))
        source.setStamp("v1")
        let model = ProviderModel(source: source, text: linked, openInChrome: { _ in .opened },
                                  openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
                                  signInPollInterval: 0.01)
        await model.restore().value
        model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["a"]), result: .noSignIn))
        await settle { model.waitingForSignIn }

        // Act
        let spoken = spokenOrder(of: ProviderSection(model: model, appearance: PopoverAppearance(defaults: nil))
            .frame(width: 316))
        model.cancelWaiting()

        // Assert
        XCTAssertTrue(spoken.contains("Waiting for your Fake Provider sign-in in Chrome…"), "\(spoken)")
        XCTAssertTrue(spoken.contains { $0.hasPrefix("Open Fake Dashboard") }, "\(spoken)")
    }

    // MARK: Muse button hiding and Antigravity interactive CLI / manual refresh (#59)

    // Value: protects=Muse has no addHint and hides Connect Muse whenever connected with cards and no needsPress
    //   problem, while bringing Connect Muse back on signInEnded, keychainLocked, or cardless state; fails_when=the
    //   button or add-account hint appears beside healthy Muse data; why_new=user ask (#59); seam=none; no_claim=drawn UI
    func testMuseHidesConnectButtonAndAddHintWhenDataIsFetchedAndShowsItWhenRepairNeeded() async {
        // Arrange
        func museModel(_ snapshot: ProviderSnapshot) async -> ProviderModel {
            let model = ProviderModel(source: ControlledSource(snapshot), text: MuseUsage.text, openInChrome: { _ in .opened },
                                      openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in })
            await model.restore().value
            return model
        }
        let museCard = card("muse:1", title: "Free plan")

        // Act
        let offers = [
            await museModel(ProviderSnapshot()).offersButton,
            await museModel(ProviderSnapshot(cards: [museCard], problems: [:], connected: true)).offersButton,
            await museModel(ProviderSnapshot(cards: [museCard], problems: ["muse:1": .offline], connected: true)).offersButton,
            await museModel(ProviderSnapshot(cards: [museCard], problems: ["muse:1": .signInEnded], connected: true)).offersButton,
            await museModel(ProviderSnapshot(cards: [museCard], problems: ["muse:1": .keychainLocked], connected: true)).offersButton,
            await museModel(ProviderSnapshot(cards: [], problems: [:], connected: true)).offersButton
        ]

        // Assert
        XCTAssertNil(MuseUsage.text.addHint)
        XCTAssertEqual(offers, [true, false, false, true, true, true])
    }

    // Value: protects=Antigravity never polls on background timers (scheduledRead) or wake (didWake), while
    //   user-initiated popover opens refresh at most once per 5-minute cooldown or when a displayed window has newly
    //   crossed its reset boundary (and never retry in a loop while offline); fails_when=Antigravity polls unattended
    //   or fails to refresh stale 5-hour countdowns on open; why_new=5-minute popover cooldown (#69);
    //   seam=ControlledSource; no_claim=real NSBackgroundActivityScheduler
    func testAntigravitySkipsBackgroundPollingAndRefreshesOnPopoverOpenWithFiveMinuteCooldown() async throws {
        // Arrange
        let clock = ManualClock()
        let expiringReset = clock.now.addingTimeInterval(600)
        let expiringCard = QuotaCard(
            id: "antigravity:gemini", title: "Gemini Models",
            lines: [.meter(label: "5-hour", usedPercent: 1, value: "99% left", ends: expiringReset, kind: .allowance)],
            retrieved: clock.now.addingTimeInterval(-900)
        )
        let initialSnapshot = ProviderSnapshot(cards: [expiringCard], problems: [:], connected: true)
        let source = ControlledSource(initialSnapshot, supportsInteractiveCodeSignIn: true)
        let model = ProviderModel(source: source, text: AntigravityUsage.text, now: { clock.now },
                                  openInChrome: { _ in .opened }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })
        await model.restore().value

        // Act 1: Background timer and wake never start a read.
        let scheduled = model.scheduledRead()
        let wake = model.didWake(interval: 30 * 60)

        // Act 2: First popover open refreshes; reopening 2 minutes later stays inside the 5-minute cooldown.
        model.willOpen()
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: initialSnapshot))
        await settle { !model.busy }
        clock.advance(120)
        model.willOpen()
        let callsDuringCooldown = source.calls

        // Act 3: Crossing the displayed 5-hour meter's reset time bypasses the cooldown once; if that read fails
        // offline while the meter remains expired, an immediate reopen does NOT loop again inside the 5-minute cooldown.
        clock.advance(500) // clock is now t+620, past expiringReset (t+600)
        model.willOpen()
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(
            snapshot: ProviderSnapshot(cards: [expiringCard], problems: ["antigravity:gemini": .offline], connected: true)
        ))
        await settle { !model.busy }
        clock.advance(30) // still < 300s since lastReadEnded, and ends <= lastReadEnded
        model.willOpen()
        let callsAfterOfflineReopen = source.calls

        // Act 4: Manual refresh always runs immediately.
        let manual = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: initialSnapshot))
        await manual.value

        // Assert
        XCTAssertNil(scheduled)
        XCTAssertNil(wake)
        XCTAssertEqual(callsDuringCooldown, ["snapshot", "refresh:popover"])
        XCTAssertEqual(callsAfterOfflineReopen, ["snapshot", "refresh:popover", "refresh:popover"])
        XCTAssertEqual(source.calls, ["snapshot", "refresh:popover", "refresh:popover", "refresh:refresh"])
    }

    // Value: protects=Antigravity interactive OAuth paste state survives popover close/reopen (willOpen), opens or
    //   copies the validated URL, validates bad input inline, and delivers the pasted code to the CLI;
    //   fails_when=reopening the transient popover resets the paste UI or drops the code; why_new=interactive CLI
    //   login UI (#59); seam=ControlledSource; no_claim=real NSPopover/NSPasteboard
    func testInteractiveSignInSurvivesWillOpenValidatesInputAndSubmitsCode() async throws {
        // Arrange
        let authURL = URL(string: "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback")!
        let source = ControlledSource(ProviderSnapshot(), supportsInteractiveCodeSignIn: true)
        var opened: [URL] = []
        var copied: [String] = []
        let model = ProviderModel(source: source, text: AntigravityUsage.text, openInChrome: { _ in .opened },
                                  openSettings: { _ in true },
                                  openBrowserURL: { opened.append($0); return true },
                                  copyToPasteboard: { copied.append($0) },
                                  version: "9.9.9", recordDiagnostic: { _ in })
        await model.restore().value

        // Act: start interactive sign-in, receive OAuth URL, close/reopen popover via willOpen().
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        await source.emitInteractiveAuthURL(authURL)
        await settle { model.interactiveAuthURL == authURL }
        model.willOpen()
        model.openInteractiveAuthURL()
        model.copyInteractiveAuthURL()
        let activeAfterReopen = model.interactiveSignInActive
        let urlAfterReopen = model.interactiveAuthURL
        let busyWhileWaitingForPaste = model.busy

        // Invalid multi-line paste shows inline error without completing stream.
        model.interactiveCodeInput = "line1\nline2"
        model.submitInteractiveCode()
        let errorOnMultiline = model.interactiveCodeError

        // Valid callback link submits and completes sign-in.
        model.interactiveCodeInput = "  https://antigravity.google/oauth-callback?code=ok  "
        model.submitInteractiveCode()
        let busyWhileSubmitting = model.busy
        await settle { source.receivedInteractiveCodes == ["https://antigravity.google/oauth-callback?code=ok"] }
        source.finishConnect(ProviderOutcome(snapshot: connected(["antigravity:gemini"]), result: .connected))
        await press.value

        // Assert
        XCTAssertTrue(activeAfterReopen)
        XCTAssertEqual(urlAfterReopen, authURL)
        XCTAssertFalse(busyWhileWaitingForPaste)
        XCTAssertTrue(busyWhileSubmitting)
        XCTAssertEqual(opened, [authURL])
        XCTAssertEqual(copied, [authURL.absoluteString])
        XCTAssertEqual(errorOnMultiline, "Paste a single-line code or callback link.")
        XCTAssertFalse(model.interactiveSignInActive)
        XCTAssertNil(model.interactiveAuthURL)
        XCTAssertTrue(model.connected)
    }

    // Value: protects=Disconnect cancels an active interactive sign-in or running CLI refresh immediately before
    //   calling source.remove (plan review R9 / O4); fails_when=Disconnect hangs waiting for a pasted code or runs
    //   concurrently with an active CLI refresh; why_new=plan review R9 (#59); seam=ControlledSource; no_claim=real agy
    func testRemoveCancelsActiveInteractiveSignInAndRunningCLIRefreshBeforeRemoving() async throws {
        // Arrange 1: active interactive sign-in.
        let s1 = ControlledSource(connected(["antigravity:gemini"]), supportsInteractiveCodeSignIn: true)
        let m1 = ProviderModel(source: s1, text: AntigravityUsage.text, openInChrome: { _ in .opened },
                               openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in })
        await m1.restore().value
        _ = m1.connect()
        await settle { s1.pendingConnects == 1 }

        // Act 1
        await m1.remove("antigravity").value

        // Arrange 2: running manual CLI refresh.
        let s2 = ControlledSource(connected(["antigravity:gemini"]), supportsInteractiveCodeSignIn: true)
        let m2 = ProviderModel(source: s2, text: AntigravityUsage.text, openInChrome: { _ in .opened },
                               openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in })
        await m2.restore().value
        _ = try XCTUnwrap(m2.refresh())
        await settle { s2.pendingRefreshes == 1 }

        // Act 2
        await m2.remove("antigravity").value

        // Assert
        XCTAssertFalse(m1.interactiveSignInActive)
        XCTAssertEqual(s1.cancellations, 1)
        XCTAssertEqual(s1.calls, ["snapshot", "connectInteractive", "remove:antigravity"])
        XCTAssertEqual(s2.cancellations, 1)
        XCTAssertEqual(s2.calls, ["snapshot", "refresh:refresh", "remove:antigravity"])
    }

    // Value: protects=when Antigravity CLI is missing, Connect offers the Install Antigravity CLI button opening the
    //   official docs in the default browser (not Chrome-only); fails_when=cliMissing leaves no install link;
    //   why_new=CLI install guidance (#59); seam=ControlledSource; no_claim=NSWorkspace
    func testAntigravityCLIMissingOffersInstallLinkInDefaultBrowser() async {
        // Arrange
        let source = ControlledSource(ProviderSnapshot(), supportsInteractiveCodeSignIn: true)
        var opened: [URL] = []
        let model = ProviderModel(source: source, text: AntigravityUsage.text, openInChrome: { _ in .notInstalled },
                                  openSettings: { _ in true }, openBrowserURL: { opened.append($0); return true },
                                  version: "9.9.9", recordDiagnostic: { _ in })
        await model.restore().value

        // Act
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(),
                                             result: .problem(.unavailable(status: AntigravityUsage.cliMissing))))
        await press.value
        await model.signIn().value

        // Assert
        XCTAssertEqual(model.offer, .signIn)
        XCTAssertEqual(opened, [AntigravityUsage.text.signInURL])
    }

    // Value: protects=Cancel racing a committed interactive sign-in reconciles the UI snapshot so saved credentials
    //   remain visible and removable in the … menu (review fixes: Native #3, Codex #6); fails_when=UI shows
    //   disconnected while credentials were already persisted on disk; why_new=pre-landing review;
    //   seam=ControlledSource; no_claim=real disk persistence
    func testCancelRacingACommittedInteractiveSignInReconcilesPersistedCards() async {
        // Arrange
        let source = ControlledSource(ProviderSnapshot(), supportsInteractiveCodeSignIn: true)
        let model = ProviderModel(source: source, text: AntigravityUsage.text, openInChrome: { _ in .opened },
                                  openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in })
        await model.restore().value
        let press = model.connect()
        await settle { source.pendingConnects == 1 }

        // Act: simulate the sign-in committing right as Cancel fires (source returns connected snapshot).
        source.finishConnect(ProviderOutcome(snapshot: connected(["antigravity:gemini"]), result: .connected))
        model.cancelInteractiveSignIn()
        await press.value

        // Assert
        XCTAssertFalse(model.interactiveSignInActive)
        XCTAssertTrue(model.connected)
        XCTAssertEqual(model.cards.map(\.id), ["antigravity:gemini"])
        XCTAssertEqual(model.removals.map(\.title), ["Disconnect Antigravity"])
    }

    // Value: protects=pressing Add Account when existing Claude Console accounts are already healthy launches an
    //   isolated Chrome --user-data-dir window, ignores initial unsigned cookie writes, imports the second account
    //   from the isolated directory without disturbing Account 1, and cleans up the isolated directory;
    //   fails_when=Add Account tells the owner to sign out in shared Chrome (revoking Account 1's sessionKey);
    //   why_new=isolated multi-account Claude Console sign-in (#69); seam=ControlledSource; no_claim=live Chrome process
    func testLaunchIsolatedSignInWatchesIsolatedDirectoryImportsSecondAccountAndCleansUp() async throws {
        // Arrange
        let isolatedDir = URL(fileURLWithPath: "/tmp/myusage-test-isolated/dir-1", isDirectory: true)
        let handle = IsolatedChromeProcess(processIdentifier: 4242, startTimeSeconds: 1_797_500_000, startTimeMicroseconds: 123)
        var openedIsolated: [(URL, URL, Bool)] = []
        var terminated: [(IsolatedChromeProcess?, URL)] = []
        var cleanedUp: [(URL, Bool)] = []
        var showRequests = 0
        let source = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let model = ProviderModel(
            source: source, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { isolatedDir },
            openIsolatedInChrome: { url, dir, disableProtection in
                openedIsolated.append((url, dir, disableProtection))
                return .opened(handle)
            },
            terminateIsolatedChrome: { process, dir in terminated.append((process, dir)) },
            cleanupIsolatedDirectory: { dir, _, delayed in cleanedUp.append((dir, delayed)) },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        model.onShowRequested = {
            showRequests += 1
            model.willOpen()
        }
        await model.restore().value

        // Act 1: Press Add Account -> source reports renewed + launchIsolatedSignIn = true.
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a"]),
            result: .renewed(count: 1, unchecked: 0),
            launchIsolatedSignIn: true
        ))
        await press.value
        await settle { model.waitingForSignIn && openedIsolated.count == 1 }
        let showRequestsDuringLaunch = showRequests

        // Act 2: Isolated Chrome creates its initial unsigned Cookies file -> .noSignIn keeps watching.
        source.setIsolatedStamp("stamp-initial", in: isolatedDir)
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .noSignIn))

        // Act 3: Owner finishes signing in inside the isolated Chrome window -> .added imports org-b, terminates isolated Chrome, and reopens popover.
        source.setIsolatedStamp("stamp-signed-in", in: isolatedDir)
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a", "org-b"]),
            result: .added(count: 1, overLimit: 0, unchecked: 0)
        ))
        await settle { !model.waitingForSignIn }

        // Assert
        XCTAssertEqual(showRequestsDuringLaunch, 0, "Launching isolated Chrome must not steal focus back to MyUsage.")
        XCTAssertEqual(showRequests, 1, "Popover reopens once isolated sign-in finishes.")
        XCTAssertEqual(openedIsolated.map(\.0), [ClaudeConsole.text.signInURL])
        XCTAssertEqual(openedIsolated.map(\.1), [isolatedDir])
        XCTAssertEqual(openedIsolated.map(\.2), [true])
        XCTAssertEqual(terminated.count, 1)
        XCTAssertEqual(terminated.first?.0, handle)
        XCTAssertEqual(terminated.first?.1, isolatedDir)
        XCTAssertEqual(source.calls, [
            "snapshot", "connect", "connectIsolated:dir-1", "connectIsolated:dir-1"
        ])
        XCTAssertEqual(model.cards.map(\.id), ["org-a", "org-b"])
        XCTAssertEqual(model.notice, "Added 1 account.")
        XCTAssertEqual(cleanedUp.map(\.0), [isolatedDir])
        XCTAssertEqual(cleanedUp.map(\.1), [true])
    }

    // Value: protects=isolated Chrome watch leaves `seen` unlatched on a retryable partial read (.unexpected with
    //   launchIsolatedSignIn == true) so the next poll retries the exact same stamp without stalling for 5 minutes;
    //   fails_when=watchIsolatedSignIn latches `seen` before connectIsolated returns and never retries a settled stamp;
    //   seam=ControlledSource; no_claim=NSWorkspace Chrome launch
    func testIsolatedWatchRetriesSameStampAfterTransientPartialReadUntilSettled() async {
        // Arrange
        let source = ControlledSource(connected(["org-a"]))
        let isolatedDir = URL(fileURLWithPath: "/tmp/isolated-retry-dir")
        let handle = IsolatedChromeProcess(processIdentifier: 5151, startTimeSeconds: 1_797_500_010, startTimeMicroseconds: 456)
        var disableFlags: [Bool] = []
        var terminated: [(IsolatedChromeProcess?, URL)] = []
        let model = ProviderModel(
            source: source, text: OpenAIUsage.text, openInChrome: { _ in .notInstalled },
            prepareIsolatedDirectory: { isolatedDir },
            openIsolatedInChrome: { _, _, disableProtection in
                disableFlags.append(disableProtection)
                return .opened(handle)
            },
            terminateIsolatedChrome: { process, dir in terminated.append((process, dir)) },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await model.restore().value

        // Act 1: Press Add Account -> opens isolated Chrome watch (OpenAI keeps default cookie protection).
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a"]),
            result: .renewed(count: 1, unchecked: 0),
            launchIsolatedSignIn: true
        ))
        await press.value
        await settle { model.waitingForSignIn }

        // Act 2: Isolated stamp settles once -> first connectIsolated returns retryable partial read (launchIsolatedSignIn: true).
        source.setIsolatedStamp("stamp-settled", in: isolatedDir)
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a"]),
            result: .unexpected(code: ChromeCookieReader.loadFailedCode),
            launchIsolatedSignIn: true
        ))

        // Act 3: Without changing the stamp, watcher MUST poll connectIsolated a second time and finish on .added.
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a", "org-b"]),
            result: .added(count: 1, overLimit: 0, unchecked: 0)
        ))
        await settle { !model.waitingForSignIn }

        // Assert
        XCTAssertEqual(disableFlags, [false], "OpenAI Local Storage isolated sign-in must keep default Chrome cookie protection.")
        XCTAssertEqual(terminated.count, 1)
        XCTAssertEqual(terminated.first?.0, handle)
        XCTAssertEqual(terminated.first?.1, isolatedDir)
        XCTAssertEqual(source.calls, [
            "snapshot", "connect", "connectIsolated:isolated-retry-dir", "connectIsolated:isolated-retry-dir"
        ])
        XCTAssertEqual(model.cards.map(\.id), ["org-a", "org-b"])
        XCTAssertEqual(model.notice, "Added 1 account.")
    }

    // Value: protects=isolated Chrome auto-terminates on .renewed (reconnecting an expired account), never terminates
    //   on .noReadableOrganization, .unexpected, cancelWaiting, or timeout, and reopens popover on .failed/.notInstalled
    //   without delaying cleanup of an unlaunched directory; fails_when=browser closes on errors/cancel or launch
    //   errors stay hidden behind a closed popover; why_new=isolated lifecycle hardening (#85); seam=ControlledSource;
    //   no_claim=real NSWorkspace Chrome launch
    func testIsolatedChromeAutoTerminationGatingAndLaunchFailureReopen() async {
        // Arrange 1: .renewed auto-terminates isolated Chrome.
        let handle = IsolatedChromeProcess(processIdentifier: 6161, startTimeSeconds: 1_797_500_020, startTimeMicroseconds: 1)
        let renewDir = URL(fileURLWithPath: "/tmp/isolated-renew-dir", isDirectory: true)
        var terminatedRenew: [(IsolatedChromeProcess?, URL)] = []
        let renewSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let renewModel = ProviderModel(
            source: renewSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { renewDir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { terminatedRenew.append(($0, $1)) },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await renewModel.restore().value
        let renewPress = renewModel.connect()
        await settle { renewSource.pendingConnects == 1 }
        renewSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await renewPress.value
        await settle { renewModel.waitingForSignIn }
        renewSource.setIsolatedStamp("stamp-renewed", in: renewDir)
        await settle { renewSource.pendingConnects == 1 }
        renewSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0)))
        await settle { !renewModel.waitingForSignIn }

        // Arrange 2: .noReadableOrganization leaves isolated Chrome open so the user can inspect or switch accounts.
        let noOrgDir = URL(fileURLWithPath: "/tmp/isolated-noorg-dir", isDirectory: true)
        var terminatedNoOrg = 0
        let noOrgSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let noOrgModel = ProviderModel(
            source: noOrgSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { noOrgDir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { _, _ in terminatedNoOrg += 1 },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await noOrgModel.restore().value
        let noOrgPress = noOrgModel.connect()
        await settle { noOrgSource.pendingConnects == 1 }
        noOrgSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await noOrgPress.value
        await settle { noOrgModel.waitingForSignIn }
        noOrgSource.setIsolatedStamp("stamp-noorg", in: noOrgDir)
        await settle { noOrgSource.pendingConnects == 1 }
        noOrgSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .noReadableOrganization))
        await settle { !noOrgModel.waitingForSignIn }

        // Arrange 3: .unexpected(chrome:unsupported_encryption) leaves Chrome open and renders Chrome Profile notice.
        let v11Dir = URL(fileURLWithPath: "/tmp/isolated-v11-dir", isDirectory: true)
        var terminatedV11 = 0
        let v11Source = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let v11Model = ProviderModel(
            source: v11Source, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { v11Dir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { _, _ in terminatedV11 += 1 },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await v11Model.restore().value
        let v11Press = v11Model.connect()
        await settle { v11Source.pendingConnects == 1 }
        v11Source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await v11Press.value
        await settle { v11Model.waitingForSignIn }
        v11Source.setIsolatedStamp("stamp-v11", in: v11Dir)
        await settle { v11Source.pendingConnects == 1 }
        v11Source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a"]),
            result: .unexpected(code: ChromeCookieReader.unsupportedEncryptionCode)
        ))
        await settle { !v11Model.waitingForSignIn }

        // Arrange 4: Launch failures (.failed and .notInstalled) reopen popover immediately and clean up without launch delay.
        let failDir = URL(fileURLWithPath: "/tmp/isolated-fail-dir", isDirectory: true)
        var failShows = 0
        var failCleanups: [(URL, Bool)] = []
        let failSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let failModel = ProviderModel(
            source: failSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { failDir },
            openIsolatedInChrome: { _, _, _ in .failed },
            terminateIsolatedChrome: { _, _ in XCTFail("Failed launch must never terminate.") },
            cleanupIsolatedDirectory: { dir, _, delayed in failCleanups.append((dir, delayed)) },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        failModel.onShowRequested = {
            failShows += 1
            failModel.willOpen()
        }
        await failModel.restore().value
        let failPress = failModel.connect()
        await settle { failSource.pendingConnects == 1 }
        failSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await failPress.value
        await settle { !failModel.waitingForSignIn && !failCleanups.isEmpty }

        let notInstalledDir = URL(fileURLWithPath: "/tmp/isolated-notinstalled-dir", isDirectory: true)
        var notInstalledShows = 0
        var notInstalledCleanups: [(URL, Bool)] = []
        let notInstalledSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let notInstalledModel = ProviderModel(
            source: notInstalledSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { notInstalledDir },
            openIsolatedInChrome: { _, _, _ in .notInstalled },
            terminateIsolatedChrome: { _, _ in XCTFail("Missing Chrome launch must never terminate.") },
            cleanupIsolatedDirectory: { dir, _, delayed in notInstalledCleanups.append((dir, delayed)) },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        notInstalledModel.onShowRequested = {
            notInstalledShows += 1
            notInstalledModel.willOpen()
        }
        await notInstalledModel.restore().value
        let notInstalledPress = notInstalledModel.connect()
        await settle { notInstalledSource.pendingConnects == 1 }
        notInstalledSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await notInstalledPress.value
        await settle { !notInstalledModel.waitingForSignIn && !notInstalledCleanups.isEmpty }

        // Arrange 5: Timeout leaves Chrome open and delays cleanup.
        let timeoutDir = URL(fileURLWithPath: "/tmp/isolated-timeout-dir", isDirectory: true)
        var terminatedTimeout = 0
        var timeoutCleanups: [(URL, Bool)] = []
        let timeoutSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let timeoutModel = ProviderModel(
            source: timeoutSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { timeoutDir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { _, _ in terminatedTimeout += 1 },
            cleanupIsolatedDirectory: { dir, _, delayed in timeoutCleanups.append((dir, delayed)) },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.01, signInWaitLimit: 0.04
        )
        await timeoutModel.restore().value
        let timeoutPress = timeoutModel.connect()
        await settle { timeoutSource.pendingConnects == 1 }
        timeoutSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await timeoutPress.value
        await settle { !timeoutModel.waitingForSignIn && !timeoutCleanups.isEmpty }

        // Arrange 6: .problem(.offline) leaves isolated Chrome open without terminating.
        let problemDir = URL(fileURLWithPath: "/tmp/isolated-problem-dir", isDirectory: true)
        var terminatedProblem = 0
        let problemSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let problemModel = ProviderModel(
            source: problemSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { problemDir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { _, _ in terminatedProblem += 1 },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await problemModel.restore().value
        let problemPress = problemModel.connect()
        await settle { problemSource.pendingConnects == 1 }
        problemSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await problemPress.value
        await settle { problemModel.waitingForSignIn }
        problemSource.setIsolatedStamp("stamp-offline", in: problemDir)
        await settle { problemSource.pendingConnects == 1 }
        problemSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .problem(.offline)))
        await settle { !problemModel.waitingForSignIn }

        // Arrange 7: cancelWaiting() AFTER openIsolatedInChrome returned .opened(handle) leaves Chrome open and delays cleanup.
        let cancelAfterOpenDir = URL(fileURLWithPath: "/tmp/isolated-cancel-after-open-dir", isDirectory: true)
        var terminatedCancelAfterOpen = 0
        var cancelAfterOpenLaunched = false
        var cancelAfterOpenCleanups: [(URL, IsolatedChromeProcess?, Bool)] = []
        let cancelAfterOpenSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let cancelAfterOpenModel = ProviderModel(
            source: cancelAfterOpenSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { cancelAfterOpenDir },
            openIsolatedInChrome: { _, _, _ in
                cancelAfterOpenLaunched = true
                return .opened(handle)
            },
            terminateIsolatedChrome: { _, _ in terminatedCancelAfterOpen += 1 },
            cleanupIsolatedDirectory: { cancelAfterOpenCleanups.append(($0, $1, $2)) },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await cancelAfterOpenModel.restore().value
        let cancelAfterOpenPress = cancelAfterOpenModel.connect()
        await settle { cancelAfterOpenSource.pendingConnects == 1 }
        cancelAfterOpenSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await cancelAfterOpenPress.value
        await settle { cancelAfterOpenModel.waitingForSignIn && cancelAfterOpenLaunched }
        // Let the post-launch state assignment settle before cancelling.
        await Task.yield()
        cancelAfterOpenModel.cancelWaiting()
        await settle { !cancelAfterOpenModel.waitingForSignIn && !cancelAfterOpenCleanups.isEmpty }

        // Arrange 8: Partial .added(unchecked: 1) and .renewed(unchecked: 1) both close isolated Chrome cleanly
        // because finishWaiting ends the watch and leaves no unwatched orphan Chrome window in the Dock.
        let partialDir = URL(fileURLWithPath: "/tmp/isolated-partial-dir", isDirectory: true)
        var terminatedPartial = 0
        let partialSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let partialModel = ProviderModel(
            source: partialSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { partialDir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { _, _ in terminatedPartial += 1 },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await partialModel.restore().value
        let partialPress = partialModel.connect()
        await settle { partialSource.pendingConnects == 1 }
        partialSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await partialPress.value
        await settle { partialModel.waitingForSignIn }
        partialSource.setIsolatedStamp("stamp-partial", in: partialDir)
        await settle { partialSource.pendingConnects == 1 }
        partialSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a", "org-b"]), result: .added(count: 1, overLimit: 0, unchecked: 1)))
        await settle { !partialModel.waitingForSignIn }

        let partialRenewDir = URL(fileURLWithPath: "/tmp/isolated-partial-renew-dir", isDirectory: true)
        var terminatedPartialRenew = 0
        let partialRenewSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let partialRenewModel = ProviderModel(
            source: partialRenewSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { partialRenewDir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { _, _ in terminatedPartialRenew += 1 },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await partialRenewModel.restore().value
        let partialRenewPress = partialRenewModel.connect()
        await settle { partialRenewSource.pendingConnects == 1 }
        partialRenewSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await partialRenewPress.value
        await settle { partialRenewModel.waitingForSignIn }
        partialRenewSource.setIsolatedStamp("stamp-partial-renew", in: partialRenewDir)
        await settle { partialRenewSource.pendingConnects == 1 }
        partialRenewSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 1)))
        await settle { !partialRenewModel.waitingForSignIn }

        // Arrange 9: prepareIsolatedDirectory() throwing logs unexpected diagnostic and reopens popover.
        let prepSink = DiagnosticSink()
        var prepShows = 0
        let prepSource = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let prepModel = ProviderModel(
            source: prepSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { throw NSError(domain: NSCocoaErrorDomain, code: NSFileWriteOutOfSpaceError) },
            openIsolatedInChrome: { _, _, _ in XCTFail("Must not launch Chrome when directory prep fails."); return .failed },
            terminateIsolatedChrome: { _, _ in },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { prepSink.entries.append($0) },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        prepModel.onShowRequested = {
            prepShows += 1
            prepModel.willOpen()
        }
        await prepModel.restore().value
        let prepPress = prepModel.connect()
        await settle { prepSource.pendingConnects == 1 }
        prepSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await prepPress.value

        // Assert
        XCTAssertEqual(terminatedRenew.count, 1)
        XCTAssertEqual(terminatedRenew.first?.0, handle)
        XCTAssertEqual(terminatedNoOrg, 0)
        XCTAssertEqual(terminatedV11, 0)
        XCTAssertEqual(terminatedProblem, 0)
        XCTAssertEqual(terminatedCancelAfterOpen, 0)
        XCTAssertEqual(terminatedPartial, 1, "Captured .added settles the watch and closes isolated Chrome without stranding it.")
        XCTAssertEqual(terminatedPartialRenew, 1, "Captured .renewed settles the watch and closes isolated Chrome without stranding it.")
        XCTAssertEqual(cancelAfterOpenCleanups.map(\.0), [cancelAfterOpenDir])
        XCTAssertEqual(cancelAfterOpenCleanups.map(\.1), [handle])
        XCTAssertEqual(cancelAfterOpenCleanups.map(\.2), [true])
        XCTAssertEqual(prepShows, 1)
        XCTAssertFalse(prepModel.waitingForSignIn)
        XCTAssertEqual(prepSink.entries.map(\.outcome), [.unexpected])
        XCTAssertEqual(
            v11Model.notice,
            "Chrome encrypted this sign-in with an unsupported format. Update MyUsage to reconnect."
        )
        XCTAssertEqual(failShows, 1)
        XCTAssertEqual(failModel.notice, "Couldn’t open Google Chrome.")
        XCTAssertEqual(failCleanups.map(\.0), [failDir])
        XCTAssertEqual(failCleanups.map(\.1), [false])
        XCTAssertEqual(notInstalledShows, 1)
        XCTAssertEqual(notInstalledModel.notice, "Google Chrome isn’t installed.")
        XCTAssertEqual(notInstalledCleanups.map(\.0), [notInstalledDir])
        XCTAssertEqual(notInstalledCleanups.map(\.1), [false])
        XCTAssertEqual(terminatedTimeout, 0)
        XCTAssertEqual(timeoutCleanups.map(\.0), [timeoutDir])
        XCTAssertEqual(timeoutCleanups.map(\.1), [true])
    }

    // Value: protects=when a newer isolated Chrome launch supersedes an earlier in-flight openIsolatedInChrome,
    //   the late completion of the superseded launch never overwrites notice, reopens popover, or terminates Chrome,
    //   while the newer launch completes and auto-closes only its own verified process handle;
    //   fails_when=stale launch completion clobbers activeIsolatedProcess or shows an error over the newer watch;
    //   why_new=Step 8 Plan Completion gap (#85); seam=ControlledSource; no_claim=real NSWorkspace scheduling
    func testSupersededIsolatedChromeLaunchIgnoresLateFirstLaunchCompletion() async {
        // Arrange
        let dir1 = URL(fileURLWithPath: "/tmp/isolated-superseded-1", isDirectory: true)
        let dir2 = URL(fileURLWithPath: "/tmp/isolated-superseded-2", isDirectory: true)
        let dir3 = URL(fileURLWithPath: "/tmp/isolated-superseded-3", isDirectory: true)
        let handle1 = IsolatedChromeProcess(processIdentifier: 8181, startTimeSeconds: 1_797_500_039, startTimeMicroseconds: 1)
        let handle2 = IsolatedChromeProcess(processIdentifier: 8282, startTimeSeconds: 1_797_500_040, startTimeMicroseconds: 2)
        let handle3 = IsolatedChromeProcess(processIdentifier: 8383, startTimeSeconds: 1_797_500_041, startTimeMicroseconds: 3)
        var nextDirs = [dir1, dir2, dir3]
        var releaseFirstLaunch: CheckedContinuation<IsolatedChromeOpening, Never>?
        var releaseSecondLaunch: CheckedContinuation<IsolatedChromeOpening, Never>?
        var launchCalls = 0
        var terminated: [(IsolatedChromeProcess?, URL)] = []
        var cleanups: [(URL, IsolatedChromeProcess?, Bool)] = []
        var shows = 0
        let source = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let model = ProviderModel(
            source: source, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { nextDirs.removeFirst() },
            openIsolatedInChrome: { _, dir, _ in
                launchCalls += 1
                if dir == dir1 {
                    return await withCheckedContinuation { continuation in
                        releaseFirstLaunch = continuation
                    }
                }
                if dir == dir2 {
                    return await withCheckedContinuation { continuation in
                        releaseSecondLaunch = continuation
                    }
                }
                return .opened(handle3)
            },
            terminateIsolatedChrome: { terminated.append(($0, $1)) },
            cleanupIsolatedDirectory: { cleanups.append(($0, $1, $2)) },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        model.onShowRequested = { shows += 1 }
        await model.restore().value

        // Act 1: Start launch 1 (suspended), cancel, start launch 2 (suspended), cancel, start launch 3 (.opened(handle3)).
        let press1 = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await press1.value
        await settle { launchCalls == 1 }

        model.cancelWaiting()
        let press2 = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await press2.value
        await settle { launchCalls == 2 }

        model.cancelWaiting()
        let press3 = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await press3.value
        await settle { launchCalls == 3 && model.waitingForSignIn }

        // Act 2: Late .failed on launch 1 AND late .opened(handle1) on launch 2 arrive while launch 3 is active.
        releaseFirstLaunch?.resume(returning: .failed)
        releaseSecondLaunch?.resume(returning: .opened(handle1))
        await settle { cleanups.contains(where: { $0.0 == dir1 }) && cleanups.contains(where: { $0.0 == dir2 }) }
        let showsAfterSuperseded = shows
        let noticeAfterSuperseded = model.notice
        let stillWaitingAfterSuperseded = model.waitingForSignIn

        // Act 3: Finish launch 3 with .added -> terminates handle3 (never handle1) and reopens popover once.
        source.setIsolatedStamp("stamp-3", in: dir3)
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a", "org-b"]),
            result: .added(count: 1, overLimit: 0, unchecked: 0)
        ))
        await settle { !model.waitingForSignIn }

        // Assert
        XCTAssertTrue(stillWaitingAfterSuperseded)
        XCTAssertEqual(showsAfterSuperseded, 0)
        XCTAssertEqual(noticeAfterSuperseded, "")
        XCTAssertEqual(shows, 1)
        XCTAssertEqual(terminated.count, 1)
        XCTAssertEqual(terminated.first?.0, handle3)
        XCTAssertEqual(terminated.first?.1, dir3)
        let dir2Cleanup = cleanups.first(where: { $0.0 == dir2 })
        XCTAssertEqual(dir2Cleanup?.1, handle1, "Superseded .opened cleanup must retain its process handle.")
        XCTAssertEqual(dir2Cleanup?.2, true)
        XCTAssertEqual(model.notice, "Added 1 account.")
        _ = handle2
    }

    // Value: protects=cancelling isolated sign-in while openIsolatedInChrome is still in flight never terminates
    //   Chrome, never overwrites notice or reopens popover, and delays directory cleanup so booting Chrome can claim
    //   SingletonLock cleanly; fails_when=late launch completion clobbers state or deletes dir while Chrome starts;
    //   why_new=Codex Outside Voice Finding 5 (#85); seam=ControlledSource; no_claim=real NSWorkspace scheduling
    func testCancelDuringIsolatedChromeLaunchSuppressesTerminateNoticeAndDelaysCleanup() async {
        // Arrange
        let dir = URL(fileURLWithPath: "/tmp/isolated-cancel-midlaunch", isDirectory: true)
        let handle = IsolatedChromeProcess(processIdentifier: 7171, startTimeSeconds: 1_797_500_030, startTimeMicroseconds: 9)
        var releaseLaunch: CheckedContinuation<IsolatedChromeOpening, Never>?
        var launchStarted = false
        var terminated = 0
        var shows = 0
        var cleanups: [(URL, IsolatedChromeProcess?, Bool)] = []
        let source = ControlledSource(connected(["org-a"]), needsLegacyCookieEncryptionForIsolatedSignIn: true)
        let model = ProviderModel(
            source: source, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            prepareIsolatedDirectory: { dir },
            openIsolatedInChrome: { _, _, _ in
                launchStarted = true
                return await withCheckedContinuation { continuation in
                    releaseLaunch = continuation
                }
            },
            terminateIsolatedChrome: { _, _ in terminated += 1 },
            cleanupIsolatedDirectory: { cleanups.append(($0, $1, $2)) },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        model.onShowRequested = { shows += 1 }
        await model.restore().value

        // Act: start isolated launch, cancel while openIsolatedInChrome is still suspended, then let launch return.
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .renewed(count: 1, unchecked: 0), launchIsolatedSignIn: true))
        await press.value
        await settle { launchStarted }

        model.cancelWaiting()
        releaseLaunch?.resume(returning: .opened(handle))
        await settle { !cleanups.isEmpty }

        // Assert
        XCTAssertFalse(model.waitingForSignIn)
        XCTAssertEqual(model.notice, "")
        XCTAssertEqual(shows, 0)
        XCTAssertEqual(terminated, 0)
        XCTAssertEqual(cleanups.map(\.0), [dir])
        XCTAssertEqual(cleanups.map(\.1), [handle], "Mid-launch cancel must forward the launched handle so cleanup waits for exit.")
        XCTAssertEqual(cleanups.map(\.2), [true], "Cancelled mid-launch dir must use grace delay so booting Chrome is not raced.")
    }

    // Value: protects=when CodeRabbit CLI is missing, Connect CodeRabbit CLI offers Install CodeRabbit CLI and opens
    //   docs.coderabbit.ai/cli/overview in the system default browser even when Google Chrome is absent;
    //   fails_when=cliMissing shows a generic unavailability error or requires Chrome; why_new=CodeRabbit CLI (#69);
    //   seam=ControlledSource; no_claim=NSWorkspace
    func testCodeRabbitCLIMissingOffersInstallLinkInDefaultBrowser() async {
        // Arrange
        let source = ControlledSource(ProviderSnapshot())
        var opened: [URL] = []
        let model = ProviderModel(source: source, text: CodeRabbitCLIUsage.text, openInChrome: { _ in .notInstalled },
                                  openSettings: { _ in true }, openBrowserURL: { opened.append($0); return true },
                                  version: "9.9.9", recordDiagnostic: { _ in })
        await model.restore().value

        // Act
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(),
                                             result: .problem(.unavailable(status: CodeRabbitCLIUsage.cliMissing))))
        await press.value
        let noticeAfterPress = model.notice
        await model.signIn().value

        // Assert
        XCTAssertEqual(noticeAfterPress, "Install the CodeRabbit CLI (coderabbit) and run coderabbit auth login, then press Connect CodeRabbit CLI again.")
        XCTAssertEqual(model.offer, .signIn)
        XCTAssertEqual(opened, [CodeRabbitCLIUsage.text.signInURL])
    }

    // Value: protects=Disconnect on a whole-provider section (CodeRabbit CLI) immediately cancels an in-flight refresh,
    //   and pressing Add Account immediately after Cancel during a watch read queues a real press instead of dropping it;
    //   fails_when=Disconnect stalls 20s on coderabbit or a fast Cancel+Add Account click is ignored;
    //   why_new=pre-landing review findings (#69); seam=ControlledSource; no_claim=live subprocess
    func testDisconnectCancelsWholeProviderRefreshAndPostCancelConnectQueuesBehindWatchRead() async {
        // Arrange 1: CodeRabbit CLI connected with an in-flight refresh that observes Task.isCancelled.
        let cliSource = ControlledSource(connected(["coderabbit_cli"]))
        let cliModel = ProviderModel(
            source: cliSource, text: CodeRabbitCLIUsage.text, openInChrome: { _ in .opened },
            openSettings: { _ in true }, version: "9.9.9", recordDiagnostic: { _ in }
        )
        await cliModel.restore().value

        // Act 1: Start refresh, then immediately invoke Disconnect CodeRabbit CLI.
        _ = cliModel.refresh()
        await settle { cliSource.pendingRefreshes == 1 }
        await cliModel.remove("coderabbit_cli").value

        // Arrange 2: Waiting model enters watch read, Cancel is clicked while read is in flight, then Connect is clicked.
        let watchSource = ControlledSource()
        watchSource.setStamp("v1")
        let opened = OpenedURLs()
        let watchModel = makeWaitingModel(watchSource, opened: opened)
        watchModel.connect()
        await settle { watchSource.pendingConnects == 1 }
        watchSource.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { watchModel.waitingForSignIn }
        watchSource.setStamp("v2")
        await settle { watchSource.pendingConnects == 1 }

        // Act 2: Cancel while watch read #2 is in flight, and immediately press Connect (#3) before #2 finishes.
        watchModel.cancelWaiting()
        let queuedConnect = watchModel.connect()
        watchSource.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noSignIn))
        await settle { watchSource.pendingConnects == 1 }
        watchSource.finishConnect(ProviderOutcome(snapshot: connected(["a"]),
                                                  result: .added(count: 1, overLimit: 0, unchecked: 0)))
        await queuedConnect.value

        // Assert
        XCTAssertEqual(cliSource.cancellations, 1)
        XCTAssertFalse(cliModel.connected)
        XCTAssertEqual(watchModel.cards.map(\.id), ["a"])
        XCTAssertEqual(watchModel.notice, "Added 1 account.")
    }

    // Value: protects=Antigravity refreshes on first --show visit even when popover opens before async restore finishes;
    //   fails_when=willOpen drops refresh while connected==false and restore never triggers the pending visit;
    //   why_new=tracks popoverOpen across restore; seam=ControlledSource; no_claim=live agy binary
    func testAntigravityRefreshesWhenPopoverOpensBeforeRestoreFinishes() async {
        // Arrange: restore() is paused before completing, and willOpen() arrives while the popover opens via --show.
        let clock = ManualClock(Date(timeIntervalSince1970: 1_796_010_000))
        let staleCard = QuotaCard(
            id: "antigravity:gemini", title: "Gemini Models", badge: nil, lines: [],
            retrieved: clock.now.addingTimeInterval(-600)
        )
        let source = ControlledSource(ProviderSnapshot(cards: [staleCard], problems: [:], connected: true))
        source.pauseNextSnapshot()
        let model = ProviderModel(
            source: source, text: AntigravityUsage.text, now: { clock.now },
            openInChrome: { _ in .opened }, openSettings: { _ in true },
            version: "1.12.4", recordDiagnostic: { _ in }
        )

        // Act: start restore, open popover BEFORE restore completes, then release restore.
        let restored = model.restore()
        await settle { source.pendingSnapshots == 1 }
        model.willOpen()
        source.finishSnapshot()
        await restored.value
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: ProviderSnapshot(cards: [staleCard], problems: [:], connected: true)))
        await settle { !model.busy }

        // Assert
        XCTAssertEqual(source.calls, ["snapshot", "refresh:popover"])
    }

    // Value: protects=removing a Console or Muse account during an in-flight refresh keeps the removed card gone while
    //   still reconciling fresh updates for remaining accounts; fails_when=stale snapshot resurrects the removed card
    //   or remaining accounts stay stuck on pre-refresh stale cards; why_new=remove-during-refresh race fix;
    //   seam=ControlledSource; no_claim=real Keychain
    func testRemovingAccountDuringInFlightRefreshDoesNotResurrectRemovedCard() async throws {
        // Arrange: "a" starts with a stale problem while "b" is healthy; refresh runs while user removes "b".
        let staleA = ProviderSnapshot(cards: [card("a"), card("b")], problems: ["a": .offline], connected: true)
        let source = ControlledSource(staleA)
        let model = makeModel(source)
        await model.restore().value
        let read = try XCTUnwrap(model.refresh())
        await settle { source.pendingRefreshes == 1 }

        // Act: remove "b" while refresh is in flight; real disk snapshot now has fresh "a" only, while the in-flight
        // outcome carries a pre-removal snapshot still naming "b".
        await model.remove("b").value
        XCTAssertEqual(model.cards.map(\.id), ["a"])
        XCTAssertEqual(model.problems["a"], .offline)
        source.setStored(ProviderSnapshot(cards: [card("a")], problems: [:], connected: true))
        source.finishRefresh(ProviderOutcome(snapshot: connected(["a", "b"])), updateStored: false)
        await read.value

        // Assert: removed account "b" stays gone AND remaining account "a" clears its stale problem from snapshot().
        XCTAssertEqual(model.cards.map(\.id), ["a"])
        XCTAssertEqual(model.problems, [:])
    }

    // Value: protects=cancelling Vercel token sign-in or Antigravity interactive sign-in serializes with a subsequent
    //   Disconnect or Refresh so cancelled work cannot resurrect cards or overwrite state; fails_when=cancel drops
    //   press=nil without tracking cancellingPress; why_new=cancellingPress serialization; seam=ControlledSource;
    //   no_claim=live network or agy binary
    func testCancellingTokenSignInSerializesWithSubsequentDisconnectAndRefresh() async {
        // Arrange
        let source = ControlledSource(connected(["vercel"]), supportsTokenSignIn: true)
        let model = ProviderModel(
            source: source, text: VercelUsage.text,
            openInChrome: { _ in .opened }, openSettings: { _ in true },
            version: "1.12.4", recordDiagnostic: { _ in }
        )
        await model.restore().value
        await model.connect().value
        model.tokenInput = "fake-token"
        _ = model.submitToken()
        await settle { source.pendingConnects == 1 }

        // Act: cancel sign-in while submitToken is in flight, then immediately trigger Disconnect before connect finishes.
        model.cancelTokenSignIn()
        let removal = model.remove("vercel")
        source.finishConnect(ProviderOutcome(snapshot: connected(["vercel"]), result: .connected))
        await removal.value

        // Assert: Disconnect ran after the cancelled press and stayed disconnected.
        XCTAssertFalse(model.connected)
        XCTAssertEqual(model.cards, [])
        XCTAssertEqual(source.calls, ["snapshot", "connectToken", "remove:vercel"])
    }

    // Value: protects=Cancel stops a queued watchForSignIn check before touching Chrome's cookie store, and
    //   openDashboard uses the system default browser for Vercel/CodeRabbit CLI instead of requiring Chrome;
    //   fails_when=watch press runs after Cancel or openDashboard errors when Chrome is absent;
    //   why_new=pre-connect watch cancel guard and default-browser dashboard fix; seam=ControlledSource; no_claim=NSWorkspace
    func testWatchCancelSkipsQueuedChromeReadAndNonChromeDashboardUsesDefaultBrowser() async {
        // Arrange 1: non-Chrome provider (Vercel) with Chrome not installed.
        let vercelSource = ControlledSource(connected(["vercel:pro"]), supportsTokenSignIn: true)
        var browserOpened: [URL] = []
        let vercelModel = ProviderModel(
            source: vercelSource, text: VercelUsage.text,
            openInChrome: { _ in .notInstalled },
            openSettings: { _ in true },
            openBrowserURL: { browserOpened.append($0); return true },
            version: "1.12.4", recordDiagnostic: { _ in }
        )
        await vercelModel.restore().value

        // Act 1: Open Vercel dashboard without Chrome.
        await vercelModel.openDashboard()?.value

        // Arrange 2: watch model where stamp changes and Cancel is called immediately while a refresh is in flight.
        let watchSource = ControlledSource(connected(["a"]))
        watchSource.setStamp("s1")
        let opened = OpenedURLs()
        let watchModel = makeWaitingModel(watchSource, opened: opened)
        await watchModel.restore().value
        watchModel.connect()
        await settle { watchSource.pendingConnects == 1 }
        watchSource.finishConnect(ProviderOutcome(snapshot: connected(["a"]), result: .noSignIn))
        await settle { watchModel.waitingForSignIn }
        _ = watchModel.refresh()
        await settle { watchSource.pendingRefreshes == 1 }
        watchSource.setStamp("s2")
        try? await Task.sleep(for: .milliseconds(30))
        // Cancel before the in-flight refresh releases the queued watch connect.
        watchModel.cancelWaiting()
        watchSource.finishRefresh(ProviderOutcome(snapshot: connected(["a"])))
        try? await Task.sleep(for: .milliseconds(30))

        // Assert
        XCTAssertEqual(browserOpened, [VercelUsage.text.dashboardURL])
        XCTAssertEqual(vercelModel.notice, "")
        XCTAssertEqual(connectReads(watchSource), 1)
    }

    // Value: protects=a backward system clock step invalidates ProviderModel's freshness check so willOpen refreshes
    //   instead of treating future-dated cards as fresh for hours; fails_when=elapsed < 0 counts as fresh;
    //   why_new=backward clock guard; seam=ManualClock; no_claim=macOS NTP clock
    func testBackwardClockStepTriggersRefreshOnPopoverOpen() async {
        // Arrange
        let clock = ManualClock(Date(timeIntervalSince1970: 1_796_010_000))
        let cardNow = QuotaCard(id: "a", title: "Account A", badge: nil, lines: [], retrieved: clock.now)
        let source = ControlledSource(ProviderSnapshot(cards: [cardNow], problems: [:], connected: true))
        let model = ProviderModel(
            source: source, text: text, now: { clock.now },
            openInChrome: { _ in .opened }, openSettings: { _ in true },
            version: "1.12.4", recordDiagnostic: { _ in }
        )
        await model.restore().value

        // Act: move clock backwards by 10 minutes and open the popover.
        clock.advance(-600)
        model.willOpen()
        await settle { source.pendingRefreshes == 1 }
        source.finishRefresh(ProviderOutcome(snapshot: ProviderSnapshot(cards: [cardNow], problems: [:], connected: true)))
        await settle { !model.busy }

        // Assert
        XCTAssertEqual(source.calls, ["snapshot", "refresh:popover"])
    }

    // Value: protects=OpenAI noReadableOrganization notice names OpenAI and platform.openai.com (while Claude Console
    //   keeps platform.claude.com), OpenAI signInEnded caption guides isolated re-sign-in, and OpenAI removal titles
    //   read "Remove OpenAI (<title>)"; fails_when=OpenAI shows Claude Console wording or collides in the ... menu;
    //   no_claim=AppKit menu rendering (model & caption contracts only)
    func testOpenAINoticeCaptionAndDistinctRemovalTitles() async {
        // Arrange
        let openAISource = ControlledSource(ProviderSnapshot(
            cards: [QuotaCard(id: "shared-id", title: "owner@example.invalid", badge: "Tier 4", lines: [], retrieved: Date())],
            problems: [:],
            connected: true
        ))
        let consoleSource = ControlledSource(ProviderSnapshot(
            cards: [QuotaCard(id: "shared-id", title: "owner@example.invalid", badge: nil, lines: [], retrieved: Date())],
            problems: [:],
            connected: true
        ))
        let openAIModel = ProviderModel(source: openAISource, text: OpenAIUsage.text, openInChrome: { _ in .opened },
                                        openSettings: { _ in true }, version: "1.12.5", recordDiagnostic: { _ in })
        let consoleModel = ProviderModel(source: consoleSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
                                         openSettings: { _ in true }, version: "1.12.5", recordDiagnostic: { _ in })
        await openAIModel.restore().value
        await consoleModel.restore().value
        let openAIRemovals = openAIModel.removals.map(\.title)
        let consoleRemovals = consoleModel.removals.map(\.title)

        // Act
        let openAIPress = openAIModel.connect()
        await settle { openAISource.pendingConnects == 1 }
        openAISource.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noReadableOrganization))
        await openAIPress.value

        let consolePress = consoleModel.connect()
        await settle { consoleSource.pendingConnects == 1 }
        consoleSource.finishConnect(ProviderOutcome(snapshot: ProviderSnapshot(), result: .noReadableOrganization))
        await consolePress.value

        let openAICaption = ProviderModel.caption(for: .signInEnded, provider: OpenAIUsage.text.name,
                                                  button: OpenAIUsage.text.button)

        // Assert
        XCTAssertEqual(openAIModel.notice,
                       "This sign-in has no OpenAI organization whose billing it can read. Create one at platform.openai.com, or sign in to the account that has one.")
        XCTAssertEqual(consoleModel.notice,
                       "This sign-in has no Claude Console organization whose billing it can read. Create one at platform.claude.com, or sign in to the account that has one.")
        XCTAssertEqual(openAICaption,
                       "Sign-in ended (signing out on platform.openai.com ends that session). Press Add Account to sign in again in a separate Chrome window.")
        XCTAssertEqual(openAIRemovals, ["Remove OpenAI (owner@example.invalid)"])
        XCTAssertEqual(consoleRemovals, ["Remove owner@example.invalid"])
    }

    // Value: protects=persistent isolated sign-in prepares the named profile before capturing initialStamp (ignoring
    //   pre-existing cookies until Chrome writes a new sign-in), closes Chrome on capture without ever deleting the
    //   persistent directory across success, cancel, and timeout; fails_when=stale stamp fires immediate connectIsolated
    //   or cleanupIsolatedDirectory wipes the user's 1Password/Google persistent profile;
    //   why_new=Issue #88 persistent Claude Console profile; seam=ControlledSource; no_claim=real Chrome process
    func testPersistentIsolatedSignInPreparesProfileCapturesPostClearStampAndPreservesDirectory() async {
        // Arrange 1: Success flow — pre-existing stamp changes during preparePersistentDirectory, watch waits for a NEW
        // post-launch stamp, adds account, terminates dedicated Chrome, and never calls cleanupIsolatedDirectory.
        let persistentDir = URL(fileURLWithPath: "/tmp/myusage-persistent-claude-console", isDirectory: true)
        let handle = IsolatedChromeProcess(processIdentifier: 9091, startTimeSeconds: 1_797_600_001, startTimeMicroseconds: 1)
        var preparedArgs: [(String, [String])] = []
        var openedDirs: [(URL, Bool)] = []
        var terminated: [(IsolatedChromeProcess?, URL)] = []
        var cleanups: [URL] = []
        var shows = 0
        let source = ControlledSource(
            connected(["org-a"]),
            needsLegacyCookieEncryptionForIsolatedSignIn: true,
            isolatedSignInMode: .persistent(
                name: IsolatedChromeSignIn.claudeConsoleProfileName,
                clearCookieHosts: ClaudeConsoleAccounts.persistentCookieClearDomains,
                waitLimit: ClaudeConsoleAccounts.persistentWaitLimit
            )
        )
        source.setIsolatedStamp("pre-clear-stamp", in: persistentDir)
        let model = ProviderModel(
            source: source, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            preparePersistentDirectory: { name, hosts in
                preparedArgs.append((name, hosts))
                // Simulate clearCookies() mutating Default/Network/Cookies during preparation.
                source.setIsolatedStamp("post-clear-stamp", in: persistentDir)
                return persistentDir
            },
            openIsolatedInChrome: { _, dir, disableProtection in
                openedDirs.append((dir, disableProtection))
                return .opened(handle)
            },
            terminateIsolatedChrome: { terminated.append(($0, $1)) },
            cleanupIsolatedDirectory: { dir, _, _ in cleanups.append(dir) },
            openSettings: { _ in true }, version: "1.14.0", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        model.onShowRequested = { shows += 1 }
        await model.restore().value

        // Act 1: Press Add Account -> launches persistent profile and waits without firing on post-clear-stamp.
        let press = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), launchIsolatedSignIn: true))
        await press.value
        await settle { model.waitingForSignIn && openedDirs.count == 1 }
        // gstack-timing-ok: verifies one poll cycle against unchanged post-clear-stamp does not trigger connectIsolated.
        try? await Task.sleep(for: .milliseconds(50))
        let connectsBeforeNewSignIn = source.pendingConnects

        source.setIsolatedStamp("new-signin-stamp", in: persistentDir)
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a", "org-b"]),
            result: .added(count: 1, overLimit: 0, unchecked: 0)
        ))
        await settle { !model.waitingForSignIn }

        // Arrange 2 & Act 2: Cancel leaves persistent directory untouched (0 cleanupIsolatedDirectory calls, 0 terminates).
        var cancelCleanups = 0
        var cancelTerminates = 0
        let cancelSource = ControlledSource(
            connected(["org-a"]),
            needsLegacyCookieEncryptionForIsolatedSignIn: true,
            isolatedSignInMode: .persistent(
                name: IsolatedChromeSignIn.claudeConsoleProfileName,
                clearCookieHosts: ClaudeConsoleAccounts.persistentCookieClearDomains,
                waitLimit: ClaudeConsoleAccounts.persistentWaitLimit
            )
        )
        let cancelModel = ProviderModel(
            source: cancelSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            preparePersistentDirectory: { _, _ in persistentDir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { _, _ in cancelTerminates += 1 },
            cleanupIsolatedDirectory: { _, _, _ in cancelCleanups += 1 },
            openSettings: { _ in true }, version: "1.14.0", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await cancelModel.restore().value
        let cancelPress = cancelModel.connect()
        await settle { cancelSource.pendingConnects == 1 }
        cancelSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), launchIsolatedSignIn: true))
        await cancelPress.value
        await settle { cancelModel.waitingForSignIn }
        await Task.yield()
        cancelModel.cancelWaiting()
        await settle { !cancelModel.waitingForSignIn }

        // Arrange 3 & Act 3: Timeout leaves persistent directory untouched (0 cleanupIsolatedDirectory calls, 0 terminates).
        var timeoutCleanups = 0
        var timeoutTerminates = 0
        let timeoutSource = ControlledSource(
            connected(["org-a"]),
            needsLegacyCookieEncryptionForIsolatedSignIn: true,
            isolatedSignInMode: .persistent(
                name: IsolatedChromeSignIn.claudeConsoleProfileName,
                clearCookieHosts: ClaudeConsoleAccounts.persistentCookieClearDomains,
                waitLimit: ClaudeConsoleAccounts.persistentWaitLimit
            )
        )
        let timeoutModel = ProviderModel(
            source: timeoutSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            preparePersistentDirectory: { _, _ in persistentDir },
            openIsolatedInChrome: { _, _, _ in .opened(handle) },
            terminateIsolatedChrome: { _, _ in timeoutTerminates += 1 },
            cleanupIsolatedDirectory: { _, _, _ in timeoutCleanups += 1 },
            openSettings: { _ in true }, version: "1.14.0", recordDiagnostic: { _ in },
            signInPollInterval: 0.01, signInWaitLimit: 0.04
        )
        await timeoutModel.restore().value
        let timeoutPress = timeoutModel.connect()
        await settle { timeoutSource.pendingConnects == 1 }
        timeoutSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), launchIsolatedSignIn: true))
        await timeoutPress.value
        await settle { !timeoutModel.waitingForSignIn && !timeoutModel.notice.isEmpty }

        // Assert
        XCTAssertEqual(preparedArgs.count, 1)
        XCTAssertEqual(preparedArgs.first?.0, "ClaudeConsole")
        XCTAssertEqual(preparedArgs.first?.1, ["claude.com", "claude.ai", "anthropic.com"])
        XCTAssertEqual(openedDirs.map(\.0), [persistentDir])
        XCTAssertEqual(openedDirs.map(\.1), [true])
        XCTAssertEqual(connectsBeforeNewSignIn, 0, "Watch must baseline post-clear stamp instead of firing on pre-clear cookies.")
        XCTAssertEqual(terminated.count, 1)
        XCTAssertEqual(terminated.first?.0, handle)
        XCTAssertEqual(terminated.first?.1, persistentDir)
        XCTAssertEqual(cleanups, [], "Persistent profile directory must never be deleted on capture.")
        XCTAssertEqual(shows, 1)
        XCTAssertEqual(model.notice, "Added 1 account.")
        XCTAssertEqual(cancelCleanups, 0, "Persistent profile directory must never be deleted on cancel.")
        XCTAssertEqual(cancelTerminates, 0)
        XCTAssertEqual(timeoutCleanups, 0, "Persistent profile directory must never be deleted on timeout.")
        XCTAssertEqual(timeoutTerminates, 0)
        XCTAssertNil(timeoutModel.offer, "Persistent timeout must guide retrying Add Account instead of opening main Chrome.")
        XCTAssertEqual(
            timeoutModel.notice,
            "MyUsage didn’t find a Claude Console sign-in in its dedicated Chrome profile. Press Add Account to try again."
        )
        XCTAssertEqual(source.signInStampCallCount, 0, "Persistent mode must never scan main Chrome's cookie-file stamp on Add Account.")
        XCTAssertEqual(timeoutSource.signInStampCallCount, 0)
    }

    // Value: protects=superseded persistent Chrome launches on the SAME directory cannot clobber or terminate the newer
    //   watch generation, and profileInUse / cookieClearFailed errors from preparePersistentDirectory surface exact
    //   Claude Console captions and reopen the popover without launching Chrome;
    //   fails_when=same-path collision lets Launch 1 kill Launch 2's Chrome or prep failures show generic error text;
    //   why_new=Issue #88 persistent watch generation & error mapping; seam=ControlledSource; no_claim=real Chrome process
    func testSupersededPersistentLaunchGuardsGenerationAndPrepErrorsSurfaceClaudeConsoleCaptions() async {
        // Arrange 1: Two persistent launches reusing the SAME directory; Launch 1 suspends in openIsolatedInChrome,
        // is cancelled, and Launch 2 runs on the same path before Launch 1 finally returns .opened(handle1).
        let sharedDir = URL(fileURLWithPath: "/tmp/myusage-persistent-shared", isDirectory: true)
        let handle1 = IsolatedChromeProcess(processIdentifier: 9101, startTimeSeconds: 1_797_600_010, startTimeMicroseconds: 1)
        let handle2 = IsolatedChromeProcess(processIdentifier: 9102, startTimeSeconds: 1_797_600_011, startTimeMicroseconds: 2)
        var launchAttempt = 0
        var releaseFirstLaunch: CheckedContinuation<IsolatedChromeOpening, Never>?
        var terminated: [(IsolatedChromeProcess?, URL)] = []
        var cleanups = 0
        let source = ControlledSource(
            connected(["org-a"]),
            needsLegacyCookieEncryptionForIsolatedSignIn: true,
            isolatedSignInMode: .persistent(
                name: IsolatedChromeSignIn.claudeConsoleProfileName,
                clearCookieHosts: ClaudeConsoleAccounts.persistentCookieClearDomains,
                waitLimit: ClaudeConsoleAccounts.persistentWaitLimit
            )
        )
        let model = ProviderModel(
            source: source, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            preparePersistentDirectory: { _, _ in sharedDir },
            openIsolatedInChrome: { _, _, _ in
                launchAttempt += 1
                if launchAttempt == 1 {
                    return await withCheckedContinuation { releaseFirstLaunch = $0 }
                }
                return .opened(handle2)
            },
            terminateIsolatedChrome: { terminated.append(($0, $1)) },
            cleanupIsolatedDirectory: { _, _, _ in cleanups += 1 },
            openSettings: { _ in true }, version: "1.14.0", recordDiagnostic: { _ in },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        await model.restore().value

        // Act 1: Launch 1 (suspended) -> Cancel -> Launch 2 (active) -> Launch 1 late completion -> Launch 2 capture.
        let press1 = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), launchIsolatedSignIn: true))
        await press1.value
        await settle { launchAttempt == 1 }

        model.cancelWaiting()
        let press2 = model.connect()
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), launchIsolatedSignIn: true))
        await press2.value
        // Launch 2 awaits Launch 1's drainingSignInWatch before calling preparePersistentDirectory; release Launch 1 now.
        releaseFirstLaunch?.resume(returning: .opened(handle1))
        await settle { launchAttempt == 2 && model.waitingForSignIn }
        source.setIsolatedStamp("launch-2-stamp", in: sharedDir)
        await settle { source.pendingConnects == 1 }
        source.finishConnect(ProviderOutcome(
            snapshot: connected(["org-a", "org-b"]),
            result: .added(count: 1, overLimit: 0, unchecked: 0)
        ))
        await settle { !model.waitingForSignIn }

        // Arrange 2 & Act 2: profileInUse error surfaces exact Claude Console caption and reopens popover.
        let inUseSink = DiagnosticSink()
        var inUseShows = 0
        let inUseSource = ControlledSource(
            connected(["org-a"]),
            needsLegacyCookieEncryptionForIsolatedSignIn: true,
            isolatedSignInMode: .persistent(
                name: IsolatedChromeSignIn.claudeConsoleProfileName,
                clearCookieHosts: ClaudeConsoleAccounts.persistentCookieClearDomains,
                waitLimit: ClaudeConsoleAccounts.persistentWaitLimit
            )
        )
        let inUseModel = ProviderModel(
            source: inUseSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            preparePersistentDirectory: { _, _ in throw IsolatedSignInError.profileInUse },
            openIsolatedInChrome: { _, _, _ in XCTFail("Must not launch Chrome on profileInUse."); return .failed },
            terminateIsolatedChrome: { _, _ in },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "1.14.0", recordDiagnostic: { inUseSink.entries.append($0) },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        inUseModel.onShowRequested = { inUseShows += 1; inUseModel.willOpen() }
        await inUseModel.restore().value
        let inUsePress = inUseModel.connect()
        await settle { inUseSource.pendingConnects == 1 }
        inUseSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), launchIsolatedSignIn: true))
        await inUsePress.value
        await settle { !inUseModel.waitingForSignIn && inUseShows == 1 }

        // Arrange 3 & Act 3: cookieClearFailed error surfaces exact Claude Console caption and reopens popover.
        let clearSink = DiagnosticSink()
        var clearShows = 0
        let clearSource = ControlledSource(
            connected(["org-a"]),
            needsLegacyCookieEncryptionForIsolatedSignIn: true,
            isolatedSignInMode: .persistent(
                name: IsolatedChromeSignIn.claudeConsoleProfileName,
                clearCookieHosts: ClaudeConsoleAccounts.persistentCookieClearDomains,
                waitLimit: ClaudeConsoleAccounts.persistentWaitLimit
            )
        )
        let clearModel = ProviderModel(
            source: clearSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            preparePersistentDirectory: { _, _ in throw IsolatedSignInError.cookieClearFailed },
            openIsolatedInChrome: { _, _, _ in XCTFail("Must not launch Chrome on cookieClearFailed."); return .failed },
            terminateIsolatedChrome: { _, _ in },
            cleanupIsolatedDirectory: { _, _, _ in },
            openSettings: { _ in true }, version: "1.14.0", recordDiagnostic: { clearSink.entries.append($0) },
            signInPollInterval: 0.02, signInWaitLimit: 2
        )
        clearModel.onShowRequested = { clearShows += 1; clearModel.willOpen() }
        await clearModel.restore().value
        let clearPress = clearModel.connect()
        await settle { clearSource.pendingConnects == 1 }
        clearSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), launchIsolatedSignIn: true))
        await clearPress.value
        await settle { !clearModel.waitingForSignIn && clearShows == 1 }

        // Arrange 4 & Act 4: Persistent .signInEnded and .noSignIn never offer main-Chrome .signIn button.
        let endedSource = ControlledSource(
            connected(["org-a"]),
            needsLegacyCookieEncryptionForIsolatedSignIn: true,
            isolatedSignInMode: .persistent(
                name: IsolatedChromeSignIn.claudeConsoleProfileName,
                clearCookieHosts: ClaudeConsoleAccounts.persistentCookieClearDomains,
                waitLimit: ClaudeConsoleAccounts.persistentWaitLimit
            )
        )
        let endedModel = ProviderModel(
            source: endedSource, text: ClaudeConsole.text, openInChrome: { _ in .opened },
            openSettings: { _ in true }, version: "1.14.0", recordDiagnostic: { _ in }
        )
        await endedModel.restore().value
        let endedPress = endedModel.connect()
        await settle { endedSource.pendingConnects == 1 }
        endedSource.finishConnect(ProviderOutcome(snapshot: connected(["org-a"]), result: .signInEnded))
        await endedPress.value

        // Assert
        XCTAssertEqual(terminated.count, 1)
        XCTAssertEqual(terminated.first?.0, handle2)
        XCTAssertEqual(terminated.first?.1, sharedDir)
        XCTAssertEqual(cleanups, 0)
        XCTAssertEqual(inUseModel.notice, "Close the MyUsage sign-in Chrome window, then press Add Account again.")
        XCTAssertEqual(inUseSink.entries.map(\.detail), ["error=chrome:profile_in_use"])
        XCTAssertEqual(clearModel.notice, "Couldn’t clear the previous Claude session in MyUsage’s sign-in Chrome profile. Close that Chrome window and press Add Account again; if it persists, delete the ClaudeConsole profile folder to reset it.")
        XCTAssertEqual(clearSink.entries.map(\.detail), ["error=chrome:cookie_clear_failed"])
        XCTAssertNil(endedModel.offer)
        XCTAssertEqual(endedModel.notice, "Sign-in ended. Press Add Account to sign in again in MyUsage’s dedicated Chrome profile.")
        XCTAssertEqual(endedSource.signInStampCallCount, 0)
    }

    /// Lays the popover out off screen and returns the height it settles at.
    ///
    /// It is not `async`: SwiftUI measures the sections over a few turns of the run loop, and the run loop can
    /// only be turned from synchronous code.
    private func laidOutHeight(of view: PopoverView) -> CGFloat {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 400), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = hosting
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        return hosting.fittingSize.height
    }
}
