---
name: verify-myusage
description: "Prove a change to MyUsage, the macOS menu bar app in this repository, in the real app: launch a development run, open its popover from the menu bar item, press its buttons, its … menu and the Settings window through Accessibility, and keep screenshots, accessibility trees, unified-log lines and preferences as evidence. Also checks the installed /Applications/MyUsage.app after a release without replacing or quitting it, and draws every popover state to PNG. Use when a change to Sources/ needs proof beyond swift test, for pull request screenshots, or for step 3 of a release."
---

# Verify MyUsage

MyUsage is a menu bar app: a gauge-track icon in the menu bar opens a popover with three sections, CodeRabbit, Claude Console and Muse, each starting with one button, plus a **…** menu. This skill drives it the way the owner does and keeps the proof.

Every command is `.claude/skills/verify-myusage/scripts/myusage-verify <command>`, written `$V` below. Run it from any folder of the checkout. With no arguments it prints its usage.

There are three targets. Choose by what the change touches:

| Target | Command | Proves | Cannot show |
|---|---|---|---|
| Development run | `$V launch` … `$V cleanup` | The real popover, menu bar item and … menu of this checkout's code, with the frosted background; each button's answer; log lines; preferences | A real sign-in: its buttons always end in `no_sign_in` |
| Drawn states | `$V snapshots` | Every state the tests know: readings, ended sign-ins, errors, eight accounts | The frosted background and real interaction |
| Installed app | `$V installed …` | The released build with the owner's sign-ins | Unreleased code: only a release puts code there |

## Safety

Read this before any command. It restates CLAUDE.md's Safety rules for this harness.

- The development run is the only instance you start or stop. It has no bundle, so it prints `DEV_STORES`, never reads Chrome's cookie store or the Keychain, keeps sign-ins in memory and uses the preferences `io.laststance.MyUsage.dev`.
- Never replace, quit or relaunch `/Applications/MyUsage.app` except in step 3 of a release, where `panda upgrade myusage --force` does all three. `installed` commands never launch, kill or replace it. The script refuses its **…** menu items and its Settings window's buttons that remove, disconnect, renew or quit.
- In the installed app, opening the popover and **Refresh** make the app read with the sign-ins stored in the Keychain, as when the owner opens it. That is allowed. **Use Chrome Sign-In**, **Add Account** and **Connect Muse** read Chrome's cookie store and can raise a Keychain prompt: press them only when the task is about them.
- Leave the installed app's look as the owner set it (Background Opacity 85 %). Change a setting back in the same run if a check needs another one.
- Never press a button whose name starts with **Sign In to** or **Open**: it opens a page in the owner's Chrome. The script refuses them.
- Never print a cookie value, the Chrome Safe Storage key or a response body. The popover, the trees and the log lines hold none.

## Launch

`$V launch` does the following:

1. Builds the debug binary (`swift build --product MyUsage`) and compiles `scripts/myusage-ax.swift` into `.build/verify-myusage/bin/myusage-ax`.
2. Refuses while another development run is running, from any checkout. Every development run shares the dev preferences, so one runs at a time on this Mac. It leaves a run it did not start alone.
3. Moves the dev preferences and the folders `~/Library/Application Support/io.laststance.MyUsage.dev` and `~/Library/Application Support/MyUsage.dev` into the run folder, so the run starts from an empty dev state.
4. Waits up to 60 s for a 3-second pause of the owner's typing and pointing, because opening the popover takes the keyboard focus.
5. Starts `<bin path>/MyUsage --show` in its own session and records its pid.
6. Ready means usable: standard error says `DEV_STORES`, the menu bar item is placed, the popover is open, and **Use Chrome Sign-In**, **Add Account** and **Connect Muse** answer through Accessibility. Otherwise it stops and names the step that failed.

It prints the run folder, `.build/verify-myusage/runs/<yyyymmdd-hhmmss>/`. Tear down with `$V cleanup`, after failed runs too.

## Doctor

`$V doctor` is read-only. Run it first whenever anything looks off. It checks these and exits non-zero on any ✘:

- the terminal may use Accessibility
- the run's pid is alive and is this checkout's dev binary
- the run said `DEV_STORES`
- it is the only development run
- its menu bar item is placed
- the run's sources, `Sources/` and `Package.swift` committed and uncommitted, are still the checkout's (otherwise `cleanup`, then `launch`)
- the installed app's pid is the one it had at launch, so nothing touched it

## Drive

Handles are accessible names, the same names VoiceOver reads. `$V tree` prints the popover's tree. A new installation shows this:

```
AXPopover
  AXGroup[AXHostingView]
    AXStaticText "MyUsage"
    AXMenuButton "More" "More" "ellipsis"                 ← the … menu
    AXScrollArea
      AXStaticText "CodeRabbit"
      AXButton "Use Chrome Sign-In"
      AXStaticText "Claude Console" "MyUsage.claude_console"
      AXButton "Add Account" "MyUsage.claude_console"
      AXStaticText "Muse" "MyUsage.muse"
      AXButton "Connect Muse" "MyUsage.muse"
    AXLink "Refresh" (off)
```

- `$V press "<name>" --shot <shot>` presses a button and prints what changed: `+` for lines the press added and `-` for lines it removed. Then it captures the popover as `<shot>.png` and `<shot>.tree.txt`. Always add `--shot` when a press's answer is the proof, because the popover clears a press's answer the next time it opens.
- `$V menu-list` prints the … menu, with `✓` before a chosen item and `(off)` after a disabled one. It closes the menu again.
- `$V menu "Reset Section Order"` chooses an item. `>` walks into a submenu.
- `$V settings [<pane>]` opens the Settings window through the … menu, or switches its pane. `$V settings-tree` prints its tree, `$V settings-press "<control>"` presses a control, `$V settings-press "<control>=<value>"` chooses in a pop-up button or sets the slider, and `$V settings-shot <name>` keeps it as evidence.
- `$V texts` prints every name and text. `$V open` and `$V close` open and close the popover.

