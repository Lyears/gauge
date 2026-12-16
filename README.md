<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.svg">
  <img src="docs/hero-light.svg" width="880" alt="Gauge — Native Swift 6 macOS menu-bar dashboard for AI quota, pace needles, and multi-terminal token spend">
</picture>

<br><br>

<p>
  <a href="https://github.com/Lyears/gauge/releases/latest">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/download-dark.svg">
      <img src="docs/badges/download-light.svg" height="38" alt="Download .dmg">
    </picture>
  </a>&nbsp;
  <a href="CHANGELOG.md">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/changelog-dark.svg">
      <img src="docs/badges/changelog-light.svg" height="38" alt="Changelog">
    </picture>
  </a>&nbsp;
  <a href="https://github.com/Lyears/gauge/issues">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/issues-dark.svg">
      <img src="docs/badges/issues-light.svg" height="38" alt="Issues">
    </picture>
  </a>&nbsp;
  <a href="https://github.com/abcdlsj/gauge">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/upstream-dark.svg">
      <img src="docs/badges/upstream-light.svg" height="38" alt="Upstream">
    </picture>
  </a>&nbsp;
  <a href="README.zh-CN.md">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/lang-zh-dark.svg">
      <img src="docs/badges/lang-zh-light.svg" height="38" alt="简体中文">
    </picture>
  </a>
</p>

<p>
  <a href="https://github.com/Lyears/gauge/releases/latest"><img src="https://img.shields.io/github/v/release/Lyears/gauge?style=flat-square&logo=github&logoColor=white&label=RELEASE&labelColor=141619&color=FF5A1F" alt="Latest Release"></a>
  <a href="https://github.com/Lyears/gauge/stargazers"><img src="https://img.shields.io/github/stars/Lyears/gauge?style=flat-square&logo=github&logoColor=white&label=STARS&labelColor=141619&color=2F6FEB" alt="GitHub Stars"></a>
  <a href="https://github.com/Lyears/gauge/releases"><img src="https://img.shields.io/github/downloads/Lyears/gauge/total?style=flat-square&logo=icloud&logoColor=white&label=DOWNLOADS&labelColor=141619&color=12805C" alt="Downloads"></a>
  <a href="https://github.com/Lyears/gauge/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/Lyears/gauge/ci.yml?branch=main&style=flat-square&logo=githubactions&logoColor=white&label=CI&labelColor=141619" alt="CI Status"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Lyears/gauge?style=flat-square&logo=opensourceinitiative&logoColor=white&label=LICENSE&labelColor=141619&color=313740" alt="MIT License"></a>
</p>

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/popover-dark.png">
  <img src="docs/popover-light.png" width="372" alt="Gauge popover: Google AI Ultra plan, Antigravity Gemini and Claude pools with pace needles, Flow credits, Colab units, Command Code, Open Design, and interactive Antigravity Usage card">
</picture>

</div>

---

Click the menu-bar icon and see everything at a glance — without opening a browser: **Antigravity** plan and model pools (`5h` / `weekly`) with expected pace markers, **multi-terminal Antigravity token usage & estimated API cost**, **Gemini CLI** calls today, **BigQuery** credit burn, **Colab** compute units, **Google Flow** video credits, **Command Code**, and **Open Design** plans.

