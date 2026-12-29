import SwiftUI

/// Draws one provider other than CodeRabbit: its name, its cards and what the owner can do next.
///
/// ``PopoverView`` places one per model of ``ProviderHub``. While the provider holds no sign-in it shows one
/// sentence and the provider's button; afterwards it shows one card per account, each allowance with a gauge as
/// wide as the card, and the link to the service's own page while the owner wants links.
struct ProviderSection<DragHandle: View>: View {
    @ObservedObject var model: ProviderModel
    @ObservedObject var appearance: PopoverAppearance
    var dragging: Bool = false
    var visitID: Int = 0
    private let dragHandle: DragHandle
    @State private var copiedAuthLink = false
    @Environment(\.displayScale) private var displayScale

    init(
        model: ProviderModel,
        appearance: PopoverAppearance,
        dragging: Bool = false,
        visitID: Int = 0,
        @ViewBuilder dragHandle: () -> DragHandle
    ) {
        self.model = model
        self.appearance = appearance
        self.dragging = dragging
        self.visitID = visitID
        self.dragHandle = dragHandle()
    }

    init(model: ProviderModel, appearance: PopoverAppearance, visitID: Int = 0) where DragHandle == EmptyView {
        self.model = model
        self.appearance = appearance
        self.dragging = false
        self.visitID = visitID
        self.dragHandle = EmptyView()
    }

    var body: some View {
        // In Liquid Glass two accounts, and an account and the buttons, stand further apart than a card's own rows.
        VStack(alignment: .leading, spacing: appearance.theme == .liquidGlass ? 12 : 9) {
            HStack(alignment: .center, spacing: 6) {
                // Liquid Glass marks each section with its colour; Classic keeps a quieter accent dot for scanability.
                Circle()
                    .fill(model.text.accent.color.opacity(appearance.theme == .liquidGlass ? 1 : 0.85))
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(model.text.name).font(.headline)
                    Text(model.text.subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                // The press reports its own progress under the button.
                if model.busy, !model.pressing {
                    ProgressView().controlSize(.mini)
                        .accessibilityLabel("Reading \(model.text.name)")
                        .accessibilityValue("")
                }
                dragHandle
            }
            if model.cards.isEmpty, model.notice.isEmpty, !model.pressing, !model.waitingForSignIn,
               !model.interactiveSignInActive, !model.tokenSignInActive {
                Text(model.text.invitation)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("MyUsage.\(model.id).invitation")
            }
            ForEach(Array(model.cards.enumerated()), id: \.element.id) { index, card in
                if index > 0 {
                    Rectangle()
                        .fill(Color.primary.opacity(0.09))
                        .frame(height: 1 / displayScale)
                        .padding(.top, 2)
                        .accessibilityHidden(true)
                }
                QuotaCardView(card: card, problem: model.problems[card.id], clock: model.clock,
                              provider: model.text.name, button: model.text.button, accent: model.text.accent,
                              gaugeMode: appearance.gaugeMode, visitID: visitID)
            }
            if !model.notice.isEmpty {
                Label(model.notice, systemImage: "info.circle")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("MyUsage.\(model.id).notice")
            }
            // While a press waits for Chrome sign-in, CLI OAuth paste, or API token entry, that UI replaces the button.
            if model.waitingForSignIn {
                waitingRow
            } else if model.interactiveSignInActive {
                interactiveSignInPanel
            } else if model.tokenSignInActive {
                tokenSignInPanel
            } else {
                buttons
            }
            // Beside a quiet button the link shares its row, as in the design; otherwise it has its own.
            if showsLink, !linkSharesTheButtonRow { dashboardLink }
            if let retrieved = model.retrieved {
                Text("Retrieved \(retrieved.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 17).padding(.vertical, appearance.theme == .liquidGlass ? SectionSurface.insideEdge : 12)
        .sectionSurface(appearance.theme, dragging: dragging)
        .accessibilityIdentifier("MyUsage.\(model.id)")
    }

    /// The line shown while a press waits for the owner to sign in in Chrome: a spinner, what it waits for, and a
    /// Cancel. It replaces the provider's button, so the owner does not press it again.
    @ViewBuilder private var waitingRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).accessibilityHidden(true)
                Text("Waiting for your \(model.text.name) sign-in in Chrome…")
            }
            .font(.callout)
            .accessibilityElement(children: .combine)
            Button("Cancel") { model.cancelWaiting() }
                .accessibilityIdentifier("MyUsage.\(model.id).cancelWait")
        }
        .accessibilityIdentifier("MyUsage.\(model.id).waiting")
    }

