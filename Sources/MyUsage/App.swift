import AppKit
import Combine
import SwiftUI

/// Owns the status item and the real popover lifecycle used to measure a visit.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private lazy var model = AppDelegate.makeModel()
    private lazy var hub = AppDelegate.makeHub()
    /// The look the owner chose in the … menu, saved with the app's other preferences.
    private lazy var appearance = PopoverAppearance(defaults: AppDelegate.appearancePreferences())
    /// Gives the popover the owner's Light or Dark choice while the app runs.
    private var appearanceSink: AnyCancellable?
    /// Keeps the menu bar item's look in step with the sign-ins and the owner's choice, as ``MenuBarIcon`` decides.
    private var itemLookSink: AnyCancellable?
    /// The gauge tracks in the menu bar, plain and with the dot of an ended sign-in, as ``MenuBarIcon`` draws them.
    /// Made once, so that a change of look only swaps the image.
    private let icon = (plain: MenuBarIcon.image(badged: false), badged: MenuBarIcon.image(badged: true))
    private var terminationSignal: DispatchSourceSignal?
    /// The global monitor that closes the popover on a click outside MyUsage. It exists only while the popover
    /// is shown.
    private var outsideClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else { return }
        // The gauge tracks of the app icon (#04 Matcha Dew Bars), which the owner chose on 2026-12-08.
        button.image = icon.plain
        button.toolTip = "MyUsage"
        button.setAccessibilityLabel("MyUsage")
        button.action = #selector(togglePopover)
        button.target = self
        popover.contentViewController = Self.popoverContent(model: model, hub: hub, appearance: appearance)
        popover.behavior = .transient
        popover.delegate = self
        // Light or Dark as the owner chose, or as macOS is set; the popover's frame follows along with its content.
        appearanceSink = appearance.$scheme.sink { [weak self] scheme in self?.popover.appearance = scheme.appearance }

        // The macOS Keychain prompt takes focus and closes the transient popover. The model asks for it back
        // when the read that Use Chrome Sign-In started has finished.
        model.onShowRequested = { [weak self] in self?.showPopover() }
        hub.onShowRequested = { [weak self] in self?.showPopover() }
        quitOnTerminationSignal()
        model.activate()
        hub.activate()
        showEndedSignInsOnTheItem()

        // Only an explicit interactive launch brings the popover forward. Login launches remain quiet.
        if ProcessInfo.processInfo.arguments.contains("--show") { showPopoverOnceTheItemIsPlaced() }
    }

    /// The popover's content: ``PopoverView`` in a hosting controller that sizes the popover by SwiftUI's preferred
    /// content size.
    ///
    /// ``applicationDidFinishLaunching(_:)`` hands it to the real popover, and the size tests measure through it, so
    /// that they read the size the popover is given and not only a drawing off screen (issue #16).
    static func popoverContent(model: UsageModel, hub: ProviderHub,
                               appearance: PopoverAppearance) -> NSHostingController<PopoverView> {
        let content = NSHostingController(rootView: PopoverView(model: model, hub: hub, appearance: appearance))
        content.sizingOptions = [.preferredContentSize]
        return content
    }

    /// Builds the model for the stores this process may use (session rule 2).
    ///
    /// The installed app and `swift run` share this entry point, so the main bundle's identifier decides. Only the
    /// installed bundle reads Chrome's cookie store and the login keychain and uses the app's own preferences.
    /// Any other run keeps its session in memory, uses separate preferences and cache files, and says so on
    /// standard error with `DEV_STORES`.
    private static func makeModel() -> UsageModel {
        let support = URL.applicationSupportDirectory
        let home = FileManager.default.homeDirectoryForCurrentUser
        let identifier = CodeRabbitSession.installedBundleIdentifier
        switch CodeRabbitSession.stores(forBundleIdentifier: Bundle.main.bundleIdentifier) {
        case .installed:
            // What the WebKit session of 1.1.1's App Window source left on disk.
            let legacy = [
                home.appending(path: "Library/WebKit/\(identifier)"),
                home.appending(path: "Library/HTTPStorages/\(identifier)"),
                home.appending(path: "Library/HTTPStorages/\(identifier).binarycookies"),
                home.appending(path: "Library/Caches/\(identifier)/WebKit")
            ]
            return UsageModel(session: CodeRabbitSession.make(.installed, defaults: .standard), defaults: .standard,
                              cacheFailureDirectory: support.appending(path: "\(identifier)/FailedCacheWrites"),
                              legacyFiles: legacy)
        case .development:
            let message = "DEV_STORES: this is not the installed MyUsage.app, so Chrome's cookie store and the "
                + "Keychain are not read. The session is kept in memory and preferences are separate.\n"
            FileHandle.standardError.write(Data(message.utf8))
            // A separate instance, never `.standard`, also keeps the cache's grant apart from the installed app's.
            let defaults = UserDefaults(suiteName: "\(identifier).dev") ?? UserDefaults()
            return UsageModel(session: CodeRabbitSession.make(.development, defaults: defaults), defaults: defaults,
                              cacheFailureDirectory: support.appending(path: "\(identifier).dev/FailedCacheWrites"))
        }
    }

    /// The preferences the popover's look is saved in: the app's own for the installed app, the separate
    /// development suite for any other run, as ``makeHub()`` chooses for the providers.
    private static func appearancePreferences() -> UserDefaults {
        let identifier = CodeRabbitSession.installedBundleIdentifier
        let installed = CodeRabbitSession.stores(forBundleIdentifier: Bundle.main.bundleIdentifier) == .installed
        return installed ? .standard : (UserDefaults(suiteName: "\(identifier).dev") ?? UserDefaults())
    }

    /// Builds the further providers for the stores this process may use.
    ///
    /// The same rule as for CodeRabbit decides: only the installed bundle gets Chrome's cookie store and the
    /// login keychain. Any other run gets a store that holds no sign-in and keeps secrets in memory.
    private static func makeHub() -> ProviderHub {
        let identifier = CodeRabbitSession.installedBundleIdentifier
        let installed = CodeRabbitSession.stores(forBundleIdentifier: Bundle.main.bundleIdentifier) == .installed
        // A separate preferences suite keeps a development run's accounts apart from the installed app's.
        let defaults = installed ? UserDefaults.standard : (UserDefaults(suiteName: "\(identifier).dev") ?? UserDefaults())
        let secrets: SecretStore = installed ? KeychainSecretStore() : MemorySecretStore()
        let cookies: SiteCookieStore = installed ? ChromeSiteCookieStore() : EmptySiteCookieStore()
        let console = ProviderModel(
            source: ClaudeConsoleAccounts(defaults: defaults, secrets: secrets, cookies: cookies,
                                          transport: URLSessionTransport(allowing: ClaudeConsole.rules)),
            text: ClaudeConsole.text)
        let muse = ProviderModel(
            source: MuseSession(defaults: defaults, secrets: secrets, cookies: cookies,
                                transport: URLSessionTransport(allowing: MuseUsage.rules)),
            text: MuseUsage.text)
        // Antigravity runs Google's official agy CLI inside an isolated profile folder under Application Support;
        // a development run disables it so `swift run` never invokes agy or touches installed profiles.
        let antigravityCLI: AntigravityCLIRunner = installed ? AntigravityCLI() : DisabledAntigravityCLI()
        if installed {
            // Run filesystem cleanup off the main actor so startup stays responsive even on slow volumes.
            Task.detached(priority: .utility) {
                AntigravityQuota.recoverInterruptedSignIns(defaults: defaults, cli: antigravityCLI)
            }
        }
        let antigravity = ProviderModel(
            source: AntigravityQuota(defaults: defaults, cli: antigravityCLI),
            text: AntigravityUsage.text)
        let vercel = ProviderModel(
            source: VercelSession(defaults: defaults, secrets: secrets,
                                  transport: URLSessionTransport(allowing: VercelUsage.rules)),
            text: VercelUsage.text)
        return ProviderHub(models: [console, muse, antigravity, vercel])
    }

    /// Quits the normal way on SIGTERM, which `pkill -x MyUsage` sends before a new build takes the app's place.
    ///
    /// Without a handler the process ends at once and `applicationWillTerminate` never runs, so the rate last seen
    /// would not be saved.
    private func quitOnTerminationSignal() {
        // The default action has to be off for the dispatch source to receive the signal.
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { NSApp.terminate(nil) }
        source.resume()
        terminationSignal = source
    }

    /// Puts a dot on the menu bar icon while a sign-in has ended and names which in its tooltip, as ``MenuBarIcon`` decides
    /// (issue #3). Called once by ``applicationDidFinishLaunching(_:)``.
    ///
    /// The models announce a change before they make it, so the look is decided on the next turn of the main queue,
    /// once the change is in place.
    private func showEndedSignInsOnTheItem() {
        applyItemLook()
        itemLookSink = Publishers.Merge3(model.objectWillChange, hub.objectWillChange, appearance.objectWillChange)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applyItemLook() }
    }

    /// Gives the menu bar item the look ``MenuBarIcon`` decides for what the models hold now.
    private func applyItemLook() {
        guard let button = item?.button else { return }
        let providers = hub.models.map { provider in
            (name: provider.text.name,
             snapshot: ProviderSnapshot(cards: provider.cards, problems: provider.problems, connected: provider.connected),
             wholeProvider: provider.text.removesWholeProvider)
        }
        let look = MenuBarIcon.look(codeRabbit: model.state, sections: providers,
                                    badgesWhenASignInEnds: appearance.badgesIcon)
        // A dot, not AppKit's dimming of the item, which made it look disabled (owner, 2026-12-03). The image is
        // swapped only when the look changes, because the models announce every step of a read.
        let image = look.badged ? icon.badged : icon.plain
        if button.image !== image { button.image = image }
        button.toolTip = look.toolTip
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showPopover() }
        return true
    }

    @objc private func togglePopover() {
        if popover.isShown { popover.performClose(nil) }
        else { showPopover() }
    }

    private func showPopover() {
        guard let button = item?.button, !popover.isShown else { return }
        // The sections scroll once the popover would not fit on the screen it opens on.
        hub.visibleHeight = (button.window?.screen ?? NSScreen.main)?.visibleFrame.height
        model.willOpen()
        hub.willOpen()
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    /// Shows the popover of a launch with `--show` once the menu bar has placed the item.
    ///
    /// Right after launch macOS 27 reports the item below the screen and slides it into the menu bar a few hundred
    /// milliseconds later. A popover shown in between hangs from a place off the screen and does not appear (issue
    /// #31). Called by ``applicationDidFinishLaunching(_:)`` when the app was opened with `--args --show`, as after
    /// an install. After three seconds it shows the popover anyway, for a menu bar that is hidden.
    ///
    /// - Parameter deadline: When to stop waiting for the item.
    private func showPopoverOnceTheItemIsPlaced(deadline: Date = Date().addingTimeInterval(3)) {
        let menuBars = NSScreen.screens.map(StatusItemPlacement.menuBar(of:))
        let placed = itemFrameOnScreen.map { StatusItemPlacement.isInMenuBar($0, menuBars: menuBars) } ?? false
        // Placed, or waited long enough: show it now. Otherwise look again in 50 ms.
        if placed || Date() >= deadline {
            showPopover()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            self?.showPopoverOnceTheItemIsPlaced(deadline: deadline)
        }
    }

    /// AppKit can terminate from Quit, logout or a SIGTERM before closing the transient popover.
    func applicationWillTerminate(_ notification: Notification) {
        AntigravityCLI.stopAll()
        model.willClose()
        model.didClose()
    }

    /// Closes the popover when MyUsage stops being the active app.
    ///
    /// The transient behavior usually does this, but on macOS 27 it once missed: the owner clicked into Codex, Aqua
    /// Voice took the keyboard focus 115 ms later, and the popover stayed on screen while MyUsage was no longer
    /// active. AppKit calls this whenever another app comes forward.
    func applicationDidResignActive(_ notification: Notification) {
        if popover.isShown { popover.performClose(nil) }
    }

    func popoverDidShow(_ notification: Notification) {
        model.didShow()
        watchClicksOutside()
    }

    func popoverWillClose(_ notification: Notification) { model.willClose() }

    func popoverDidClose(_ notification: Notification) {
        stopWatchingClicksOutside()
        model.didClose()
    }

    /// Starts closing the popover on any click outside MyUsage. Called by ``popoverDidShow(_:)``.
    ///
    /// A popover that outlived the moment MyUsage stopped being active is not closed by the transient behavior any
    /// more, whatever the owner clicks. Clicks into other apps and into the menu bar still reach a global monitor,
    /// so this closes it. A click on MyUsage's own menu bar item is left to the item, which toggles the popover.
    private func watchClicksOutside() {
        guard outsideClickMonitor == nil else { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            let location = NSEvent.mouseLocation
            Task { @MainActor [weak self] in
                guard let self, self.popover.isShown,
                      PopoverDismissal.closes(clickAt: location, itemFrame: self.itemFrameOnScreen) else { return }
                self.popover.performClose(nil)
            }
        }
    }

    /// Removes the monitor of ``watchClicksOutside()``. Called by ``popoverDidClose(_:)``.
    private func stopWatchingClicksOutside() {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        outsideClickMonitor = nil
    }

    /// The menu bar item's frame in screen coordinates, or `nil` while the item has no window.
    private var itemFrameOnScreen: NSRect? {
        guard let button = item?.button, let window = button.window else { return nil }
        return window.convertToScreen(button.convert(button.bounds, to: nil))
    }
}

