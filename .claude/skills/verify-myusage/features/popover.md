# Open the popover

The gauge-track icon in the menu bar opens a popover titled MyUsage, with a … menu at the top right, three sections and **Refresh** at the bottom. On a new installation each section explains itself and offers one button, and nothing is read until the owner presses one. Pressing the icon again, or bringing another app forward, closes the popover.

## Sub-features

- `popover-open`: a press of the menu bar item opens the popover.
- `popover-launch-show`: a launch with `--show` opens it once the menu bar has placed the item.
- `popover-new-installation`: on an empty state the sections are CodeRabbit, Claude Console and Muse, with **Use Chrome Sign-In**, **Add Account** and **Connect Muse**.
- `popover-refresh-off`: **Refresh** is off while there is nothing to read.
- `popover-toggle`: a second press of the item closes the popover.
- `popover-other-app`: another app coming forward closes it.

## How to get to it (user POV)

- Click the gauge-track icon in the menu bar.
- Open the app with `--args --show`, as after an install.

## Driving it with myusage-verify

Preconditions:

- Baseline state: a fresh `$V launch`, and `$V doctor` all ✔.

- **Launch with --show.** Run `$V launch`. It ends with `launched pid <n>` only once the popover is open and its three buttons answer.
- **Close with the item.** Run `$V close`. It prints `none`.
- **Open with the item.** Run `$V open`. It prints the popover's window id, a number.
- **New installation.** Run `$V tree`. It shows `AXButton "Use Chrome Sign-In"`, `AXButton "Add Account" "MyUsage.claude_console"`, `AXButton "Connect Muse" "MyUsage.muse"`, `AXMenuButton "More"` and `AXLink "Refresh" (off)`.
- **Proof.** Run `$V shot popover-new-installation`. The PNG shows the title, the three sections with one button each and a dimmed **Refresh**. The tree file holds the names above.
- **Menu bar item.** Run `$V item-shot item`. The PNG shows the four gauge tracks, highlighted while the popover is open.

## Gotchas

- The owner's own clicks and typing bring other apps forward, which closes the popover between commands. Every command reopens it, so a closed popover is no failure. A missing window after `$V open`, which tries three presses, is.
- **Refresh** turns on once CodeRabbit has been asked once, for example after **Use Chrome Sign-In**. Prove `popover-refresh-off` on a fresh launch.
- `--show` waits up to 3 s for the item to be placed (issue #31). A menu bar that is full or hidden behind the notch never places it, and `launch` then fails with "not placed".
- Drawn states of the popover with readings are in `$V snapshots`. The development run has no readings to show.
