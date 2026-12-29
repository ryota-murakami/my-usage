# MyUsage

MyUsage is a personal Apple Silicon menu bar app. Click its icon in the menu bar, four small gauge tracks like the bars of the app icon unless you pick another in **Menu Bar Icon**, to see, in one popover:

- **CodeRabbit**: the refill rate and the Daily activity chart of your own Personal Usage in the **laststance** organization.
- **CodeRabbit CLI**: in an independent section of its own, your rolling hourly `coderabbit` CLI review allowances (`Included` per repository) and your billing-period CLI spend, review count and reset countdown, read through `coderabbit usage --agent`.
- **Claude Console**: the API credit of your Console organizations, for every Anthropic account you add. Each grant shows what is left, the time until it ends and, in colours of their own, what today and yesterday took. The last row is the balance.
- **Muse**: how much of your weekly allowance is used, and the time until it resets.
- **Antigravity**: for **Gemini Models**, **Gemini 4 Argon** (when reported), and **Claude and GPT models**, the share left of the weekly limit and of the five-hour limit, and the time until each resets, read through Google's official `agy` CLI (`>= 1.5.22`) in the same way as [OpenUsage](https://github.com/robinebers/openusage).
- **Vercel**: for the **Laststance** team, Pro plan included credit and daily spend bar-line chart, **Vercel Marketplace** (Neon, Upstash, etc.) daily spend bar-line chart with no quota gauge, and **AI Gateway** free-tier / paid credit gauge with daily spend bar-line chart, read via Vercel's official FOCUS v1.3 Billing Charges API (`GET /v1/billing/charges`) and AI Gateway Credits API.
- **OpenAI**: the API credit balance and active credit grants (such as ChatGPT subscription-linked promotional credits and purchased prepaid credits) of your OpenAI organizations, for every OpenAI account you add. Each grant shows what is left and the time until it ends, and the last row is the total balance.

Drag any section's grip handle up or down to reorder sections in the popover, like [OpenUsage](https://github.com/robinebers/openusage). It works with Google Chrome closed, and it follows macOS Appearance unless you choose Light or Dark in **Settings → Appearance**. Up to version 1.3 it had another bundle identifier: install [1.5.0](https://github.com/ryota-murakami/my-usage/releases/tag/v1.5.0) over it first, which moves what it stored.

## Install and open

