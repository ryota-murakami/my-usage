import XCTest
@testable import MyUsage

final class ReadingTests: XCTestCase {
    // MARK: Refill forms

    func testABoundedBandIsValidAndCountsUsedOutOfTheThreshold() {
        // Arrange
        let rate = RateReading(hourly: 10, used: 45, threshold: 50, percent: 90, observed: "Nov 28, 2026 at 18:51")

        // Act
        let valid = rate.isValid
        let text = rate.usedText

        // Assert
        XCTAssertTrue(valid)
        XCTAssertEqual(text, "45 out of 50 reviews used")
    }

    func testAnOpenEndedBandIsValidAndCountsReviewsInThePastSevenDays() {
        // Arrange
        let rate = RateReading(hourly: 12, used: 84, threshold: nil, percent: nil, observed: "Nov 28, 2026 at 18:51")

        // Act
        let valid = rate.isValid
        let text = rate.usedText

        // Assert
        XCTAssertTrue(valid)
        XCTAssertEqual(text, "84 reviews used in the past 7 days")
    }

    func testBoundedBandCountTextSwitchesBetweenUsedAndRemainingAndClampsOverflowAtZero() {
        // Arrange
        let bounded = RateReading(hourly: 10, used: 45, threshold: 50, percent: 90, observed: nil)
        let overThreshold = RateReading(hourly: 10, used: 53, threshold: 50, percent: 100, observed: nil)

        // Act
        let boundedUsed = bounded.countText(for: .used)
        let boundedRemaining = bounded.countText(for: .remaining)
        let overflowRemaining = overThreshold.countText(for: .remaining)

        // Assert
        XCTAssertEqual(boundedUsed, "45 out of 50 reviews used")
        XCTAssertEqual(boundedRemaining, "5 out of 50 reviews left")
        XCTAssertEqual(overflowRemaining, "0 out of 50 reviews left")
    }

    func testOpenEndedBandCountTextKeepsUsedWordingInRemainingMode() {
        // Arrange
        let openEnded = RateReading(hourly: 12, used: 84, threshold: nil, percent: nil, observed: nil)

        // Act
        let text = openEnded.countText(for: .remaining)

        // Assert
        XCTAssertEqual(text, "84 reviews used in the past 7 days")
    }

    func testAThresholdWithoutAPercentageIsRejected() {
        // Arrange
        let rate = RateReading(hourly: 10, used: 45, threshold: 50, percent: nil, observed: nil)

        // Act
        let valid = rate.isValid

        // Assert
        XCTAssertFalse(valid)
    }

    func testTheNoActivityCardTextNamesTheSevenDayWindow() {
        // Arrange
        let expected = "No review activity in the last 7 days"

        // Act
        let text = RateReading.noActivityText

        // Assert
        XCTAssertEqual(text, expected)
    }

    // Value: protects=the highest band draws a note in place of a full bar, so it cannot read as "all used", and
    //   a bounded band keeps its bar; fails_when=the open-ended band gets a full bar again; why_new=decision on #8;
    //   seam=none; no_claim=how the note looks in each theme (the drawn states show it)
    func testTheHighestBandDrawsANoteInPlaceOfAFullBar() {
        // Arrange
        let highest = RateReading(hourly: 4, used: 83, threshold: nil, percent: nil, observed: nil)
        let bounded = RateReading(hourly: 10, used: 45, threshold: 50, percent: 90, observed: nil)

        // Act
        let gauges = [highest.gauge, bounded.gauge]

        // Assert
        XCTAssertEqual(gauges, [.highestBand, .share(90)])
        XCTAssertEqual(RateReading.highestBandText, "Highest band · no threshold")
    }

    // MARK: Records written by 1.1.1

    func testARateSavedBy111StillDecodesWithItsThresholdAndPercentage() throws {
        // Arrange
        let json = #"{"hourly":10,"used":45,"threshold":50,"percent":90,"observed":"Nov 28, 2026 at 18:51"}"#

        // Act
        let rate = try JSONDecoder().decode(RateReading.self, from: Data(json.utf8))

        // Assert
        XCTAssertEqual(rate, RateReading(hourly: 10, used: 45, threshold: 50, percent: 90, observed: "Nov 28, 2026 at 18:51"))
        XCTAssertTrue(rate.isValid)
    }

    func testARecordSavedBy111WithItsTabKeysStillDecodes() throws {
        // Arrange
        let json = """
            {"account":"github:1001","organization":"laststance",\
            "rate":{"hourly":10,"used":45,"threshold":50,"percent":90,"observed":"Nov 28, 2026 at 18:51"},\
            "rateRetrieved":786000000,\
            "activity":{"period":"Nov 21 – Nov 28 (Asia/Tokyo)","timezone":"Asia/Tokyo",\
            "days":[{"date":"2026-11-27","within":2,"limited":0,"credits":0}]},\
            "activityRetrieved":786000060,"previousVisitRate":8,\
            "tabID":42,"documentTimeOrigin":1764300000000.5}
            """

        // Act
        let record = try JSONDecoder().decode(SavedUsage.self, from: Data(json.utf8))

        // Assert
        XCTAssertEqual(record.account, "github:1001")
        XCTAssertEqual(record.organization, "laststance")
        XCTAssertEqual(record.rate, RateReading(hourly: 10, used: 45, threshold: 50, percent: 90, observed: "Nov 28, 2026 at 18:51"))
        XCTAssertEqual(record.rateRetrieved, Date(timeIntervalSinceReferenceDate: 786_000_000))
        XCTAssertEqual(record.activity, ActivityReading(period: "Nov 21 – Nov 28 (Asia/Tokyo)", timezone: "Asia/Tokyo",
                                                        days: [UsageDay(date: "2026-11-27", within: 2, limited: 0, credits: 0)]))
        XCTAssertEqual(record.activityRetrieved, Date(timeIntervalSinceReferenceDate: 786_000_060))
        XCTAssertEqual(record.previousVisitRate, 8)
        XCTAssertNil(record.noActivity)
        XCTAssertTrue(record.hasRefill)
    }

