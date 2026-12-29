#!/bin/bash
# 构建并（可选）启动 PinyinX 演示 App（普通 App，不依赖系统输入源登记）
# 用法：./scripts/build_demo.sh [--run]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="PinyinXDemo"
BUNDLE_ID="com.pinyinx.demo"
STAGE_APP="$ROOT/.build/app/$APP_NAME.app"

cd "$ROOT"

echo "==> [1/4] 编译 (release)"
swift build -c release --disable-sandbox --product PinyinXDemo

echo "==> [2/4] 组装 $APP_NAME.app"
rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$ROOT/.build/release/$APP_NAME" "$STAGE_APP/Contents/MacOS/$APP_NAME"
cp "$ROOT/Resources/DemoInfo.plist" "$STAGE_APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/data/lexicon.bin" "$STAGE_APP/Contents/Resources/lexicon.bin"
printf 'APPL????' > "$STAGE_APP/Contents/PkgInfo"

echo "==> [3/4] ad-hoc 签名"
codesign --force --sign - --identifier "$BUNDLE_ID" "$STAGE_APP" >/dev/null
codesign --verify --strict "$STAGE_APP"

echo "==> [4/4] 完成"
echo "App: $STAGE_APP"

if [ "${1:-}" = "--run" ]; then
    open "$STAGE_APP"
    echo "已启动 PinyinX 演示"
fi
