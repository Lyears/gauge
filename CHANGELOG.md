# Changelog

All notable changes to **Gauge** (Native Swift 6 fork) are documented in this file.

## [0.11.14] - 2026-12-31

### Changed
- **Pure Swift 6 Sync State Machine (`AgySyncMachine`)**: Extracted a zero-IO, zero-`async`, deterministic `Equatable & Sendable` functional core from `AgyUsageTracker` (`-358` LOC in the actor shell), backed by a 10,000-step seeded property-based verification suite (20 seeds × 500 steps across 22 event kinds) and a 6-phase differential test against the real `AgyUsageTracker` and loopback mock GCS (`AgySyncMachineTests`).

### Fixed
- **Active-SSH Rename Collision Guard**: Renaming the local device away from a canonical key currently owned by an active SSH host with usage no longer deletes that SSH host's remote shard (`activeUploadCanonKeys`), while stale pre-rename shards for empty SSH hosts are still cleaned up.
- **Backfill Error Propagation & Dirty State Sanitization**: `mergeBackfillOutcome` now propagates `.unavailable` across all three backfill paths without falsely promoting un-uploaded hashes or suppressing retries for 6h, and `restoreLoadedSyncState` strictly sanitizes persisted `agy-sync-state.json` entries (invalid/empty bucket reset, canonicalized/deduped `knownRemoteKeys`, and `remoteETags.keys ⊆ knownRemoteKeys`).

## [0.11.13] - 2026-12-31

### Improved
- **80%–95% Fewer GCS Class A Operations**: Replaced per-tick `ListObjects` with direct Class B named reads (`If-None-Match` / `304 Not Modified`) plus low-frequency discovery (`6h`, initial sync, or manual Refresh), persisted sync state in `agy-sync-state.json`, coalesced background uploads (`30m` minimum interval while manual Refresh flushes dirty shards immediately), and excluded the rolling 48h `hours` window from `shardDigest` to eliminate idle hourly overwrites across all 3 sync tiers (local `gcloud`, LAN SSH Python relay, and Google OAuth/ADC).
- **Zero Soft-Delete Accumulation**: New buckets created by Gauge (both Swift and Python SSH relay) now explicitly disable GCS soft-delete (`softDeletePolicy.retentionDurationSeconds = "0"`).
- **Codebase Slimming & Hardening**: Deduplicated `AgyGCSSync` / `AgyUsageTracker` flows, pruned dead legacy icon/UI/test code across 20 files, fixed `scripts/make_icons.py` iconset rasterization, hardened loopback relay URL and GCP project ID validation, and closed cancellation, cloud-disable, device-rename, and clock-skew edge cases.

## [0.11.12] - 2026-12-31

### Fixed
- **Zero-Jolt Usage Bar Hover**: Anchored the expanded `MODELS` section height with a hidden baseline sizer in `AgyUsageCardView` when inspecting individual hour/day bars, eliminating vertical popover resizing and jitter while still showing only models active in the inspected time window.

## [0.11.11] - 2026-12-30

### Fixed
- **Unified `Gemini 4 Helium` Naming & Aggregation**: Canonicalized bare Gemini 4 codenames (such as `gemini-helium-*`) to `gemini-4-helium` in `AgyPricing.normalizedModelKey`, so Helium displays consistently as **Gemini 4 Helium** alongside Neon/Carbon/Hydrogen and merges with `gemini-4-helium-*` entries into a single row.
- **Hide Unused Models When Inspecting Time Buckets**: Hovering or selecting a specific hour/day bar in **Antigravity Usage** now displays only models with actual token usage in that time window (`tokens > 0`), eliminating misleading `0 / $0.00` placeholder rows from other periods.

## [0.11.10] - 2026-12-28

### Fixed
- **Race-Free Layout Edits**: `AppState.scheduleDisplayLayoutUpdate` now applies visibility and reorder edits optimistically on the main actor, serializes SQLite writes, and guards against stale background `OverviewSnapshot` emissions overwriting rapid consecutive toggles.
- **Orchestrator (Carbon) API Pricing**: Priced Antigravity's actual `Orchestrator (Carbon)` model ID (`gemini-pro-orchestrator`) at Carbon rates (`$4.00 / $0.20 / $20.00` per 1M input/cache/output) instead of falling through to generic Gemini pricing, while keeping `gemini-pro-orchestrator-neon` at Neon rates.

### Improved
- **Local Reset Clock & Weekday Tooltips**: Quota rows now include the exact local reset time and weekday on hover (e.g., `Resets today at 20:29`, `Resets Sun 10:17`, or `Resets Jan 7, 09:05`) alongside pace projections without crowding the single-line card header.

## [0.11.9] - 2026-12-24

### Improved
- **Exhausted Parent Window UI Linkage**: When a longer quota window (e.g., `weekly`) in the same model pool reaches `0%`, shorter sibling rows (e.g., `5-hour`) now render as empty `0% left` with a subtle `· weekly limit` indicator instead of a misleading full `100% left` bar. Hover tooltips still expose the raw underlying bucket state, while scoped sub-pools (such as `Argon ·`), menu bar summary metrics, and alert tracking remain unaffected.

