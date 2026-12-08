import Foundation

/// Builds the three CodeRabbit API requests MyUsage sends and turns their responses into the app's reading types.
///
/// It exists so that the wire format (procedure names, tRPC envelope, field names) stays in one file and never
/// leaks into the session or the model. It holds no state: the session actor calls the request builders, sends
/// the requests itself, and passes each response body to the matching decoder. Every decoder either returns a
/// fully validated value or throws ``CodeRabbitUsage/FormatError`` naming the broken rule, which the model shows
/// as the "data format changed" state.
///
/// Two choices were made without a live capture and are recorded here:
/// - ``historyLimit`` is 500, not 1. With `limit: 1` the server returned a different `transitions` array, and
///   the current-record rule reads the last transition, so the larger limit keeps that rule faithful to the card.
/// - The percentage of a bounded band is `min(100, (used / threshold × 100).rounded())`, a whole number. The
///   official card draws a bar without printing a number, so this is MyUsage's own reading of that bar.
enum CodeRabbitUsage {
    /// Host of the CodeRabbit web app whose tRPC endpoint serves all three queries.
    static let host = "app.coderabbit.ai"
    /// Name of the session cookie the web app sets after sign-in and the API requires.
    static let sessionCookieName = "cr-session"
    /// Header that names the organization; only the usage history query needs it.
    static let organizationHeader = "x-coderabbitai-organization"
    /// Length of the usage window the history query asks for, matching the official Personal Usage page.
    static let historyWindowDays = 7
    /// Longer history window queried when the 7-day window has zero events/transitions so the user's `0-*` base band
    /// can be read from recent history before falling back to ``defaultIdleBand``.
    static let idleLookupWindowDays = 30
    /// Maximum number of events the history query asks for. See the type's documentation for why it is 500.
    static let historyLimit = 500

    /// Base refill-rate band (`0-49` or `0+`) shown when the user has 0 PR reviews in the rolling 7-day window.
    struct IdleBand: Equatable, Sendable {
        let hourly: Double
        let threshold: Int?
    }

    /// Standard CodeRabbit base band (`0-49`: `10 reviews/hour`, threshold `50`) used when 30-day history also holds no `0-*` record.
    static let defaultIdleBand = IdleBand(hourly: 10, threshold: 50)

    // MARK: Results

    /// What MyUsage needs from `session.getSession`: the organization the web session currently points at.
    ///
    /// The session actor decodes it first and passes ``currentOrgID`` to ``userRequest(cookie:userAgent:currentOrgID:)``.
    struct SessionInfo: Equatable {
        /// The `currentOrgId` of the web session.
        let currentOrgID: String
    }

    /// What MyUsage needs from `session.getUser`: who is signed in and in which organization.
    ///
    /// The session actor compares it against the account rules and passes ``userName`` and ``organizationID`` to
    /// ``historyRequest(cookie:userAgent:userName:organizationID:timeZoneID:)``.
    struct UserInfo: Equatable {
        /// `provider + ":" + provider_user_id`, the same owner string MyUsage already stores, e.g. `github:123`.
        let account: String
        /// `user.user_name`, which the history query takes as its `username` input.
        let userName: String
        /// `currentOrganization.id`, sent in ``CodeRabbitUsage/organizationHeader``.
        let organizationID: String
        /// `currentOrganization.organization_name`, checked by the account rules.
        let organizationName: String
    }

