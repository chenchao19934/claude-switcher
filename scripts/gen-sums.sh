#!/bin/bash
# 重新生成仓库根 SHA256SUMS
# 维护纪律: core/、daemons/、installer/ 下任何文件改动后,提交前必须运行本脚本
cd "$(dirname "$0")/.." || exit 1
shasum -a 256 \
    core/claude-switch.sh \
    core/stun-probe.py \
    core/desktop-update.py \
    app/main.swift \
    app/plugins/PluginHost.swift \
    app/plugins/JiraPlugin.swift \
    app/plugins/TinyPNGPlugin.swift \
    app/plugins/OCRPlugin.swift \
    app/plugins/ImageConvertPlugin.swift \
    app/plugins/JSONEditorPlugin.swift \
    app/plugins/TodoPlugin.swift \
    app/plugins/TranslatePlugin.swift \
    app/plugins/AIService.swift \
    app/plugins/RecentApps.swift \
    assets/icon-2048.png \
    daemons/claude-bodyguard.sh \
    daemons/bodyguard-settings.py \
    daemons/tz-watchdog.sh \
    daemons/local.claude-bodyguard.plist \
    daemons/local.tz-watchdog.plist \
    daemons/local.claude-update.plist \
    installer/安装.command \
    installer/卸载.command > SHA256SUMS
echo "✓ SHA256SUMS 已更新"
