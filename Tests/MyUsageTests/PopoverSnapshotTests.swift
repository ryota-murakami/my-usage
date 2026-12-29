import AppKit
import SwiftUI
import XCTest
@testable import MyUsage

/// Draws the popover in every state to PNG files, for pull request screenshots.
///
/// It exists because the real app can only reach most states with a real sign-in, Keychain prompt or network
/// failure. Here a scripted session puts the CodeRabbit model into each state, scripted sources do the same for
/// the Claude Console and Muse, and the real `PopoverView` is drawn off screen with synthetic numbers and fake
/// identities. Nothing on the screen is captured.
///
/// It is skipped unless `MYUSAGE_SNAPSHOT_DIR` names a folder:
/// `MYUSAGE_SNAPSHOT_DIR=/tmp/myusage-shots swift test --filter PopoverSnapshotTests`
@MainActor final class PopoverSnapshotTests: XCTestCase {
    /// The moment every snapshot is taken at, so retrieval dates are the same in each run.
    private let moment = Date(timeIntervalSince1970: 1_795_859_520)

    /// A week of synthetic review activity: quiet days, one day that hit the rate limit and one with credits.
    private var chart: ActivityReading {
        let days = [("2026-11-21", 1, 0, 0), ("2026-11-22", 7, 7, 0), ("2026-11-23", 4, 0, 0), ("2026-11-24", 9, 0, 2),
                    ("2026-11-25", 3, 0, 0), ("2026-11-26", 6, 1, 0), ("2026-11-27", 2, 0, 0), ("2026-11-28", 22, 0, 0)]
        return ActivityReading(period: "Nov 21, 2026 at 18:51 – Nov 28, 2026 at 18:51 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                               days: days.map { UsageDay(date: $0.0, within: $0.1, limited: $0.2, credits: $0.3) })
    }

    /// A reading in a band with an upper bound: "45 out of 50 reviews used".
    private var bounded: CodeRabbitUsage.UsageReading {
        CodeRabbitUsage.UsageReading(
            refill: .bounded(hourly: 10, used: 45, threshold: 50, percent: 90, observed: moment,
                             observedText: "Nov 28, 2026 at 18:51"),
            activity: chart)
    }

    /// The owner every scripted reading belongs to.
    private let enrolled = SessionStatus(enrolled: true, owner: "github:1001",
                                         signedInUntil: Date(timeIntervalSince1970: 1_796_058_960))

    /// Builds a model on its own preferences whose session and pauses the scenario controls.
    private func makeModel(_ session: ControlledSession) -> UsageModel {
        let defaults = isolatedDefaults()
        let now = moment
        return UsageModel(session: session, defaults: defaults, now: { now },
                          cacheFailureDirectory: testCacheDirectory(for: defaults),
                          openInChrome: { _ in .opened },
                          // The wait never gets to its first look, so a waiting popover stays as it is.
                          pause: { _ in try? await Task.sleep(nanoseconds: 3_600_000_000_000) }, version: "1.2.0",
                          recordDiagnostic: { _ in })
    }

    /// Completes the read the model just started and waits until its result is on the model.
    private func finish(_ read: Task<Void, Never>, of session: ControlledSession, with outcome: UsageOutcome,
                        status: SessionStatus? = nil) async {
        // The read reaches the session on a later turn of the main actor.
        while session.pendingCount == 0 { await Task.yield() }
        session.complete(outcome, status: status)
        await read.value
    }

    /// Puts a verified reading on the model, as a visit that ended in the Ready state would.
    private func showReading(_ reading: CodeRabbitUsage.UsageReading, on model: UsageModel,
                             session: ControlledSession) async {
        model.willOpen()
        model.didShow()
        await finish(model.refresh(), of: session,
                     with: .ready(reading: reading, account: "github:1001", organization: "laststance"), status: enrolled)
    }

    /// Two Claude Console accounts with fake identities: one that owes 44 cents and has an untouched
    /// subscription grant, and one with bought credit and a grant in its last three days, which spent $24.60 today and
    /// $9.15 yesterday.
    private var consoleCards: [QuotaCard] {
        let untouched = ClaudeConsole.Credits(amount: -44, currency: "USD", exponent: 2, grants: [
            ClaudeConsole.Grant(name: "API credit (Ultra)", granted: 20_000, remaining: 20_000,
                                ends: Date(timeIntervalSince1970: 1_797_379_200), promotional: true)])
        let partlyUsed = ClaudeConsole.Credits(amount: 18_725, currency: "USD", exponent: 2, grants: [
            ClaudeConsole.Grant(name: "API credit (Max)", granted: 20_000, remaining: 12_475,
                                ends: Date(timeIntervalSince1970: 1_796_040_000), promotional: true),
            ClaudeConsole.Grant(name: "Purchased credit", granted: 10_000, remaining: 6_250,
                                ends: Date(timeIntervalSince1970: 1_809_129_600), promotional: false)])
        let costs = ClaudeConsole.Costs(hours: [.init(start: moment.addingTimeInterval(-3_600), cents: 2_460),
                                                .init(start: moment.addingTimeInterval(-86_400), cents: 915)],
                                        through: moment.addingTimeInterval(-2_400))
        return [ClaudeConsole.card(id: "fake-org-1", title: "fake-owner@example.invalid", credits: untouched, now: moment),
                ClaudeConsole.card(id: "fake-org-2", title: "fake-second@example.invalid", credits: partlyUsed, costs: costs,
                                   now: moment)]
    }

    /// A Muse card of a free plan: 9 % of the week used, reset in three days.
    private var museCard: QuotaCard {
        MuseUsage.card(MuseUsage.Subscription(percentUsed: 9, resetsAt: Date(timeIntervalSince1970: 1_796_126_400),
                                              plan: "Free", tokensLeft: nil), now: moment)
    }

    /// A model of a further provider on a scripted source, showing what that source has on record.
    private func makeProvider(_ text: ProviderText, _ source: ControlledSource) async -> ProviderModel {
        let now = moment
        let model = ProviderModel(source: source, text: text, now: { now }, openInChrome: { _ in .opened },
                                  openSettings: { _ in true }, version: "1.3.0", recordDiagnostic: { _ in })
        await model.restore().value
        return model
    }

    /// The two further providers with these cards and problems on record, on a screen of the given height.
    private func makeHub(console: [QuotaCard] = [], consoleProblems: [String: QuotaProblem] = [:],
                         muse: QuotaCard? = nil, museProblem: QuotaProblem? = nil,
                         visibleHeight: CGFloat = 1_116) async -> (ProviderHub, ControlledSource, ControlledSource) {
        let consoleSource = ControlledSource(ProviderSnapshot(cards: console, problems: consoleProblems,
                                                              connected: !console.isEmpty))
        let museSource = ControlledSource(ProviderSnapshot(
            cards: muse.map { [$0] } ?? [], problems: museProblem.map { ["muse": $0] } ?? [:], connected: muse != nil))
        let hub = ProviderHub(models: [await makeProvider(ClaudeConsole.text, consoleSource),
                                       await makeProvider(MuseUsage.text, museSource)])
        hub.visibleHeight = visibleHeight
        return (hub, consoleSource, museSource)
    }

    /// Two Antigravity cards as `agy usage --json` draws them: the Gemini models at 41 % left and the Claude and GPT
    /// models with an unused five-hour limit (no reset countdown).
    private var antigravityCards: [QuotaCard] {
        let groups = [
            AntigravityUsage.Group(id: "gemini", name: "Gemini Models", buckets: [
                AntigravityUsage.Bucket(metricID: "gemini-weekly", window: .weekly, label: "Weekly", remaining: 0.41,
                                        resets: moment.addingTimeInterval(4 * 86_400 + 5 * 3_600)),
                AntigravityUsage.Bucket(metricID: "gemini-5h", window: .fiveHour, label: "5-hour", remaining: 0.99,
                                        resets: moment.addingTimeInterval(3 * 3_600 + 12 * 60))]),
            AntigravityUsage.Group(id: "3p", name: "Claude and GPT models", buckets: [
                AntigravityUsage.Bucket(metricID: "3p-weekly", window: .weekly, label: "Weekly", remaining: 0.5,
                                        resets: moment.addingTimeInterval(4 * 86_400 + 9 * 3_600)),
                AntigravityUsage.Bucket(metricID: "3p-5h", window: .fiveHour, label: "5-hour", remaining: 1, resets: nil)])]
        return groups.map { AntigravityUsage.card($0, now: moment) }
    }

    /// Three Antigravity cards including the optional Gemini 4 Argon weekly bucket.
    private var antigravityCardsWithArgon: [QuotaCard] {
        let argon = AntigravityUsage.Group(id: "argon", name: "Gemini 4 Argon", buckets: [
            AntigravityUsage.Bucket(metricID: "gemini-argon-wtu-weekly", window: .weekly, label: "Argon Weekly",
                                    remaining: 0.65, resets: moment.addingTimeInterval(5 * 86_400 + 2 * 3_600))])
        return [antigravityCards[0], AntigravityUsage.card(argon, now: moment), antigravityCards[1]]
    }

    /// The three further providers, Antigravity last, on a screen of the given height.
    private func makeHubWithAntigravity(console: [QuotaCard], muse: QuotaCard, antigravity: [QuotaCard],
                                        antigravityProblem: QuotaProblem? = nil) async -> ProviderHub {
        let (base, _, _) = await makeHub(console: console, muse: muse)
        let problems = Dictionary(uniqueKeysWithValues: antigravity.compactMap { card in antigravityProblem.map { (card.id, $0) } })
        let source = ControlledSource(ProviderSnapshot(cards: antigravity, problems: problems, connected: !antigravity.isEmpty))
        let hub = ProviderHub(models: base.models + [await makeProvider(AntigravityUsage.text, source)])
        hub.visibleHeight = 1_116
        return hub
    }

    /// Presses a provider's button and lets the press end in the given result.
    private func pressButton(of model: ProviderModel, source: ControlledSource, showing snapshot: ProviderSnapshot,
                             result: ConnectResult) async {
        let pressed = model.connect()
        // The press reaches the source on a later turn of the main actor.
        while source.pendingConnects == 0 { await Task.yield() }
        source.finishConnect(ProviderOutcome(snapshot: snapshot, events: [], result: result))
        await pressed.value
    }

    /// Synthetic Vercel cards matching live Laststance Pro + Marketplace (Neon/Upstash) + AI Gateway Free tier.
    private var vercelCards: [QuotaCard] {
        let start = Date(timeIntervalSince1970: 1_795_593_600) // Nov 25 PST
        let end = Date(timeIntervalSince1970: 1_798_185_600)   // Dec 25 PST
        let team = VercelUsage.TeamInfo(
            id: "team_laststance_fake", slug: "laststance", name: "Laststance", plan: "pro",
            periodStart: start, periodEnd: end, includedCreditUSD: 20.0
        )
        let d1 = Date(timeIntervalSince1970: 1_795_680_000)
        let d2 = Date(timeIntervalSince1970: 1_795_766_400)
        let d3 = Date(timeIntervalSince1970: 1_795_852_800)
        let charges: [VercelUsage.FocusCharge] = [
            .init(billedCost: 20.0, effectiveCost: 20.0, chargeCategory: "Purchase",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Pro Plan", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: start, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 3.10, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Fluid Active CPU", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: d1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 5.40, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Fluid Active CPU", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: d2, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 3.80, chargeCategory: "Usage",
                  serviceProviderName: "Vercel", publisherName: "Vercel", serviceCategory: nil,
                  xServiceCategory: nil, serviceName: "Fast Data Transfer", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: d3, billingCurrency: "USD"),
            .init(billedCost: 2.60, effectiveCost: 2.60, chargeCategory: "Usage",
                  serviceProviderName: "Neon", publisherName: "Neon", serviceCategory: "Databases",
                  xServiceCategory: nil, serviceName: "Neon Compute", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: d1, billingCurrency: "USD"),
            .init(billedCost: 1.90, effectiveCost: 1.90, chargeCategory: "Usage",
                  serviceProviderName: "Neon", publisherName: "Neon", serviceCategory: "Databases",
                  xServiceCategory: nil, serviceName: "Neon Compute", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: d3, billingCurrency: "USD"),
            .init(billedCost: 1.25, effectiveCost: 1.25, chargeCategory: "Usage",
                  serviceProviderName: "Upstash", publisherName: "Upstash", serviceCategory: "Databases",
                  xServiceCategory: nil, serviceName: "Upstash Redis", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: d2, billingCurrency: "USD"),
            .init(billedCost: 0.75, effectiveCost: 0.75, chargeCategory: "Usage",
                  serviceProviderName: "Upstash", publisherName: "Upstash", serviceCategory: "Databases",
                  xServiceCategory: nil, serviceName: "Upstash Redis", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: d3, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 0.28, chargeCategory: "Usage",
                  serviceProviderName: "Anthropic", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway", skuID: "ai_gateway_claude", chargeDescription: nil,
                  chargePeriodStart: d2, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 0.42, chargeCategory: "Usage",
                  serviceProviderName: "OpenAI", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway", skuID: "ai_gateway_openai", chargeDescription: nil,
                  chargePeriodStart: d3, billingCurrency: "USD")
        ]
        let summary = VercelUsage.summarize(charges, periodStart: start, periodEnd: end, now: moment)
        let credits = VercelUsage.AIGatewayCredits(balance: 4.30, totalUsed: 0.70)
        return VercelUsage.cards(team: team, summary: summary, aiCredits: credits,
                                 installedIntegrations: ["Neon", "Upstash"], now: moment)
    }

    /// Synthetic Vercel cards with AI Gateway Paid credits and calm $0 Marketplace state.
    private var vercelPaidCards: [QuotaCard] {
        let start = Date(timeIntervalSince1970: 1_795_593_600)
        let end = Date(timeIntervalSince1970: 1_798_185_600)
        let team = VercelUsage.TeamInfo(
            id: "team_laststance_fake", slug: "laststance", name: "Laststance", plan: "pro",
            periodStart: start, periodEnd: end, includedCreditUSD: 20.0
        )
        let d2 = Date(timeIntervalSince1970: 1_795_766_400)
        let d3 = Date(timeIntervalSince1970: 1_795_852_800)
        let charges: [VercelUsage.FocusCharge] = [
            .init(billedCost: 25.0, effectiveCost: 25.0, chargeCategory: "Purchase",
                  serviceProviderName: "Vercel", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway Credits", skuID: "ai_gateway_credits", chargeDescription: nil,
                  chargePeriodStart: d2, billingCurrency: "USD"),
            .init(billedCost: 3.10, effectiveCost: 3.10, chargeCategory: "Usage",
                  serviceProviderName: "Anthropic", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway", skuID: "ai_gateway_claude", chargeDescription: nil,
                  chargePeriodStart: d2, billingCurrency: "USD"),
            .init(billedCost: 4.40, effectiveCost: 4.40, chargeCategory: "Usage",
                  serviceProviderName: "OpenAI", publisherName: "Vercel",
                  serviceCategory: "AI and Machine Learning", xServiceCategory: "AI Gateway",
                  serviceName: "AI Gateway", skuID: "ai_gateway_openai", chargeDescription: nil,
                  chargePeriodStart: d3, billingCurrency: "USD")
        ]
        let summary = VercelUsage.summarize(charges, periodStart: start, periodEnd: end, now: moment)
        let credits = VercelUsage.AIGatewayCredits(balance: 17.50, totalUsed: 7.50)
        return VercelUsage.cards(team: team, summary: summary, aiCredits: credits,
                                 installedIntegrations: ["Neon", "Upstash"], now: moment)
    }

    /// Draws the popover for a model, and for the further providers of `hub`, into `<folder>/<name>.png`.
    private func snapshot(_ model: UsageModel, hub: ProviderHub? = nil, named name: String, in folder: URL,
                          dark: Bool = false, theme: PopoverAppearance.Theme = .liquidGlass,
                          gaugeMode: PopoverAppearance.GaugeMode = .used,
                          sectionOrder: [String] = []) throws {
        _ = NSApplication.shared
        // A look that saves nothing. The frosted blur needs a live window behind it, so the images draw the tint.
        let appearance = PopoverAppearance(defaults: nil)
        appearance.theme = theme
        appearance.frosted = false
        appearance.opacity = 0.85
        appearance.gaugeMode = gaugeMode
        if !sectionOrder.isEmpty { appearance.sectionOrder = sectionOrder }
        try draw(PopoverView(model: model, hub: hub ?? ProviderHub(), appearance: appearance)
                    .background(Color(nsColor: .windowBackgroundColor)), named: name, in: folder, dark: dark)
    }

    /// Draws a view off screen at the size it asks for, into `<folder>/<name>.png`.
    private func draw(_ view: some View, named name: String, in folder: URL, dark: Bool) throws {
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 350, height: 400),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.contentView = hosting
        // SwiftUI lays out and draws over a few turns of the run loop.
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        hosting.frame = NSRect(origin: .zero, size: hosting.fittingSize)
        window.setContentSize(hosting.fittingSize)
        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try png.write(to: folder.appendingPathComponent(name + ".png"))
    }

