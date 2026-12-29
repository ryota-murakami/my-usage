# MyUsage

A macOS menu bar app (SwiftPM, macOS 14 or later, Swift 6.2 or later to build). It shows CodeRabbit Personal Usage, CodeRabbit CLI usage, the API credit of Claude Console accounts, the weekly usage of Muse, Antigravity quota limits, and Vercel billing & AI Gateway usage. The README describes what it does and how it is installed.

The bundle identifier is `io.laststance.MyUsage`. The Keychain service, the `defaults` domain and the log subsystem are named after it. Do not change it: macOS would treat the app as a new one.

The app and the repository once had another name. It must not come back: `./Scripts/first-name.sh` fails when it does, and no file may hold it, not even that script, which reads the name from the history. The history, merged pull requests, closed issues, comments and CI records keep it and are never rewritten.

The repository is `ryota-murakami/my-usage`. It is a personal tool, so the owner moved it there from `laststance` on 2026-11-30. `laststance` in the code is something else and stays: the CodeRabbit organization, or a part of the identifier.

## How to work here

MyUsage is a personal tool. The owner is its only user, is busy, and hands the work to Claude Code. It is not a SaaS with customers: when something broken is merged or released, nobody is harmed, and the next change fixes it. (Owner, 2026-12-01.)

- **Do everything yourself**: decide, build, merge, release, install, sign in, press the app's buttons, check the result, close the issues. Never end with a list of things for the owner to do.
- **No ceremony**: no approval questions for a merge, a release or a decision, no review gates, no waiting for the owner, no handover of steps. Take the recommended option, do it, and say in one line what you took.
- A checkpoint, issue, pull request or memory that says "only the owner" or "waits for the owner" no longer holds.
- Ask only for what only the owner can give: a password, Touch ID, a two-factor code, the answer to a macOS permission dialog. Do everything else first, then ask for it in one line.
- The rules under Safety stay: they protect the owner's accounts and secrets, not the code.

## Release

The owner wants no installer script: `Scripts/install.sh` was removed in 1.6.0 and must not come back.

Pandabrew installs MyUsage (Owner, 2026-12-11). A build is published to the Registry `ryota-murakami/pandabrew-registry` as the Package `myusage`, and `panda` puts it in `/Applications`. Never copy a build into `/Applications` by hand: `panda upgrade` would no longer know what is there.

A merge to `main` means: ship it. Shipping means that `main` runs from `/Applications/MyUsage.app` on this Mac, installed by Pandabrew, so the Registry holds the same build for the owner's other Macs. So after every merge of a change to the app, do all three steps below in the same turn, without being asked. Never end a turn with a merged change that is not installed. (Owner, 2026-12-05.)

1. Raise `CFBundleShortVersionString` and `CFBundleVersion` in `Packaging/Info.plist`, and the version in the README's example log line. Merge that with a merge commit once CI is green.
2. `gh release create v<version>` on the merge commit. Nothing is built on GitHub Actions: CI runs the tests and the checks only.
3. Build on this Mac with the commands in the README's **Build and publish**, publish the build with `panda publish .build/MyUsage.app`, install it with `panda upgrade myusage --force` (it quits MyUsage, replaces it and opens it again), and check that it runs, what it logs, and that `installed doctor` of the `verify-myusage` skill shows `✔ Pandabrew installed it: myusage <version>`.

Always sign with the Developer ID identity. macOS ties the Keychain permissions and the Files & Folders switch to the identifier and the signature, so another signature makes MyUsage a new app to macOS.

## Testing

Run all three before every commit that touches `Sources/`, `Tests/`, `Scripts/` or `.github/`:

```sh
swift test
./Scripts/first-name.sh --self-test
./.github/scripts/wait-for-review-contract.sh
```

- `swift test` runs the XCTest suites in `Tests/MyUsageTests`. They use synthetic responses and fakes for Chrome, the Keychain and the network, and they never touch the real ones.
- `./.github/scripts/wait-for-review-contract.sh` checks `Scripts/wait-for-coderabbit-review.sh` with a fake `coderabbit`, `sleep` and `date`; it never runs the real CLI.
- `MYUSAGE_SNAPSHOT_DIR=/tmp/myusage-shots swift test --filter PopoverSnapshotTests` draws the popover in every state and the panes of the Settings window to PNG files, for pull request screenshots. Without the variable the test is skipped.
- `LogCodeTests` keeps the README's tables of log codes, rule names and statuses in step with the code. A new log code, `ProviderRule` case or status name needs its README row in the same commit.

Test conventions: one behaviour per test, named after what the owner would see break; `// Arrange`, `// Act`, `// Assert` comments; hard-coded expected values; fake identities and cookie values that are obviously fake.

## Safety

- Only the installed `MyUsage.app` (bundle identifier `io.laststance.MyUsage`) reads Chrome's cookie store and the login keychain. `swift run MyUsage` prints `DEV_STORES` and reads neither.
- A release ends with its build in `/Applications`, put there by `panda upgrade myusage --force`, and running. Nothing else replaces the owner's app.
- A test that uses `UsageCache` never uses the app's own preferences (`UserDefaults.standard`): the saved reading's grant is a semaphore named after them, and the test would take the installed app's.
- Never log or print a cookie value, the Chrome Safe Storage key or a response body.
- Muse reads Chrome's cookie store only inside a press of **Connect Muse**. Claude Console prompts for "Chrome Safe Storage" interactively on **Add Account** and reads cookies exclusively from its persistent dedicated Chrome profile (`~/Library/Application Support/io.laststance.MyUsage/ChromeSignIn/ClaudeConsole`, never main Chrome); refreshes use only the Keychain. Keep it that way.
- No test and no script sends a request to `platform.claude.com` or `muse.ai` with a real sign-in. The tests of both providers use synthetic responses. An agent that acts for the owner signs in in Chrome and presses MyUsage's buttons, like the owner, and sends nothing of its own.