    /// Inline OAuth code-paste panel for interactive CLI sign-in (Antigravity). Stays visible when the transient
    /// popover closes for the browser and reopens so the owner can paste the callback code or link.
    @ViewBuilder private var interactiveSignInPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.submittingInteractiveCode {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text("Signing in to \(model.text.name)…")
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
                Button("Cancel") { model.cancelInteractiveSignIn() }
                    .accessibilityIdentifier("MyUsage.\(model.id).cancelSignIn")
            } else if model.interactiveAuthURL != nil {
                Text("Finish signing in with Google in your browser, then paste the code or callback link below.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    interactiveLinkButton("Open Browser", systemImage: "arrow.up.right") {
                        model.openInteractiveAuthURL()
                    }
                    .accessibilityIdentifier("MyUsage.\(model.id).openBrowser")
                    copyLinkButton
                        .accessibilityIdentifier("MyUsage.\(model.id).copyLink")
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Code or callback link")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Paste here", text: $model.interactiveCodeInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(Color.popoverWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.popoverPillRim, lineWidth: 1))
                        .onSubmit { model.submitInteractiveCode() }
                        .accessibilityLabel("Code or callback link")
                        .accessibilityIdentifier("MyUsage.\(model.id).codeField")
                }
                if !model.interactiveCodeError.isEmpty {
                    Text(model.interactiveCodeError)
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button("Continue") { model.submitInteractiveCode() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canSubmitInteractiveCode)
                        .accessibilityIdentifier("MyUsage.\(model.id).submitCode")
                    Button("Cancel") { model.cancelInteractiveSignIn() }
                        .accessibilityIdentifier("MyUsage.\(model.id).cancelSignIn")
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(model.pressProgress ?? model.text.pressProgress)
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
                Button("Cancel") { model.cancelInteractiveSignIn() }
                    .accessibilityIdentifier("MyUsage.\(model.id).cancelSignIn")
            }
        }
        .onChange(of: model.interactiveAuthURL) { copiedAuthLink = false }
        .accessibilityIdentifier("MyUsage.\(model.id).interactiveSignIn")
    }

    /// Copy Link pill with contextual opacity+scale+blur icon cross-fade (`doc.on.doc` -> `checkmark`).
    @ViewBuilder private var copyLinkButton: some View {
        let label = HStack(spacing: 4) {
            Text(copiedAuthLink ? "Copied" : "Copy Link")
            ContextualSwapIcon(active: copiedAuthLink, activeName: "checkmark", inactiveName: "doc.on.doc")
        }
        switch appearance.theme {
        case .liquidGlass:
            Button {
                model.copyInteractiveAuthURL()
                copiedAuthLink = true
            } label: { label }
            .buttonStyle(GlassPillButtonStyle(trailingIcon: true))
        case .classic:
            Button {
                model.copyInteractiveAuthURL()
                copiedAuthLink = true
            } label: { label }
            .controlSize(.small)
        }
    }

    /// Inline masked API-token paste panel for token-authenticated providers (Vercel). Survives popover close/reopen.
    @ViewBuilder private var tokenSignInPanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.submittingToken {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small).accessibilityHidden(true)
                    Text(model.pressProgress ?? "Verifying \(model.text.name) token…")
                }
                .font(.callout)
                .accessibilityElement(children: .combine)
                Button("Cancel") { model.cancelTokenSignIn() }
                    .accessibilityIdentifier("MyUsage.\(model.id).cancelToken")
            } else {
                Text("Create a Vercel API token scoped to Laststance, then paste it below.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                interactiveLinkButton(model.text.signInTitle, systemImage: "arrow.up.right") {
                    model.openTokenSettings()
                }
                .accessibilityIdentifier("MyUsage.\(model.id).openTokenSettings")
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(model.text.name) API token")
                        .font(.caption).foregroundStyle(.secondary)
                    SecureField("Paste token", text: $model.tokenInput)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .padding(.horizontal, 8).padding(.vertical, 6)
                        .background(Color.popoverWell, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.popoverPillRim, lineWidth: 1))
                        .onSubmit { model.submitToken() }
                        .accessibilityLabel("\(model.text.name) API token")
                        .accessibilityIdentifier("MyUsage.\(model.id).tokenField")
                }
                if !model.tokenError.isEmpty {
                    Text(model.tokenError)
                        .font(.caption).foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                HStack(spacing: 8) {
                    Button("Continue") { model.submitToken() }
                        .buttonStyle(.borderedProminent)
                        .disabled(!model.canSubmitToken)
                        .accessibilityIdentifier("MyUsage.\(model.id).submitToken")
                    Button("Cancel") { model.cancelTokenSignIn() }
                        .accessibilityIdentifier("MyUsage.\(model.id).cancelToken")
                }
            }
        }
        .accessibilityIdentifier("MyUsage.\(model.id).tokenSignIn")
    }

    @ViewBuilder private func interactiveLinkButton(_ title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        let label = HStack(spacing: 4) {
            Text(title)
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .accessibilityHidden(true)
        }
        switch appearance.theme {
        case .liquidGlass:
            Button(action: action) { label }.buttonStyle(GlassPillButtonStyle(trailingIcon: true))
        case .classic:
            Button(action: action) { label }.controlSize(.small)
        }
    }

    /// The button a failed press offers, the provider's button and the progress of its press.
    @ViewBuilder private var buttons: some View {
        if model.offersButton || model.offer != nil {
            VStack(alignment: .leading, spacing: 6) {
                // The step a press asked for comes first, as the notice above names it first.
                offeredStep
                if model.offersButton {
                    if model.connected, !model.cards.isEmpty {
                        // Beside a card the button is the quieter of the section's controls; stack cleanly when a long
                        // button+link pair (such as CodeRabbit CLI's) would otherwise overflow the card width.
                        if showsLink {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    quietButton
                                        .fixedSize()
                                        .disabled(model.pressing)
                                        .help(model.text.addHint ?? "")
                                    Spacer(minLength: 8)
                                    dashboardLink(alignTrailing: true)
                                        .fixedSize()
                                }
                                VStack(alignment: .leading, spacing: 6) {
                                    quietButton
                                        .disabled(model.pressing)
                                        .help(model.text.addHint ?? "")
                                    dashboardLink(alignTrailing: false)
                                }
                            }
                        } else {
                            quietButton
                                .disabled(model.pressing)
                                .help(model.text.addHint ?? "")
                        }
                    } else {
                        Button(model.text.button) { model.connect() }
                            .buttonStyle(.borderedProminent).disabled(model.pressing)
                    }
                }
                if let progress = model.pressProgress {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small).accessibilityHidden(true)
                        Text(progress)
                    }
                    .font(.callout)
                    .accessibilityElement(children: .combine)
                }
                // Liquid Glass keeps the hint in the button's tooltip, as design F shows no sentence there.
                if model.connected, appearance.theme == .classic, let hint = model.text.addHint {
                    Text(hint).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    /// The provider's button beside its cards: in Liquid Glass the pill of the link beside it, in Classic a small
    /// system button.
    @ViewBuilder private var quietButton: some View {
        switch appearance.theme {
        case .liquidGlass:
            Button(model.text.button) { model.connect() }.buttonStyle(GlassPillButtonStyle())
        case .classic:
            Button(model.text.button) { model.connect() }.controlSize(.small)
        }
    }

    /// Whether the section shows its link to the service's own page. One route into Chrome at a time: a section
    /// that offers its sign-in page shows no second link.
    private var showsLink: Bool {
        appearance.showsLinks && model.text.dashboardURL != nil && model.connected && model.offer == nil
    }

    /// Whether the link is drawn in the row of the quiet button beside the cards. While the section waits for a
    /// sign-in that row is not drawn, so the link has a row of its own.
    private var linkSharesTheButtonRow: Bool {
        model.offersButton && model.connected && !model.cards.isEmpty
            && !model.waitingForSignIn && !model.interactiveSignInActive && !model.tokenSignInActive
    }

    private var dashboardLink: some View {
        dashboardLink(alignTrailing: false)
    }

    private func dashboardLink(alignTrailing: Bool) -> some View {
        ServiceLink(title: model.text.dashboardTitle, theme: appearance.theme, alignTrailing: alignTrailing) {
            model.openDashboard()
        }
        .accessibilityIdentifier("MyUsage.\(model.id).dashboard")
    }

    /// The button for the step a failed press asked for: the provider's sign-in page, or System Settings.
    @ViewBuilder private var offeredStep: some View {
        switch model.offer {
        case .signIn:
            Button {
                model.signIn()
            } label: {
                HStack(spacing: 4) {
                    Text(model.text.signInTitle)
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
        case .openSystemSettings:
            Button {
                model.openChromeDataSettings()
            } label: {
                HStack(spacing: 4) {
                    Text("Open System Settings")
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10.5, weight: .semibold))
                        .accessibilityHidden(true)
                }
            }
        case nil:
            EmptyView()
        }
    }
}

