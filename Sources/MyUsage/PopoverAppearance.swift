import AppKit
import Combine
import SwiftUI

/// The look the owner chose for the popover in the Settings window.
///
/// It exists because the owner wanted the Liquid Glass design of 2026-12-01 and today's background side by side, a
/// frosted background whose strength they set, light or dark regardless of macOS, and the links to each service's
/// own page only when they want them. `AppDelegate` creates one on the app's preferences and hands it to
/// ``PopoverView``; a change is saved at once.
@MainActor final class PopoverAppearance: ObservableObject {
    /// How the sections are drawn.
    enum Theme: String, CaseIterable, Identifiable, Sendable {
        /// Each section on a translucent card over a frosted background.
        case liquidGlass
        /// Today's flat sections on the popover's own background.
        case classic

        var id: String { rawValue }

        /// The menu item's title.
        var title: String {
            switch self {
            case .liquidGlass: return "Liquid Glass"
            case .classic: return "Classic"
            }
        }
    }

    /// Light or dark, or as macOS is set.
    enum Scheme: String, CaseIterable, Identifiable, Sendable {
        case system, light, dark

        var id: String { rawValue }

        /// The menu item's title.
        var title: String {
            switch self {
            case .system: return "Same as macOS"
            case .light: return "Light"
            case .dark: return "Dark"
            }
        }

        /// The appearance the popover is given, or `nil` to follow macOS.
        var appearance: NSAppearance? {
            switch self {
            case .system: return nil
            case .light: return NSAppearance(named: .aqua)
            case .dark: return NSAppearance(named: .darkAqua)
            }
        }
    }

    /// Whether quota gauges fill by consumed share (`Used`) or drain by remaining share (`Remaining`).
    ///
    /// Stored under ``PopoverAppearance/Key/gaugeMode`` and chosen in the Settings window. Applies to every
    /// ``UsageGauge`` and its paired percentage label across all sections while keeping warning colors tied
    /// to the consumed share (`usedPercent`).
    enum GaugeMode: String, CaseIterable, Identifiable, Sendable {
        /// Fills from 0% (unused) to 100% (exhausted).
        case used
        /// Drains from 100% (full remaining quota) down to 0% (exhausted).
        case remaining

        var id: String { rawValue }

        /// The menu item's title.
        var title: String {
            switch self {
            case .used: return "Used"
            case .remaining: return "Remaining"
            }
        }

        /// Sanitizes `usedPercent` into `0...100`, treating non-finite values as `0`.
        private static func clampedUsed(_ usedPercent: Double) -> Double {
            guard usedPercent.isFinite else { return 0 }
            return min(100, max(0, usedPercent))
        }

        /// Fractional bar fill (`0...1`) drawn by ``UsageGauge`` in this mode.
        ///
        /// - Parameter usedPercent: Consumed share from `0` to `100`.
        /// - Returns: `usedPercent / 100` for `.used`, `(100 - usedPercent) / 100` for `.remaining`.
        func fillShare(usedPercent: Double) -> Double {
            let used = Self.clampedUsed(usedPercent)
            switch self {
            case .used: return used / 100
            case .remaining: return (100 - used) / 100
            }
        }

        /// Whole percentage (`0...100`) for display so `.used` and `.remaining` always sum to 100.
        ///
        /// - Parameter usedPercent: Consumed share from `0` to `100`.
        /// - Returns: Rounded whole percentage matching this mode.
        func displayPercent(usedPercent: Double) -> Int {
            let used = Int(Self.clampedUsed(usedPercent).rounded())
            switch self {
            case .used: return used
            case .remaining: return 100 - used
            }
        }

        /// Percentage label synced with the bar, such as `"38% used"` or `"62% left"`.
        ///
        /// - Parameter usedPercent: Consumed share from `0` to `100`.
        /// - Returns: Formatted percentage string with mode suffix.
        func percentLabel(usedPercent: Double) -> String {
            let value = displayPercent(usedPercent: usedPercent)
            switch self {
            case .used: return "\(value)% used"
            case .remaining: return "\(value)% left"
            }
        }

        /// Returns whether `value` is a bare ASCII percentage such as `"9% used"` or `"41% left"`.
        private static func isPurePercentageValue(_ value: String) -> Bool {
            let digits: Substring
            if value.hasSuffix("% used") {
                digits = value.dropLast("% used".count)
            } else if value.hasSuffix("% left") {
                digits = value.dropLast("% left".count)
            } else {
                return false
            }
            return (1...3).contains(digits.count) && digits.allSatisfy { $0.isASCII && $0.isNumber }
        }

