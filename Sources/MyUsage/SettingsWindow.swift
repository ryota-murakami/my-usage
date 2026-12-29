import AppKit
import SwiftUI

/// The panes of the Settings window, in the order of its toolbar.
///
/// The raw value is what the preference of the pane shown last holds.
enum SettingsPane: String, CaseIterable, Sendable {
    /// Launch at Login and the menu bar item.
    case general
    /// How the popover looks.
    case appearance
    /// The connections MyUsage holds, to renew or to forget them.
    case accounts

    /// The preference key of the pane shown last.
    static let key = "settings-pane-v1"

    /// The toolbar button's title, and the window's while the pane is shown.
    var title: String {
        switch self {
        case .general: return "General"
        case .appearance: return "Appearance"
        case .accounts: return "Accounts"
        }
    }

    /// The SF Symbol of the toolbar button.
    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .appearance: return "paintpalette"
        case .accounts: return "person.crop.circle"
        }
    }

    /// The pane the window opens on.
    ///
    /// - Returns: The pane shown last, or General for a new installation and for a name this version does not know.
    static func last(in defaults: UserDefaults?) -> SettingsPane {
        defaults?.string(forKey: key).flatMap(SettingsPane.init(rawValue:)) ?? .general
    }
}

/// The Settings window: one toolbar button per ``SettingsPane``, each pane as large as what it shows.
///
/// It exists because the popover's … menu had grown to every setting and one more line per account (issue #96).
/// `AppDelegate` creates it at the first Settings… and keeps it, so there is only ever one. It owns no setting: the
/// panes change the models and the look the popover already uses.
@MainActor final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    /// The preference key of the window's top left corner. The panes differ in height, so the bottom would not do.
    static let placeKey = "settings-place-v1"

    private let model: UsageModel
    private let tabs: SettingsTabs
    private let defaults: UserDefaults?

    /// - Parameters:
    ///   - model: The CodeRabbit model, which also holds Launch at Login.
    ///   - hub: The further providers.
    ///   - appearance: The popover's look.
    ///   - defaults: Where the pane shown last and the window's place are saved; `nil` saves neither.
    init(model: UsageModel, hub: ProviderHub, appearance: PopoverAppearance, defaults: UserDefaults?) {
        self.model = model
        self.defaults = defaults
        tabs = SettingsTabs(defaults: defaults)
        for pane in SettingsPane.allCases {
            let content: AnyView
            switch pane {
            case .general: content = AnyView(GeneralSettings(model: model, appearance: appearance))
            case .appearance: content = AnyView(AppearanceSettings(appearance: appearance))
            case .accounts: content = AnyView(AccountsSettings(model: model, hub: hub))
            }
            let hosting = NSHostingController(rootView: content.frame(width: 480))
            hosting.sizingOptions = [.preferredContentSize]
            hosting.title = pane.title
            let item = NSTabViewItem(viewController: hosting)
            item.identifier = pane.rawValue
            item.label = pane.title
            item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: nil)
            tabs.addTabViewItem(item)
        }
        // The pane shown last is chosen before the window exists, so that it opens at that pane's size.
        tabs.show(SettingsPane.last(in: defaults))
        let window = NSWindow(contentViewController: tabs)
        // No minimize and no zoom: the window is one shortcut away and always as large as its pane.
        window.styleMask = [.titled, .closable]
        window.toolbarStyle = .preference
        window.isReleasedWhenClosed = false
        window.collectionBehavior.insert(.moveToActiveSpace)
        super.init(window: window)
        place(window, on: NSScreen.screens.map(\.visibleFrame))
        // Only a move from here on is the owner's.
        window.delegate = self
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("The window is built in code") }

    /// Brings the window to the front of the Space the owner is in. Called by Settings… and Command-Comma.
    func show() {
        NSApp.activate(ignoringOtherApps: true)
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
    }

    /// Puts the window where the owner left it, or in the middle of the screen the first time and when that place is on
    /// no screen any more.
    ///
    /// Not AppKit's own `setFrameAutosaveName`: that writes to the process's preferences, and a development run and the
    /// tests have to stay out of them.
    func place(_ window: NSWindow, on screens: [NSRect]) {
        guard let saved = defaults?.string(forKey: Self.placeKey).map(NSPointFromString),
              // A point just inside the title bar has to be on a screen, or the window could not be dragged back.
              screens.contains(where: { $0.contains(NSPoint(x: saved.x + 20, y: saved.y - 10)) }) else {
            window.center()
            return
        }
        window.setFrameTopLeftPoint(saved)
    }

    func windowDidMove(_ notification: Notification) {
        guard let frame = window?.frame else { return }
        defaults?.set(NSStringFromPoint(NSPoint(x: frame.minX, y: frame.maxY)), forKey: Self.placeKey)
    }

    /// Launch at Login is approved in System Settings, so its state is read again when the owner comes back.
    func windowDidBecomeKey(_ notification: Notification) { model.updateLoginState() }
}

