import XCTest
@testable import MyUsage

final class CodeRabbitUsageTests: XCTestCase {
    /// Loads one synthetic response body from `Fixtures/`.
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
                                "Missing fixture \(name).json")
        return try Data(contentsOf: url)
    }

    /// Parses a hard-coded ISO 8601 timestamp with fractional seconds for comparison with decoded dates.
    private func instant(_ text: String) -> Date {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return parser.date(from: text)!
    }

    private let enUS = Locale(identifier: "en_US")

    // MARK: Requests

    func testTheSessionRequestCarriesTheCookieAndUserAgentWithoutInputOrOrganization() {
        // Arrange
        let cookie = "sess_fake_1"

        // Act
        let request = CodeRabbitUsage.sessionRequest(cookie: cookie, userAgent: "MyUsage/2.0")

        // Assert
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "https://app.coderabbit.ai/trpc/session.getSession")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cr-session=sess_fake_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MyUsage/2.0")
        XCTAssertNil(request.value(forHTTPHeaderField: "x-coderabbitai-organization"))
    }

    func testTheUserRequestSendsTheCurrentOrganizationAsPercentEncodedInputWithoutTheOrganizationHeader() {
        // Arrange
        let organization = "org_test_1"

        // Act
        let request = CodeRabbitUsage.userRequest(cookie: "sess_fake_1", userAgent: "MyUsage/2.0",
                                                  currentOrgID: organization)

        // Assert
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://app.coderabbit.ai/trpc/session.getUser?input=%7B%22currentOrgId%22%3A%22org_test_1%22%7D")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cr-session=sess_fake_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MyUsage/2.0")
        XCTAssertNil(request.value(forHTTPHeaderField: "x-coderabbitai-organization"))
    }

    func testTheHistoryRequestSendsTheSevenDayInputAndTheOrganizationHeader() {
        // Arrange
        let zone = "Asia/Tokyo"

        // Act
        let request = CodeRabbitUsage.historyRequest(cookie: "sess_fake_1", userAgent: "MyUsage/2.0",
                                                     userName: "octo-user", organizationID: "org_test_1",
                                                     timeZoneID: zone)

        // Assert
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString,
                       "https://app.coderabbit.ai/trpc/rateLimit.reviewCapacityUserHistory?input="
                       + "%7B%22deferFindings%22%3Atrue%2C%22limit%22%3A500%2C%22timeZone%22%3A%22Asia%2FTokyo%22"
                       + "%2C%22username%22%3A%22octo-user%22%2C%22windowDays%22%3A7%7D")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-coderabbitai-organization"), "org_test_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "cr-session=sess_fake_1")
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "MyUsage/2.0")
    }

    // MARK: Session and user

    func testTheSessionDecoderReadsOnlyTheCurrentOrganization() throws {
        // Arrange
        let body = try fixture("session")

        // Act
        let session = try CodeRabbitUsage.session(from: body)

        // Assert
        XCTAssertEqual(session, CodeRabbitUsage.SessionInfo(currentOrgID: "org_test_1"))
    }

    func testTheUserDecoderBuildsTheOwnerAccountStringAndOrganization() throws {
        // Arrange
        let body = try fixture("user")

        // Act
        let user = try CodeRabbitUsage.user(from: body)

        // Assert
        XCTAssertEqual(user, CodeRabbitUsage.UserInfo(account: "github:1000001", userName: "octo-user",
                                                      organizationID: "org_test_1", organizationName: "laststance"))
    }

    // MARK: Mapping

    func testABoundedBandShowsUsedOfThresholdWithPercentAndTheNewestEventTime() throws {
        // Arrange
        let body = try fixture("history_bounded")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 45, threshold: 50, percent: 90,
                                                observed: instant("2026-11-28T09:51:12.345Z"),
                                                observedText: "Nov 28, 2026 at 18:51"))
        XCTAssertEqual(reading.activity, ActivityReading(
            period: "Nov 21, 2026 at 18:51 – Nov 28, 2026 at 18:51 (Asia/Tokyo)",
            timezone: "Asia/Tokyo",
            days: [
                UsageDay(date: "2026-11-21", within: 3, limited: 0, credits: 0),
                UsageDay(date: "2026-11-22", within: 2, limited: 7, credits: 0),
                UsageDay(date: "2026-11-23", within: 0, limited: 0, credits: 0),
                UsageDay(date: "2026-11-24", within: 4, limited: 0, credits: 0),
                UsageDay(date: "2026-11-25", within: 5, limited: 0, credits: 0),
                UsageDay(date: "2026-11-26", within: 6, limited: 0, credits: 0),
                UsageDay(date: "2026-11-27", within: 8, limited: 0, credits: 0),
                UsageDay(date: "2026-11-28", within: 10, limited: 0, credits: 0)
            ]))
        XCTAssertTrue(reading.activity.isValid)
    }

    func testAPayloadWrappedInJsonByATransformerReadsTheSameAsAPlainOne() throws {
        // Arrange
        let body = try fixture("history_json_wrapped")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 45, threshold: 50, percent: 90,
                                                observed: instant("2026-11-28T09:51:12.345Z"),
                                                observedText: "Nov 28, 2026 at 18:51"))
        XCTAssertEqual(reading.activity.days.count, 8)
    }

    func testAnOpenEndedBandShowsTheCountWithoutAThreshold() throws {
        // Arrange
        let body = try fixture("history_open_ended")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .openEnded(hourly: 4, used: 83,
                                                  observed: instant("2026-11-28T09:51:12.345Z"),
                                                  observedText: "Nov 28, 2026 at 18:51"))
    }

    func testAWeekWithoutEventsOrTransitionsShowsNoActivityAndStillDrawsTheChart() throws {
        // Arrange
        let body = try fixture("history_no_activity")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .noActivity)
        XCTAssertEqual(reading.activity.days.map(\.date), [
            "2026-11-21", "2026-11-22", "2026-11-23", "2026-11-24",
            "2026-11-25", "2026-11-26", "2026-11-27", "2026-11-28"
        ])
        XCTAssertEqual(reading.activity.days.map(\.total), [0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertTrue(reading.activity.isValid)
    }

    func testALastTransitionNewerThanTheNewestEventBecomesTheCurrentBand() throws {
        // Arrange
        let body = try fixture("history_transition_newer")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 8, used: 52, threshold: 60, percent: 87,
                                                observed: instant("2026-11-28T08:30:00.000Z"),
                                                observedText: "Nov 28, 2026 at 17:30"))
    }

    func testATransitionOnADayWithoutDecisionsIsValidAndObservedAtItsChangeTime() throws {
        // Arrange
        let body = try fixture("history_transition_quiet_day")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 30, threshold: 50, percent: 60,
                                                observed: instant("2026-11-28T01:15:00.000Z"),
                                                observedText: "Nov 28, 2026 at 10:15"))
        XCTAssertEqual(reading.activity.days.last, UsageDay(date: "2026-11-28", within: 0, limited: 0, credits: 0))
    }

    // MARK: Rules

    func testAnUnknownBandLabelFailsTheBandLabelRule() throws {
        // Arrange
        let body = try fixture("history_bad_band_label")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "band_label"))
        }
    }

    func testANewestEventFromAnEarlierDayThanTheNewestBusyDayFailsTheCurrentRecordDateRule() throws {
        // Arrange
        let body = try fixture("history_event_before_newest_day")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError,
                           CodeRabbitUsage.FormatError(rule: "current_record_date"))
        }
    }

    func testADayWhoseOutcomesDoNotAddUpFailsTheDayTotalRule() throws {
        // Arrange
        let body = try fixture("history_day_total_mismatch")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "day_total"))
        }
    }

    func testAnEventWithoutItsUsedCountFailsTheMissingFieldRule() throws {
        // Arrange
        let body = try fixture("history_missing_field")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "missing_field"))
        }
    }

    func testARefillRateSentAsTextFailsTheWrongTypeRule() throws {
        // Arrange
        let body = try fixture("history_wrong_type")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "wrong_type"))
        }
    }

    func testABodyWithoutTheTrpcResultEnvelopeFailsTheEnvelopeRule() throws {
        // Arrange
        let body = try fixture("history_bad_envelope")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "envelope"))
        }
    }

    func testASessionWithoutACurrentOrganizationFailsTheMissingFieldRule() throws {
        // Arrange
        let body = try fixture("session_missing_org")

        // Act
        XCTAssertThrowsError(try CodeRabbitUsage.session(from: body)) { error in
            // Assert
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "missing_field"))
        }
    }

    // MARK: Error bodies

    func testAnUnauthorizedErrorBodyYieldsTheUnauthorizedCode() throws {
        // Arrange
        let body = try fixture("error_unauthorized")

        // Act
        let code = CodeRabbitUsage.errorCode(from: body)

        // Assert
        XCTAssertEqual(code, "UNAUTHORIZED")
    }

    func testAMissingOrganizationHeaderErrorBodyYieldsTheBadRequestCode() throws {
        // Arrange
        let body = try fixture("error_bad_request")

        // Act
        let code = CodeRabbitUsage.errorCode(from: body)

        // Assert
        XCTAssertEqual(code, "BAD_REQUEST")
    }

    func testAnErrorCodeThatIsFreeTextIsNotPassedOn() {
        // Arrange
        let body = Data(#"{"error":{"message":"x","data":{"code":"tok_fake_access leaked"}}}"#.utf8)

        // Act
        let code = CodeRabbitUsage.errorCode(from: body)

        // Assert
        XCTAssertNil(code)
    }

    // MARK: Leakage

    func testNoDecoderErrorContainsTextFromTheResponse() throws {
        // Arrange
        let failingBodies: [(name: String, decode: (Data) throws -> Void)] = [
            ("session_missing_org", { _ = try CodeRabbitUsage.session(from: $0) }),
            ("history_bad_band_label", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_event_before_newest_day", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_day_total_mismatch", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_missing_field", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_wrong_type", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("history_bad_envelope", { _ = try CodeRabbitUsage.reading(from: $0, locale: Locale(identifier: "en_US")) }),
            ("error_unauthorized", { _ = try CodeRabbitUsage.user(from: $0) })
        ]
        let responseText = ["tok_fake", "octo", "example.invalid", "laststance", "org_test_1", "unlimited",
                            "ten per hour", "Asia/Tokyo", "evt_test", "2026-11", "Cookie session"]

        for (name, decode) in failingBodies {
            // Act
            var caught: Error?
            do { try decode(try fixture(name)) } catch { caught = error }

            // Assert
            let error = try XCTUnwrap(caught, "\(name) should fail")
            let texts = [String(describing: error), String(reflecting: error), error.localizedDescription]
            for text in texts {
                for fragment in responseText {
                    XCTAssertFalse(text.contains(fragment), "\(name) error exposes \(fragment): \(text)")
                }
            }
        }
    }

    // MARK: Found in review

    func testDayCountsNearTheIntegerLimitsAreAFormatChangeAndNotACrash() throws {
        // Arrange
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: try fixture("history_bounded")) as? [String: Any])
        var result = try XCTUnwrap(root["result"] as? [String: Any])
        var data = try XCTUnwrap(result["data"] as? [String: Any])
        var days = try XCTUnwrap(data["days"] as? [[String: Any]])
        days[0]["total_decisions"] = 9_223_372_036_854_775_807
        days[0]["blocked_decisions"] = -1
        data["days"] = days
        result["data"] = data
        root["result"] = result
        let body = try JSONSerialization.data(withJSONObject: root)

        // Act and Assert
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "day_total"))
        }
    }

    func testAnOlderEventAndAnEarlierTransitionThatLackFieldsDoNotStopTheReading() throws {
        // Arrange
        let body = try fixture("history_older_records_incomplete")

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bounded(hourly: 10, used: 45, threshold: 50, percent: 90,
                                                observed: instant("2026-11-28T09:51:12.345Z"),
                                                observedText: "Nov 28, 2026 at 18:51"))
        XCTAssertEqual(reading.activity.days.count, 8)
    }

    // MARK: Follow-ups of the 1.2.0 review (#8)

    /// A history fixture with its `days` changed by `change`, re-encoded in the same envelope.
    private func history(_ name: String, changingDays change: (inout [[String: Any]]) -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: try fixture(name)) as? [String: Any])
        var result = try XCTUnwrap(root["result"] as? [String: Any])
        var data = try XCTUnwrap(result["data"] as? [String: Any])
        var days = try XCTUnwrap(data["days"] as? [[String: Any]])
        change(&days)
        data["days"] = days
        result["data"] = data
        root["result"] = result
        return try JSONSerialization.data(withJSONObject: root)
    }

    // Value: protects=a week whose day totals count reviews never reads "No review activity", even when the
    //   history names no event and no transition; fails_when=the refill says no activity beside a busy day;
    //   why_new=decision on #8; seam=none; no_claim=how the live server fills its lists
    func testDayTotalsWithReviewsButNoEventOrTransitionDoNotClaimNoActivity() throws {
        // Arrange
        let body = try history("history_no_activity") { days in
            days[7]["total_decisions"] = 3
            days[7]["within_capacity_decisions"] = 3
        }

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .bandUnknown)
        XCTAssertNil(reading.refill.rate)
        XCTAssertEqual(reading.activity.days.last, UsageDay(date: "2026-11-28", within: 3, limited: 0, credits: 0))
    }

    // Value: protects=a day the history leaves out is drawn as a day without reviews, so every later bar keeps
    //   its date; fails_when=the chart closes the gap and shifts the bars; why_new=decision on #8; seam=none;
    //   no_claim=days missing before the first or after the last day the history names
    func testADayMissingFromTheHistoryIsDrawnAsADayWithoutReviews() throws {
        // Arrange
        let body = try history("history_bounded") { days in days.remove(at: 3) }

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.activity.days.map(\.date), [
            "2026-11-21", "2026-11-22", "2026-11-23", "2026-11-24",
            "2026-11-25", "2026-11-26", "2026-11-27", "2026-11-28"
        ])
        XCTAssertEqual(reading.activity.days[3], UsageDay(date: "2026-11-24", within: 0, limited: 0, credits: 0))
        XCTAssertTrue(reading.activity.isValid)
    }

    // MARK: Zero-review days across full window (#59)

    /// Rewrites top-level fields of a history fixture in the same tRPC envelope.
    private func historyData(_ name: String, changing change: (inout [String: Any]) -> Void) throws -> Data {
        var root = try XCTUnwrap(JSONSerialization.jsonObject(with: try fixture(name)) as? [String: Any])
        var result = try XCTUnwrap(root["result"] as? [String: Any])
        var data = try XCTUnwrap(result["data"] as? [String: Any])
        change(&data)
        result["data"] = data
        root["result"] = result
        return try JSONSerialization.data(withJSONObject: root)
    }

    // Value: protects=trailing days with zero reviews after the last active day still appear on the chart across the
    //   declared window (Nov 30 – Dec 7 with activity only on Nov 30 & Dec 1 -> 8 bars); fails_when=the chart
    //   truncates at the last active day; why_new=user-reported CodeRabbit bug (#59); seam=none; no_claim=live API
    func testTrailingZeroReviewDaysAppearAcrossTheFullWindow() throws {
        // Arrange: matches the real Nov 30 – Dec 7, 2026 Asia/Tokyo window with reviews only on Nov 30 and Dec 1.
        let body = try historyData("history_open_ended") { data in
            data["windowStart"] = "2026-11-29T15:16:00.000Z"
            data["windowEnd"] = "2026-12-06T15:16:00.000Z"
            data["bucketTimeZone"] = "Asia/Tokyo"
            data["days"] = [
                ["day": "2026-11-30", "total_decisions": 22, "within_capacity_decisions": 8,
                 "blocked_decisions": 14, "credit_continuations": 0, "fail_open_decisions": 0],
                ["day": "2026-12-01", "total_decisions": 24, "within_capacity_decisions": 7,
                 "blocked_decisions": 17, "credit_continuations": 0, "fail_open_decisions": 0]
            ]
            data["events"] = [
                ["created_at": "2026-12-01T11:12:00.000Z", "bucket_label": "60+",
                 "reviews_per_hour": 1, "rolling_seven_day_attempts": 84]
            ]
            data["transitions"] = []
        }

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.activity.days.map(\.date), [
            "2026-11-30", "2026-12-01", "2026-12-02", "2026-12-03",
            "2026-12-04", "2026-12-05", "2026-12-06", "2026-12-07"
        ])
        XCTAssertEqual(reading.activity.days.map(\.total), [22, 24, 0, 0, 0, 0, 0, 0])
        XCTAssertTrue(reading.activity.isValid)
    }

    // Value: protects=leading zero-review days before the first active day also appear on the chart;
    //   fails_when=days before days.first are dropped; why_new=window-wide zero-day fill (#59); seam=none; no_claim=none
    func testLeadingZeroReviewDaysAppearBeforeTheFirstActiveDay() throws {
        // Arrange: only the last day of the window has reviews.
        let body = try history("history_bounded") { days in
            days = Array(days.suffix(1))
        }

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.activity.days.map(\.date), [
            "2026-11-21", "2026-11-22", "2026-11-23", "2026-11-24",
            "2026-11-25", "2026-11-26", "2026-11-27", "2026-11-28"
        ])
        XCTAssertEqual(reading.activity.days.map(\.total), [0, 0, 0, 0, 0, 0, 0, 10])
    }

    // Value: protects=an empty server days array in a quiet week renders all zero-count days across the window and
    //   keeps refill as .noActivity; fails_when=empty days throws activity format error; why_new=empty days (#59);
    //   seam=none; no_claim=none
    func testEmptyServerDaysArrayExpandsToZeroCountDaysWithNoActivity() throws {
        // Arrange
        let body = try history("history_no_activity") { days in days.removeAll() }

        // Act
        let reading = try CodeRabbitUsage.reading(from: body, locale: enUS)

        // Assert
        XCTAssertEqual(reading.refill, .noActivity)
        XCTAssertEqual(reading.activity.days.map(\.date), [
            "2026-11-21", "2026-11-22", "2026-11-23", "2026-11-24",
            "2026-11-25", "2026-11-26", "2026-11-27", "2026-11-28"
        ])
        XCTAssertEqual(reading.activity.days.map(\.total), [0, 0, 0, 0, 0, 0, 0, 0])
        XCTAssertTrue(reading.activity.isValid)
    }

    // Value: protects=the window expansion accepts up to 366 inclusive day buckets (matching ActivityReading.isValid)
    //   and rejects 367 days as activity format error; fails_when=off-by-one span cap drops day 366 or accepts 367;
    //   why_new=inclusive 366-day bound (#59); seam=none; no_claim=none
    func testWindowExpansionAccepts366InclusiveBucketsAndRejects367() throws {
        // Arrange: 2026-01-01 through 2027-01-01 is 366 days (span 365); through 2027-01-02 is 367 days (span 366).
        let exactCap = try historyData("history_no_activity") { data in
            data["windowStart"] = "2026-01-01T00:00:00.000Z"
            data["windowEnd"] = "2027-01-01T00:00:00.000Z"
            data["bucketTimeZone"] = "UTC"
            data["days"] = []
        }
        let overCap = try historyData("history_no_activity") { data in
            data["windowStart"] = "2026-01-01T00:00:00.000Z"
            data["windowEnd"] = "2027-01-02T00:00:00.000Z"
            data["bucketTimeZone"] = "UTC"
            data["days"] = []
        }

        // Act
        let reading = try CodeRabbitUsage.reading(from: exactCap, locale: enUS)

        // Assert
        XCTAssertEqual(reading.activity.days.count, 366)
        XCTAssertThrowsError(try CodeRabbitUsage.reading(from: overCap, locale: enUS)) { error in
            XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "activity"))
        }
    }

    // Value: protects=reversed window timestamps and server day entries outside windowStart...windowEnd fail the
    //   activity rule instead of fabricating bogus zero days (plan review R11 / O6); fails_when=out-of-window rows
    //   or inverted windows pass decoding; why_new=plan review R11 (#59); seam=none; no_claim=none
    func testReversedWindowAndOutOfWindowServerDaysFailTheActivityRule() throws {
        // Arrange
        let reversed = try historyData("history_no_activity") { data in
            data["windowStart"] = "2026-11-28T09:51:12.345Z"
            data["windowEnd"] = "2026-11-21T09:51:12.345Z"
            data["days"] = []
        }
        let beforeWindow = try historyData("history_no_activity") { data in
            data["days"] = [
                ["day": "2026-11-20", "total_decisions": 0, "within_capacity_decisions": 0,
                 "blocked_decisions": 0, "credit_continuations": 0, "fail_open_decisions": 0]
            ]
        }
        let afterWindow = try historyData("history_no_activity") { data in
            data["days"] = [
                ["day": "2026-11-29", "total_decisions": 0, "within_capacity_decisions": 0,
                 "blocked_decisions": 0, "credit_continuations": 0, "fail_open_decisions": 0]
            ]
        }

        // Act & Assert
        for body in [reversed, beforeWindow, afterWindow] {
            XCTAssertThrowsError(try CodeRabbitUsage.reading(from: body, locale: enUS)) { error in
                XCTAssertEqual(error as? CodeRabbitUsage.FormatError, CodeRabbitUsage.FormatError(rule: "activity"))
            }
        }
    }

    // MARK: Quiet-week 30-day base band (#69)

    // Value: protects=historyRequest encodes custom windowDays (such as 30 for quiet-week base-band discovery) while
    //   defaulting to 7; fails_when=windowDays is hardcoded to 7; why_new=quiet-week Refill rate (#69);
    //   seam=none; no_claim=live tRPC endpoint
    func testHistoryRequestEncodesCustomWindowDays() {
        // Arrange & Act
        let thirtyDay = CodeRabbitUsage.historyRequest(
            cookie: "sess_fake_1", userAgent: "MyUsage/2.0", userName: "octo-user",
            organizationID: "org_test_1", timeZoneID: "Asia/Tokyo", windowDays: 30
        )

        // Assert
        XCTAssertTrue(thirtyDay.url?.absoluteString.contains("windowDays%22%3A30") == true)
        XCTAssertEqual(thirtyDay.value(forHTTPHeaderField: "x-coderabbitai-organization"), "org_test_1")
    }

    // Value: protects=idleBand scans across ALL events and transitions in 30-day history to find the base band whose
    //   lower bound is 0 even when newer higher-band (50-79, 80+) records sit ahead of it, supports open-ended 0+, and
    //   returns nil when no 0-band exists; fails_when=only events.first is checked or 0+ is mishandled;
    //   why_new=quiet-week Refill rate (#69); seam=none; no_claim=live 30-day payload
    func testIdleBandExtractsZeroLowerBoundBandBehindHigherBandsAndHandlesOpenZeroBand() throws {
        // Arrange: newer events hit 80+ and 50-79; an older transition records the org's custom 0-99 band at 20/hr.
        let behindHigherBands = try historyData("history_no_activity") { data in
            data["events"] = [
                ["created_at": "2026-11-15T12:00:00.000Z", "bucket_label": "80+",
                 "reviews_per_hour": 1, "rolling_seven_day_attempts": 85],
                ["created_at": "2026-11-14T12:00:00.000Z", "bucket_label": "50-79",
                 "reviews_per_hour": 5, "rolling_seven_day_attempts": 52]
            ]
            data["transitions"] = [
                ["changed_at": "2026-11-10T09:00:00.000Z", "bucket_label": "0-99",
                 "reviews_per_hour": 20, "rolling_seven_day_attempts": 10]
            ]
        }
        let openZeroBand = try historyData("history_no_activity") { data in
            data["events"] = [
                ["created_at": "2026-11-12T08:00:00.000Z", "bucket_label": "0+",
                 "reviews_per_hour": 15, "rolling_seven_day_attempts": 3]
            ]
        }
        let noZeroBand = try historyData("history_no_activity") { data in
            data["events"] = [
                ["created_at": "2026-11-15T12:00:00.000Z", "bucket_label": "50-79",
                 "reviews_per_hour": 5, "rolling_seven_day_attempts": 52]
            ]
            data["transitions"] = []
        }

        // Act
        let extractedCustom = CodeRabbitUsage.idleBand(from: behindHigherBands)
        let extractedOpen = CodeRabbitUsage.idleBand(from: openZeroBand)
        let extractedMissing = CodeRabbitUsage.idleBand(from: noZeroBand)
        let quietWithCustom = try CodeRabbitUsage.reading(from: fixture("history_no_activity"), locale: enUS)
            .withIdleBand(try XCTUnwrap(extractedCustom))

        // Assert
        XCTAssertEqual(extractedCustom, CodeRabbitUsage.IdleBand(hourly: 20, threshold: 100))
        XCTAssertEqual(extractedOpen, CodeRabbitUsage.IdleBand(hourly: 15, threshold: nil))
        XCTAssertNil(extractedMissing)
        XCTAssertEqual(quietWithCustom.refill, .quiet(CodeRabbitUsage.IdleBand(hourly: 20, threshold: 100)))
        XCTAssertEqual(quietWithCustom.refill.rate,
                       RateReading(hourly: 20, used: 0, threshold: 100, percent: 0, observed: nil))
    }
}
