#!/bin/zsh
# 打包 Muse 多开器为可分发 DMG（内含 App 与“应用程序”快捷方式，拖拽即安装）
# 用法：./package.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/MuseMulti.app"
DIST="$ROOT/dist"
VERSION="1.0.0"
DMG="$DIST/MuseMulti-${VERSION}.dmg"

"$ROOT/build.sh"

rm -rf "$DIST"
mkdir -p "$DIST/staging"
cp -R "$APP" "$DIST/staging/MuseMulti.app"
ln -s /Applications "$DIST/staging/Applications"

hdiutil create -volname "Muse 多开器" -srcfolder "$DIST/staging" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$DIST/staging"
echo "==> 已生成安装包：$DMG"