## [0.11.8] - 2026-12-22

### Fixed
- **Antigravity CLI (`agy`) Usage Tracking**: Added `~/.gemini/antigravity-cli/brain` alongside `~/.gemini/antigravity/brain` in both `AgyLocalScanner` and `AgySSHScanner` (with canonical realpath deduplication against symlinks), so local and remote `agy` CLI sessions are accurately counted.
- **Helium & Orchestrator API Pricing**: Added exact standard API pricing rules for `gemini-helium` / `gemini-4-helium` (`$1.50 / $0.075 / $7.50`), `gemini-pro-orchestrator-neon` (`$3.00 / $0.15 / $15.00`), and `gemini-pro-orchestrator-argon/carbon` (`$4.00 / $0.20 / $20.00`).

## [0.11.7] - 2026-12-22

### Added
- **Google Colab via One-Click Google OAuth**: Replaced Chrome cookie scraping for Colab with native loopback PKCE OAuth (`Settings → + Add → Google Colab` / `COLAB SIGN-IN`) querying `GET /tun/m/ccu-info`, displaying **Compute units** balance alongside live burn rate and active runtime count (`1.96/hr · 1 active`), with instant **Cancel** during sign-in and clean **Sign out**.

### Changed
- **Focused Slimming (-700 LOC)**: Removed `Google Flow`, `Command Code`, `Open Design`, `InstanceRegistry`, and the entire `ChromeCookieReader` / Keychain cookie pipeline (`CommonCrypto` no longer required). Existing `quota.db` files remain 100% backward-compatible with legacy keys untouched on disk.
- **Refreshed Screenshots & Docs**: Updated `docs/popover-light.png`, `docs/popover-dark.png`, `README.md`, and `README.zh-CN.md` to reflect the focused Antigravity + Google Colab + GCP scope.

## [0.11.6] - 2026-12-17

### Fixed
- **Gemini 4 & Claude 5.5 API Pricing Calibration**: Fixed inverted per-token pricing between flagship **Gemini 4 Neon** (`$3.00 / $0.15 / $15.00` per 1M input/cache/output) and workhorse **Gemini 4 Hydrogen** (`$1.50 / $0.075 / $7.50`), added official rates for **Gemini 4 Carbon / Argon** (`$4.00 / $0.20 / $20.00`), and aligned **Claude Opus 5.5** (`$4.00 / $0.20 / $20.00`) and **Claude Sonnet 5.5** (`$2.00 / $0.10 / $10.00`).

## [0.11.5] - 2026-12-17

### Added
- **Seamless Fork Auto-Update (`Lyears/gauge`)**: Switched the built-in Ed25519 updater from upstream to `Lyears/gauge` with its own Ed25519 release signing key and signed `latest.json` / `latest.json.sig` manifests (including changelog notes).
- **Silent Background Auto-Download**: When a newer release is detected, Gauge automatically downloads, verifies (Ed25519 + SHA-256 + bundle signature), and stages it in the background so the top bar lights up directly with a one-click **Restart** pill (falling back quietly to **Update** without error toasts if offline).

## [0.11.4] - 2026-12-17

### Added
- **Launch at Login**: Added a **Launch at login** switch at the top of **Settings → Preferences**, backed by `LaunchAgentManager` (`~/Library/LaunchAgents/com.abcdlsj.gauge.plist`). Writes/removes the plist atomically, refuses dangling paths if the executable is missing, and falls back to `/Applications/Gauge.app` when launched from transient DMG or `AppTranslocation` mounts.

### Improved
- **Bilingual Documentation & Adaptive Artwork**: Refreshed `README.md`, added Simplified Chinese `README.zh-CN.md`, and added light/dark adaptive Hero banners and custom Bento community icon pills.

## [0.11.3] - 2026-12-16

### Fixed
- **Settings & Detail Segmented Bar Hit-Testing**: Upgraded `BentoSegmentedBar` (`Accounts | Preferences`, `Cards | Config`), the menu bar `Display` (`Icon | Bars | Dial`) switcher, `Reorder` toggle, usage footer toggle, and overview status rows to full-box hit-testing (`Color.black.opacity(0.001)` + `.contentShape(Rectangle())`) and shared `InstantSegmentButtonStyle` (`mouseDown` trigger), preventing missed clicks on blank padding or 1 Hz refresh ticks.

### Improved
- **Release Changelog Automation**: Added `CHANGELOG.md` covering `v0.10.0` through `v0.11.3` and updated `.github/workflows/release.yml` to automatically populate GitHub Release notes from the matching `CHANGELOG.md` entry.

## [0.11.2] - 2026-12-16

### Fixed
- **Zero-Usage Remote Shard Filtering**: SSH and cloud shards with no Antigravity conversation usage (`days` and `hours` empty) are no longer cached locally, uploaded to GCS, or shown in Overview (discovered SSH hosts still remain visible in Preferences).
- **Local Machine Self-Sync Guard**: Always exclude local host and empty SSH canonical keys when pulling cloud shards so a zero-usage Mac never pulls back a stale cloud copy of itself.
- **Reduced Offline Noise**: Suppressed Overview `Offline/Error` rows for unreachable auto-discovered IDE SSH hosts that have no usage history (still displayed for hosts with prior usage or explicitly added under `Extra SSH hosts`).