    /// The refill part of a usage reading, in the three forms the popover distinguishes.
    ///
    /// Produced by ``reading(from:locale:)`` from the current record. The model maps it to the refill panel.
    enum Refill: Equatable {
        /// A band with an upper bound, such as `0-49`: the card reads "used of threshold" with a bar.
        /// - `percent` is a whole number from 0 to 100.
        /// - `observed` is when the current record was made; `observedText` is that time formatted in the bucket time zone.
        case bounded(hourly: Double, used: Int, threshold: Int, percent: Int, observed: Date, observedText: String)
        /// A band without an upper bound, such as `80+`: the card shows only the count, with no threshold or percentage.
        case openEnded(hourly: Double, used: Int, observed: Date, observedText: String)
        /// The window holds neither an event nor a transition, and no day counts a decision: carries the resolved base
        /// band (`0 out of threshold` at full hourly refill rate) alongside "No review activity in the last 7 days".
        case quiet(IdleBand)
        /// The day totals count decisions, and neither an event nor a transition names the band. The card has no
        /// rate to show, and must not say there was no activity (#8).
        case bandUnknown

        /// Convenience quiet-week refill using ``CodeRabbitUsage/defaultIdleBand`` (`10 reviews/hour`, threshold `50`).
        static var noActivity: Refill { .quiet(CodeRabbitUsage.defaultIdleBand) }

        /// True when this reading represents an empty 7-day activity window (``Refill/quiet(_:)``).
        var isNoActivity: Bool {
            if case .quiet = self { return true }
            return false
        }
    }

    /// A validated reading of `rateLimit.reviewCapacityUserHistory`: the refill card and the daily chart.
    ///
    /// Returned by ``reading(from:locale:)``; the session actor hands it to the model.
    struct UsageReading: Equatable {
        /// The refill card, derived from the current record.
        let refill: Refill
        /// The daily chart. It always passes ``ActivityReading/isValid``.
        let activity: ActivityReading

        /// Returns a copy with ``Refill/quiet(_:)`` updated to `band` when this reading had no 7-day activity.
        func withIdleBand(_ band: IdleBand) -> UsageReading {
            guard refill.isNoActivity else { return self }
            return UsageReading(refill: .quiet(band), activity: activity)
        }
    }

    /// The single failure every decoder throws when a response does not match what MyUsage expects.
    ///
    /// It carries only the name of the broken rule and never any text from the response, because bodies can hold
    /// tokens and personal data. The model turns it into the "data format changed" state and logs ``rule``.
    ///
    /// Rule names: `envelope` (not JSON, or no `result.data`), `missing_field`, `wrong_type`, `timestamp`,
    /// `time_zone`, `band_label`, `refill_value`, `current_record_date`, `day_total`, `activity`.
    struct FormatError: Error, Equatable, CustomStringConvertible, LocalizedError {
        /// Name of the validation rule that failed.
        let rule: String

        /// Text for logs and diagnostics. It holds the rule name only.
        var description: String { "CodeRabbit response failed rule \(rule)" }
        /// Same text as ``description``, so `localizedDescription` never falls back to a generic message.
        var errorDescription: String? { description }
    }

    // MARK: Requests

    /// Builds the `session.getSession` request, the first call of every read.
    ///
    /// - Parameters:
    ///   - cookie: The value of the `cr-session` cookie, without its name.
    ///   - userAgent: MyUsage's own `User-Agent`, so the app identifies itself honestly.
    /// - Returns: A GET request with no input and no organization header.
    static func sessionRequest(cookie: String, userAgent: String) -> URLRequest {
        request(procedure: "session.getSession", input: nil, cookie: cookie, userAgent: userAgent)
    }

    /// Builds the `session.getUser` request, sent after ``session(from:)`` succeeded.
    ///
    /// - Parameters:
    ///   - cookie: The value of the `cr-session` cookie, without its name.
    ///   - userAgent: MyUsage's own `User-Agent`.
    ///   - currentOrgID: ``SessionInfo/currentOrgID`` from the previous call.
    /// - Returns: A GET request whose input is `{"currentOrgId": id}`.
    static func userRequest(cookie: String, userAgent: String, currentOrgID: String) -> URLRequest {
        request(procedure: "session.getUser", input: ["currentOrgId": currentOrgID], cookie: cookie, userAgent: userAgent)
    }

