#!/bin/bash
# Claude 切换器 - macOS 打包脚本（本地与 CI 共用）
# 用法: bash scripts/package-macos.sh [版本号]
#       PACKAGE_ARCH=arm64|x86_64 bash scripts/package-macos.sh [版本号]   # 交叉编译另一架构
# 产物: build/ClaudeSwitcher-<版本>-macos-<架构>.zip
#       build/ClaudeSwitcher-<版本>-macos-<架构>.dmg
#       build/ClaudeSwitcher-<版本>-installer-kit.zip
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

VERSION="${1:-0.0.0-dev}"
case "$VERSION" in
    ''|*[!0-9A-Za-z._-]*)
        echo "✗ 版本号只能包含字母、数字、点、下划线和连字符: $VERSION" >&2
        exit 1
        ;;
esac

APP_NAME="Claude切换器"
BUILD="$ROOT/build"
APP="$BUILD/$APP_NAME.app"
# 默认按本机架构打包。发布流水线用 PACKAGE_ARCH 在同一台 runner 上交叉编译另一架构，
# 不依赖 GitHub 的 macOS arm64 托管 runner（容量不足时排不到）。
HOST_ARCH="$(uname -m)"
ARCH="${PACKAGE_ARCH:-$HOST_ARCH}"
if [ -n "${PACKAGE_ARCH:-}" ]; then
    case "$ARCH" in
        arm64|x86_64) ;;
        *) echo "✗ PACKAGE_ARCH 只支持 arm64 或 x86_64: $ARCH" >&2; exit 1 ;;
    esac
fi
if [ "$ARCH" != "$HOST_ARCH" ] && { [ -n "${WIDGET_SIGN_IDENTITY:-}" ] || [ -n "${WIDGET_APP_GROUP:-}" ]; }; then
    echo "✗ 小组件只能按本机架构构建，不能与交叉编译（PACKAGE_ARCH=${ARCH}）同时使用" >&2
    exit 1
fi
case "$ARCH" in
    arm64)  ARCH_LABEL="arm64" ;;
    x86_64) ARCH_LABEL="x86_64" ;;
    *)      ARCH_LABEL="$ARCH" ;;
esac
ZIP="$BUILD/ClaudeSwitcher-$VERSION-macos-$ARCH_LABEL-app-only.zip"
DMG="$BUILD/ClaudeSwitcher-$VERSION-macos-$ARCH_LABEL-app-only.dmg"
UPDATE_ZIP="$BUILD/ClaudeSwitcher-$VERSION-macos-$ARCH_LABEL-update.zip"
KIT_NAME="ClaudeSwitcher-$VERSION"
KIT_ZIP="$BUILD/ClaudeSwitcher-$VERSION-installer-kit.zip"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/claude-switcher-package.XXXXXX")"
cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

mkdir -p "$BUILD"
rm -rf "$APP" "$ZIP" "$DMG" "$KIT_ZIP" "$UPDATE_ZIP"

echo "==> 编译 $APP_NAME $VERSION ($ARCH_LABEL)"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$ROOT/core/desktop-update.py" "$APP/Contents/Resources/desktop-update.py"
swiftc -O -parse-as-library -warnings-as-errors \
    -target "$ARCH-apple-macos13.0" \
    "$ROOT/app/main.swift" "$ROOT/app/plugins/"*.swift \
    -o "$APP/Contents/MacOS/ClaudeSwitcher" \
    -framework SwiftUI -framework AppKit
BUILT_ARCH="$(lipo -archs "$APP/Contents/MacOS/ClaudeSwitcher")"
if [ "$BUILT_ARCH" != "$ARCH" ]; then
    echo "✗ 可执行文件架构为 ${BUILT_ARCH}，与目标 $ARCH 不符，已停止打包" >&2
    exit 1
fi

echo "==> 生成图标"
ICONSET="$WORK/AppIcon.iconset"
mkdir -p "$ICONSET"
for SZ in 16 32 128 256 512; do
    sips -z "$SZ" "$SZ" "$ROOT/assets/icon-2048.png" \
        --out "$ICONSET/icon_${SZ}x${SZ}.png" >/dev/null
    sips -z $((SZ * 2)) $((SZ * 2)) "$ROOT/assets/icon-2048.png" \
        --out "$ICONSET/icon_${SZ}x${SZ}@2x.png" >/dev/null