        /// Parses bounded count meter values such as `"0 of 3 left"` or `"1 of 3 used"` into `(used, total)`.
        ///
        /// Keeps exact integer counts across `.used` and `.remaining` modes without rounding drift from `usedPercent`.
        private static func parsedCountValue(_ value: String) -> (used: Int, total: Int)? {
            guard let match = value.wholeMatch(of: #/(\d+) of (\d+) (left|used)/#),
                  let first = Int(match.1), let total = Int(match.2),
                  total > 0, first >= 0, first <= total else {
                return nil
            }
            let used = match.3 == "left" ? (total - first) : first
            return (used, total)
        }

        /// Whether a meter row whose stored text is `value` needs a companion percentage label beside its gauge bar.
        ///
        /// Currency and token balances (`"$20.00 left"`, `"1.5B tokens left"`) do not carry a percentage share in
        /// `value`, so displaying `"0% used"` / `"100% left"` beside the bar keeps Used and Remaining modes unambiguous.
        /// Pure percentages (`"9% used"`) and bounded counts (`"0 of 10 used"`) already communicate their share.
        static func showsCompanionPercent(for value: String) -> Bool {
            !isPurePercentageValue(value) && parsedCountValue(value) == nil
        }

        /// Syncs pure percentage meter values (`"9% used"`, `"41% left"`) and bounded count meter values
        /// (`"0 of 3 left"`, `"3 of 3 used"`) with the active gauge mode while leaving money or token balances
        /// (`"$124.75 left"`, `"1.5B tokens left"`) unchanged.
        ///
        /// Called by ``QuotaCardView`` so switching modes updates cached `QuotaCard` rows immediately without
        /// changing the persisted `Codable` schema.
        ///
        /// - Parameters:
        ///   - value: The stored meter value string from `QuotaLine.meter`.
        ///   - usedPercent: The row's consumed share (`0...100`).
        /// - Returns: The mode-appropriate display text.
        func displayedMeterValue(_ value: String, usedPercent: Double) -> String {
            if let counts = Self.parsedCountValue(value) {
                switch self {
                case .used: return "\(counts.used) of \(counts.total) used"
                case .remaining: return "\(counts.total - counts.used) of \(counts.total) left"
                }
            }
            guard Self.isPurePercentageValue(value) else { return value }
            return percentLabel(usedPercent: usedPercent)
        }
    }

    /// The opacities the Settings window offers, strongest first.
    static let opacities: [Double] = [1, 0.85, 0.7, 0.55, 0.4]

    /// The offered opacity closest to a slider's value.
    ///
    /// The slider adds its steps up, and `0.4 + 3 × 0.15` is not exactly `0.85`: saved like that, the next launch would
    /// not find it among ``opacities`` and fall back to the default.
    static func nearestOpacity(to value: Double) -> Double {
        opacities.min { abs($0 - value) < abs($1 - value) } ?? 0.7
    }

    /// The preference keys. A version suffix lets a later meaning take a new key.
    enum Key {
        static let theme = "popover-theme-v1"
        static let scheme = "popover-scheme-v1"
        static let frosted = "popover-frosted-v1"
        static let opacity = "popover-opacity-v1"
        /// Still named after the dimming that the dot replaced in 1.6.4, so that the owner's choice carries over.
        static let badgesIcon = "popover-dims-icon-v1"
        static let showsLinks = "popover-shows-links-v1"
        static let activityFolded = "popover-activity-folded-v1"
        static let sectionOrder = "popover-section-order-v1"
        static let gaugeMode = "popover-gauge-mode-v1"
        static let menuBarIcon = "popover-menubar-icon-v1"
    }

