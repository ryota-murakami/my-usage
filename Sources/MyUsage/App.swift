import AppKit
import Combine
import SwiftUI

/// Owns the status item and the real popover lifecycle used to measure a visit.
@MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var item: NSStatusItem!
    private let popover = NSPopover()
    private lazy var model = AppDelegate.makeModel()
    private lazy var hub = AppDelegate.makeHub()
    /// The look the owner chose in the Settings window, saved with the app's other preferences.
    private lazy var appearance = PopoverAppearance(defaults: AppDelegate.appearancePreferences())
    /// Gives the popover the owner's Light or Dark choice while the app runs.
    private var appearanceSink: AnyCancellable?
    /// Keeps the menu bar item's look in step with the sign-ins and the owner's choice, as ``MenuBarIcon`` decides.
    private var itemLookSink: AnyCancellable?
    /// The pictures of the chosen Menu Bar Icon, plain and with the dot of an ended sign-in, as ``MenuBarIcon`` draws
    /// them. Made again only when the owner picks another style, so that a change of look only swaps the image.
    private var icon = AppDelegate.icons(for: .gaugeTracks)
    private var terminationSignal: DispatchSourceSignal?
    /// The global monitor that closes the popover on a click outside MyUsage. It exists only while the popover
    /// is shown.
    private var outsideClickMonitor: Any?
    /// The Settings window, made at the first Settings… and kept.
    private var settings: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        // macOS draws no menu bar for this app, but the shortcuts in the menu work in its windows and the popover.
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        guard let button = item.button else { return }
        // The owner's pick of the setting Menu Bar Icon; Gauge Tracks until they pick another.
        icon = Self.icons(for: appearance.menuBarIcon)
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
        NSApp.mainMenu = MainMenu.make(delegate: self)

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
        let codeRabbitCLIRunner: CodeRabbitCLIRunner = installed ? CodeRabbitCLI() : DisabledCodeRabbitCLI()
        let codeRabbitCLI = ProviderModel(
            source: CodeRabbitCLISession(defaults: defaults, cli: codeRabbitCLIRunner, clock: { Date() }),
            text: CodeRabbitCLIUsage.text)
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
        let antigravitySource = AntigravityQuota(defaults: defaults, cli: antigravityCLI)
        if installed {
            // Run filesystem cleanup off the main actor: Antigravity recovery runs serialized on its actor so
            // UserDefaults never races; isolated Chrome pruning keeps a 60s grace window for launching windows.
            Task.detached(priority: .utility) {
                await antigravitySource.recoverInterruptedSignIns()
                IsolatedChromeSignIn.pruneStaleDirectories(maxAge: 60)
            }
        }
        let antigravity = ProviderModel(
            source: antigravitySource,
            text: AntigravityUsage.text)
        let vercel = ProviderModel(
            source: VercelSession(defaults: defaults, secrets: secrets,
                                  transport: URLSessionTransport(allowing: VercelUsage.rules)),
            text: VercelUsage.text)
        let openAIStorage: OpenAILocalStorageStore = installed
            ? ChromeLocalStorageReader()
            : EmptyOpenAILocalStorageStore()
        let openAI = ProviderModel(
            source: OpenAIAccounts(defaults: defaults, secrets: secrets, localStorage: openAIStorage,
                                   transport: URLSessionTransport(allowing: OpenAIUsage.rules)),
            text: OpenAIUsage.text)
        return ProviderHub(models: [codeRabbitCLI, console, muse, antigravity, vercel, openAI])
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
        // A dot, not AppKit's dimming of the item, which made it look disabled (owner, 2026-12-03). The images are
        // made again only when the owner picks another style, and swapped only when the look changes, because the
        // models announce every step of a read.
        if icon.style != appearance.menuBarIcon { icon = Self.icons(for: appearance.menuBarIcon) }
        let image = look.badged ? icon.badged : icon.plain
        if button.image !== image { button.image = image }
        button.toolTip = look.toolTip
    }

    /// Both pictures of one Menu Bar Icon style, made once per pick.
    ///
    /// - Parameter style: The owner's pick in the Settings window.
    /// - Returns: The style with its plain image and its image with the dot of an ended sign-in.
    private static func icons(for style: MenuBarIcon.Style) -> (style: MenuBarIcon.Style, plain: NSImage, badged: NSImage) {
        (style, MenuBarIcon.image(style, badged: false), MenuBarIcon.image(style, badged: true))
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showPopover() }
        return true
    }

    /// Opens the Settings window, or brings it back to the front. Called by Settings… in the … menu and by Command-Comma.
    @objc func showSettings(_ sender: Any?) {
        // The window would take the keyboard from the popover anyway; closing it first ends the visit cleanly.
        if popover.isShown { popover.performClose(nil) }
        let controller = settings ?? SettingsWindowController(model: model, hub: hub, appearance: appearance,
                                                              defaults: Self.appearancePreferences())
        settings = controller
        controller.show()
    }

    /// Shows macOS's standard About panel, which reads the icon, name, version and copyright from the app bundle.
    /// Called by About MyUsage in the … menu.
    @objc func showAbout(_ sender: Any?) {
        if popover.isShown { popover.performClose(nil) }
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(sender)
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
        if let window = popover.contentViewController?.view.window {
            window.makeKey()
            // Clear AppKit's automatic initial first responder so opening the popover neither draws a focus ring nor
            // routes bare arrow keys to the first focusable control.
            window.makeFirstResponder(nil)
        }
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
        CodeRabbitCLI.stopAll()
        if CodeRabbitSession.stores(forBundleIdentifier: Bundle.main.bundleIdentifier) == .installed {
            IsolatedChromeSignIn.pruneStaleDirectories(maxAge: 0)
        }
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
        popover.contentViewController?.view.window?.makeFirstResponder(nil)
        model.didShow()
        watchClicksOutside()
    }

    func popoverWillClose(_ notification: Notification) { model.willClose() }

    func popoverDidClose(_ notification: Notification) {
        stopWatchingClicksOutside()
        model.didClose()
        hub.didClose()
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

/// Decides how MyUsage's menu bar item looks: the icon the owner picked in the Settings window, with a dot while
/// a sign-in has ended, and a tooltip that names the sign-ins that ended.
///
/// It exists for issue #3: the owner sees without opening the popover that a sign-in needs them, and nothing is
/// posted as a notification. Up to 1.6.3 the item was a gauge that AppKit dimmed instead, and a dimmed item looks
/// disabled (owner, 2026-12-03); from 2026-12-03 to 2026-12-08 it was the `hare.fill` rabbit, then the gauge tracks of
/// the app icon, and since 2026-12-08 the owner picks one of ``Style``. `AppDelegate` asks it whenever the CodeRabbit
/// model, a further provider or the look changes, and only applies the answer.
enum MenuBarIcon {
    /// What the item shows.
    struct Look: Equatable {
        /// Whether the icon carries the dot of an ended sign-in.
        let badged: Bool
        /// The item's tooltip.
        let toolTip: String
    }

    /// The pictures the setting Menu Bar Icon offers, in its order.
    ///
    /// ``PopoverAppearance`` keeps the owner's pick; ``image(_:badged:)`` draws it. The first four echo the app icon
    /// (#04 Matcha Dew Bars); Rabbit is the item of 2026-12-03 to 2026-12-08.
    enum Style: String, CaseIterable, Identifiable, Sendable {
        /// Four faint tracks with solid levels, like the popover's gauges. The default.
        case gaugeTracks
        /// The five bars of the app icon at their own heights.
        case fiveBars
        /// The app icon's bars cut to three bold ones, keeping their valley.
        case threeBars
        /// Five Bars in the app icon's own colours. The only style the menu bar does not tint.
        case pastelColor
        /// The `hare.fill` SF Symbol.
        case rabbit

        var id: String { rawValue }

        /// The menu item's title.
        var title: String {
            switch self {
            case .gaugeTracks: return "Gauge Tracks"
            case .fiveBars: return "Five Bars"
            case .threeBars: return "Three Bars"
            case .pastelColor: return "Pastel Color"
            case .rabbit: return "Rabbit"
            }
        }

        /// Whether the image is a template the menu bar tints for its light or dark look and for a press.
        var isTemplate: Bool { self != .pastelColor }
    }

    /// The rounded bars of one style: their width and the space between them in points, the filled level of each
    /// from 0 to 1, whether each sits on a faint full-height track, and their colours when the menu bar does not
    /// tint them. Levels are a fixed picture, not live usage.
    private struct Bars {
        let width: CGFloat
        let gap: CGFloat
        let levels: [CGFloat]
        var tracks = false
        var colors: [NSColor]? = nil
    }

    /// The size of the bar styles in points: square, so that they fit the status item's square length.
    static let size = NSSize(width: 18, height: 18)
    /// Where every bar starts above the icon's bottom edge, and how tall a full bar is, in points.
    static let barBottom: CGFloat = 2.5
    static let barHeight: CGFloat = 13
    /// How strongly an empty track of Gauge Tracks is drawn, as a share of the menu bar's tint.
    static let trackOpacity: CGFloat = 0.3
    /// The SF Symbol of the Rabbit style.
    static let rabbitSymbol = "hare.fill"
    /// The dot's diameter, in points. With its clear ring it sits in the top-right corner of every style.
    static let dotDiameter: CGFloat = 5
    /// The clear ring between the dot and the picture, in points.
    static let dotGap: CGFloat = 1.25
    /// The size of the small pictures beside each choice of Menu Bar Icon, in points. One width for all, wide
    /// enough for the rabbit, so that the titles line up.
    static let menuPreviewSize = NSSize(width: 22, height: 16)

    /// The five heights of the app icon's bars: low, tall, the valley, tall, middle.
    private static let appIconLevels: [CGFloat] = [0.62, 1.0, 0.48, 1.0, 0.70]

    /// The bars a style draws, or `nil` for Rabbit, which draws its symbol.
    private static func bars(for style: Style) -> Bars? {
        switch style {
        case .gaugeTracks:
            return Bars(width: 3, gap: 1.2, levels: [0.6, 0.9, 0.45, 0.75], tracks: true)
        case .fiveBars:
            return Bars(width: 2.4, gap: 1, levels: appIconLevels)
        case .threeBars:
            return Bars(width: 3.6, gap: 2.2, levels: [1.0, 0.45, 0.72])
        case .pastelColor:
            let blue = NSColor(calibratedRed: 0.46, green: 0.61, blue: 0.91, alpha: 1)
            let sage = NSColor(calibratedRed: 0.43, green: 0.72, blue: 0.58, alpha: 1)
            let apricot = NSColor(calibratedRed: 0.97, green: 0.61, blue: 0.37, alpha: 1)
            return Bars(width: 2.4, gap: 1, levels: appIconLevels, colors: [blue, sage, apricot, sage, blue])
        case .rabbit:
            return nil
        }
    }

    /// The look of the item for what the models hold.
    ///
    /// A sign-in has ended while CodeRabbit is in ``UsageState/signInExpired``, and while a card of the Claude Console
    /// or of Muse has ``QuotaProblem/signInEnded``, which only the provider's button repairs. A sign-in that was never
    /// found, a Keychain that kept a sign-in back and every other problem leave the item as it is.
    ///
    /// - Parameters:
    ///   - codeRabbit: The CodeRabbit model's state.
    ///   - providers: Each further provider's name and what it has on record, in the popover's order.
    ///   - badgesWhenASignInEnds: The owner's choice in the Settings window. When it is off the item always looks the same.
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
                ended += endedCards.map { card in
                    let title = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    let subtitle = card.subtitle?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let label: String
                    if !subtitle.isEmpty {
                        label = title.isEmpty ? subtitle : "\(title) · \(subtitle)"
                    } else {
                        label = title
                    }
                    return label.isEmpty ? name : "\(name) (\(label))"
                }
            } else if !endedCards.isEmpty {
                ended.append(name)
            }
        }
        guard !ended.isEmpty else { return plain }
        return Look(badged: true, toolTip: "MyUsage\nSign-in ended: \(list(ended))")
    }

    /// The picture of one style, plain or with the dot of an ended sign-in.
    ///
    /// The bar styles are 18 × 18 points; Rabbit keeps the SF Symbol's own size, as it had before. The dot is knocked
    /// out of the top-right corner with a clear ring around it, as SF Symbols draw their badges. Every style but Pastel
    /// Color is a one-colour template the menu bar tints; Pastel Color keeps its colours and draws its dot in the label
    /// colour of the appearance it is drawn in, so the dot reads on a light and a dark menu bar alike. `AppDelegate`
    /// makes both images of the chosen style, again only when the owner picks another.
    ///
    /// - Parameters:
    ///   - style: The owner's pick of Menu Bar Icon. A Mac without the rabbit's symbol gets Gauge Tracks.
    ///   - badged: Whether to draw the dot of an ended sign-in.
    /// - Returns: The image the status item shows.
    static func image(_ style: Style = .gaugeTracks, badged: Bool) -> NSImage {
        let symbolSize = style == .rabbit
            ? NSImage(systemSymbolName: rabbitSymbol, accessibilityDescription: nil)?.size : nil
        // Without the symbol, which macOS 14 and later all have, the rabbit falls back to the default.
        let style: Style = style == .rabbit && symbolSize == nil ? .gaugeTracks : style
        let canvas = symbolSize ?? size
        // Drawn whenever the menu bar draws the item, at the scale of its screen.
        let image = NSImage(size: canvas, flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let scale = rect.height / canvas.height
            // A layer of its own, so that the dot's clear ring cuts only the picture.
            context.beginTransparencyLayer(auxiliaryInfo: nil)
            if let bars = bars(for: style) {
                drawBars(bars, in: rect, scale: scale, context: context)
            } else if let symbol = NSImage(systemSymbolName: rabbitSymbol, accessibilityDescription: nil) {
                symbol.draw(in: rect)
            }
            // The plain picture is complete; the badged one gets its dot in the top-right corner.
            if badged {
                let diameter = dotDiameter * scale
                let dot = CGRect(x: rect.maxX - diameter, y: rect.maxY - diameter, width: diameter, height: diameter)
                context.setBlendMode(.clear)
                context.fillEllipse(in: dot.insetBy(dx: -dotGap * scale, dy: -dotGap * scale))
                context.setBlendMode(.normal)
                // A template's tint comes from the menu bar; colours of their own need a dot that follows the look.
                context.setFillColor(style.isTemplate ? NSColor.black.cgColor : NSColor.labelColor.cgColor)
                context.fillEllipse(in: dot)
            }
            context.endTransparencyLayer()
            return true
        }
        image.isTemplate = style.isTemplate
        image.accessibilityDescription = "MyUsage"
        return image
    }

    /// The small picture beside a style in the Settings window's Menu Bar Icon: the plain image scaled to the preview's
    /// height, keeping its proportions, centred on one canvas of ``menuPreviewSize`` for every style.
    static func menuPreview(_ style: Style) -> NSImage {
        let picture = image(style, badged: false)
        let width = picture.size.width * menuPreviewSize.height / picture.size.height
        let preview = NSImage(size: menuPreviewSize, flipped: false) { rect in
            picture.draw(in: NSRect(x: rect.midX - width / 2, y: rect.minY, width: width, height: rect.height))
            return true
        }
        preview.isTemplate = style.isTemplate
        return preview
    }

    /// Draws a style's bars, each a vertical capsule centred in `rect` as a row, from ``barBottom`` up to its level.
    ///
    /// - Parameters:
    ///   - bars: The style's bars.
    ///   - rect: The image's bounds.
    ///   - scale: Points of `rect` per point of the 18 × 18 design.
    ///   - context: The image's drawing context.
    private static func drawBars(_ bars: Bars, in rect: NSRect, scale: CGFloat, context: CGContext) {
        let count = CGFloat(bars.levels.count)
        let total = count * bars.width + (count - 1) * bars.gap
        let left = rect.minX + (rect.width - total * scale) / 2
        let width = bars.width * scale
        let bottom = rect.minY + barBottom * scale
        let full = barHeight * scale
        /// A vertical capsule of the bar width, from the bars' bottom up to `height`.
        func capsule(x: CGFloat, height: CGFloat) -> CGPath {
            CGPath(roundedRect: CGRect(x: x, y: bottom, width: width, height: max(width, height)),
                   cornerWidth: width / 2, cornerHeight: width / 2, transform: nil)
        }
        for (index, level) in bars.levels.enumerated() {
            let x = left + CGFloat(index) * (bars.width + bars.gap) * scale
            let color = bars.colors?[index] ?? .black
            // Gauge Tracks draws the empty track faint under the filled level.
            if bars.tracks {
                context.setFillColor(color.withAlphaComponent(trackOpacity).cgColor)
                context.addPath(capsule(x: x, height: full))
                context.fillPath()
            }
            context.setFillColor(color.cgColor)
            context.addPath(capsule(x: x, height: full * level))
            context.fillPath()
        }
    }

    /// Joins names as an English sentence does: "A", "A and B", "A, B and C".
    private static func list(_ names: [String]) -> String {
        guard let last = names.last, names.count > 1 else { return names.first ?? "" }
        return names.dropLast().joined(separator: ", ") + " and " + last
    }
}

/// The questions MyUsage asks before it renews or forgets a sign-in, as macOS alerts.
///
/// They are AppKit alerts because a SwiftUI alert would be presented on the transient popover, which closes when
/// another window takes the focus. ``PopoverView``'s … menu asks on the main actor's next turn, once the menu has closed;
/// the Accounts pane of the Settings window asks at the press. The models act only when the owner confirmed.
@MainActor enum OwnerQuestions {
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

    /// Asks before one of the Accounts pane's Remove… and Disconnect… buttons forgets a connection.
    ///
    /// - Parameter title: What the removal is called, such as `Remove fake-account@example.invalid`.
    /// - Returns: Whether the owner chose the confirming button, which has the title's first word.
    static func confirmsRemoval(_ title: String) -> Bool {
        ask("\(title)?",
            text: "MyUsage forgets this connection and its last reading. To connect again, use the section’s button in the popover.",
            confirm: String(title.prefix { $0 != " " }), destructive: true)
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
