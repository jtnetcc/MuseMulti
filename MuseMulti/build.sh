#!/bin/zsh
# Muse 多开器 构建脚本（macOS，需要 Xcode Command Line Tools）
# 用法：./build.sh
set -euo pipefail

ROOT="$(cd "$(dirname "$0")" && pwd)"
APP="$ROOT/MuseMulti.app"
SRC="$ROOT/Sources/MuseMultiApp.swift"
BUILD="$ROOT/MuseMulti/.build"
MIN_MACOS="13.0"

rm -rf "$APP" "$BUILD"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$BUILD"

echo "==> 编译 arm64 ..."
swiftc -O -swift-version 5 -parse-as-library \
  -target "arm64-apple-macos${MIN_MACOS}" \
  "$SRC" -o "$BUILD/MuseMulti-arm64"

ARCHS=("arm64")
if swiftc -O -swift-version 5 -parse-as-library \
  -target "x86_64-apple-macos${MIN_MACOS}" \
  "$SRC" -o "$BUILD/MuseMulti-x86_64" 2>/dev/null; then
  echo "==> 编译 x86_64 成功，生成通用二进制"
  ARCHS+=("x86_64")
else
  echo "==> x86_64 编译失败，仅打包 arm64"
fi

if [[ ${#ARCHS[@]} -eq 2 ]]; then
  lipo -create "$BUILD/MuseMulti-arm64" "$BUILD/MuseMulti-x86_64" -output "$APP/Contents/MacOS/MuseMulti"
else
  cp "$BUILD/MuseMulti-arm64" "$APP/Contents/MacOS/MuseMulti"
fi
chmod +x "$APP/Contents/MacOS/MuseMulti"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>com.muse.multi.launcher</string>
    <key>CFBundleName</key>
    <string>MuseMulti</string>
    <key>CFBundleDisplayName</key>
    <string>Muse 多开器</string>
    <key>CFBundleExecutable</key>
    <string>MuseMulti</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
</dict>
</plist>
EOF

if [[ -f "$ROOT/Resources/AppIcon.icns" ]]; then
  cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
  echo "==> 已打包应用图标"
fi

echo "==> 编译分身启动包装器 ..."
clang -O2 -arch arm64 -arch x86_64 "$ROOT/Sources/clone_wrapper.c" -o "$APP/Contents/Resources/clone-wrapper"
chmod +x "$APP/Contents/Resources/clone-wrapper"
codesign --force --sign - "$APP/Contents/Resources/clone-wrapper" >/dev/null 2>&1

echo "==> 编译分身兼容层 dylib ..."
clang -dynamiclib -O2 -arch arm64 -arch x86_64 "$ROOT/Sources/keychain_fix.m" \
  -framework Foundation -framework CoreFoundation -framework Security \
  -o "$APP/Contents/Resources/libMuseMultiFix.dylib"
codesign --force --sign - "$APP/Contents/Resources/libMuseMultiFix.dylib" >/dev/null 2>&1

echo "==> ad-hoc 签名 ..."
codesign --force --sign - "$APP" >/dev/null 2>&1
codesign --verify --strict "$APP"
echo "==> 完成：$APP"
