# Gauge

A native macOS menu-bar dashboard for Gemini / Google Cloud quota and spend,
built in pure **Swift 6** (`AppKit` + `SwiftUI`) with **zero third-party
dependencies**. Click the tray icon and see, without opening anything else:
Antigravity plan and model pools (5 h / weekly), Gemini CLI calls today,
BigQuery credit burn, Colab compute units, Flow video credits, Command Code, and
Open Design plans.

> Forked from [abcdlsj/gauge](https://github.com/abcdlsj/gauge) and rewritten as
> a single-process native macOS 13+ application (~2.3 MB bundle, ~23 MB memory,
> zero background UI timers or browser subprocesses) while preserving 100%
> feature parity and byte-level compatibility with existing `quota.db` and
> `gauge.key` data.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/popover-dark.png">
    <img src="docs/popover-light.png" width="372" alt="Gauge popover: Google AI Ultra plan, Antigravity Gemini and Claude pools, Flow credits, Colab units, Command Code and Open Design plans">
  </picture>
</p>

Collectors poll upstream on a quiet schedule and persist snapshots to an
embedded SQLite database (backed by a write-through memory cache); the popover
renders directly from memory, stops all UI timers when hidden, and suspends
unconfigured collectors so idle CPU and disk writes stay near zero.

## Install

Download `Gauge-x.y.z-macos-universal.dmg` from
[Releases](https://github.com/Lyears/gauge/releases), open it and drag **Gauge**
onto the **Applications** shortcut in the window. The bundle is ad-hoc signed,
not notarised: on first launch use right-click → Open, or

```sh
xattr -dr com.apple.quarantine /Applications/Gauge.app
```

Requires macOS 13+. Universal releases carry both Apple Silicon and Intel slices;
a `.zip` of the same bundle sits next to the `.dmg`.

## Where the data lives

| What | Path |
| --- | --- |
| Database | `~/Library/Application Support/Gauge/quota.db` (+ `-wal`, `-shm`) |
| Encryption key | `~/Library/Application Support/Gauge/gauge.key` (0600, AES-256-GCM) |

Everything Gauge produces stays in that folder: quota snapshots, run state, an
activity log, and settings — anything token-, cookie-, key-, secret-, json-,
password-, or webhook-shaped is encrypted at rest (`enc1:` AES-256-GCM) before
it is written. There is no server, no telemetry, no analytics.

Read-only, never modified: the Antigravity IDE's `hub_*.json` discovery file
(under `~/.gemini/antigravity/daemon`, or the older `~/.gemini/antigravity-ide`,
`~/.antigravity` and `~/.config/antigravity` layouts),
`~/.config/gcloud/application_default_credentials.json`, and Chrome's `Cookies`
/ `Local State` (copied to a `0700` temp directory for the read, then deleted).
Gauge does not read the Antigravity or `agy` credential: not the Keychain item,
not `agy`'s token file.

## Which Antigravity versions

The local reading needs Antigravity 2.x, whose language server writes
`hub_<port>.json`. Gauge reads no client credential of any version: not
`state.vscdb` or `~/.gemini/oauth_creds.json` from older releases, and not the
Keychain item or token file that Antigravity 2.x and `agy` keep now. Without the
IDE running, only accounts signed in to Gauge itself report.

## What it collects

| Provider | Cadence | Source |
| --- | --- | --- |
| Antigravity | 5 min | account 1: the IDE's own local language server, else the Cloud Code API with Gauge's sign-in; accounts 2–3: Cloud Code API with Gauge's sign-in |
| Cloud Monitoring | 10 min | `api/request_count` — Gemini CLI calls today (Pacific) and paid API calls (10 m) |
| GCP billing | 6 h | BigQuery billing export, incremental over `_PARTITIONTIME` |
| Colab | 30 min | `clients6.google.com` GetUserInfo — compute units, accelerator classes |
| Google Flow | 30 min | VideoFx GetCredits — video credit balance and reset date |
| Command Code | 5 min | `/alpha/billing/credits` — 5-hour and weekly plan windows, credits; key from settings or `~/.commandcode/auth.json` (up to 3 slots) |
| Open Design | 5 min | workspace billing preflight — Design Plan windows, USD balance; control key from settings or `~/.amr/config.json` (up to 3 slots) |

Antigravity shows up to three Google accounts side by side.

- **Account 1** is the one the IDE is signed in to. While the IDE runs, Gauge
  reads it from there and nowhere else: `hub_<port>.json` gives the pid, port,
  and CSRF token of its language server, and Gauge makes the same loopback calls
  the IDE makes. No OAuth, no credentials, no extra session. Gauge keeps the
  account's name and avatar, so it stays listed when the IDE closes.
- When the IDE is closed, or answers without quota pools (or with expired ones),
  Account 1 falls back to the Cloud Code API if you have signed in to Gauge with
  that account.
- **Accounts 2 and 3** are signed in through **Settings → + Add → Google AI
  Account** (on-demand loopback PKCE OAuth on `127.0.0.1:0` that shuts down as
  soon as sign-in completes).

## Caveats & safety

- `401` / `403` on cookie-backed collectors (Colab / Flow) records the cookie
  fingerprint and pauses automatic polling until Chrome rotates the cookie or
  you manually refresh.
- Turning Chrome cookies off and leaving the pasted cookie empty makes Colab /
  Flow `unconfigured` with zero network requests.
- Loopback calls to `127.0.0.1` (the local Antigravity IDE language server)
  always bypass proxy configuration; self-signed TLS trust is strictly scoped to
  `127.0.0.1`.
- Internal endpoints (Colab / Flow) have no stability guarantee and can change
  at any time.

Gauge is not affiliated with, endorsed by, or supported by Google.

## Settings

**Settings** provides a two-level Bento UI (Accounts + Preferences, plus per-source
Cards / Config pages) with last-run health and per-source **Refresh**. Fields
auto-save; secrets use an inline editor and cleared fields fall back to their
defaults. Missing credentials are harmless — the collector reports
`unconfigured`, suspends polling, and makes no requests.

Credentials resolve in two independent chains, because Antigravity and Cloud
APIs are often different accounts:

| Chain | Order |
| --- | --- |
| Antigravity account 1 | the running IDE (no credential) → `antigravity_refresh_token` (Gauge sign-in) |
| Antigravity accounts 2–3 | `antigravity_refresh_token_2` / `_3` (Gauge sign-in only) |
| GCP | `gcp_sa_json` → ADC service account → `gcp_refresh_token` → `google_refresh_token` → ADC user credentials |

**Settings → Preferences → Network proxy** controls upstream routing. Empty
means automatic: `HTTPS_PROXY` / `ALL_PROXY` / `HTTP_PROXY`, then the macOS
system proxy via `SystemConfiguration`, then direct. `off` / `direct` forces a
direct connection without inheriting the system proxy; any explicit proxy URL
(`http://127.0.0.1:7890`, `socks5://…`) is validated and applied to both HTTP
and HTTPS traffic. **Detect local proxy** probes common loopback ports and lists
the ones that reach Google; **Test route** checks the saved route.

Optional: `webhook_url` receives a JSON alert when a provider changes state or
hits a warning threshold; `browser_cookies` (default `chrome`) reads the local
Chrome profile via macOS Keychain (`Security.framework`).

Cards are grouped by subscription: **Google AI Ultra/Pro/Free** holds the
Antigravity Gemini and Claude pools plus Flow credits and Colab compute units
when the browser session matches that account; Command Code, Open Design, and
Google Cloud are groups of their own. Subscription and card order/visibility are
stored in `display_layout`.

## Build from source

Requires macOS 13+ with Xcode or Xcode Command Line Tools (Swift 6.0+). Zero
external packages are downloaded.

```sh
make test                 # swift test -Xswiftc -warnings-as-errors
make app                  # build/bin/Gauge.app (host arch, -Osize + strip)
make app-universal        # build/bin/Gauge.app (arm64 + x86_64 universal)
UNIVERSAL=1 make dist     # build/dist/Gauge-<version>-macos-universal.{dmg,zip}
make run-app              # build and launch build/bin/Gauge.app
```

To export deterministic `@2x` Retina UI preview screenshots (light/dark Overview,
Settings, Preferences, and Source Detail) without touching live data:

```sh
GAUGE_SCREENSHOT_DIR=/tmp/gauge-shots build/bin/Gauge.app/Contents/MacOS/Gauge
```

The app icon comes from `scripts/make_icons.py` (`build/icon/AppIcon.icns` is
committed so builds need no SVG rasteriser; run `make icons` after changing its
geometry). Menu-bar template icons are rendered natively in CoreGraphics.

## Releasing

The git tag is the version: `make dist` reads it from `git describe`, so `v0.9.9`
packages as `0.9.9`. `packaging/Info.plist` carries the same number as a
fallback and `make version-check` fails if they disagree.

```sh
# 1. bump packaging/Info.plist, commit
git commit -am "release: 0.10.0"
# 2. tag the same number and push — CI builds and publishes
git tag v0.10.0 && git push origin main v0.10.0
```

`.github/workflows/ci.yml` runs `make test` and builds/verifies the universal
`.dmg` and `.zip` on macOS on every push. `.github/workflows/release.yml`
verifies the version tag, builds the universal bundle, signs the Ed25519 update
manifest when `UPDATE_SIGNING_KEY` is configured, writes `SHA256SUMS.txt`, and
publishes the GitHub Release.

## Architecture

Gauge is macOS-only and uses Apple system frameworks exclusively (`AppKit`,
`SwiftUI`, `Foundation`, `CryptoKit`, `CommonCrypto`, `Security`, `Network`,
`SystemConfiguration`, `SQLite3`, `Darwin`):

```
Package.swift           Swift 6 package manifest (zero external dependencies)
Sources/GaugeCore       Models · AES-GCM/Ed25519/RS256 Crypto · Write-through SQLite
                        ProxyResolver · QuotaEngine · LayoutEngine · OAuthBroker · Updater · AppState
Sources/GaugeProviders  Antigravity (local + cloud) · GCP Billing & Monitoring
                        Colab · Google Flow · Command Code · Open Design · ChromeCookieReader
Sources/GaugeUI         AppKit NSStatusItem/NSPanel shell · SwiftUI Overview & 2-level Bento Settings
Sources/Gauge           Accessory app entry point & handoff lifecycle
Tests/GaugeTests        Swift Testing unit, integration, compatibility & microbenchmark suites
```
