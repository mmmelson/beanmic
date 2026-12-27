#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
#
# 运行单元测试。
#
# 装了完整 Xcode 时就是 `swift test`。只装了 Command Line Tools 时，Swift Testing 的框架和宏插件
# 不在默认搜索路径里，需要手动指给编译器和链接器，这个脚本替你做了。
#
# 用法：scripts/test.sh [传给 swift test 的参数，例如 --filter JitterBuffer]
set -euo pipefail
cd "$(dirname "$0")/.."

DEVELOPER_DIR_PATH="$(xcode-select -p 2>/dev/null || true)"
ARGS=()
if [[ "$DEVELOPER_DIR_PATH" == *CommandLineTools* ]]; then
    FRAMEWORKS="$DEVELOPER_DIR_PATH/Library/Developer/Frameworks"
    LIBS="$DEVELOPER_DIR_PATH/Library/Developer/usr/lib"
    PLUGINS="$DEVELOPER_DIR_PATH/usr/lib/swift/host/plugins/testing"
    if [[ ! -d "$FRAMEWORKS/Testing.framework" ]]; then
        echo "这套 Command Line Tools 里没有 Swift Testing，请升级它或安装 Xcode。" >&2
        exit 1
    fi
    ARGS+=(
        -Xswiftc -F -Xswiftc "$FRAMEWORKS"
        -Xswiftc -plugin-path -Xswiftc "$PLUGINS"
        -Xlinker -F -Xlinker "$FRAMEWORKS"
        -Xlinker -rpath -Xlinker "$FRAMEWORKS"
        -Xlinker -rpath -Xlinker "$LIBS"
    )
fi

exec swift test "${ARGS[@]}" "$@"
