import Foundation

/// How a meter's numbers are judged for colour.
///
/// An allowance warns as it fills up. A credit warns when it is about to expire with money left.
enum MeterKind: String, Codable, Sendable {
    /// A quota that resets, such as a weekly limit: the used share is what matters.
    case allowance
    /// A grant of credit that expires: what is left and how soon it ends is what matters.
    case credit
}

/// Semantic palette key for one spend-chart series, resolved to SwiftUI `Color` in `SpendChartView.swift`.
enum SpendSeriesColor: String, Codable, Equatable, CaseIterable, Sendable {
    case blue, teal, green, purple, orange, pink, indigo, yellow
}

/// One vendor or service slice inside a single day's stacked bar.
struct SpendSegment: Equatable, Codable, Sendable {
    let label: String
    let amount: Double
    let color: SpendSeriesColor
    /// Marks the folded tail bucket (`Other`) so UI renders neutral gray and orders it last without matching display names.
    var isTail: Bool? = nil
}

/// One calendar day (`YYYY-MM-DD`) in a daily spend bar-and-line chart.
struct SpendDay: Equatable, Codable, Sendable, Identifiable {
    let date: String
    let segments: [SpendSegment]
    var id: String { date }
    var total: Double { segments.reduce(0) { $0 + $1.amount } }
}

/// One legend item summarizing a vendor or service color and billing-cycle total.
struct SpendLegendItem: Equatable, Codable, Sendable, Identifiable {
    let label: String
    let total: Double
    let color: SpendSeriesColor
    /// Distinct internal identity so a folded tail row can never collide with a vendor literally named "Other".
    var seriesID: String? = nil
    var id: String { seriesID ?? label }
}

/// Auto-scaled daily spend bar-and-line chart data rendered by `SpendBarLineChartView`.
///
/// Used by Vercel Marketplace (which has no quota upper bound), Vercel Pro daily usage, and Vercel AI Gateway
/// colored spend history.
struct SpendChart: Equatable, Codable, Sendable {
    let periodLabel: String
    let totalLabel: String
    let currency: String
    let days: [SpendDay]
    let legend: [SpendLegendItem]
    let lineColor: SpendSeriesColor
    let emptyMessage: String?

    /// Returns the selected day for `date`, defaulting to the highest-spend day (breaking ties by latest date).
    func selectedDay(for date: String?) -> SpendDay? {
        if let date, let chosen = days.first(where: { $0.date == date }) { return chosen }
        return days.max { ($0.total, $0.date) < ($1.total, $1.date) }
    }

    /// Computes a human-friendly positive Y-axis ceiling in currency units for `maxSpend`.
    ///
    /// Keeps small amounts (such as `$0.06` AI Gateway spend) legible by flooring at `$0.10` and scaling cleanly
    /// through nice `1 / 1.5 / 2 / 2.5 / 3 / 5 / 7.5 / 10` multiples of each decade.
    static func niceCeiling(for maxSpend: Double) -> Double {
        guard maxSpend.isFinite, maxSpend > 0 else { return 1.0 }
        let clamped = max(0.01, maxSpend)
        let magnitude = pow(10.0, floor(log10(clamped)))
        let steps: [Double] = [1.0, 1.5, 2.0, 2.5, 3.0, 5.0, 7.5, 10.0]
        let chosen = steps.first { $0 * magnitude >= clamped } ?? 10.0
        let exact = ((chosen * magnitude) * 100).rounded() / 100
        return max(0.10, exact)
    }

    /// Formats a dollar/currency value cleanly for chart totals and day breakdowns (`$12.30`, `$0.06`, `-$4.00`).
    ///
    /// Bounds conversion so malformed huge floats can never trap on `Double -> Int` overflow.
    static func formatMoney(_ amount: Double, currency: String = "USD") -> String {
        guard amount.isFinite else { return Quota.money(minor: 0, exponent: 2, currency: currency) }
        let bounded = min(max(amount, -1_000_000_000_000.0), 1_000_000_000_000.0)
        let minor = Int(exactly: (bounded * 100).rounded()) ?? 0
        return Quota.money(minor: minor, exponent: 2, currency: currency)
    }