    @Published var theme: Theme { didSet { defaults?.set(theme.rawValue, forKey: Key.theme) } }
    @Published var scheme: Scheme { didSet { defaults?.set(scheme.rawValue, forKey: Key.scheme) } }
    /// Whether quota gauges fill by consumed share (`.used`) or drain by remaining share (`.remaining`).
    @Published var gaugeMode: GaugeMode { didSet { defaults?.set(gaugeMode.rawValue, forKey: Key.gaugeMode) } }
    /// Whether the Liquid Glass background blurs what lies behind the popover, as CSS `backdrop-filter: blur()`
    /// does.
    @Published var frosted: Bool { didSet { defaults?.set(frosted, forKey: Key.frosted) } }
    /// How strongly the Liquid Glass background's tint covers what lies behind it: 1 is solid, 0.4 lets most through.
    @Published var opacity: Double { didSet { defaults?.set(opacity, forKey: Key.opacity) } }
    /// Whether the icon in the menu bar carries a dot while a sign-in has ended, the setting Badge Icon When a
    /// Sign-In Ends (issue #3). On until the owner turns it off. ``MenuBarIcon`` reads it.
    @Published var badgesIcon: Bool { didSet { defaults?.set(badgesIcon, forKey: Key.badgesIcon) } }
    /// Which picture the menu bar item shows, the setting Menu Bar Icon. Gauge Tracks until the owner picks another.
    /// `AppDelegate` swaps the item's image when it changes.
    @Published var menuBarIcon: MenuBarIcon.Style {
        didSet { defaults?.set(menuBarIcon.rawValue, forKey: Key.menuBarIcon) }
    }
    /// Whether each section shows its link to the service's own page, as CodeRabbit's Open Personal Usage.
    @Published var showsLinks: Bool { didSet { defaults?.set(showsLinks, forKey: Key.showsLinks) } }
    /// Whether the CodeRabbit section's Daily activity chart is folded away to its title, so that all sections
    /// fit on a smaller screen. Unfolded by default.
    @Published var activityFolded: Bool { didSet { defaults?.set(activityFolded, forKey: Key.activityFolded) } }
    /// Persisted top-level section order (CodeRabbit + further providers), reordered via vertical DnD or actions.
    @Published var sectionOrder: [String] { didSet { defaults?.set(sectionOrder, forKey: Key.sectionOrder) } }

    private let defaults: UserDefaults?

    /// Reads the saved choices, or the defaults of the 2026-12-01 design: Liquid Glass, frosted, 70 %, links shown.
    ///
    /// - Parameter defaults: Where the choices are saved; `nil` keeps them in memory only, for a drawn preview.
    init(defaults: UserDefaults?) {
        self.defaults = defaults
        theme = defaults?.string(forKey: Key.theme).flatMap(Theme.init(rawValue:)) ?? .liquidGlass
        scheme = defaults?.string(forKey: Key.scheme).flatMap(Scheme.init(rawValue:)) ?? .system
        gaugeMode = defaults?.string(forKey: Key.gaugeMode).flatMap(GaugeMode.init(rawValue:)) ?? .used
        frosted = defaults?.object(forKey: Key.frosted) as? Bool ?? true
        // An opacity the menu does not offer, written by hand or by a later version, falls back to the default.
        let saved = defaults?.object(forKey: Key.opacity) as? Double
        opacity = saved.flatMap { Self.opacities.contains($0) ? $0 : nil } ?? 0.7
        badgesIcon = defaults?.object(forKey: Key.badgesIcon) as? Bool ?? true
        // A style this version does not know, such as one a later version wrote, falls back to the default.
        menuBarIcon = defaults?.string(forKey: Key.menuBarIcon).flatMap(MenuBarIcon.Style.init(rawValue:)) ?? .gaugeTracks
        showsLinks = defaults?.object(forKey: Key.showsLinks) as? Bool ?? true
        activityFolded = defaults?.object(forKey: Key.activityFolded) as? Bool ?? false
        let savedOrder = defaults?.stringArray(forKey: Key.sectionOrder) ?? SectionOrder.defaultIDs
        sectionOrder = SectionOrder.reconcile(saved: savedOrder, available: SectionOrder.defaultIDs)
    }

    /// Returns `available` reconciled against the owner's saved ``sectionOrder``.
    func orderedSections(available: [String]) -> [String] {
        SectionOrder.reconcile(saved: sectionOrder, available: available)
    }

    /// Moves one section up (`-1`) or down (`+1`) within `available` and persists the resulting order.
    func moveSection(_ id: String, by delta: Int, available: [String]) {
        let current = orderedSections(available: available)
        let next = SectionOrder.moved(id: id, by: delta, in: current)
        guard next != current else { return }
        sectionOrder = next
    }

    /// Swaps `fromIndex` and `toIndex` inside `available` during a live drag gesture and persists the result.
    func swapSections(from fromIndex: Int, to toIndex: Int, available: [String]) {
        var current = orderedSections(available: available)
        guard current.indices.contains(fromIndex), current.indices.contains(toIndex), fromIndex != toIndex else { return }
        current.swapAt(fromIndex, toIndex)
        sectionOrder = current
    }

