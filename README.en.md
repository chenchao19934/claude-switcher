<div align="center">

# ClaudeSwitcher

**A fail-closed local environment manager for multiple Claude accounts**

[中文](README.md) · [Releases](https://github.com/chenchao19934/claude-switcher/releases/latest) · [Issues](https://github.com/YOURSJEYO/claude-switcher/issues)

<img src="assets/icon-2048.png" width="120">

</div>

---

> This page is a condensed English overview. The [Chinese README](README.md) is the complete reference; where the two differ, the Chinese version is authoritative. The app's interface is in Chinese, so labels are quoted as they appear on screen.

## What it is

ClaudeSwitcher keeps several Claude accounts on one Mac without letting their local state mix. Each account has its own device fingerprint, sign-in credentials, and application data; switching swaps those directories atomically instead of signing out and back in.

Before Claude is launched or an account is switched through the app, it runs a 14-point audit of the machine's network and regional environment. If a blocking check fails, Claude is not launched. A resident bodyguard stops the protected processes when the tunnel drops, shrinking the window in which traffic could leave outside the proxy. This is a process-level emergency stop, not a firewall-level guarantee; the limits are described in [SECURITY.md](SECURITY.md).

## Screenshots

The macOS app is a quick-launch panel, summoned from the menu bar or with `⌃⌥Space`. The launcher starts with two tiles, "管理插件" (Manage Plugins) and "检查更新" (Check for Updates). Enable "Claude 切换器" (the switcher) in Manage Plugins to access account and audit controls.

![Launcher home of the macOS panel (isolated demo)](docs/screenshot.png)

The 14-point audit starts when you open "Claude 切换器", which holds the audit result, the A–D account cards, and the common actions.

![The switcher page: audit result, accounts and actions (isolated demo)](docs/images/macos-switcher-page.png)

Both screenshots come from the app's isolated demo. Audit results, accounts, plugin data and the recent-apps list are fake; they show the interaction only and do not mean a real environment passed the audit. The home screenshot shows an earlier demo with the switcher, six plugins and recent apps enabled. A fresh install shows only the two permanent tiles.

## Features

### Audit and protection

- **14-point preflight audit** — proxy core, TUN interface, exit country, IP stability, time zone, locale, IPv6, DNS leakage, WebRTC candidates, bodyguard status, pinned routing, client language, ASN type, and Claude reachability. Six non-critical checks (IP stability, DNS, WebRTC, client language, ASN type, reachability) can be skipped or downgraded to warnings in the check settings; a skipped check is shown in gray and never counts as passed. Exit-country consistency, proxy/TUN, the kill switch, the bodyguard and the other blocking checks cannot be turned off.
- **Fail-closed bodyguard** — a root daemon checks the proxy core and the virtual interface every 10 seconds by default and terminates Claude Desktop and the installing user's Claude Code CLI processes when the tunnel is lost. The interval can be tightened to 2–10 seconds with administrator authorization; it cannot be disabled or lengthened.
- **Drift watchdog** — records a baseline for the time zone and proxy settings and rolls back silent changes made by other software.
- **Pinned routing** — places Claude domains and supporting services above third-party rule sets.
- **WebRTC leak probe** — a standard-library STUN client that compares global and local vantage points to distinguish a proxied path from a direct one. No STUN response is reported as unverified, not as safe.
- **Region adaptation** — locks the exit country, time zone, and locale at install time (an exit in CN is refused) and re-locks all three with `set-region` after moving to a node in another country.
- **Multiple proxy clients** — Clash Verge, FlClash, Shadowrocket, sing-box, ClashX, and Surge, with an automatic mode. Clash Verge and FlClash repairs install and verify routing rules with rollback; other clients keep their own configuration.

### Accounts

- **Snapshot switching (A–D)** — up to four slots. Switching archives and restores whole account directories; APFS copy-on-write cloning avoids duplicating unchanged data. Every launch and every switch re-runs the full audit.
- **Claude Code CLI linkage** — `claude-switch.sh cli` starts Claude Code with a configuration directory mapped to the current desktop slot, and refuses to start when authentication environment variables would override it. Covered by isolated tests only; not yet verified on real accounts.
- **Encrypted snapshot export and import** — AES-256 disk images for moving a slot to another Mac; the password is read from standard input and a non-empty target slot is refused.
- **Optional keep list** — off by default; lists files (for example `settings.json`, `skills/`) to carry across slots.

### App and tools

- **Native menu bar app** — SwiftUI/AppKit, compiled directly with `swiftc`, with no third-party UI dependencies. With the switcher enabled, the menu bar shows the current account and the latest audit result; the panel's shortcut can be changed on the update page.
- **Deferred audit** — opening the panel reads local account state only when the switcher is enabled. The audit runs when you enter the switcher or the check list (at most once per 60 seconds), a lightweight proxy-core/TUN check runs every 10 seconds in the background, and launching Claude or switching accounts always re-runs the full audit regardless of what the home showed.
- **In-app updates** — the update page downloads the CI-built release for this Mac's architecture from this repository's latest stable release, verifies the SHA-256 manifest, version, architecture, app signature and inner artifacts, then replaces the app, core script and STUN probe in a user-level transaction. It rolls back if file verification, replacement or the restart handshake fails. Updating never runs the 14-point audit and never launches Claude; a successful update does not mean the environment passed. A user-level launchd agent also runs `update --auto` every 12 hours for the core script, the probe and the update component; that path does not replace the app.
- **Check settings and diagnostics** — a redacted client log and an exportable diagnostics archive that contains no accounts, IP addresses, credentials or proxy configuration.
- **Inspection tools** — `fingerprint` (regional fonts, GPU, virtual machine), `cli-info` (read-only Claude Code install check), `open-safe <url>` (a disposable isolated browser profile that refuses to open without the proxy), and `diagnose-proxy` (transport check of the Claude web and API endpoints through an explicitly given proxy, without reading account data).
- **Web check page** — a static browser-side check for exit IP, time zone, language, WebRTC, IPv6, and common fingerprint signals.
- **Windows and Linux ports (beta)** — PowerShell and bash implementations with the same audit and switching model. Windows also includes A–D accounts, proxy-client switching, read-only inspection tools, isolated browsing, standalone proxy diagnostics, and encrypted `.csnap` snapshots (not compatible with macOS disk images). New Windows UI and runtime flows still require hardware verification; static checks are not a substitute.

## Plugins (optional, off by default)

The panel ships with built-in, launcher-style plugins. They are compiled into the app, disabled by default, and enabled from "管理插件" on the home. Tiles can be selected with the arrow keys and opened with Return; `Esc` returns to the home. A plugin cannot reach the core script, the account archives or the audit, and it reads no credentials, touches no files and makes no network request until you open it.

- **Jira 任务 (Jira)** — lists the issues and bugs assigned to you, filters them by status and transitions them; "recently viewed" is paged and loads more as you scroll. Connects with an Atlassian email and API token; the token is stored only in the login keychain.
- **TinyPNG** — batch-compresses PNG/JPG/WebP files or folders you drop in, and lets you copy the results or overwrite the originals. A native port of the uTools plugin of the same name that talks only to the official Tinify API (bring your own free API key); images are uploaded to `api.tinify.com` only after you add them.
- **Claude 切换器 (Switcher)** is an optional host-managed entry. Enable it once after upgrading. Disabling hides account and audit controls while monitoring and the system daemons keep running.
- **图片格式转换 (Image converter)** batch-converts static images locally, including PNG to WebP. Drag, select or paste images and choose a destination folder. Existing names get a numbered suffix. No key or upload is needed.
- **OCR 文字识别 (OCR)** — extracts text from images and recognizes an image already on the clipboard when you open it. It runs on-device with Apple's Vision framework: nothing is uploaded and no key is needed. With OCR enabled, copying an image and summoning the panel shows its thumbnail in the search field and preselects OCR, so Return starts recognition. The panel only reads the clipboard to build an in-memory thumbnail, and this can be turned off in "管理插件". When AI Translate is enabled, a "翻译" (Translate) button hands the recognized text to it.
- **JSON 编辑器 (JSON editor)** — formats, validates (with line and column), minifies, sorts keys, escapes and filters by path, entirely offline. A history sidebar is recorded when you leave the plugin, hide the panel or quit, and is stored as plain text in `~/Library/Application Support/claude-switcher/plugins/json/history.json` (owner-only); entries can be deleted or cleared from the sidebar.
- **待办 (Todo)** — grouped to-do lists with multiline text, bold, italics, underline and strikethrough. Tasks and styles are stored in plain text in `~/Library/Application Support/claude-switcher/plugins/todo/todos.json` (owner-only). It can ask an AI model to turn pasted text into to-dos or to write a daily, weekly or monthly report; a model is called only after you press Generate.
- **AI 翻译 (AI Translate)** — translates text into a chosen language (Chinese ⇄ English automatically by default). On opening or recalling the panel, optional clipboard autofill inserts new text without sending it or replacing manual drafts. Type `fy some text` or `翻译 some text` on the home and press Return to go straight to it, or continue from an OCR result. The source text is sent to your configured provider only when you start a translation, and nothing is stored. Unlike the uTools plugin that inspired it, it does not type into other apps (that would need Accessibility permission) — copy and paste instead.

Two optional features come with the plugin framework:

- **AI 模型 (shared AI model)** — plugins that call a model share one global setting instead of carrying their own. Pick a provider once (Zhipu GLM, SiliconFlow, DeepSeek, Qwen, Kimi, Doubao, OpenAI, Claude, Gemini, Groq, OpenRouter, xAI, a local Ollama, or any OpenAI- or Anthropic-compatible endpoint), store its API key in the login keychain, and edit each plugin's prompt rules there. Its tile appears on the home once a plugin that uses a model is enabled. There is no legitimate key-less free API; the free options are providers with a free tier (a key is still required) or a local Ollama model. Except for a local model, the content you submit is sent to the provider you chose.
- **最近使用的应用 (recent apps)** — off by default; turn it on in "管理插件". It lists recently used applications on the home and lets you search and open apps by name or pinyin, using the read-only Spotlight index. Claude Desktop is never listed there, because it must be launched through the switcher.

Third-party uTools, Raycast or Alfred plugins cannot be installed directly: they depend on Electron and Node.js and would mean running external code. Features are ported natively instead. Details, data handling and the list of what has and has not been verified on a real machine are in [docs/PLUGINS.md](docs/PLUGINS.md) (Chinese).

## Install

Requirements: macOS 13 or later, one of the supported proxy clients with TUN available, the Claude desktop app, and Python 3.

### Download (recommended)

Open the [latest release](https://github.com/chenchao19934/claude-switcher/releases/latest) of this repository:

| Asset | Use |
|---|---|
| `ClaudeSwitcher-<version>-installer-kit.zip` | Full first-time install. Unzip and double-click `installer/安装.command`; it installs the core script, the daemons, and the app. |
| `ClaudeSwitcher-<version>-macos-<arm64\|x86_64>-app-only.dmg` / `.zip` | The app bundle only (no core scripts), for machines where the core is already installed. First-time installs should use the installer kit. |
| `ClaudeSwitcher-<version>-macos-<arm64\|x86_64>-update.zip` | Used by the in-app update page: the CI-built app, core script, probe, update component, version and checksum manifests. |
| `ClaudeSwitcher-<version>-windows.zip` | Windows scripts (beta). See `windows/README.md`. |
| `ClaudeSwitcher-<version>-linux.tar.gz` | Linux scripts (beta). See `linux/README.md`. |

macOS builds are ad-hoc signed and not notarized. If Gatekeeper blocks the first launch, open the app from the context menu or allow it under **System Settings → Privacy & Security**. Each release includes `SHA256SUMS-release.txt`, which can be checked with `shasum -a 256 -c`.

The installer refuses to run while the exit IP is in CN: bring the proxy up first, because the regional targets are locked from the exit IP.

### From source

```bash
git clone https://github.com/chenchao19934/claude-switcher.git
cd claude-switcher
# Then double-click installer/安装.command
```

The installer detects the proxy client, proxy group, and regional target, then builds the app locally (this needs Python 3 and the Xcode command line tools). Later updates from a release use the CI-built app and need no compiler.

For development, `bash scripts/dev-macos.sh run` starts an isolated demo with fake data, and `python3 -m unittest discover -s tests -v` runs the isolated regression suite; neither touches real accounts or the proxy. To build release-style packages into `build/`:

```bash
bash scripts/package-macos.sh 1.0.0
```

## Usage

1. Open **Claude切换器** from the Desktop, click the menu bar status, or press `⌃⌥Space`. The home is the launcher; opening it does not run the audit.
2. Enable "Claude 切换器" in "管理插件" and open it. The 14 checks run, and the A–D account cards appear. Choose an account to launch Claude or switch; the audit runs again each time and every blocking check must pass. If a blocking check is red, open the check list and use the one-click repair.
3. Sign in once for each additional slot (B, C, D); later switches keep the sessions independent.
4. After changing to a node in another country, run `~/.local/bin/claude-switch.sh set-region`.
5. To use a plugin, enable it in "管理插件" on the home.

The full command set, menu bar behavior, update boundaries and troubleshooting notes are in the [Chinese README](README.md) and [AGENTS.md](AGENTS.md).

## Disclaimer

This project is intended for managing the local environment and sign-in state of multiple Claude accounts in supported regions, for people who are traveling, living abroad, or otherwise legitimately located in a supported region. Please follow Anthropic's Terms of Service. Do not use it for account resale, account sharing, registering accounts on behalf of others, or circumventing regional restrictions.

Local environment checks only inspect and configure this machine. They do not change server-side records and do not guarantee that an account will not be restricted. The software is provided as-is under the GNU Affero General Public License, version 3 only (AGPL-3.0-only); you are responsible for how you use it.

## Links

- [中文说明](README.md)
- [Releases](https://github.com/chenchao19934/claude-switcher/releases)
- [Issues](https://github.com/YOURSJEYO/claude-switcher/issues)
- [Security policy](SECURITY.md)
- [Agent handoff guide](AGENTS.md)
- [Plugins](docs/PLUGINS.md) · [macOS updates](docs/MACOS-UPDATES.md) · [macOS development](docs/MACOS-DEVELOPMENT.md) (Chinese)
- [Web environment check](https://yoursjeyo.github.io/claude-switcher/)
- [Windows beta](windows/README.md) · [Linux beta](linux/README.md)

## License

AGPL-3.0-only © 2026 Claude Switcher Contributors

> New releases from November 2, 2026 are licensed under AGPL-3.0-only. Earlier releases remain available under the MIT license; rights already granted are unaffected.