/// The toolbar tabs of ``SettingsWindowController``. A class of its own, because only a subclass hears which pane the
/// owner chose.
@MainActor final class SettingsTabs: NSTabViewController {
    private let defaults: UserDefaults?

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        super.init(nibName: nil, bundle: nil)
        tabStyle = .toolbar
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError("The tabs are built in code") }

    /// Switches to a pane, as a press of its toolbar button does.
    func show(_ pane: SettingsPane) {
        guard let index = SettingsPane.allCases.firstIndex(of: pane), tabViewItems.indices.contains(index) else { return }
        selectedTabViewItemIndex = index
    }

    /// Remembers the pane and gives the window its name.
    override func tabView(_ tabView: NSTabView, didSelect tabViewItem: NSTabViewItem?) {
        super.tabView(tabView, didSelect: tabViewItem)
        guard let pane = (tabViewItem?.identifier as? String).flatMap(SettingsPane.init(rawValue:)) else { return }
        // The first tab is selected while the tabs are added, before the window exists: that is no choice.
        guard let window = view.window else { return }
        window.title = pane.title
        defaults?.set(pane.rawValue, forKey: SettingsPane.key)
    }
}

// MARK: - General

/// Launch at Login and the menu bar item.
struct GeneralSettings: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var appearance: PopoverAppearance

    var body: some View {
        Form {
            Section {
                Toggle("Launch at Login", isOn: Binding(get: { model.loginEnabled }, set: { model.toggleLogin($0) }))
                // macOS wants an approval, or refused the change: the sentence says where to go.
                if !model.loginMessage.isEmpty {
                    Text(model.loginMessage).font(.callout).foregroundStyle(.secondary)
                }
            }
            Section("Menu Bar") {
                Picker("Menu Bar Icon", selection: $appearance.menuBarIcon) {
                    ForEach(MenuBarIcon.Style.allCases) { style in
                        HStack(spacing: 6) {
                            Image(nsImage: MenuBarIcon.menuPreview(style)).accessibilityHidden(true)
                            Text(style.title)
                        }
                        .tag(style)
                    }
                }
                .pickerStyle(.radioGroup)
                // The icon carries a dot while a sign-in has ended (issue #3).
                Toggle("Badge Icon When a Sign-In Ends", isOn: $appearance.badgesIcon)
            }
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Appearance

/// How the popover looks, with a preview, because the popover closes while the Settings window is in front.
struct AppearanceSettings: View {
    @ObservedObject var appearance: PopoverAppearance

    var body: some View {
        VStack(spacing: 0) {
            LookPreview(appearance: appearance)
                .padding(.horizontal, 20).padding(.top, 20)
            Form {
                Section {
                    Picker("Theme", selection: $appearance.theme) {
                        ForEach(PopoverAppearance.Theme.allCases) { Text($0.title).tag($0) }
                    }
                    Picker("Appearance", selection: $appearance.scheme) {
                        ForEach(PopoverAppearance.Scheme.allCases) { Text($0.title).tag($0) }
                    }
                }
                // The frosted background and its opacity belong to Liquid Glass; Classic has the popover's own background.
                Section {
                    Toggle("Frosted Background", isOn: $appearance.frosted)
                    LabeledContent("Background Opacity") {
                        HStack(spacing: 10) {
                            // The slider has the five steps the … menu had. Its sums are not exact, hence the snapping.
                            Slider(value: Binding(get: { appearance.opacity },
                                                  set: { appearance.opacity = PopoverAppearance.nearestOpacity(to: $0) }),
                                   in: 0.4...1, step: 0.15) { Text("Background Opacity") }
                                .labelsHidden()
                                .accessibilityValue(opacityText)
                            Text(opacityText).monospacedDigit().foregroundStyle(.secondary)
                                .frame(width: 40, alignment: .trailing)
                                .accessibilityHidden(true)
                        }
                        .frame(width: 220)
                    }
                }
                .disabled(appearance.theme == .classic)
                Section {
                    Picker("Gauge", selection: $appearance.gaugeMode) {
                        ForEach(PopoverAppearance.GaugeMode.allCases) { Text($0.title).tag($0) }
                    }
                    Toggle("Show Links to Each Service", isOn: $appearance.showsLinks)
                }
            }
            .formStyle(.grouped)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var opacityText: String { appearance.opacity.formatted(.percent.precision(.fractionLength(0))) }
}

/// One made-up credit section in the popover's chosen look, drawn by the popover's own views.
///
/// Used by ``AppearanceSettings``. It has the chosen Light or Dark of its own, because the window follows macOS, and
/// a solid colour under it, because Classic draws no background.
struct LookPreview: View {
    @ObservedObject var appearance: PopoverAppearance
    /// The height of Liquid Glass with its link.
    private static let height: CGFloat = 168
    /// Light or Dark of the window, which is what Same as macOS means.
    @Environment(\.colorScheme) private var systemScheme

    /// A card with every part whose look can be chosen: a gauge with both days, a percentage and a countdown.
    private var card: QuotaCard {
        let now = Date(), today = Calendar.current.startOfDay(for: now)
        let recent = RecentSpend(days: [DaySpend(day: today, percent: 12, value: "$24.00"),
                                        DaySpend(day: today.addingTimeInterval(-86_400), percent: 9, value: "$18.00")],
                                 through: nil)
        return QuotaCard(id: "preview", title: "you@example.com", badge: "Ultra", lines: [
            .meter(label: "API credit (Ultra)", usedPercent: 54, value: "$92.00 left",
                   ends: now.addingTimeInterval(12 * 86_400), kind: .credit, recent: recent)], retrieved: now)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Circle().fill(ClaudeConsole.text.accent.color).frame(width: 7, height: 7)
                Text(ClaudeConsole.text.name).font(.headline)
                Text(ClaudeConsole.text.subtitle).font(.caption).foregroundStyle(.secondary)
                Spacer()
            }
            QuotaCardView(card: card, problem: nil, clock: Date(), provider: ClaudeConsole.text.name, button: "",
                          accent: ClaudeConsole.text.accent, gaugeMode: appearance.gaugeMode)
            if appearance.showsLinks {
                ServiceLink(title: ClaudeConsole.text.dashboardTitle, theme: appearance.theme) {}
            }
        }
        .padding(.horizontal, 17).padding(.vertical, SectionSurface.insideEdge)
        .sectionSurface(appearance.theme)
        .padding(.vertical, 5)
        // As tall as its tallest look, so that the switch the owner just pressed does not move from under the pointer.
        .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .top)
        .background(PopoverBackground(appearance: appearance))
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.popoverPillRim, lineWidth: 1))
        .environment(\.colorScheme, scheme)
        // A picture, not a control: its link and its row do nothing.
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var scheme: ColorScheme {
        switch appearance.scheme {
        case .system: return systemScheme
        case .light: return .light
        case .dark: return .dark
        }
    }
}

