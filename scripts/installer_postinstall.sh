#!/bin/bash
# 安装后处理：停掉旧实例，并以当前登录用户身份启动新版本，直接弹出授权引导。
set -u

APP="/Applications/PinyinX.app"
OLD_APPS=("/Applications/中文输入法.app" "/Applications/PinyinXHelper.app")   # 旧命名版本，安装新版本时清理掉
BUNDLE_ID="com.pinyinx.helper"

# 停掉正在运行的旧版本（含旧命名路径）
pkill -f "$APP/Contents/MacOS/PinyinXHelper" 2>/dev/null || true
for old in "${OLD_APPS[@]}"; do
    pkill -f "$old/Contents/MacOS/PinyinXHelper" 2>/dev/null || true
    rm -rf "$old" 2>/dev/null || true
done

# 更新 LaunchServices 记录，让系统识别新安装的 App
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
if [ -x "$LSREGISTER" ]; then
    "$LSREGISTER" -f "$APP" >/dev/null 2>&1 || true
fi

# 以控制台登录用户的身份启动（不能以 root 直接 open，否则会落在 root 会话里）
console_user="$(stat -f %Su /dev/console 2>/dev/null || echo "")"
if [ -n "$console_user" ] && [ "$console_user" != "root" ] && [ -d "$APP" ]; then
    console_uid="$(id -u "$console_user" 2>/dev/null || echo "")"
    if [ -n "$console_uid" ]; then
        launchctl asuser "$console_uid" sudo -u "$console_user" open -g "$APP" >/dev/null 2>&1 || true
    fi
fi

exit 0
