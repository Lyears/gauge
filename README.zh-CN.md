<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/hero-dark.svg">
  <img src="docs/hero-light.svg" width="880" alt="Gauge — 纯原生 Swift 6 macOS 菜单栏 AI 配额、节奏刻度与多终端用量仪表盘">
</picture>

<br><br>

<p>
  <a href="https://github.com/Lyears/gauge/releases/latest">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/download-dark.svg">
      <img src="docs/badges/download-light.svg" height="38" alt="下载 .dmg">
    </picture>
  </a>&nbsp;
  <a href="CHANGELOG.md">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/changelog-dark.svg">
      <img src="docs/badges/changelog-light.svg" height="38" alt="更新日志">
    </picture>
  </a>&nbsp;
  <a href="https://github.com/Lyears/gauge/issues">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/issues-dark.svg">
      <img src="docs/badges/issues-light.svg" height="38" alt="问题反馈">
    </picture>
  </a>&nbsp;
  <a href="https://github.com/abcdlsj/gauge">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/upstream-dark.svg">
      <img src="docs/badges/upstream-light.svg" height="38" alt="上游仓库">
    </picture>
  </a>&nbsp;
  <a href="README.md">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/badges/lang-en-dark.svg">
      <img src="docs/badges/lang-en-light.svg" height="38" alt="English">
    </picture>
  </a>
</p>

<p>
  <a href="https://github.com/Lyears/gauge/releases/latest"><img src="https://img.shields.io/github/v/release/Lyears/gauge?style=flat-square&logo=github&logoColor=white&label=RELEASE&labelColor=141619&color=FF5A1F" alt="最新版本"></a>
  <a href="https://github.com/Lyears/gauge/stargazers"><img src="https://img.shields.io/github/stars/Lyears/gauge?style=flat-square&logo=github&logoColor=white&label=STARS&labelColor=141619&color=2F6FEB" alt="GitHub Stars"></a>
  <a href="https://github.com/Lyears/gauge/releases"><img src="https://img.shields.io/github/downloads/Lyears/gauge/total?style=flat-square&logo=icloud&logoColor=white&label=DOWNLOADS&labelColor=141619&color=12805C" alt="下载量"></a>
  <a href="https://github.com/Lyears/gauge/actions/workflows/ci.yml"><img src="https://img.shields.io/github/actions/workflow/status/Lyears/gauge/ci.yml?branch=main&style=flat-square&logo=githubactions&logoColor=white&label=CI&labelColor=141619" alt="CI 状态"></a>
  <a href="LICENSE"><img src="https://img.shields.io/github/license/Lyears/gauge?style=flat-square&logo=opensourceinitiative&logoColor=white&label=LICENSE&labelColor=141619&color=313740" alt="MIT 协议"></a>
</p>

<br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/popover-dark.png">
  <img src="docs/popover-light.png" width="372" alt="Gauge 弹窗预览：Google AI Ultra 套餐、带节奏刻度的 Antigravity Gemini/Claude 配额池、Flow 积分、Colab 计算单元、Command Code、Open Design 与 Antigravity 多终端用量卡片">
</picture>

</div>

---

点击菜单栏图标，无需打开浏览器即可一眼查看所有关键配额与开销：**Antigravity** 套餐与模型池（`5 小时` / `每周`）及线性消耗节奏刻度、**多终端 Antigravity Token 用量与估算 API 费用**、**Gemini CLI** 今日调用量、**BigQuery** 账单消耗、**Colab** 计算单元、**Google Flow** 视频积分，以及 **Command Code** 与 **Open Design** 订阅状态。

