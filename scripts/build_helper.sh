#!/bin/bash
# 构建并安装 PinyinX 辅助输入 App（菜单栏工具，不需要 Apple 签名证书）
# 用法：./scripts/build_helper.sh [--run]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="PinyinXHelper"          # 内部可执行文件名
BUNDLE_NAME="PinyinX"             # 用户看到的 App 名称
BUNDLE_ID="com.pinyinx.helper"
STAGE_APP="$ROOT/.build/app/$BUNDLE_NAME.app"

cd "$ROOT"

echo "==> [1/4] 编译 (release)"
swift build -c release --disable-sandbox --product "$APP_NAME"

echo "==> [2/4] 组装 $BUNDLE_NAME.app"
rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$ROOT/.build/release/$APP_NAME" "$STAGE_APP/Contents/MacOS/$APP_NAME"
cp "$ROOT/Resources/HelperInfo.plist" "$STAGE_APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/data/lexicon.bin" "$STAGE_APP/Contents/Resources/lexicon.bin"
printf 'APPL????' > "$STAGE_APP/Contents/PkgInfo"

echo "==> [3/4] ad-hoc 签名"
codesign --force --sign - --identifier "$BUNDLE_ID" "$STAGE_APP" >/dev/null
codesign --verify --strict "$STAGE_APP"

echo "==> [4/4] 安装"
INSTALL_DIR="/Applications"
if [ ! -w "$INSTALL_DIR" ]; then
    INSTALL_DIR="$HOME/Applications"
    mkdir -p "$INSTALL_DIR"
fi
INSTALL_APP="$INSTALL_DIR/$BUNDLE_NAME.app"
OLD_APP="$INSTALL_DIR/PinyinXHelper.app"
# 先停旧实例（含旧命名的版本），避免旧进程占用二进制导致替换失败
pkill -f "$INSTALL_APP/Contents/MacOS/$APP_NAME" 2>/dev/null || true
pkill -f "$OLD_APP/Contents/MacOS/$APP_NAME" 2>/dev/null || true
pkill -f "$STAGE_APP/Contents/MacOS/$APP_NAME" 2>/dev/null || true
rm -rf "$INSTALL_APP" 2>/dev/null || {
    echo "无法覆盖 $INSTALL_APP（已由安装包安装，属主为 root）。"
    echo "请运行 ./scripts/build_installer.sh 生成新安装包后双击安装。"
    exit 1
}
cp -R "$STAGE_APP" "$INSTALL_APP"
echo "App: $INSTALL_APP"

if [ "${1:-}" = "--run" ]; then
    open "$INSTALL_APP"
    echo "已启动 $BUNDLE_NAME"
fi