    /// Restores the default section order (`CodeRabbit`, `Claude Console`, `Muse`, `Antigravity`, `Vercel`).
    func resetSectionOrder(available: [String]) {
        sectionOrder = SectionOrder.reconcile(saved: SectionOrder.defaultIDs, available: available)
    }

    /// Whether the active section order differs from the default order.
    func hasCustomSectionOrder(available: [String]) -> Bool {
        orderedSections(available: available) != SectionOrder.reconcile(saved: SectionOrder.defaultIDs, available: available)
    }
}

/// The popover's background for the chosen look, drawn behind ``PopoverView``.
///
/// Classic leaves the popover's own background as it always was. Liquid Glass blurs what lies behind the popover
/// when frosted, then lays the theme's tint over it at the chosen opacity and a faint sky-to-lavender wash.
struct PopoverBackground: View {
    @ObservedObject var appearance: PopoverAppearance
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        switch appearance.theme {
        case .classic:
            Color.clear
        case .liquidGlass:
            // Dark mode is a deeper black with half the wash: the wash's light sky and lavender lifted the dark
            // background to a blue-grey (owner, 2026-12-03: "もうちょい暗く").
            let dark = colorScheme == .dark
            let wash = dark ? 0.09 : 0.16
            ZStack {
                if appearance.frosted { BehindWindowBlur() }
                (dark ? Color(white: 0.055) : Color(white: 0.97)).opacity(appearance.opacity)
                LinearGradient(colors: [Color(red: 0.55, green: 0.75, blue: 1).opacity(wash),
                                        Color(red: 0.75, green: 0.62, blue: 1).opacity(wash)],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            }
        }
    }
}

/// A blur of whatever lies behind the popover's window: the frosted part of the Liquid Glass background.
struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = .hudWindow
        view.blendingMode = .behindWindow
        view.state = .active
        return view
    }

    /// The Settings window's preview can be Dark in a Light window, which AppKit does not learn from SwiftUI.
    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.appearance = NSAppearance(named: context.environment.colorScheme == .dark ? .darkAqua : .aqua)
    }
}

extension View {
    /// Draws a section on its surface for the theme: a translucent card in Liquid Glass, flat in Classic.
    ///
    /// - Parameters:
    ///   - theme: The owner's theme.
    ///   - dragging: Whether this section is currently lifted during a vertical reorder drag.
    func sectionSurface(_ theme: PopoverAppearance.Theme, dragging: Bool = false) -> some View {
        modifier(SectionSurface(theme: theme, dragging: dragging))
    }
}

/// The surface of one section. Used by ``PopoverView`` for CodeRabbit and by ``ProviderSection``.
struct SectionSurface: ViewModifier {
    let theme: PopoverAppearance.Theme
    var dragging: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The corner of a Liquid Glass card. 12 read as boxy and cramped beside the popover's own round corner
    /// (owner, 2026-12-04: "border-radiusが足りなくて窮屈でカクカク").
    static let cornerRadius: CGFloat = 16
    /// The space between a card and the popover's sides.
    static let sideMargin: CGFloat = 10
    /// Half the space between two cards, and between a card and the title or Refresh: each card keeps this much
    /// above and below itself.
    static let halfGap: CGFloat = 5
    /// The space inside a card above its title and below its last line.
    static let insideEdge: CGFloat = 14