// MARK: - Accounts

/// The connections MyUsage holds, one group per service in the popover's order, each with the button that forgets it.
struct AccountsSettings: View {
    @ObservedObject var model: UsageModel
    @ObservedObject var hub: ProviderHub

    var body: some View {
        let connected = hub.models.filter { !$0.removals.isEmpty }
        let empty = !model.offersDisconnect && connected.isEmpty
        Form {
            // Nothing is connected yet: the way to change that is in the popover.
            if empty {
                Text("No accounts yet. Connect a service in the popover.").foregroundStyle(.secondary)
            }
            if model.offersDisconnect { codeRabbit }
            ForEach(connected, id: \.id) { ProviderConnections(model: $0) }
        }
        .formStyle(.grouped)
        // As tall as three or four services, and more of them scroll. One sentence alone needs no such room.
        .frame(height: empty ? 100 : 440)
    }

    /// CodeRabbit's group stays while there is a connection to forget, also after its sign-in ended.
    private var codeRabbit: some View {
        Section("CodeRabbit") {
            LabeledContent {
                HStack(spacing: 8) {
                    if let until = signedInUntil {
                        // Restarts the 72 hours when the owner chooses: they sign out and in again in Chrome (issue #5).
                        Button("Renew Sign-In…") {
                            if OwnerQuestions.confirmsRenewal() { model.renewSignIn() }
                        }
                        .accessibilityHint("Signed in until \(PopoverView.signedInUntilText(until))")
                    }
                    Button("Disconnect…") {
                        if OwnerQuestions.confirmsDisconnect() { model.disconnect() }
                    }
                    .accessibilityLabel("Disconnect CodeRabbit…")
                }
            } label: {
                Text(model.organization ?? "Personal Usage")
                if let until = signedInUntil {
                    Text("Signed in until \(PopoverView.signedInUntilText(until))")
                } else if model.state == .signInExpired {
                    Text("Sign-in ended").foregroundStyle(.orange)
                }
            }
            // Why nothing was disconnected, or why Renew Sign-In… could not open Chrome.
            if !model.notice.isEmpty { KeptNotice(text: model.notice) }
        }
    }

