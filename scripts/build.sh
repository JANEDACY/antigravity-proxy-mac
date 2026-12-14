#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BUILD_DIR="$ROOT_DIR/build"
APP_BUNDLE="$BUILD_DIR/AntigravityProxy.app"
CONTENTS_DIR="$APP_BUNDLE/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

mkdir -p "$BUILD_DIR" "$MACOS_DIR" "$RESOURCES_DIR"

echo "[1/4] 编译 libantigravity_proxy.dylib (arm64)..."
clang -dynamiclib -arch arm64 -O2 -Wall -Wextra -Werror \
    -o "$BUILD_DIR/libantigravity_proxy.dylib" \
    "$ROOT_DIR/dylib/antigravity_proxy.c" -lpthread
codesign --force --sign - --timestamp=none "$BUILD_DIR/libantigravity_proxy.dylib"

echo "[2/4] 编译 AntigravityProxy SwiftUI 菜单栏应用..."
swiftc -parse-as-library -O -target arm64-apple-macosx14.0 \
    -framework SwiftUI -framework AppKit -framework Foundation -framework CryptoKit \
    -o "$MACOS_DIR/AntigravityProxy" \
    "$ROOT_DIR/app/Models.swift" \
    "$ROOT_DIR/app/ProxyManager.swift" \
    "$ROOT_DIR/app/RuntimeManager.swift" \
    "$ROOT_DIR/app/TokenUsageManager.swift" \
    "$ROOT_DIR/app/Views.swift" \
    "$ROOT_DIR/app/main.swift"

echo "[3/4] 组装 AntigravityProxy.app Bundle..."
cp "$ROOT_DIR/resources/Info.plist" "$CONTENTS_DIR/Info.plist"
cp "$BUILD_DIR/libantigravity_proxy.dylib" "$RESOURCES_DIR/libantigravity_proxy.dylib"
cp "$ROOT_DIR/resources/runtime-entitlements.plist" "$RESOURCES_DIR/runtime-entitlements.plist"

echo "[4/4] 执行 ad-hoc 签名并校验..."
xattr -cr "$APP_BUNDLE"
codesign --force --sign - --timestamp=none "$RESOURCES_DIR/libantigravity_proxy.dylib"
codesign --force --sign - --timestamp=none "$APP_BUNDLE"
codesign --verify --deep --strict "$APP_BUNDLE"

echo "构建完成: $APP_BUNDLE"
