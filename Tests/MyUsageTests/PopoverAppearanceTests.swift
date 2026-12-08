import XCTest
@testable import MyUsage

/// The look the owner chooses in the … menu: what a new installation shows and what survives a relaunch.
@MainActor final class PopoverAppearanceTests: XCTestCase {
    // Value: protects=a new installation opens on the design the owner chose on 2026-12-01; fails_when=a default
    //   changes, such as Classic, no blur or hidden links; why_new=the appearance is new; seam=the preferences;
    //   no_claim=how the defaults look on screen
    func testANewInstallationShowsLiquidGlassFrostedAtSeventyPercentWithLinks() {
        // Arrange
        let defaults = isolatedDefaults()

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(appearance.theme, .liquidGlass)
        XCTAssertEqual(appearance.scheme, .system)
        XCTAssertTrue(appearance.frosted)
        XCTAssertEqual(appearance.opacity, 0.7)
        XCTAssertTrue(appearance.showsLinks)
        XCTAssertEqual(appearance.gaugeMode, .used)
        XCTAssertEqual(appearance.menuBarIcon, .gaugeTracks)
    }

    // Value: protects=the owner's choices are still there after MyUsage relaunches; fails_when=a choice is not
    //   saved or is read back under another key; why_new=the appearance is new; seam=the preferences;
    //   no_claim=the menu that sets them
    func testTheChosenLookIsStillThereAfterARelaunch() {
        // Arrange
        let defaults = isolatedDefaults()
        let chosen = PopoverAppearance(defaults: defaults)

        // Act
        chosen.theme = .classic
        chosen.scheme = .dark
        chosen.frosted = false
        chosen.opacity = 0.4
        chosen.showsLinks = false
        chosen.gaugeMode = .remaining
        chosen.menuBarIcon = .rabbit
        let relaunched = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(relaunched.theme, .classic)
        XCTAssertEqual(relaunched.scheme, .dark)
        XCTAssertFalse(relaunched.frosted)
        XCTAssertEqual(relaunched.opacity, 0.4)
        XCTAssertFalse(relaunched.showsLinks)
        XCTAssertEqual(relaunched.gaugeMode, .remaining)
        XCTAssertEqual(relaunched.menuBarIcon, .rabbit)
        XCTAssertEqual(defaults.string(forKey: "popover-menubar-icon-v1"), "rabbit")
    }

    // Value: protects=an opacity the menu does not offer cannot leave the background invisible or unselectable;
    //   fails_when=a hand-written 0.05 is used as is; why_new=the appearance is new; seam=the preferences;
    //   no_claim=a later version's own opacities
    func testAnOpacityTheMenuDoesNotOfferFallsBackToSeventyPercent() {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set(0.05, forKey: PopoverAppearance.Key.opacity)

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(appearance.opacity, 0.7)
    }

    // Value: protects=a drawn preview, as the snapshot test makes, never writes the owner's preferences;
    //   fails_when=an appearance without preferences saves somewhere; why_new=the appearance is new;
    //   seam=the preferences; no_claim=other writers of the preferences
    func testAPreviewWithoutPreferencesSavesNothing() {
        // Arrange
        let defaults = isolatedDefaults()
        let preview = PopoverAppearance(defaults: nil)

        // Act
        preview.theme = .classic
        let reread = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(preview.theme, .classic)
        XCTAssertNil(defaults.object(forKey: PopoverAppearance.Key.theme))
        XCTAssertEqual(reread.theme, .liquidGlass)
    }

    func testAnUnknownSavedGaugeModeFallsBackToUsed() {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("future-mode", forKey: PopoverAppearance.Key.gaugeMode)

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(appearance.gaugeMode, .used)
    }

    func testPreviewAppearanceDoesNotPersistGaugeModeChanges() {
        // Arrange
        let defaults = isolatedDefaults()
        let preview = PopoverAppearance(defaults: nil)

        // Act
        preview.gaugeMode = .remaining
        let reread = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(preview.gaugeMode, .remaining)
        XCTAssertNil(defaults.object(forKey: PopoverAppearance.Key.gaugeMode))
        XCTAssertEqual(reread.gaugeMode, .used)
    }

