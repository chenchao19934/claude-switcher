<div align="center">

# ClaudeSwitcher

**A fail-closed local environment manager for multiple Claude accounts**

[中文](README.md) · [Releases](https://github.com/YOURSJEYO/claude-switcher/releases/latest) · [Issues](https://github.com/YOURSJEYO/claude-switcher/issues)

<img src="assets/icon-2048.png" width="120">

</div>

---

## What it is

ClaudeSwitcher keeps several Claude accounts on one Mac without letting their
local state mix. Each account has its own device fingerprint, sign-in
credentials, and application data; switching swaps those directories atomically
instead of signing out and back in.

Before Claude starts, the app runs a 14-point audit of the machine's network and
regional environment. If a blocking check fails, the app is not launched. A
resident bodyguard stops the protected application when the tunnel drops,
closing the window in which traffic could leave outside the proxy.

## Features

- **14-point preflight audit** — proxy core, TUN interface, exit country, IP stability, time zone, locale, IPv6, DNS leakage, WebRTC candidates, bodyguard status, pinned routing, browser language, ASN type, and Claude reachability.
- **Snapshot switching** — archives and restores whole account directories; APFS copy-on-write cloning avoids duplicating unchanged data.
- **Fail-closed bodyguard** — checks the proxy kernel and virtual interface every ten seconds and terminates protected processes when the tunnel is lost.
- **Drift watchdog** — records a baseline for time zone and proxy settings and rolls back silent changes made by other software.
- **Multiple proxy clients** — detects Clash Verge, FlClash, Shadowrocket, sing-box, ClashX, and Surge, with an automatic mode. Clash Verge and FlClash repairs install and verify routing rules with rollback; other non-Clash clients keep their own configuration.
- **Region adaptation** — captures the exit country, time zone, and locale at install time and re-locks all three after moving to a different node.
- **Pinned routing** — places Claude domains and supporting services above third-party rule sets.
- **WebRTC leak probe** — a standard-library STUN client that compares global and local vantage points to distinguish a proxied path from a direct one.
- **Automatic updates** — a user-level launchd agent checks every 12 hours, verifies artifact hashes, and rolls back if the post-update self-check fails.
- **Diagnostics** — a standalone proxy check reports transport results for the Claude web and API endpoints without reading account data.
- **Native menu bar UI** — a SwiftUI app compiled directly with `swiftc`, with no Xcode project and no third-party dependencies.
- **Optional plugins (macOS)** — built-in, launcher-style plugins that are off by default and isolated from the audit, switching, and daemon code. **Jira** lists your open issues and bugs plus your recently viewed issues (paged, loading more as you scroll) and transitions their status, using an Atlassian API token stored in the login keychain. **TinyPNG** batch-compresses PNG/JPG/WebP files you drop in and lets you copy the results or overwrite the originals; it is a native port of the uTools plugin of the same name that talks only to the official Tinify API (bring your own free API key), and images are uploaded to `api.tinify.com` only after you add them. **OCR** extracts text from images and automatically recognizes an image already on the clipboard when you open it; it runs entirely on-device with Apple's Vision framework, so nothing is uploaded and no key is needed. With OCR enabled, copying an image and summoning the panel shows its thumbnail in the search field and preselects OCR, so Return starts recognition (the panel only reads the clipboard for an in-memory thumbnail; this can be turned off in Manage Plugins), and a "Translate" button hands the recognized text to the translation plugin. **JSON editor** formats, validates (with line/column errors), minifies, sorts keys, escapes and filters by path, and keeps a history sidebar that is recorded when you leave the plugin, hide the panel or quit; it works offline and stores the history as plain text in `~/Library/Application Support/claude-switcher/plugins/json/history.json` (owner-only), where entries can be deleted or cleared from the sidebar. **Todo** keeps grouped to-do lists (stored as plain text in `~/Library/Application Support/claude-switcher/plugins/todo/todos.json`, owner-only) and can ask an AI model to turn pasted text into to-dos or to write a daily, weekly or monthly report from them. **AI Translate** translates text into a chosen language (Chinese ⇄ English automatically by default), from the plugin, from the launcher (`fy some text`) or from OCR results; the source text is sent to your configured provider only when you start a translation, nothing is stored, and unlike the uTools plugin that inspired it, it does not type into other apps (that needs Accessibility permission) — copy and paste instead. Plugins that call a model share one global **AI model** setting instead of carrying their own: pick a provider once (Zhipu GLM, SiliconFlow, DeepSeek, Qwen, Kimi, Doubao, OpenAI, Claude, Gemini, Groq, OpenRouter, xAI, a local Ollama, or any OpenAI-/Anthropic-compatible endpoint), store its API key in the login keychain, and edit each plugin's prompt rules there. There is no legitimate key-less free API; free options are the providers with a free tier (a key is still required) or a local Ollama model. A model is called only after you press Generate, and except for a local model the content you submit is sent to the provider you chose. An opt-in **recent apps** row (off by default) lists recently used applications on the launcher home and lets you search and open apps by name or pinyin, using the read-only Spotlight index; Claude Desktop is never listed there because it must be launched through the switcher. The panel's home is a launcher: a fresh install shows three tiles — "Claude Switcher", "Manage Plugins" and "Check for Updates" — and enabled plugins appear alongside them; tiles can be selected with the arrow keys and opened with Return. Opening the panel does not run the 14-item audit, entering the switcher does; the global-shortcut setting lives on the update page; the 10-second background monitor is unchanged and launching Claude or switching accounts still re-runs the full audit. Third-party uTools plugins cannot be installed directly, because they need Electron and Node.js and would run external code. See [docs/PLUGINS.md](docs/PLUGINS.md) (Chinese).
- **Web check page** — a static browser-side check for exit IP, time zone, language, WebRTC, IPv6, and common fingerprint signals.
- **Windows and Linux ports (beta)** — PowerShell and bash implementations with the same audit and switching model. Windows also includes A–D accounts, proxy-client switching, read-only inspection tools, isolated browsing, standalone proxy diagnostics, and encrypted `.csnap` snapshots (not compatible with macOS DMG). New Windows UI and runtime flows still require hardware verification; static checks are not a substitute.

## Install

### Download (recommended)

Open the [latest release](https://github.com/YOURSJEYO/claude-switcher/releases/latest):

| Asset | Use |
|---|---|
| `ClaudeSwitcher-<version>-installer-kit.zip` | Full first-time install. Unzip and double-click `installer/安装.command`; it installs the core script, daemons, and desktop app. |
| `ClaudeSwitcher-<version>-macos-arm64-app-only.dmg` / `.zip` | The macOS app bundle only (no core scripts); for machines where the core is already installed. First-time installs should use the installer kit. |
| `ClaudeSwitcher-<version>-windows.zip` | Windows scripts (beta). See `windows/README.md`. |
| `ClaudeSwitcher-<version>-linux.tar.gz` | Linux scripts (beta). See `linux/README.md`. |

macOS builds are ad-hoc signed and not notarized. If Gatekeeper blocks the first
launch, open the app from the context menu or allow it under **System Settings →
Privacy & Security**. Each release includes `SHA256SUMS-release.txt`.

Requirements: macOS 13 or later, a proxy client with TUN support, the Claude
desktop app, and Python 3.

### From source

```bash
git clone https://github.com/YOURSJEYO/claude-switcher.git
cd claude-switcher
# Then double-click installer/安装.command
```

The installer detects the proxy client, proxy group, and regional target, then
builds the desktop app locally. To build and package manually:

```bash
bash scripts/package-macos.sh 1.0.0
```

Artifacts are written to `build/`.

## Usage

1. Open **Claude切换器** and wait for the 14 checks.
2. If everything is green, choose an account and launch Claude. If a blocking
   check is red, use the one-click repair action.
3. Sign in once for each additional account; later switches keep sessions
   independent.
4. After changing to a node in another country, run
   `~/.local/bin/claude-switch.sh set-region`.

The full command set, menu bar behavior, and troubleshooting notes are in the
[Chinese README](README.md) and [AGENTS.md](AGENTS.md).

## Disclaimer

This project is intended for managing the local environment and sign-in state of
multiple Claude accounts in supported regions, for people who are traveling,
living abroad, or otherwise legitimately located in a supported region. Please
follow Anthropic's Terms of Service. Do not use it for account resale, account
sharing, registering accounts on behalf of others, or circumventing regional
restrictions.

Local environment checks only inspect and configure this machine. They do not
change server-side records and do not guarantee that an account will not be
restricted. The software is provided as-is under the GNU Affero General Public
License, version 3 only (AGPL-3.0-only); you are responsible for how you use it.

## Links

- [中文说明](README.md)
- [Releases](https://github.com/YOURSJEYO/claude-switcher/releases)
- [Issues](https://github.com/YOURSJEYO/claude-switcher/issues)
- [Security policy](SECURITY.md)
- [Agent handoff guide](AGENTS.md)
- [Web environment check](https://yoursjeyo.github.io/claude-switcher/)
- [Windows beta](windows/README.md) · [Linux beta](linux/README.md)

## License

AGPL-3.0-only © 2026 Claude Switcher Contributors

> New releases from November 2, 2026 are licensed under AGPL-3.0-only. Earlier releases remain available under the MIT license; rights already granted are unaffected.
