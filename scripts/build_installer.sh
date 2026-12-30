#!/bin/bash
# 构建「PinyinX」的 .pkg 安装包（无需开发者证书）
# 用法：./scripts/build_installer.sh
# 产物：dist/PinyinX-<version>.pkg
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="PinyinXHelper"          # 内部可执行文件名
BUNDLE_NAME="PinyinX"             # 用户看到的 App 名称
BUNDLE_ID="com.pinyinx.helper"
PKG_ID="com.pinyinx.helper.pkg"
VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$ROOT/Resources/HelperInfo.plist")"

DIST_DIR="$ROOT/dist"
WORK_DIR="$ROOT/.build/installer"
ROOT_DIR="$WORK_DIR/root"
SCRIPTS_DIR="$WORK_DIR/scripts"
COMPONENT_PKG="$WORK_DIR/component.pkg"
OUTPUT_PKG="$DIST_DIR/${BUNDLE_NAME}-${VERSION}.pkg"

cd "$ROOT"

echo "==> [1/5] 编译 (release)"
swift build -c release --disable-sandbox --product "$APP_NAME"

echo "==> [2/5] 组装 $BUNDLE_NAME.app 到暂存目录"
rm -rf "$ROOT_DIR"
STAGE_APP="$ROOT_DIR/Applications/$BUNDLE_NAME.app"
mkdir -p "$STAGE_APP/Contents/MacOS" "$STAGE_APP/Contents/Resources"
cp "$ROOT/.build/release/$APP_NAME" "$STAGE_APP/Contents/MacOS/$APP_NAME"
cp "$ROOT/Resources/HelperInfo.plist" "$STAGE_APP/Contents/Info.plist"
cp "$ROOT/Resources/AppIcon.icns" "$STAGE_APP/Contents/Resources/AppIcon.icns"
cp "$ROOT/data/lexicon.bin" "$STAGE_APP/Contents/Resources/lexicon.bin"
printf 'APPL????' > "$STAGE_APP/Contents/PkgInfo"

echo "==> [3/5] ad-hoc 签名 App"
codesign --force --sign - --identifier "$BUNDLE_ID" "$STAGE_APP" >/dev/null
codesign --verify --strict "$STAGE_APP"

echo "==> [4/5] 构建组件包 component.pkg"
rm -rf "$SCRIPTS_DIR"
mkdir -p "$SCRIPTS_DIR"
cp "$ROOT/scripts/installer_postinstall.sh" "$SCRIPTS_DIR/postinstall"
chmod +x "$SCRIPTS_DIR/postinstall"

rm -f "$COMPONENT_PKG"
pkgbuild \
    --root "$ROOT_DIR" \
    --identifier "$PKG_ID" \
    --version "$VERSION" \
    --install-location "/" \
    --scripts "$SCRIPTS_DIR" \
    --ownership recommended \
    "$COMPONENT_PKG"

echo "==> [5/5] 合成带中文界面的安装包"
mkdir -p "$DIST_DIR"
rm -f "$OUTPUT_PKG"
# Distribution.xml 里的 __VERSION__ 占位符替换为实际版本号
sed "s/__VERSION__/$VERSION/g" \
    "$ROOT/Resources/installer/Distribution.xml" > "$WORK_DIR/Distribution.xml"

productbuild \
    --distribution "$WORK_DIR/Distribution.xml" \
    --resources "$ROOT/Resources/installer" \
    --package-path "$WORK_DIR" \
    "$OUTPUT_PKG"

# 给 .pkg 文件本身设置自定义图标，Finder 中显示 PinyinX 图标而不是默认包图标
ICON_PNG="$ROOT/Resources/AppIcon-1024.png"
if [ -f "$ICON_PNG" ] && command -v Rez >/dev/null 2>&1 && command -v DeRez >/dev/null 2>&1; then
    cp "$ICON_PNG" "$WORK_DIR/pkgicon.png"
    sips -i "$WORK_DIR/pkgicon.png" >/dev/null 2>&1 || true
    DeRez -only icns "$WORK_DIR/pkgicon.png" > "$WORK_DIR/pkgicon.rsrc" 2>/dev/null || true
    if [ -s "$WORK_DIR/pkgicon.rsrc" ]; then
        Rez -append "$WORK_DIR/pkgicon.rsrc" -o "$OUTPUT_PKG" 2>/dev/null || true
        SetFile -a C "$OUTPUT_PKG" 2>/dev/null || true
    fi
fi

echo "==> 校验"
pkgutil --check-signature "$OUTPUT_PKG" 2>&1 | head -3 || true
echo "安装内容："
pkgutil --payload-files "$OUTPUT_PKG" 2>/dev/null | grep -v '/\.$' | head -12 || true
echo "大小：$(du -h "$OUTPUT_PKG" | awk '{print $1}')"
echo "Package: $OUTPUT_PKG"
