import XCTest
@testable import MyUsage

/// Pins the codes a read can write to the log and keeps the README's tables in step with them.
///
/// The codes exist in four places: the outcome cases, this list, the popover's states and the README. The enum is
/// the source; these tests fail when the list changes without the README following. The same holds for the rule
/// names and statuses of the Claude Console and Muse, which have their own section in the README.
final class LogCodeTests: XCTestCase {
    /// The table rows of one `## ` section of the README whose first cell is a code.
    ///
    /// - Parameter heading: The section's heading line, such as `## States and log codes`.
    private func readmeRows(inSection heading: String) throws -> [Substring] {
        let readme = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("README.md")
        let lines = try String(contentsOf: readme, encoding: .utf8).split(separator: "\n")
        let start = try XCTUnwrap(lines.firstIndex { $0 == heading }, "README.md has no section \(heading)")
        // The section ends at the next heading of the same level.
        let end = lines[(start + 1)...].firstIndex { $0.hasPrefix("## ") } ?? lines.endIndex
        return lines[(start + 1)..<end].filter { $0.hasPrefix("| `") }
    }

    func testTheLogCodesAreExactlyTheFourteenTheReadmeDocuments() {
        // Arrange
        let documented = ["ready", "no_sign_in", "sign_in_expired", "permission_needed", "chrome_data_blocked",
                          "different_account", "format_changed", "unavailable", "offline", "unexpected",
                          "superseded", "cancelled", "cache_write_failed", "cache_marker_unavailable"]

        // Act
        let codes = ReadLogCode.allCases.map(\.rawValue)

        // Assert
        XCTAssertEqual(codes, documented)
    }

    func testEveryLogCodeHasARowInTheReadmeTable() throws {
        // Arrange: the README has further tables of codes, so only this section's rows are counted.
        let rows = try readmeRows(inSection: "## States and log codes")

        // Act
        let missing = ReadLogCode.allCases.map(\.rawValue).filter { code in
            !rows.contains { $0.hasPrefix("| `\(code)` |") }
        }

        // Assert
        XCTAssertEqual(missing, [], "README.md has no table row for these log codes")
        XCTAssertEqual(rows.count, 14, "README.md documents a code the app never writes")
    }

    // Value: protects=every rule a Console or Muse card can name is explained in the README, and the README
    //   explains no rule that no longer exists; fails_when=a rule is added, renamed or removed without its row;
    //   why_new=new rule names; seam=none; no_claim=that the explanations are right (presence only)
    func testEveryRuleOfTheConsoleAndMuseHasARowInTheReadme() throws {
        // Arrange
        let rows = try readmeRows(inSection: "## Rules and statuses of the Console and Muse")
        let documented = ["console_organizations", "console_organization_id", "console_credits", "console_amount",
                          "console_currency", "console_exponent", "console_tranches", "console_grant_amount",
                          "console_cost",
                          "muse_action", "muse_response", "antigravity_response",
                          "vercel_team", "vercel_charges", "vercel_credits", "coderabbit_cli_response",
                          "openai_login", "openai_credits", "openai_grant_amount"]

        // Act
        let rules = ProviderRule.allCases.map(\.rawValue)
        let missing = rules.filter { rule in !rows.contains { $0.hasPrefix("| `\(rule)` |") } }
        let ruleRows = rows.filter {
            $0.hasPrefix("| `console_") || $0.hasPrefix("| `muse_")
                || $0.hasPrefix("| `antigravity_") || $0.hasPrefix("| `vercel_")
                || $0.hasPrefix("| `coderabbit_cli_") || $0.hasPrefix("| `openai_")
        }

        // Assert
        XCTAssertEqual(rules, documented)
        XCTAssertEqual(missing, [], "README.md has no table row for these rules")
        XCTAssertEqual(ruleRows.count, 19, "README.md documents a rule the app never names")
    }

