#!/bin/zsh
# 构建 release 版并打包成 ClipKit.app（不需要 Xcode 工程）。
# 用法：ClipKit/scripts/make-app.sh          → ClipKit/build/ClipKit.app
#       ClipKit/scripts/make-app.sh --open   → 打包后直接打开
set -euo pipefail
cd "${0:A:h}/.."

swift build -c release --product ClipKitApp
swift build -c release --product clipkit
BIN=$(swift build -c release --show-bin-path)

APP=build/ClipKit.app
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN/ClipKitApp" "$APP/Contents/MacOS/ClipKit"
# CLI 一起放进包里（MCP 和终端都用它）。macOS 文件名不分大小写，不能叫 clipkit，否则会覆盖 ClipKit
cp "$BIN/clipkit" "$APP/Contents/MacOS/clipkit-cli"

# 图标：Resources/ClipKit.icon 是 Icon Composer 文档（两层 SVG + icon.json，可以直接用 Icon Composer 打开改）。
# actool 把它编成 Assets.car（Liquid Glass 的分层图标）+ ClipKit.icns（旧系统 / Finder 预览用）
xcrun actool Resources/ClipKit.icon --compile "$APP/Contents/Resources" --platform macosx \
  --minimum-deployment-target 26.0 --app-icon ClipKit --output-partial-info-plist build/icon-info.plist >/dev/null

cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>ClipKit</string>
  <key>CFBundleDisplayName</key><string>ClipKit</string>
  <key>CFBundleIdentifier</key><string>local.clipkit.app</string>
  <key>CFBundleExecutable</key><string>ClipKit</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>26.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleIconFile</key><string>ClipKit</string>
  <key>CFBundleIconName</key><string>ClipKit</string>
</dict>
</plist>
PLIST

# 签名：钥匙串里有「ClipKit Local Signing」证书就用它——身份固定，重新构建后
# 完全磁盘访问权限、钥匙串「始终允许」都还认；没有才退回 ad-hoc（每次构建都算新 app，权限要重给）。
IDENTITY="ClipKit Local Signing"
if security find-certificate -c "$IDENTITY" >/dev/null 2>&1; then SIGN="$IDENTITY"; else SIGN="-"; echo "（没找到「$IDENTITY」证书，用 ad-hoc 签名）" >&2; fi
codesign --force --sign "$SIGN" "$APP/Contents/MacOS/clipkit-cli"
codesign --force --sign "$SIGN" "$APP"
echo "$PWD/$APP"
[[ "${1:-}" == "--open" ]] && open "$APP"
exit 0