    func body(content: Content) -> some View {
        switch theme {
        case .classic:
            let dragShape = RoundedRectangle(cornerRadius: 10, style: .continuous)
            let dark = colorScheme == .dark
            content
                .background(
                    ZStack {
                        if dragging {
                            dragShape.fill(Color(nsColor: .windowBackgroundColor).opacity(dark ? 0.96 : 0.98))
                        }
                        dragShape.fill(
                            dragging
                                ? (dark ? Color.white.opacity(0.06) : Color.black.opacity(0.03))
                                : Color.clear
                        )
                    }
                    // Inset drag chrome inside the 350 pt scroll bounds so lifted borders and shadows never clip.
                    .padding(.horizontal, dragging ? 4 : 0)
                )
                .overlay(
                    dragShape.strokeBorder(
                        dragging ? Color.accentColor.opacity(0.45) : Color.clear,
                        lineWidth: 1
                    )
                    .padding(.horizontal, dragging ? 4 : 0)
                )
                .shadow(
                    color: dragging ? .black.opacity(dark ? 0.42 : 0.16) : .clear,
                    radius: dragging ? 10 : 0,
                    y: dragging ? 4 : 0
                )
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: dragging)
        case .liquidGlass:
            let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
            let dark = colorScheme == .dark
            content
                // In Dark mode the card sits just above the background, so the rim draws its edge more than the
                // fill does (owner, 2026-12-04: "前面パネルの色もうちょいBGに近づけて"). While dragged, back the
                // lifted card with an opaque elevated ground so underlying cards never bleed through.
                .background(
                    ZStack {
                        if dragging {
                            shape.fill(Color(nsColor: .windowBackgroundColor).opacity(dark ? 0.96 : 0.97))
                        }
                        shape.fill(
                            dark
                                ? Color.white.opacity(dragging ? 0.06 : 0.032)
                                : Color.white.opacity(dragging ? 0.72 : 0.62)
                        )
                    }
                )
                // The light rim of glass: brighter at the top, as light falls on it; subtly accented while dragged.
                .overlay(
                    shape.strokeBorder(
                        dragging
                            ? LinearGradient(
                                colors: [Color.accentColor.opacity(0.55), Color.accentColor.opacity(0.22)],
                                startPoint: .top, endPoint: .bottom
                            )
                            : LinearGradient(
                                colors: dark
                                    ? [Color.white.opacity(0.18), Color.white.opacity(0.06)]
                                    : [Color.white.opacity(0.95), Color.white.opacity(0.45)],
                                startPoint: .top, endPoint: .bottom
                            ),
                        lineWidth: 1
                    )
                )
                // Layered elevation in Light mode (tight contact shadow + ambient lift); clean contact shadow in Dark.
                .shadow(
                    color: .black.opacity(dark ? (dragging ? 0.42 : 0.28) : (dragging ? 0.09 : 0.045)),
                    radius: dragging ? 14 : (dark ? 6 : 2),
                    y: dragging ? 6 : 1
                )
                .shadow(
                    color: dark ? .clear : .black.opacity(dragging ? 0.08 : 0.055),
                    radius: dragging ? 18 : 8,
                    y: dragging ? 8 : 3
                )
                .scaleEffect(dragging && !reduceMotion ? 1.015 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: dragging)
                .padding(.horizontal, Self.sideMargin).padding(.vertical, Self.halfGap)
        }
    }
}

/// One-device-pixel structural separator used in Classic theme so section boundaries feel crisp, not heavy.
struct ClassicHairline: View {
    var horizontalInset: CGFloat = 0
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Rectangle()
            .fill(colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08))
            .frame(height: 1 / max(1, displayScale))
            .padding(.horizontal, horizontalInset)
            .accessibilityHidden(true)
    }
}

extension Color {
    /// The fill of a recessed part of a section: a gauge's track, the selected day's numbers, a pill button.
    ///
    /// It exists because the hierarchical styles (`.quaternary`, `.thinMaterial`) turn near black over the frosted
    /// popover in Dark mode, so tracks read as holes and the selected day as a black box. A tint of the text colour
    /// is a little lighter than the card in Dark mode and a little darker in Light mode, on screen and in drawn
    /// images alike. Used by ``UsageGauge``, ``GlassPillButtonStyle``, `DailyActivityView`, and `SpendBarLineChartView`.
    static let popoverWell = Color.primary.opacity(0.1)
    /// The outline of a pill button, a step stronger than its fill. Used by ``GlassPillButtonStyle``.
    static let popoverPillRim = Color.primary.opacity(0.14)
    /// What today took from a credit: magenta, apart from the section's blue and from the orange and red of warnings.
    ///
    /// Light and Dark have a step of their own, checked against the card and each other for colour blindness. Used by
    /// ``UsageGauge`` and ``SpendReadout``.
    static func spendToday(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(red: 0.969, green: 0.396, blue: 0.682) : Color(red: 0.761, green: 0.145, blue: 0.490)
    }
    /// What yesterday took from a credit: aqua. See ``spendToday(for:)``.
    static func spendYesterday(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color(red: 0.247, green: 0.863, blue: 0.796) : Color(red: 0.0, green: 0.722, blue: 0.580)
    }
    /// Subtle pure-black (Light) or pure-white (Dark) 1px outline for recessed wells and tracks (never tinted neutral).
    static func popoverWellRim(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.06)
    }
}

