#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# 不安装驱动、不需要管理员权限：把编好的驱动加载进一个测试进程里核对它的行为。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DRIVER="${1:-$ROOT/.build/driver/BeanMicDriver.driver}"

[ -d "$DRIVER" ] || "$ROOT/scripts/build-driver.sh" >/dev/null

BIN="$ROOT/.build/driver/driver-selftest"
xcrun clang -O1 -Wall -Wno-unused-parameter "$ROOT/scripts/driver-selftest.c" \
  -framework CoreAudio -framework CoreFoundation -o "$BIN"
"$BIN" "$DRIVER"