    /// Compact Y-axis tick label (`$0`, `$0.5`, `$5`, `$15`, `€10`, `$1.2k`) using the chart's currency.
    static func axisLabel(_ value: Double, currency: String = "USD") -> String {
        let prefix: String
        switch currency.uppercased() {
        case "USD": prefix = "$"
        case "EUR": prefix = "€"
        case "GBP": prefix = "£"
        case "JPY": prefix = "¥"
        default: prefix = "\(currency.uppercased()) "
        }
        guard value.isFinite, value > 0 else { return "\(prefix)0" }
        if value >= 1_000 {
            let k = value / 1_000
            return abs(k - k.rounded()) < 1e-6
                ? "\(prefix)\(Int(k.rounded()))k"
                : String(format: "%@%.1fk", prefix, k)
        }
        if abs(value - value.rounded()) < 1e-6 {
            return "\(prefix)\(Int(value.rounded()))"
        }
        if abs(value * 10 - (value * 10).rounded()) < 1e-6 {
            return String(format: "%@%.1f", prefix, value)
        }
        return String(format: "%@%.2f", prefix, value)
    }
}

/// What one local day cost: the account's amount, and the share of one grant that is drawn for it.
struct DaySpend: Equatable, Codable, Sendable {
    /// The start of the day in the Mac's time zone.
    let day: Date
    /// The share of this row's grant drawn in the day's colour, 0 to 100.
    let percent: Double
    /// The whole account's cost of that day, such as `$12.30`.
    let value: String
}

/// The spend of the last two days behind one credit row, drawn as segments of its gauge and named on hover.
///
/// ``ClaudeConsole/card(id:title:credits:costs:now:calendar:)`` builds it with each reading. It keeps the days as
/// dates, because a card read last night has to call its newest day "yesterday" after midnight.
struct RecentSpend: Equatable, Codable, Sendable {
    /// The day of the reading, then the day before it.
    let days: [DaySpend]
    /// Until when the service had counted; `nil` when it named no time.
    let through: Date?

    /// The spend of the day that lies `back` days before `now`, or `nil` when the reading does not cover it.
    ///
    /// - Parameter back: 0 for today, 1 for yesterday.
    func spend(daysBack back: Int, now: Date, calendar: Calendar = .current) -> DaySpend? {
        guard let wanted = calendar.date(byAdding: .day, value: -back, to: calendar.startOfDay(for: now)) else { return nil }
        return days.first { calendar.isDate($0.day, inSameDayAs: wanted) }
    }
}

/// One row of a provider card. ``ProviderSection`` draws it.
enum QuotaLine: Equatable, Codable, Sendable {
    /// label | bar (the used share) | value | countdown to `ends` (or `idleChip` when an unused rolling window has no active reset timestamp). `recent` colours what the last two days took from a credit.
    case meter(label: String, usedPercent: Double, value: String, ends: Date?, kind: MeterKind, idleChip: String? = nil,
               recent: RecentSpend? = nil)
    /// label | value (when `ends` is present, views recompute the countdown live against `clock` while keeping `value` as a v1.12.3-compatible fallback).
    case amount(label: String, value: String, ends: Date? = nil)
    /// Auto-scaled daily spend bar-and-line chart (`SpendBarLineChartView`).
    case spendChart(SpendChart)
}

/// One account's last reading in the form the popover draws: a title, a plan badge and rows.
///
/// A ``QuotaSource`` builds it from a response, keeps it in preferences and hands it to ``ProviderModel``. It
/// holds nothing of the sign-in: numbers, labels and dates only.
struct QuotaCard: Equatable, Codable, Sendable, Identifiable {
    /// The organization uuid for Claude Console, `muse` for Muse.
    let id: String
    /// The account label shown above the rows.
    var title: String
    /// A line of its own under the title that tells this card from another with the same title: the organization's
    /// name, a part of its id, or both. The provider sets it when it lists its cards; a stored reading has none.
    var subtitle: String? = nil
    /// The plan name shown beside the title, when the service names one.
    var badge: String?
    var lines: [QuotaLine]
    /// When this reading was taken.
    var retrieved: Date
}