    /// Builds the `rateLimit.reviewCapacityUserHistory` request, sent once the user passed the account rules.
    ///
    /// - Parameters:
    ///   - cookie: The value of the `cr-session` cookie, without its name.
    ///   - userAgent: MyUsage's own `User-Agent`.
    ///   - userName: ``UserInfo/userName``.
    ///   - organizationID: ``UserInfo/organizationID``; the server answers 400 without this header.
    ///   - timeZoneID: The Mac's current IANA zone identifier. The server groups days in it and echoes it as `bucketTimeZone`.
    /// - Returns: A GET request with the history input and the organization header.
    static func historyRequest(cookie: String, userAgent: String, userName: String,
                               organizationID: String, timeZoneID: String,
                               windowDays: Int = historyWindowDays) -> URLRequest {
        let input: [String: Any] = [
            "username": userName,
            "windowDays": windowDays,
            "limit": historyLimit,
            "timeZone": timeZoneID,
            "deferFindings": true
        ]
        var request = request(procedure: "rateLimit.reviewCapacityUserHistory", input: input,
                              cookie: cookie, userAgent: userAgent)
        request.setValue(organizationID, forHTTPHeaderField: organizationHeader)
        return request
    }

    /// Shared builder for the three procedures: URL, percent-encoded input, method and headers.
    ///
    /// The input is compact JSON with sorted keys, percent-encoded with only RFC 3986 unreserved characters left
    /// as they are, so `+`, `/`, `:` and `,` can never be read differently by the server.
    private static func request(procedure: String, input: [String: Any]?, cookie: String, userAgent: String) -> URLRequest {
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/trpc/\(procedure)"
        // getSession takes no input, so it carries no query at all.
        if let input,
           let json = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]),
           let text = String(data: json, encoding: .utf8) {
            var unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789")
            unreserved.insert(charactersIn: "-._~")
            components.percentEncodedQuery = "input=" + (text.addingPercentEncoding(withAllowedCharacters: unreserved) ?? "")
        }
        var request = URLRequest(url: components.url!)
        request.httpMethod = "GET"
        request.setValue("\(sessionCookieName)=\(cookie)", forHTTPHeaderField: "Cookie")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return request
    }

    // MARK: Decoders

    /// Reads `currentOrgId` from a 200 body of `session.getSession`.
    ///
    /// The body also carries access and refresh tokens. Only the one field is decoded, and nothing from the body
    /// reaches the thrown error.
    /// - Parameter data: The response body.
    /// - Returns: The session's current organization.
    /// - Throws: ``FormatError`` with `envelope`, `missing_field` or `wrong_type`.
    static func session(from data: Data) throws -> SessionInfo {
        let payload = try decode(SessionPayload.self, from: data)
        guard !payload.data.currentOrgId.isEmpty else { throw FormatError(rule: "missing_field") }
        return SessionInfo(currentOrgID: payload.data.currentOrgId)
    }

    /// Reads the identity and organization from a 200 body of `session.getUser`.
    ///
    /// - Parameter data: The response body.
    /// - Returns: The account string, user name and current organization.
    /// - Throws: ``FormatError`` with `envelope`, `missing_field` (also for an empty value) or `wrong_type`.
    static func user(from data: Data) throws -> UserInfo {
        let payload = try decode(UserPayload.self, from: data).data
        let values = [payload.user.provider, payload.user.providerUserId, payload.user.userName,
                      payload.currentOrganization.id, payload.currentOrganization.organizationName]
        // An empty identity field would bind or compare an owner that does not exist.
        guard values.allSatisfy({ !$0.isEmpty }) else { throw FormatError(rule: "missing_field") }
        return UserInfo(account: "\(payload.user.provider):\(payload.user.providerUserId)",
                        userName: payload.user.userName,
                        organizationID: payload.currentOrganization.id,
                        organizationName: payload.currentOrganization.organizationName)
    }

    /// Validates a 200 body of `rateLimit.reviewCapacityUserHistory` and maps it to the refill card and the chart.
    ///
    /// Rules, in the order they are checked:
    /// - The current record is `events[0]`, unless there is no event or the last transition's `changed_at` is
    ///   later than its `created_at`; then it is the last transition. With neither, the refill is
    ///   ``Refill/noActivity``, or ``Refill/bandUnknown`` when a day counts a decision.
    /// - Every calendar day in `windowStart` through `windowEnd` in `bucketTimeZone` is drawn, with zero counts
    ///   for days the history leaves out; a day outside that window or a reversed window fails `activity`.
    /// - When there is an event, its `created_at` as a calendar date in `bucketTimeZone` must be the newest day
    ///   whose `total_decisions` is above zero (`current_record_date`), whichever record wins. A transition is never
    ///   held to this check and is dated by `changed_at`.
    /// - `bucket_label` must be `lo-hi` (threshold `hi + 1`) or `lo+` (open-ended) (`band_label`).
    /// - Each day's within count, total minus blocked minus credits, must be at least zero and equal
    ///   `within_capacity_decisions + fail_open_decisions` (`day_total`).
    ///
    /// - Parameters:
    ///   - data: The response body.
    ///   - locale: Locale for the observed time and the period text; tests pin `en_US`.
    /// - Returns: The validated reading.
    /// - Throws: ``FormatError`` naming the first broken rule.
    static func reading(from data: Data, locale: Locale) throws -> UsageReading {
        let payload = try decode(HistoryPayload.self, from: data)
        guard let zone = TimeZone(identifier: payload.bucketTimeZone) else { throw FormatError(rule: "time_zone") }
        let windowStart = try timestamp(payload.windowStart)
        let windowEnd = try timestamp(payload.windowEnd)
        guard windowStart <= windowEnd else { throw FormatError(rule: "activity") }
        let windowStartDay = calendarDate(windowStart, in: zone)
        let windowEndDay = calendarDate(windowEnd, in: zone)

        let days = try payload.days.map(usageDay)
        let period = "\(format(windowStart, in: zone, locale: locale)) – \(format(windowEnd, in: zone, locale: locale)) (\(payload.bucketTimeZone))"
        // Validate any days the server returned before expanding the window, and reject days outside it so a
        // stray date never fabricates months of zero activity.
        if !days.isEmpty {
            guard ActivityReading(period: period, timezone: payload.bucketTimeZone, days: days).isValid,
                  days.allSatisfy({ $0.date >= windowStartDay && $0.date <= windowEndDay }) else {
                throw FormatError(rule: "activity")
            }
        }
        let activity = ActivityReading(period: period, timezone: payload.bucketTimeZone,
                                       days: try withMissingDays(days, from: windowStartDay, to: windowEndDay))
        guard activity.isValid else { throw FormatError(rule: "activity") }

        // The event is held to the order check even when a newer transition becomes the current record.
        let newestEvent = payload.events.first
        let lastTransition = payload.transitions.last
        var eventDate: Date?
        if let event = newestEvent {
            let created = try timestamp(event.createdAt)
            let newestBusyDay = payload.days.last(where: { $0.totalDecisions > 0 })?.day
            guard calendarDate(created, in: zone) == newestBusyDay else { throw FormatError(rule: "current_record_date") }
            eventDate = created
        }

        let current: (label: String, hourly: Double, used: Int, observed: Date)?
        if let transition = lastTransition {
            let changed = try timestamp(transition.changedAt)
            // The card prefers the event unless the last transition is strictly newer.
            if let event = newestEvent, let eventDate, eventDate >= changed {
                current = (event.bucketLabel, event.reviewsPerHour, event.rollingSevenDayAttempts, eventDate)
            } else {
                current = (transition.bucketLabel, transition.reviewsPerHour, transition.rollingSevenDayAttempts, changed)
            }
        } else if let event = newestEvent, let eventDate {
            current = (event.bucketLabel, event.reviewsPerHour, event.rollingSevenDayAttempts, eventDate)
        } else {
            current = nil
        }

        guard let current else {
            // Day totals that count decisions are activity, whether or not a record names the band (#8).
            let decided = payload.days.contains { $0.totalDecisions > 0 }
            return UsageReading(refill: decided ? .bandUnknown : .noActivity, activity: activity)
        }
        guard current.hourly.isFinite, current.hourly >= 0, current.used >= 0 else {
            throw FormatError(rule: "refill_value")
        }
        let observedText = format(current.observed, in: zone, locale: locale)
        let refill: Refill
        // `lo-hi` is a bounded band; `lo+` has no upper bound; any other label is a format change.
        if let match = current.label.wholeMatch(of: #/\d+-(\d+)/#) {
            guard let upper = Int(match.1), upper < Int.max else { throw FormatError(rule: "band_label") }
            let threshold = upper + 1
            let percent = Int(min(100, (Double(current.used) / Double(threshold) * 100).rounded()))
            refill = .bounded(hourly: current.hourly, used: current.used, threshold: threshold, percent: percent,
                              observed: current.observed, observedText: observedText)
        } else if current.label.wholeMatch(of: #/\d+\+/#) != nil {
            refill = .openEnded(hourly: current.hourly, used: current.used,
                                observed: current.observed, observedText: observedText)
        } else {
            throw FormatError(rule: "band_label")
        }
        return UsageReading(refill: refill, activity: activity)
    }

    /// Extracts the newest `0-<hi>` or `0+` base refill band across all `events` and `transitions` of a 30-day
    /// `rateLimit.reviewCapacityUserHistory` body.
    ///
    /// Inspects every array element rather than ``HistoryPayload``'s `FirstElement`/`LastElement` so a more recent
    /// higher band (`50-79`) earlier in the 30-day window cannot hide the `0-49` base band.
    ///
    /// - Parameter data: Raw response body from `rateLimit.reviewCapacityUserHistory` (`windowDays: 30`).
    /// - Returns: The discovered base band, or `nil` when the response carries no `0-*` / `0+` record.
    static func idleBand(from data: Data) -> IdleBand? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              var payload = result["data"] as? [String: Any] else { return nil }
        if let json = payload["json"] as? [String: Any], Set(payload.keys).isSubset(of: ["json", "meta"]) {
            payload = json
        }
        var best: (band: IdleBand, at: Date?)?
        func inspect(_ entries: Any?, timestampKey: String) {
            guard let list = entries as? [[String: Any]] else { return }
            for entry in list {
                guard let label = entry["bucket_label"] as? String,
                      let number = entry["reviews_per_hour"] as? NSNumber,
                      CFGetTypeID(number) != CFBooleanGetTypeID() else { continue }
                let hourly = number.doubleValue
                guard hourly.isFinite, hourly >= 0 else { continue }
                let band: IdleBand
                if let match = label.wholeMatch(of: #/0-(\d+)/#) {
                    guard let upper = Int(match.1), upper >= 0, upper < Int.max else { continue }
                    band = IdleBand(hourly: hourly, threshold: upper + 1)
                } else if label == "0+" {
                    band = IdleBand(hourly: hourly, threshold: nil)
                } else {
                    continue
                }
                let date = (entry[timestampKey] as? String).flatMap { try? timestamp($0) }
                // Prefer the record with the newest timestamp when both events and transitions contain a 0-* band.
                if let current = best {
                    if let date, let existingDate = current.at, date > existingDate {
                        best = (band, date)
                    } else if current.at == nil, date != nil {
                        best = (band, date)
                    }
                } else {
                    best = (band, date)
                }
            }
        }
        // `events` arrive newest-first; `transitions` arrive oldest-first, so reverse transitions before scanning.
        inspect(payload["events"], timestampKey: "created_at")
        if let transitions = payload["transitions"] as? [[String: Any]] {
            inspect(Array(transitions.reversed()), timestampKey: "changed_at")
        }
        return best?.band
    }

    /// Returns the tRPC error code, such as `UNAUTHORIZED` or `BAD_REQUEST`, from an error response body.
    ///
    /// The session actor calls it for non-2xx responses to pick the row of the Responses table. Only a value made
    /// of capital letters and underscores is returned, so free text from the body can never pass through.
    /// - Parameter data: The response body.
    /// - Returns: The code, or `nil` when the body has none.
    static func errorCode(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var error = root["error"] as? [String: Any] else { return nil }
        // Some tRPC transformers wrap the error shape in `json`.
        if let wrapped = error["json"] as? [String: Any] { error = wrapped }
        guard let details = error["data"] as? [String: Any], let code = details["code"] as? String,
              code.wholeMatch(of: #/[A-Z_]{1,64}/#) != nil else { return nil }
        return code
    }

    /// The message of an error body when it is a code itself, such as `SESSION_ROTATED`, otherwise `nil`.
    ///
    /// A message in words can quote what was asked for, so it is never passed on. Used by the log only.
    /// - Parameter data: The response body.
    static func errorMessageCode(from data: Data) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var error = root["error"] as? [String: Any] else { return nil }
        // Some tRPC transformers wrap the error shape in `json`.
        if let wrapped = error["json"] as? [String: Any] { error = wrapped }
        guard let message = error["message"] as? String,
              message.wholeMatch(of: #/[A-Z][A-Z_]{0,63}/#) != nil else { return nil }
        return message
    }

    /// Whether a body carries a `rotatedAccessToken`. The token itself is not read. Used by the log only.
    ///
    /// CodeRabbit's web app takes this field from the replies of the `session` procedures and sends it from then on.
    /// - Parameter data: The response body.
    static func carriesRotatedToken(_ data: Data) -> Bool {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              var payload = result["data"] as? [String: Any] else { return false }
        // A transformer such as superjson nests the payload one level deeper.
        if let json = payload["json"] as? [String: Any], Set(payload.keys).isSubset(of: ["json", "meta"]) { payload = json }
        return payload["rotatedAccessToken"] is String
    }

    // MARK: Helpers

    /// Unwraps the tRPC envelope and decodes the payload, mapping every failure to a rule name.
    ///
    /// The envelope is `result.data`; when that object holds only `json` (and optionally `meta`), `json` is the payload.
    /// Decoding errors are replaced by rule names because their descriptions can quote the response.
    private static func decode<Payload: Decodable>(_ type: Payload.Type, from data: Data) throws -> Payload {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = root["result"] as? [String: Any],
              var payload = result["data"] as? [String: Any] else { throw FormatError(rule: "envelope") }
        // A transformer such as superjson nests the payload one level deeper.
        if let json = payload["json"] as? [String: Any], Set(payload.keys).isSubset(of: ["json", "meta"]) {
            payload = json
        }
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payload) else {
            throw FormatError(rule: "envelope")
        }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        do {
            return try decoder.decode(type, from: payloadData)
        } catch DecodingError.keyNotFound, DecodingError.valueNotFound {
            throw FormatError(rule: "missing_field")
        } catch DecodingError.typeMismatch {
            throw FormatError(rule: "wrong_type")
        } catch DecodingError.dataCorrupted(let context) where !context.codingPath.isEmpty {
            // A value of the right JSON kind that does not fit, such as 4.5 for a count, is a wrong type too.
            throw FormatError(rule: "wrong_type")
        } catch {
            throw FormatError(rule: "envelope")
        }
    }

    /// Checks one day's outcomes and maps it to the chart's ``UsageDay``.
    private static func usageDay(_ day: HistoryPayload.Day) throws -> UsageDay {
        // Bound every count first: the arithmetic below would trap on values near the integer limits.
        let counts = [day.totalDecisions, day.withinCapacityDecisions, day.blockedDecisions,
                      day.creditContinuations, day.failOpenDecisions]
        guard counts.allSatisfy({ (0...100_000_000).contains($0) }) else { throw FormatError(rule: "day_total") }
        let within = day.totalDecisions - day.blockedDecisions - day.creditContinuations
        guard within >= 0, within == day.withinCapacityDecisions + day.failOpenDecisions else {
            throw FormatError(rule: "day_total")
        }
        return UsageDay(date: day.day, within: within, limited: day.blockedDecisions, credits: day.creditContinuations)
    }

    /// Fills every calendar day in `startLabel...endLabel` that the history leaves out as a day without reviews.
    ///
    /// CodeRabbit's history omits days with zero reviews, including leading and trailing quiet days and an entirely
    /// quiet week (`days: []`). Expanding across the declared window keeps every bar aligned to its date and shows
    /// zero-review days on the chart. Called by ``reading(from:locale:)`` once non-empty server days passed
    /// ``ActivityReading/isValid`` and the window bounds check.
    ///
    /// - Parameters:
    ///   - days: Validated days reported by the server, all within `startLabel...endLabel`.
    ///   - startLabel: The `YYYY-MM-DD` label of `windowStart` in `bucketTimeZone`.
    ///   - endLabel: The `YYYY-MM-DD` label of `windowEnd` in `bucketTimeZone`.
    /// - Returns: Contiguous daily buckets from `startLabel` through `endLabel` inclusive.
    /// - Throws: ``FormatError`` `activity` when the window is invalid or spans more than 366 inclusive days.
    private static func withMissingDays(_ days: [UsageDay], from startLabel: String, to endLabel: String) throws -> [UsageDay] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        func date(_ label: String) -> Date? {
            let parts = label.split(separator: "-").compactMap { Int($0) }
            guard parts.count == 3 else { return nil }
            return calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        }
        guard let first = date(startLabel), let last = date(endLabel), first <= last else {
            throw FormatError(rule: "activity")
        }
        let span = calendar.dateComponents([.day], from: first, to: last).day ?? 0
        // 366 inclusive buckets (0...365) are accepted; 367 or more fail the activity rule.
        guard span >= 0, span < 366 else { throw FormatError(rule: "activity") }
        let named = Dictionary(uniqueKeysWithValues: days.map { ($0.date, $0) })
        return (0...span).compactMap { offset in
            guard let moment = calendar.date(byAdding: .day, value: offset, to: first) else { return nil }
            let parts = calendar.dateComponents([.year, .month, .day], from: moment)
            let label = String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
            return named[label] ?? UsageDay(date: label, within: 0, limited: 0, credits: 0)
        }
    }

    /// Parses an ISO 8601 timestamp, with or without fractional seconds.
    private static func timestamp(_ text: String) throws -> Date {
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = parser.date(from: text) { return date }
        // Whole-second timestamps are valid ISO 8601 too.
        parser.formatOptions = [.withInternetDateTime]
        guard let date = parser.date(from: text) else { throw FormatError(rule: "timestamp") }
        return date
    }

    /// The `YYYY-MM-DD` label of a moment in the bucket time zone, comparable with `days[].day`.
    private static func calendarDate(_ date: Date, in zone: TimeZone) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }

    /// Readable date and 24-hour time of a moment in the bucket time zone, such as `Nov 28, 2026 at 18:51` in `en_US`.
    private static func format(_ date: Date, in zone: TimeZone, locale: Locale) -> String {
        let formatter = DateFormatter()
        formatter.locale = locale
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.setLocalizedDateFormatFromTemplate("yMMMdHHmm")
        return formatter.string(from: date)
    }
}

