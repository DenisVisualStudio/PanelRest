#!/bin/zsh
# 用法：
#   ./build.sh            编译并安装到 /Applications（Developer ID 签名，发布用的也是这份）
set -e
cd "$(dirname "$0")"
# 源码在 T7（exFAT），编译产物放内置盘，避免 ._ 文件破坏签名
DD="$HOME/Library/Developer/Xcode/DerivedData/PanelRest-T7"
find . -name "._*" -delete 2>/dev/null || true
xcodegen generate --quiet
xcodebuild -project PanelRest.xcodeproj -scheme PanelRest -configuration Release \
  -derivedDataPath "$DD" build -quiet
APP="$DD/Build/Products/Release/PanelRest.app"
pkill -x PanelRest 2>/dev/null || true; sleep 0.5
rm -rf /Applications/PanelRest.app && cp -R "$APP" /Applications/
open /Applications/PanelRest.app
echo "已安装 → /Applications/PanelRest.app"