/// Why a card could not be refreshed. The card keeps its last reading and is drawn dimmed with one caption.
enum QuotaProblem: Equatable, Codable, Sendable {
    /// The stored sign-in was rejected, or its Keychain item is gone.
    case signInEnded
    /// The sign-in works and may not read this organization's billing.
    case accessDenied
    /// A response broke the validation rule named here, one of ``ProviderRule``.
    case formatChanged(rule: String)
    /// The server refused, was busy, or answered with a bot challenge.
    case unavailable(status: String)
    /// No reply arrived in time.
    case offline
    /// macOS would have had to ask before it released the stored sign-in: the login keychain is locked, or an
    /// earlier build that was signed ad hoc wrote the item, which no later build may read.
    case keychainLocked
    /// The Keychain or Chrome's store could not be read or written.
    case unexpected(code: String)

    /// Whether the card asks for the provider's own button.
    ///
    /// That press reads the sign-in from Chrome again and stores it anew. Refresh cannot repair an ended
    /// sign-in, and it repairs one the Keychain kept back only when the login keychain was merely locked, so
    /// ``ProviderModel`` draws the button for a provider whose only card has such a problem.
    var needsPress: Bool {
        switch self {
        case .signInEnded, .keychainLocked: return true
        case .accessDenied, .formatChanged, .unavailable, .offline, .unexpected: return false
        }
    }

    /// The log code of a read that ended in this problem.
    var logCode: ReadLogCode {
        switch self {
        case .signInEnded: return .signInExpired
        case .accessDenied, .unavailable: return .unavailable
        case .formatChanged: return .formatChanged
        case .offline: return .offline
        case .unexpected, .keychainLocked: return .unexpected
        }
    }

    /// The extra log field that names the cause, without any text from a response.
    var logDetail: String? {
        switch self {
        case .accessDenied: return "status=billing_denied"
        case .formatChanged(let rule): return "rule=\(rule)"
        case .unavailable(let status): return "status=\(status)"
        case .unexpected(let code): return "error=\(code)"
        // The name the log already used for this cause, so that the README's explanation of it still holds.
        case .keychainLocked: return "error=keychain:locked"
        case .signInEnded, .offline: return nil
        }
    }
}

/// The validation rules a response of a new provider can break.
///
/// The raw value is what the log line carries after `rule=` and what the popover shows. A test checks that the
/// README has a row for every case, so the list cannot drift from the documentation.
enum ProviderRule: String, CaseIterable {
    /// The organization list is not a JSON array of objects.
    case consoleOrganizations = "console_organizations"
    /// An organization's `uuid` is missing or has an unexpected form.
    case consoleOrganizationID = "console_organization_id"
    /// The credits response is not a JSON object.
    case consoleCredits = "console_credits"
    /// `amount` is missing or not a whole number.
    case consoleAmount = "console_amount"
    /// `currency` is not three letters.
    case consoleCurrency = "console_currency"
    /// `balance.credits.exponent` is not a whole number from 0 to 4.
    case consoleExponent = "console_exponent"
    /// `promo_tranches` or `tranches` is neither an array nor null.
    case consoleTranches = "console_tranches"
    /// A grant's granted or remaining amount is missing or not a whole number.
    case consoleGrantAmount = "console_grant_amount"
    /// The cost response has no list of hours, or an hour without a start or a cost. Only the log names it: the
    /// card stays, without the colours of the last two days.
    case consoleCost = "console_cost"
    /// The subscription action of muse.ai could not be found, or the one found was refused as well.
    case museAction = "muse_action"
    /// The subscription response has no success row with a percentage.
    case museResponse = "muse_response"
    /// Antigravity's reply has no group with a weekly or five-hour limit.
    case antigravityResponse = "antigravity_response"
    /// Vercel's team lookup reply is missing a valid team id or slug.
    case vercelTeam = "vercel_team"
    /// Vercel's FOCUS v1.3 billing charges stream contained malformed JSONL or invalid cost values.
    case vercelCharges = "vercel_charges"
    /// Vercel AI Gateway's credits reply did not contain valid numeric balance and total_used values.
    case vercelCredits = "vercel_credits"
    /// CodeRabbit CLI's `usage --agent` output did not contain a valid `status`/`usage` JSON payload.
    case codeRabbitCLIResponse = "coderabbit_cli_response"
    /// OpenAI's `onboarding/login` reply did not contain a valid `sess-...` token and organization list.
    case openaiLogin = "openai_login"
    /// OpenAI's `credit_grants` reply did not contain a valid `total_available` balance or grant list container.
    case openaiCredits = "openai_credits"
    /// An OpenAI credit grant's `grant_amount` or `used_amount` is missing, negative, non-finite, or out of bounds.
    case openaiGrantAmount = "openai_grant_amount"
}