    // Value: protects=a menu bar icon this version does not know, such as one a later version saved, still shows a
    //   picture; fails_when=an unknown value leaves the item without an icon or crashes; why_new=Menu Bar Icon is new;
    //   seam=the preferences; no_claim=the drawn icon
    func testAnUnknownSavedMenuBarIconFallsBackToGaugeTracks() {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set("sparkles-from-a-later-version", forKey: PopoverAppearance.Key.menuBarIcon)

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertEqual(appearance.menuBarIcon, .gaugeTracks)
    }

    func testUsedGaugeModeFillsByConsumedShareAndFormatsUsedLabels() {
        // Arrange
        let mode = PopoverAppearance.GaugeMode.used

        // Act
        let shares = [0.0, 37.625, 90.0, 100.0].map { mode.fillShare(usedPercent: $0) }
        let labels = [0.0, 37.625, 90.0, 100.0].map { mode.percentLabel(usedPercent: $0) }

        // Assert
        XCTAssertEqual(shares[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(shares[1], 0.37625, accuracy: 0.0001)
        XCTAssertEqual(shares[2], 0.9, accuracy: 0.0001)
        XCTAssertEqual(shares[3], 1.0, accuracy: 0.0001)
        XCTAssertEqual(labels, ["0% used", "38% used", "90% used", "100% used"])
    }

    func testRemainingGaugeModeDrainsByRemainingShareAndAlwaysSumsToOneHundredPercent() {
        // Arrange
        let usedMode = PopoverAppearance.GaugeMode.used
        let remainingMode = PopoverAppearance.GaugeMode.remaining
        let boundaryPercents = [0.0, 0.4, 37.625, 49.5, 50.5, 90.0, 99.6, 100.0]

        // Act
        let shares = [0.0, 37.625, 90.0, 100.0].map { remainingMode.fillShare(usedPercent: $0) }
        let labels = [0.0, 37.625, 49.5, 90.0, 100.0].map { remainingMode.percentLabel(usedPercent: $0) }
        let sums = boundaryPercents.map { usedMode.displayPercent(usedPercent: $0) + remainingMode.displayPercent(usedPercent: $0) }

        // Assert
        XCTAssertEqual(shares[0], 1.0, accuracy: 0.0001)
        XCTAssertEqual(shares[1], 0.62375, accuracy: 0.0001)
        XCTAssertEqual(shares[2], 0.1, accuracy: 0.0001)
        XCTAssertEqual(shares[3], 0.0, accuracy: 0.0001)
        XCTAssertEqual(labels, ["100% left", "62% left", "50% left", "10% left", "0% left"])
        XCTAssertEqual(sums, [100, 100, 100, 100, 100, 100, 100, 100])
    }

    func testGaugeModeSanitizesOutOfRangeAndNonFinitePercentages() {
        // Arrange
        let usedMode = PopoverAppearance.GaugeMode.used
        let remainingMode = PopoverAppearance.GaugeMode.remaining
        let malformed: [Double] = [-15.0, 145.0, .nan, .infinity, -.infinity]

        // Act
        let usedShares = malformed.map { usedMode.fillShare(usedPercent: $0) }
        let remainingShares = malformed.map { remainingMode.fillShare(usedPercent: $0) }
        let usedLabels = malformed.map { usedMode.percentLabel(usedPercent: $0) }
        let remainingLabels = malformed.map { remainingMode.percentLabel(usedPercent: $0) }

        // Assert
        XCTAssertEqual(usedShares, [0.0, 1.0, 0.0, 0.0, 0.0])
        XCTAssertEqual(remainingShares, [1.0, 0.0, 1.0, 1.0, 1.0])
        XCTAssertEqual(usedLabels, ["0% used", "100% used", "0% used", "0% used", "0% used"])
        XCTAssertEqual(remainingLabels, ["100% left", "0% left", "100% left", "100% left", "100% left"])
    }

    func testGaugeModeFlipsPurePercentageMeterValuesAndPreservesMoneyOrTokenBalances() {
        // Arrange
        let usedMode = PopoverAppearance.GaugeMode.used
        let remainingMode = PopoverAppearance.GaugeMode.remaining

        // Act
        let museInUsed = usedMode.displayedMeterValue("9% used", usedPercent: 9)
        let museInRemaining = remainingMode.displayedMeterValue("9% used", usedPercent: 9)
        let antigravityInUsed = usedMode.displayedMeterValue("41% left", usedPercent: 59)
        let antigravityInRemaining = remainingMode.displayedMeterValue("41% left", usedPercent: 59)
        let moneyInUsed = usedMode.displayedMeterValue("$124.75 left", usedPercent: 37.625)
        let moneyInRemaining = remainingMode.displayedMeterValue("$124.75 left", usedPercent: 37.625)
        let tokensInRemaining = remainingMode.displayedMeterValue("1.5B tokens left", usedPercent: 25)
        let compoundInRemaining = remainingMode.displayedMeterValue("25% used (1.5B tokens left)", usedPercent: 25)

        // Assert
        XCTAssertEqual(museInUsed, "9% used")
        XCTAssertEqual(museInRemaining, "91% left")
        XCTAssertEqual(antigravityInUsed, "59% used")
        XCTAssertEqual(antigravityInRemaining, "41% left")
        XCTAssertEqual(moneyInUsed, "$124.75 left")
        XCTAssertEqual(moneyInRemaining, "$124.75 left")
        XCTAssertEqual(tokensInRemaining, "1.5B tokens left")
        XCTAssertEqual(compoundInRemaining, "25% used (1.5B tokens left)")
    }

    // Value: protects=count-based meter values ("X of Y left" / "X of Y used") flip cleanly between Used and Remaining
    //   gauge modes so CodeRabbit CLI Included review meters never mix a Remaining bar fill with a "used" number or
    //   vice versa; fails_when=count strings bypass GaugeMode conversion; why_new=CodeRabbit CLI review meters (#69);
    //   seam=none; no_claim=none
    func testGaugeModeFlipsCountBasedMeterValuesBetweenUsedAndRemaining() {
        // Arrange
        let usedMode = PopoverAppearance.GaugeMode.used
        let remainingMode = PopoverAppearance.GaugeMode.remaining

        // Act & Assert
        XCTAssertEqual(usedMode.displayedMeterValue("0 of 3 left", usedPercent: 100), "3 of 3 used")
        XCTAssertEqual(remainingMode.displayedMeterValue("0 of 3 left", usedPercent: 100), "0 of 3 left")
        XCTAssertEqual(usedMode.displayedMeterValue("2 of 10 left", usedPercent: 80), "8 of 10 used")
        XCTAssertEqual(remainingMode.displayedMeterValue("2 of 10 left", usedPercent: 80), "2 of 10 left")
        XCTAssertEqual(remainingMode.displayedMeterValue("3 of 10 used", usedPercent: 30), "7 of 10 left")
    }

    // Value: protects=the Console's link opens its billing page in Chrome, where its sign-in lives;
    //   fails_when=the link opens another page or another browser; why_new=the link is new; seam=openInChrome;
    //   no_claim=what Chrome shows (no request is made)
    func testTheConsoleLinkOpensTheBillingPageInChrome() async {
        // Arrange
        var opened: [URL] = []
        let model = ProviderModel(source: ControlledSource(), text: ClaudeConsole.text,
                                  openInChrome: { opened.append($0); return .opened }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })

        // Act
        await model.openDashboard()?.value

        // Assert
        XCTAssertEqual(opened, [URL(string: "https://platform.claude.com/settings/billing")!])
        XCTAssertEqual(model.notice, "")
    }

    // Value: protects=a link that cannot reach Chrome says so in the section; fails_when=the press of the link
    //   ends silently; why_new=the link is new; seam=openInChrome; no_claim=other browsers
    func testTheMuseLinkSaysSoWhenChromeIsMissing() async {
        // Arrange
        let model = ProviderModel(source: ControlledSource(), text: MuseUsage.text,
                                  openInChrome: { _ in .notInstalled }, openSettings: { _ in true },
                                  version: "9.9.9", recordDiagnostic: { _ in })

        // Act
        await model.openDashboard()?.value

        // Assert
        XCTAssertEqual(model.notice, "Google Chrome isn’t installed.")
    }
}