/// Tells whether the menu bar has placed MyUsage's item, from the item's frame in screen coordinates.
///
/// It exists for the launch with `--show`: the popover may only be shown once the item is in the menu bar (issue
/// #31). Used by `AppDelegate`'s `showPopoverOnceTheItemIsPlaced`.
enum StatusItemPlacement {
    /// The menu bar band of a screen: the strip above its visible frame, empty when the menu bar is hidden.
    ///
    /// - Parameter screen: A screen of the Mac.
    /// - Returns: The band in screen coordinates.
    @MainActor static func menuBar(of screen: NSScreen) -> NSRect {
        menuBar(frame: screen.frame, visibleFrame: screen.visibleFrame)
    }

    /// The menu bar band of a screen given by its frame and its visible frame.
    ///
    /// - Parameters:
    ///   - frame: The screen's frame.
    ///   - visibleFrame: The part of the screen not covered by the menu bar and the Dock.
    /// - Returns: The strip between the top of the visible frame and the top of the screen.
    static func menuBar(frame: NSRect, visibleFrame: NSRect) -> NSRect {
        NSRect(x: frame.minX, y: visibleFrame.maxY, width: frame.width, height: max(0, frame.maxY - visibleFrame.maxY))
    }

    /// Whether the item lies wholly inside one of the menu bar bands.
    ///
    /// - Parameters:
    ///   - item: The item's frame in screen coordinates.
    ///   - menuBars: The menu bar band of each screen.
    /// - Returns: `false` for the frame below the screen that macOS reports right after launch, and for the frame
    ///   the item passes through while it slides into the menu bar.
    static func isInMenuBar(_ item: NSRect, menuBars: [NSRect]) -> Bool {
        guard item.width > 0, item.height > 0 else { return false }
        // Half a point of slack for frames that end on a fraction of a point.
        return menuBars.contains { $0.height > 0 && $0.insetBy(dx: 0, dy: -0.5).contains(item) }
    }
}

