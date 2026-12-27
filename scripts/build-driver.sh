#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 构建「录音豆麦克风」虚拟声卡驱动（BeanMicDriver.driver）。
#
# 驱动源码不在本仓库里：这里在构建时下载固定版本的 BlackHole（GPL-3.0），核对哈希，
# 用编译期宏改成「一个对外可见的麦克风 + 一个隐藏的输出镜像」，再用系统自带的 clang 编出来。
# 只需要 Command Line Tools，不需要完整 Xcode。
#
#   scripts/build-driver.sh [输出目录]        默认输出到 .build/driver/BeanMicDriver.driver
#
# 生成的驱动是 BlackHole 的修改版，按 GPL-3.0 分发；许可与改动说明一并放进驱动包的 Resources。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$ROOT/.build/driver"
OUT_DIR="${1:-$WORK}"

# —— 固定的上游版本（BlackHole v0.7.1）——
BH_COMMIT="fd80bb03a7e64de91f95698acff67168d28ab195"
BH_SOURCE_SHA256="331639aa14a0d6e9ba2e1c95328aa747a1fd14b606b615e653ee3c43e9a4743b"   # BlackHole/BlackHole.c
BH_LICENSE_SHA256="d5134ba41d942612bdf5ab79b32b3ddc2458f55e16437390bd81be8f2e0811e0"  # LICENSE

# —— 我们的驱动身份（改了就等于换了一个设备，应用里选过的麦克风要重选）——
DRIVER_NAME="BeanMicDriver"
DRIVER_BUNDLE_ID="io.github.mmmelson.BeanMic.driver"
DRIVER_FACTORY_UUID="d4d8e770-e63d-42e0-8207-41a3d0d91202"
DRIVER_VERSION="1.0.0"
MIC_NAME="录音豆麦克风"          # 应用的麦克风列表里看到的名字
MIRROR_NAME="录音豆麦克风内部输出"  # 隐藏设备，只有 BeanMic 自己按 UID 找得到

SRC_DIR="$WORK/src"
mkdir -p "$SRC_DIR" "$OUT_DIR"

sha() { shasum -a 256 "$1" | awk '{print $1}'; }

fetch_source() {
  if [ -f "$SRC_DIR/BlackHole.c" ] && [ "$(sha "$SRC_DIR/BlackHole.c")" = "$BH_SOURCE_SHA256" ] \
     && [ -f "$SRC_DIR/LICENSE" ] && [ "$(sha "$SRC_DIR/LICENSE")" = "$BH_LICENSE_SHA256" ]; then
    return 0
  fi
  echo "==> 下载 BlackHole 源码（$BH_COMMIT）…"
  local tmp; tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  local tarball="$tmp/blackhole.tar.gz"
  if ! curl -fsSL --retry 2 --max-time 120 -o "$tarball" \
        "https://codeload.github.com/ExistentialAudio/BlackHole/tar.gz/$BH_COMMIT"; then
    echo "    codeload 下载失败，改用 gh api…"
    gh api "repos/ExistentialAudio/BlackHole/tarball/$BH_COMMIT" > "$tarball"
  fi
  mkdir -p "$tmp/x"
  tar -xzf "$tarball" -C "$tmp/x" --strip-components=1
  cp "$tmp/x/BlackHole/BlackHole.c" "$SRC_DIR/BlackHole.c"
  cp "$tmp/x/LICENSE" "$SRC_DIR/LICENSE"
}

fetch_source

[ "$(sha "$SRC_DIR/BlackHole.c")" = "$BH_SOURCE_SHA256" ] || { echo "BlackHole.c 哈希不符，停止构建" >&2; exit 1; }
[ "$(sha "$SRC_DIR/LICENSE")" = "$BH_LICENSE_SHA256" ] || { echo "LICENSE 哈希不符，停止构建" >&2; exit 1; }