/// A usage gauge as wide as its row: shows either consumed or remaining share in the provider's colour, orange
/// or red when an allowance warns.
///
/// It replaces the 48-point bar of 1.3, which the owner found hard to read. Used by ``QuotaCardView`` and by the
/// CodeRabbit section's refill-rate band. A credit's gauge also colours what today and yesterday took from it.
struct UsageGauge: View {
    /// The share used, 0 to 100. Values outside are drawn at the nearest end.
    let usedPercent: Double
    let tint: Color
    /// Whether the capsule fills by consumed share (`.used`) or drains by remaining share (`.remaining`).
    var mode: PopoverAppearance.GaugeMode = .used
    /// The share spent today, 0 to 100, a part of `usedPercent`.
    var todayPercent: Double = 0
    /// The share spent yesterday, 0 to 100, a part of `usedPercent`.
    var yesterdayPercent: Double = 0
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The widths of a gauge's coloured parts, in points.
    struct Parts: Equatable {
        /// The provider's colour: the older spend in `.used`, what is left in `.remaining`.
        var fill: CGFloat
        var today: CGFloat = 0
        var yesterday: CGFloat = 0
        /// The space between two parts.
        var gap: CGFloat = 0

        /// The width from the left end of the track to the end of the last part.
        var total: CGFloat {
            let shown = [fill, today, yesterday].filter { $0 > 0 }
            return shown.reduce(0, +) + gap * CGFloat(max(0, shown.count - 1))
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let parts = Self.parts(width: proxy.size.width, usedPercent: usedPercent, todayPercent: todayPercent,
                                   yesterdayPercent: yesterdayPercent, mode: mode)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.popoverWell)
                    .overlay(Capsule().strokeBorder(Color.popoverWellRim(for: colorScheme), lineWidth: 0.5))
                // Keep the parts mounted so toggling 0% <-> 100% glides smoothly across the track while any
                // non-zero share stays visible as at least a 6 pt dot without overflowing narrow widths.
                HStack(spacing: 0) {
                    part(tint, parts.fill, gap: parts.today + parts.yesterday > 0 ? parts.gap : 0)
                    // The newest spend stands where the gauge moves: at the end of the fill, or right after what is left.
                    switch mode {
                    case .used:
                        part(.spendYesterday(for: colorScheme), parts.yesterday, gap: parts.today > 0 ? parts.gap : 0)
                        part(.spendToday(for: colorScheme), parts.today)
                    case .remaining:
                        part(.spendToday(for: colorScheme), parts.today, gap: parts.yesterday > 0 ? parts.gap : 0)
                        part(.spendYesterday(for: colorScheme), parts.yesterday)
                    }
                }
                .clipShape(Capsule())
                .opacity(parts.total > 0 ? 1 : 0)
                .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0), value: parts)
            }
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    /// One coloured part, followed by the space to the next one.
    @ViewBuilder private func part(_ color: Color, _ width: CGFloat, gap: CGFloat = 0) -> some View {
        Rectangle().fill(color).frame(width: width)
        Color.clear.frame(width: width > 0 ? gap : 0)
    }

    /// Divides the track between the older spend or what is left, and the last two days.
    ///
    /// The days never widen the gauge: in `.used` they take their room from the fill, in `.remaining` they stay in the
    /// consumed part of the track. A day that cost anything is at least 3 pt wide, so that a dollar of two hundred
    /// still shows.
    ///
    /// - Parameters:
    ///   - width: The width of the track.
    ///   - usedPercent: The whole share used, 0 to 100.
    static func parts(width: CGFloat, usedPercent: Double, todayPercent: Double, yesterdayPercent: Double,
                      mode: PopoverAppearance.GaugeMode) -> Parts {
        let least: CGFloat = 3
        let share = mode.fillShare(usedPercent: usedPercent)
        let fill = share > 0 ? min(width, max(6, width * share)) : 0
        let days = [todayPercent, yesterdayPercent].map { percent -> CGFloat in
            percent.isFinite && percent > 0 ? max(least, width * min(100, percent) / 100) : 0
        }
        let count = CGFloat(days.filter { $0 > 0 }.count)
        let wanted = days[0] + days[1]
        let room = mode == .used ? fill : width - fill
        guard count > 0, room > 0 else { return Parts(fill: fill) }
        // Everything fits beside the older spend or in the consumed part.
        if wanted + count <= room {
            return Parts(fill: mode == .used ? room - wanted - count : fill, today: days[0], yesterday: days[1], gap: 1)
        }
        let rest: CGFloat = mode == .used ? 0 : fill
        // The gaps left once the older spend has given way: between the days, and after what is left.
        let gaps = count - 1 + (rest > 0 ? 1 : 0)
        // No room for a gap and two visible days: divide what there is.
        guard room - gaps >= least * count else {
            return Parts(fill: rest, today: room * days[0] / wanted, yesterday: room * days[1] / wanted)
        }
        let free = room - gaps
        let today = count == 1 ? (days[0] > 0 ? free : 0) : min(free - least, max(least, free * days[0] / wanted))
        return Parts(fill: rest, today: today, yesterday: free - today, gap: 1)
    }
}