/// Decides whether a click outside MyUsage closes the popover.
///
/// The global monitor of `AppDelegate` can also see a click on MyUsage's own menu bar item. Closing the popover
/// there would race the item's own toggle, which would then open it again, so that click is left to the item.
enum PopoverDismissal {
    /// Whether a click at a screen location closes the popover.
    ///
    /// - Parameters:
    ///   - location: Where the click landed, in screen coordinates.
    ///   - itemFrame: MyUsage's menu bar item in screen coordinates, or `nil` when it is not known.
    /// - Returns: `false` for a click on the item, which toggles the popover itself, and `true` for any other click.
    static func closes(clickAt location: NSPoint, itemFrame: NSRect?) -> Bool {
        guard let itemFrame else { return true }
        // A two-point margin keeps a click on the item's edge with the item.
        return !itemFrame.insetBy(dx: -2, dy: -2).contains(location)
    }
}

/// Decides how MyUsage's menu bar item looks: the gauge tracks of the app icon, with a dot while a sign-in has ended,
/// and a tooltip that names the sign-ins that ended.
///
/// It exists for issue #3: the owner sees without opening the popover that a sign-in needs them, and nothing is
/// posted as a notification. Up to 1.6.3 the item was a gauge that AppKit dimmed instead, and a dimmed item looks
/// disabled (owner, 2026-12-03); from 2026-12-03 to 2026-12-08 it was the `hare.fill` rabbit. `AppDelegate` asks it
/// whenever the CodeRabbit model, a further provider or the … menu's Badge Icon When a Sign-In Ends changes, and only
/// applies the answer.
enum MenuBarIcon {
    /// What the item shows.
    struct Look: Equatable {
        /// Whether the icon carries the dot of an ended sign-in.
        let badged: Bool
        /// The item's tooltip.
        let toolTip: String
    }

