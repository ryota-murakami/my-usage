# MyUsage verification map

This folder is the maintained source for verifying what the owner sees and does in MyUsage. Read this index before you drive the app, then use the matching feature file as the recipe. `$V` is `.claude/skills/verify-myusage/scripts/myusage-verify`.

## Baseline preconditions

- A development run started by `$V launch` from this checkout, which begins from an empty dev state: no sign-in, no account and no chosen folder. It sends no request in that state.
- `$V doctor` reports every line with ✔.
- The installed `/Applications/MyUsage.app` may run next to it. It is never driven by these recipes, except in [Readings in the installed app](./installed-readings.md).
- Never drive a development run that this run did not start. `launch` refuses while one runs.

## Driving conventions

- Start every recipe from the baseline state unless its preconditions say otherwise. `$V cleanup` then `$V launch` returns to it.
- Address elements by accessible name, as `$V tree` prints them: `AXButton "Add Account"`, `AXMenuButton "More"` (the … menu) and `AXLink "Refresh"`. Never use coordinates.
- Treat every command as literal. Keep quoted names, including `…` and curly quotes, unchanged.
- Choose … menu items with `$V menu "<Item>"`, and controls of the Settings window with `$V settings-press "<Control>"` or `$V settings-press "<Control>=<Value>"`.
- Never press a button whose name starts with `Sign In to` or `Open`: it opens a page in the owner's Chrome. `$V press` refuses them.

## Proof and skip reporting

- Capture the action and the resulting state: the `$V press … --shot <name>` output with its `+` and `-` lines, plus `<name>.png` and `<name>.tree.txt`.
- Check the side effect next to the screen: the log line from `$V log` for a press, and the key from `$V prefs` for a menu choice.
- Record the feature ID and the entry point used with every artifact.
- A development run cannot hold a sign-in. Report a sub-feature that needs one, such as a reading, an ended sign-in or a card, as covered by `$V snapshots` or `swift test`, or as unverified. Never as verified live.
- Report an unreachable path with the command you ran and the precondition that was missing.
- Never report an entry point you skipped as verified through another one.

## Feature entry contract

Each feature file starts with an H1 title and one paragraph on what the owner sees. Then come exactly four H2 sections, in this order:

1. `Sub-features`: short IDs, one line each.
2. `How to get to it (user POV)`: every entry point the owner uses.
3. `Driving it with myusage-verify`: starts with `Preconditions:`, then labelled bullets that pair each action with an exact command and the observable result.
4. `Gotchas`: traps that waste a run or make it prove nothing.

## Features

- [Open the popover](./popover.md): the menu bar item, the three sections of a new installation, and closing.
- [The sections' buttons](./sign-in-buttons.md): **Use Chrome Sign-In**, **Add Account** and **Connect Muse**, their answers and their log lines.
- [The Settings window](./settings-window.md): General, Appearance and Accounts, and where each choice is saved.
- [Readings in the installed app](./installed-readings.md): the release check of version, signature, popover, Refresh and log lines.

## Not mapped yet

Add a file here when a change touches one of these:

- **Daily activity**: the chart and its fold. It needs a reading, so for now only `$V snapshots` shows it.
- **Launch at Login**, which changes macOS's login items.