/// The link from a section to the service's own page: a glass pill in Liquid Glass, a polished subtle link in Classic.
///
/// Shown only while ``PopoverAppearance/showsLinks`` is on. Used by ``PopoverView`` and ``ProviderSection``.
struct ServiceLink: View {
    let title: String
    let theme: PopoverAppearance.Theme
    /// Aligns the Classic link's outer trailing edge flush with the popover's right margin when sharing a button row.
    var alignTrailing: Bool = false
    let action: () -> Void

    var body: some View {
        switch theme {
        case .classic:
            Button(action: action) { label }
                .buttonStyle(ClassicLinkButtonStyle(alignTrailing: alignTrailing))
        case .liquidGlass:
            Button(action: action) { label }
                .buttonStyle(GlassPillButtonStyle(trailingIcon: true))
        }
    }

    private var label: some View {
        HStack(spacing: 4) {
            Text(title)
            Image(systemName: "arrow.up.right")
                .font(.system(size: 10.5, weight: .semibold))
                .accessibilityHidden(true)
        }
    }
}

/// Polished link-button style for Classic theme: subtle hover tint, optical hit target, and `scale(0.96)` press.
struct ClassicLinkButtonStyle: ButtonStyle {
    var alignTrailing: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        ClassicLink(label: configuration.label, pressed: configuration.isPressed, alignTrailing: alignTrailing)
    }

    private struct ClassicLink<Label: View>: View {
        let label: Label
        let pressed: Bool
        let alignTrailing: Bool
        @State private var hovered = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(enabled ? Color.accentColor : Color.secondary)
                .padding(.vertical, 3)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(hovered && enabled ? Color.accentColor.opacity(0.10) : Color.clear)
                )
                .scaleEffect(pressed && enabled && !reduceMotion ? 0.96 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: pressed)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .onHover { hovered = $0 }
                // Pull the aligned outer edge flush with the popover's 17pt margin while keeping hover padding clean.
                .padding(alignTrailing ? .trailing : .leading, -6)
        }
    }
}

/// The pill of Liquid Glass's quieter buttons: the links to each service and a section's button beside its cards.
///
/// Applies optical icon-side padding (2 pt less on the icon side when `trailingIcon` is true), subtle hover lift,
/// and tactile `scale(0.96)` press feedback. Used by ``ServiceLink`` and ``ProviderSection``.
struct GlassPillButtonStyle: ButtonStyle {
    var trailingIcon: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        GlassPill(label: configuration.label, pressed: configuration.isPressed, trailingIcon: trailingIcon)
    }

    /// The drawn pill. A view of its own, because only a view can read whether the button is enabled.
    private struct GlassPill<Label: View>: View {
        let label: Label
        let pressed: Bool
        let trailingIcon: Bool
        @State private var hovered = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(enabled ? .primary : .secondary)
                // Optical alignment: slightly tighter padding on the trailing icon side so icon + text look centered.
                .padding(.leading, 12)
                .padding(.trailing, trailingIcon ? 10 : 12)
                .padding(.vertical, 5)
                // A press deepens the fill; hover gently lifts brightness for responsive feedback.
                .background(
                    Capsule().fill(
                        pressed
                            ? Color.primary.opacity(0.18)
                            : (hovered && enabled ? Color.primary.opacity(0.14) : Color.popoverWell)
                    )
                )
                .overlay(
                    Capsule().strokeBorder(
                        hovered && enabled ? Color.primary.opacity(0.20) : Color.popoverPillRim,
                        lineWidth: 1
                    )
                )
                .scaleEffect(pressed && enabled && !reduceMotion ? 0.96 : 1.0)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.14), value: pressed)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
                .contentShape(Capsule())
                .onHover { hovered = $0 }
        }
    }
}

