import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// The Settings window, its panes and the main menu (issue #96).
///
/// The window is built and laid out for real but never shown, and every account is made up.
@MainActor final class SettingsWindowTests: XCTestCase {
    private func card(_ id: String, _ title: String, subtitle: String? = nil) -> QuotaCard {
        QuotaCard(id: id, title: title, subtitle: subtitle, badge: nil, lines: [], retrieved: Date(timeIntervalSince1970: 1_796_000_000))
    }

    private func provider(_ text: ProviderText, _ source: ControlledSource) async -> ProviderModel {
        let model = ProviderModel(source: source, text: text, openInChrome: { _ in .opened }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })
        await model.restore().value
        return model
    }

    private func usageModel() -> UsageModel {
        let defaults = isolatedDefaults()
        return UsageModel(session: ControlledSession(), defaults: defaults,
                          cacheFailureDirectory: testCacheDirectory(for: defaults), openInChrome: { _ in .opened },
                          version: "9.9.9", recordDiagnostic: { _ in })
    }

    private func window(_ defaults: UserDefaults? = nil) throws -> (SettingsWindowController, NSWindow, SettingsTabs) {
        _ = NSApplication.shared
        let controller = SettingsWindowController(model: usageModel(), hub: ProviderHub(),
                                                  appearance: PopoverAppearance(defaults: nil), defaults: defaults)
        let window = try XCTUnwrap(controller.window)
        return (controller, window, try XCTUnwrap(window.contentViewController as? SettingsTabs))
    }

    // MARK: The window

    // Value: protects=the owner finds every setting under three named panes, and the window's name says which one is
    //   open; fails_when=a pane is missing, renamed or out of order, or the title stays behind; why_new=#96, new window;
    //   seam=none; no_claim=how macOS draws the toolbar
    func testTheWindowNamesThePaneItShows() throws {
        // Arrange
        let (_, window, tabs) = try window()

        // Act
        let names = SettingsPane.allCases.map { pane -> String in
            tabs.show(pane)
            return window.title
        }

        // Assert
        XCTAssertEqual(tabs.tabViewItems.map(\.label), ["General", "Appearance", "Accounts"])
        XCTAssertEqual(names, ["General", "Appearance", "Accounts"])
        XCTAssertEqual(window.styleMask, [.titled, .closable])
        XCTAssertFalse(window.isReleasedWhenClosed)
    }

    // Value: protects=every pane is shown whole, without cut controls or an empty lower half; fails_when=the window
    //   keeps the size of the pane before; why_new=#96, found by the outside plan review; seam=none; no_claim=the
    //   animation between two sizes
    func testTheWindowTakesTheSizeOfThePaneItShows() throws {
        // Arrange
        let (_, window, tabs) = try window()

        for pane in SettingsPane.allCases {
            // Act
            tabs.show(pane)
            RunLoop.main.run(until: Date().addingTimeInterval(0.4))
            let shown = try XCTUnwrap(tabs.tabViewItems[tabs.selectedTabViewItemIndex].viewController)

            // Assert
            let content = window.contentLayoutRect.size
            XCTAssertEqual(content.width, 480, accuracy: 1, pane.title)
            XCTAssertEqual(content.height, shown.preferredContentSize.height, accuracy: 1, pane.title)
            XCTAssertGreaterThan(content.height, 90, pane.title)
        }
    }

    // Value: protects=a switch stays under the pointer that pressed it; fails_when=the preview changes its height with the
    //   theme or the links and moves every control below it; why_new=#96, seen in the recording of the design review;
    //   seam=none; no_claim=the drawn preview
    func testChangingTheLookDoesNotMoveTheControlsBelowThePreview() throws {
        // Arrange
        _ = NSApplication.shared
        let look = PopoverAppearance(defaults: nil)
        let pane = NSHostingView(rootView: AppearanceSettings(appearance: look).frame(width: 480))
        let before = pane.fittingSize

        // Act
        look.theme = .classic
        look.showsLinks = false
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))

        // Assert
        XCTAssertGreaterThan(before.height, 400)
        XCTAssertEqual(pane.fittingSize, before)
    }

    // Value: protects=the window opens on the pane used last, also after a relaunch; fails_when=it always opens on General,
    //   or building the window overwrites the choice; why_new=#96; seam=none; no_claim=none beyond protects
    func testTheWindowOpensOnThePaneUsedLast() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let (_, _, first) = try window(defaults)
        first.show(.accounts)

        // Act
        let (_, relaunched, _) = try window(defaults)

        // Assert
        XCTAssertEqual(defaults.string(forKey: "settings-pane-v1"), "accounts")
        XCTAssertEqual(relaunched.title, "Accounts")
    }

    // Value: protects=the window comes back where the owner left it, and never off every screen; fails_when=it jumps to the
    //   middle, or opens on a display that is gone; why_new=#96; seam=place(_:on:) takes the screens; no_claim=real displays
    func testTheWindowComesBackWhereItWasLeftUnlessThatScreenIsGone() throws {
        // Arrange
        let defaults = isolatedDefaults()
        let (_, first, _) = try window(defaults)
        first.setFrameTopLeftPoint(NSPoint(x: 140, y: 720))
        first.delegate?.windowDidMove?(Notification(name: NSWindow.didMoveNotification))
        let (controller, relaunched, _) = try window(defaults)

        // Act
        controller.place(relaunched, on: [NSRect(x: 0, y: 0, width: 1_728, height: 1_084)])
        let kept = NSPoint(x: relaunched.frame.minX, y: relaunched.frame.maxY)
        controller.place(relaunched, on: [NSRect(x: 5_000, y: 5_000, width: 800, height: 600)])
        let moved = NSPoint(x: relaunched.frame.minX, y: relaunched.frame.maxY)

        // Assert
        XCTAssertEqual(kept, NSPoint(x: 140, y: 720))
        XCTAssertNotEqual(moved, kept)
        XCTAssertNil(UserDefaults.standard.object(forKey: "NSWindow Frame MyUsage.settings"))
    }

    // Value: protects=a pane only a later version knows does not leave the window without content; fails_when=an unknown
    //   name is trusted; why_new=#96; seam=none; no_claim=none beyond protects
    func testAnUnknownPaneFallsBackToGeneral() {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("widgets", forKey: "settings-pane-v1")

        // Act
        let pane = SettingsPane.last(in: defaults)

        // Assert
        XCTAssertEqual(pane, .general)
    }

    // MARK: The main menu

    // Value: protects=the shortcuts every Mac app has work in the popover and the windows, among them the paste of an API
    //   token; fails_when=a shortcut is missing or belongs to another command; why_new=#96, there was no main menu;
    //   seam=none; no_claim=that macOS delivers the keys (checked in the running app)
    func testTheMainMenuCarriesTheStandardShortcuts() {
        // Arrange
        let delegate = AppDelegate()

        // Act
        let menu = MainMenu.make(delegate: delegate)
        let shortcuts = menu.items.flatMap { $0.submenu?.items ?? [] }.filter { !$0.keyEquivalent.isEmpty }
            .map { item -> String in
                let modifiers = item.keyEquivalentModifierMask
                return (modifiers.contains(.option) ? "⌥" : "") + (modifiers.contains(.shift) ? "⇧" : "") + "⌘"
                    + item.keyEquivalent.uppercased() + " " + item.title
            }

        // Assert
        XCTAssertEqual(menu.items.map(\.title), ["MyUsage", "Edit", "Window"])
        XCTAssertEqual(shortcuts, ["⌘, Settings…", "⌘H Hide MyUsage", "⌥⌘H Hide Others", "⌘Q Quit MyUsage", "⌘Z Undo",
                                   "⇧⌘Z Redo", "⌘X Cut", "⌘C Copy", "⌘V Paste", "⌘A Select All", "⌘M Minimize", "⌘W Close"])
        XCTAssertEqual(menu.items[0].submenu?.items.first?.title, "About MyUsage")
    }

    // MARK: Appearance

    // Value: protects=the opacity the owner drags to survives a relaunch; fails_when=the slider's inexact sum, such as
    //   0.8500000000000001, is saved and the next launch falls back to 70 %; why_new=#96, the menu had exact values;
    //   seam=none; no_claim=the drawn slider
    func testAnOpacityFromTheSliderSurvivesARelaunch() {
        // Arrange
        let defaults = isolatedDefaults()
        let appearance = PopoverAppearance(defaults: defaults)
        let dragged = 0.4 + 0.15 + 0.15 + 0.15

        // Act
        appearance.opacity = PopoverAppearance.nearestOpacity(to: dragged)

        // Assert
        XCTAssertEqual(PopoverAppearance(defaults: defaults).opacity, 0.85)
        XCTAssertEqual([0.39, 0.5, 0.62, 0.99].map(PopoverAppearance.nearestOpacity(to:)), [0.4, 0.55, 0.55, 1])
    }

    // MARK: Accounts

    // Value: protects=each account has a row with its own name and says when its sign-in has ended; fails_when=two accounts
    //   cannot be told apart, or an ended one looks fine; why_new=#96, the menu showed titles only; seam=none;
    //   no_claim=the drawn row
    func testEachAccountHasARowThatNamesItAndItsEndedSignIn() async {
        // Arrange
        let source = ControlledSource(ProviderSnapshot(
            cards: [card("a", "fake-a@example.invalid", subtitle: "Fake Org One"), card("b", "fake-b@example.invalid")],
            problems: ["b": .signInEnded], connected: true))

        // Act
        let rows = await provider(ClaudeConsole.text, source).removals

        // Assert
        XCTAssertEqual(rows.map(\.name), ["fake-a@example.invalid", "fake-b@example.invalid"])
        XCTAssertEqual(rows.map(\.detail), ["Fake Org One", nil])
        XCTAssertEqual(rows.map(\.signInEnded), [false, true])
        XCTAssertEqual(rows.map(\.verb), ["Remove", "Remove"])
    }

    // Value: protects=a service that goes as a whole has one row, which says that its sign-in ended whichever card tells it;
    //   fails_when=the row looks fine because its id is no card's; why_new=#96, found by the outside plan review;
    //   seam=none; no_claim=the drawn row
    func testAServiceThatGoesAsAWholeHasOneRowThatTellsItsEndedSignIn() async {
        // Arrange
        let source = ControlledSource(ProviderSnapshot(
            cards: [card("gemini", "Gemini Models"), card("3p", "Claude and GPT models")],
            problems: ["3p": .signInEnded], connected: true))

        // Act
        let rows = await provider(AntigravityUsage.text, source).removals

        // Assert
        XCTAssertEqual(rows.map(\.name), ["Antigravity"])
        XCTAssertEqual(rows.map(\.signInEnded), [true])
        XCTAssertEqual(rows.map(\.verb), ["Disconnect"])
    }

    // Value: protects=the button that forgets every Muse account is not taken for the row of one; fails_when=it gets a name
    //   and stands among the accounts; why_new=#96, found by the outside plan review; seam=none; no_claim=the drawn button
    func testForgettingEveryAccountIsNoRowOfItsOwn() async {
        // Arrange
        let source = ControlledSource(ProviderSnapshot(
            cards: [card("muse", "Free plan · 1"), card("muse:2", "Free plan · 2")], problems: [:], connected: true))

        // Act
        let rows = await provider(MuseUsage.text, source).removals

        // Assert
        XCTAssertEqual(rows.map(\.name), ["Free plan · 1", "Free plan · 2", nil])
        XCTAssertEqual(Set(rows.map(\.row)).count, 3)
        XCTAssertEqual(rows.last?.title, "Disconnect All Muse Accounts")
    }

    // Value: protects=two accounts with the same name keep a row each; fails_when=the rows are told apart by their titles, and
    //   SwiftUI draws one of them twice; why_new=#96, found by the outside code review; seam=none; no_claim=the drawn rows
    func testTwoAccountsWithTheSameNameKeepARowEach() async {
        // Arrange
        let source = ControlledSource(ProviderSnapshot(
            cards: [card("a", "fake@example.invalid", subtitle: "Research"), card("b", "fake@example.invalid", subtitle: "Research")],
            problems: [:], connected: true))

        // Act
        let rows = await provider(ClaudeConsole.text, source).removals

        // Assert
        XCTAssertEqual(rows.map(\.id), ["a", "b"])
        XCTAssertEqual(Set(rows.map(\.row)).count, 2)
    }

    // Value: protects=no account goes without the owner's yes, and the question names the account; fails_when=Cancel or a
    //   missing question removes it; why_new=#96, the menu removed at once; seam=the confirmed closure; no_claim=the
    //   drawn alert
    func testAnAccountIsRemovedOnlyAfterTheOwnerConfirmed() async throws {
        // Arrange
        let source = ControlledSource(ProviderSnapshot(cards: [card("a", "fake-a@example.invalid")], problems: [:], connected: true))
        let model = await provider(ClaudeConsole.text, source)
        let removal = try XCTUnwrap(model.removals.first)
        var asked: [String] = []

        // Act
        let cancelled = AccountRemoval.run(removal, of: model, confirmed: { asked.append($0); return false })
        let callsAfterCancel = source.calls.filter { $0.hasPrefix("remove") }
        await AccountRemoval.run(removal, of: model, confirmed: { asked.append($0); return true })?.value

        // Assert
        XCTAssertNil(cancelled)
        XCTAssertEqual(callsAfterCancel, [])
        XCTAssertEqual(source.calls.filter { $0.hasPrefix("remove") }, ["remove:a"])
        XCTAssertEqual(asked, ["Remove fake-a@example.invalid", "Remove fake-a@example.invalid"])
    }

    // Value: protects=disconnecting CodeRabbit in the Settings window leaves the owner there; fails_when=the popover opens,
    //   takes the keyboard and starts a read; why_new=#96, Disconnect used to start in the popover; seam=onShowRequested;
    //   no_claim=the window order of macOS
    func testDisconnectingCodeRabbitDoesNotOpenThePopover() async {
        // Arrange
        let model = usageModel()
        var shows = 0
        model.onShowRequested = { shows += 1 }

        // Act
        await model.disconnect().value

        // Assert
        XCTAssertEqual(shows, 0)
        XCTAssertFalse(model.offersDisconnect)
    }
}