## [0.11.1] - 2026-12-15

### Fixed
- **Cloud-Synced Hardware Icons**: Each device now syncs its allowlisted hardware SF Symbol (`device_icon`, e.g. `macmini`, `laptopcomputer`, `macstudio`, `terminal`) in cloud usage shards with automatic fallback inference for legacy shards.
- **False Offline Badge**: Fixed cloud-synced terminals falsely showing an `Offline` pill when uploaded within the current hour due to truncated `hourStart` age comparison.

## [0.11.0] - 2026-12-15

### Added
- **Multi-Terminal Antigravity Usage & Cost Tracking**: Incrementally scans local and auto-discovered Remote-SSH Antigravity transcripts to estimate API cost, total tokens, cache hit rate, call counts, per-terminal totals, and per-model breakdowns across `Today` (24 local hourly bars), `7d`, and `30d`.
- **Interactive Usage Bento Card**: Instant `mouseDown` `Today | 7d | 30d` switcher, full-card live scrubbing on bar hover (Hero metrics + `TERMINALS` + `MODELS` update smoothly with zero height jitter), click-to-pin bar inspection, and dynamic Mac hardware icons.
- **Zero-Config Cloud Sync (GCS)**: Single `Cloud sync (GCS)` toggle in **Settings → Preferences** with automatic 3-tier auth fallback (`local gcloud` → `LAN SSH gcloud relay` → Gauge built-in Google OAuth), cross-project existing-bucket reuse (never creates duplicate buckets), and clean per-device remote/local cleanup when turned off.

### Improved
- **Popover Polish**: Removed the initial blue focus ring on popover open and improved segmented control hit-testing.

## [0.10.6] - 2026-12-13

### Improved
- **Key & Updater Hardening (Upstream Sync)**: Reject truncated `gauge.key` files instead of silently overwriting them, gate updater test env overrides (`GAUGE_UPDATE_*`) behind `#if DEBUG`, and persist relaunch failure logs to `~/Library/Logs/gauge-updater.log`.
- **Settings About & Updater Card**: Added an inline About & update status card in **Settings → Preferences** alongside refined payload disclosure chevrons.
- **Visual Polish**: Synced translucent card borders, warm-paper brand mark, updated `AppIcon.icns`, and refreshed light/dark popover screenshots.

## [0.10.5] - 2026-12-07

### Improved
- **Redesigned Menu Bar Dial & Bars Icons**: Upgraded the `Dial` menu bar style to an arc-over-icon layout without cramped numeric text, and refined `Bars` into cleaner frameless capsule tracks with crisp dark/light template contrast.
- **Pixel Bounds Regression Tests**: Added bitmap rendering tests for the updated menu bar dial and capsule bar template icons.

## [0.10.4] - 2026-12-06

### Improved
- **Bolder Gauge Pace Needle**: Enlarged the expected-pace marker on 40-segment meters (`4.4pt` clean cutout, `2pt` full-contrast needle extending slightly above/below the bar, and a crisp `7.2×4.5pt` top pointer) for immediate readability in light and dark modes.
- **Refined Inline Pace Readability**: Slightly bumped inline pace contrast (`10.5pt medium` behind delta, `10pt semibold` ahead warning pill) and tightened row padding.

## [0.10.3] - 2026-12-06

### Added
- **Live Menu Bar Usage Display**: Switch between `Icon`, `Bars`, and `Icon + %` under **Settings → Preferences → Menu bar icon → Display** with render-key caching and zero background timers.
- **Gauge-Native Pace Ticks & Inline Indicators**: Periodic 40-segment meters render expected linear pace ticks and compact single-line header indicators (`↑ +N% · ~Xh Ym` / `· -N%`).
- **Deduplicated macOS Usage Notifications**: Native `UserNotifications` alerts on low quota (`≤20%`), depletion (`≤1%`), and cycle reset recovery, deduplicated per reset cycle.

## [0.10.2] - 2026-12-06

### Improved
- **Native macOS `NSPopover`**: Replaced the custom borderless `NSPanel`, manual frame positioning, and event monitors with a pre-created `NSPopover` (`behavior = .transient`, `animates = true`) backed by `NSHostingController` (`-30 LOC`, zero double borders, flicker-free height sizing).

## [0.10.1] - 2026-12-06

### Fixed
- **Menu Bar Template Icons**: Fixed a 2× CoreGraphics CTM double-scaling bug in `GaugeArtwork.trayTemplateImage` that enlarged and clipped retina menu bar icons, with `44×44` `@2x` bitmap bounds regression tests.

## [0.10.0] - 2026-12-06

### Added
- **Pure Native Swift 6 Rewrite**: Complete macOS 13+ rewrite in Swift 6 (`AppKit` + `SwiftUI`) with zero third-party dependencies (`-54.8%` LOC, ~7× smaller universal `.dmg`, single native process, zero hidden-window timers/animations), preserving 100% feature parity and byte-level compatibility with existing `quota.db` and `gauge.key`.