    // Value: protects=every state of the popover, the Claude Console and Muse sections included, can be
    //   reached through the models and drawn to an image for review; fails_when=a state can no longer be
    //   reached, or drawing it traps; why_new=seven images for the new sections; seam=none;
    //   no_claim=what the images show (the test counts them and a person reads them), and nothing at all when
    //   MYUSAGE_SNAPSHOT_DIR is unset, where the test is skipped
    func testDrawsThePopoverInEveryStateForPullRequestScreenshots() async throws {
        // Arrange
        let environment = ProcessInfo.processInfo.environment
        guard let path = environment["MYUSAGE_SNAPSHOT_DIR"], !path.isEmpty else {
            throw XCTSkip("Set MYUSAGE_SNAPSHOT_DIR to a folder to draw the popover states.")
        }
        let folder = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let notEnrolled = SessionStatus(enrolled: false, owner: nil, signedInUntil: nil)

        // Act: first launch, and the read that Use Chrome Sign-In starts.
        let firstSession = ControlledSession(launchStatus: notEnrolled)
        let first = makeModel(firstSession)
        first.willOpen()
        try snapshot(first, named: "01-first-launch", in: folder)
        let press = first.useChromeSignIn()
        while firstSession.pendingCount == 0 { await Task.yield() }
        try snapshot(first, named: "02-reading-sign-in", in: folder)
        await finish(press, of: firstSession, with: .noSignIn,
                     status: SessionStatus(enrolled: true, owner: nil, signedInUntil: nil))
        try snapshot(first, named: "03-no-sign-in", in: folder)
        await first.signInToCodeRabbit().value
        try snapshot(first, named: "04-waiting-for-sign-in", in: folder)

        // Act: the three forms of a verified reading.
        let readySession = ControlledSession(launchStatus: enrolled)
        let ready = makeModel(readySession)
        await showReading(bounded, on: ready, session: readySession)
        try snapshot(ready, named: "05-ready", in: folder)
        try snapshot(ready, named: "06-ready-dark", in: folder, dark: true)

        let openSession = ControlledSession(launchStatus: enrolled)
        let open = makeModel(openSession)
        await showReading(CodeRabbitUsage.UsageReading(
            refill: .openEnded(hourly: 1, used: 84, observed: moment, observedText: "Nov 28, 2026 at 18:51"),
            activity: chart), on: open, session: openSession)
        try snapshot(open, named: "07-ready-open-ended-band", in: folder)

        let quietSession = ControlledSession(launchStatus: enrolled)
        let quiet = makeModel(quietSession)
        let noDays = ActivityReading(period: chart.period, timezone: "Asia/Tokyo",
                                     days: chart.days.map { UsageDay(date: $0.date, within: 0, limited: 0, credits: 0) })
        await showReading(CodeRabbitUsage.UsageReading(refill: .noActivity, activity: noDays),
                          on: quiet, session: quietSession)
        try snapshot(quiet, named: "08-ready-no-activity", in: folder)

        // Act: each state a later read can end in, with a verified reading already saved.
        let outcomes: [(String, UsageOutcome)] = [
            ("09-sign-in-expired", .signInExpired),
            ("10-permission-needed", .permissionNeeded),
            ("11-different-account", .differentAccount(.anotherAccount)),
            ("29-different-organization-chrome-data-blocked",
             .differentAccount(.anotherOrganization, chromeDataBlocked: true)),
            ("30-two-accounts", .differentAccount(.twoAccounts)),
            ("31-numbers-still-updating", .formatChanged(rule: "current_record_date")),
            ("12-format-changed", .formatChanged(rule: "band_label")),
            ("13-unavailable", .unavailable(status: "503", retryAfter: nil)),
            ("14-offline", .offline),
            ("15-unexpected", .unexpected(code: "chrome:load_failed")),
            ("16-chrome-data-blocked", .chromeDataBlocked)
        ]
        for (name, outcome) in outcomes {
            let session = ControlledSession(launchStatus: enrolled)
            let model = makeModel(session)
            await showReading(bounded, on: model, session: session)
            await finish(model.refresh(), of: session, with: outcome)
            try snapshot(model, named: name, in: folder)
        }

        // Act: the same block at the first press, before any read got through.
        let blockedSession = ControlledSession(launchStatus: notEnrolled)
        let blocked = makeModel(blockedSession)
        await finish(blocked.useChromeSignIn(), of: blockedSession, with: .chromeDataBlocked, status: notEnrolled)
        try snapshot(blocked, named: "17-chrome-data-blocked-first-press", in: folder)
        let failedSession = ControlledSession(launchStatus: notEnrolled)
        let failed = makeModel(failedSession)
        await finish(failed.useChromeSignIn(), of: failedSession, with: .unexpected(code: "chrome:load_failed"),
                     status: notEnrolled)
        try snapshot(failed, named: "32-unexpected-before-first-sign-in", in: folder)

        // Act: the Claude Console and Muse under a CodeRabbit reading, before their first press and with numbers.
        let (untouched, _, _) = await makeHub()
        try snapshot(ready, hub: untouched, named: "18-providers-before-first-press", in: folder)
        let (connected, _, _) = await makeHub(console: consoleCards, muse: museCard)
        try snapshot(ready, hub: connected, named: "19-providers-ready", in: folder)
        try snapshot(ready, hub: connected, named: "20-providers-ready-dark", in: folder, dark: true)
        // The two themes of the … menu side by side, for the pull request of the 2026-12-01 design.
        try snapshot(ready, hub: connected, named: "27-classic-light", in: folder, theme: .classic)
        try snapshot(ready, hub: connected, named: "28-classic-dark", in: folder, dark: true, theme: .classic)

        // Act: one account whose sign-in ended beside one that still reads, and a Muse that changed its data.
        let (stale, _, _) = await makeHub(console: consoleCards, consoleProblems: ["fake-org-2": .signInEnded],
                                          muse: museCard, museProblem: .formatChanged(rule: "muse_action"))
        try snapshot(ready, hub: stale, named: "21-providers-need-attention", in: folder)

        // Act: what a press comes to: two accounts added with one sign-in unchecked, and no Muse sign-in found.
        let (pressed, consoleSource, museSource) = await makeHub()
        await pressButton(of: pressed.models[0], source: consoleSource,
                          showing: ProviderSnapshot(cards: consoleCards, problems: [:], connected: true),
                          result: .added(count: 2, overLimit: 0, unchecked: 1))
        await pressButton(of: pressed.models[1], source: museSource, showing: ProviderSnapshot(), result: .noSignIn)
        try snapshot(ready, hub: pressed, named: "22-providers-after-a-press", in: folder)

        // Act: a press that found no sign-in, now waiting for the owner to sign in in Chrome.
        let (awaiting, awaitingConsole, _) = await makeHub()
        awaitingConsole.setStamp("before")
        await pressButton(of: awaiting.models[0], source: awaitingConsole, showing: ProviderSnapshot(), result: .noSignIn)
        while !awaiting.models[0].waitingForSignIn { await Task.yield() }
        try snapshot(ready, hub: awaiting, named: "33-providers-waiting-for-sign-in", in: folder)

        // Act: the same wait beside an account already shown, where the link to the Console keeps a row of its own.
        let (awaitingBeside, besideConsole, _) = await makeHub(console: [consoleCards[0]])
        besideConsole.setStamp("before")
        await pressButton(of: awaitingBeside.models[0], source: besideConsole,
                          showing: ProviderSnapshot(cards: [consoleCards[0]], problems: [:], connected: true),
                          result: .noSignIn)
        while !awaitingBeside.models[0].waitingForSignIn { await Task.yield() }
        try snapshot(ready, hub: awaitingBeside, named: "34-providers-waiting-beside-an-account", in: folder)

        // Act: eight accounts on a screen 700 pt high, where the sections scroll under the title.
        let many = (1...8).map { index -> QuotaCard in
            var card = consoleCards[index % 2]
            card = QuotaCard(id: "fake-org-\(index)", title: "fake-account-\(index)@example.invalid", badge: card.badge,
                             lines: card.lines, retrieved: card.retrieved)
            return card
        }
        let (crowded, _, _) = await makeHub(console: many, muse: museCard, visibleHeight: 700)
        try snapshot(ready, hub: crowded, named: "23-providers-eight-accounts-scroll", in: folder)

        // Act: a new installation, where each of the three sections waits for its first press.
        let newSession = ControlledSession(launchStatus: notEnrolled)
        let new = makeModel(newSession)
        new.willOpen()
        let (waiting, _, _) = await makeHub()
        try snapshot(new, hub: waiting, named: "24-new-installation-all-sections", in: folder)

        // Act: a Remove whose sign-in the Keychain kept, so the account stays and the section says so.
        let (refused, refusingSource, _) = await makeHub(console: consoleCards, muse: museCard)
        refusingSource.keepSignIns(reporting: ProviderEvent(account: 2, code: .unexpected,
                                                            detail: "error=keychain:delete:-25244"))
        await refused.models[0].remove("fake-org-2").value
        try snapshot(ready, hub: refused, named: "25-providers-removal-kept-by-the-keychain", in: folder)

        // Act: a Muse that holds a sign-in and has no card it can show, which only a press brings back.
        let cardless = ProviderHub(models: [
            await makeProvider(ClaudeConsole.text, ControlledSource(ProviderSnapshot(cards: consoleCards, problems: [:],
                                                                                     connected: true))),
            await makeProvider(MuseUsage.text, ControlledSource(ProviderSnapshot(cards: [], problems: [:], connected: true)))
        ])
        cardless.visibleHeight = 1_116
        try snapshot(ready, hub: cardless, named: "26-providers-muse-connected-without-a-card", in: folder)

        // Act: Antigravity under the Console and Muse, with numbers, CLI missing, interactive OAuth paste, and Argon Weekly.
        let withAntigravity = await makeHubWithAntigravity(console: consoleCards, muse: museCard, antigravity: antigravityCards)
        withAntigravity.visibleHeight = nil
        try snapshot(ready, hub: withAntigravity, named: "35-providers-with-antigravity", in: folder)
        let missingCLI = await makeHubWithAntigravity(console: consoleCards, muse: museCard, antigravity: antigravityCards,
                                                      antigravityProblem: .unavailable(status: AntigravityUsage.cliMissing))
        missingCLI.visibleHeight = nil
        try snapshot(ready, hub: missingCLI, named: "36-antigravity-cli-missing", in: folder)

        // Interactive OAuth code-paste panel (Light & Dark) for design review, uncapped so the full section is visible.
        let (baseForAuth, _, _) = await makeHub(console: [], muse: museCard)
        let authSource = ControlledSource(ProviderSnapshot(), supportsInteractiveCodeSignIn: true)
        let authProvider = await makeProvider(AntigravityUsage.text, authSource)
        let authHub = ProviderHub(models: baseForAuth.models + [authProvider])
        authHub.visibleHeight = nil
        _ = authProvider.connect()
        while authSource.pendingConnects == 0 { await Task.yield() }
        await authSource.emitInteractiveAuthURL(
            URL(string: "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback")!
        )
        while authProvider.interactiveAuthURL == nil { await Task.yield() }
        try snapshot(ready, hub: authHub, named: "37-antigravity-awaiting-code", in: folder)
        try snapshot(ready, hub: authHub, named: "38-antigravity-awaiting-code-dark", in: folder, dark: true)
        authProvider.cancelInteractiveSignIn()

        let withArgon = await makeHubWithAntigravity(console: [], muse: museCard, antigravity: antigravityCardsWithArgon)
        withArgon.visibleHeight = nil
        try snapshot(ready, hub: withArgon, named: "39-antigravity-with-argon-weekly", in: folder)

        // CodeRabbit week with trailing zero-review days (Nov 30 – Dec 7, reviews only on Nov 30 & Dec 1).
        let trailingSession = ControlledSession(launchStatus: enrolled)
        let trailingModel = makeModel(trailingSession)
        let trailingDays = [("2026-11-30", 8, 14, 0), ("2026-12-01", 7, 17, 0), ("2026-12-02", 0, 0, 0),
                            ("2026-12-03", 0, 0, 0), ("2026-12-04", 0, 0, 0), ("2026-12-05", 0, 0, 0),
                            ("2026-12-06", 0, 0, 0), ("2026-12-07", 0, 0, 0)]
        let trailingChart = ActivityReading(
            period: "Nov 30, 2026 at 0:16 – Dec 7, 2026 at 0:16 (Asia/Tokyo)", timezone: "Asia/Tokyo",
            days: trailingDays.map { UsageDay(date: $0.0, within: $0.1, limited: $0.2, credits: $0.3) }
        )
        await showReading(CodeRabbitUsage.UsageReading(
            refill: .openEnded(hourly: 1, used: 84, observed: moment, observedText: "Dec 1, 2026 at 20:12"),
            activity: trailingChart), on: trailingModel, session: trailingSession)
        try snapshot(trailingModel, named: "40-coderabbit-trailing-zero-days", in: folder, dark: true)

        // Classic theme verifying Muse connected shows neither Connect Muse button nor multi-account addHint.
        try snapshot(trailingModel, hub: withArgon, named: "41-muse-connected-classic-no-button", in: folder, dark: true, theme: .classic)

        // Vercel Pro + Marketplace (Neon, Upstash) + AI Gateway across both Liquid Glass and Classic (Light & Dark).
        let vercelSource = ControlledSource(ProviderSnapshot(cards: vercelCards, problems: [:], connected: true),
                                            supportsTokenSignIn: true)
        let vercelHub = ProviderHub(models: [await makeProvider(VercelUsage.text, vercelSource)])
        vercelHub.visibleHeight = nil
        try snapshot(ready, hub: vercelHub, named: "42-vercel-liquid-glass-light", in: folder, theme: .liquidGlass)
        try snapshot(ready, hub: vercelHub, named: "43-vercel-liquid-glass-dark", in: folder, dark: true, theme: .liquidGlass)
        try snapshot(ready, hub: vercelHub, named: "44-vercel-classic-light", in: folder, theme: .classic)
        try snapshot(ready, hub: vercelHub, named: "45-vercel-classic-dark", in: folder, dark: true, theme: .classic)

        // Vercel AI Gateway Paid credits + calm Marketplace $0.00 state.
        let paidVercelSource = ControlledSource(ProviderSnapshot(cards: vercelPaidCards, problems: [:], connected: true),
                                                supportsTokenSignIn: true)
        let paidVercelHub = ProviderHub(models: [await makeProvider(VercelUsage.text, paidVercelSource)])
        paidVercelHub.visibleHeight = nil
        try snapshot(ready, hub: paidVercelHub, named: "46-vercel-ai-gateway-paid-dark", in: folder, dark: true, theme: .liquidGlass)

        // Vercel inline token-paste sign-in panel (Light & Dark).
        let tokenSource = ControlledSource(ProviderSnapshot(), supportsTokenSignIn: true)
        let tokenProvider = await makeProvider(VercelUsage.text, tokenSource)
        await tokenProvider.connect().value
        let tokenHub = ProviderHub(models: [tokenProvider])
        tokenHub.visibleHeight = nil
        try snapshot(ready, hub: tokenHub, named: "47-vercel-token-signin-light", in: folder, theme: .liquidGlass)
        try snapshot(ready, hub: tokenHub, named: "48-vercel-token-signin-dark", in: folder, dark: true, theme: .liquidGlass)

        // Reordered sections (Vercel dragged to top, Muse second, CodeRabbit third) verifying DnD section layout.
        let reorderedHub = ProviderHub(models: [
            await makeProvider(MuseUsage.text, ControlledSource(ProviderSnapshot(cards: [museCard], problems: [:], connected: true))),
            await makeProvider(VercelUsage.text, vercelSource)
        ])
        reorderedHub.visibleHeight = nil
        try snapshot(ready, hub: reorderedHub, named: "49-sections-reordered-liquid-glass", in: folder, dark: true,
                     theme: .liquidGlass, sectionOrder: ["vercel", "muse", "coderabbit"])

        // Used vs Remaining gauge comparison across all 5 providers in Liquid Glass and Classic (Light & Dark).
        let warningMuseCard = MuseUsage.card(
            MuseUsage.Subscription(percentUsed: 92, resetsAt: Date(timeIntervalSince1970: 1_796_126_400),
                                   plan: "Pro", tokensLeft: "180M"),
            now: moment
        )
        let allProvidersHub = ProviderHub(models: [
            await makeProvider(ClaudeConsole.text, ControlledSource(ProviderSnapshot(cards: [consoleCards[1]], problems: [:], connected: true))),
            await makeProvider(MuseUsage.text, ControlledSource(ProviderSnapshot(cards: [warningMuseCard], problems: [:], connected: true))),
            await makeProvider(AntigravityUsage.text, ControlledSource(ProviderSnapshot(cards: [antigravityCards[0]], problems: [:], connected: true))),
            await makeProvider(VercelUsage.text, paidVercelSource)
        ])
        allProvidersHub.visibleHeight = nil
        try snapshot(ready, hub: allProvidersHub, named: "50-gauge-remaining-liquid-glass-light", in: folder,
                     theme: .liquidGlass, gaugeMode: .remaining)
        try snapshot(ready, hub: allProvidersHub, named: "51-gauge-remaining-liquid-glass-dark", in: folder,
                     dark: true, theme: .liquidGlass, gaugeMode: .remaining)
        try snapshot(ready, hub: allProvidersHub, named: "52-gauge-remaining-classic-light", in: folder,
                     theme: .classic, gaugeMode: .remaining)
        try snapshot(ready, hub: allProvidersHub, named: "53-gauge-remaining-classic-dark", in: folder,
                     dark: true, theme: .classic, gaugeMode: .remaining)
        try snapshot(ready, hub: allProvidersHub, named: "54-gauge-used-liquid-glass-dark", in: folder,
                     dark: true, theme: .liquidGlass, gaugeMode: .used)
        try snapshot(ready, hub: allProvidersHub, named: "55-gauge-used-classic-light", in: folder,
                     theme: .classic, gaugeMode: .used)

        // Issue #69 visual states: quiet-week CodeRabbit Refill rate, used-up API credit (Ultra) after top-up,
        // Antigravity 5h window chip, and independent CodeRabbit CLI panel across Liquid Glass & Classic (Used & Remaining).
        let cliReading = CodeRabbitCLIUsage.Reading(
            organization: "laststance",
            included: [
                .init(repository: "laststance/web", limit: 10, remaining: 7, rollingWindowMs: 3_600_000,
                      nextAvailableInMs: nil, fullCapacityInMs: 1_920_000),
                .init(repository: "fake-owner/my-usage", limit: 3, remaining: 3, rollingWindowMs: 3_600_000,
                      nextAvailableInMs: nil, fullCapacityInMs: nil)
            ],
            billing: .init(usageBillingStatus: "active", user: "fake-owner", reviewsCount: 573, spendCents: 0,
                           capLimitCents: nil, capIsActive: true,
                           resetsAt: moment.addingTimeInterval(3 * 86_400 + 6 * 3_600)),
            credits: []
        )
        let cliCard = CodeRabbitCLIUsage.card(from: cliReading, now: moment)
        let usedUpUltraCredits = ClaudeConsole.Credits(
            amount: 350, currency: "USD", exponent: 2,
            grants: [
                ClaudeConsole.Grant(name: "API credit (Ultra)", granted: 20_000, remaining: 0,
                                    ends: moment.addingTimeInterval(12 * 86_400 + 6 * 3_600),
                                    promotional: true, endedAt: moment.addingTimeInterval(-18 * 86_400)),
                ClaudeConsole.Grant(name: "Purchased credit", granted: 500, remaining: 350,
                                    ends: moment.addingTimeInterval(360 * 86_400), promotional: false)
            ]
        )
        let usedUpUltraCard = ClaudeConsole.card(
            id: "fake-org-topup", title: "fake-topup@example.invalid", credits: usedUpUltraCredits, now: moment
        )
        let cliConnectedSource = ControlledSource(ProviderSnapshot(cards: [cliCard], problems: [:], connected: true))
        let cliInvitationSource = ControlledSource(ProviderSnapshot())
        let fullSixHub = ProviderHub(models: [
            await makeProvider(CodeRabbitCLIUsage.text, cliConnectedSource),
            await makeProvider(ClaudeConsole.text, ControlledSource(
                ProviderSnapshot(cards: [consoleCards[0], usedUpUltraCard], problems: [:], connected: true)
            )),
            await makeProvider(MuseUsage.text, ControlledSource(
                ProviderSnapshot(cards: [museCard], problems: [:], connected: true)
            )),
            await makeProvider(AntigravityUsage.text, ControlledSource(
                ProviderSnapshot(cards: antigravityCards, problems: [:], connected: true)
            )),
            await makeProvider(VercelUsage.text, paidVercelSource)
        ])
        fullSixHub.visibleHeight = nil
        try snapshot(quiet, hub: fullSixHub, named: "56-issue69-all-six-used-liquid-glass-light", in: folder,
                     theme: .liquidGlass, gaugeMode: .used)
        try snapshot(quiet, hub: fullSixHub, named: "57-issue69-all-six-used-liquid-glass-dark", in: folder,
                     dark: true, theme: .liquidGlass, gaugeMode: .used)
        try snapshot(quiet, hub: fullSixHub, named: "58-issue69-all-six-remaining-liquid-glass-dark", in: folder,
                     dark: true, theme: .liquidGlass, gaugeMode: .remaining)
        try snapshot(quiet, hub: fullSixHub, named: "59-issue69-all-six-classic-light", in: folder,
                     theme: .classic, gaugeMode: .used)
        try snapshot(quiet, hub: fullSixHub, named: "60-issue69-all-six-classic-dark", in: folder,
                     dark: true, theme: .classic, gaugeMode: .remaining)

        let cliInviteHub = ProviderHub(models: [await makeProvider(CodeRabbitCLIUsage.text, cliInvitationSource)])
        cliInviteHub.visibleHeight = nil
        try snapshot(quiet, hub: cliInviteHub, named: "61-coderabbit-cli-invitation-dark", in: folder,
                     dark: true, theme: .liquidGlass)

        // v1.12.4 visual fixes: 4+ service Vercel Pro chart (full legend flow, distinct neutral-gray Other,
        // currency allowance companion %) and CodeRabbit CLI .signInEnded responsive stacked action row.
        let proFourStart = Date(timeIntervalSince1970: 1_795_593_600)
        let proFourEnd = Date(timeIntervalSince1970: 1_798_185_600)
        let proFourTeam = VercelUsage.TeamInfo(
            id: "team_laststance_fake", slug: "laststance", name: "Laststance", plan: "pro",
            periodStart: proFourStart, periodEnd: proFourEnd, includedCreditUSD: 20.0
        )
        let proD1 = Date(timeIntervalSince1970: 1_795_680_000)
        let proD2 = Date(timeIntervalSince1970: 1_795_766_400)
        let proD3 = Date(timeIntervalSince1970: 1_795_852_800)
        let proFourCharges: [VercelUsage.FocusCharge] = [
            .init(billedCost: 0, effectiveCost: 4.80, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Fluid Active CPU", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: proD2, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 3.20, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Fast Data Transfer", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: proD2, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 2.40, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Deployment Storage", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: proD2, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 1.90, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Edge Requests", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: proD2, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 1.10, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Fluid Active CPU", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: proD1, billingCurrency: "USD"),
            .init(billedCost: 0, effectiveCost: 0.90, chargeCategory: "Usage", serviceProviderName: "Vercel",
                  publisherName: "Vercel", serviceCategory: nil, xServiceCategory: nil,
                  serviceName: "Fast Data Transfer", skuID: nil, chargeDescription: nil,
                  chargePeriodStart: proD3, billingCurrency: "USD")
        ]
        let proFourSummary = VercelUsage.summarize(proFourCharges, periodStart: proFourStart, periodEnd: proFourEnd, now: moment)
        let proFourCards = VercelUsage.cards(team: proFourTeam, summary: proFourSummary,
                                             aiCredits: VercelUsage.AIGatewayCredits(balance: 4.30, totalUsed: 0.70),
                                             installedIntegrations: ["Neon", "Upstash"], now: moment)
        let proFourHub = ProviderHub(models: [
            await makeProvider(VercelUsage.text, ControlledSource(ProviderSnapshot(cards: proFourCards, problems: [:], connected: true)))
        ])
        proFourHub.visibleHeight = nil
        try snapshot(ready, hub: proFourHub, named: "62-vercel-pro-four-series-used-dark", in: folder,
                     dark: true, theme: .liquidGlass, gaugeMode: .used)
        try snapshot(ready, hub: proFourHub, named: "63-vercel-pro-four-series-remaining-light", in: folder,
                     theme: .liquidGlass, gaugeMode: .remaining)

        let cliExpiredSource = ControlledSource(ProviderSnapshot(cards: [cliCard], problems: ["coderabbit_cli": .signInEnded], connected: true))
        let cliExpiredHub = ProviderHub(models: [await makeProvider(CodeRabbitCLIUsage.text, cliExpiredSource)])
        cliExpiredHub.visibleHeight = nil
        try snapshot(quiet, hub: cliExpiredHub, named: "64-coderabbit-cli-signin-ended-liquid-glass-dark", in: folder,
                     dark: true, theme: .liquidGlass)
        try snapshot(quiet, hub: cliExpiredHub, named: "65-coderabbit-cli-signin-ended-classic-light", in: folder,
                     theme: .classic)

        // OpenAI API credit & grant balance tracking (#83): multi-grant mint card (including 72h urgent expiry),
        // Used/Remaining & Light/Dark & Classic/Liquid Glass, sign-in-ended stale card, and full 7-section popover.
        let openAICredits = OpenAIUsage.Credits(totalAvailableCents: 19_690, grants: [
            OpenAIUsage.Grant(
                id: "chatgpt_api_credits_promo_1", label: "ChatGPT credit",
                grantAmountCents: 10_000, remainingCents: 8_240, usedPercent: 17.6,
                effectiveAt: moment.addingTimeInterval(-7 * 86_400),
                expiresAt: moment.addingTimeInterval(36 * 3_600), // < 72h orange expiry warning
                promotional: true
            ),
            OpenAIUsage.Grant(
                id: "chatgpt_api_credits_promo_2", label: "ChatGPT credit",
                grantAmountCents: 10_000, remainingCents: 10_000, usedPercent: 0,
                effectiveAt: moment.addingTimeInterval(-2 * 86_400),
                expiresAt: moment.addingTimeInterval(27 * 86_400 + 11 * 3_600),
                promotional: true
            ),
            OpenAIUsage.Grant(
                id: "in_purchased_1", label: "Purchased credit",
                grantAmountCents: 3_000, remainingCents: 1_450, usedPercent: 51.67,
                effectiveAt: moment.addingTimeInterval(-30 * 86_400),
                expiresAt: moment.addingTimeInterval(163 * 86_400),
                promotional: false
            )
        ])
        let openAICard = OpenAIUsage.card(id: "org-fake1234", title: "owner@example.invalid",
                                          badge: "Tier 4", credits: openAICredits, now: moment)
        let openAIConnectedHub = ProviderHub(models: [
            await makeProvider(OpenAIUsage.text, ControlledSource(
                ProviderSnapshot(cards: [openAICard], problems: [:], connected: true)
            ))
        ])
        openAIConnectedHub.visibleHeight = nil
        try snapshot(quiet, hub: openAIConnectedHub, named: "66-openai-connected-used-liquid-glass-dark", in: folder,
                     dark: true, theme: .liquidGlass, gaugeMode: .used)
        try snapshot(quiet, hub: openAIConnectedHub, named: "67-openai-connected-remaining-liquid-glass-light", in: folder,
                     theme: .liquidGlass, gaugeMode: .remaining)
        try snapshot(quiet, hub: openAIConnectedHub, named: "68-openai-connected-classic-dark", in: folder,
                     dark: true, theme: .classic, gaugeMode: .used)

        let openAIExpiredHub = ProviderHub(models: [
            await makeProvider(OpenAIUsage.text, ControlledSource(
                ProviderSnapshot(cards: [openAICard], problems: ["org-fake1234": .signInEnded], connected: true)
            ))
        ])
        openAIExpiredHub.visibleHeight = nil
        try snapshot(quiet, hub: openAIExpiredHub, named: "69-openai-signin-ended-liquid-glass-dark", in: folder,
                     dark: true, theme: .liquidGlass)

        let fullSevenHub = ProviderHub(models: fullSixHub.models + [
            await makeProvider(OpenAIUsage.text, ControlledSource(
                ProviderSnapshot(cards: [openAICard], problems: [:], connected: true)
            ))
        ])
        fullSevenHub.visibleHeight = nil
        try snapshot(quiet, hub: fullSevenHub, named: "70-all-seven-providers-liquid-glass-dark", in: folder,
                     dark: true, theme: .liquidGlass, gaugeMode: .used)

        // Act: the readout of a credit row, which the popover shows while the pointer is over the row.
        for (name, dark) in [("71-spend-readout-light", false), ("72-spend-readout-dark", true)] {
            try draw(SpendReadout(spend: .init(today: "$24.60", yesterday: "$9.15", through: moment)).padding(16)
                        .background(Color(nsColor: .windowBackgroundColor)), named: name, in: folder, dark: dark)
        }

        // Act: the panes of the Settings window, and the two themes of the Appearance pane.
        let endedMuse = ControlledSource(ProviderSnapshot(cards: [museCard], problems: ["muse": .signInEnded], connected: true))
        let settingsHub = ProviderHub(models: [
            await makeProvider(ClaudeConsole.text, ControlledSource(
                ProviderSnapshot(cards: consoleCards, problems: [:], connected: true))),
            await makeProvider(MuseUsage.text, endedMuse)])
        for (suffix, dark) in [("light", false), ("dark", true)] {
            let look = PopoverAppearance(defaults: nil)
            look.frosted = false
            let classic = PopoverAppearance(defaults: nil)
            classic.theme = .classic
            // The opposite of the window's own look, which the preview has to keep to itself.
            classic.scheme = dark ? .light : .dark
            try draw(GeneralSettings(model: ready, appearance: look).frame(width: 480), named: "73-settings-general-\(suffix)", in: folder, dark: dark)
            try draw(AppearanceSettings(appearance: look).frame(width: 480), named: "74-settings-appearance-\(suffix)", in: folder, dark: dark)
            try draw(AppearanceSettings(appearance: classic).frame(width: 480), named: "75-settings-appearance-classic-\(suffix)", in: folder, dark: dark)
            try draw(AccountsSettings(model: ready, hub: settingsHub).frame(width: 480), named: "76-settings-accounts-\(suffix)", in: folder, dark: dark)
        }

        // Assert
        let written = try FileManager.default.contentsOfDirectory(atPath: folder.path).filter { $0.hasSuffix(".png") }
        XCTAssertEqual(written.count, 80)
    }
}
