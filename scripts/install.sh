#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 用命令行下载并安装最新版的 BeanMic：
#
#   curl -fsSL https://raw.githubusercontent.com/mmmelson/beanmic/main/scripts/install.sh | bash
#
# 从 GitHub 下载最新发布的 BeanMic.dmg，核对 SHA-256，装进「应用程序」并打开。
# 已经装过的，原地换成新版（正在运行的那份先让它自己收尾退出）。
# 命令行下载的文件不带「来自互联网」的标记，所以打开时不会被系统拦下，不用去点「仍要打开」。
#
# 可用的环境变量：
#   BEANMIC_INSTALL_DIR   装到哪个目录（默认：已经装过的位置；没装过就是 /Applications，没有写权限时用 ~/Applications）
#   BEANMIC_NO_OPEN=1     装好后不打开
set -euo pipefail

REPO="mmmelson/beanmic"
BASE="https://github.com/$REPO/releases/latest/download"

major="$(sw_vers -productVersion | cut -d. -f1)"
if [ "$major" -lt 14 ]; then
  echo "BeanMic 需要 macOS 14 及以上，这台是 $(sw_vers -productVersion)。" >&2
  exit 1
fi

if [ -n "${BEANMIC_INSTALL_DIR:-}" ]; then
  DEST="$BEANMIC_INSTALL_DIR"
elif [ -d "/Applications/BeanMic.app" ]; then
  DEST="/Applications"
elif [ -d "$HOME/Applications/BeanMic.app" ]; then
  DEST="$HOME/Applications"
elif [ -w "/Applications" ]; then
  DEST="/Applications"
else
  DEST="$HOME/Applications"
fi
APP="$DEST/BeanMic.app"

TMP="$(mktemp -d)"
MNT="$TMP/mnt"
cleanup() {
  hdiutil detach "$MNT" -quiet 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT

echo "==> 下载 BeanMic.dmg…"
curl -fL --retry 3 --progress-bar -o "$TMP/BeanMic.dmg" "$BASE/BeanMic.dmg"
curl -fsSL --retry 3 -o "$TMP/BeanMic.dmg.sha256" "$BASE/BeanMic.dmg.sha256"

expected="$(awk '{print $1}' "$TMP/BeanMic.dmg.sha256")"
actual="$(shasum -a 256 "$TMP/BeanMic.dmg" | awk '{print $1}')"
if [ -z "$expected" ] || [ "$expected" != "$actual" ]; then
  echo "下载的文件和发布页上的校验值对不上，没有安装。可以重新运行一次。" >&2
  exit 1
fi
echo "    校验通过"

mkdir -p "$MNT"
hdiutil attach "$TMP/BeanMic.dmg" -nobrowse -readonly -mountpoint "$MNT" -quiet
codesign --verify --strict "$MNT/BeanMic.app"

# 要替换的那一份正在运行：先让它自己收尾（它会结束并清理自己开的临时收音），最多等 12 秒
for pid in $(pgrep -x BeanMic || true); do
  case "$(ps -o comm= -p "$pid" 2>/dev/null)" in
    "$APP"/*)
      echo "==> 先退出正在运行的 BeanMic…"
      kill -TERM "$pid" 2>/dev/null || true
      for _ in $(seq 1 48); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.25
      done
      kill -KILL "$pid" 2>/dev/null || true
      ;;
  esac
done

echo "==> 安装到 $APP…"
mkdir -p "$DEST"
rm -rf "$APP"
ditto "$MNT/BeanMic.app" "$APP"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist" 2>/dev/null || echo '?')"

if [ "${BEANMIC_NO_OPEN:-}" != "1" ]; then
  open "$APP"
fi

cat << NOTE
==> 完成：BeanMic $version

接下来（都在菜单栏上的录音豆图标里）：
  · 系统问蓝牙权限时点「允许」；
  · 在列表里点你的那一颗录音豆（手机飞书正连着它时 Mac 找不到，先退出手机飞书）；
  · 点「安装『录音豆麦克风』…」，输入一次电脑密码；
  · 应用里的麦克风选「跟随系统」。
NOTE
