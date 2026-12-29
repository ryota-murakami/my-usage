import XCTest
@testable import MyUsage

/// The texts and colours of a provider card's rows: countdowns, money and the warnings.
final class QuotaTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_000_000)

    // Value: protects=a credit that ends in 16 days and 8 hours reads "16d 8h"; fails_when=days or hours are
    //   computed from the wrong unit; why_new=new formatter; seam=none; no_claim=none beyond protects
    func testACountdownOfDaysAndHoursNamesBoth() {
        // Arrange
        let end = now.addingTimeInterval(16 * 86_400 + 8 * 3_600)

        // Act
        let text = Quota.countdown(to: end, now: now)

        // Assert
        XCTAssertEqual(text, "16d 8h")
    }

    // Value: protects=a whole number of days shows no "0h"; fails_when=the zero unit is printed; why_new=new
    //   formatter; seam=none; no_claim=none beyond protects
    func testACountdownOfWholeDaysLeavesTheZeroHoursOut() {
        // Arrange
        let end = now.addingTimeInterval(16 * 86_400)

        // Act
        let text = Quota.countdown(to: end, now: now)

        // Assert
        XCTAssertEqual(text, "16d")
    }

    // Value: protects=from 100 days on a countdown names the days alone, so it fits its column; fails_when=a
    //   credit that ends in months is cut to "153d…"; why_new=seen in the drawn popover; seam=none; no_claim=the drawn width
    func testACountdownOfAHundredDaysOrMoreLeavesTheHoursOut() {
        // Arrange
        let ends = [now.addingTimeInterval(99 * 86_400 + 23 * 3_600), now.addingTimeInterval(100 * 86_400 + 5 * 3_600),
                    now.addingTimeInterval(153 * 86_400 + 14 * 3_600)]

        // Act
        let texts = ends.map { Quota.countdown(to: $0, now: now) }

        // Assert
        XCTAssertEqual(texts, ["99d 23h", "100d", "153d"])
    }

    // Value: protects=under a day the countdown shows hours and minutes; fails_when=the hour branch is skipped;
    //   why_new=new formatter; seam=none; no_claim=none beyond protects
    func testACountdownUnderADayShowsHoursAndMinutes() {
        // Arrange
        let end = now.addingTimeInterval(4 * 3_600 + 12 * 60)

        // Act
        let text = Quota.countdown(to: end, now: now)

        // Assert
        XCTAssertEqual(text, "4h 12m")
    }

    // Value: protects=61 seconds left read "2m", never less time than is left; fails_when=minutes are rounded
    //   down; why_new=new formatter; seam=none; no_claim=none beyond protects
    func testACountdownRoundsMinutesUp() {
        // Arrange
        let end = now.addingTimeInterval(61)

        // Act
        let text = Quota.countdown(to: end, now: now)

        // Assert
        XCTAssertEqual(text, "2m")
    }

    // Value: protects=an end that has passed reads "now", not a negative time; fails_when=the guard for the
    //   past is dropped; why_new=new formatter; seam=none; no_claim=none beyond protects
    func testACountdownToAPastMomentReadsNow() {
        // Arrange
        let end = now.addingTimeInterval(-30)

        // Act
        let text = Quota.countdown(to: end, now: now)

        // Assert
        XCTAssertEqual(text, "now")
    }

    // Value: protects=20000 cents show as $200.00 and -44 cents as -$0.44; fails_when=the minor unit is not
    //   divided or the sign is lost; why_new=new formatter; seam=none; no_claim=none beyond protects
    func testMoneyInCentsShowsDollarsAndKeepsANegativeSign() {
        // Arrange
        let granted = 20_000
        let unpaid = -44

        // Act
        let texts = [Quota.money(minor: granted, exponent: 2, currency: "USD"),
                     Quota.money(minor: unpaid, exponent: 2, currency: "USD")]

        // Assert
        XCTAssertEqual(texts, ["$200.00", "-$0.44"])
    }

    // Value: protects=an amount in another currency keeps that currency; fails_when=the code is ignored and
    //   dollars are printed; why_new=new formatter; seam=none; no_claim=none beyond protects
    func testMoneyInAnotherCurrencyKeepsItsCurrency() {
        // Arrange
        let minor = 1_250

        // Act
        let text = Quota.money(minor: minor, exponent: 2, currency: "EUR")

        // Assert
        XCTAssertEqual(text, "€12.50")
    }

    // Value: protects=a weekly allowance turns orange at 70 % and red at 90 %, and a credit bar never does;
    //   fails_when=a threshold moves or credits are tinted by use; why_new=new rule; seam=none; no_claim=the drawn colour
    func testAnAllowanceBarWarnsFromSeventyPercentAndACreditBarNever() {
        // Arrange
        let shares: [Double] = [69, 70, 89, 90]

        // Act
        let allowance = shares.map { Quota.barTint(usedPercent: $0, kind: .allowance) }
        let credit = shares.map { Quota.barTint(usedPercent: $0, kind: .credit) }

        // Assert
        XCTAssertEqual(allowance, [.normal, .warning, .warning, .critical])
        XCTAssertEqual(credit, [.normal, .normal, .normal, .normal])
    }

    // Value: protects=a credit with money left warns in its last 72 hours; fails_when=the warning shows for a
    //   used-up credit or a far-off end; why_new=new rule; seam=none; no_claim=the drawn colour
    func testACreditWithMoneyLeftWarnsInItsLastSeventyTwoHours() {
        // Arrange
        let soon = now.addingTimeInterval(71 * 3_600)
        let later = now.addingTimeInterval(73 * 3_600)

        // Act
        let tints = [Quota.countdownTint(usedPercent: 10, ends: soon, kind: .credit, now: now),
                     Quota.countdownTint(usedPercent: 10, ends: later, kind: .credit, now: now),
                     Quota.countdownTint(usedPercent: 100, ends: soon, kind: .credit, now: now),
                     Quota.countdownTint(usedPercent: 10, ends: soon, kind: .allowance, now: now)]

        // Assert
        XCTAssertEqual(tints, [.warning, .normal, .normal, .normal])
    }

    // Value: protects=an expiry with fractional seconds is read like one without; fails_when=only one form
    //   parses and the countdown disappears; why_new=new parser; seam=none; no_claim=other date forms
    func testAnExpiryParsesWithAndWithoutFractionalSeconds() {
        // Arrange
        let plain = "2026-12-16T00:00:00Z"
        let fractional = "2026-12-16T00:00:00.000Z"

        // Act
        let dates = [Quota.timestamp(plain), Quota.timestamp(fractional), Quota.timestamp("next Tuesday")]

        // Assert
        XCTAssertEqual(dates, [Date(timeIntervalSince1970: 1_797_379_200), Date(timeIntervalSince1970: 1_797_379_200), nil])
    }

    // Value: protects=an expiry with microseconds, with an offset, or without a zone still gives a countdown;
    //   fails_when=a grant's end is dropped because the Console writes its timestamp another way;
    //   why_new=the signed-in response was not seen, so each plausible form is accepted; seam=none;
    //   no_claim=the form the Console really uses
    func testAnExpiryParsesInEveryFormAServerIsLikelyToWrite() {
        // Arrange
        let forms = ["2026-12-16T00:00:00.000000Z", "2026-12-16T00:00:00+00:00", "2026-12-16T09:00:00+09:00",
                     "2026-12-16T00:00:00", "2026-12-16T00:00:00.000", "2026-12-16"]

        // Act
        let dates = forms.map { Quota.timestamp($0)?.timeIntervalSince1970 }

        // Assert
        XCTAssertEqual(dates, [1_797_379_200, 1_797_379_200, 1_797_379_200, 1_797_379_200, 1_797_379_200, nil])
    }

    // Value: protects=each problem writes its own log code and names its cause; fails_when=a problem logs as
    //   another or drops its rule; why_new=new enum; seam=none; no_claim=the unified log itself
    func testEachProblemWritesItsOwnLogCodeAndCause() {
        // Arrange
        let problems: [QuotaProblem] = [.signInEnded, .accessDenied, .formatChanged(rule: "console_amount"),
                                        .unavailable(status: "503"), .offline, .keychainLocked,
                                        .unexpected(code: "keychain:read:-25291")]

        // Act
        let codes = problems.map(\.logCode.rawValue)
        let details = problems.map(\.logDetail)

        // Assert
        XCTAssertEqual(codes, ["sign_in_expired", "unavailable", "format_changed", "unavailable", "offline", "unexpected",
                               "unexpected"])
        XCTAssertEqual(details, [nil, "status=billing_denied", "rule=console_amount", "status=503", nil,
                                 "error=keychain:locked", "error=keychain:read:-25291"])
    }

    // Value: protects=a card that could not be refreshed is drawn at 60 % and a card that reads at full
    //   strength, the plan's number for a stale card; fails_when=a stale card looks like a fresh one, or is
    //   dimmed until it cannot be read; why_new=the title row is dimmed with the rows now; seam=none;
    //   no_claim=the drawn card (the number only)
    func testACardThatCouldNotBeRefreshedIsDrawnAtSixtyPercent() {
        // Arrange
        let problems: [QuotaProblem?] = [nil, .signInEnded, .offline, .formatChanged(rule: "muse_action")]

        // Act
        let strengths = problems.map { QuotaCardView.opacity(of: $0) }

        // Assert
        XCTAssertEqual(strengths, [1, 0.6, 0.6, 0.6])
    }

    // Value: protects=VoiceOver reads a credit row with what is left, the used share and when it ends, and an
    //   allowance row with the used share once and when it resets; fails_when=the share is read twice or a
    //   reset is called an end; why_new=the Muse row's value is the share itself; seam=none; no_claim=VoiceOver itself (text only)
    func testVoiceOverReadsACreditRowAndAnAllowanceRowEachInItsOwnWords() {
        // Arrange
        let credit = (label: "API credit (Ultra)", used: 75.0, value: "$50.00 left", countdown: "16d 8h")
        let allowance = (label: "Weekly", used: 9.0, value: "9% used", countdown: "3d 2h")

        // Act
        let spoken = [
            QuotaCardView.spokenMeter(label: credit.label, usedPercent: credit.used, value: credit.value,
                                      countdown: credit.countdown, kind: .credit),
            QuotaCardView.spokenMeter(label: allowance.label, usedPercent: allowance.used, value: allowance.value,
                                      countdown: allowance.countdown, kind: .allowance),
            QuotaCardView.spokenMeter(label: allowance.label, usedPercent: allowance.used, value: allowance.value,
                                      countdown: nil, kind: .allowance)
        ]

        // Assert
        XCTAssertEqual(spoken, ["API credit (Ultra), $50.00 left, 75% used, ends in 16d 8h",
                                "Weekly, 9% used, resets in 3d 2h", "Weekly, 9% used"])
    }

    func testVoiceOverReadsCreditAndAllowanceRowsInRemainingAndUsedGaugeModes() {
        // Arrange
        let credit = (label: "API credit (Ultra)", used: 75.0, value: "$50.00 left", countdown: "16d 8h")
        let muse = (label: "Weekly", used: 9.0, value: "9% used", countdown: "3d 2h")
        let antigravity = (label: "Weekly", used: 59.0, value: "41% left", countdown: "4d 5h")
        let vercelPro = (label: "Included credit", used: 61.5, value: "$7.70 left", countdown: "16d")

        // Act
        let spoken = [
            QuotaCardView.spokenMeter(label: credit.label, usedPercent: credit.used, value: credit.value,
                                      countdown: credit.countdown, kind: .credit, mode: .remaining),
            QuotaCardView.spokenMeter(label: muse.label, usedPercent: muse.used, value: muse.value,
                                      countdown: muse.countdown, kind: .allowance, mode: .remaining),
            QuotaCardView.spokenMeter(label: antigravity.label, usedPercent: antigravity.used, value: antigravity.value,
                                      countdown: antigravity.countdown, kind: .allowance, mode: .used),
            QuotaCardView.spokenMeter(label: antigravity.label, usedPercent: antigravity.used, value: antigravity.value,
                                      countdown: antigravity.countdown, kind: .allowance, mode: .remaining),
            QuotaCardView.spokenMeter(label: vercelPro.label, usedPercent: vercelPro.used, value: vercelPro.value,
                                      countdown: vercelPro.countdown, kind: .allowance, mode: .used),
            QuotaCardView.spokenMeter(label: vercelPro.label, usedPercent: vercelPro.used, value: vercelPro.value,
                                      countdown: vercelPro.countdown, kind: .allowance, mode: .remaining)
        ]

        // Assert
        XCTAssertEqual(spoken, [
            "API credit (Ultra), $50.00 left, 25% left, ends in 16d 8h",
            "Weekly, 91% left, resets in 3d 2h",
            "Weekly, 59% used, resets in 4d 5h",
            "Weekly, 41% left, resets in 4d 5h",
            "Included credit, $7.70 left, 62% used, resets in 16d",
            "Included credit, $7.70 left, 38% left, resets in 16d"
        ])
    }

    // Value: protects=stored 1.11.0 QuotaCard JSON without idleChip decodes cleanly on upgrade, and VoiceOver reads
    //   idleChip ("5h window") without saying "resets in"; fails_when=adding idleChip breaks stored UserDefaults cards
    //   or VoiceOver says "resets in 5h window"; why_new=Antigravity 5-hour idleChip (#69); seam=JSONDecoder;
    //   no_claim=live VoiceOver speech synthesizer
    func testLegacyMeterJSONWithoutIdleChipDecodesAndVoiceOverSpeaksIdleChipCleanly() throws {
        // Arrange: exact synthesized Codable shape written by MyUsage 1.11.0 (no idleChip key).
        let legacyJSON = Data("""
        {
          "id": "antigravity:3p",
          "title": "Claude and GPT models",
          "lines": [
            {
              "meter": {
                "label": "5-hour",
                "usedPercent": 0,
                "value": "100% left",
                "kind": "allowance"
              }
            }
          ],
          "retrieved": 1000
        }
        """.utf8)

        // Act
        let decoded = try JSONDecoder().decode(QuotaCard.self, from: legacyJSON)
        let spokenUsed = QuotaCardView.spokenMeter(
            label: "5-hour", usedPercent: 0, value: "100% left", countdown: nil, idleChip: "5h window",
            kind: .allowance, mode: .used
        )
        let spokenRemaining = QuotaCardView.spokenMeter(
            label: "5-hour", usedPercent: 0, value: "100% left", countdown: nil, idleChip: "5h window",
            kind: .allowance, mode: .remaining
        )

        // Assert
        XCTAssertEqual(decoded.lines, [
            .meter(label: "5-hour", usedPercent: 0, value: "100% left", ends: nil, kind: .allowance, idleChip: nil)
        ])
        XCTAssertEqual(spokenUsed, "5-hour, 0% used, 5h window")
        XCTAssertEqual(spokenRemaining, "5-hour, 100% left, 5h window")
    }

    // Value: protects=fast ASCII timestamp parser matches ISO8601DateFormatter across fractional UTC, numeric offsets,
    //   leap days, pre-1970 dates, and rejects malformed inputs; fails_when=instant diverges on fractional/offset/
    //   pre-1970 dates or malformed input passes; why_new=new fast path in Quota.timestamp; seam=none; no_claim=none
    func testFastTimestampParserMatchesISO8601DateFormatterAcrossFractionalOffsetsLeapDaysAndInvalidInputs() {
        // Arrange
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let wholeSeconds = ISO8601DateFormatter()
        wholeSeconds.formatOptions = [.withInternetDateTime]

        let validSamples = [
            "2026-12-01T00:00:00Z",
            "2026-12-01T23:59:59.5Z",
            "2026-12-01T23:59:59.05Z",
            "2026-12-01T23:59:59.123Z",
            "2026-12-01T23:59:59.123456Z",
            "2024-02-29T12:34:56.789Z",
            "1969-12-31T23:59:59Z",
            "1969-12-31T23:59:59.250Z",
            "2026-12-01T08:00:00+09:00",
            "2026-12-01T08:00:00.250-07:00"
        ]
        let invalidSamples = [
            "",
            "2025-02-29T00:00:00Z",
            "2025-02-29T00:00:00.1234Z",
            "2026-13-01T00:00:00Z",
            "2026-12-32T00:00:00Z",
            "2026-12-01T24:00:00Z",
            "2026-12-01T00:60:00Z",
            "2026-12-01T00:00:60Z",
            "2026-12-01 00:00:00Z",
            "2026-12-01T00:00:00.Z",
            "not-a-timestamp"
        ]

        // Act & Assert
        for sample in validSamples {
            let expected = withFraction.date(from: sample) ?? wholeSeconds.date(from: sample)
            let actual = Quota.timestamp(sample)
            XCTAssertNotNil(actual, "Expected valid date for \(sample)")
            XCTAssertNotNil(expected, "Expected reference date for \(sample)")
            if let actual, let expected {
                XCTAssertEqual(actual.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 0.0005,
                               "Timestamp mismatch for \(sample)")
            }
        }
        for sample in invalidSamples {
            XCTAssertNil(Quota.timestamp(sample), "Expected nil for invalid timestamp \(sample)")
        }
    }

    // Value: protects=rollback to v1.12.3 preserves cached cards without stranding connected providers;
    //   fails_when=unknown enum cases break JSONDecoder on v1.12.3 or v1.12.3 JSON fails on v1.12.4;
    //   why_new=additive fields replace breaking enum cases; seam=JSONDecoder; no_claim=live downgrade install
    func testV1124AdditiveQuotaLineAndSpendSegmentFieldsDecodeCleanlyUnderV1123Shape() throws {
        // Arrange: strict v1.12.3 Codable mirror lacking `ends` on `.amount` and `isTail` on `SpendSegment`.
        struct V1123Segment: Codable, Equatable {
            let label: String
            let amount: Double
            let color: SpendSeriesColor
        }
        enum V1123Line: Codable, Equatable {
            case amount(label: String, value: String)
        }
        let resetsAt = Date(timeIntervalSince1970: 1_798_000_000)
        let v1124Amount = QuotaLine.amount(label: "Period resets", value: "3d 6h", ends: resetsAt)
        let v1124Segment = SpendSegment(label: "Other", amount: 1.25, color: .purple, isTail: true)
        let v1123AmountJSON = Data(#"{"amount":{"label":"Period resets","value":"3d 6h"}}"#.utf8)
        let v1123SegmentJSON = Data(#"{"label":"Other","amount":1.25,"color":"indigo"}"#.utf8)

        // Act
        let encodedAmount = try JSONEncoder().encode(v1124Amount)
        let encodedSegment = try JSONEncoder().encode(v1124Segment)
        let decodedByV1123Line = try JSONDecoder().decode(V1123Line.self, from: encodedAmount)
        let decodedByV1123Segment = try JSONDecoder().decode(V1123Segment.self, from: encodedSegment)
        let decodedFromV1123Line = try JSONDecoder().decode(QuotaLine.self, from: v1123AmountJSON)
        let decodedFromV1123Segment = try JSONDecoder().decode(SpendSegment.self, from: v1123SegmentJSON)

        // Assert
        XCTAssertEqual(decodedByV1123Line, .amount(label: "Period resets", value: "3d 6h"))
        XCTAssertEqual(decodedByV1123Segment, V1123Segment(label: "Other", amount: 1.25, color: .purple))
        XCTAssertEqual(decodedFromV1123Line, .amount(label: "Period resets", value: "3d 6h", ends: nil))
        XCTAssertEqual(decodedFromV1123Segment, SpendSegment(label: "Other", amount: 1.25, color: .indigo, isTail: nil))
    }

    // Value: protects=VoiceOver reads imminent and expired countdowns naturally without awkward "resets in now";
    //   fails_when=spokenMeter prepends "in" to "now", "ended", or "reset"; why_new=countdown copy fix;
    //   seam=none; no_claim=live VoiceOver synthesizer
    func testSpokenMeterFormatsNowEndedAndResetCleanlyWithoutAwkwardPrepositions() {
        // Arrange & Act
        let creditNow = QuotaCardView.spokenMeter(label: "API credit", usedPercent: 50, value: "$10.00 left",
                                                  countdown: "now", kind: .credit, mode: .used)
        let allowanceNow = QuotaCardView.spokenMeter(label: "Weekly", usedPercent: 50, value: "50% used",
                                                     countdown: "now", kind: .allowance, mode: .used)
        let creditEnded = QuotaCardView.spokenMeter(label: "API credit", usedPercent: 50, value: "$10.00 left",
                                                    countdown: "ended", kind: .credit, mode: .used)
        let allowanceReset = QuotaCardView.spokenMeter(label: "Weekly", usedPercent: 50, value: "50% used",
                                                       countdown: "reset", kind: .allowance, mode: .used)

        // Assert
        XCTAssertEqual(creditNow, "API credit, $10.00 left, 50% used, ends now")
        XCTAssertEqual(allowanceNow, "Weekly, 50% used, resets now")
        XCTAssertEqual(creditEnded, "API credit, $10.00 left, 50% used, ended")
        XCTAssertEqual(allowanceReset, "Weekly, 50% used, reset")
    }

    // Value: protects=a card read last night calls that day yesterday when the popover opens after midnight, and drops
    //   the day before; fails_when=stale spend is shown as today's; why_new=#94; seam=none; no_claim=an open popover at
    //   midnight
    func testACardReadLastNightCallsThatDayYesterdayAfterMidnight() {
        // Arrange: read on 2026-12-29, opened at 00:10 on 2026-12-30, UTC.
        let recent = RecentSpend(days: [
            DaySpend(day: Date(timeIntervalSince1970: 1_798_502_400), percent: 6, value: "$12.00"),
            DaySpend(day: Date(timeIntervalSince1970: 1_798_416_000), percent: 2, value: "$4.00")], through: nil)
        let opened = Date(timeIntervalSince1970: 1_798_589_400)

        // Act
        let today = recent.spend(daysBack: 0, now: opened, calendar: utcCalendar)
        let yesterday = recent.spend(daysBack: 1, now: opened, calendar: utcCalendar)

        // Assert
        XCTAssertNil(today)
        XCTAssertEqual(yesterday?.value, "$12.00")
    }

    // Value: protects=VoiceOver says the two amounts the eye reads by pointing at the row; fails_when=the hover is the
    //   only way to them; why_new=#94; seam=none; no_claim=live VoiceOver
    func testVoiceOverReadsTheSpendOfTodayAndYesterdayWithTheRow() {
        // Arrange & Act
        let spoken = QuotaCardView.spokenMeter(label: "API credit (Ultra)", usedPercent: 54, value: "$92.13 left",
                                               countdown: "4d 11h", kind: .credit, today: "$12.30", yesterday: "$4.10", through: "21:03")

        // Assert
        XCTAssertEqual(spoken, "API credit (Ultra), $92.13 left, 54% used, ends in 4d 11h, today $12.30, yesterday $4.10, as of 21:03")
    }

    // Value: protects=an update keeps the credit rows that 1.14.2 stored; fails_when=the new field makes the stored card
    //   unreadable and the account's last reading is gone; why_new=#94; seam=none; no_claim=none beyond protects
    func testACreditRowStoredBeforeTheSpendWasReadStillDecodes() throws {
        // Arrange: as 1.14.2 wrote it.
        let stored = Data(#"{"meter":{"label":"API credit (Ultra)","usedPercent":54,"value":"$92.00 left","ends":1000,"kind":"credit"}}"#.utf8)

        // Act
        let line = try JSONDecoder().decode(QuotaLine.self, from: stored)

        // Assert
        XCTAssertEqual(line, .meter(label: "API credit (Ultra)", usedPercent: 54, value: "$92.00 left",
                                    ends: Date(timeIntervalSinceReferenceDate: 1_000), kind: .credit, recent: nil))
    }
}
