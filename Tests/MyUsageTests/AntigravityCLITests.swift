import Darwin
import Foundation
import XCTest
@testable import MyUsage

/// Real subprocess and filesystem integration tests for ``AntigravityCLI``, using temporary executable shell scripts
/// in place of Google's `agy` binary so every test is offline, deterministic, and cleans up after itself.
final class AntigravityCLITests: XCTestCase {
    private var sandboxRoot: URL!
    private var appSupportParent: URL!
    private var cliRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        sandboxRoot = FileManager.default.temporaryDirectory
            .appending(path: "myusage-agy-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        appSupportParent = sandboxRoot.appending(path: "io.laststance.MyUsage", directoryHint: .isDirectory)
        cliRoot = appSupportParent.appending(path: "Antigravity", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(
            at: appSupportParent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        AntigravityCLI.stopAll()
        if let sandboxRoot {
            try? FileManager.default.removeItem(at: sandboxRoot)
        }
        try super.tearDownWithError()
    }

    /// Writes an executable fake `agy` script inside `sandboxRoot` with `0700` permissions.
    private func makeScript(_ body: String, named name: String = "fake-agy.sh") throws -> URL {
        let url = sandboxRoot.appending(path: name)
        try Data("#!/bin/sh\n\(body)\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return url
    }

    private func makeCLI(executable: URL?, versionTimeout: Duration = .seconds(5),
                         usageTimeout: Duration = .seconds(5), loginTimeout: Duration = .seconds(10)) -> AntigravityCLI {
        AntigravityCLI(root: cliRoot, executable: executable,
                       versionTimeout: versionTimeout, usageTimeout: usageTimeout, loginTimeout: loginTimeout)
    }

    private static let sampleUsageJSON = """
    {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.4,"reset_time":"2026-12-09T06:28:32Z"},{"id":"3p-5h","window":"5h","remaining_fraction":1.0,"reset_time":"1970-01-01T00:00:00Z"}]}]}}}
    """

    // MARK: Version gate & environment isolation

    // Value: protects=agy --version < 1.5.22 is rejected as cliMissing and agy runs with the exact isolated HOME,
    //   minimal PATH, file-token storage, and auto-update-disabled env OpenUsage uses; fails_when=old agy runs
    //   or env leaks the host HOME/Keychain; why_new=OpenUsage AntigravityCLI parity (#59); seam=fake agy script;
    //   no_claim=real agy binary
    func testVersionGateRejectsOldCLIAndEnforcesIsolatedEnvironment() async throws {
        // Arrange: first an unsupported version, then a supported version that dumps its environment into HOME/env.txt.
        let oldScript = try makeScript(#"if [ "$1" = "--version" ]; then echo "1.5.21"; exit 0; fi; exit 1"#, named: "old-agy.sh")
        let oldCLI = makeCLI(executable: oldScript)
        let oldProfile = UUID()
        try oldCLI.create(profile: oldProfile)

        let envCapture = try makeScript("""
        if [ "$1" = "--version" ]; then echo "1.5.22"; exit 0; fi
        if [ "$1" = "usage" ] && [ "$2" = "--json" ]; then
          printf 'HOME=%s\\nPATH=%s\\nFORCE=%s\\nNOUPDATE=%s\\nPWD=%s\\n' "$HOME" "$PATH" "$AGY_CLI_FORCE_FILE_TOKEN_STORAGE" "$AGY_CLI_DISABLE_AUTO_UPDATE" "$(pwd)" > "$HOME/env.txt"
          echo '\(Self.sampleUsageJSON)'
          exit 0
        fi
        exit 1
        """, named: "env-agy.sh")
        let cli = makeCLI(executable: envCapture)
        let profile = UUID()
        try cli.create(profile: profile)

        // Act
        var oldError: Error?
        do {
            _ = try await oldCLI.signIn(profile: oldProfile, prompt: { _ in }, pastedCode: AsyncStream { $0.finish() })
        } catch {
            oldError = error
        }
        let output = try await cli.usage(profile: profile)
        let recordedEnv = try String(contentsOf: cli.home(profile).appending(path: "env.txt"), encoding: .utf8)

        // Assert
        XCTAssertEqual(oldError as? AntigravityCLIError, .cliMissing)
        XCTAssertNotNil(AntigravityUsage.groups(from: output))
        let resolvedPtr = try XCTUnwrap(realpath(cli.home(profile).path, nil))
        defer { free(resolvedPtr) }
        let canonicalHome = String(cString: resolvedPtr)
        XCTAssertTrue(recordedEnv.contains("HOME=\(cli.home(profile).path)"), recordedEnv)
        XCTAssertTrue(recordedEnv.contains("PATH=/usr/bin:/bin"), recordedEnv)
        XCTAssertTrue(recordedEnv.contains("FORCE=1"), recordedEnv)
        XCTAssertTrue(recordedEnv.contains("NOUPDATE=true"), recordedEnv)
        XCTAssertTrue(recordedEnv.contains("PWD=\(canonicalHome)"), recordedEnv)
    }

    // Value: protects=interactive signIn extracts the OAuth URL, forwards the pasted callback link verbatim to stdin,
    //   closes stdin, returns login stdout, and enables usage --json in the same isolated profile; fails_when=stdin
    //   stays open, URL parsing misses, or code is mangled; why_new=OpenUsage interactive CLI flow (#59);
    //   seam=fake agy script; no_claim=real Google OAuth exchange
    func testInteractiveSignInForwardsPastedCodeVerbatimAndSubsequentUsageSucceeds() async throws {
        // Arrange
        let script = try makeScript("""
        if [ "$1" = "--version" ]; then echo "1.5.25"; exit 0; fi
        if [ "$1" = "acp" ] && [ "$2" = "--login" ] && [ "$3" = "--disable-telemetry" ]; then
          echo "Open this URL:"
          echo "https://accounts.google.com/o/oauth2/v2/auth?client_id=test&redirect_uri=https://antigravity.google/oauth-callback&state=xyz"
          IFS= read -r line
          printf '%s' "$line" > "$HOME/pasted.txt"
          echo "Logged in as fake-user@example.invalid."
          exit 0
        fi
        if [ "$1" = "usage" ] && [ "$2" = "--json" ]; then
          if [ ! -f "$HOME/pasted.txt" ]; then
            echo "Please sign in to view account usage" >&2
            exit 1
          fi
          echo '\(Self.sampleUsageJSON)'
          exit 0
        fi
        exit 1
        """)
        let cli = makeCLI(executable: script)
        let profile = UUID()
        try cli.create(profile: profile)
        try cli.markPending(profile)

        let (stream, codeContinuation) = AsyncStream.makeStream(of: String.self)
        let capturedURL = LockBox<URL?>(nil)

        // Act
        let loginStdout = try await cli.signIn(
            profile: profile,
            prompt: { url in
                capturedURL.set(url)
                codeContinuation.yield("  https://antigravity.google/oauth-callback?code=abc123&state=xyz  \n")
                codeContinuation.finish()
            },
            pastedCode: stream
        )
        let usageData = try await cli.usage(profile: profile)
        try cli.accept(profile)

        // Assert
        XCTAssertEqual(capturedURL.get()?.host, "accounts.google.com")
        XCTAssertEqual(AntigravityLogin.email(in: loginStdout), "fake-user@example.invalid")
        let pasted = try String(contentsOf: cli.home(profile).appending(path: "pasted.txt"), encoding: .utf8)
        XCTAssertEqual(pasted, "https://antigravity.google/oauth-callback?code=abc123&state=xyz")
        XCTAssertEqual(AntigravityUsage.groups(from: usageData)?.map(\.id), ["gemini", "3p"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cli.home(profile).appending(path: AntigravityCLI.pendingMarkerName).path))
    }

    // Value: protects=stderr diagnostics map "Please sign in to view account usage" to signInExpired and
    //   `unexpected argument "usage"` to cliMissing; fails_when=stderr error patterns drift from OpenUsage;
    //   why_new=OpenUsage stderr classification (#59); seam=fake agy script; no_claim=real agy stderr wording
    func testStderrErrorsClassifySignInExpiredAndUnsupportedUsageSubcommand() async throws {
        // Arrange
        let expiredScript = try makeScript(#"echo "Please sign in to view account usage" >&2; exit 1"#, named: "expired.sh")
        let oldUsageScript = try makeScript(#"echo 'error: unexpected argument "usage"' >&2; exit 2"#, named: "oldusage.sh")
        let profile = UUID()
        let expiredCLI = makeCLI(executable: expiredScript)
        try expiredCLI.create(profile: profile)

        // Act
        var expiredError: Error?
        do { _ = try await expiredCLI.usage(profile: profile) } catch { expiredError = error }
        var oldUsageError: Error?
        do { _ = try await makeCLI(executable: oldUsageScript).usage(profile: profile) } catch { oldUsageError = error }

        // Assert
        XCTAssertEqual(expiredError as? AntigravityCLIError, .signInExpired)
        XCTAssertEqual(oldUsageError as? AntigravityCLIError, .cliMissing)
    }

    // MARK: Security boundary (checkRoot / checkHome)

    // Value: protects=checkHome rejects external, dangling, directory, and hard-link symlinks plus hard links, loose
    //   permissions, and missing folders as signInExpired while allowing owned internal regular-file symlinks;
    //   fails_when=a tampered profile escapes HOME or real agy's internal cli.log symlink breaks Refresh;
    //   why_new=OpenUsage filesystem integrity boundary + real agy cli.log symlink fix; seam=none; no_claim=none
    func testCheckHomeRejectsSymlinksHardLinksLoosePermissionsAndMissingFolders() throws {
        // Arrange
        let cli = makeCLI(executable: nil)

        // 1. Valid profile with nested directory, single-link file, and internal relative regular-file symlink passes.
        let valid = UUID()
        try cli.create(profile: valid)
        let nested = cli.home(valid).appending(path: ".gemini/antigravity-cli", directoryHint: .isDirectory)
        let logDir = nested.appending(path: "log", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        try Data("token".utf8).write(to: nested.appending(path: "creds.json"))
        try Data("log".utf8).write(to: logDir.appending(path: "cli-20261207_222327.log"))
        try FileManager.default.createSymbolicLink(
            atPath: nested.appending(path: "cli.log").path,
            withDestinationPath: "log/cli-20261207_222327.log"
        )
        XCTAssertNoThrow(try cli.checkHome(cli.home(valid)))

        // 2. External symlink inside profile fails.
        let symlinked = UUID()
        try cli.create(profile: symlinked)
        let outside = sandboxRoot.appending(path: "outside.txt")
        try Data("secret".utf8).write(to: outside)
        try FileManager.default.createSymbolicLink(at: cli.home(symlinked).appending(path: "link"), withDestinationURL: outside)
        XCTAssertThrowsError(try cli.checkHome(cli.home(symlinked))) {
            XCTAssertEqual($0 as? AntigravityCLIError, .signInExpired)
        }

        // 3. Dangling symlink inside profile fails.
        let dangling = UUID()
        try cli.create(profile: dangling)
        try FileManager.default.createSymbolicLink(
            atPath: cli.home(dangling).appending(path: "cli.log").path,
            withDestinationPath: "log/missing.log"
        )
        XCTAssertThrowsError(try cli.checkHome(cli.home(dangling))) {
            XCTAssertEqual($0 as? AntigravityCLIError, .signInExpired)
        }

        // 4. Internal symlink pointing to a directory fails.
        let dirSymlink = UUID()
        try cli.create(profile: dirSymlink)
        let sub = cli.home(dirSymlink).appending(path: "sub", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            atPath: cli.home(dirSymlink).appending(path: "sub-link").path,
            withDestinationPath: "sub"
        )
        XCTAssertThrowsError(try cli.checkHome(cli.home(dirSymlink))) {
            XCTAssertEqual($0 as? AntigravityCLIError, .signInExpired)
        }

        // 5. Hard-linked regular file (referenceCount == 2) fails.
        let hardlinked = UUID()
        try cli.create(profile: hardlinked)
        let linkedPath = cli.home(hardlinked).appending(path: "hardlink.txt").path
        XCTAssertEqual(link(outside.path, linkedPath), 0)
        XCTAssertThrowsError(try cli.checkHome(cli.home(hardlinked))) {
            XCTAssertEqual($0 as? AntigravityCLIError, .signInExpired)
        }

        // 6. Loose directory permissions (0755 instead of 0700) fail.
        let loose = UUID()
        try cli.create(profile: loose)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cli.home(loose).path)
        XCTAssertThrowsError(try cli.checkHome(cli.home(loose))) {
            XCTAssertEqual($0 as? AntigravityCLIError, .signInExpired)
        }

        // 7. Missing directory fails.
        XCTAssertThrowsError(try cli.checkHome(cli.home(UUID())))
    }

    // Value: protects=accept and subsequent manual Refresh succeed after real agy creates its internal relative
    //   `.gemini/antigravity-cli/cli.log -> log/cli-*.log` symlink; fails_when=accept leaves `.myusage-pending`
    //   behind or manual Refresh fails immediately with signInExpired (live v1.10.0 regression);
    //   why_new=live v1.10.0 Refresh regression; seam=fake agy script; no_claim=real agy binary
    func testManualRefreshAndAcceptSucceedWhenAgyCreatesInternalLogSymlink() async throws {
        // Arrange: fake agy mirrors real agy 1.5.25 by creating .gemini/antigravity-cli/cli.log -> log/cli-*.log.
        let script = try makeScript("""
        if [ "$1" = "usage" ] && [ "$2" = "--json" ]; then
          mkdir -p "$HOME/.gemini/antigravity-cli/log"
          printf 'run\\n' > "$HOME/.gemini/antigravity-cli/log/cli-20261207_222327.log"
          ln -sfn "log/cli-20261207_222327.log" "$HOME/.gemini/antigravity-cli/cli.log"
          echo '\(Self.sampleUsageJSON)'
          exit 0
        fi
        exit 1
        """, named: "symlink-log-agy.sh")
        let cli = makeCLI(executable: script)
        let profile = UUID()
        try cli.create(profile: profile)
        try cli.markPending(profile)

        // Act: initial usage creates the cli.log symlink, accept clears pending, and a second usage (Refresh) runs.
        let initial = try await cli.usage(profile: profile)
        try cli.accept(profile)
        let refreshed = try await cli.usage(profile: profile)

        // Assert
        XCTAssertEqual(AntigravityUsage.groups(from: initial)?.map(\.id), ["gemini", "3p"])
        XCTAssertEqual(AntigravityUsage.groups(from: refreshed)?.map(\.id), ["gemini", "3p"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: cli.home(profile).appending(path: AntigravityCLI.pendingMarkerName).path))
    }

    // MARK: Recovery & process lifecycle

    // Value: protects=recoverInterruptedSignIns accepts the persisted active profile if still marked pending and
    //   deletes unreferenced pending or retired UUID directories while ignoring non-UUID entries (plan review R6);
    //   fails_when=crash leftovers accumulate on disk or active profile is deleted; why_new=launch recovery (#59);
    //   seam=none; no_claim=none
    func testRecoverInterruptedSignInsAcceptsActivePendingProfileAndPrunesUnreferencedUUIDs() throws {
        // Arrange
        let cli = makeCLI(executable: nil)
        let active = UUID()
        let interrupted = UUID()
        let retired = UUID()
        try cli.create(profile: active)
        try cli.markPending(active)
        try cli.create(profile: interrupted)
        try cli.markPending(interrupted)
        // Mark the interrupted folder with a non-existent PID so recovery treats it as exited.
        try Data("99999999\n".utf8).write(to: cli.home(interrupted).appending(path: AntigravityCLI.pendingMarkerName))
        try cli.create(profile: retired)
        let unrelated = cliRoot.appending(path: "notes.txt")
        try Data("keep".utf8).write(to: unrelated)

        // Act
        let remaining = cli.recoverInterruptedSignIns(
            activeProfileID: active, retiredProfileIDs: [retired], skipPruning: false
        )

        // Assert
        let fm = FileManager.default
        XCTAssertEqual(remaining, [])
        XCTAssertTrue(fm.fileExists(atPath: cli.home(active).path))
        XCTAssertFalse(fm.fileExists(atPath: cli.home(active).appending(path: AntigravityCLI.pendingMarkerName).path))
        XCTAssertFalse(fm.fileExists(atPath: cli.home(interrupted).path))
        XCTAssertFalse(fm.fileExists(atPath: cli.home(retired).path))
        XCTAssertTrue(fm.fileExists(atPath: unrelated.path))
    }

    // Value: protects=launch recovery preserves live-PID pending sign-ins (second instance safety) and preserves
    //   all directories when stored profile preferences are corrupt; fails_when=a second app instance deletes an
    //   active sign-in or corrupt preferences wipe every credential; why_new=Codex outside review (#2, #5);
    //   seam=none; no_claim=none
    func testRecoveryPreservesLivePendingOwnerAndSkipsPruningWhenPreferencesAreCorrupt() throws {
        // Arrange: livePending carries our live PID; stalePending carries an exited PID (99999999).
        let cli = makeCLI(executable: nil)
        let livePending = UUID()
        let unreferenced = UUID()
        try cli.create(profile: livePending)
        try cli.markPending(livePending) // writes getpid() -> alive!
        try cli.create(profile: unreferenced)

        // Act: first recover with activeProfileID nil (live pending + non-pending must BOTH survive);
        // then recover with skipPruning=true for a retired ID (must also survive).
        let afterNormal = cli.recoverInterruptedSignIns(activeProfileID: nil, retiredProfileIDs: [], skipPruning: false)
        let afterCorrupt = cli.recoverInterruptedSignIns(activeProfileID: nil, retiredProfileIDs: [unreferenced], skipPruning: true)

        // Assert
        XCTAssertEqual(afterNormal, [])
        XCTAssertEqual(afterCorrupt, [unreferenced])
        XCTAssertTrue(FileManager.default.fileExists(atPath: cli.home(livePending).path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cli.home(unreferenced).path))
    }

    // Value: protects=executable discovery rejects directories and world-writable files, dynamically picks up a
    //   newly installed agy without app restart, and isSupportedVersion rejects negative semver parts (review fixes);
    //   fails_when=a directory shadows agy, post-install Connect stays stuck on cli_missing, or "2.-1.0" passes;
    //   why_new=pre-landing review (Native #1/#4/#9, Codex #1/#7); seam=fake agy script; no_claim=real agy binary
    func testDynamicExecutableDiscoveryValidatesTargetsAndVersionRejectsNegatives() async throws {
        // Arrange: a directory and a world-writable script precede a valid later-installed script.
        let dirCandidate = sandboxRoot.appending(path: "dir-agy", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dirCandidate, withIntermediateDirectories: true)
        let worldWritable = try makeScript("echo 1.5.25", named: "ww-agy.sh")
        try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: worldWritable.path)
        let laterInstalled = sandboxRoot.appending(path: "later-agy.sh")
        let cli = AntigravityCLI(
            root: cliRoot,
            resolveExecutable: { AntigravityCLI.defaultExecutable(in: [dirCandidate, worldWritable, laterInstalled]) },
            versionTimeout: .seconds(5), usageTimeout: .seconds(5), loginTimeout: .seconds(5)
        )
        let profile = UUID()
        try cli.create(profile: profile)

        // Act 1: before laterInstalled exists, usage fails with .cliMissing.
        var beforeInstall: Error?
        do { _ = try await cli.usage(profile: profile) } catch { beforeInstall = error }

        // Act 2: install valid 0700 script and retry without recreating AntigravityCLI.
        _ = try makeScript("echo '\(Self.sampleUsageJSON)'", named: "later-agy.sh")
        let afterInstall = try await cli.usage(profile: profile)

        // Assert
        XCTAssertEqual(beforeInstall as? AntigravityCLIError, .cliMissing)
        XCTAssertEqual(AntigravityUsage.groups(from: afterInstall)?.map(\.id), ["gemini", "3p"])
        XCTAssertFalse(AntigravityCLI.isSupportedVersion(Data("2.-1.0\n".utf8)))
        XCTAssertFalse(AntigravityCLI.isSupportedVersion(Data("1.6.-99\n".utf8)))
        XCTAssertTrue(AntigravityCLI.isSupportedVersion(Data("1.5.22\n".utf8)))
    }

    // Value: protects=deleting a profile directory externally does not jam Disconnect or Re-sign-in (plan review R7 / O2);
    //   fails_when=remove(profile:) throws ENOENT and leaves Disconnect or Re-sign-in permanently failing;
    //   why_new=external deletion recovery (#59); seam=fake agy script; no_claim=real agy binary
    func testExternallyDeletedProfileDirectoryAllowsBothDisconnectAndReSignInToSucceed() async throws {
        // Arrange
        let script = try makeScript("""
        if [ "$1" = "--version" ]; then echo "1.5.25"; exit 0; fi
        if [ "$1" = "acp" ]; then
          echo "https://accounts.google.com/o/oauth2/v2/auth?redirect_uri=https://antigravity.google/oauth-callback"
          IFS= read -r _
          echo "Logged in as recovered@example.invalid."
          exit 0
        fi
        echo '\(Self.sampleUsageJSON)'
        """)
        let cli = makeCLI(executable: script)

        // Case 1: Disconnect when profile dir was deleted externally.
        let d1 = isolatedDefaults()
        let q1 = AntigravityQuota(defaults: d1, cli: cli)
        _ = await q1.connectInteractive(now: Date(), prompt: { _ in }, pastedCode: AsyncStream { $0.yield("c1"); $0.finish() })
        let id1 = try XCTUnwrap(AntigravityProfile.load(from: d1)?.id)
        try FileManager.default.removeItem(at: cli.home(id1))
        let expiredRefresh = await q1.refresh(.refresh, now: Date())
        let disconnected = await q1.remove("antigravity")

        // Case 2: Re-sign-in when profile dir was deleted externally.
        let d2 = isolatedDefaults()
        let q2 = AntigravityQuota(defaults: d2, cli: cli)
        _ = await q2.connectInteractive(now: Date(), prompt: { _ in }, pastedCode: AsyncStream { $0.yield("c2"); $0.finish() })
        let id2 = try XCTUnwrap(AntigravityProfile.load(from: d2)?.id)
        try FileManager.default.removeItem(at: cli.home(id2))
        let reconnected = await q2.connectInteractive(now: Date(), prompt: { _ in }, pastedCode: AsyncStream { $0.yield("c3"); $0.finish() })

        // Assert
        XCTAssertEqual(expiredRefresh.snapshot.problems["antigravity:gemini"], .signInEnded)
        XCTAssertFalse(disconnected.snapshot.connected)
        XCTAssertNil(disconnected.kept)
        XCTAssertEqual(reconnected.result, .connected)
        XCTAssertTrue(reconnected.snapshot.connected)
        XCTAssertNotEqual(AntigravityProfile.load(from: d2)?.id, id2)
    }

    // Value: protects=a hung agy invocation terminates on timeout and task cancellation kills the child process
    //   instead of leaving zombie/orphan processes running; fails_when=a hung CLI blocks indefinitely, survives
    //   Cancel, or leaks a child sleep process; why_new=subprocess lifecycle safety (#59, #75);
    //   seam=fake agy script; no_claim=real agy hangs
    func testTimeoutAndTaskCancellationTerminateHungSubprocess() async throws {
        // Arrange
        let pidFile = sandboxRoot.appending(path: "hung.pid")
        let hungScript = try makeScript("""
        printf '%d\\n' "$$" > "\(pidFile.path).tmp" && mv "\(pidFile.path).tmp" "\(pidFile.path)"
        exec sleep 30
        """)
        let profile = UUID()
        let timeoutCLI = makeCLI(executable: hungScript, usageTimeout: .milliseconds(800))
        try timeoutCLI.create(profile: profile)

        // Act 1: Timeout kills child and returns .timedOut.
        var timeoutError: Error?
        do { _ = try await timeoutCLI.usage(profile: profile) } catch { timeoutError = error }
        let timedOutPID = try await waitForPID(in: pidFile)
        let timedOutReaped = await waitForProcessReap(timedOutPID)

        // Act 2: Task cancellation kills child and returns .cancelled.
        try? FileManager.default.removeItem(at: pidFile)
        let cancelCLI = makeCLI(executable: hungScript, usageTimeout: .seconds(10))
        let task = Task<Void, Error> {
            _ = try await cancelCLI.usage(profile: profile)
        }
        let cancelledPID = try await waitForPID(in: pidFile)
        task.cancel()
        var cancelError: Error?
        do { try await task.value } catch { cancelError = error }
        let cancelledReaped = await waitForProcessReap(cancelledPID)

        // Assert
        XCTAssertEqual(timeoutError as? AntigravityCLIError, .timedOut)
        XCTAssertEqual(cancelError as? AntigravityCLIError, .cancelled)
        XCTAssertTrue(timedOutReaped, "Expected timed-out subprocess \(timedOutPID) to be reaped (ESRCH)")
        XCTAssertTrue(cancelledReaped, "Expected cancelled subprocess \(cancelledPID) to be reaped (ESRCH)")
    }

    // Value: protects=removing one Antigravity profile stops its hung child without deadlocking or blocking another
    //   profile's CLI invocation; fails_when=stop() holds registry lock across waitid or double-signals a claimed PID;
    //   why_new=lock-free AntigravityProcessRegistry teardown; seam=fake agy scripts; no_claim=real agy binary
    func testRemovingHungProfileStopsChildAndAllowsConcurrentProfileUsage() async throws {
        // Arrange
        let pidFile = sandboxRoot.appending(path: "profile-a.pid")
        let hungScript = try makeScript("""
        printf '%d\\n' "$$" > "\(pidFile.path).tmp" && mv "\(pidFile.path).tmp" "\(pidFile.path)"
        exec sleep 30
        """, named: "hung-agy.sh")
        let fastScript = try makeScript("echo '\(Self.sampleUsageJSON)'", named: "fast-agy.sh")
        let profileA = UUID()
        let profileB = UUID()
        let cliA = makeCLI(executable: hungScript, usageTimeout: .seconds(10))
        let cliB = makeCLI(executable: fastScript, usageTimeout: .seconds(5))
        try cliA.create(profile: profileA)
        try cliB.create(profile: profileB)

        // Act: start hung child in profileA, remove profileA (killing it), and concurrently run fast usage in profileB.
        let hungTask = Task<Void, Error> { _ = try await cliA.usage(profile: profileA) }
        let pidA = try await waitForPID(in: pidFile)
        try cliA.remove(profile: profileA)
        let usageB = try await cliB.usage(profile: profileB)
        _ = try? await hungTask.value
        let reaped = await waitForProcessReap(pidA)

        // Assert
        XCTAssertTrue(reaped, "Expected removed profile subprocess \(pidA) to be reaped")
        XCTAssertFalse(FileManager.default.fileExists(atPath: cliA.home(profileA).path))
        XCTAssertNotNil(AntigravityUsage.groups(from: usageB))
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
}

private final class LockBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func set(_ newValue: Value) { lock.withLock { value = newValue } }
}