> Forked from [abcdlsj/gauge](https://github.com/abcdlsj/gauge) and rewritten in pure **Swift 6** (`AppKit` + `SwiftUI`) with **zero third-party dependencies** — a single native macOS 13+ process (`~3.2 MB` universal `.dmg`, `~23 MB` RSS, zero WebKit/browser subprocesses, zero hidden-window UI timers) while preserving byte-level compatibility with existing `quota.db` and `gauge.key` data.

## Highlights

- **Pure Native Swift 6, Zero Dependencies**: Single native macOS process using Apple system frameworks exclusively; collectors persist to an embedded SQLite database backed by a write-through memory cache, suspend when unconfigured, and stop all UI timers when the popover is closed.
- **Live Menu Bar & Pace Indicators**: Choose between `Icon`, `Bars` (dual frameless capsule tracks), or `Dial` (arc-over-icon) in the menu bar. Each periodic 40-segment meter shows a cutout **pace needle** for linear expected quota alongside compact inline deltas (`↑ +N% · ~Xh Ym` when burning ahead, `· -N%` when behind), plus deduplicated native macOS notifications on low quota, depletion, and reset.
- **Multi-Terminal Antigravity Usage & Estimated Cost**: Incrementally scans local and auto-discovered Remote-SSH Antigravity transcripts across `Today` (24 local hourly bars), `7d`, and `30d`. Hover any bar to live-scrub Hero cost/tokens/cache plus per-terminal and per-model breakdowns with zero height jitter, or click to pin a bucket.
- **Zero-Config Cross-Device Sync (GCS)**: Single `Cloud sync (GCS)` toggle in Preferences syncs per-device usage shards and hardware SF Symbols across Macs with automatic 3-tier auth (`local gcloud` → `LAN SSH gcloud relay` → Gauge built-in Google OAuth), cross-project existing-bucket reuse, zero-usage shard filtering, and clean remote/local cleanup when turned off.
- **Local-First Privacy**: No backend server, no telemetry, no analytics. Sensitive values are encrypted at rest with `enc1:` AES-256-GCM before hitting SQLite.

## Install

Download `Gauge-x.y.z-macos-universal.dmg` from [Releases](https://github.com/Lyears/gauge/releases), open it, and drag **Gauge** onto **Applications**. The bundle is ad-hoc signed (not notarised): on first launch use right-click → **Open**, or run:

```sh
xattr -dr com.apple.quarantine /Applications/Gauge.app
```

- Requires **macOS 13.0+** (Apple Silicon & Intel Universal).
- A `.zip` archive and `SHA256SUMS.txt` are published alongside every `.dmg`.
- See [CHANGELOG.md](CHANGELOG.md) for the full release history.

## What it collects

| Provider | Cadence | Source |
| --- | --- | --- |
| **Antigravity** | 5 min | Account 1: local IDE language server (`hub_<port>.json`), falling back to Cloud Code API if signed in; Accounts 2–3: Cloud Code API via Gauge OAuth |
| **Antigravity Usage** | Synced with refresh | Local & auto-discovered Remote-SSH Antigravity conversation transcripts (`Today` 24h / `7d` / `30d`) + optional GCS shards |
| **Cloud Monitoring** | 10 min | `api/request_count` — Gemini CLI calls today (America/Los_Angeles) and paid API calls (10 m) |
| **GCP Billing** | 6 h | BigQuery billing export, incremental over `_PARTITIONTIME` |
| **Colab** | 30 min | `clients6.google.com` `GetUserInfo` — compute units and accelerator classes |
| **Google Flow** | 30 min | VideoFx `GetCredits` — video credit balance and reset date |
| **Command Code** | 5 min | `/alpha/billing/credits` — 5-hour & weekly windows, credits (settings or `~/.commandcode/auth.json`, up to 3 slots) |
| **Open Design** | 5 min | Workspace billing preflight — Design Plan windows, USD balance (settings or `~/.amr/config.json`, up to 3 slots) |

### Multi-account Antigravity

Gauge displays up to **3 Google accounts** side by side:

- **Account 1** tracks the account currently signed in to the Antigravity 2.x IDE via `hub_<port>.json` (loopback calls to the IDE's own language server — no OAuth, no Keychain/token file reads). When the IDE is closed or returns no quota pools, Account 1 falls back to the Cloud Code API if you have signed in to Gauge with that account.
- **Accounts 2 & 3** are added in **Settings → + Add → Google AI Account** via on-demand loopback PKCE OAuth (`127.0.0.1:0`, shut down immediately after callback).

## Antigravity Multi-Terminal Usage & Cloud Sync

The **Antigravity Usage** Bento card aggregates estimated API spend, token counts, cache hit rate, call totals, terminal breakdown, and model breakdown across all your machines:

- **Interactive Inspection**: Switch instantaneously between `Today` (24 local hourly bars), `7d`, and `30d`; hover any bar to scrub the entire card in place, or click a bar to pin/unpin it.
- **Auto-Discovered Remote-SSH Terminals**: Automatically detects Remote-SSH hosts used by Antigravity / VS Code layouts (plus optional `Extra SSH hosts` in Preferences) and scans them incrementally without manual scripts. Hosts with zero usage history are kept out of Overview and never uploaded.
- **Zero-Config GCS Sync**: Toggle **Cloud sync (GCS)** under **Settings → Preferences**. Gauge resolves auth automatically in 3 tiers without exporting static service account keys:
  1. Local `gcloud` CLI
  2. Any reachable LAN SSH host with logged-in `gcloud` (via in-memory remote relay)
  3. Gauge's built-in Google OAuth (`Sign in` button shown only when no `gcloud` host is available)
- **Single-Bucket Idempotency & Clean Removal**: Scans active GCP projects to reuse any existing `*-gauge-usage` private bucket (never creates duplicates). Turning Cloud Sync off deletes only this Mac's managed shards, removes the bucket only when 0 objects remain, and clears local cloud cache.

## Menu Bar, Pace & Notifications

- **Menu Bar Display** (**Settings → Preferences → Menu bar icon → Display**):
  - `Icon` — clean monochrome template mark
  - `Bars` — dual frameless capsule tracks (5-hour + weekly remaining)
  - `Dial` — arc-over-icon live quota dial
- **Pace Ticks**: Periodic 40-segment meters draw a cutout needle showing where linear quota would sit at the current point in the reset window, paired with compact inline deltas and full hover details.
- **Usage Alerts** (**Settings → Preferences → Alerts & notifications**): Native macOS `UserNotifications` for low quota (`≤20%`), depletion (`≤1%`), and reset recovery — seeded silently on startup and deduplicated per reset cycle.

## Where the data lives & privacy

| What | Path |
| --- | --- |
| Database | `~/Library/Application Support/Gauge/quota.db` (+ `-wal`, `-shm`) |
| Encryption key | `~/Library/Application Support/Gauge/gauge.key` (`0600`, AES-256-GCM) |

Everything Gauge writes stays in that folder. Values matching token-, cookie-, key-, secret-, json-, password-, or webhook-shaped keys are encrypted at rest (`enc1:` AES-256-GCM) before storage, and truncated key files are rejected rather than silently overwritten.

**Read-only external files (never modified)**:
- Antigravity IDE discovery file `hub_*.json` (`~/.gemini/antigravity/daemon`, plus legacy paths)
- Antigravity conversation transcripts for local usage estimation
- `~/.config/gcloud/application_default_credentials.json` (when present)
- Chrome `Cookies` / `Local State` (copied into a `0700` temp directory for reading, then deleted)

Gauge never reads Antigravity or `agy` Keychain items or OAuth token files.

### Caveats & safety

- `401` / `403` on cookie-backed collectors (Colab / Flow) records the cookie fingerprint and pauses automatic polling until Chrome rotates the cookie or you manually refresh.
- Disabling Chrome cookies with no pasted cookie marks Colab / Flow `unconfigured` with zero network requests.
- Loopback calls to `127.0.0.1` always bypass proxies; self-signed TLS trust is strictly scoped to `127.0.0.1`.
- Internal endpoints (Colab / Flow) have no upstream stability guarantee.

> Gauge is not affiliated with, endorsed by, or supported by Google.

## Settings & proxy

**Settings** provides a two-level Bento UI (**Accounts** / **Preferences**, plus per-source **Cards** / **Config**) with last-run health, inline secret editors, and per-source **Refresh**.

| Credential Chain | Resolution Order |
| --- | --- |
| Antigravity account 1 | Running IDE (no credential) → `antigravity_refresh_token` (Gauge sign-in) |
| Antigravity accounts 2–3 | `antigravity_refresh_token_2` / `_3` (Gauge sign-in only) |
| GCP | `gcp_sa_json` → ADC service account → `gcp_refresh_token` → `google_refresh_token` → ADC user credentials |

**Settings → Preferences → Network proxy** defaults to automatic (`HTTPS_PROXY` / `ALL_PROXY` / `HTTP_PROXY` → macOS system proxy via `SystemConfiguration` → direct). Use `off` / `direct` to bypass system proxies, or set an explicit HTTP/SOCKS5 URL with built-in **Detect local proxy** and **Test route**. Optional `webhook_url` sends JSON alerts on state changes or threshold warnings.

## Build from source

Requires **macOS 13+** with Xcode or Xcode Command Line Tools (**Swift 6.0+**). Zero external packages are downloaded.

```sh
make test                 # swift test -Xswiftc -warnings-as-errors (50 tests / 8 suites)
make app                  # build/bin/Gauge.app (host arch, -Osize + strip)
make app-universal        # build/bin/Gauge.app (arm64 + x86_64 universal)
UNIVERSAL=1 make dist     # build/dist/Gauge-<version>-macos-universal.{dmg,zip}
make run-app              # build and launch build/bin/Gauge.app
make clean                # clean build outputs while preserving build/icon/AppIcon.icns
```

Export deterministic `@2x` Retina preview screenshots (light & dark) without touching live data:

```sh
GAUGE_SCREENSHOT_DIR=/tmp/gauge-shots build/bin/Gauge.app/Contents/MacOS/Gauge
```

## Releasing

The git tag is the version (`packaging/Info.plist` must match via `make version-check`), and [CHANGELOG.md](CHANGELOG.md) is the source of truth for GitHub Release notes:

```sh
# 1. Update packaging/Info.plist and add the matching section in CHANGELOG.md
make test && make version-check VERSION=vX.Y.Z
git commit -am "release: X.Y.Z"

# 2. Tag and push — .github/workflows/release.yml builds, verifies, and publishes with Changelog notes
git tag -a vX.Y.Z -m "Gauge X.Y.Z"
git push origin main vX.Y.Z
```

- [ci.yml](.github/workflows/ci.yml) runs `make test` and verifies universal `.dmg`/`.zip` packaging on every push.
- [release.yml](.github/workflows/release.yml) verifies tag/plist consistency, builds the universal bundle, generates `SHA256SUMS.txt` (plus signed Ed25519 `latest.json` when `UPDATE_SIGNING_KEY` is configured), extracts the matching `CHANGELOG.md` section, and publishes the GitHub Release.

## Architecture

Gauge uses Apple system frameworks exclusively (`AppKit`, `SwiftUI`, `Foundation`, `CryptoKit`, `CommonCrypto`, `Security`, `Network`, `SystemConfiguration`, `SQLite3`, `UserNotifications`, `Darwin`):

```text
Package.swift                Swift 6 package manifest (zero external dependencies)
Sources/GaugeCore            Models · UsagePace · AES-GCM/Ed25519/RS256 Crypto · Write-through SQLite
                             ProxyResolver · QuotaEngine · LayoutEngine · OAuthBroker · Updater · AppState
Sources/GaugeCore/AgyUsage   Local & Remote-SSH transcript scanners · Pricing · Zero-config GCS sync · Tracker
Sources/GaugeProviders       Antigravity (local + cloud) · GCP Billing & Monitoring
                             Colab · Google Flow · Command Code · Open Design · ChromeCookieReader
Sources/GaugeUI              AppKit NSStatusItem/NSPopover shell · SwiftUI Overview, Usage Card & 2-level Bento Settings
Sources/Gauge                Accessory app entry point & update handoff lifecycle
Tests/GaugeTests             Swift Testing unit, integration, rendering & microbenchmark suites (50 tests / 8 suites)
```

## License & Credits

- Licensed under the [MIT License](LICENSE).
- Upstream project: [abcdlsj/gauge](https://github.com/abcdlsj/gauge).