done
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"

echo "==> 写入 Info.plist"
APP_SOURCE_SHA=$(cat "$ROOT/app/main.swift" "$ROOT/app/plugins/"*.swift | shasum -a 256 | awk '{print $1}')
APP_ICON_SHA=$(shasum -a 256 "$ROOT/assets/icon-2048.png" | awk '{print $1}')
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>ClaudeSwitcher</string>
	<key>CFBundleIdentifier</key><string>local.claude-switcher</string>
	<key>CFBundleName</key><string>Claude切换器</string>
	<key>CFBundleDisplayName</key><string>Claude切换器</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>$VERSION</string>
	<key>CFBundleVersion</key><string>$VERSION</string>
	<key>LSMinimumSystemVersion</key><string>13.0</string>
	<key>CFBundleIconFile</key><string>AppIcon</string>
	<key>NSHighResolutionCapable</key><true/>
	<key>LSUIElement</key><true/>
	<key>ClaudeSwitcherAppSourceSHA256</key><string>$APP_SOURCE_SHA</string>
	<key>ClaudeSwitcherIconSourceSHA256</key><string>$APP_ICON_SHA</string>
	<key>CFBundleURLTypes</key><array><dict>
		<key>CFBundleURLName</key><string>local.claude-switcher</string>
		<key>CFBundleURLSchemes</key><array><string>claude-switcher</string></array>
	</dict></array>
</dict>
</plist>
EOF
plutil -lint "$APP/Contents/Info.plist" >/dev/null

if codesign --force --deep -s - "$APP" >/dev/null 2>&1; then
    echo "✓ ad-hoc 签名完成"
else
    echo "✗ ad-hoc 签名失败，已停止打包" >&2
    exit 1
fi

# 提供真实签名身份时，将原生 Widget 一并嵌入，再生成 ZIP / DMG。
if [ -n "${WIDGET_SIGN_IDENTITY:-}" ] || [ -n "${WIDGET_APP_GROUP:-}" ]; then
    if [ -z "${WIDGET_SIGN_IDENTITY:-}" ] || [ -z "${WIDGET_APP_GROUP:-}" ]; then
        echo "✗ 小组件构建需要同时设置 WIDGET_SIGN_IDENTITY 和 WIDGET_APP_GROUP" >&2
        exit 1
    fi
    bash "$ROOT/scripts/build-macos-widget.sh" --embed "$APP" \
        --identity "$WIDGET_SIGN_IDENTITY" --app-group "$WIDGET_APP_GROUP"
fi

NOTE="$WORK/安装说明.txt"
cat > "$NOTE" <<'NOTE_EOF'
这是仅包含 macOS 界面 App 的安装包，不含核心脚本与守护进程。

首次使用请下载 installer-kit.zip，解压后双击 installer/安装.command。
若已安装过核心脚本，可把本 App 拖入「应用程序」覆盖旧版界面。

未安装核心脚本时，App 会提示「还差一步：安装核心脚本」并提供下载入口。
NOTE_EOF

echo "==> 生成 macOS zip(app-only)"
APP_STAGE="$WORK/appstage"
mkdir -p "$APP_STAGE"
ditto "$APP" "$APP_STAGE/$APP_NAME.app"
cp "$NOTE" "$APP_STAGE/安装说明.txt"
ditto -c -k --norsrc --noextattr "$APP_STAGE" "$ZIP"

echo "==> 生成 DMG(app-only)"
DMG_STAGE="$WORK/dmg"
mkdir -p "$DMG_STAGE"
ditto "$APP" "$DMG_STAGE/$APP_NAME.app"
cp "$NOTE" "$DMG_STAGE/安装说明.txt"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create -quiet -volname "$APP_NAME" -srcfolder "$DMG_STAGE" \
    -ov -format UDZO "$DMG" >/dev/null