    // Value: protects=every status name the Console and Muse write in place of an HTTP status is explained in
    //   the README; fails_when=the log names a status the owner cannot look up; why_new=new status names;
    //   seam=none; no_claim=that the explanations are right (presence only)
    func testEveryStatusNameOfTheConsoleAndMuseHasARowInTheReadme() throws {
        // Arrange
        let rows = try readmeRows(inSection: "## Rules and statuses of the Console and Muse")
        let written = [QuotaProblem.accessDenied.logDetail, ConnectResult.noReadableOrganization.event.detail,
                       ConnectResult.overLimit(count: 1).event.detail,
                       QuotaProblem.unavailable(status: "challenge").logDetail,
                       QuotaProblem.unavailable(status: "429").logDetail,
                       QuotaProblem.unavailable(status: AntigravityUsage.cliMissing).logDetail,
                       QuotaProblem.unavailable(status: AntigravityUsage.cliFailed).logDetail,
                       QuotaProblem.unavailable(status: VercelUsage.tooLargeStatus).logDetail]
            + ClaudeConsoleAccounts.ExpiryReason.allCases.map(\.logDetail)

        // Act
        let missing = written.compactMap { $0 }.filter { detail in
            !rows.contains { $0.hasPrefix("| `\(detail.dropFirst("status=".count))` |") }
        }

        // Assert
        XCTAssertEqual(written, ["status=billing_denied", "status=no_api_organization", "status=account_limit",
                                 "status=challenge", "status=429", "status=cli_missing", "status=cli_failed",
                                 "status=too_large", "status=http_401", "status=session_invalid",
                                 "status=session_forbidden", "status=expired_locally", "status=missing_secret"])
        XCTAssertEqual(missing, [], "README.md has no table row for these statuses")
    }

    func testEachStateWritesItsOwnCodeAndFirstLaunchWritesNone() {
        // Arrange
        let states: [UsageState] = [.firstLaunch, .ready, .noSignIn, .signInExpired, .permissionNeeded,
                                    .chromeDataBlocked, .differentAccount(.anotherAccount), .formatChanged(rule: "band_label"),
                                    .unavailable(status: "503"), .offline, .unexpected(code: "keychain:-1")]

        // Act
        let codes = states.map { $0.logCode?.rawValue }
        let details = states.map(\.logDetail)

        // Assert
        XCTAssertEqual(codes, [nil, "ready", "no_sign_in", "sign_in_expired", "permission_needed",
                               "chrome_data_blocked", "different_account", "format_changed", "unavailable",
                               "offline", "unexpected"])
        XCTAssertEqual(details, [nil, nil, nil, nil, nil, nil, nil, "rule=band_label", "status=503", nil,
                                 "error=keychain:-1"])
    }

    func testChromeDataBlockedByMacOSSaysWhereToAllowTheAccessAndOffersToOpenSystemSettings() {
        // Arrange
        let state = UsageState.chromeDataBlocked

        // Act
        let message = state.message(showsReading: true)

        // Assert
        XCTAssertEqual(message, "macOS blocked MyUsage from Google Chrome’s data. In Files & Folders, turn on Google Chrome under MyUsage.")
        XCTAssertEqual(state.action, .openSystemSettings)
        XCTAssertEqual(state.reading, .dimmed)
        XCTAssertFalse(state.awaitsSignIn)
    }

    // Generated by /gstack-ship test coverage audit, pass 1.
    // Value: protects=an unavailable server with no reading on screen says it could not read, not that it shows a
    //   saved reading; fails_when=the showsReading branch of the unavailable message is inverted or dropped;
    //   why_new=model tests cover only the with-reading sentence; seam=none; no_claim=popover layout (text only)
    func testAnUnavailableServerWithNoReadingOnScreenDoesNotClaimToShowASavedReading() {
        // Arrange
        let state = UsageState.unavailable(status: "503")

        // Act
        let withoutReading = state.message(showsReading: false)
        let withReading = state.message(showsReading: true)

        // Assert
        XCTAssertEqual(withoutReading, "Couldn’t read Personal Usage. Refresh to try again.")
        XCTAssertEqual(withReading, "Couldn’t refresh Personal Usage · Showing the last saved reading. Refresh to retry.")
    }

    func testAnUnavailableServerDoesNotCallAReadingSavedThatCouldNotBeWrittenToDisk() {
        // Arrange
        let state = UsageState.unavailable(status: "503")

        // Act
        let message = state.message(showsReading: true, savedThisSession: true)

        // Assert
        XCTAssertEqual(message, "Couldn’t refresh Personal Usage · Showing the last reading from this session. Refresh to retry.")
    }
}