MyUsage closes its popover whenever another app comes forward, so the owner's own clicks close it. Every command opens it again with a press of the menu bar item, as the owner would. When a `--shot` reports that the popover closed first, press again.

The recipes per feature are in [`features/README.md`](features/README.md). Read the index, then the feature file.

## Evidence

Everything goes to `.build/verify-myusage/runs/<run>/evidence/`. Cleanup keeps it, and `.build/` is git-ignored. Attach development-run and drawn PNGs to the pull request as CLAUDE.md's Pull Requests section says. Never attach the installed app's: the repository is public, and they show the owner's e-mail addresses and usage.

- `$V shot <name>` saves the popover window with its real background as `<name>.png`, and its tree as `<name>.tree.txt`.
- `$V item-shot <name>` saves the menu bar item.
- `$V log [10m]` saves this run's unified log lines as `log-<time>.txt`. They are filtered by pid, because the installed app writes to the same subsystem. A development line ends in `version=dev`.
- `$V prefs [key]` saves the dev preferences as `prefs-<key>-<time>.txt`.
- `$V snapshots` draws every state of `PopoverSnapshotTests` into `runs/snapshots-<time>/` in about 95 s. Drawn PNGs have no frosted background, so judge colours over it in a development run or in the installed app.

Proof standards:

- Take the owner's path: the menu bar item, the buttons and the … menu. Never fake a state with `defaults write` or a test-only hook.
- Capture the action and its result: the press output with its `+` and `-` lines, and the `--shot` image and tree. A final screen alone is not proof.
- Check the side effect next to what is visible: the log line (`provider`, `trigger`, `outcome`) for a press, and the preference key for a choice in the Settings window.
- A development run cannot read a real sign-in. Prove readings, ended sign-ins and errors with `snapshots` and `swift test`, and the live path only in the installed app after a release. Say which of these you used.
- Behaviour that moves (an animation or a transition) needs a video, not stills: `screencapture -V <seconds> out.mov`, then frames with `ffmpeg -i out.mov -vf fps=10 frame_%03d.png`.

## Installed app

This is step 3 of a release in CLAUDE.md, after `panda upgrade myusage --force` has put the new build in `/Applications` and opened it again.

- `$V installed doctor` shows whether the app runs, its version and build from `Info.plist`, its Developer ID signature, and the build Pandabrew installed. A ✘ on that last line means that something other than `panda` put the app in `/Applications`.
- `$V installed shot release` captures the popover with the owner's numbers.
- `$V installed log 15m` must show lines that end in `version=<the new version>`. Opening the popover writes `trigger=popover` lines when a reading was older than a minute.
- `$V installed press Refresh --shot after-refresh` writes a `trigger=refresh` line per account. A read that the opening had already started writes `trigger=popover` instead, because **Refresh** joins it.
- End with `$V installed close`. It closes the popover and gives the keyboard back to the app the owner had in front.

Its evidence goes to `.build/verify-myusage/runs/installed-<date>/evidence/`.

## Cleanup

`$V cleanup` does the following:

1. Sends SIGTERM to the run's pid only. MyUsage saves and quits on SIGTERM. If the pid is still alive after 5 s, it gets SIGKILL, but only while it is still this checkout's binary.
2. Deletes what the run wrote to the dev preferences and folders, then puts back what `launch` moved aside.
3. Gives the keyboard back to the app that was in front at launch.
4. Prints the evidence folder, which stays.

Never use `pkill MyUsage` or `killall MyUsage`: that name matches the owner's installed app too.

## Helpers

- `scripts/myusage-verify`: every command above, in Bash 3.2, the shell macOS ships.
- `scripts/myusage-ax.swift`: the Accessibility helper, `myusage-ax <pid> trusted|item|window|open|close|tree|texts|press <name>|shot <png>|menu-list|menu <path>|settings [<pane>]|settings-tree|settings-press <control>|settings-shot <png>`. `build` and `launch` compile it when the source is newer. Each of its commands that needs the popover opens it first.

## Gotchas

- The terminal app needs Accessibility and Screen Recording under Privacy & Security. Without Screen Recording, `screencapture` saves the wallpaper instead of the popover and reports no error, so look at the first PNG.
- A full menu bar, or the notch, can hide the item. `launch` then fails with "not placed": quit nothing of the owner's, report it. When the installed app's item shows and only the development run's does not, macOS keeps the item of that binary's path hidden (seen on 2026-12-29): run the harness from a `git worktree` of the same commit in another folder.
- While the owner works, `launch` and `installed` wait up to a minute before they open a popover. Each later command opens it again and takes the focus for a moment.
- `/usr/bin/log show` lags by about a second, so run `log` after the `press` output has appeared. Inside zsh, `log` alone is a shell builtin, which is why the script calls `/usr/bin/log`.
- After **Use Chrome Sign-In**, a development run reads CodeRabbit at every opening, writing `provider=coderabbit trigger=popover outcome=no_sign_in`. It sends no request, because it holds no session.
- With the theme **Classic**, **Frosted Background** and **Background Opacity** are `(off)`. They belong to Liquid Glass.
- `swift run MyUsage` started by hand is a development run too. `launch` refuses while it runs.