> 基于 [abcdlsj/gauge](https://github.com/abcdlsj/gauge) Fork 并以纯 **Swift 6**（`AppKit` + `SwiftUI`）重写，**零第三方依赖** —— 单进程原生 macOS 13+ 应用（Universal `.dmg` 约 `3.2 MB`，常驻内存约 `23 MB`，无 WebKit / 浏览器子进程，收起弹窗即停止全部 UI 定时器），并与既有 `quota.db` 和 `gauge.key` 保持字节级兼容。

## 核心特性

- **纯原生 Swift 6 · 零外部依赖**：仅依赖 Apple 系统框架；采集器按静默节奏写入内嵌 SQLite（带内存写穿缓存），未配置的数据源自动挂起，弹窗隐藏后零 UI 定时器，空闲 CPU 与磁盘写入趋近于零。
- **实时菜单栏样式与节奏刻度**：菜单栏支持 `Icon`（纯图标）、`Bars`（双轨无框胶囊进度条）、`Dial`（圆弧包覆图标表盘）三种样式；40 格周期配额条内置线性预期**节奏指针**与行内偏差提示（超前消耗标 `↑ +N% · ~Xh Ym`，落后标 `· -N%`），并支持低配额 / 耗尽 / 周期重置的去重原生 macOS 通知。
- **多终端 Antigravity 用量与费用估算**：增量扫描本机与自动发现的 Remote-SSH 终端 Antigravity 对话记录，支持 `Today`（24 小时分时柱图）、`7d`、`30d` 瞬时切换；悬停任意柱条实时联动刷新整张卡片的估算费用、Token 数、缓存命中率、终端与模型分布（零高度抖动），点击可固定查看。
- **零配置跨设备云同步（GCS）**：在 **Settings → Preferences** 中仅需一个 `Cloud sync (GCS)` 开关即可在多台 Mac 间同步用量分片与硬件型号图标；内置 3 级自动鉴权（`本机 gcloud` → `局域网 SSH 主机 gcloud 中继` → `Gauge 内置 Google OAuth`），自动跨项目复用已有存储桶（绝不重复建桶），自动过滤零用量空终端，关闭开关时自动清理本机云端分片与本地缓存。
- **本地优先与隐私加密**：无服务端、无埋点、无遥测。所有敏感凭据写入 SQLite 前均使用 `enc1:` AES-256-GCM 静态加密。

## 安装

前往 [Releases](https://github.com/Lyears/gauge/releases) 下载 `Gauge-x.y.z-macos-universal.dmg`，打开后将 **Gauge** 拖入 **Applications**。应用为本地/自签名打包（未公证），首次启动可右键 → **打开**，或执行：

```sh
xattr -dr com.apple.quarantine /Applications/Gauge.app
```

- 系统要求：**macOS 13.0+**（Apple Silicon 与 Intel Universal 通用包）。
- 每次发布均同时提供 `.dmg`、`.zip` 与 `SHA256SUMS.txt`。
- 完整版本变更记录见 [CHANGELOG.md](CHANGELOG.md)。

## 支持采集的数据源

| 数据源 | 刷新周期 | 采集方式 |
| --- | --- | --- |
| **Antigravity** | 5 分钟 | 账号 1：优先直连本机 IDE 语言服务（`hub_<port>.json`），离线时回退到 Gauge OAuth 的 Cloud Code API；账号 2–3：Cloud Code API |
| **Antigravity Usage** | 随刷新同步 | 增量扫描本机与自动发现的 Remote-SSH Antigravity 对话记录（`Today` 24h / `7d` / `30d`）+ 可选 GCS 同步分片 |
| **Cloud Monitoring** | 10 分钟 | `api/request_count` — 今日 Gemini CLI 调用量（太平洋时间）与付费 API 调用量 |
| **GCP Billing** | 6 小时 | BigQuery 账单导出表，按 `_PARTITIONTIME` 增量统计 |
| **Colab** | 30 分钟 | `clients6.google.com` `GetUserInfo` — 计算单元与加速器类型 |
| **Google Flow** | 30 分钟 | VideoFx `GetCredits` — 视频积分余额与重置日期 |
| **Command Code** | 5 分钟 | `/alpha/billing/credits` — 5 小时与每周窗口、积分（设置项或 `~/.commandcode/auth.json`，最多 3 槽位） |
| **Open Design** | 5 分钟 | 工作区计费预检 — Design Plan 窗口与美元余额（设置项或 `~/.amr/config.json`，最多 3 槽位） |

### 多账号 Antigravity

最多并排展示 **3 个 Google 账号**：

- **账号 1** 自动跟随当前运行的 Antigravity 2.x IDE 登录态（通过 `hub_<port>.json` 向本机语言服务发起环回请求，不读取 Keychain 或 token 文件）。IDE 关闭或未返回配额池时，若已在 Gauge 中登录该账号，则自动回退到 Cloud Code API。
- **账号 2 与 3** 可通过 **Settings → + Add → Google AI Account** 添加（按需启动 `127.0.0.1:0` 环回 PKCE OAuth，登录完成立即关闭监听）。

## Antigravity 多终端用量统计与云同步

主界面底部的 **Antigravity Usage** Bento 卡片汇总所有终端的估算 API 费用、Token 总量、缓存命中率、调用次数、终端明细与模型占比：

- **交互式查数**：`Today`（按本地 24 小时分桶）、`7d`、`30d` 按下即切换；鼠标悬停任意柱条时，顶部费用 / Token / 缓存率以及展开后的 `TERMINALS` 与 `MODELS` 实时同步联动；点击柱条可锁定/取消锁定。
- **自动发现 Remote-SSH 终端**：自动识别 Antigravity / VS Code 常用的 Remote-SSH 主机（也支持在 Preferences 的 `Extra SSH hosts` 手动补充），增量读取远程记录。从未产生过对话用量的主机不会写入缓存、不会上传云端，也不会在概览中产生 `Offline` 噪音。
- **零配置 GCS 云同步**：在 **Settings → Preferences** 开启 **Cloud sync (GCS)** 即可，无需导出静态服务账号密钥，自动按三级顺序完成鉴权：
  1. 本机已登录的 `gcloud` CLI
  2. 局域网内任意已登录 `gcloud` 的 SSH 开发机（内存级远程中继，token 不落地）
  3. Gauge 内置 Google OAuth（仅在无可用 `gcloud` 主机时显示轻量 `Sign in` 按钮）
- **单桶幂等与安全清理**：自动扫描账号下所有活跃 GCP 项目并复用已有的 `*-gauge-usage` 私有桶（绝不重复创建）。关闭云同步时仅删除本机及托管 SSH 分片，仅当桶内剩余对象数为 `0` 时才会删除存储桶，并清空本地云端缓存。

## 菜单栏显示、节奏刻度与通知

- **菜单栏样式**（**Settings → Preferences → Menu bar icon → Display**）：
  - `Icon` — 简洁单色模板图标
  - `Bars` — 5 小时 + 每周双轨无框胶囊进度条
  - `Dial` — 圆弧进度包覆图标的实时表盘
- **配额节奏刻度**：40 格周期配额条内置镂空指针，直观标出当前时间节点应有的线性剩余配额位置，搭配紧凑行内偏差提示与悬停详情。
- **用量提醒**（**Settings → Preferences → Alerts & notifications**）：基于原生 `UserNotifications`，在低配额（`≤20%`）、耗尽（`≤1%`）与周期重置恢复时推送通知；启动时静默初始化基线，每个重置周期去重不刷屏。

## 数据位置与隐私安全

| 项目 | 路径 |
| --- | --- |
| 数据库 | `~/Library/Application Support/Gauge/quota.db`（含 `-wal`、`-shm`） |
| 加密密钥 | `~/Library/Application Support/Gauge/gauge.key`（`0600`，AES-256-GCM） |

Gauge 产生的所有数据都保存在上述目录中。凡是 `token`、`cookie`、`key`、`secret`、`json`、`password`、`webhook` 相关字段均会在落盘前进行 `enc1:` AES-256-GCM 加密；若检测到截断损坏的密钥文件会直接报错拒绝覆盖。

**只读外部文件（永不修改）**：
- Antigravity IDE 服务发现文件 `hub_*.json`（`~/.gemini/antigravity/daemon` 及旧版目录）
- 本地 Antigravity 对话记录（用于 Token 用量统计）
- `~/.config/gcloud/application_default_credentials.json`（如存在）
- Chrome `Cookies` / `Local State`（复制到 `0700` 临时目录读取后立即删除）

Gauge 不读取 Antigravity 或 `agy` 的系统 Keychain 条目与 OAuth token 文件。

### 注意事项与安全边界

- 基于 Cookie 的采集器（Colab / Flow）若遇到 `401` / `403`，会记录当前 Cookie 指纹并自动暂停轮询，直到 Chrome 刷新 Cookie 或手动触发刷新。
- 关闭 Chrome Cookie 读取且未粘贴 Cookie 时，Colab / Flow 保持 `unconfigured`，零网络请求。
- 访问 `127.0.0.1` 的本机语言服务请求始终绕过代理；自签名 TLS 信任严格限定于 `127.0.0.1`。
- Colab / Flow 使用的内部接口不保证上游长期稳定。

> 本项目与 Google 无任何隶属、背书或官方支持关系。

## 设置与代理

**Settings** 采用两级 Bento 界面（**Accounts** / **Preferences**，以及各数据源独立的 **Cards** / **Config** 页面），支持最近运行状态展示、内联密钥编辑与单源手动刷新。

| 凭据链 | 解析顺序 |
| --- | --- |
| Antigravity 账号 1 | 运行中的 IDE（免凭据）→ `antigravity_refresh_token`（Gauge 登录） |
| Antigravity 账号 2–3 | `antigravity_refresh_token_2` / `_3`（仅 Gauge 登录） |
| GCP | `gcp_sa_json` → ADC 服务账号 → `gcp_refresh_token` → `google_refresh_token` → ADC 用户凭据 |

**Settings → Preferences → Network proxy** 留空即自动模式（依次读取 `HTTPS_PROXY` / `ALL_PROXY` / `HTTP_PROXY` → macOS 系统代理 `SystemConfiguration` → 直连）；填写 `off` / `direct` 强制直连，或填入显式 HTTP/SOCKS5 代理地址，内置 **Detect local proxy** 与 **Test route** 一键探测验证。另支持配置 `webhook_url` 在状态切换或达到预警阈值时发送 JSON 通知。

## 从源码构建

需要 **macOS 13+** 与 Xcode 或 Xcode Command Line Tools（**Swift 6.0+**），构建过程不下载任何第三方依赖包：

```sh
make test                 # swift test -Xswiftc -warnings-as-errors（50 项测试 / 8 个套件）
make app                  # 构建本机架构 build/bin/Gauge.app（-Osize + strip）
make app-universal        # 构建 arm64 + x86_64 通用包 build/bin/Gauge.app
UNIVERSAL=1 make dist     # 打包 build/dist/Gauge-<version>-macos-universal.{dmg,zip}
make run-app              # 构建并启动 build/bin/Gauge.app
make clean                # 清理构建产物（保留受版本控制的 build/icon/AppIcon.icns）
```

在不触碰真实数据的情况下导出确定性 `@2x` Retina 浅/深色 UI 预览截图：

```sh
GAUGE_SCREENSHOT_DIR=/tmp/gauge-shots build/bin/Gauge.app/Contents/MacOS/Gauge
```

## 发版流程

版本号以 Git tag 为准（`packaging/Info.plist` 需通过 `make version-check` 一致性校验），[CHANGELOG.md](CHANGELOG.md) 作为 GitHub Release 更新日志的唯一真源：

```sh
# 1. 更新 packaging/Info.plist 并在 CHANGELOG.md 补充对应版本日志
make test && make version-check VERSION=vX.Y.Z
git commit -am "release: X.Y.Z"

# 2. 打 tag 并推送 —— .github/workflows/release.yml 自动构建、校验并附带 Changelog 发布
git tag -a vX.Y.Z -m "Gauge X.Y.Z"
git push origin main vX.Y.Z
```

- [ci.yml](.github/workflows/ci.yml)：每次 push 自动运行 `make test` 并校验 Universal `.dmg` / `.zip` 打包。
- [release.yml](.github/workflows/release.yml)：校验 tag 与 plist 版本一致、构建 Universal 安装包、生成 `SHA256SUMS.txt`（配置 `UPDATE_SIGNING_KEY` 时同步签发 Ed25519 `latest.json`）、自动提取 `CHANGELOG.md` 对应版本正文并发布 GitHub Release。

## 架构概览

Gauge 仅使用 Apple 系统框架（`AppKit`、`SwiftUI`、`Foundation`、`CryptoKit`、`CommonCrypto`、`Security`、`Network`、`SystemConfiguration`、`SQLite3`、`UserNotifications`、`Darwin`）：

```text
Package.swift                Swift 6 包清单（零第三方依赖）
Sources/GaugeCore            数据模型 · UsagePace · AES-GCM/Ed25519/RS256 加密 · 写穿 SQLite
                             ProxyResolver · QuotaEngine · LayoutEngine · OAuthBroker · Updater · AppState
Sources/GaugeCore/AgyUsage   本机与 Remote-SSH 对话增量扫描 · 计费表 · 零配置 GCS 云同步 · 聚合引擎
Sources/GaugeProviders       Antigravity（本机 + 云端）· GCP 账单与监控
                             Colab · Google Flow · Command Code · Open Design · ChromeCookieReader
Sources/GaugeUI              AppKit NSStatusItem/NSPopover 壳 · SwiftUI 概览、用量卡片与两级 Bento 设置页
Sources/Gauge                菜单栏应用入口与更新交接生命周期
Tests/GaugeTests             Swift Testing 单测、集成测试、图标渲染与微基准测试（50 项 / 8 套件）
```

## 开源协议与致谢

- 基于 [MIT License](LICENSE) 开源。
- 致谢上游项目：[abcdlsj/gauge](https://github.com/abcdlsj/gauge)。
