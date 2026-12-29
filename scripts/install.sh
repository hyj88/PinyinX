#!/bin/bash
# PinyinX 构建与本地安装脚本
# 流程：swift build → 组装 .app bundle → 签名 → 拷贝到 ~/Library/Input Methods → 注册输入源 → 校验
#
# 签名说明（macOS 26/27）：
#   系统只把 Developer ID Application 签名的第三方输入法登记为输入源；
#   ad-hoc 签名可以编译运行，但 TIS 不会让它出现在输入法列表里。
#   脚本会优先使用钥匙串里的 Developer ID Application 证书，也可用环境变量
#   PINYINX_SIGN_IDENTITY 指定；找不到证书时退回 ad-hoc（并给出警告）。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="PinyinX"
BUNDLE_ID="com.pinyinx.inputmethod"
BUILD_DIR="$ROOT/.build/release"
STAGE_APP="$ROOT/.build/app/$APP_NAME.app"
INSTALL_DIR="$HOME/Library/Input Methods"
INSTALL_APP="$INSTALL_DIR/$APP_NAME.app"

echo "==> [1/6] 编译 (release)"
cd "$ROOT"
# 部分受限环境（沙箱里的 agent）不允许 SwiftPM 再套一层 sandbox-exec，这里统一关闭
swift build -c release --disable-sandbox

echo "==> [2/6] 组装 $APP_NAME.app"
rm -rf "$STAGE_APP"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$BUILD_DIR/PinyinX" "$STAGE_APP/Contents/MacOS/PinyinX"
cp "$ROOT/Resources/Info.plist" "$STAGE_APP/Contents/Info.plist"
cp "$ROOT/data/lexicon.bin" "$STAGE_APP/Contents/Resources/lexicon.bin"
printf 'APPL????' > "$STAGE_APP/Contents/PkgInfo"

echo "==> [3/6] 签名"
IDENTITY="${PINYINX_SIGN_IDENTITY:-}"
if [ -z "$IDENTITY" ]; then
    IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/^ *[0-9]*) *[0-9A-F]\{40\} *"\(Developer ID Application: [^"]*\)".*/\1/p' \
        | head -1 || true)"
fi

if [ -n "$IDENTITY" ]; then
    echo "    使用证书：$IDENTITY"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$STAGE_APP" 2>/dev/null \
        || codesign --force --options runtime --sign "$IDENTITY" "$STAGE_APP"
else
    echo "    ⚠️  未找到 Developer ID Application 证书，退回 ad-hoc 签名。"
    echo "    ⚠️  macOS 26/27 上 ad-hoc 签名的输入法不会出现在系统输入源列表中（可编译、可启动，但无法被系统登记）。"
    codesign --force --sign - --identifier "$BUNDLE_ID" "$STAGE_APP"
fi
codesign --verify --strict --verbose=2 "$STAGE_APP"

echo "==> [4/6] 安装到 $INSTALL_DIR"
# 先停掉正在运行的本输入法进程，避免文件被占用或新版不生效
pkill -f "$INSTALL_APP/Contents/MacOS/$APP_NAME" 2>/dev/null || true
mkdir -p "$INSTALL_DIR"
# 仅替换本输入法自己的 app bundle
rm -rf "$INSTALL_APP"
cp -R "$STAGE_APP" "$INSTALL_APP"

echo "==> [5/6] 注册输入源"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -f "$INSTALL_APP" >/dev/null 2>&1 || true
fi
if ! "$INSTALL_APP/Contents/MacOS/$APP_NAME" --register-input-source; then
    echo "    ⚠️  自注册返回非 0"
fi
killall TextInputMenuAgent 2>/dev/null || true
killall TextInputSwitcher 2>/dev/null || true
killall CursorUIViewService 2>/dev/null || true

echo "==> [6/6] 校验输入源注册状态"
# 系统注册表有秒级到分钟级的不稳定窗口，最多轮询 4 次
FOUND=0
for i in 1 2 3 4; do
    sleep 2
    if ( cd "$ROOT" && swift scripts/check_input_source.swift 2>/dev/null ); then
        FOUND=1
        break
    fi
done

echo ""
echo "已安装：$INSTALL_APP"
if [ "$FOUND" -eq 1 ]; then
    echo "下一步：系统设置 → 键盘 → 文本输入 → 编辑 → 添加输入源 → 简体中文 → PinyinX"
else
    echo "⚠️  系统输入源注册表里还没有 PinyinX。"
    echo "    若签名步骤显示为 ad-hoc，这是 macOS 26/27 的预期结果：需要 Developer ID Application 证书重新运行本脚本。"
fi