    // MARK: Refill to rate

    func testABoundedRefillBecomesARateWithThresholdPercentageAndObservedText() {
        // Arrange
        let refill = CodeRabbitUsage.Refill.bounded(hourly: 10, used: 45, threshold: 50, percent: 90,
                                                   observed: Date(timeIntervalSince1970: 0),
                                                   observedText: "Nov 28, 2026 at 18:51")

        // Act
        let rate = refill.rate

        // Assert
        XCTAssertEqual(rate, RateReading(hourly: 10, used: 45, threshold: 50, percent: 90, observed: "Nov 28, 2026 at 18:51"))
    }

    func testAnOpenEndedRefillBecomesARateWithoutThresholdOrPercentage() {
        // Arrange
        let refill = CodeRabbitUsage.Refill.openEnded(hourly: 12, used: 84, observed: Date(timeIntervalSince1970: 0),
                                                     observedText: "Nov 28, 2026 at 18:51")

        // Act
        let rate = refill.rate

        // Assert
        XCTAssertEqual(rate, RateReading(hourly: 12, used: 84, threshold: nil, percent: nil, observed: "Nov 28, 2026 at 18:51"))
    }

    func testARefillWithoutActivityCarriesTheResolvedBaseBandRate() {
        // Arrange
        let refill = CodeRabbitUsage.Refill.noActivity

        // Act
        let rate = refill.rate

        // Assert
        XCTAssertEqual(rate, RateReading(hourly: 10, used: 0, threshold: 50, percent: 0, observed: nil))
        XCTAssertNil(CodeRabbitUsage.Refill.bandUnknown.rate)
    }

    // MARK: Saved refill panel

    func testASavedRecordHasARefillPanelWithARateOrWithNoActivity() {
        // Arrange
        let withRate = SavedUsage(account: "github:1001", organization: "laststance",
                                  rate: RateReading(hourly: 10, used: 45, threshold: 50, percent: 90, observed: nil),
                                  rateRetrieved: nil, activity: nil, activityRetrieved: nil, previousVisitRate: nil)
        let quiet = SavedUsage(account: "github:1001", organization: "laststance", rate: nil, rateRetrieved: nil,
                               activity: nil, activityRetrieved: nil, previousVisitRate: nil, noActivity: true)
        let unmarked = SavedUsage(account: "github:1001", organization: "laststance", rate: nil, rateRetrieved: nil,
                                  activity: nil, activityRetrieved: nil, previousVisitRate: nil, noActivity: false)
        let empty = SavedUsage(account: "github:1001", organization: "laststance", rate: nil, rateRetrieved: nil,
                               activity: nil, activityRetrieved: nil, previousVisitRate: nil)

        // Act
        let panels = [withRate.hasRefill, quiet.hasRefill, unmarked.hasRefill, empty.hasRefill]

        // Assert
        XCTAssertEqual(panels, [true, true, false, false])
    }

    // MARK: Refill ranges

    // Generated by /gstack-ship test coverage audit, pass 1.
    // Value: protects=RateReading.isValid rejects rates no reader produces (negative, non-finite, zero threshold,
    //   percent over 100, percent without threshold); fails_when=a range guard in isValid is removed or loosened;
    //   why_new=ReadingTests covered only threshold-without-percent; seam=none; no_claim=none beyond protects
    func testARateOutsideThePossibleRangesIsRejectedSoASavedRecordCannotShowIt() {
        // Arrange
        let impossible = [
            RateReading(hourly: -1, used: 4, threshold: 25, percent: 16, observed: nil),
            RateReading(hourly: .nan, used: 4, threshold: 25, percent: 16, observed: nil),
            RateReading(hourly: .infinity, used: 4, threshold: nil, percent: nil, observed: nil),
            RateReading(hourly: 7, used: -1, threshold: 25, percent: 16, observed: nil),
            RateReading(hourly: 7, used: 4, threshold: 0, percent: 16, observed: nil),
            RateReading(hourly: 7, used: 4, threshold: 25, percent: 100.5, observed: nil),
            RateReading(hourly: 7, used: 4, threshold: 25, percent: -0.5, observed: nil),
            RateReading(hourly: 7, used: 4, threshold: nil, percent: 16, observed: nil),
        ]
        let edges = [
            RateReading(hourly: 0, used: 0, threshold: 1, percent: 0, observed: nil),
            RateReading(hourly: 7, used: 25, threshold: 25, percent: 100, observed: nil),
        ]

        // Act
        let impossibleValid = impossible.map(\.isValid)
        let edgesValid = edges.map(\.isValid)

        // Assert
        XCTAssertEqual(impossibleValid, [false, false, false, false, false, false, false, false])
        XCTAssertEqual(edgesValid, [true, true])
    }
}