    /// The icon's size in points: square, so that it fits the status item's square length.
    static let size = NSSize(width: 18, height: 18)
    /// The filled level of each track, from 0 to 1, left to right. Fixed, not live usage: the rhythm of the app
    /// icon's bars (#04 Matcha Dew Bars), with the low third track as its valley.
    static let levels: [CGFloat] = [0.6, 0.9, 0.45, 0.75]
    /// The width of one track, in points.
    static let trackWidth: CGFloat = 3
    /// The space between two tracks, in points.
    static let trackGap: CGFloat = 1.2
    /// Where the tracks start above the icon's bottom edge, and how tall they are, in points.
    static let trackBottom: CGFloat = 2.5
    static let trackHeight: CGFloat = 13
    /// How strongly an empty track is drawn, as a share of the menu bar's tint. The filled level is drawn solid.
    static let trackOpacity: CGFloat = 0.3
    /// The dot's diameter, in points. With its clear ring it sits in the top-right corner over the last track's top.
    static let dotDiameter: CGFloat = 5
    /// The clear ring between the dot and the tracks, in points.
    static let dotGap: CGFloat = 1.25

    /// The look of the item for what the models hold.
    ///
    /// A sign-in has ended while CodeRabbit is in ``UsageState/signInExpired``, and while a card of the Claude Console
    /// or of Muse has ``QuotaProblem/signInEnded``, which only the provider's button repairs. A sign-in that was never
    /// found, a Keychain that kept a sign-in back and every other problem leave the item as it is.
    ///
    /// - Parameters:
    ///   - codeRabbit: The CodeRabbit model's state.
    ///   - providers: Each further provider's name and what it has on record, in the popover's order.
    ///   - badgesWhenASignInEnds: The owner's choice in the … menu. When it is off the item always looks the same.
    /// - Returns: The plain icon with the tooltip "MyUsage" when no sign-in ended or the choice is off. Otherwise the
    ///   icon with its dot, with a second tooltip line such as "Sign-in ended: CodeRabbit and Muse"; a provider with
    ///   several cards names each account whose sign-in ended by its card's title.
    static func look(codeRabbit: UsageState, providers: [(name: String, snapshot: ProviderSnapshot)],
                     badgesWhenASignInEnds: Bool) -> Look {
        look(codeRabbit: codeRabbit,
             sections: providers.map { (name: $0.name, snapshot: $0.snapshot, wholeProvider: false) },
             badgesWhenASignInEnds: badgesWhenASignInEnds)
    }

