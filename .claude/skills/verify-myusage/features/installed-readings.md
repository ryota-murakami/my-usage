# Readings in the installed app

After a release the owner's MyUsage in `/Applications` shows their real numbers: CodeRabbit's refill rate and daily activity, a card per Console account and a card per Muse account. Opening the popover reads the services again when a reading is older than a minute, and **Refresh** reads them at once. Every read writes one log line per account, ending in the app's version. This recipe is step 3 of a release in CLAUDE.md, and it is the only place where the installed app is driven.

## Sub-features

- `installed-build`: the app runs from `/Applications`, where Pandabrew installed it, with the new version and build and a Developer ID signature.
- `installed-open`: opening the popover shows the owner's sections, and reads when a reading is older than a minute (`trigger=popover`).
- `installed-refresh`: **Refresh** reads every service (`trigger=refresh`), and each card changes as its answer comes in.
- `installed-version`: every new line ends in `version=<the new version>`.
- `installed-settings`: **Settings → Accounts** lists the owner's connections, and **About MyUsage** shows the new version and the copyright.

## How to get to it (user POV)

- After `panda upgrade myusage --force` has installed the release build and opened it again, click the menu bar icon, then press **Refresh**.

## Driving it with myusage-verify

Preconditions:

- CLAUDE.md Release steps 1 and 2 are done, and step 3 has put the new build in `/Applications` and opened it.
- No development run is needed. `$V installed …` works without `launch`.

- **Build.** Run `$V installed doctor`. It shows `✔ the installed app runs`, the version and build from `Packaging/Info.plist`, `Developer ID Application: …`, and `✔ Pandabrew installed it: myusage <the new version>`.
- **Open.** Run `$V installed shot release`. The PNG shows the owner's sections with numbers, or each section's own step when a sign-in needs the owner.
- **Refresh.** Run `$V installed press Refresh --shot after-refresh`. The output lists what changed. The PNG shows the cards after the read.
- **Log lines.** Run `$V installed log 15m`. Each account has a line from this visit: `trigger=refresh`, or `trigger=popover` when the opening had already started that read, which **Refresh** joins. A valid sign-in reads `outcome=ready`, and every line ends in `version=<the new version>`.
- **Settings.** Run `$V installed settings Accounts`, then `$V installed settings-tree`: each connected service has a group with its accounts. Look only: the script refuses the buttons that change a sign-in. Run `$V installed menu "About MyUsage"`, and the panel shows the new version, the build number and the copyright.
- **Hand back.** Run `$V installed close`. The popover closes and the app the owner had in front gets the keyboard again.

## Gotchas

- The repository is public, and these PNGs show the owner's e-mail addresses, organizations and usage. Never attach them to a pull request or an issue. Use development-run shots and `$V snapshots` there.
- An outcome other than `ready` is a finding to report with its log code, not a reason to press **Use Chrome Sign-In**, **Add Account** or **Connect Muse** on the owner's behalf. Those read Chrome and can raise a Keychain prompt. The README's table of log codes says what each code needs from the owner.
- The script refuses **Remove …**, **Disconnect …**, **Renew Sign-In…** and **Quit MyUsage** here. They would change or drop the owner's sign-ins.
- An ad hoc signature makes a new app to macOS, and every section then asks for permission again. `installed doctor` must show the Developer ID line.
- `✘ Pandabrew has no Receipt for it` means that the app was copied into `/Applications` by hand, so `panda upgrade` would not find it. `panda install myusage --force` installs the published build over it.