/// Formats and colour rules shared by every provider card.
enum Quota {
    /// The colour a bar or a countdown is drawn in.
    enum Tint: Equatable {
        case normal, warning, critical
    }

    /// The time left until `end`, in at most two units: `16d 8h`, `4h 12m`, `38m`.
    ///
    /// Minutes are rounded up, so the text never promises less time than is left by more than a minute. A unit
    /// that is zero is left out, from 100 days on the hours are left out too, and an end that is not in the
    /// future reads `now`.
    ///
    /// - Parameters:
    ///   - end: When the allowance resets or the credit expires.
    ///   - now: The moment the countdown is read at.
    static func countdown(to end: Date, now: Date) -> String {
        let seconds = end.timeIntervalSince(now)
        guard seconds > 0 else { return "now" }
        let minutes = Int((seconds / 60).rounded(.up))
        let days = minutes / 1440
        let hours = (minutes % 1440) / 60
        let rest = minutes % 60
        // With a day or more left the minutes are noise, and so are the hours of a span of months.
        if days >= 100 { return "\(days)d" }
        if days > 0 { return hours > 0 ? "\(days)d \(hours)h" : "\(days)d" }
        if hours > 0 { return rest > 0 ? "\(hours)h \(rest)m" : "\(hours)h" }
        return "\(rest)m"
    }

    /// An amount of money given in minor units, such as `$200.00` or `-$0.44`.
    ///
    /// - Parameters:
    ///   - minor: The amount in the currency's minor unit, cents for USD.
    ///   - exponent: How many decimal places the minor unit has; 2 for cents.
    ///   - currency: The ISO 4217 code.
    static func money(minor: Int, exponent: Int, currency: String) -> String {
        var amount = Decimal(minor)
        for _ in 0..<max(0, exponent) { amount /= 10 }
        // One fixed locale, so the text is the same on every Mac and in every test.
        return amount.formatted(.currency(code: currency).locale(Locale(identifier: "en_US")))
    }

    /// A share as a whole percentage, such as `9%`.
    static func percent(_ value: Double) -> String {
        "\(Int(value.rounded()))%"
    }

    /// The colour of a meter's bar: an allowance turns orange from 70 % used and red from 90 %.
    static func barTint(usedPercent: Double, kind: MeterKind) -> Tint {
        guard kind == .allowance else { return .normal }
        if usedPercent >= 90 { return .critical }
        return usedPercent >= 70 ? .warning : .normal
    }

    /// The colour of a meter's countdown: a credit with money left turns orange in its last 72 hours.
    static func countdownTint(usedPercent: Double, ends: Date?, kind: MeterKind, now: Date) -> Tint {
        guard kind == .credit, usedPercent < 100, let ends else { return .normal }
        let left = ends.timeIntervalSince(now)
        return left > 0 && left < 72 * 3600 ? .warning : .normal
    }