    /// The end of CodeRabbit's sign-in while it lies ahead. A time already past would read as next week's.
    private var signedInUntil: Date? { model.signedInUntil.flatMap { $0 > Date() ? $0 : nil } }
}

/// One service's group in ``AccountsSettings``.
private struct ProviderConnections: View {
    @ObservedObject var model: ProviderModel

    var body: some View {
        Section(model.text.name) {
            ForEach(model.removals, id: \.row) { removal in
                if let name = removal.name {
                    LabeledContent {
                        Button("\(removal.verb)…") { Self.remove(removal, of: model) }
                            .disabled(!removal.enabled)
                            .accessibilityLabel("\(removal.title)…")
                    } label: {
                        Text(name).lineLimit(1).truncationMode(.middle)
                        if let detail = removal.detail { Text(detail) }
                        if removal.signInEnded { Text("Sign-in ended").foregroundStyle(.orange) }
                    }
                } else {
                    // Forgets every account of the service: its full name, so that it is not taken for one account.
                    Button("\(removal.title)…") { Self.remove(removal, of: model) }
                        .disabled(!removal.enabled)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            }
            if model.notice == model.text.removalFailed { KeptNotice(text: model.notice) }
        }
    }

    private static func remove(_ removal: ProviderRemoval, of model: ProviderModel) {
        AccountRemoval.run(removal, of: model, confirmed: { OwnerQuestions.confirmsRemoval($0) })
    }
}

/// Why a press in the Accounts pane did not do what it says.
private struct KeptNotice: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.secondary)
    }
}

/// The step between a press of Remove… and the removal: the owner's yes.
@MainActor enum AccountRemoval {
    /// Forgets a connection once the owner said yes. Called by the buttons of ``AccountsSettings``.
    ///
    /// - Parameters:
    ///   - confirmed: Asks the question with the removal's title and returns the answer; tests pass their own.
    /// - Returns: The removal, or `nil` when the owner chose Cancel. Await it to observe when it was applied.
    @discardableResult
    static func run(_ removal: ProviderRemoval, of model: ProviderModel,
                    confirmed: (String) -> Bool) -> Task<Void, Never>? {
        guard confirmed(removal.title) else { return nil }
        return model.remove(removal.id)
    }
}
