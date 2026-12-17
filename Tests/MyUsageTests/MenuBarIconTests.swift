import AppKit
import XCTest
@testable import MyUsage

/// The gauge tracks in the menu bar and their dot while a sign-in has ended (issue #3): when the dot shows, what the
/// tooltip names, the … menu's choice that turns the dot off, and the two images the item shows.
@MainActor final class MenuBarIconTests: XCTestCase {
    /// A card of an obviously fake account, with no rows.
    private func card(_ id: String, title: String) -> QuotaCard {
        QuotaCard(id: id, title: title, badge: nil, lines: [], retrieved: Date(timeIntervalSince1970: 1_796_000_000))
    }

    /// The opacity of each pixel of an image drawn at twice its size in points, as on a Retina screen: the top row
    /// first, each row from left to right.
    private func opacities(of image: NSImage) -> [[CGFloat]] {
        let width = Int(image.size.width * 2), height = Int(image.size.height * 2)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        return (0..<height).map { y in (0..<width).map { x in bitmap.colorAt(x: x, y: y)?.alphaComponent ?? 0 } }
    }

    // Value: protects=the owner sees in the menu bar that the CodeRabbit sign-in has ended; fails_when=the icon
    //   has no dot, or the tooltip does not name CodeRabbit, while its sign-in has ended; why_new=the dot replaces
    //   the dimming of #3 (owner, 2026-12-03); seam=MenuBarIcon.look; no_claim=how AppKit draws the item
    func testTheIconGetsItsDotAndNamesCodeRabbitWhileItsSignInHasEnded() {
        // Arrange
        let state = UsageState.signInExpired

        // Act
        let look = MenuBarIcon.look(codeRabbit: state, providers: [], badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: true, toolTip: "MyUsage\nSign-in ended: CodeRabbit"))
    }

    // Value: protects=the icon looks as always while every sign-in reads; fails_when=a working sign-in puts the
    //   dot on the icon or changes its tooltip; why_new=the dot replaces the dimming of #3; seam=MenuBarIcon.look;
    //   no_claim=AppKit
    func testTheIconStaysPlainWhileEverySignInReads() {
        // Arrange
        let console = ProviderSnapshot(cards: [card("fake-org-1", title: "fake-owner@example.invalid"),
                                               card("fake-org-2", title: "fake-second@example.invalid")],
                                       problems: [:], connected: true)
        let muse = ProviderSnapshot(cards: [card("muse", title: "Free plan")], problems: [:], connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .ready, providers: [("Claude Console", console), ("Muse", muse)],
                                    badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: false, toolTip: "MyUsage"))
    }

    // Value: protects=only an ended sign-in puts the dot on the icon, so the dot keeps its meaning; fails_when=a
    //   network failure, a changed format or a Keychain that kept a sign-in back shows the dot; why_new=the dot
    //   replaces the dimming of #3; seam=MenuBarIcon.look; no_claim=what the cards say about those problems
    func testACardThatCouldNotBeRefreshedForAnotherReasonLeavesTheIconPlain() {
        // Arrange
        let console = ProviderSnapshot(cards: [card("fake-org-1", title: "fake-owner@example.invalid"),
                                               card("fake-org-2", title: "fake-second@example.invalid")],
                                       problems: ["fake-org-1": .offline, "fake-org-2": .keychainLocked],
                                       connected: true)
        let muse = ProviderSnapshot(cards: [card("muse", title: "Free plan")],
                                    problems: ["muse": .formatChanged(rule: "muse_action")], connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .offline, providers: [("Claude Console", console), ("Muse", muse)],
                                    badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: false, toolTip: "MyUsage"))
    }

    // Value: protects=a CodeRabbit sign-in that was never found does not read as one that ended; fails_when=the
    //   state after a first press that found nothing shows the dot; why_new=the dot replaces the dimming of #3;
    //   seam=MenuBarIcon.look; no_claim=the popover's own sentence for that state
    func testACodeRabbitSignInThatWasNeverFoundLeavesTheIconPlain() {
        // Arrange
        let state = UsageState.noSignIn

        // Act
        let look = MenuBarIcon.look(codeRabbit: state, providers: [], badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: false, toolTip: "MyUsage"))
    }

    // Value: protects=with several Console accounts the tooltip says which one to sign in to again;
    //   fails_when=the tooltip names only the service, or the account that still reads; why_new=the tooltip is new
    //   (#3); seam=MenuBarIcon.look; no_claim=how macOS shows a two-line tooltip
    func testTheTooltipNamesTheConsoleAccountWhoseSignInEndedWhenThereAreSeveral() {
        // Arrange
        let console = ProviderSnapshot(cards: [card("fake-org-1", title: "fake-owner@example.invalid"),
                                               card("fake-org-2", title: "fake-second@example.invalid")],
                                       problems: ["fake-org-2": .signInEnded], connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .ready, providers: [("Claude Console", console)],
                                    badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: true,
                                              toolTip: "MyUsage\nSign-in ended: Claude Console (fake-second@example.invalid)"))
    }

    // Value: protects=a service with one account is named plainly, not by its plan; fails_when=Muse's ended sign-in
    //   reads "Muse (Free plan)" or is missing; why_new=the tooltip is new (#3); seam=MenuBarIcon.look;
    //   no_claim=Muse's own card
    func testAProviderWithOneAccountIsNamedByItsServiceAlone() {
        // Arrange
        let muse = ProviderSnapshot(cards: [card("muse", title: "Free plan")], problems: ["muse": .signInEnded],
                                    connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .ready, providers: [("Muse", muse)], badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: true, toolTip: "MyUsage\nSign-in ended: Muse"))
    }

    // Value: protects=a whole-provider multi-card section such as Antigravity is named once in the menu bar tooltip
    //   instead of repeating every model group (pre-landing review Native #12); fails_when=tooltip reads
    //   "Antigravity (Gemini Models) and Antigravity (Claude and GPT models)"; why_new=pre-landing review;
    //   seam=MenuBarIcon.look; no_claim=AppKit tooltip rendering
    func testAWholeProviderWithMultipleModelCardsIsNamedOnceInTheTooltip() {
        // Arrange
        let antigravity = ProviderSnapshot(
            cards: [card("antigravity:gemini", title: "Gemini Models"),
                    card("antigravity:3p", title: "Claude and GPT models")],
            problems: ["antigravity:gemini": .signInEnded, "antigravity:3p": .signInEnded],
            connected: true
        )

        // Act
        let look = MenuBarIcon.look(
            codeRabbit: .ready,
            sections: [(name: "Antigravity", snapshot: antigravity, wholeProvider: true)],
            badgesWhenASignInEnds: true
        )

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: true, toolTip: "MyUsage\nSign-in ended: Antigravity"))
    }

    // Value: protects=multi-account tooltip handles blank card titles without "Muse ()" and disambiguates duplicate
    //   titles using card subtitles (such as two Console orgs under one email); fails_when=empty title renders "()"
    //   or duplicate titles drop their org subtitle; why_new=tooltip polish; seam=MenuBarIcon.look; no_claim=AppKit
    func testTooltipOmitsEmptyParenthesesAndIncludesSubtitleForMultiAccountCards() {
        // Arrange
        let muse = ProviderSnapshot(
            cards: [card("m1", title: "   "), card("m2", title: "Pro plan")],
            problems: ["m1": .signInEnded],
            connected: true
        )
        let console = ProviderSnapshot(
            cards: [
                QuotaCard(id: "c1", title: "owner@example.invalid", subtitle: "Org Alpha", badge: nil, lines: [],
                          retrieved: Date(timeIntervalSince1970: 1_796_000_000)),
                QuotaCard(id: "c2", title: "owner@example.invalid", subtitle: "Org Beta", badge: nil, lines: [],
                          retrieved: Date(timeIntervalSince1970: 1_796_000_000))
            ],
            problems: ["c2": .signInEnded],
            connected: true
        )

        // Act
        let museLook = MenuBarIcon.look(codeRabbit: .ready, providers: [("Muse", muse)], badgesWhenASignInEnds: true)
        let consoleLook = MenuBarIcon.look(codeRabbit: .ready, providers: [("Claude Console", console)],
                                           badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(museLook.toolTip, "MyUsage\nSign-in ended: Muse")
        XCTAssertEqual(consoleLook.toolTip, "MyUsage\nSign-in ended: Claude Console (owner@example.invalid · Org Beta)")
    }

    // Value: protects=every ended sign-in is named, in the order of the popover's sections; fails_when=one is left
    //   out or the list reads wrongly; why_new=the tooltip is new (#3); seam=MenuBarIcon.look; no_claim=other
    //   languages (the app is in English)
    func testSeveralEndedSignInsAreListedInThePopoversOrder() {
        // Arrange
        let console = ProviderSnapshot(cards: [card("fake-org-1", title: "fake-owner@example.invalid")],
                                       problems: ["fake-org-1": .signInEnded], connected: true)
        let muse = ProviderSnapshot(cards: [card("muse", title: "Free plan")], problems: ["muse": .signInEnded],
                                    connected: true)

        // Act
        let look = MenuBarIcon.look(codeRabbit: .signInExpired,
                                    providers: [("Claude Console", console), ("Muse", muse)],
                                    badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: true,
                                              toolTip: "MyUsage\nSign-in ended: CodeRabbit, Claude Console and Muse"))
    }

    // Value: protects=an owner who turned the dot off keeps an icon that always looks the same, the rule of
    //   2026-11-27; fails_when=the dot shows or the tooltip changes with the choice off; why_new=the choice is new
    //   (#3); seam=MenuBarIcon.look; no_claim=the menu item that sets it
    func testTurningTheChoiceOffKeepsThePlainIconWhileASignInHasEnded() {
        // Arrange
        let state = UsageState.signInExpired

        // Act
        let look = MenuBarIcon.look(codeRabbit: state, providers: [], badgesWhenASignInEnds: false)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(badged: false, toolTip: "MyUsage"))
    }

    // Value: protects=the menu bar shows the gauge tracks of the app icon, as the owner chose on 2026-12-08: four
    //   faint tracks with solid levels, low third track as the valley; fails_when=a track is missing, a level moves,
    //   the tracks are no longer faint, or the image is not a template the menu bar can tint; why_new=the gauge
    //   tracks replace the rabbit; seam=MenuBarIcon.image; no_claim=where the menu bar puts the item
    func testTheMenuBarItemShowsFourFaintTracksFilledToTheAppIconsLevels() {
        // Arrange
        let expectedSize = NSSize(width: 18, height: 18)

        // Act
        let image = MenuBarIcon.image(badged: false)
        let pixels = opacities(of: image)

        // Assert
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, expectedSize)
        // Pixel columns at the centre of each track (Retina, 36 x 36 pixels), and one in the gap between the first two.
        let trackColumns = [5, 13, 22, 30]
        let gapColumn = 9
        // Row 34 (0.75 pt above the bottom edge) lies under every track: nothing is drawn there.
        XCTAssertEqual(trackColumns.map { pixels[34][$0] }, [0, 0, 0, 0])
        // Row 24 (5.75 pt up) lies inside every filled level: solid.
        for column in trackColumns { XCTAssertEqual(pixels[24][column], 1, accuracy: 0.02) }
        // Row 12 (11.75 pt up) is above the levels of the first and third tracks and below those of the second and
        // fourth: faint, solid, faint, faint (the fourth is filled to 12.25 pt, so its pixel is solid).
        XCTAssertEqual(pixels[12][5], 0.3, accuracy: 0.02)
        XCTAssertEqual(pixels[12][13], 1, accuracy: 0.02)
        XCTAssertEqual(pixels[12][22], 0.3, accuracy: 0.02)
        XCTAssertEqual(pixels[12][30], 1, accuracy: 0.02)
        // Row 18 (8.75 pt up) is above only the third track's level, the valley.
        XCTAssertEqual(pixels[18][22], 0.3, accuracy: 0.02)
        XCTAssertEqual(pixels[18][5], 1, accuracy: 0.02)
        // Row 2 (16.75 pt up) is above every track, and the gap between tracks stays empty.
        XCTAssertEqual(trackColumns.map { pixels[2][$0] }, [0, 0, 0, 0])
        XCTAssertEqual(pixels[20][gapColumn], 0, accuracy: 0.01)
    }

    // Value: protects=an ended sign-in shows as a dot on the icon, and the icon is not dimmed; fails_when=the dot is
    //   missing or elsewhere, or the rest of the icon is drawn fainter or cut; why_new=the dot replaces the dimming,
    //   which looked disabled (owner, 2026-12-03); seam=MenuBarIcon.image; no_claim=AppKit's tint
    func testAnEndedSignInPutsADotInTheTopRightCornerAndLeavesTheRestOfTheIconAsItIs() {
        // Arrange
        let plain = opacities(of: MenuBarIcon.image(badged: false))

        // Act
        let badgedImage = MenuBarIcon.image(badged: true)
        let badged = opacities(of: badgedImage)

        // Assert
        XCTAssertTrue(badgedImage.isTemplate)
        let width = badged[0].count
        // The dot's centre lies 5 pixels (2.5 points) in from the right and top edges: solid with the dot.
        XCTAssertEqual(badged[5][width - 5], 1, accuracy: 0.01)
        // Row 10, 8 pixels in from the right (14.25 pt across, 12.75 pt up), lies on the faint fourth track in the plain
        // icon and in the clear ring between the dot and the tracks in the badged one.
        XCTAssertEqual(badged[10][width - 8], 0, accuracy: 0.01)
        XCTAssertEqual(plain[10][width - 8], 0.3, accuracy: 0.02)
        // Farther than 9 pixels from the centre, past the dot and its ring, every pixel is the plain icon's.
        var differing = 0
        for (y, row) in badged.enumerated() {
            for (x, opacity) in row.enumerated()
            where hypot(Double(x) + 0.5 - Double(width - 5), Double(y) + 0.5 - 5) > 9 && abs(opacity - plain[y][x]) > 0.01 {
                differing += 1
            }
        }
        XCTAssertEqual(differing, 0)
    }

    /// The colour of each pixel of an image drawn at twice its size in points, in the given appearance: the top row
    /// first, each row from left to right.
    private func colors(of image: NSImage, appearance: NSAppearance.Name = .aqua) -> [[NSColor]] {
        let width = Int(image.size.width * 2), height = Int(image.size.height * 2)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                                      samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                      bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            image.draw(in: NSRect(origin: .zero, size: image.size))
        }
        NSGraphicsContext.restoreGraphicsState()
        return (0..<height).map { y in (0..<width).map { x in bitmap.colorAt(x: x, y: y) ?? .clear } }
    }

    // Value: protects=the … menu offers the five pictures the owner agreed to on 2026-12-08, in that order;
    //   fails_when=a style is missing, renamed or moved; why_new=Menu Bar Icon is new; seam=MenuBarIcon.Style;
    //   no_claim=how macOS draws the menu
    func testTheMenuBarIconMenuOffersTheFiveAgreedStylesInOrder() {
        // Arrange
        let styles = MenuBarIcon.Style.allCases

        // Act
        let titles = styles.map(\.title)

        // Assert
        XCTAssertEqual(titles, ["Gauge Tracks", "Five Bars", "Three Bars", "Pastel Color", "Rabbit"])
    }

    // Value: protects=Five Bars shows the app icon's five bars at their own heights, solid, with nothing faint behind
    //   them; fails_when=a bar is missing or moves, or Gauge Tracks' faint tracks leak into it; why_new=Menu Bar Icon
    //   is new; seam=MenuBarIcon.image; no_claim=AppKit's tint
    func testFiveBarsShowsTheAppIconsFiveBarsWithNothingFaintBehindThem() {
        // Arrange
        let barColumns = [4, 11, 17, 24, 31]

        // Act
        let image = MenuBarIcon.image(.fiveBars, badged: false)
        let pixels = opacities(of: image)

        // Assert
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(image.size, NSSize(width: 18, height: 18))
        // Row 24 (5.75 pt up) lies inside every bar.
        for column in barColumns { XCTAssertEqual(pixels[24][column], 1, accuracy: 0.02) }
        // Row 10 (12.75 pt up) reaches only the two tall bars; the others leave it empty, not faint.
        XCTAssertEqual(barColumns.map { pixels[10][$0] }, [0, 1, 0, 1, 0])
        // Row 2 (16.75 pt up) is above every bar.
        XCTAssertEqual(barColumns.map { pixels[2][$0] }, [0, 0, 0, 0, 0])
    }

    // Value: protects=Three Bars shows three bold bars, tall, the low valley, then middle; fails_when=a bar is missing
    //   or the valley moves; why_new=Menu Bar Icon is new; seam=MenuBarIcon.image; no_claim=AppKit's tint
    func testThreeBarsShowsThreeBoldBarsWithTheValleyInTheMiddle() {
        // Arrange
        let barColumns = [6, 17, 29]
        let gapColumn = 12

        // Act
        let image = MenuBarIcon.image(.threeBars, badged: false)
        let pixels = opacities(of: image)

        // Assert
        XCTAssertTrue(image.isTemplate)
        XCTAssertEqual(barColumns.map { pixels[24][$0] }, [1, 1, 1])
        // Row 18 (8.75 pt up) is above only the middle bar, the valley.
        XCTAssertEqual(barColumns.map { pixels[18][$0] }, [1, 0, 1])
        // Row 10 (12.75 pt up) reaches only the tall first bar.
        XCTAssertEqual(barColumns.map { pixels[10][$0] }, [1, 0, 0])
        XCTAssertEqual(pixels[24][gapColumn], 0, accuracy: 0.01)
    }

    // Value: protects=Pastel Color keeps the app icon's blue, sage and apricot, and the menu bar does not tint it away;
    //   fails_when=the image is a template or a bar takes another colour; why_new=Menu Bar Icon is new;
    //   seam=MenuBarIcon.image; no_claim=the exact shades on screen
    func testPastelColorKeepsTheAppIconsColoursAndIsNotTintedByTheMenuBar() {
        // Arrange
        let image = MenuBarIcon.image(.pastelColor, badged: false)

        // Act
        let pixels = colors(of: image)
        let blue = pixels[24][4], sage = pixels[24][11], apricot = pixels[24][17]

        // Assert
        XCTAssertFalse(image.isTemplate)
        XCTAssertGreaterThan(blue.blueComponent, blue.redComponent + 0.3)
        XCTAssertGreaterThan(sage.greenComponent, sage.redComponent + 0.2)
        XCTAssertGreaterThan(sage.greenComponent, sage.blueComponent + 0.05)
        XCTAssertGreaterThan(apricot.redComponent, apricot.blueComponent + 0.4)
        XCTAssertEqual(pixels[24][31].blueComponent, blue.blueComponent, accuracy: 0.02)
    }

    // Value: protects=Pastel Color's dot reads on a light and on a dark menu bar, since the menu bar does not tint it;
    //   fails_when=the dot keeps one colour, or a cached drawing keeps the first look's dot; why_new=Menu Bar Icon is
    //   new; seam=MenuBarIcon.image in an appearance; no_claim=which appearance the menu bar picks
    func testPastelColorsDotIsDarkOnALightMenuBarAndLightOnADarkOne() {
        // Arrange
        let image = MenuBarIcon.image(.pastelColor, badged: true)
        let width = Int(image.size.width * 2)

        // Act: the same image drawn in both looks, in turn.
        let light = colors(of: image, appearance: .aqua)[5][width - 5]
        let dark = colors(of: image, appearance: .darkAqua)[5][width - 5]

        // Assert
        XCTAssertGreaterThan(light.alphaComponent, 0.8)
        XCTAssertLessThan(light.redComponent, 0.2)
        XCTAssertGreaterThan(dark.alphaComponent, 0.8)
        XCTAssertGreaterThan(dark.redComponent, 0.8)
    }

    // Value: protects=Rabbit is exactly the hare.fill item the menu bar showed from 2026-12-03 to 2026-12-08;
    //   fails_when=the rabbit is drawn at another size, cut, or not as a template; why_new=Rabbit comes back as a
    //   choice; seam=MenuBarIcon.image; no_claim=where the menu bar puts the item
    func testRabbitIsTheHareSymbolTheMenuBarShowedBefore() throws {
        // Arrange
        let hare = try XCTUnwrap(NSImage(systemSymbolName: "hare.fill", accessibilityDescription: nil))

        // Act
        let rabbit = MenuBarIcon.image(.rabbit, badged: false)

        // Assert
        XCTAssertTrue(rabbit.isTemplate)
        XCTAssertEqual(rabbit.size, hare.size)
        let differing = zip(opacities(of: rabbit).joined(), opacities(of: hare).joined()).filter { abs($0 - $1) > 0.01 }
        XCTAssertEqual(differing.count, 0)
    }

    // Value: protects=whichever tinted style the owner picks, an ended sign-in shows as the same dot and the picture
    //   is not dimmed; fails_when=a style loses the dot, moves it, or draws the rest fainter; why_new=Menu Bar Icon is
    //   new; seam=MenuBarIcon.image; no_claim=AppKit's tint
    func testEveryTintedStyleGetsTheDotInTheTopRightCornerAndKeepsTheRestAsItIs() {
        // Arrange
        let styles: [MenuBarIcon.Style] = [.gaugeTracks, .fiveBars, .threeBars, .rabbit]

        for style in styles {
            // Act
            let plain = opacities(of: MenuBarIcon.image(style, badged: false))
            let badged = opacities(of: MenuBarIcon.image(style, badged: true))

            // Assert
            let width = badged[0].count
            XCTAssertEqual(badged[5][width - 5], 1, accuracy: 0.01, "\(style) has no dot")
            var differing = 0
            for (y, row) in badged.enumerated() {
                for (x, opacity) in row.enumerated()
                where hypot(Double(x) + 0.5 - Double(width - 5), Double(y) + 0.5 - 5) > 9 && abs(opacity - plain[y][x]) > 0.01 {
                    differing += 1
                }
            }
            XCTAssertEqual(differing, 0, "\(style) changes outside the dot")
        }
    }

    // Value: protects=each item of the … menu's Menu Bar Icon shows a small picture of its style at menu size, all on
    //   one canvas so the titles line up, the rabbit in its own proportions; fails_when=a preview is item-sized, a
    //   wider one pushes its title out of line, the rabbit is squashed, or a preview loses its tint rule;
    //   why_new=Menu Bar Icon is new; seam=MenuBarIcon.menuPreview; no_claim=how macOS lays out the menu item
    func testEachMenuItemShowsAPreviewOfItsStyleOnOneCanvasSoTitlesLineUp() throws {
        // Arrange
        let canvas = NSSize(width: 22, height: 16)

        // Act
        let previews = MenuBarIcon.Style.allCases.map { ($0, MenuBarIcon.menuPreview($0)) }

        // Assert
        for (style, preview) in previews {
            XCTAssertEqual(preview.size, canvas, "\(style)")
            XCTAssertEqual(preview.isTemplate, style != .pastelColor, "\(style)")
        }
        // Gauge Tracks is square: the 44-pixel-wide Retina preview leaves its outer 6 columns empty on both sides.
        let gauge = opacities(of: previews[0].1)
        XCTAssertEqual(gauge.map { $0[2] }.max() ?? 1, 0, accuracy: 0.01)
        XCTAssertEqual(gauge.map { $0[41] }.max() ?? 1, 0, accuracy: 0.01)
        // Column 18 crosses the second track.
        XCTAssertGreaterThan(gauge.map { $0[18] }.max() ?? 0, 0.9)
        // The rabbit is wider than tall, so it reaches further out than the square styles.
        let rabbit = opacities(of: previews[4].1)
        XCTAssertGreaterThan(rabbit.flatMap { [$0[4], $0[39]] }.max() ?? 0, 0.5)
    }

    // Value: protects=a new installation shows the dot when a sign-in ends without the owner looking for the
    //   choice; fails_when=the choice starts off; why_new=the choice is new (#3); seam=the preferences;
    //   no_claim=the menu item
    func testANewInstallationBadgesTheIconWhenASignInEnds() {
        // Arrange
        let defaults = isolatedDefaults()

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertTrue(appearance.badgesIcon)
    }

    // Value: protects=the owner's choice to keep the icon plain survives a relaunch; fails_when=the choice is not
    //   saved, or is read back under another key; why_new=the choice is new (#3); seam=the preferences;
    //   no_claim=the menu item
    func testTurningTheDotOffLastsAcrossARelaunch() {
        // Arrange
        let defaults = isolatedDefaults()
        let chosen = PopoverAppearance(defaults: defaults)

        // Act
        chosen.badgesIcon = false
        let relaunched = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertFalse(relaunched.badgesIcon)
        XCTAssertEqual(defaults.object(forKey: "popover-dims-icon-v1") as? Bool, false)
    }

    // Value: protects=an owner who turned the dimming off before 1.6.4 gets no dot either; fails_when=the dot's
    //   choice is read under a new key, so the earlier choice is lost; why_new=the dot replaces the dimming (owner,
    //   2026-12-03); seam=the preferences; no_claim=the menu item
    func testTheChoiceMadeForTheDimmingCarriesOverToTheDot() {
        // Arrange
        let defaults = isolatedDefaults()
        defaults.set(false, forKey: "popover-dims-icon-v1")

        // Act
        let appearance = PopoverAppearance(defaults: defaults)

        // Assert
        XCTAssertFalse(appearance.badgesIcon)
    }

    // Value: protects=an ended OpenAI account badges the menu bar icon and names OpenAI (with account label when
    //   multiple OpenAI orgs exist); fails_when=OpenAI ended sign-ins are omitted from the menu bar dot/tooltip;
    //   no_claim=AppKit menu bar drawing
    func testEndedOpenAIAccountBadgesMenuBarIconAndNamesAccountInTooltip() {
        // Arrange
        let openAI = ProviderSnapshot(
            cards: [
                QuotaCard(id: "org-alpha1111", title: "owner@example.invalid", subtitle: "Personal · alph",
                          badge: "Tier 4", lines: [], retrieved: Date(timeIntervalSince1970: 1_797_000_000)),
                QuotaCard(id: "org-beta2222", title: "owner@example.invalid", subtitle: "Personal · beta",
                          badge: "Tier 4", lines: [], retrieved: Date(timeIntervalSince1970: 1_797_000_000))
            ],
            problems: ["org-beta2222": .signInEnded],
            connected: true
        )

        // Act
        let look = MenuBarIcon.look(codeRabbit: .ready, providers: [(OpenAIUsage.text.name, openAI)],
                                    badgesWhenASignInEnds: true)

        // Assert
        XCTAssertEqual(look, MenuBarIcon.Look(
            badged: true,
            toolTip: "MyUsage\nSign-in ended: OpenAI (owner@example.invalid · Personal · beta)"
        ))
    }
}