    /// Parses an ISO 8601 timestamp with or without fractional seconds.
    ///
    /// A timestamp that names no time zone is read as UTC: the Console's grants end at midnight UTC.
    /// Uses a zero-allocation ASCII Gregorian fast path for UTC timestamps (`Z` or zone-less, 0–3 fractional digits)
    /// to avoid per-row formatter and regex overhead on multi-megabyte FOCUS streams, falling back to
    /// `ISO8601DateFormatter` for offsets or extended fractional precision.
    ///
    /// - Returns: The moment, or `nil` when the text is not such a timestamp.
    static func timestamp(_ text: String) -> Date? {
        switch parseFastUTCISO8601(text) {
        case .parsed(let date): return date
        case .invalid: return nil
        case .fallback: break
        }
        var normalized = text
        // `2026-12-16T00:00:00` and `2026-12-16T00:00:00.000` carry no zone.
        if normalized.range(of: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?$"#, options: .regularExpression) != nil {
            normalized += "Z"
        }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: normalized) { return date }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: normalized)
    }

    private enum FastTimestampResult {
        case parsed(Date)
        case invalid
        case fallback
    }

    /// Zero-allocation parser for strict Gregorian UTC timestamps (`YYYY-MM-DDTHH:MM:SS[.d{1,3}][Z]`).
    ///
    /// Rejects impossible UTC calendar dates (e.g. `2025-02-29` or `24:00:00`) directly as `.invalid` rather than
    /// falling back to `ISO8601DateFormatter`'s lenient rollover, while delegating timezone offsets and 4+ fractional
    /// digits to Foundation via `.fallback`.
    private static func parseFastUTCISO8601(_ text: String) -> FastTimestampResult {
        let utf8 = text.utf8
        let count = utf8.count
        guard count >= 19 else { return .fallback }
        let start = utf8.startIndex
        func byte(at offset: Int) -> UInt8 {
            utf8[utf8.index(start, offsetBy: offset)]
        }
        guard byte(at: 4) == 0x2D, byte(at: 7) == 0x2D, byte(at: 10) == 0x54,
              byte(at: 13) == 0x3A, byte(at: 16) == 0x3A else {
            return .fallback
        }

        func parseDigits(_ offset: Int, _ length: Int) -> Int? {
            var value = 0
            for index in offset..<(offset + length) {
                let digit = byte(at: index)
                guard digit >= 0x30, digit <= 0x39 else { return nil }
                value = value * 10 + Int(digit - 0x30)
            }
            return value
        }

        guard let year = parseDigits(0, 4),
              let month = parseDigits(5, 2),
              let day = parseDigits(8, 2),
              let hour = parseDigits(11, 2),
              let minute = parseDigits(14, 2),
              let second = parseDigits(17, 2) else {
            return .fallback
        }

        var index = 19
        var millis = 0
        var hasExtendedFraction = false
        if index < count, byte(at: index) == 0x2E { // '.'
            index += 1
            var fracDigits = 0
            var scale = 100
            while index < count {
                let digit = byte(at: index)
                guard digit >= 0x30, digit <= 0x39 else { break }
                fracDigits += 1
                if fracDigits <= 3 {
                    millis += Int(digit - 0x30) * scale
                    scale /= 10
                } else {
                    hasExtendedFraction = true
                }
                index += 1
            }
            guard fracDigits > 0 else { return .invalid }
        }
        if index < count {
            // Non-'Z' suffix (such as +09:00 or -07:00) delegates to ISO8601DateFormatter.
            guard index == count - 1, byte(at: index) == 0x5A else { return .fallback } // 'Z'
        }

        // Validate calendar and time ranges before delegating extended fractional precision to Foundation,
        // so impossible dates like `2025-02-29T00:00:00.1234Z` are rejected instead of rolling over.
        guard year >= 1, (1...12).contains(month), day >= 1,
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second) else {
            return .invalid
        }
        let isLeapYear = (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
        let maxDay: Int
        switch month {
        case 2: maxDay = isLeapYear ? 29 : 28
        case 4, 6, 9, 11: maxDay = 30
        default: maxDay = 31
        }
        guard day <= maxDay else { return .invalid }
        if hasExtendedFraction { return .fallback }

        // Howard Hinnant's proleptic Gregorian days-since-1970-01-01 formula.
        let adjYear = month <= 2 ? year - 1 : year
        let era = (adjYear >= 0 ? adjYear : adjYear - 399) / 400
        let yearOfEra = adjYear - era * 400
        let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
        let daysSinceEpoch = era * 146_097 + dayOfEra - 719_468
        let wholeSeconds = Int64(daysSinceEpoch) * 86_400 + Int64(hour * 3600 + minute * 60 + second)
        return .parsed(Date(timeIntervalSince1970: Double(wholeSeconds) + Double(millis) / 1000.0))
    }
}
