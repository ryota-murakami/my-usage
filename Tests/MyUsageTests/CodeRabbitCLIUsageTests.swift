import Darwin
import Foundation
import XCTest
@testable import MyUsage

/// Covers the independent **CodeRabbit CLI** section (`coderabbit usage --agent` parser, card builder, git checkout
/// discovery, trusted CLI subprocess runner, and `CodeRabbitCLISession` persistence).
final class CodeRabbitCLIUsageTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_796_800_000)

    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"),
                                "Missing fixture \(name).json")
        return try Data(contentsOf: url)
    }

    // MARK: NDJSON Parsing & Card Building

    // Value: protects=coderabbit usage --agent NDJSON output parses both inside and outside a git repository, ignoring
    //   leading CLI status/notice lines and labeling repository-scoped includedReviews with the exact repository slug;
    //   fails_when=non-JSON preface lines break parsing or outside-repo unavailable includedReviews fails the whole read;
    //   why_new=independent CodeRabbit CLI section (#69); seam=Fixtures; no_claim=live coderabbit binary
    func testParsesInRepositoryAndOutsideRepositoryFixturesWithPrefaceLines() throws {
        // Arrange
        let inRepoRaw = try String(decoding: fixture("cli_usage_in_repository"), as: UTF8.self)
        let streamWithPreface = Data("""
        Checking CodeRabbit CLI update...
        {"type":"status","phase":"init","status":"starting"}
        \(inRepoRaw)
        """.utf8)
        let outsideRepoData = try fixture("cli_usage_outside_repository")

        // Act
        let inRepoOutcome = CodeRabbitCLIUsage.parse(streamWithPreface)
        let outsideRepoOutcome = CodeRabbitCLIUsage.parse(outsideRepoData)

        // Assert
        guard case .reading(let inRepo) = inRepoOutcome else {
            return XCTFail("Expected in-repo reading, got \(inRepoOutcome)")
        }
        guard case .reading(let outsideRepo) = outsideRepoOutcome else {
            return XCTFail("Expected outside-repo reading, got \(outsideRepoOutcome)")
        }
        let inRepoCard = CodeRabbitCLIUsage.card(from: inRepo, now: now)
        let outsideRepoCard = CodeRabbitCLIUsage.card(from: outsideRepo, now: now)

        XCTAssertEqual(inRepoCard.title, "laststance · fake-user")
        XCTAssertEqual(inRepoCard.badge, "Active")
        XCTAssertEqual(inRepoCard.lines.first, .meter(
            label: "Included (ryota-murakami/my-usage)",
            usedPercent: 0,
            value: "3 of 3 left",
            ends: nil,
            kind: .allowance,
            idleChip: "1h window"
        ))
        XCTAssertTrue(inRepoCard.lines.contains(.amount(label: "Period spend", value: "$0.00")))
        XCTAssertTrue(inRepoCard.lines.contains(.amount(label: "Period reviews", value: "573")))
        XCTAssertTrue(outsideRepo.included.isEmpty)
        XCTAssertEqual(outsideRepoCard.lines.first, .amount(label: "Period spend", value: "$0.00"))
    }

    // Value: protects=exhausted and partially-used rolling CLI windows show next-available/full-capacity countdowns,
    //   an active spending cap renders as a meter, and prepaid/legacy CLI credits appear when available;
    //   fails_when=wait milliseconds or spending caps are dropped; why_new=CodeRabbit CLI card rows (#69);
    //   seam=none; no_claim=live coderabbit binary
    func testCardRendersRollingWaitCountdownsActiveSpendingCapAndAvailableCredits() throws {
        // Arrange
        let resetsAt = try XCTUnwrap(Quota.timestamp("2026-12-20T00:00:00Z"))
        let userScopedCapPayload = Data("""
        {"type":"status","phase":"usage","organization":"laststance",
         "includedReviews":{"state":"available","repository":"laststance/web","limit":4,"remaining":0,"rollingWindowMs":3600000,"nextAvailableInMs":900000,"fullCapacityInMs":2700000},
         "billingPeriod":{"state":"available","scope":"user","usageBillingStatus":"active","user":"laststance","reviewsCount":42,"spendCents":1250,"reviewSpendingCap":{"scope":"user","limitCents":5000,"isActive":true},"resetsAt":"2026-12-20T00:00:00Z"},
         "reviewCredits":{"prepaid":{"state":"available","balanceCents":1500},"legacyCli":{"state":"available","remaining":4}}}
        """.utf8)
        let sharedOrgCapPayload = Data("""
        {"type":"status","phase":"usage","organization":"laststance",
         "billingPeriod":{"state":"available","scope":"user","usageBillingStatus":"active","user":"fake-user","reviewsCount":42,"spendCents":1250,"reviewSpendingCap":{"scope":"subscription","limitCents":5000,"isActive":true},"resetsAt":"2026-12-20T00:00:00Z"}}
        """.utf8)

        // Act
        guard case .reading(var reading) = CodeRabbitCLIUsage.parse(userScopedCapPayload),
              case .reading(let sharedCapReading) = CodeRabbitCLIUsage.parse(sharedOrgCapPayload) else {
            return XCTFail("Expected readings")
        }
        reading.included.append(CodeRabbitCLIUsage.IncludedWindow(
            repository: "fake-owner/oss", limit: 3, remaining: 1,
            rollingWindowMs: 3_600_000, nextAvailableInMs: 300_000, fullCapacityInMs: 1_800_000
        ))
        let card = CodeRabbitCLIUsage.card(from: reading, now: now)
        let sharedCapCard = CodeRabbitCLIUsage.card(from: sharedCapReading, now: now)

        // Assert: user-scoped cap renders Spending cap meter; subscription-scoped cap without shared spend shows
        // personal Period spend and Spending cap separately without subtracting personal spend from shared cap.
        XCTAssertEqual(card.title, "laststance")
        XCTAssertEqual(card.lines, [
            .meter(label: "Included (laststance/web)", usedPercent: 100, value: "0 of 4 left",
                   ends: now.addingTimeInterval(900), kind: .allowance, idleChip: nil),
            .meter(label: "Included (fake-owner/oss)", usedPercent: Double(2) / Double(3) * 100.0, value: "1 of 3 left",
                   ends: now.addingTimeInterval(1_800), kind: .allowance, idleChip: nil),
            .meter(label: "Spending cap", usedPercent: 25, value: "$37.50 left", ends: resetsAt, kind: .allowance),
            .amount(label: "Period reviews", value: "42"),
            .amount(label: "Prepaid credits", value: "$15.00 left"),
            .amount(label: "Legacy CLI credits", value: "4 left")
        ])
        XCTAssertEqual(sharedCapCard.lines, [
            .amount(label: "Period spend", value: "$12.50"),
            .amount(label: "Spending cap", value: "$50.00"),
            .amount(label: "Period reviews", value: "42"),
            .amount(label: "Period resets", value: Quota.countdown(to: resetsAt, now: now), ends: resetsAt)
        ])
    }

    // Value: protects=unauthenticated NDJSON frames or unavailable auth reasons classify as .signInEnded while
    //   malformed or empty frames classify as .invalidFormat; fails_when=expired CLI auth reports formatChanged or
    //   garbage passes decoding; why_new=CodeRabbit CLI error mapping (#69); seam=none; no_claim=none
    func testAuthFailuresMapToSignInEndedAndMalformedPayloadsMapToInvalidFormat() {
        // Arrange
        let errorFrame = Data(#"{"type":"error","message":"User is not logged in. Run coderabbit auth login."}"#.utf8)
        let unauthField = Data("""
        {"type":"status","phase":"usage","includedReviews":{"state":"unavailable","reason":"unauthenticated"}}
        """.utf8)
        let emptyUnavailable = Data("""
        {"type":"status","phase":"usage","includedReviews":{"state":"unavailable","reason":"not_git_repository"}}
        """.utf8)
        let nullErrorField = Data("""
        {"type":"status","phase":"usage","error":null,
         "billingPeriod":{"state":"available","reviewsCount":5,"spendCents":0}}
        """.utf8)
        let malformed = Data("not json at all".utf8)

        // Act & Assert
        XCTAssertEqual(CodeRabbitCLIUsage.parse(errorFrame), .signInEnded)
        XCTAssertEqual(CodeRabbitCLIUsage.parse(unauthField), .signInEnded)
        XCTAssertEqual(CodeRabbitCLIUsage.parse(emptyUnavailable), .invalidFormat)
        if case .reading(let parsedWithNullError) = CodeRabbitCLIUsage.parse(nullErrorField) {
            XCTAssertEqual(parsedWithNullError.billing?.reviewsCount, 5)
        } else {
            XCTFail("Expected reading when error field is null")
        }
        XCTAssertEqual(CodeRabbitCLIUsage.parse(malformed), .invalidFormat)
    }

    // MARK: Git Checkout Discovery & Subprocess Runner

    // Value: protects=discoverCheckouts inspects only .git/config and timestamps to select up to 2 most-recent
    //   checkouts with distinct GitHub remote owners (SSH and HTTPS); fails_when=same-owner repos crowd out personal
    //   or org repos, or non-git folders are picked; why_new=multi-owner CLI quota discovery (#69);
    //   seam=temp filesystem; no_claim=owner's real home directory
    func testDiscoverCheckoutsSelectsUpToTwoMostRecentDistinctGitHubOwners() throws {
        // Arrange
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("MyUsageCLICheckouts-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: sandbox) }
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)

        func makeRepo(_ name: String, url: String, ageSeconds: TimeInterval) throws -> URL {
            let repo = sandbox.appendingPathComponent(name, isDirectory: true)
            let git = repo.appendingPathComponent(".git", isDirectory: true)
            try fm.createDirectory(at: git, withIntermediateDirectories: true)
            let config = """
            [remote "origin"]
                url = \(url)
            """
            try Data(config.utf8).write(to: git.appendingPathComponent("config"))
            let index = git.appendingPathComponent("index")
            try Data("idx".utf8).write(to: index)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-ageSeconds)], ofItemAtPath: index.path)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-ageSeconds)], ofItemAtPath: repo.path)
            return repo
        }

        // Populate 70 alphabetically-earlier stale non-repo folders so sorting before prefix(64) is exercised.
        for idx in 0..<70 {
            let filler = sandbox.appendingPathComponent(String(format: "aaa-stale-%03d", idx), isDirectory: true)
            try fm.createDirectory(at: filler, withIntermediateDirectories: true)
            try fm.setAttributes([.modificationDate: now.addingTimeInterval(-86_400)], ofItemAtPath: filler.path)
        }
        _ = try makeRepo("zzz-not-github", url: "https://notgithub.com/LastStance/mirror.git", ageSeconds: 1)
        let newestOrg = try makeRepo("zzz-org-newest", url: "git@github.com:LastStance/web-app.git", ageSeconds: 10)
        _ = try makeRepo("zzz-org-second", url: "https://github.com/laststance/api-service.git", ageSeconds: 20)

        // Create a linked Git worktree (`.git` file pointing to an external worktrees directory with `commondir`).
        let backingGit = fm.temporaryDirectory
            .appendingPathComponent("MyUsageWorktreeBacking-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: backingGit) }
        let wtAdmin = backingGit.appendingPathComponent("worktrees/personal-wt", isDirectory: true)
        try fm.createDirectory(at: wtAdmin, withIntermediateDirectories: true)
        try Data("[remote \"origin\"]\n    url = https://github.com/fake-owner/my-tool\n".utf8)
            .write(to: backingGit.appendingPathComponent("config"))
        try Data("../..\n".utf8).write(to: wtAdmin.appendingPathComponent("commondir"))
        let wtIndex = wtAdmin.appendingPathComponent("index")
        try Data("idx".utf8).write(to: wtIndex)
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: wtIndex.path)

        let personalRepo = sandbox.appendingPathComponent("zzz-personal-worktree", isDirectory: true)
        try fm.createDirectory(at: personalRepo, withIntermediateDirectories: true)
        try Data("gitdir: \(wtAdmin.path)\n".utf8).write(to: personalRepo.appendingPathComponent(".git"))
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-30)], ofItemAtPath: personalRepo.path)
        _ = try makeRepo("third-older", url: "git@github.com:third-org/legacy.git", ageSeconds: 90)
        try fm.createDirectory(at: sandbox.appendingPathComponent("not-a-repo"), withIntermediateDirectories: true)

        // Act
        let discovered = CodeRabbitCLI.discoverCheckouts(in: [sandbox])

        // Assert: org-second is skipped because LastStance (case-insensitive) was already chosen via org-newest.
        XCTAssertEqual(discovered.map(\.lastPathComponent), [newestOrg.lastPathComponent, personalRepo.lastPathComponent])
    }

    // Value: protects=CodeRabbitCLI executes trusted 0755 scripts with `usage --agent` in the target checkout, rejects
    //   world-writable executables as .cliMissing, maps auth stderr to .signInExpired, and kills hung subprocesses on
    //   timeout; fails_when=untrusted binaries run, auth failures look generic, or hung CLIs leak;
    //   why_new=CodeRabbitCLI subprocess safety (#69); seam=synthetic shell scripts; no_claim=real coderabbit binary
    func testRunnerExecutesTrustedScriptRejectsWorldWritableMapsAuthExitAndKillsTimedOutProcess() async throws {
        // Arrange
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appendingPathComponent("MyUsageCLIRunner-" + UUID().uuidString, isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: sandbox) }
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let workDir = sandbox.appendingPathComponent("checkout", isDirectory: true)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        func writeScript(_ name: String, mode: Int, body: String) throws -> URL {
            let url = sandbox.appendingPathComponent(name)
            try Data(("#!/bin/sh\n" + body + "\n").utf8).write(to: url)
            try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: url.path)
            return url
        }

        let okScript = try writeScript("coderabbit-ok", mode: 0o755, body: #"printf '{"args":"%s","pwd":"%s"}\n' "$*" "$(pwd)""#)
        let writableScript = try writeScript("coderabbit-777", mode: 0o777, body: "echo unsafe")
        let authFailScript = try writeScript("coderabbit-unauth", mode: 0o755, body: "echo 'Error: Not logged in. Run coderabbit auth login' >&2; exit 1")
        let pidFile = sandbox.appendingPathComponent("hung.pid")
        let hungScript = try writeScript("coderabbit-hung", mode: 0o755, body: """
        printf '%d\\n' "$$" > "\(pidFile.path).tmp" && mv "\(pidFile.path).tmp" "\(pidFile.path)"
        exec sleep 30
        """)

        // Act
        let okData = try await CodeRabbitCLI(executable: okScript).usage(in: workDir)
        let okText = String(decoding: okData, as: UTF8.self)

        var writableError: Error?
        do { _ = try await CodeRabbitCLI(executable: writableScript).usage(in: workDir) } catch { writableError = error }

        var authError: Error?
        do { _ = try await CodeRabbitCLI(executable: authFailScript).usage(in: workDir) } catch { authError = error }

        var timeoutError: Error?
        do {
            _ = try await CodeRabbitCLI(executable: hungScript, usageTimeout: .milliseconds(800)).usage(in: workDir)
        } catch {
            timeoutError = error
        }
        let hungPID = try await waitForPID(in: pidFile)
        let reaped = await waitForProcessReap(hungPID)

        // Assert
        XCTAssertTrue(okText.contains(#""args":"usage --agent""#))
        XCTAssertTrue(okText.contains(workDir.lastPathComponent))
        XCTAssertEqual(writableError as? CodeRabbitCLIError, .cliMissing)
        XCTAssertEqual(authError as? CodeRabbitCLIError, .signInExpired)
        XCTAssertEqual(timeoutError as? CodeRabbitCLIError, .timedOut)
        XCTAssertTrue(reaped, "Expected timed-out subprocess \(hungPID) to be reaped (ESRCH)")
    }

    private func waitForPID(in file: URL, timeout: Duration = .seconds(2)) async throws -> Int32 {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if let text = try? String(contentsOf: file, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               pid > 0 {
                return pid
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        let raw = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return try XCTUnwrap(Int32(raw), "Expected numeric PID in \(file.path), got \(raw)")
    }

    private func waitForProcessReap(_ pid: Int32, timeout: Duration = .seconds(2)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if kill(pid, 0) == -1 && errno == ESRCH { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return kill(pid, 0) == -1 && errno == ESRCH
    }

    // MARK: CodeRabbitCLISession Persistence & Multi-Checkout Merge

    // Value: protects=CodeRabbitCLISession merges distinct repository includedReviews windows across two checkouts,
    //   persists cards across relaunch, preserves dimmed cards on refresh errors, and clears state on Disconnect;
    //   fails_when=only one repo allowance is shown, a transient CLI error wipes the card, or Disconnect leaves data;
    //   why_new=CodeRabbitCLISession QuotaSource (#69); seam=ScriptedCLIRunner; no_claim=live coderabbit binary
    func testSessionMergesDistinctRepositoriesPersistsCardsDimsOnRefreshFailureAndDisconnects() async throws {
        // Arrange
        let defaults = isolatedDefaults()
        let dirOrg = URL(fileURLWithPath: "/tmp/fake-org-repo", isDirectory: true)
        let dirPersonal = URL(fileURLWithPath: "/tmp/fake-personal-repo", isDirectory: true)
        let orgOutput = Data("""
        {"type":"status","phase":"usage","organization":"laststance",
         "includedReviews":{"state":"available","repository":"laststance/app","limit":10,"remaining":8,"rollingWindowMs":3600000,"fullCapacityInMs":1200000},
         "billingPeriod":{"state":"available","usageBillingStatus":"active","user":"fake-user","reviewsCount":120,"spendCents":0,"resetsAt":"2026-12-20T00:00:00Z"}}
        """.utf8)
        let personalOutput = Data("""
        {"type":"status","phase":"usage","organization":"laststance",
         "includedReviews":{"state":"available","repository":"fake-user/oss","limit":3,"remaining":3,"rollingWindowMs":3600000},
         "billingPeriod":{"state":"available","usageBillingStatus":"active","user":"fake-user","reviewsCount":120,"spendCents":0,"resetsAt":"2026-12-20T00:00:00Z"}}
        """.utf8)
        let outsideFallbackOutput = Data("""
        {"type":"status","phase":"usage","organization":"laststance",
         "includedReviews":{"state":"unavailable","reason":"not_git_repository"},
         "billingPeriod":{"state":"available","usageBillingStatus":"active","user":"fake-user","reviewsCount":120,"spendCents":0,"resetsAt":"2026-12-20T00:00:00Z"}}
        """.utf8)
        let runner = ScriptedCLIRunner(
            checkouts: [dirOrg, dirPersonal],
            replies: [dirOrg: .success(orgOutput), dirPersonal: .success(personalOutput), nil: .success(outsideFallbackOutput)]
        )
        let session = CodeRabbitCLISession(defaults: defaults, cli: runner)

        // Act 1: Connect merges both distinct repository windows and persists across a relaunched session.
        let connected = await session.connect(now: now)
        let relaunchedSnapshot = await CodeRabbitCLISession(defaults: defaults, cli: runner).snapshot()

        // Act 2: Repo-specific failure on primary checkout falls back to outside-repo global CLI reading + healthy secondary repo.
        runner.setReply(.failure(.signInExpired), for: dirOrg)
        let repoScopedFailureRefresh = await session.refresh(.refresh, now: now)

        // Act 3: Real session expiry (outside-repo query ALSO fails with .signInExpired) attaches .signInEnded problem.
        runner.setReply(.failure(.signInExpired), for: nil)
        let expiredRefresh = await session.refresh(.refresh, now: now)

        // Act 4: Disconnect clears connection and stored card.
        let removed = await session.remove("coderabbit_cli")

        // Assert
        XCTAssertEqual(connected.result, .connected)
        XCTAssertEqual(connected.snapshot.cards.count, 1)
        let labels = connected.snapshot.cards[0].lines.compactMap { line -> String? in
            if case .meter(let label, _, _, _, _, _, _) = line { return label }
            return nil
        }
        XCTAssertEqual(labels, ["Included (laststance/app)", "Included (fake-user/oss)"])
        XCTAssertEqual(relaunchedSnapshot, connected.snapshot)
        XCTAssertEqual(repoScopedFailureRefresh.snapshot.problems, [:])
        let fallbackLabels = repoScopedFailureRefresh.snapshot.cards[0].lines.compactMap { line -> String? in
            if case .meter(let label, _, _, _, _, _, _) = line { return label }
            return nil
        }
        XCTAssertEqual(fallbackLabels, ["Included (fake-user/oss)"])
        XCTAssertEqual(expiredRefresh.snapshot.cards.count, 1)
        XCTAssertEqual(expiredRefresh.snapshot.problems["coderabbit_cli"], .signInEnded)
        XCTAssertEqual(removed.snapshot, ProviderSnapshot())
    }

    // Value: protects=CodeRabbitCLISession queries primary and secondary checkouts concurrently so two repos do not
    //   double refresh latency; fails_when=secondary checkout waits for primary completion; why_new=async let
    //   parallelization in queryCLI; seam=CodeRabbitCLIRunner; no_claim=live coderabbit binary
    func testSessionQueriesPrimaryAndSecondaryCheckoutsConcurrently() async {
        // Arrange: two-party barrier proves both checkout queries enter usage(in:) simultaneously.
        actor Barrier {
            private var arrived = 0
            private var waiters: [CheckedContinuation<Void, Never>] = []
            func sync() async {
                arrived += 1
                if arrived >= 2 {
                    let release = waiters
                    waiters.removeAll()
                    release.forEach { $0.resume() }
                    return
                }
                await withCheckedContinuation { continuation in waiters.append(continuation) }
            }
        }
        final class BarrierCLIRunner: CodeRabbitCLIRunner, @unchecked Sendable {
            let dirs: [URL]
            let replies: [URL: Data]
            let barrier = Barrier()
            init(dirs: [URL], replies: [URL: Data]) { self.dirs = dirs; self.replies = replies }
            func checkouts() -> [URL] { dirs }
            func usage(in directory: URL?) async throws -> Data {
                await barrier.sync()
                return replies[directory!]!
            }
        }
        let dir1 = URL(fileURLWithPath: "/tmp/fake-org-concurrent", isDirectory: true)
        let dir2 = URL(fileURLWithPath: "/tmp/fake-oss-concurrent", isDirectory: true)
        let orgOut = Data("""
        {"type":"status","phase":"usage","organization":"laststance",
         "includedReviews":{"state":"available","repository":"laststance/web","limit":10,"remaining":9,"rollingWindowMs":3600000},
         "billingPeriod":{"state":"available","usageBillingStatus":"active","user":"fake","reviewsCount":12,"spendCents":0}}
        """.utf8)
        let ossOut = Data("""
        {"type":"status","phase":"usage","organization":"laststance",
         "includedReviews":{"state":"available","repository":"fake/oss","limit":3,"remaining":3,"rollingWindowMs":3600000},
         "billingPeriod":{"state":"available","usageBillingStatus":"active","user":"fake","reviewsCount":12,"spendCents":0}}
        """.utf8)
        let session = CodeRabbitCLISession(defaults: isolatedDefaults(), cli: BarrierCLIRunner(dirs: [dir1, dir2], replies: [dir1: orgOut, dir2: ossOut]))

        // Act: would deadlock if queries were sequential.
        let outcome = await session.connect(now: now)

        // Assert
        XCTAssertEqual(outcome.result, .connected)
        let labels = outcome.snapshot.cards.first?.lines.compactMap { line -> String? in
            if case .meter(let label, _, _, _, _, _, _) = line { return label }
            return nil
        }
        XCTAssertEqual(labels, ["Included (laststance/web)", "Included (fake/oss)"])
    }
}

private final class ScriptedCLIRunner: CodeRabbitCLIRunner, @unchecked Sendable {
    private let lock = NSLock()
    private let directories: [URL]
    private var replies: [URL?: Result<Data, CodeRabbitCLIError>]

    init(checkouts: [URL], replies: [URL?: Result<Data, CodeRabbitCLIError>]) {
        self.directories = checkouts
        self.replies = replies
    }

    func setReply(_ reply: Result<Data, CodeRabbitCLIError>, for directory: URL?) {
        lock.withLock { replies[directory] = reply }
    }

    func checkouts() -> [URL] { directories }

    func usage(in directory: URL?) async throws -> Data {
        let result = lock.withLock { () -> Result<Data, CodeRabbitCLIError> in
            replies[directory] ?? .failure(.cliMissing)
        }
        return try result.get()
    }
}
