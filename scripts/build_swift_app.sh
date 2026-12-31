#!/usr/bin/env bash
# SwiftUI 版打包。默认生产包；--development 构建隔离的本地开发包。
# 生产包保持既有 bundle id（Tahoe 的状态栏授权、登录项都跟 bundle id 走）。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
PKG="$ROOT/swift"
ENTITLEMENTS="$PKG/TokenTracker.entitlements"

case "${1:---production}" in
  --production)
    APP_NAME="TokenTracker"
    BUNDLE_ID="com.tokentracker.desktop.v2"
    APP="$ROOT/dist/TokenTracker.app"
    ;;
  --development)
    APP_NAME="TokenTracker Dev"
    BUNDLE_ID="com.tokentracker.desktop.v2.dev"
    APP="$ROOT/build/TokenTracker Dev.app"
    ;;
  *)
    echo "用法：$0 [--production|--development]" >&2
    exit 2
    ;;
esac

# 版本号单一来源：TokenTrackerCore.version（设置页「关于」和更新检查读的也是它）
VERSION="$(sed -n 's/.*public static let version = "\([^"]*\)".*/\1/p' \
  "$PKG/Sources/TokenTrackerCore/TokenTrackerCore.swift")"
[ -n "$VERSION" ] || { echo "!! 解析不到 TokenTrackerCore.version" >&2; exit 1; }
echo "==> 版本 $VERSION"

# 私有账号 Worker 只需配置 HTTPS 来源，服务端密钥不进入客户端。
DEFAULT_CLOUD_URL="$(sed -n 's/.*public static let defaultOrigin = "\([^"]*\)".*/\1/p' \
  "$PKG/Sources/TokenTrackerCore/CloudAccount.swift")"
[ -n "$DEFAULT_CLOUD_URL" ] || { echo "!! 解析不到默认账号服务地址" >&2; exit 1; }
# 显式提供空值可以构建纯本地版本。
CLOUD_URL="${TOKENTRACKER_CLOUDFLARE_URL-$DEFAULT_CLOUD_URL}"
if [[ -n "$CLOUD_URL" && ! "$CLOUD_URL" =~ ^https://[a-zA-Z0-9.-]+(:[0-9]{1,5})?/?$ ]]; then
  echo "!! TOKENTRACKER_CLOUDFLARE_URL 必须是 HTTPS 根地址" >&2
  exit 2
fi

SDK_VER="$(xcrun --sdk macosx --show-sdk-version 2>/dev/null || true)"
if [ -z "$SDK_VER" ]; then
  SDK_PATH="$(xcrun --sdk macosx --show-sdk-path 2>/dev/null || true)"
  if [ -n "$SDK_PATH" ] && [ -f "$SDK_PATH/SDKSettings.plist" ]; then
    SDK_VER="$(plutil -extract Version raw "$SDK_PATH/SDKSettings.plist" 2>/dev/null || true)"
  fi
fi
[ -n "$SDK_VER" ] || { echo "!! 解析不到 macOS SDK 版本" >&2; exit 1; }

# SwiftPM 默认把 LC_BUILD_VERSION 的 sdk 压成 deployment target（14.0），
# 在 macOS 26+ 会回退到旧窗口外观；显式写入当前 SDK 版本以启用原生液态玻璃红绿灯与圆角，
# 同时保留 14.0 最低系统兼容。
LINKER_ARGS=(-Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$SDK_VER")

echo "==> swift build -c release (sdk $SDK_VER)"
swift build -c release --package-path "$PKG" "${LINKER_ARGS[@]}"
BIN="$PKG/.build/release/TokenTrackerApp"

EXPECTED_SDK="$SDK_VER"
[[ "$EXPECTED_SDK" == *.* ]] || EXPECTED_SDK="${EXPECTED_SDK}.0"
BUILT_SDK="$(otool -l "$BIN" | awk '
  $1 == "cmd" && $2 == "LC_BUILD_VERSION" { in_bv = 1; next }
  in_bv && $1 == "cmd" { in_bv = 0 }
  in_bv && $1 == "sdk" { print $2; exit }
')"
if [ "$BUILT_SDK" != "$EXPECTED_SDK" ]; then
  echo "!! $BIN 的 LC_BUILD_VERSION sdk 为 '${BUILT_SDK:-unknown}'，期望 '$EXPECTED_SDK'" >&2
  exit 1
fi

echo "==> 组装 $APP"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/TokenTracker"
cp "$PKG/.build/release/TokenTrackerHook" "$APP/Contents/MacOS/TokenTrackerHook"
codesign --force --sign - "$APP/Contents/MacOS/TokenTrackerHook"
# The App's localization loader resolves the SwiftPM bundle in Contents/Resources.
cp -R "$PKG/.build/release/TokenTracker_TokenTrackerApp.bundle" "$APP/Contents/Resources/"
for lang in en zh-Hans; do
  mkdir -p "$APP/Contents/Resources/$lang.lproj"
  cp "$PKG/Sources/TokenTrackerApp/Resources/$lang.lproj/InfoPlist.strings" "$APP/Contents/Resources/$lang.lproj/"
done
if [ -f "$ROOT/assets/icon.icns" ]; then
  cp "$ROOT/assets/icon.icns" "$APP/Contents/Resources/icon.icns"
fi
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>zh-Hans</string></array>
  <key>CFBundleName</key><string>${APP_NAME}</string>
  <key>CFBundleDisplayName</key><string>${APP_NAME}</string>
  <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
  <key>CFBundleVersion</key><string>${VERSION}</string>
  <key>CFBundleShortVersionString</key><string>${VERSION}</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleExecutable</key><string>TokenTracker</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>TokenTrackerCloudURL</key><string>${CLOUD_URL}</string>
  <!-- 「在终端继续」要向 Terminal / iTerm 发 AppleEvent。没有这条 usage string，
       macOS 不弹授权框、直接拒绝（errAEEventNotPermitted / -1743），
       osascript 非 0 退出，UI 上表现为「终端打开失败，命令已复制到剪贴板」。
       走 open -na 的 WezTerm / Ghostty 不需要授权，所以旧版是「有时」失败。 -->
  <key>NSAppleEventsUsageDescription</key>
  <string>用于在你选择的终端里打开并恢复会话。</string>
</dict>
</plist>
PLIST
plutil -lint "$APP/Contents/Info.plist" >/dev/null

echo "==> 本地 ad-hoc 签名（带 automation entitlement）"
# 签名失败必须报错：entitlement 丢了「在终端继续」会静默退化成剪贴板降级
codesign --force --sign - --entitlements "$ENTITLEMENTS" "$APP"

# LaunchServices 可能仅因产物出现在仓库内，就登记第二个生产 bundle 路径。
# 保留构建产物，但注销这一精确路径，避免与 /Applications 安装包竞争菜单栏身份。
if [ "$BUNDLE_ID" = "com.tokentracker.desktop.v2" ]; then
  LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
  if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -u "$APP" >/dev/null 2>&1 || true
  fi
fi

echo ""
echo "✅ 完成：$APP (v$VERSION)"
if [ "$BUNDLE_ID" = "com.tokentracker.desktop.v2" ]; then
  echo "   本地开发运行：./scripts/run_swift_dev.sh"
else
  echo "   运行：open \"build/TokenTracker Dev.app\""
fi