extension ProviderAccent {
    /// The SwiftUI colour of the accent.
    var color: Color {
        switch self {
        case .blue: return .blue
        case .violet: return .purple
        case .green: return .green
        case .teal: return .teal
        case .orange: return .orange
        case .mint: return .mint
        }
    }

    /// Foreground color for small 10pt badge text inside tinted capsules.
    ///
    /// System `.mint` is bright on macOS Light appearance (~2.1:1 against light surfaces), so Light mode deepens
    /// `.mint` text to an accessible emerald-mint (~5.0:1) while keeping Dark mode vibrant.
    func badgeForeground(for colorScheme: ColorScheme) -> Color {
        if self == .mint, colorScheme == .light {
            return Color(red: 0.0, green: 0.49, blue: 0.46)
        }
        return color
    }
}

/// One account's card: its title, its plan badge, its rows and, when it could not be refreshed, why.
struct QuotaCardView: View {
    let card: QuotaCard
    let problem: QuotaProblem?
    /// The moment countdowns are computed against.
    let clock: Date
    let provider: String
    let button: String
    /// The colour of the card's gauges and badge.
    var accent: ProviderAccent = .blue
    /// Whether meter gauges and percentage labels show consumed (`.used`) or remaining (`.remaining`) share.
    var gaugeMode: PopoverAppearance.GaugeMode = .used
    /// Passed through to spend charts so each popover open resets hover selection to peak spend.
    var visitID: Int = 0
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            // A card without a title, a badge and a state, such as Muse's when the plan is not known, has no title row.
            if !card.title.isEmpty || !(card.badge ?? "").isEmpty || problem != nil {
                HStack(spacing: 6) {
                    Text(card.title)
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .opacity(Self.opacity(of: problem))
                    // The state of a card that could not be refreshed stands beside its title at full strength, so
                    // that eye and VoiceOver meet it before the amounts.
                    if problem != nil {
                        Text(Self.notRefreshed)
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(.orange)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                            .fixedSize()
                    }
                    Spacer(minLength: 4)
                    if let badge = card.badge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10, weight: .semibold)).foregroundStyle(accent.badgeForeground(for: colorScheme))
                            .lineLimit(1)
                            .padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Capsule().fill(accent.color.opacity(0.14)))
                            .fixedSize()
                            .opacity(Self.opacity(of: problem))
                    }
                }
            }
            // The line that tells two cards with one title apart has a line of its own, so that a long title does
            // not cut it short.
            if let subtitle = card.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 11)).foregroundStyle(.secondary)
                    .lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .opacity(Self.opacity(of: problem))
            }
            // What to do and the date of the last reading come before the amounts they speak about.
            if let problem {
                Text(ProviderModel.caption(for: problem, provider: provider, button: button))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Last reading \(card.retrieved.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 6) {
                ForEach(Array(card.lines.enumerated()), id: \.offset) { _, line in
                    row(line)
                }
            }
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("MyUsage.card.\(card.id)")
    }

    @ViewBuilder private func row(_ line: QuotaLine) -> some View {
        switch line {
        case .meter(let label, let usedPercent, let value, let ends, let kind, let idleChip, let recent):
            let countdown = ends.map { end -> String in
                if problem != nil, end <= clock {
                    return kind == .credit ? "ended" : "reset"
                }
                return Quota.countdown(to: end, now: clock)
            }
            let shownValue = gaugeMode.displayedMeterValue(value, usedPercent: usedPercent)
            let showPercent = PopoverAppearance.GaugeMode.showsCompanionPercent(for: value)
            // Which day is today is decided here, so that a card read last night does not call that day today.
            let today = recent?.spend(daysBack: 0, now: clock)
            let yesterday = recent?.spend(daysBack: 1, now: clock)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    // The label takes what the value leaves. A long name gets a second line before it is cut short.
                    Text(label).lineLimit(2).truncationMode(.tail)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(shownValue).monospacedDigit().lineLimit(1).fontWeight(.medium)
                }
                .font(.system(size: 12))
                HStack(spacing: 8) {
                    UsageGauge(usedPercent: usedPercent,
                               tint: tint(Quota.barTint(usedPercent: usedPercent, kind: kind)),
                               mode: gaugeMode, todayPercent: today?.percent ?? 0,
                               yesterdayPercent: yesterday?.percent ?? 0)
                    // Pure percentage and bounded-count rows already display their share; currency/token balances show
                    // the share beside their gauge so Used and Remaining modes stay unambiguous.
                    if showPercent {
                        Text(gaugeMode.percentLabel(usedPercent: usedPercent)).monospacedDigit().lineLimit(1)
                            .foregroundStyle(.secondary)
                    }
                    if let countdown {
                        CountdownChip(text: countdown,
                                      tint: Quota.countdownTint(usedPercent: usedPercent, ends: ends, kind: kind,
                                                                now: clock))
                    } else if let idleChip, !idleChip.isEmpty {
                        // Show the rolling window badge (such as "5h window") when an unused bucket has no active reset time yet.
                        CountdownChip(text: idleChip, tint: .normal)
                    }
                }
                .font(.system(size: 11))
            }
            // Dim non-chart rows when stale; SpendBarLineChartView handles its own single-pass dimming.
            .opacity(Self.opacity(of: problem))
            .modifier(SpendReadoutSource(spend: SpendReadout.Spend(today: today?.value, yesterday: yesterday?.value,
                                                                  through: recent?.through), visitID: visitID))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Self.spokenMeter(label: label, usedPercent: usedPercent, value: value,
                                                 countdown: countdown, idleChip: idleChip, kind: kind, mode: gaugeMode,
                                                 today: today?.value, yesterday: yesterday?.value,
                                                 through: recent?.through.map(SpendReadout.time)))
        case .amount(let label, let value, let ends):
            let displayValue = ends.map { end -> String in
                if problem != nil, end <= clock { return "reset" }
                return Quota.countdown(to: end, now: clock)
            } ?? value
            HStack(spacing: 8) {
                Text(label).lineLimit(1)
                Spacer(minLength: 4)
                Text(displayValue).monospacedDigit().lineLimit(1)
            }
            .font(.system(size: 12))
            .opacity(Self.opacity(of: problem))
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(label), \(displayValue)")
        case .spendChart(let chart):
            SpendBarLineChartView(chart: chart, dimmed: problem != nil, visitID: visitID)
        }
    }

    /// The state beside the title of a card that could not be refreshed.
    static let notRefreshed = "Not refreshed"

    /// How strongly a card's title and rows are drawn: fully while the card reads, at 60 % once it could not be
    /// refreshed, as the CodeRabbit section draws a reading it can no longer refresh.
    static func opacity(of problem: QuotaProblem?) -> Double {
        problem == nil ? 1 : 0.6
    }

    /// What VoiceOver says for one meter row, which it reads as a single element.
    ///
    /// Rows whose value is money or tokens (rather than a pure percentage or count) include the active gauge mode's
    /// percentage share. A credit ends, an allowance resets.
    ///
    /// - Parameters:
    ///   - value: The row's stored value text, such as `$50.00 left` or `9% used`.
    ///   - countdown: The row's countdown text, or `nil` when the row has no end.
    ///   - mode: Whether percentage wording reflects consumed (`.used`) or remaining (`.remaining`) share.
    ///   - today: The account's cost of today, which the eye reads by pointing at the row.
    ///   - yesterday: The account's cost of yesterday.
    ///   - through: The time until which the service had counted, read only after an amount.
    static func spokenMeter(label: String, usedPercent: Double, value: String, countdown: String?,
                            idleChip: String? = nil, kind: MeterKind, mode: PopoverAppearance.GaugeMode = .used,
                            today: String? = nil, yesterday: String? = nil, through: String? = nil) -> String {
        let shownValue = mode.displayedMeterValue(value, usedPercent: usedPercent)
        let percentSuffix = PopoverAppearance.GaugeMode.showsCompanionPercent(for: value)
            ? ", \(mode.percentLabel(usedPercent: usedPercent))"
            : ""
        let timeSuffix: String
        if let countdown {
            switch countdown {
            case "now":
                timeSuffix = kind == .credit ? ", ends now" : ", resets now"
            case "ended", "reset":
                timeSuffix = ", \(countdown)"
            default:
                timeSuffix = kind == .credit ? ", ends in \(countdown)" : ", resets in \(countdown)"
            }
        } else if let idleChip, !idleChip.isEmpty {
            timeSuffix = ", \(idleChip)"
        } else {
            timeSuffix = ""
        }
        var spendSuffix = (today.map { ", today \($0)" } ?? "") + (yesterday.map { ", yesterday \($0)" } ?? "")
        if !spendSuffix.isEmpty, let through { spendSuffix += ", as of \(through)" }
        return "\(label), \(shownValue)\(percentSuffix)\(timeSuffix)\(spendSuffix)"
    }

    /// The gauge's colour: the provider's own unless the meter warns.
    private func tint(_ tint: Quota.Tint) -> Color {
        switch tint {
        case .normal: return accent.color
        case .warning: return .orange
        case .critical: return .red
        }
    }
}