/// Cross-fades two SF Symbols with `opacity`, `scale(0.25 -> 1)`, and `blur(4 -> 0)` on state change.
///
/// Follows `/make-interfaces-feel-better` contextual icon animation rules: bounce is strictly `0`, initial render
/// does not animate, and Reduce Motion falls back to an immediate swap.
struct ContextualSwapIcon: View {
    let active: Bool
    let activeName: String
    let inactiveName: String
    var font: Font = .system(size: 10.5, weight: .semibold)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let transition: Animation? = reduceMotion ? nil : .spring(duration: 0.3, bounce: 0)
        ZStack {
            Image(systemName: inactiveName)
                .font(font)
                .opacity(active ? 0 : 1)
                .scaleEffect(active && !reduceMotion ? 0.25 : 1)
                .blur(radius: active && !reduceMotion ? 4 : 0)
            Image(systemName: activeName)
                .font(font)
                .opacity(active ? 1 : 0)
                .scaleEffect(active || reduceMotion ? 1 : 0.25)
                .blur(radius: active || reduceMotion ? 0 : 4)
        }
        .animation(transition, value: active)
    }
}

/// Coordinates AppKit's global `NSCursor` stack across all ``ReorderHandle`` instances so at most one cursor override
/// is pushed at a time, dragging always wins over hovering, and handles never pop each other's cursors.
@MainActor private final class ReorderCursorCoordinator {
    enum CursorState: Equatable { case none, openHand, closedHand }

    static let shared = ReorderCursorCoordinator()

    private var hoveredHandles: Set<UUID> = []
    private var draggingHandles: Set<UUID> = []
    private var active: CursorState = .none

    func setHovered(_ hovered: Bool, id: UUID) {
        if hovered { hoveredHandles.insert(id) } else { hoveredHandles.remove(id) }
        sync()
    }

    func setDragging(_ dragging: Bool, id: UUID) {
        if dragging { draggingHandles.insert(id) } else { draggingHandles.remove(id) }
        sync()
    }

    func unregister(id: UUID) {
        hoveredHandles.remove(id)
        draggingHandles.remove(id)
        sync()
    }

    private func sync() {
        let desired: CursorState
        if !draggingHandles.isEmpty { desired = .closedHand }
        else if !hoveredHandles.isEmpty { desired = .openHand }
        else { desired = .none }
        guard desired != active else { return }
        if active != .none { NSCursor.pop() }
        switch desired {
        case .none: break
        case .openHand: NSCursor.openHand.push()
        case .closedHand: NSCursor.closedHand.push()
        }
        active = desired
    }
}

/// Tactile 6-dot drag grip placed in each section header for OpenUsage-style vertical DnD reordering.
///
/// Renders a crisp 2x3 dot grid (never confused with a menu icon), expands its hit area to `24x22` without
/// colliding with adjacent buttons, coordinates the pointer cursor across handles on hover/drag, and exposes
/// keyboard focus + Up/Down arrow keys and boundary-aware VoiceOver actions without changing view identity.
struct ReorderHandle: View {
    let sectionName: String
    let canMoveUp: Bool
    let canMoveDown: Bool
    let dragging: Bool
    let onMoveUp: () -> Void
    let onMoveDown: () -> Void

    @State private var handleID = UUID()
    @State private var hovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 2.2) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.2) {
                    Circle().frame(width: 2, height: 2)
                    Circle().frame(width: 2, height: 2)
                }
            }
        }
        .foregroundStyle(dragging ? Color.accentColor : Color.secondary.opacity(hovered ? 0.92 : 0.42))
        .frame(width: 22, height: 22)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(dragging ? Color.accentColor.opacity(0.14) : (hovered ? Color.popoverWell : Color.clear))
        )
        .contentShape(Rectangle())
        // Suppress macOS's default blue focus ring on the drag grip while keeping keyboard reordering.
        .focusable()
        .focusEffectDisabled()
        .onMoveCommand { direction in
            switch direction {
            case .up where canMoveUp: onMoveUp()
            case .down where canMoveDown: onMoveDown()
            default: break
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: dragging)
        .onHover { inside in
            hovered = inside
            ReorderCursorCoordinator.shared.setHovered(inside, id: handleID)
        }
        .onChange(of: dragging) {
            ReorderCursorCoordinator.shared.setDragging(dragging, id: handleID)
        }
        .onDisappear {
            hovered = false
            ReorderCursorCoordinator.shared.unregister(id: handleID)
        }
        .help("Drag to reorder \(sectionName)")
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel("Reorder \(sectionName)")
        .accessibilityHint("Drag vertically or use the up and down arrow keys to reorder.")
        .accessibilityIdentifier("MyUsage.reorder.\(sectionName.lowercased().replacingOccurrences(of: " ", with: "_"))")
        .accessibilityActions {
            if canMoveUp { Button("Move Up", action: onMoveUp) }
            if canMoveDown { Button("Move Down", action: onMoveDown) }
        }
    }
}