    static func look(codeRabbit: UsageState,
                     sections: [(name: String, snapshot: ProviderSnapshot, wholeProvider: Bool)],
                     badgesWhenASignInEnds: Bool) -> Look {
        let plain = Look(badged: false, toolTip: "MyUsage")
        guard badgesWhenASignInEnds else { return plain }
        var ended = codeRabbit == .signInExpired ? ["CodeRabbit"] : []
        for (name, snapshot, wholeProvider) in sections {
            let endedCards = snapshot.cards.filter { snapshot.problems[$0.id] == .signInEnded }
            // Whole-provider sections (such as Antigravity model groups) name the service once rather than per card.
            if !wholeProvider, snapshot.cards.count > 1 {
                ended += endedCards.map { "\(name) (\($0.title))" }
            } else if !endedCards.isEmpty {
                ended.append(name)
            }
        }
        guard !ended.isEmpty else { return plain }
        return Look(badged: true, toolTip: "MyUsage\nSign-in ended: \(list(ended))")
    }

    /// The gauge tracks as a template image, which the menu bar tints for its light or dark look and for a press.
    ///
    /// Four rounded tracks, each drawn faint at ``trackOpacity`` and filled solid up to its entry in ``levels``, as the
    /// popover's gauges are. `AppDelegate` makes both images once, at launch. The dot is knocked out of the top-right
    /// corner with a clear ring around it, as SF Symbols draw their badges, so that the image stays one colour the
    /// menu bar can tint.
    ///
    /// - Parameter badged: Whether to draw the dot of an ended sign-in.
    /// - Returns: An 18 × 18 point template image.
    static func image(badged: Bool) -> NSImage {
        // Drawn whenever the menu bar draws the item, at the scale of its screen.
        let image = NSImage(size: size, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let scale = rect.width / Self.size.width
            let total = CGFloat(Self.levels.count) * Self.trackWidth + CGFloat(Self.levels.count - 1) * Self.trackGap
            let left = rect.minX + (rect.width - total * scale) / 2
            let width = Self.trackWidth * scale
            let bottom = rect.minY + Self.trackBottom * scale
            let full = Self.trackHeight * scale
            /// A vertical capsule of the track width, from the tracks' bottom up to `height`.
            func capsule(x: CGFloat, height: CGFloat) -> CGPath {
                CGPath(roundedRect: CGRect(x: x, y: bottom, width: width, height: max(width, height)),
                       cornerWidth: width / 2, cornerHeight: width / 2, transform: nil)
            }
            // A layer of its own, so that the dot's clear ring cuts only the tracks.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            for (index, level) in Self.levels.enumerated() {
                let x = left + CGFloat(index) * (Self.trackWidth + Self.trackGap) * scale
                // The empty track, faint, then its filled level, solid.
                context.setFillColor(NSColor.black.withAlphaComponent(Self.trackOpacity).cgColor)
                context.addPath(capsule(x: x, height: full))
                context.fillPath()
                context.setFillColor(NSColor.black.cgColor)
                context.addPath(capsule(x: x, height: full * level))
                context.fillPath()
            }
            // The plain icon is complete; the badged one gets its dot in the top-right corner.
            if badged {
                let diameter = Self.dotDiameter * scale
                let dot = CGRect(x: rect.maxX - diameter, y: rect.maxY - diameter, width: diameter, height: diameter)
                context.setBlendMode(.clear)
                context.fillEllipse(in: dot.insetBy(dx: -Self.dotGap * scale, dy: -Self.dotGap * scale))
                context.setBlendMode(.normal)
                context.setFillColor(NSColor.black.cgColor)
                context.fillEllipse(in: dot)
            }
            context.endTransparencyLayer()
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = "MyUsage"
        return image
    }