extension CodeRabbitUsage.Refill {
    /// The refill card in the app's own type, as `UsageModel` saves and shows it.
    ///
    /// - Returns: The reading for a bounded or an open-ended band, or `nil` when the window held no activity.
    var rate: RateReading? {
        switch self {
        case .bounded(let hourly, let used, let threshold, let percent, _, let observedText):
            return RateReading(hourly: hourly, used: used, threshold: threshold, percent: Double(percent),
                               observed: observedText)
        case .openEnded(let hourly, let used, _, let observedText):
            // No upper bound: the card shows the count alone.
            return RateReading(hourly: hourly, used: used, threshold: nil, percent: nil, observed: observedText)
        case .quiet(let band):
            return RateReading(hourly: band.hourly, used: 0, threshold: band.threshold,
                               percent: band.threshold != nil ? 0 : nil, observed: nil)
        case .bandUnknown:
            return nil
        }
    }
}

// MARK: Wire shapes

/// Payload of `session.getSession` under the envelope. Only `currentOrgId` is declared, so tokens are never decoded.
private struct SessionPayload: Decodable {
    struct Session: Decodable { let currentOrgId: String }
    let data: Session
}

/// Payload of `session.getUser` under the envelope, limited to the fields the account rules need.
private struct UserPayload: Decodable {
    struct User: Decodable {
        let provider: String
        let providerUserId: String
        let userName: String
    }
    struct Organization: Decodable {
        let id: String
        let organizationName: String
    }
    struct Body: Decodable {
        let user: User
        let currentOrganization: Organization
    }
    let data: Body
}