/// The time left on a small capsule, orange or red when the meter warns, as the urgent chip of the design.
private struct CountdownChip: View {
    let text: String
    let tint: Quota.Tint

    var body: some View {
        Text(text).monospacedDigit().lineLimit(1)
            .padding(.horizontal, 6).padding(.vertical, 1)
            .foregroundStyle(foreground)
            .background(Capsule().fill(background))
    }

    private var foreground: Color {
        switch tint {
        case .normal: return .secondary
        case .warning: return .orange
        case .critical: return .red
        }
    }

    private var background: Color {
        switch tint {
        case .normal: return Color.primary.opacity(0.07)
        case .warning: return Color.orange.opacity(0.18)
        case .critical: return Color.red.opacity(0.18)
        }
    }
}

/// The panel that names the coloured parts of a credit's gauge: the account's cost of today and yesterday.
///
/// A row publishes it with ``SpendReadoutSource`` while the pointer is over it, and ``PopoverView`` draws the one
/// published over the sections. It is no system tooltip, because that appears only after a delay and shows no colour.
struct SpendReadout: View {
    /// What a row says about the last two days.
    struct Spend: Equatable {
        /// The amount of the day, or `nil` when the reading does not cover it any more.
        var today: String?
        var yesterday: String?
        /// Until when the service had counted.
        var through: Date?
    }