    /// Joins names as an English sentence does: "A", "A and B", "A, B and C".
    private static func list(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }
}

/// The questions the … menu's CodeRabbit items ask before they act, as macOS alerts.
///
/// They are AppKit alerts because a SwiftUI alert would be presented on the transient popover, which closes when
/// another window takes the focus. ``PopoverView``'s menu asks them on the main actor's next turn, once the menu has
/// closed, and calls ``UsageModel`` only when the owner confirmed.
@MainActor enum CodeRabbitQuestions {
    /// Asks before Renew Sign-In… opens CodeRabbit in Chrome.
    ///
    /// - Returns: Whether the owner chose Open CodeRabbit.
    static func confirmsRenewal() -> Bool {
        ask("Renew your CodeRabbit sign-in?",
            text: "MyUsage opens CodeRabbit in Google Chrome. Sign out there, then sign in again. MyUsage picks up the new sign-in, and its 72 hours start then.",
            confirm: "Open CodeRabbit")
    }

    /// Asks before Disconnect CodeRabbit… forgets MyUsage's copy of the sign-in.
    ///
    /// - Returns: Whether the owner chose Disconnect.
    static func confirmsDisconnect() -> Bool {
        ask("Disconnect CodeRabbit?",
            text: "MyUsage forgets its copy of your CodeRabbit sign-in, the account it shows and its last reading. CodeRabbit stays signed in, in Chrome too. To connect again, press Use Chrome Sign-In.",
            confirm: "Disconnect", destructive: true)
    }

    /// Shows one alert with a confirming button and Cancel, in front of other apps.
    private static func ask(_ title: String, text: String, confirm: String, destructive: Bool = false) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: confirm).hasDestructiveAction = destructive
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn
    }
}

@main enum MyUsageApp {
    @MainActor static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
