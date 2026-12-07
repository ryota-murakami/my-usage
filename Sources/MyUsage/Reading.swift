import Foundation

/// One refill band as reported for the current user.
///
/// A bounded band such as `0-49` has a threshold and a percentage. An open-ended band such as `80+` has neither,
/// so both are optional. Records saved by 1.1.1 always carry both and decode unchanged. A window without any
/// review activity has no rate at all; ``SavedUsage/noActivity`` records that case.
struct RateReading: Codable, Equatable {
    /// Text of the refill card when the window held neither an event nor a transition.
    static let noActivityText = "No review activity in the last 7 days"
    /// Text in place of the bar in the highest band, which has no threshold.
    static let highestBandText = "Highest band · no threshold"

    /// What the refill card draws under its count line.
    enum Gauge: Equatable {
        /// A bar filled to the share of the band used, from 0 to 100.
        case share(Double)
        /// A note in place of the bar. The official card draws a full bar in the highest band, which can read as
        /// "all used" (#8).
        case highestBand
    }

    let hourly: Double
    let used: Int
    let threshold: Int?
    let percent: Double?
    let observed: String?

    /// What the refill card draws under the count line: the share of a bounded band, or the highest band's note.
    /// ``PopoverView`` draws it.
    var gauge: Gauge { percent.map(Gauge.share) ?? .highestBand }

    var isValid: Bool {
        guard hourly.isFinite, hourly >= 0, used >= 0 else { return false }
        switch (threshold, percent) {
        case (nil, nil):
            // An open-ended band has no upper bound to measure against.
            return true
        case let (threshold?, percent?):
            return threshold > 0 && (0...100).contains(percent)
        default:
            // A threshold without a percentage, or the reverse, was never produced by any reader.
            return false
        }
    }

    /// The count line of the refill card: "45 out of 50 reviews used" in a bounded band, and
    /// "84 reviews used in the past 7 days" in an open-ended one, as the official card words it.
    var usedText: String {
        guard let threshold else { return "\(used) reviews used in the past 7 days" }
        return "\(used) out of \(threshold) reviews used"
    }

    /// The count line for the chosen gauge mode: shows remaining reviews (`5 out of 50 reviews left`) in a
    /// bounded band when `mode == .remaining`, and keeps ``usedText`` in `.used` mode or open-ended bands.
    ///
    /// - Parameter mode: The active ``PopoverAppearance/GaugeMode``.
    /// - Returns: Mode-appropriate count text for the CodeRabbit refill panel.
    func countText(for mode: PopoverAppearance.GaugeMode) -> String {
        guard mode == .remaining, let threshold else { return usedText }
        return "\(max(0, threshold - used)) out of \(threshold) reviews left"
    }
}

/// Source-local calendar date and mutually exclusive review outcomes.
struct UsageDay: Codable, Equatable, Identifiable {
    let date: String
    let within: Int
    let limited: Int
    let credits: Int
    var id: String { date }
    var total: Int { within + limited + credits }
}

/// One interval from the personal chart. Its boundaries may cover partial days.
struct ActivityReading: Codable, Equatable {
    let period: String
    let timezone: String
    let days: [UsageDay]

    /// The chart opens on the busiest day, breaking ties by the latest source-local date.
    /// While exploring the chart, a chosen date stays selected as long as it is in the interval.
    func selectedDay(for date: String?) -> UsageDay? {
        if let date, let chosen = days.first(where: { $0.date == date }) { return chosen }
        return days.max { ($0.total, $0.date) < ($1.total, $1.date) }
    }

    var isValid: Bool {
        guard !period.isEmpty, !timezone.isEmpty, !days.isEmpty,
              days.count <= 366 else { return false }
        var last = ""
        for day in days {
            // Compare ISO calendar labels without reinterpreting them in the Mac's timezone.
            guard day.date.count == 10, day.date > last,
                  day.date.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                  Self.isCalendarDate(day.date),
                  [day.within, day.limited, day.credits].allSatisfy({ (0...100_000_000).contains($0) })
            else { return false }
            last = day.date
        }
        return true
    }

    /// Rejects labels such as `2026-02-30` that match the ISO shape but name no Gregorian day.
    ///
    /// It protects the chart from a response or a saved record that names a day the calendar does not have.
    ///
    /// @param label - A `YYYY-MM-DD` label whose shape the caller has already checked.
    /// @returns Whether the label names a real day. Leap days such as `2024-02-29` remain valid.
    private static func isCalendarDate(_ label: String) -> Bool {
        let parts = label.split(separator: "-").compactMap { Int($0) }
        guard parts.count == 3 else { return false }
        var calendar = Calendar(identifier: .gregorian)
        // UTC keeps the check independent of the Mac's timezone and daylight-saving transitions.
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let components = DateComponents(calendar: calendar, year: parts[0], month: parts[1], day: parts[2])
        return components.isValidDate
    }
}

/// One local identity record. Retrieval dates and the previous visible rate have different lifetimes.
///
/// `UsageCache` stores it and `UsageModel` presents it. A record saved by 1.1.1 decodes as it is: its `tabID` and
/// `documentTimeOrigin` keys are ignored, and it never carries ``noActivity``.
struct SavedUsage: Codable {
    let account: String
    let organization: String
    var rate: RateReading?
    var rateRetrieved: Date?
    var activity: ActivityReading?
    var activityRetrieved: Date?
    var previousVisitRate: Double?
    /// `true` when the reading found no review activity in the window, so the missing rate is a result, not a gap.
    var noActivity: Bool? = nil

    /// Whether the record holds the refill panel: a rate, or the fact that there was no activity.
    var hasRefill: Bool { rate != nil || noActivity == true }
}