    /// More than the panel's height with all three lines, for the choice between below and above the row.
    static let room: CGFloat = 72

    let spend: Spend
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // The last line is a row of the grid too, so that the amounts end at the panel's edge and not in its middle.
        Grid(alignment: .leading, horizontalSpacing: 0, verticalSpacing: 3) {
            if let today = spend.today { row("Today", today, .spendToday(for: colorScheme)) }
            if let yesterday = spend.yesterday { row("Yesterday", yesterday, .spendYesterday(for: colorScheme)) }
            if let through = spend.through {
                GridRow {
                    Text("Whole account, as of \(Self.time(through))")
                        .font(.system(size: 11)).monospacedDigit().foregroundStyle(.secondary)
                        .gridCellColumns(2)
                }
            }
        }
        .font(.system(size: 12))
        .fixedSize()
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.popoverPillRim, lineWidth: 1))
        .shadow(color: .black.opacity(0.25), radius: 8, y: 3)
        // The row says the amounts itself.
        .accessibilityHidden(true)
    }

    private func row(_ day: String, _ amount: String, _ color: Color) -> some View {
        GridRow {
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(day)
            }
            Text(amount).monospacedDigit().fontWeight(.medium).padding(.leading, 10)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    /// The time of day, with the date in front when it is not today's.
    static func time(_ moment: Date) -> String {
        moment.formatted(date: Calendar.current.isDateInToday(moment) ? .omitted : .abbreviated, time: .shortened)
    }
}

/// Carries the readout of the row under the pointer, and where that row is, up to ``PopoverView``.
struct SpendReadoutKey: PreferenceKey {
    static let defaultValue: (spend: SpendReadout.Spend, row: Anchor<CGRect>)? = nil

    static func reduce(value: inout (spend: SpendReadout.Spend, row: Anchor<CGRect>)?,
                       nextValue: () -> (spend: SpendReadout.Spend, row: Anchor<CGRect>)?) {
        value = value ?? nextValue()
    }
}

/// Publishes a row's ``SpendReadout`` while the pointer is anywhere over the row: the gauge alone is only 6 pt high.
private struct SpendReadoutSource: ViewModifier {
    let spend: SpendReadout.Spend
    /// Changes with every opening of the popover.
    let visitID: Int
    @State private var hovered = false

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
            // A popover that closes under the pointer never reports that the pointer left.
            .onChange(of: visitID) { hovered = false }
            .anchorPreference(key: SpendReadoutKey.self, value: .bounds) { row in
                // A row of another provider, or a reading older than yesterday, has nothing to name.
                hovered && (spend.today ?? spend.yesterday) != nil ? (spend, row) : nil
            }
    }
}
