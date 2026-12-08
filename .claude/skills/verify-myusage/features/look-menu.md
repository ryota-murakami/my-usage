# The look in the … menu

The **…** menu sets how the popover looks:

- **Theme**: Liquid Glass, translucent cards over a frosted background, or Classic, the flat look.
- **Appearance**: Same as macOS, Light or Dark.
- **Frosted Background** and **Background Opacity**: they belong to Liquid Glass.
- **Badge Icon When a Sign-In Ends**: puts a dot on the menu bar icon while a sign-in has ended.
- **Menu Bar Icon**: Gauge Tracks, Five Bars, Three Bars, Pastel Color or Rabbit, each with a small preview.

MyUsage keeps each choice in its preferences and shows it at once.

## Sub-features

- `look-theme`: **Theme > Classic** and **Theme > Liquid Glass** switch the look. The choice is saved as `popover-theme-v1`.
- `look-appearance`: **Appearance > Light**, **Dark** or **Same as macOS**. The choice is saved as `popover-scheme-v1`.
- `look-glass-only`: under Classic, **Frosted Background** and every **Background Opacity** item are off.
- `look-opacity`: **Background Opacity > 100% … 40%** is saved as `popover-opacity-v1`, a fraction such as `0.55`.
- `look-frosted`: **Frosted Background** is saved as `popover-frosted-v1`.
- `look-badge`: **Badge Icon When a Sign-In Ends** is on at first. The choice is saved as `popover-dims-icon-v1`.
- `look-menubar-icon`: **Menu Bar Icon > Gauge Tracks … Rabbit** swaps the menu bar item's picture at once. The choice is saved as `popover-menubar-icon-v1` (`gaugeTracks`, `fiveBars`, `threeBars`, `pastelColor` or `rabbit`).

## How to get to it (user POV)

- Open the popover, press **…** at its top right, and choose the item or a submenu's item.

## Driving it with myusage-verify

Preconditions:

- Baseline state: a fresh `$V launch`, and `$V doctor` all ✔.
- The defaults are chosen: Liquid Glass, Same as macOS, Frosted Background on, 70 %, Badge Icon on.

- **List.** Run `$V menu-list`. It shows `✓ Liquid Glass`, `✓ Same as macOS`, `✓ Frosted Background`, `✓ 70%` and `✓ Badge Icon When a Sign-In Ends`.
- **Opacity.** Run `$V menu "Background Opacity>55%"`, then `$V prefs popover-opacity-v1`. It prints `0.55`. Run `$V shot opacity-55`: the background lets more of the desktop through than at 70 %.
- **Classic.** Run `$V menu "Theme>Classic"`, then `$V shot theme-classic`. The PNG shows flat sections divided by lines, with no cards. `$V prefs popover-theme-v1` prints `classic`.
- **Glass only.** Run `$V menu-list`. `Frosted Background` and the five opacities end in `(off)`.
- **Dark.** Run `$V menu "Appearance>Dark"`, then `$V shot classic-dark`. The popover is dark whatever macOS is set to. `$V prefs popover-scheme-v1` prints `dark`.
- **Badge.** Run `$V menu "Badge Icon When a Sign-In Ends"`, then `$V prefs popover-dims-icon-v1`. It prints `0`, and `$V menu-list` no longer shows `✓` before the item.

## Gotchas

- Choose opacities and **Frosted Background** before **Theme > Classic**: under Classic they are off, and `menu` stops with "is off".
- The dot itself needs an ended sign-in, which a development run never has. Prove the drawing with `swift test` (`MenuBarIcon`) and look at the real item with `$V installed` only when a sign-in has really ended. Never end one to see it.
- A development run's menu bar item can sit behind the notch, out of reach. Judge **Menu Bar Icon** pictures on the installed item, and choose the owner's value again afterwards.
- Colours over the frosted background differ from the drawn snapshots. Judge them in a `$V shot`, not in `$V snapshots`.
- These keys live in the dev preferences only, and `cleanup` restores those. Never choose a look item in the installed app without choosing the owner's value again afterwards.
