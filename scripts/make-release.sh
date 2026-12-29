#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 打一个下载就能装的磁盘映像：dist/BeanMic.dmg
# 里面是 BeanMic.app（Apple 芯片和 Intel 通用）、「应用程序」文件夹的快捷方式，和一页安装说明。
#
#   scripts/make-release.sh
#
# 没有 Developer ID 证书时应用是 ad-hoc 签名、没有经过苹果公证：下载的人第一次打开时，
# 要在「系统设置 › 隐私与安全性」里点一次「仍要打开」。安装说明里写了这一步。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP="$ROOT/.build/app/BeanMic.app"
DIST="$ROOT/dist"
DMG="$DIST/BeanMic.dmg"

"$ROOT/scripts/build-app.sh" --universal --no-install

echo "==> 检查应用包…"
codesign --verify --strict "$APP"
for binary in "$APP/Contents/MacOS/BeanMic" "$APP/Contents/Resources/BeanMicDriver.driver/Contents/MacOS/"*; do
  echo "    $(basename "$binary")：$(lipo -archs "$binary")"
  # 发出去的东西里不能带构建机器上的路径
  if LC_ALL=C grep -aq -e "$HOME" -e "/Users/" "$binary"; then
    echo "    $(basename "$binary") 里带着本机路径，不打包" >&2
    exit 1
  fi
done

if LC_ALL=C grep -raq -e "$HOME" "$APP"; then
  echo "    应用包里带着本机路径，不打包" >&2
  exit 1
fi

echo "==> 生成磁盘映像…"
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
ditto "$APP" "$STAGE/BeanMic.app"
ln -s /Applications "$STAGE/应用程序"
cat > "$STAGE/安装说明.txt" << 'NOTE'
BeanMic：把安克 AI 录音豆（soundcore Work / 飞书 AI 录音豆）变成 Mac 的麦克风

1. 把 BeanMic 拖进旁边的「应用程序」文件夹，再从「应用程序」里打开它。

2. 第一次打开时，系统会提示无法验证这个应用（它没有经过苹果公证）。关掉提示，
   不要点「移到废纸篓」；打开「系统设置 › 隐私与安全性」，往下翻到 BeanMic 那一行，
   点「仍要打开」，再确认一次。只需要这一次。

3. 系统问蓝牙权限时点「允许」。然后点菜单栏上的录音豆图标：
   · 在列表里点你的那一颗录音豆（手机飞书正连着它时 Mac 找不到，先退出手机飞书）；
   · 点「安装『录音豆麦克风』…」，输入一次电脑密码；
   · 应用里的麦克风选「跟随系统」。

完整说明：https://github.com/mmmelson/beanmic
NOTE
mkdir -p "$DIST"
rm -f "$DMG"
hdiutil create -volname "BeanMic" -srcfolder "$STAGE" -fs HFS+ -format UDZO -ov "$DMG" >/dev/null
hdiutil verify "$DMG" >/dev/null 2>&1 || { echo "磁盘映像校验没通过" >&2; exit 1; }
(cd "$DIST" && shasum -a 256 BeanMic.dmg > BeanMic.dmg.sha256)

echo "==> 完成：$DMG（$(du -h "$DMG" | awk '{print $1}')）"
echo "    SHA-256：$(awk '{print $1}' "$DMG.sha256")"