echo "==> 生成架构对应的完整更新包"
UPDATE_STAGE="$WORK/update"
mkdir -p "$UPDATE_STAGE/core" "$UPDATE_STAGE/daemons"
ditto "$APP" "$UPDATE_STAGE/$APP_NAME.app"
cp "$ROOT/core/claude-switch.sh" "$ROOT/core/stun-probe.py" "$ROOT/core/desktop-update.py" "$UPDATE_STAGE/core/"
cp "$ROOT/daemons/claude-bodyguard.sh" "$ROOT/daemons/tz-watchdog.sh" "$ROOT/daemons/bodyguard-settings.py" "$UPDATE_STAGE/daemons/"
printf '%s\n' "$VERSION" > "$UPDATE_STAGE/VERSION"
(
    cd "$UPDATE_STAGE"
    shasum -a 256 core/claude-switch.sh core/stun-probe.py core/desktop-update.py \
        daemons/claude-bodyguard.sh daemons/tz-watchdog.sh daemons/bodyguard-settings.py > SHA256SUMS
)
# zipfile 正确标记中文文件名为 UTF-8，并保存客户端解包所需的可执行权限。
python3 -I -B - "$UPDATE_STAGE" "$UPDATE_ZIP" <<'PY'
from pathlib import Path
import sys
import zipfile
root, target = map(Path, sys.argv[1:])
with zipfile.ZipFile(target, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
    for path in sorted(root.rglob("*")):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise SystemExit("更新包包含不支持的文件类型，已中止")
        archive.write(path, path.relative_to(root).as_posix())
PY

echo "==> 生成 installer kit"
KIT_ROOT="$WORK/$KIT_NAME"
mkdir -p "$KIT_ROOT"
for FILE in README.md README.en.md AGENTS.md SECURITY.md LICENSE SHA256SUMS; do
    cp "$ROOT/$FILE" "$KIT_ROOT/"
done
printf '%s\n' "$VERSION" > "$KIT_ROOT/VERSION"
for DIR in core daemons installer app; do
    ditto "$ROOT/$DIR" "$KIT_ROOT/$DIR"
done
mkdir -p "$KIT_ROOT/assets" "$KIT_ROOT/docs"
mkdir -p "$KIT_ROOT/docs/images"
mkdir -p "$KIT_ROOT/scripts"
cp "$ROOT/scripts/build-macos-widget.sh" "$ROOT/scripts/package-macos.sh" "$ROOT/scripts/verify-macos-update.py" "$KIT_ROOT/scripts/"
cp "$ROOT/docs/MACOS-WIDGET.md" "$ROOT/docs/MACOS-UPDATES.md" "$KIT_ROOT/docs/"
cp "$ROOT/assets/icon-2048.png" "$KIT_ROOT/assets/"
cp "$ROOT/docs/screenshot.png" "$KIT_ROOT/docs/"
cp "$ROOT/docs/images/macos-background-polling.png" "$ROOT/docs/images/macos-switcher-page.png" "$KIT_ROOT/docs/images/"
chmod +x "$KIT_ROOT/installer/安装.command" "$KIT_ROOT/installer/卸载.command"
for ITEM in \
    README.md README.en.md AGENTS.md SECURITY.md LICENSE SHA256SUMS VERSION \
    core/claude-switch.sh core/stun-probe.py core/desktop-update.py daemons/claude-bodyguard.sh daemons/bodyguard-settings.py installer/安装.command \
    app/main.swift app/plugins/PluginHost.swift app/plugins/JiraPlugin.swift app/plugins/TinyPNGPlugin.swift app/plugins/OCRPlugin.swift app/plugins/ImageConvertPlugin.swift app/plugins/JSONEditorPlugin.swift app/plugins/TodoPlugin.swift app/plugins/TranslatePlugin.swift app/plugins/AIService.swift app/plugins/RecentApps.swift assets/icon-2048.png docs/MACOS-UPDATES.md docs/screenshot.png docs/images/macos-background-polling.png; do
    if [ ! -e "$KIT_ROOT/$ITEM" ]; then
        echo "✗ installer kit 缺少 $ITEM" >&2
        exit 1
    fi
done
ditto -c -k --keepParent --norsrc --noextattr "$KIT_ROOT" "$KIT_ZIP"

echo ""
echo "✓ 打包完成:"
for FILE in "$ZIP" "$DMG" "$UPDATE_ZIP" "$KIT_ZIP"; do
    [ -f "$FILE" ] || { echo "✗ 缺少产物 $FILE" >&2; exit 1; }
    printf '  %-58s %8s\n' "$(basename "$FILE")" "$(du -h "$FILE" | cut -f1)"
done
