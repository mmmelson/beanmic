#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 构建并安装 BeanMic.app（菜单栏应用，内带「录音豆麦克风」驱动）。
# 只需要 Command Line Tools，不需要完整 Xcode。
#
#   scripts/build-app.sh            构建并安装到 ~/Applications/BeanMic.app
#   scripts/build-app.sh --open     装好后顺手打开
#
# 可用的环境变量：
#   BEANMIC_INSTALL_DIR     安装目录（默认 ~/Applications）
#   BEANMIC_SIGN_IDENTITY   签名身份（默认：本机的 Apple Development 证书，没有就用 ad-hoc）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUNDLE_ID="${BEANMIC_BUNDLE_ID:-io.github.mmmelson.BeanMic}"
VERSION="2.0.0"
INSTALL_DIR="${BEANMIC_INSTALL_DIR:-$HOME/Applications}"
APP="$INSTALL_DIR/BeanMic.app"
STAGE="$ROOT/.build/app"
STAGED_APP="$STAGE/BeanMic.app"
OPEN_AFTER=false
[ "${1:-}" = "--open" ] && OPEN_AFTER=true

cd "$ROOT"
BUILD_NUMBER="$(git rev-list --count HEAD 2>/dev/null || echo 1)"

echo "==> 编译 BeanMic（release）…"
swift build -c release --quiet

echo "==> 准备麦克风驱动…"
"$ROOT/scripts/build-driver.sh" "$STAGE/driver" >/dev/null

echo "==> 生成图标…"
ICON_DIR="$ROOT/.build/icon"
ICNS="$ICON_DIR/BeanMic.icns"
if [ ! -f "$ICNS" ] || [ "$ROOT/scripts/make-icon.swift" -nt "$ICNS" ]; then
  mkdir -p "$ICON_DIR"
  rm -rf "$ICON_DIR/BeanMic.iconset"
  xcrun swiftc -O "$ROOT/scripts/make-icon.swift" -o "$ICON_DIR/make-icon" 2>/dev/null
  "$ICON_DIR/make-icon" "$ICON_DIR/BeanMic.iconset"
  iconutil -c icns "$ICON_DIR/BeanMic.iconset" -o "$ICNS"
fi

echo "==> 组装应用包…"
rm -rf "$STAGED_APP"
mkdir -p "$STAGED_APP/Contents/MacOS" "$STAGED_APP/Contents/Resources"
cp "$ROOT/.build/release/BeanMic" "$STAGED_APP/Contents/MacOS/BeanMic"
cp "$ICNS" "$STAGED_APP/Contents/Resources/BeanMic.icns"
cp "$ROOT/LICENSE" "$ROOT/NOTICE" "$STAGED_APP/Contents/Resources/"
cp -R "$STAGE/driver/BeanMicDriver.driver" "$STAGED_APP/Contents/Resources/BeanMicDriver.driver"
# 驱动在「音频 MIDI 设置」里显示的图标
cp "$ICNS" "$STAGED_APP/Contents/Resources/BeanMicDriver.driver/Contents/Resources/BeanMic.icns"

cat > "$STAGED_APP/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleDisplayName</key>
    <string>BeanMic</string>
    <key>CFBundleExecutable</key>
    <string>BeanMic</string>
    <key>CFBundleIconFile</key>
    <string>BeanMic</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>BeanMic</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>${VERSION}</string>
    <key>CFBundleVersion</key>
    <string>${BUILD_NUMBER}</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSBluetoothAlwaysUsageDescription</key>
    <string>BeanMic 需要通过蓝牙连接你的录音豆，把它的声音接到这台 Mac 上当麦克风用。</string>
    <key>NSHumanReadableCopyright</key>
    <string>Apache-2.0 · 内置驱动为 GPL-3.0，见应用包内的 NOTICE</string>
</dict>
</plist>
EOF

# 签名：有本机的 Apple Development 证书就用它（重新构建后蓝牙权限不用重新允许），否则 ad-hoc。
# 先签驱动（它是独立的程序，有自己的标识），再签应用；不用 --deep，免得把应用的标识盖到驱动上。
SIGN_ID="${BEANMIC_SIGN_IDENTITY:-}"
if [ -z "$SIGN_ID" ]; then
  SIGN_ID="$(security find-identity -v -p codesigning 2>/dev/null | awk -F'"' '/Apple Development:/{print $2; exit}' || true)"
fi
if [ -n "$SIGN_ID" ]; then
  echo "==> 签名（本机开发证书）…"
else
  echo "==> 签名（ad-hoc：每次重新构建后，系统会再问一次蓝牙权限）…"
  SIGN_ID="-"
fi
sign() {
  local output
  if ! output="$(codesign "$@" 2>&1)"; then
    echo "$output" >&2
    exit 1
  fi
}
sign --force --sign "$SIGN_ID" "$STAGED_APP/Contents/Resources/BeanMicDriver.driver"
sign --force --sign "$SIGN_ID" --identifier "$BUNDLE_ID" "$STAGED_APP"
sign --verify --strict "$STAGED_APP"

echo "==> 安装到 $APP…"
if pgrep -x BeanMic >/dev/null 2>&1; then
  # 让正在运行的那份自己收尾（它会先结束并清理自己开的临时收音），最多等 12 秒
  pkill -TERM -x BeanMic 2>/dev/null || true
  for _ in $(seq 1 48); do
    pgrep -x BeanMic >/dev/null 2>&1 || break
    sleep 0.25
  done
  pkill -KILL -x BeanMic 2>/dev/null || true
fi
mkdir -p "$INSTALL_DIR"
rm -rf "$APP"
ditto "$STAGED_APP" "$APP"

echo "==> 完成：$APP"
if $OPEN_AFTER; then
  open "$APP"
else
  echo "    打开： open \"$APP\""
fi
