# Third-party notices

Parts of this repository follow code of other projects. Their notices are below.

## CodexBar

`Sources/MyUsage/MuseUsage.swift` and `Sources/MyUsage/ClaudeConsole.swift`, and the synthetic responses in their tests, follow two providers of [CodexBar](https://github.com/steipete/CodexBar) and those providers' tests, as they were at commit `a26ca57b518667a659d69524c473af2735069612`:

- `museai.js`: the request that muse.ai's Settings dialog sends, its headers, the patterns that find the request's id in the site's script files, and the reading of the answer.
- `claudeplatform.ts`: the requests of the Console's Billing page and the reading of the credit response.

The code was written again in Swift for MyUsage. The patterns and the field names are CodexBar's.

```
MIT License

Copyright (c) 2026 Peter Steinberger

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## SweetCookieKit

MyUsage's Chrome cookie reader is adapted from [SweetCookieKit](https://github.com/steipete/SweetCookieKit) 0.6.0, at commit `5b09b844b656713a8fb8fdaa89c94566938e8c7f`, which MyUsage used as a library before. `Sources/MyUsage/ChromeCookies.swift`, and the synthetic cookie databases in its tests, follow:

- `ChromeCookieImporter.swift` and `BrowserCatalog.swift`: where Chrome's profiles are and which folders count, the copy of the locked cookie database, the query, the `v10` decryption, the derivation of its key from the "Chrome Safe Storage" password, and the read of that item without a prompt.
- `BrowserCookieImporter.swift`: the home folders that are searched, how a cookie's domain and expiry are read, and which cookies count as expired.

The code was written again in Swift for MyUsage. It keeps no key between reads, and it reports cookies that do not decrypt.

```
MIT License

Copyright (c) 2026 Peter Steinberger

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## OpenUsage

`Sources/MyUsage/AntigravityCLI.swift` and `Sources/MyUsage/AntigravityUsage.swift`, and their synthetic test payloads, follow the Antigravity CLI provider in [OpenUsage](https://github.com/robinebers/openusage) `v0.8.2-beta.2`, at commit `a22a1cf6`:

- `AntigravityCLI.swift`: isolated `0700` per-profile `HOME` execution of `agy --version`, `agy acp --login --disable-telemetry`, and `agy usage --json`, executable discovery, `AGY_CLI_FORCE_FILE_TOKEN_STORAGE=1`, `AGY_CLI_DISABLE_AUTO_UPDATE=true`, `checkRoot`/`checkHome` filesystem checks, non-blocking 4 MiB-capped pipe draining, and `SIGKILL` + `waitid` termination.
- `AntigravityLogin.swift`: strict Google OAuth URL validation (`https://accounts.google.com/o/oauth2/(v2/)?auth` with `redirect_uri=https://antigravity.google/oauth-callback`), logged-in email parsing, and pasted code/link validation.
- `AntigravityUsageMapper.swift`: `agy usage --json` decoding for the five known buckets (`gemini-5h`, `gemini-weekly`, `gemini-argon-wtu-weekly`, `3p-5h`, `3p-weekly`), unknown/disabled bucket skipping, and Unix epoch `reset_time` handling.

The code was adapted to MyUsage's macOS 14 (`NSLock`) and `ProviderModel`/`QuotaSource` architecture.

```
MIT License

Copyright (c) 2026 Robin Ebers

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```