/// Payload of `rateLimit.reviewCapacityUserHistory`, directly under the envelope, limited to the mapped fields.
private struct HistoryPayload: Decodable {
    /// One review decision; the server lists them newest first.
    struct Event: Decodable {
        let createdAt: String
        let bucketLabel: String
        let reviewsPerHour: Double
        let rollingSevenDayAttempts: Int
    }
    /// One change of band; the server lists them oldest first.
    struct Transition: Decodable {
        let changedAt: String
        let bucketLabel: String
        let reviewsPerHour: Double
        let rollingSevenDayAttempts: Int
    }
    /// One calendar day in `bucketTimeZone`; the server lists them oldest first.
    struct Day: Decodable {
        let day: String
        let totalDecisions: Int
        let withinCapacityDecisions: Int
        let blockedDecisions: Int
        let creditContinuations: Int
        let failOpenDecisions: Int
    }
    /// Only the newest event feeds the refill card, so only it is decoded.
    let events: FirstElement<Event>
    let days: [Day]
    /// Only the last transition can be the current record, so only it is decoded.
    let transitions: LastElement<Transition>
    let bucketTimeZone: String
    let windowStart: String
    let windowEnd: String
}

/// Decodes the first element of a JSON array and leaves the rest undecoded.
///
/// The history query returns up to 500 events and MyUsage reads one of them. Decoding all of them strictly would
/// turn a field that an older event lacks into the "data format changed" state for no reason.
private struct FirstElement<Element: Decodable>: Decodable {
    let first: Element?

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        first = container.isAtEnd ? nil : try container.decode(Element.self)
    }
}

/// Decodes the last element of a JSON array and skips the ones before it without reading their fields.
///
/// It exists for the same reason as ``FirstElement``: only the last transition matters to the refill card.
private struct LastElement<Element: Decodable>: Decodable {
    /// Stands in for an element whose content is not needed; it decodes from any JSON value.
    private struct Skipped: Decodable {
        init(from decoder: Decoder) throws {}
    }

    let last: Element?

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        var newest: Element?
        while !container.isAtEnd {
            // JSON arrays always report their length; without one no element can be known to be the last.
            if let count = container.count, container.currentIndex == count - 1 {
                newest = try container.decode(Element.self)
            } else if try !container.decodeNil() {
                _ = try container.decode(Skipped.self)
            }
        }
        last = newest
    }
}