[Pandabrew](https://pandabrew.laststance.io) installs MyUsage from your Registry, the private GitHub repository that holds your builds. You need an Apple Silicon Mac on macOS 14 or later, `panda` with that Registry registered, and Google Chrome signed in to the services you want to see.

Install MyUsage and open it:

```sh
panda install myusage
open /Applications/MyUsage.app --args --show
```

`panda install` downloads the build published last, checks it against its checksum and puts `MyUsage.app` in your Applications folder. A MyUsage that is already there and that Pandabrew did not install is replaced only when you agree, and goes to the Trash. Later, `panda upgrade myusage` moves this Mac to a newer build: it quits MyUsage when you agree and opens it again.

`--show` opens the popover at once. Each section starts with one button, and nothing of a service is read before you press its button:

| Section | Its button | Sign in to this in Chrome first |
|---|---|---|
| CodeRabbit | **Use Chrome Sign-In** | `app.coderabbit.ai` |
| CodeRabbit CLI | **Connect CodeRabbit CLI** | Nothing in Chrome: install the official `coderabbit` CLI and run `coderabbit auth login` in Terminal |
| Claude Console | **Add Account** | Nothing in main Chrome: pressing **Add Account** opens MyUsage's persistent dedicated Chrome profile (install 1Password once there, then add or reconnect accounts without affecting main Chrome) |
| Muse | **Connect Muse** | `muse.ai` |
| Antigravity | **Connect Antigravity** | Nothing in Chrome: install Google's official `agy` CLI (`>= 1.5.22`), sign in with Google in your browser, and paste the code or callback link |
| Vercel | **Connect Vercel** | Nothing in Chrome: paste a Vercel API token scoped to the **Laststance** team |
| OpenAI | **Add Account** | `platform.openai.com` for the first account; pressing **Add Account** when an account is already stored opens an isolated Chrome window so existing accounts stay signed in |

At the first press of **Use Chrome Sign-In** (CodeRabbit), **Add Account** (Claude Console or OpenAI), or **Connect Muse**:

1. On macOS 27, macOS keeps other apps away from Chrome's data and does not ask, so the press ends with a "Data Access Blocked" notification, and the section says that macOS blocked MyUsage from Google Chrome's data. Press **Open System Settings** there. It opens **Privacy & Security → Files & Folders**. Turn on **Google Chrome** under MyUsage and let macOS reopen MyUsage. If you chose **Later** when macOS offered to reopen MyUsage, quit MyUsage and open it again. Then press the section's button again. Earlier versions of macOS skip this step.
2. For the three Chrome-cookie-backed buttons (CodeRabbit, Claude Console, and Muse), macOS asks for your Mac login password to let MyUsage use "Chrome Safe Storage". Choose **Always Allow**. (OpenAI reads unencrypted Chrome Local Storage and skips this step.)
3. The popover comes back with your numbers.

The prompt appears because Chrome encrypts its cookies with a key that it keeps in your Keychain, and MyUsage needs that key to read a sign-in. With **Always Allow** it does not appear again, for any of those three Chrome-cookie-backed buttons. **Allow** lets MyUsage in for one moment only, which is not enough: the section then says that permission is needed and that Allow let MyUsage in for one read only, and you press the button once more.

### Build and publish

A build needs the Xcode command-line tools with Swift 6.2 or later and a "Developer ID Application" identity in your Keychain. Build MyUsage in this repository:

```sh
swift build -c release --arch arm64 --product MyUsage
rm -rf .build/MyUsage.app && mkdir -p .build/MyUsage.app/Contents/MacOS .build/MyUsage.app/Contents/Resources
cp "$(swift build -c release --arch arm64 --show-bin-path)/MyUsage" .build/MyUsage.app/Contents/MacOS/
cp Packaging/Info.plist .build/MyUsage.app/Contents/
cp Packaging/AppIcon.icns .build/MyUsage.app/Contents/Resources/
codesign --force --sign "Developer ID Application" --options runtime --timestamp=none .build/MyUsage.app
```

Publish the build to your Registry, then move this Mac to it:

```sh
panda publish .build/MyUsage.app
panda upgrade myusage --force
```

`panda publish` names the Package `myusage` after the app and takes the Version from `Packaging/Info.plist`. With `--force`, `panda upgrade` quits the running MyUsage without asking. It puts the new build in your Applications folder, moves the earlier one to the Trash and opens MyUsage again. Your other Macs get the build with `panda upgrade myusage`.

### Signing

Sign every build with the same identity: macOS ties both Keychain permissions to the app's signature, so the next build asks for nothing. Pandabrew installs a build with the signature it was published with.

Without such an identity `codesign --sign -` signs ad hoc. Every ad hoc build is a different app to macOS, so after each one MyUsage shows "permission needed" and you press **Use Chrome Sign-In** again. The cards of the Claude Console, Muse, and OpenAI then read "The Keychain didn't release this sign-in.": press **Add Account** and **Connect Muse** again as well.

## What MyUsage reads and sends

For each of the three Chrome-cookie-backed services (CodeRabbit, the Claude Console, and Muse) MyUsage does the same three things: it takes a sign-in from Chrome's cookie store, keeps it in its own Keychain item, and sends read-only questions to that service alone.

- To take a sign-in it copies Chrome's cookie database to a folder named `myusage-chrome-cookies-…` in your temporary directory that only your account can open, decrypts in memory the cookies Chrome holds for that one service, keeps the ones named below, drops the others at once and deletes the copy. The values in that copy stay encrypted. The key for them comes from Chrome's "Chrome Safe Storage" password, which MyUsage reads from your Keychain at each read and does not keep, so a reset of that password is picked up at the next read. A folder with that name, or one named `sweet-cookie-kit-chrome-cookies-…` as earlier versions of MyUsage and some other apps name it, that an interrupted read left behind is removed at the next launch or read, once it is a minute old.
- Every Keychain item is a generic password in the login keychain with the service `io.laststance.MyUsage`. Refreshes use these copies, so Chrome can be closed. A new sign-in replaces the stored one in place, without a prompt, when MyUsage can already read the item; an item that a build with another signature wrote is deleted and added anew, as every save did before. The tests check this against a stand-in for the Keychain only, so the checks on a real Keychain in [#7](https://github.com/ryota-murakami/my-usage/issues/7) and [#14](https://github.com/ryota-murakami/my-usage/issues/14) still apply.
- When a reply sets a new value for a cookie of the stored sign-in, MyUsage keeps that value in the Keychain item and sends it from then on, so a stored sign-in lasts as long as the one in Chrome. A Console sign-in that several accounts share is renewed for all of them. A reply that deletes a cookie, or sets one that has already expired, changes nothing; a cookie whose value stays is kept anew only when its expiry moves a day or more later.
- Each service has its own connection, which reaches that service's host and no other, follows no redirect and stores no cookie and no response. It stops reading a reply after 8 MB (64 MB for Vercel's FOCUS v1.3 billing charges stream) and treats a longer one as failed.
- It never writes a cookie, Chrome's key or a response body to a log, a file or an error message.
- It sends no Apple event. macOS never asks for permission to control Chrome.

### For CodeRabbit

- It takes one cookie, `cr-session` for `app.coderabbit.ai`, and keeps it in the item with the account `cr-session`.
- It sends three read-only `GET` requests to `https://app.coderabbit.ai/trpc/`: who the session belongs to, which organization is selected, and your own usage history. The `User-Agent` is `MyUsage/<version>`.
- After your first press MyUsage looks in Chrome again by itself, without a prompt, when the session has ended and it waits for a newer one, and while **Renew Sign-In…** waits for your new sign-in.

MyUsage shows CodeRabbit numbers only for the account it first saw, in the laststance organization. A sign-in for another account, or another organization selected in CodeRabbit, hides the reading.

### For the Claude Console

- When you press **Add Account**, MyUsage opens its own persistent dedicated Google Chrome profile (`~/Library/Application Support/io.laststance.MyUsage/ChromeSignIn/ClaudeConsole`), syncs 1Password's Native Messaging manifest (`com.1password.1password.json`) when installed, clears only `claude.com`, `claude.ai`, and `anthropic.com` cookies locally from that profile's SQLite database (sending no logout request to Anthropic), and reads `sessionKey` from that profile once you sign in. It never reads main Chrome for Claude Console, and refreshes use only the Keychain.
- Every organization with API access whose billing one of those sign-ins may read becomes an account, up to eight. Each account keeps its sign-in in an item with the account `claude-console:<organization id>`, labelled "MyUsage Claude Console session".
- Preferences hold the list of accounts: the organization's id and name, the e-mail address of the sign-in, and the last numbers. They hold no cookie. Each account is read on its own: one that this version cannot read, such as one a later version wrote, is left out of the popover and kept as it is.
- It sends read-only `GET` requests to `https://platform.claude.com/api/`: `organizations` (which organizations the sign-in can see), `organizations/<id>/prepaid/credits?include_past_credits=true` (the balance and active grants), `organizations/<id>/invoices?limit=25&include_free_credits=true` (queried only when no active promotional grant remains in `promo_tranches`, to keep the current billing cycle's depleted subscription grant such as `API credit (Ultra)` visible after a credit-card top-up), and `bootstrap` (the e-mail address for the card's title, asked until it is known). After the credits it also asks `https://platform.claude.com/v1/organizations/analytics/cost` what each hour of yesterday and today cost, for the colours in the bars. The `User-Agent` is `MyUsage/<version>`.
- Install the 1Password Chrome extension once inside MyUsage's dedicated Chrome profile: the profile persists across sign-ins, so Google accounts and 1Password remain ready on every subsequent **Add Account** press while main Chrome sign-outs never revoke stored Console sessions.

These are the requests the Console's own Billing and Cost pages send. Anthropic documents only the cost, for its Admin API, and can change the others without notice. When that happens the card keeps its last reading and names the rule that broke: see [Rules and statuses of the Console and Muse](#rules-and-statuses-of-the-console-and-muse).

### For Muse

- When you press **Connect Muse** it takes the cookies Chrome holds for `muse.ai` from every Chrome profile and asks muse.ai with each. Every account muse.ai accepts gets a card, up to eight. Two profiles signed in to one account give one card, because muse.ai answers both alike; two accounts that happen to answer exactly alike would share one card too. Each account keeps its sign-in in its own item, labelled "MyUsage Muse session": the account `muse` for the first, as before, and `muse:2` to `muse:8` for the others. This press is the only moment MyUsage looks in Chrome for Muse.
- A press renews an account whose stored cookies a profile holds, or whose stored sign-in muse.ai still answers alike. A new sign-in otherwise takes the place of an account whose sign-in ended, so signing in again adds no second card, and then a free place. An account whose sign-in the Keychain does not hand over counts as ended here, because MyUsage cannot tell whose it is: that is how pressing **Connect Muse** again renews it. Any other account that no profile holds any more stays as it is.
- The sign-in of the Muse app for macOS is not used and not read. MyUsage reads the numbers of the account that is signed in at `muse.ai` in Chrome.
- Preferences hold the last numbers and no cookie.
- muse.ai has no usage API, so MyUsage sends the request that the site's own Settings dialog sends: one `POST https://muse.ai/` with the sign-in and the id of that request. muse.ai answers only requests that look like its own page's, so this request carries a desktop Chrome `User-Agent` and not MyUsage's name.
- The id changes whenever muse.ai publishes a new build. When muse.ai refuses the stored id, MyUsage finds the new one: it loads `https://muse.ai/` with the sign-in (at most 2 MB of it), reads the script files that page names without the sign-in (at most 192 of them and, when none of those names the id, at most 32 more of the Settings dialog, eight at a time, none longer than 2 MB), stops after the eight that take it past 12 MB or past one minute, and asks once more. If the id cannot be found, or muse.ai refuses the id its scripts name, the card names the rule `muse_action`, and the reads you did not ask for leave the search alone for six hours. If the network cut the search short, the card names that problem and they leave the search alone for half an hour. Meanwhile they show what that search ended with, also after a press; a card whose sign-in ended keeps saying so and keeps **Connect Muse**. **Refresh** searches at once.
- At your first press the id is not known yet. MyUsage then sends the same request once with an id that no build has: muse.ai answers a visitor it does not know with "Authentication required" whatever the id, so the answer shows whether your sign-in is accepted before any script file is read.

### For Antigravity

- Antigravity is read through Google's official `agy` CLI (`>= 1.5.22`), not from Chrome and not from Antigravity's internal desktop language server. MyUsage looks in no Chrome and no Keychain for it.
- MyUsage looks for `agy` at `~/.local/bin/agy`, `/opt/homebrew/bin/agy`, and `/usr/local/bin/agy`, and checks `agy --version` before signing in.
- Each sign-in gets its own `0700` isolated `HOME` folder under `~/Library/Application Support/io.laststance.MyUsage/Antigravity/<UUID>` and runs `agy` with `PATH=/usr/bin:/bin`, `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`, and `AGY_CLI_DISABLE_AUTO_UPDATE=true`, keeping MyUsage's Antigravity credentials isolated from your terminal CLI and the shared Keychain.
- Pressing **Connect Antigravity** runs `agy acp --login --disable-telemetry`, validates the Google OAuth link targeting `https://antigravity.google/oauth-callback`, and shows **Open Browser**, **Copy Link**, and a field to paste the resulting code or callback link. That panel stays open if the popover closes while you finish signing in in your browser.
- Once signed in, MyUsage runs `agy usage --json` immediately, when you press **Refresh**, and when you open the popover after at least five minutes (or once a shown limit's reset time has passed) — never at launch, on the 30-minute timer, or on wake, keeping unattended background polling disabled per Google's official CLI guidance (`google-antigravity/antigravity-cli#2053`).
- Preferences hold the profile UUID, optional account email reported by `agy`, and the last cards, and no OAuth token. Choosing **Disconnect Antigravity** stops any active `agy` subprocess and deletes the private profile folder before clearing preferences. If you downgrade to MyUsage 1.9.0, delete `~/Library/Application Support/io.laststance.MyUsage/Antigravity` and run `defaults delete io.laststance.MyUsage antigravity-profile-v1` as well.

### For Vercel

- Vercel is read with a team-scoped Vercel API token (`Authorization: Bearer …`) that you create at `vercel.com/account/settings/tokens` scoped to **Laststance**. MyUsage looks in no Chrome cookie store for Vercel.
- The token is stored in its own login Keychain item under service `io.laststance.MyUsage`, account `vercel`, labelled "MyUsage Vercel API token". Preferences (`vercel-profile-v1` and `vercel-reading-v1`) hold the team metadata and last rendered cards, and never the token.
- It sends read-only `GET` requests to two allow-listed HTTPS hosts only:
  - `https://api.vercel.com/v2/teams?slug=laststance` (billing cycle window, plan, and included Pro credit).
  - `https://api.vercel.com/v1/billing/charges?teamId=…&from=…&to=…` (official FOCUS v1.3 JSONL billing rows at 1-day granularity, clamped to at most 365 days, buffered up to 64 MB).
  - `https://api.vercel.com/v1/integrations/configurations?teamId=…&view=account` (best-effort list of installed Marketplace integrations such as Neon or Upstash so $0.00 vendors still appear).
  - `https://ai-gateway.vercel.sh/v1/credits?teamId=…` (AI Gateway free-tier / paid credit balance and total used).
- The `User-Agent` is `MyUsage/<version>`. Choosing **Disconnect Vercel** deletes the Keychain item before clearing preferences; if macOS refuses deletion, the card stays and says so.

### For OpenAI

- When you press **Add Account**, MyUsage reads `localStorage["oai-auth:onboard"]` directly from Chrome's unencrypted Local Storage LevelDB files (`~/Library/Application Support/Google/Chrome/<profile>/Local Storage/leveldb/`) without prompting for Chrome's "Chrome Safe Storage" Keychain password and without ever reading or rotating Chrome's `refreshToken`.
- It exchanges the `accessToken` once via `POST https://api.openai.com/v1/dashboard/onboarding/login` (`{"app":"api"}`) for an independent `sess-...` session token and stores that session in the login Keychain under service `io.laststance.MyUsage`, account `openai:<organization id>`, labelled "MyUsage OpenAI session". Up to eight organizations can be connected.
- Normal refreshes send read-only `GET` requests to `https://api.openai.com/v1/dashboard/billing/credit_grants` and `https://api.openai.com/v1/dashboard/billing/subscription` with `Authorization: Bearer sess-...` and `OpenAI-Organization: <org id>` (`User-Agent: MyUsage/<version>`), so refreshes work with Chrome closed.
- Preferences (`openai-accounts-v1`) hold only organization metadata, email address, and the last cards — never `accessToken` or `sess-...`.
- If a stored account's session ends, a refresh silently checks Chrome's Local Storage and updates the existing Keychain item non-interactively (never prompting macOS on a locked keychain, never adding unconnected organizations, and never reviving removed accounts). Accounts added solely through an isolated Chrome window have no persistent Chrome profile on disk after Chrome exits, so once expired you reconnect them by pressing **Add Account**.

### For CodeRabbit CLI

- CodeRabbit CLI is read through the official `coderabbit` CLI (`coderabbit usage --agent`), in a section separate from GitHub PR CodeRabbit Personal Usage. MyUsage looks in no Chrome cookie store, no Keychain item, and never reads or modifies `~/.coderabbit/auth.json`.
- MyUsage looks for `coderabbit` at `~/.local/bin/coderabbit`, `/opt/homebrew/bin/coderabbit`, and `/usr/local/bin/coderabbit`.
- To show repository-scoped `includedReviews` rolling 1-hour allowances (for example, subscribed organization repositories vs personal OSS repositories), MyUsage runs `coderabbit usage --agent` in up to two recently active local git checkouts with distinct GitHub remote owners (falling back to the temporary directory when none exist).
- Preferences (`coderabbit-cli-connected-v1` and `coderabbit-cli-reading-v1`) hold only whether the section is connected and the last rendered card. Choosing **Disconnect CodeRabbit CLI** clears both preferences.

## The CodeRabbit sign-in lasts 72 hours

CodeRabbit ends a web session 72 hours after you signed in, and MyUsage cannot stay signed in longer than the website does. The **…** menu and **Settings → Accounts** show when that is: "CodeRabbit: signed in until Tue 2:16 AM".

When the session has ended, the section shows your last reading dimmed, with its date, and **Sign In to CodeRabbit ↗**. The button opens the sign-in page in Google Chrome. After you signed in, MyUsage finds the new session by itself: it looks every 3 seconds for two minutes, and after that whenever you open the popover and at each background refresh.

To restart the 72 hours at a moment that suits you, choose **Renew Sign-In…** under that line of the **…** menu and confirm. MyUsage opens CodeRabbit in Google Chrome: sign out there, then sign in again. Meanwhile the section reads "Sign out of CodeRabbit in Chrome and sign in again. Waiting for the new sign-in…", your numbers keep coming from the stored sign-in, and MyUsage looks every 3 seconds, for two minutes, for a sign-in in Chrome that ends later than the stored one. Once it finds one, the menu shows the new end. If the two minutes pass first, nothing changes; choose **Renew Sign-In…** again. MyUsage sends no sign-out of its own: that round trip has not been tested by hand yet ([issue #5](https://github.com/ryota-murakami/my-usage/issues/5)).

Claude Console reads only its own persistent sign-in Chrome profile on **Add Account** and never reads main Chrome during a refresh; when a Console sign-in ends, press **Add Account** to sign in again in the dedicated Chrome window. Muse reads Chrome only inside **Connect Muse**: when a Muse sign-in ends, sign in at `muse.ai` in Chrome, then press **Connect Muse**. When a Muse press finds no sign-in in Chrome, or one that has ended, the section offers **Sign In to Muse ↗**.

While a sign-in has ended, the icon in the menu bar has a small dot in its top-right corner, and its tooltip names which sign-in ended, for example "Sign-in ended: CodeRabbit and Muse". The icon itself is not dimmed, so it never looks disabled. Its four tracks are a fixed picture, not a live reading. This covers the CodeRabbit sign-in and every Console, Muse, or OpenAI account whose card says "Sign-in ended"; with several Console or OpenAI accounts the tooltip names the account. MyUsage posts no notification. **Badge Icon When a Sign-In Ends** in **Settings → General** turns the dot off.

## Read the popover

MyUsage reads CodeRabbit, CodeRabbit CLI, Claude Console, Muse, Vercel, and OpenAI when you open the popover and a reading is older than a minute, when you press **Refresh**, and in the background every 30 minutes while the Mac is awake. Antigravity never polls on background timers or wake; it reads at sign-in, when you press **Refresh**, and when you open the popover after five minutes (or after a shown reset time passes). When the sections are taller than the screen they scroll, and the title and **Refresh** stay in place. Drag any section's grip handle vertically to reorder sections; your custom order is saved across launches and can be restored from **Reset Section Order** in the **…** menu.

### The CodeRabbit section

- **Refill rate** shows CodeRabbit's reported hourly rate. The bar shows progress through the current rate band, for example "45 out of 50 reviews used". In the highest band there is no threshold, so the card reads "84 reviews used in the past 7 days" and shows "Highest band · no threshold" in place of the bar. After a week without reviews it looks back 30 days for your organization's `0-*` base band (defaulting to `10 reviews/hour`, `0 out of 50 reviews used`) and notes "No review activity in the last 7 days" beneath the bar. When the chart counts reviews but CodeRabbit names no band, it reads "Refill rate unavailable" instead.
- **Daily activity** opens on the day with the most events across all three outcomes. The latest date wins a tie. Hover or click a bar, or focus the chart and use the arrow keys, to inspect another day. Open the date range to read its exact endpoints and time zone. Every calendar day across the declared window that CodeRabbit's history leaves out (including leading, interior, and trailing zero-review days) is drawn as a day with 0 reviews.
- The title **Daily activity** folds the chart away, so that all sections fit on a smaller screen, and unfolds it again. MyUsage remembers the choice.
- A reading older than the last read is dimmed and labelled "Last saved reading", or "Last reading from this session" when it could not be saved. A reading restored at launch looks the same until the first read of the run verifies it. The chart's labels and its date range keep full strength.
- **Open Personal Usage ↗** opens the official page in Google Chrome. **Open Claude Console ↗**, **Open Muse ↗**, and **Open OpenAI Billing ↗** open their pages in Google Chrome, while **Open Vercel Usage ↗** and **Install CodeRabbit CLI ↗** / **Install Antigravity CLI ↗** open in your default browser. **Show Links to Each Service** in **Settings → Appearance** hides or shows section links.

### The CodeRabbit CLI section

- Shows one card for your `coderabbit` CLI session, independent of GitHub PR CodeRabbit Personal Usage.
- **Included (`<owner>/<repo>`)** rows show each discovered repository's rolling hourly review allowance and reset countdown (or `1h window` while full and unused).
- **Period spend**, **Spending cap** (shown as a gauge when user-scoped and active), **Period reviews**, and a live **Period resets** countdown summarize your billing-period CLI usage, followed by any available prepaid or legacy CLI credits.
- **Disconnect…** beside CodeRabbit CLI in **Settings → Accounts** clears the connection and saved card without touching `~/.coderabbit/auth.json`.

### The Claude Console section

- There is one card per account. Its title is the e-mail address of the sign-in, or the organization's name while the address is not known. Two organizations under one address carry their names on a line of their own under it; where a name is missing or two of them share it, a part of the organization's id is added there. When a subscription granted the credit, the card carries the plan's name, for example "Ultra".
- Each grant has one row: its name, a bar for the share that is used, what is left, and the time until it ends, for example "API credit (Ultra) · $200.00 left · 16d 8h". A long name takes a second line. Credit that came with a subscription is listed first, the grant that ends soonest at the top, then credit you bought, then subscription grants that are used up. Grants that have ended, and credit you bought that is used up, are left out. A card shows at most six grants and counts the rest as "More grants".
- The bar of a grant shows today's spend in magenta and yesterday's in aqua, beside the blue of what went before. Point at the row, or let VoiceOver read it, for the two amounts and the time until which the Console had counted. A day runs from midnight to midnight in your Mac's time zone, not in UTC as on the Console's Cost page; the Console counts by whole hours, so where local midnight falls inside one, that hour belongs to the day it began in. The Console counts with a delay, typically up to 4 hours and at times 24.
- The amounts are those of the whole account, because the Console does not say which grant paid. The colours are laid out as if the credit that pays now had paid first and a used-up grant the rest, so on the day a grant runs out the split between two bars is an estimate. A grant given today shows no spend of yesterday.
- When the cost cannot be read, the bars keep one colour and everything else stays. The next read asks again.
- The countdown of a grant turns orange in its last 72 hours while it still has credit: unused credit goes when the grant ends.
- The last row is **Balance**, the figure the Billing page calls your credit balance, which leaves credit from a subscription out. When you owe money it reads **Unpaid balance**.
- A read asks for all accounts at the same time, and each card changes as soon as its own answer is in, so a slow account does not hold back the others. Accounts that share one sign-in are asked one after another, because a cookie the Console renews for one of them is kept for all of them.

### The Muse section

- There is one card per account, titled with its plan, for example "Free plan". Two cards of one plan carry their place as well, for example "Free plan · 2".
- **Weekly** shows the share of the weekly allowance that is used and the time until it resets, for example "9% used · 3d 2h". The bar turns orange from 70 % and red from 90 %.
- **Tokens left** appears for plans for which muse.ai names that number.
- **Additional tokens**, or muse.ai's own name for them, appears when you bought tokens on top of the plan: what is left, for example "1.5B tokens left", and a bar for the share that is used. muse.ai keeps them apart from the weekly allowance, so the row has no countdown. When muse.ai words no amount, the row shows the balance in dollars. MyUsage reads these numbers as CodexBar does; no answer of an account with such tokens has been compared yet, and without them the card has no such row.

### The Antigravity section

- There is one card per reported group of models: **Gemini Models** (Weekly and 5-hour), **Gemini 4 Argon** (Argon Weekly, when reported), and **Claude and GPT models** (Weekly and 5-hour). Unknown or disabled buckets from `agy usage --json` are skipped.
- Each row shows the share used or left (following **Gauge** in **Settings → Appearance**) and the time until the limit resets, for example "41% left · 4d 5h" in **Remaining** mode or "59% used · 4d 5h" in **Used** mode. The bar turns orange from 70 % used (30 % left) and red from 90 % used (10 % left). Its gauges are green. Unused five-hour windows whose `reset_time` is absent or the Unix epoch (`1970-01-01T00:00:00Z`) show a `5h window` badge until the rolling timer starts.
- Antigravity never polls on unattended background timers. Opening the popover refreshes it after five minutes (or once a shown reset time passes), and pressing **Refresh** runs `agy usage --json` immediately. If `agy` is missing or older than `1.5.22`, the card keeps its last reading, dimmed, and asks to install Antigravity CLI `1.5.22` or later. If the CLI sign-in has ended, press **Connect Antigravity** to sign in again.
- **Disconnect…** beside Antigravity in **Settings → Accounts** stops any running `agy` process, deletes the private profile folder, and forgets the saved numbers. It is one row, whatever the number of cards.

### The Vercel section

- There are three cards for the **Laststance** team:
  - **Laststance**: Pro plan included credit gauge (e.g. `$20` monthly credit, remaining amount, reset countdown), subscription/overage summary, and daily spend bar-line chart.
  - **Vercel Marketplace**: no quota gauge — displays actual spend for installed Marketplace vendors (such as **Neon** and **Upstash**) as an auto-scaled colored bar-line chart sized to real spend, with hover/click/arrow-key day inspection.
  - **AI Gateway**: free-tier (`$5` free credit) or paid credit gauge, paired with a colored daily spend bar-line chart.
- **Disconnect…** beside Vercel in **Settings → Accounts** deletes the Keychain token and saved cards.

### The OpenAI section

- There is one card per OpenAI organization (up to eight). Its title is the e-mail address of the sign-in (or the organization's title when no address is reported), with a **Tier N** or plan badge from `subscription` when available. Duplicate titles show the organization title (or 4 characters after `org-`) on a subtitle line underneath.
- Each active credit grant with remaining credit appears as a mint gauge (`ChatGPT credit`, `Purchased credit`, or `Promotional credit`) ordered soonest expiry first, up to six rows (extra grants fold into **More grants**). Countdowns turn orange in the last 72 hours while credit remains.
- The last row is **Total balance** (or **Unpaid balance** when `total_available` is negative).
- Press **Remove…** beside an OpenAI account in **Settings → Accounts** to delete that organization's Keychain session and saved card.

### Cards that could not be refreshed, the menu and the settings

- A card that could not be refreshed stays, dimmed, with **Not refreshed** beside its title and, under the title, one sentence that says what to do and the date of its last reading, so that VoiceOver reads them before the amounts. One account's failure does not change another account's card.
- **Settings…** in the **…** menu, or Command-Comma while the popover is open, opens the Settings window with the panes **General**, **Appearance** and **Accounts**. It opens on the pane you used last, and every choice takes effect at once.
- **Appearance** sets the look, with a preview at the top, because the popover closes while the window is in front. **Theme** is **Liquid Glass** (each section on a translucent card, the default) or **Classic** (the flat look and background up to 1.4). **Appearance** is the same as macOS, Light or Dark. It applies to the popover; the Settings window follows macOS. **Frosted Background** blurs what lies behind the popover, and **Background Opacity** sets how much of it shows, from 40 % to 100 % in five steps; both belong to Liquid Glass, which also keeps the Console's and OpenAI's line on adding another account in the tooltip of **Add Account**. **Gauge** switches every quota bar and its percentage label across all sections between **Used** (fills up as quota is consumed, the default) and **Remaining** (drains down as quota is consumed), while keeping warning colours anchored to high usage. Each meter has a gauge as wide as its card, orange for CodeRabbit CLI, blue for the Console, violet for Muse, green for Antigravity, teal for Vercel, and mint for OpenAI. Allowance gauges turn orange from 70 % used (30 % left) and red from 90 % used (10 % left), and a credit's countdown turns orange in its last 72 hours.
- **General** has **Launch at Login**, which starts disabled on a new installation, **Menu Bar Icon** and **Badge Icon When a Sign-In Ends** (on at first).
- **Accounts** lists the connections MyUsage holds, one group per service, and says which sign-in has ended. **Remove…** or **Disconnect…** beside an account asks first, then deletes that account's Keychain item and its saved numbers, and a read that is on its way sends nothing more with that sign-in. With several Muse accounts, **Disconnect All Muse Accounts…** forgets them together. CodeRabbit's row also has **Renew Sign-In…** while its sign-in lasts (see [The CodeRabbit sign-in lasts 72 hours](#the-coderabbit-sign-in-lasts-72-hours) and [Another CodeRabbit account](#another-coderabbit-account)). While a press of **Add Account** or **Connect Muse** runs, its service's buttons are off, because the press could store the account again. If macOS does not let MyUsage delete the item, nothing is removed and the pane says so: press the button again, and allow the change if macOS asks. You add accounts in the popover.
- The **…** menu itself has "CodeRabbit: signed in until …" with **Renew Sign-In…** under it while a sign-in is stored, **Reset Section Order**, **Settings…**, **About MyUsage** with the version, and **Quit MyUsage**. The usual shortcuts work in the popover and the windows, such as Command-V in the field for an API token and Command-W for a window.
- **Menu Bar Icon** picks the picture of the menu bar item, each shown beside its name: **Gauge Tracks** (four faint tracks with solid levels, the default), **Five Bars** (the app icon's five bars), **Three Bars** (three bold bars), **Pastel Color** (Five Bars in the app icon's blue, sage and apricot) or **Rabbit** (the `hare.fill` rabbit of earlier versions). The item changes at once and keeps the choice after a relaunch. Every picture carries the dot of an ended sign-in. Pastel Color is the only one macOS does not tint, so it keeps its colours on a light or dark menu bar and when pressed, and its dot follows the menu bar's look.

## States and log codes

Every read writes one line per account to the unified log. Read the last ten minutes with:

```sh
/usr/bin/log show --last 10m --info --predicate 'subsystem == "io.laststance.MyUsage"'
```

The full path matters in zsh, where `log` alone is a command of the shell itself.

A line looks like `provider=coderabbit trigger=refresh outcome=ready duration_ms=412 request_id=… version=1.16.0`.

- `provider` is `coderabbit`, `coderabbit_cli`, `claude_console`, `muse`, `antigravity`, `vercel`, or `openai`. A Console, Muse, or OpenAI line adds `account=<number>`, the card's position in its section counted from 1. A line about a press that settled no account, or about a sign-in that a press could not check, has no such number. No line holds an e-mail address, an organization's name or id, or anything of a sign-in.
- `trigger` is one of `scheduled`, `popover`, `refresh`, `sign_in`, `remove`, `waiting` and `renew`. `sign_in` is a press of a section's connect or add-account button. `remove` is a **Remove…** or **Disconnect…** that the Keychain refused: it is the only removal that writes a line, with `outcome=unexpected` and `error=keychain:delete:<number>`. `renew` is a look for the new sign-in of **Renew Sign-In…**; a look that finds no session in Chrome ending later than the stored one writes no line, and neither does one that cannot read Chrome, unless that needs your permission.
- `outcome` is one of the log codes below. The Console, Muse, and OpenAI write `ready`, `no_sign_in`, `sign_in_expired`, `permission_needed`, `chrome_data_blocked`, `format_changed`, `unavailable`, `offline` and `unexpected`.
- `cost=<name>` stands on a Console line with `outcome=ready` when the balance was read and the cost of today and yesterday was not. The name is `console_cost`, `no_data` when the Console has not counted these days yet, `offline`, an HTTP status or one of the [statuses](#rules-and-statuses-of-the-console-and-muse) of a refused sign-in. It ends no sign-in, and a `429` here makes no read wait.

A reply of CodeRabbit that is more than a plain answer writes a line of its own, such as `provider=coderabbit reply=session.getUser status=401 code=UNAUTHORIZED cookie=kept`. It tells which request ended a sign-in, and whether CodeRabbit had just sent a new cookie (`renewed`, `renewed_without_end` or `cleared`) or new tokens (`rotated=true`). `message` is there only when the error's message is a code itself. The line holds codes and numbers only.

The table describes CodeRabbit's section. For the Console, Muse, and OpenAI the same code means the same thing, the card or its section says what to do, and their rule names and statuses have [their own tables](#rules-and-statuses-of-the-console-and-muse).

| Log code | What the popover shows | What it means | What to do |
|---|---|---|---|
| `ready` | Your numbers | A verified reading was shown and saved. | Nothing. |
| `no_sign_in` | "No CodeRabbit sign-in was found in Chrome." | Chrome holds no usable CodeRabbit sign-in, and MyUsage has not seen your account yet. | Press **Sign In to CodeRabbit ↗** and sign in in Chrome. |
| `sign_in_expired` | The last reading, dimmed | The 72 hours ended and Chrome holds no newer sign-in. | Press **Sign In to CodeRabbit ↗** and sign in in Chrome. |
| `permission_needed` | The last reading, dimmed | macOS did not release the "Chrome Safe Storage" key, or would have had to ask. This also follows an install signed ad hoc. | Press **Use Chrome Sign-In** and choose **Always Allow**. |
| `chrome_data_blocked` | Where to allow the access and, when there is one, the last reading, dimmed | macOS refused MyUsage's read of Chrome's data folder. macOS 27 does this without asking, until you allow it. While the access is blocked MyUsage does not read by itself, because a read cannot work before you allow it. | Press **Open System Settings** and turn on **Google Chrome** under MyUsage in Files & Folders. If System Settings does not open, the popover gives the whole way: Privacy & Security → Files & Folders. Then quit MyUsage and open it again, which works in every case, because macOS may keep its refusal until then: let macOS reopen it, or, if you chose **Later**, quit it from its **…** menu and open it yourself. If **Use Chrome Sign-In** appears then, under "Already turned on Google Chrome?", press it. If MyUsage has no **Google Chrome** switch there, or it is on and the message stays after MyUsage reopened, the folder's own permissions refuse the read: check that your account can open `~/Library/Application Support/Google/Chrome`, then press **Refresh**, or **Use Chrome Sign-In** under **Open System Settings** if the popover shows it instead. |
| `different_account` | No reading, and the step for the case | Chrome is signed in to another account, another organization is selected in CodeRabbit, or the first **Use Chrome Sign-In** found two accounts. When macOS also blocks Chrome's data, the popover says so: MyUsage could not look there for a sign-in that passes. | Sign in to your own account in Chrome, switch to laststance in CodeRabbit, or sign out of the account that is not yours, as the popover says. Then press **Refresh**. If the popover also offers **Open System Settings**, turn on **Google Chrome** under MyUsage there as for `chrome_data_blocked`. |
| `format_changed` | The last reading, dimmed, and the rule's name | A response broke a rule. The line adds `rule=<name>`, for example `band_label`, `current_record_date` or `day_total`. A `current_record_date` alone may be CodeRabbit's day totals lagging behind its events: it shows as `unavailable` and MyUsage reads again a minute later. Only a second one in a row shows here. | Update MyUsage. Report the rule's name if no update exists. |
| `unavailable` | The last reading and a warning | CodeRabbit refused or was busy. The line adds `status=<HTTP status or tRPC code>`, or `status=current_record_date` while CodeRabbit's numbers are still being updated (see `format_changed`). After a 429 the background reads pause for as long as CodeRabbit asks, at most 60 minutes. A read that had seen another account or organization before the 429 shows `different_account` for that time instead. | Press **Refresh** later. |
| `offline` | The last reading and a warning | The request did not reach CodeRabbit within 20 seconds, or the read took more than 30. | Check the connection, then press **Refresh**. |
| `unexpected` | "MyUsage hit an unexpected error." and the last reading, dimmed | Chrome's cookie store, Chrome's Local Storage, or MyUsage's Keychain item could not be read or written. The line adds `error=<name>`: `chrome:load_failed` means Chrome's cookie store or Local Storage could not be read, `chrome:decrypt` means Chrome holds the sign-in's cookie but MyUsage could decrypt none of its copies with the key from the "Chrome Safe Storage" password of that moment, which happens when that password was reset or deleted after Chrome wrote the cookie, `chrome:unsupported_encryption` means Chrome encrypted every matching sign-in cookie with a version prefix MyUsage cannot decrypt (such as Chrome 158/159+ `v11`), `chrome:folder_unreadable` means Chrome's data folder could not be listed for a reason other than a refused read, for example a disk error, `chrome:profile_in_use` means MyUsage's dedicated sign-in Chrome window stayed open and locked past the 5-second wait, `chrome:cookie_clear_failed` means MyUsage could not delete previous Anthropic cookies or checkpoint SQLite WAL in its persistent sign-in profile, `keychain:missing` means MyUsage's own Keychain item was not found during silent recovery, and `keychain:<operation>:<number>` names the Keychain operation (`read`, `add`, `update` or `delete`) on MyUsage's own item and the macOS status it returned. | Press **Refresh**, or **Use Chrome Sign-In** if the popover shows that button instead. If `chrome:profile_in_use` or `chrome:cookie_clear_failed` appears, close MyUsage's sign-in Chrome window and press **Add Account** again. If `chrome:load_failed` stays, update MyUsage. If `chrome:decrypt` stays, quit Chrome, open it again and sign in to the service again, then press **Refresh** or the section's button: MyUsage reads the key anew at every read. If it still stays, update MyUsage. If `chrome:unsupported_encryption` stays, update MyUsage. If `chrome:folder_unreadable` stays, check that `~/Library/Application Support/Google/Chrome` opens in Finder. If a `keychain:` error stays, delete the item `io.laststance.MyUsage` with the account `cr-session` in Keychain Access and press **Refresh**, or **Use Chrome Sign-In** if the popover shows that button instead. |
| `superseded` | No change | The stored sign-in changed while this read was running, so the read wrote nothing. | Nothing. |
| `cancelled` | No change | You pressed **Use Chrome Sign-In** while a background read was running; that read was dropped. | Nothing. |
| `cache_write_failed` | Your numbers and a warning | The reading is on screen, but preferences could not be written. | Check free disk space, then press **Refresh**. |
| `cache_marker_unavailable` | Your numbers and a warning | The reading is on screen, but MyUsage cannot write to its Application Support folder. | Make `~/Library/Application Support/io.laststance.MyUsage` writable. |

## Rules and statuses of the Console and Muse

With `format_changed` the card reads "… changed its data. MyUsage needs an update. Rule: …", and the log line adds `rule=<name>`. Neither service documents the data MyUsage reads, so a rule can break on any day. The card keeps its last reading until MyUsage is updated.

| Rule | Service | What MyUsage did not find |
|---|---|---|
| `console_organizations` | Claude Console | A list of organizations. |
| `console_organization_id` | Claude Console | A usable id for an organization that has API access. |
| `console_credits` | Claude Console | The balance and the grants as one record. |
| `console_amount` | Claude Console | A balance that is a whole number. |
| `console_currency` | Claude Console | A currency of three letters. A balance without a currency is read as US dollars. |
| `console_exponent` | Claude Console | A number of decimal places from 0 to 4. |
| `console_tranches` | Claude Console | A list of grants. |
| `console_grant_amount` | Claude Console | A grant's granted and remaining amounts as whole numbers, with what is left of all grants together below 9 × 10¹⁵ minor units. |
| `console_cost` | Claude Console | The cost of today and yesterday as a list of hours, each with a start and an amount in US dollars. It appears after `cost=` in the log only: the card stays, with bars in one colour. |
| `muse_action` | Muse | The id of the Settings dialog's request in muse.ai's script files, or one that muse.ai accepts. |
| `muse_response` | Muse | A subscription with a used share in the answer. |
| `antigravity_response` | Antigravity | A `SUCCESS` `agy usage --json` reply with at least one enabled known quota bucket and valid fractions/dates. |
| `vercel_team` | Vercel | A team record for `laststance` with a valid id and billing metadata from `GET /v2/teams`. |
| `vercel_charges` | Vercel | Valid FOCUS v1.3 JSONL charge rows with finite costs and service names from `GET /v1/billing/charges`. |
| `vercel_credits` | Vercel | Finite `balance` and `total_used` fields from `GET https://ai-gateway.vercel.sh/v1/credits`. |
| `coderabbit_cli_response` | CodeRabbit CLI | A `status` (`phase: "usage"`) NDJSON payload from `coderabbit usage --agent` with valid counts. |
| `openai_login` | OpenAI | A valid `sess-...` session token and organization list from `POST /v1/dashboard/onboarding/login`. |
| `openai_credits` | OpenAI | A finite, in-bounds `total_available` balance and valid grant container from `GET /v1/dashboard/billing/credit_grants`. |
| `openai_grant_amount` | OpenAI | Non-negative, finite, in-bounds `grant_amount` and `used_amount` values on an OpenAI credit grant. |

With `unavailable` the log line adds `status=<HTTP status>`, or one of these names:

| Status | Service | What it means | What to do |
|---|---|---|---|
| `billing_denied` | Claude Console, OpenAI | The sign-in can see the organization and may not read its billing. The card reads "This sign-in cannot read billing." | Ask the organization's owner for billing access, or remove the account in **Settings → Accounts**. |
| `no_api_organization` | Claude Console, OpenAI | **Add Account** found a sign-in and no organization with API access whose billing it may read. | Create an organization at `platform.claude.com` or `platform.openai.com`, or sign in to the account that has one. |
| `account_limit` | Claude Console, Muse, OpenAI | Eight accounts are stored, so **Add Account** or **Connect Muse** added no more. | Remove an account, or disconnect a Muse account, in **Settings → Accounts**, then press the button again. |
| `cli_missing` | Antigravity, CodeRabbit CLI | MyUsage could not find `agy` (`>= 1.5.22`) or `coderabbit` at `~/.local/bin`, `/opt/homebrew/bin`, or `/usr/local/bin`. | Install the CLI (and run `coderabbit auth login` for CodeRabbit CLI), then press the section's button or **Refresh**. |
| `cli_failed` | Antigravity, CodeRabbit CLI | The CLI exited non-zero, produced an invalid OAuth link, overflowed the pipe cap, or profile setup failed. | Press the section's button or **Refresh** to try again. |
| `too_large` | Vercel | A FOCUS v1.3 billing charges reply exceeded the 64 MB buffer cap. | Press **Refresh** later, or inspect usage with `vercel usage --scope laststance`. |
| `challenge` | Claude Console, Muse, OpenAI | The service's network answered with a check for robots, not with data. It says nothing about your sign-in. | Press **Refresh** later. Opening the site in Chrome changes nothing MyUsage sends, because a refresh uses the sign-in MyUsage stored. |
| `429` | Claude Console, Muse, OpenAI | The service asked MyUsage to slow down. The reads you did not ask for wait as long as the service says, at most 60 minutes. For Muse a 429 on its page or on a script file counts too. A read that gets the numbers ends the wait. | Nothing, or press **Refresh** later. |
| `403` | Claude Console, Muse, OpenAI | The service refused the request itself, and not in the way it refuses a sign-in that has ended. It says nothing about your sign-in. | Press **Refresh** later. If it stays, MyUsage needs an update: compare the popover with the service's own page. |
| `http_401` | Claude Console | With `sign_in_expired`: `platform.claude.com` rejected the stored `sessionKey` with HTTP 401. | Press **Add Account** to sign in again in MyUsage's dedicated Chrome profile. |
| `session_invalid` | Claude Console | With `sign_in_expired`: `platform.claude.com` returned HTTP 403 `account_session_invalid` (the session was revoked on Anthropic's server). | Press **Add Account** to sign in again in MyUsage's dedicated Chrome profile. |
| `session_forbidden` | Claude Console | With `sign_in_expired`: `platform.claude.com` refused both `/prepaid/credits` and `/api/organizations` with HTTP 403 JSON. | Press **Add Account** to sign in again in MyUsage's dedicated Chrome profile. |
| `expired_locally` | Claude Console | With `sign_in_expired`: the stored `sessionKey` cookie's expiry date passed or its Keychain payload could not be decoded. | Press **Add Account** to sign in again in MyUsage's dedicated Chrome profile. |
| `missing_secret` | Claude Console | With `sign_in_expired`: no Keychain item existed for this stored Claude Console organization. | Press **Add Account** to sign in again in MyUsage's dedicated Chrome profile. |

With `offline` a request did not reach the Console, Muse, or OpenAI within 20 seconds, or an Antigravity `agy` CLI call timed out (5 seconds for `--version`, 30 seconds for `usage --json`, 600 seconds for interactive login). The Console's request for the cost of today and yesterday has 10 seconds. During an **Add Account** press each request has 10 seconds, and once 45 seconds have passed, not counting the time at the macOS prompt, the press checks no further sign-in or organization.

With `unexpected` the line adds `error=<name>` as in the table above. `keychain:locked` means macOS would have had to ask before it released the stored sign-in: the login keychain is locked, or a build signed ad hoc wrote the item and a later build may not read it. The card reads "The Keychain didn't release this sign-in." Unlock the login keychain and press **Refresh**, or press **Add Account** or **Connect Muse**, which read the sign-in from Chrome again and store it anew.

## Wait for a CLI review

Coding agents that run `coderabbit review` in a loop can wait for the CLI's hourly allowance instead of failing on it.

### The wait command

```sh
./Scripts/wait-for-coderabbit-review.sh --help
```

It runs `coderabbit usage --agent` in the current folder and exits as soon as the CLI has a review left in that repository. Until then it waits and asks again: never longer than the CLI says its window needs to be full again, at most 60 seconds at a time, and for at most `--timeout` seconds in all (3600 by default; 0 asks once). The timeout is checked between two runs of the CLI. It needs neither MyUsage nor the status file: the CLI is the first `coderabbit` on `PATH`.

When a review is available, standard output is one line, the number of reviews left. Notes and errors go to standard error, and each error ends with `fix:` and what to do next.

| Exit status | Code in the message | What happened |
|---|---|---|
| 0 | none | A CLI review is available. |
| 1 | `TIMED_OUT` | No review became available within the timeout. |
| 2 | `CLI_NOT_FOUND` | No `coderabbit` command is on `PATH`. |
| 2 | `REVIEWS_UNAVAILABLE` | The CLI says its reviews are not available here, for example outside a git repository. The message names the CLI's reason. |
| 2 | `CLI_FAILED` | The CLI failed, or printed no answer the command can read. |
| 2 | `UNKNOWN_OPTION` | An argument the command does not know. Nothing was run. |

## Use another account

### Another CodeRabbit account

MyUsage binds the first account it sees and never replaces it by itself. To bind another one, press **Disconnect…** beside CodeRabbit in **Settings → Accounts** and confirm. MyUsage deletes its stored sign-in, the account it is bound to and its saved reading, and starts again with **Use Chrome Sign-In**. CodeRabbit itself stays signed in, in Chrome too. Do the same before you remove MyUsage or go back to an earlier version. If macOS does not let MyUsage delete its Keychain item, nothing is removed and the pane says so: press the button again, and allow the change if macOS asks.

The same reset works without opening MyUsage: quit it from its **…** menu, then run:

```sh
defaults delete io.laststance.MyUsage confirmed-chrome-personal-owner
```

At its next start MyUsage deletes its stored sign-in and its saved reading and begins again with **Use Chrome Sign-In**.

### When MyUsage finds no Console or Muse sign-in

When you press **Add Account** or **Connect Muse** and Chrome holds no sign-in yet, MyUsage opens the service's page in Google Chrome and the section waits, showing "Waiting for your … sign-in in Chrome…". Sign in on that page, and the account appears on its own, with no second press. **Cancel** stops the wait. While it waits, MyUsage watches only for the moment Chrome saves a cookie or Local Storage update, by the files' sizes and times, and reads the sign-in itself only then, so it looks in Chrome no more than it has to and asks for no "Chrome Safe Storage" password between your sign-in steps. If you do not sign in within five minutes, the section shows "Sign in there, then press …" and a later press still works. `swift run MyUsage` reads no Chrome, so there its button shows that step at once instead of waiting.

### Two Anthropic accounts

Press **Add Account** for each Anthropic account. MyUsage opens its own persistent dedicated Chrome profile (`~/Library/Application Support/io.laststance.MyUsage/ChromeSignIn/ClaudeConsole`), syncs 1Password's Native Messaging manifest (`com.1password.1password.json`) when installed, clears only `claude.com`, `claude.ai`, and `anthropic.com` cookies locally (sending no logout request to Anthropic), and closes the window once captured while keeping your extensions and Google sessions intact. Because every newly connected `sessionKey` comes from that dedicated profile, signing out or switching accounts in main Chrome never revokes those stored Console accounts. Accounts imported from main Chrome before this release keep their original shared session until reconnected once via **Add Account** (if all eight slots are already healthy, remove one in **Settings → Accounts** or wait for an account to expire before reconnecting it). If the dedicated profile's local cookie database is ever corrupted, delete `~/Library/Application Support/io.laststance.MyUsage/ChromeSignIn/ClaudeConsole` to reset it without affecting any Keychain accounts.

A press never removes an account. To drop one, press **Remove…** beside it in **Settings → Accounts**. With eight healthy accounts, **Add Account** reports the limit without opening Chrome; if any stored account has ended, **Add Account** opens the dedicated profile to reconnect it.

### Muse connection

Once Muse has fetched data, **Connect Muse** stays hidden until the sign-in ends or needs Keychain recovery. To drop a Muse account, press **Disconnect…** beside it in **Settings → Accounts**.

## Develop and verify

```sh
swift test
swift run MyUsage
```

`swift run MyUsage` is not the installed app, so it never reads Chrome's cookie store, Chrome's Local Storage, or the Keychain. It prints `DEV_STORES` on standard error, keeps its sign-ins in memory and uses separate preferences. Its Chrome buttons therefore find no sign-in, and **Connect Antigravity** finds no Antigravity. Only the installed `MyUsage.app` reads your real sign-ins.

The tests use synthetic responses and fakes for Chrome, the Keychain and the network, so green tests do not show that a service still answers in the shape MyUsage expects. For a live check compare the popover with each service's own page:

- CodeRabbit: open **Personal Usage** on the official site and compare the rate, band count, date interval and each selected day's three outcomes.
- Claude Console: open **Settings → Billing** at `platform.claude.com` and compare the balance, and each grant's name, remaining amount and end date. For today's and yesterday's spend open **Spending & usage → Cost**, whose days are UTC days.
- Muse: open **Settings → General → Usage** in Muse and compare the plan, the used share and the reset date.
- Antigravity: run `agy usage --json` in a terminal (or compare with OpenUsage) and compare each group's weekly and five-hour share left and reset time.
- Vercel: run `vercel usage --scope laststance --format json` (or open **Usage** for Laststance on `vercel.com`) and compare the Pro included credit left, Marketplace vendor spend, and AI Gateway credits/spend.
- OpenAI: open **Settings → Organization → Billing** at `platform.openai.com` and compare the API credit balance, each credit grant's remaining amount and expiration date, and the usage tier badge.

To see the popover in every state and the panes of the Settings window without a sign-in, draw them to PNG files:

```sh
MYUSAGE_SNAPSHOT_DIR=/tmp/myusage-shots swift test --filter PopoverSnapshotTests
```

The wait command's contract runs it with a fake `coderabbit`, `sleep` and `date`, so no real CLI runs and no check waits:

```sh
./.github/scripts/wait-for-review-contract.sh
```

CI also fails when the app's first name comes back, in a tracked file or in a path. The check reads that name from the history, so it needs a clone with all of it:

```sh
./Scripts/first-name.sh --self-test
```

`--app .build/MyUsage.app` looks in a built app too.

## Release

1. Raise the version and the build number in `Packaging/Info.plist` and merge that to `main`.
2. Create the release `v<version>` on GitHub. Nothing is built there: CI runs the tests and the checks above.
3. Build on your Mac, publish the build to your Registry and install it with Pandabrew, as in [Build and publish](#build-and-publish).

## Credits

The readers of Muse and of the Claude Console follow two providers of [CodexBar](https://github.com/steipete/CodexBar), which is MIT-licensed: the request muse.ai's Settings dialog sends, the patterns that find its id, and the reading of the Console's credit response.

MyUsage's Chrome cookie reader is adapted from [SweetCookieKit](https://github.com/steipete/SweetCookieKit) 0.6.0, Copyright (c) 2026 Peter Steinberger, which is MIT-licensed: where Chrome's profiles are, the copy of the cookie database, and the decryption of Chrome's cookies with the key from "Chrome Safe Storage".

The Antigravity CLI runner, isolated per-profile `HOME` layout, Google OAuth link validation, and `agy usage --json` bucket mapper follow [OpenUsage](https://github.com/robinebers/openusage) `v0.8.2-beta.2` (commit `a22a1cf6`), which is MIT-licensed.

[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) has all notices.