# —— 改动 1：传输类型从 Virtual 改成 Unknown ——
# Chromium 系应用（Typeless、飞书、浏览器）会给 Virtual 类型的设备名加 "(Virtual)" 后缀，
# 有的应用（如 Typeless）还会把带这个后缀的设备从麦克风列表里过滤掉。源码里是写死的，只能改源码。
PATCHED="$WORK/$DRIVER_NAME.c"
sed 's/kAudioDeviceTransportTypeVirtual/kAudioDeviceTransportTypeUnknown/g' "$SRC_DIR/BlackHole.c" > "$PATCHED"
replaced="$(grep -c 'kAudioDeviceTransportTypeUnknown' "$PATCHED" || true)"
left="$(grep -c 'kAudioDeviceTransportTypeVirtual' "$PATCHED" || true)"
if [ "$replaced" != "2" ] || [ "$left" != "0" ]; then
  echo "传输类型补丁没有按预期生效（替换 $replaced 处，剩余 $left 处）" >&2
  exit 1
fi

BUNDLE="$OUT_DIR/$DRIVER_NAME.driver"
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/Contents/MacOS" "$BUNDLE/Contents/Resources"

echo "==> 编译 $DRIVER_NAME.driver…"
SDK="$(xcrun --show-sdk-path)"
# —— 改动 2：全部通过编译期宏完成 ——
#   · 设备 1：可见，只有输入（这就是各应用里选的麦克风）
#   · 设备 2：隐藏，只有输出（BeanMic 把录音豆的声音写到这里，设备 1 读出来）
#   · 只支持 48 kHz、2 声道；可以设为系统默认输入；不提供音量控制（避免被会议软件自动调小）
#   · 默认不对外出现（kBox_Aquired=false）：BeanMic 连上录音豆后才显示，离开/退出后隐藏
xcrun clang -O2 -fblocks -bundle \
  -arch arm64 -arch x86_64 -mmacosx-version-min=11.0 -isysroot "$SDK" \
  -Wno-deprecated-declarations -Wno-format-extra-args \
  "-DkDriver_Name=\"BeanMic\"" \
  "-DkPlugIn_BundleID=\"$DRIVER_BUNDLE_ID\"" \
  "-DkPlugIn_Icon=\"BeanMic.icns\"" \
  -DkHas_Driver_Name_Format=false \
  "-DkDevice_Name=\"$MIC_NAME\"" \
  "-DkDevice2_Name=\"$MIRROR_NAME\"" \
  "-DkManufacturer_Name=\"BeanMic\"" \
  -DkDevice_IsHidden=false -DkDevice2_IsHidden=true \
  -DkDevice_HasInput=true -DkDevice_HasOutput=false \
  -DkDevice2_HasInput=false -DkDevice2_HasOutput=true \
  -DkNumber_Of_Channels=2 -DkSampleRates=48000 \
  -DkEnableVolumeControl=false \
  -DkCanBeDefaultDevice=true -DkCanBeDefaultSystemDevice=false \
  -DkBox_Aquired=false \
  "$PATCHED" \
  -framework CoreAudio -framework CoreFoundation -framework Accelerate \
  -o "$BUNDLE/Contents/MacOS/$DRIVER_NAME"

cat > "$BUNDLE/Contents/Info.plist" << EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>zh_CN</string>
	<key>CFBundleExecutable</key>
	<string>$DRIVER_NAME</string>
	<key>CFBundleIdentifier</key>
	<string>$DRIVER_BUNDLE_ID</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>$DRIVER_NAME</string>
	<key>CFBundlePackageType</key>
	<string>BNDL</string>
	<key>CFBundleShortVersionString</key>
	<string>$DRIVER_VERSION</string>
	<key>CFBundleSignature</key>
	<string>????</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>CFPlugInFactories</key>
	<dict>
		<key>$DRIVER_FACTORY_UUID</key>
		<string>BlackHole_Create</string>
	</dict>
	<key>CFPlugInTypes</key>
	<dict>
		<key>443ABAB8-E7B3-491A-B985-BEB9187030DB</key>
		<array>
			<string>$DRIVER_FACTORY_UUID</string>
		</array>
	</dict>
</dict>
</plist>
EOF

cp "$SRC_DIR/LICENSE" "$BUNDLE/Contents/Resources/LICENSE"
cp "$ROOT/driver/NOTICE.md" "$BUNDLE/Contents/Resources/NOTICE.md"

codesign --force --sign - "$BUNDLE" >/dev/null 2>&1

echo "==> 驱动已生成：$BUNDLE"
lipo -archs "$BUNDLE/Contents/MacOS/$DRIVER_NAME" | sed 's/^/    架构：/'
