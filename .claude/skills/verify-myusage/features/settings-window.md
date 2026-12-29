# The Settings window

**Settings…** in the **…** menu, or Command-Comma while the popover is open, opens one window with three panes in its toolbar. Every choice is kept in MyUsage's preferences and shown at once:

- **General**: **Launch at Login**, **Menu Bar Icon** (five pictures) and **Badge Icon When a Sign-In Ends**.
- **Appearance**: a preview of the popover's look, **Theme**, **Appearance**, **Frosted Background**, **Background Opacity**, **Gauge** and **Show Links to Each Service**.
- **Accounts**: one group per connected service, with **Remove…** or **Disconnect…** beside each account. Both ask first.

## Sub-features

- `settings-open`: the window opens once, takes the name of its pane, and opens again on the pane used last, saved as `settings-pane-v1` (`general`, `appearance` or `accounts`).
- `settings-shortcuts`: Command-Comma opens it from the popover, Command-W closes it.
- `settings-login`: **Launch at Login** follows macOS's login items, and a sentence under it says when macOS wants an approval.
- `settings-menubar-icon`: **Menu Bar Icon** swaps the menu bar item's picture at once. Saved as `popover-menubar-icon-v1` (`gaugeTracks`, `fiveBars`, `threeBars`, `pastelColor` or `rabbit`).
- `settings-badge`: **Badge Icon When a Sign-In Ends** is on at first. Saved as `popover-dims-icon-v1`.
- `settings-theme`: **Theme** is Liquid Glass or Classic. Saved as `popover-theme-v1`.
- `settings-scheme`: **Appearance** is Same as macOS, Light or Dark, for the popover and the preview. Saved as `popover-scheme-v1`.
- `settings-glass-only`: under Classic, **Frosted Background** and **Background Opacity** are off.
- `settings-opacity`: **Background Opacity** has the steps 40, 55, 70, 85 and 100 %. Saved as `popover-opacity-v1`, a fraction such as `0.55`.
- `settings-gauge`: **Gauge** is Used or Remaining. Saved as `popover-gauge-mode-v1`.
- `settings-links`: **Show Links to Each Service** is saved as `popover-shows-links-v1`.
- `settings-accounts-empty`: without any connection the pane says "No accounts yet. Connect a service in the popover."

## How to get to it (user POV)

- Open the popover, press **…** at its top right and choose **Settings…**.
- Open the popover and press Command-Comma.

## Driving it with myusage-verify

Preconditions:

- Baseline state: a fresh `$V launch`, and `$V doctor` all ✔.
- The defaults are chosen: Liquid Glass, Same as macOS, Frosted Background on, 70 %, Used, links shown, Gauge Tracks, Badge Icon on.

- **Open.** Run `$V settings`. It prints `General`, the window's title. `$V settings Appearance` prints `Appearance`, and `$V prefs settings-pane-v1` then prints `appearance`.
- **Opacity.** Run `$V settings-press "Background Opacity=0.55"`, then `$V prefs popover-opacity-v1`. It prints `0.55`.
- **Classic.** Run `$V settings-press "Theme=Classic"`, then `$V settings-shot settings-classic`. The preview is flat, without a card, and the background's two rows are dimmed. `$V prefs popover-theme-v1` prints `classic`. `$V shot popover-classic` shows the same look in the popover.
- **Glass only.** Run `$V settings-press "Frosted Background"`. It stops with `"Frosted Background" is off`.
- **Dark.** Run `$V settings-press "Appearance=Dark"`, then `$V settings-shot settings-dark`. The preview is dark whatever macOS is set to. `$V prefs popover-scheme-v1` prints `dark`.
- **Badge.** Run `$V settings General` and `$V settings-press "Badge Icon When a Sign-In Ends"`, then `$V prefs popover-dims-icon-v1`. It prints `0`.
- **Menu Bar Icon.** Run `$V settings-press "Three Bars"`, then `$V item-shot item`. The PNG shows three bars.
- **Accounts.** Run `$V settings Accounts`, then `$V settings-tree`. It holds the sentence of `settings-accounts-empty`.

## Gotchas

- Set the opacity and **Frosted Background** before **Theme=Classic**: under Classic they are off.
- **Launch at Login** of a development run would register the development binary. Leave it alone.
- A development run holds no account, so the rows of **Accounts** are in `$V snapshots` (`76-settings-accounts-*`) and, with the owner's accounts, in `$V installed settings Accounts`. The script refuses **Remove…**, **Disconnect…** and **Renew Sign-In…** there.
- The dot itself needs an ended sign-in, which a development run never has. Prove the drawing with `swift test` (`MenuBarIcon`) and look at the real item with `$V installed` only when a sign-in has really ended. Never end one to see it.
- Colours over the frosted background differ from the drawn snapshots. Judge them in a `$V shot`, not in `$V snapshots`.
- These keys live in the dev preferences only, and `cleanup` restores those. Never change a setting in the installed app without choosing the owner's value again afterwards.
