#!/bin/bash
# Builds build/Superhuman Open Notifier.app as a universal (arm64 + x86_64) binary.
# Set VERSION (e.g. 1.2.0) to stamp the app's version.
# The icon is the Superhuman Mail logo from superhuman.com, downloaded once and cached in build/icon.
set -euo pipefail
cd "$(dirname "$0")"

APP="build/Superhuman Open Notifier.app"
MIN_MACOS="$(plutil -extract LSMinimumSystemVersion raw Info.plist)"

ICON="build/icon/AppIcon.icns"

# Crops the envelope out of the "Superhuman Mail" logo and turns it into an .icns with a standard margin.
# Runs in the background alongside the compile, with errexit on; only the .icns is kept.
make_icon() {
    local tmp url height size
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    url=$(curl -fsSL --compressed https://superhuman.com/products/mail | grep -oE 'https://superhumanstatic\.com/[^"]*/superhuman_mail\.svg' | head -1)
    curl -fsSL "$url" -o "$tmp/logo.svg"
    height=$(sed -nE '1s/.* height="([0-9.]+)".*/\1/p' "$tmp/logo.svg")
    [ -n "$height" ]
    sed -E "1s/width=\"[0-9.]+\"/width=\"$height\"/; 1s/viewBox=\"0 0 [0-9.]+ /viewBox=\"0 0 $height /" "$tmp/logo.svg" > "$tmp/icon.svg"
    sips -s format png -Z 824 "$tmp/icon.svg" --out "$tmp/824.png" >/dev/null
    sips -p 1024 1024 "$tmp/824.png" --out "$tmp/1024.png" >/dev/null
    for size in 16 32 64 128 256 512; do
        sips -z "$size" "$size" "$tmp/1024.png" --out "$tmp/$size.png" >/dev/null
    done
    mkdir -p "$tmp/AppIcon.iconset" "$(dirname "$ICON")"
    for size in 16 32 128 256 512; do
        cp "$tmp/$size.png" "$tmp/AppIcon.iconset/icon_${size}x${size}.png"
        cp "$tmp/$((size * 2)).png" "$tmp/AppIcon.iconset/icon_${size}x${size}@2x.png"
    done
    iconutil -c icns "$tmp/AppIcon.iconset" -o "$ICON"
}
ICON_PID=""
[ -f "$ICON" ] || { make_icon & ICON_PID=$!; }

rm -rf "$APP" build/obj
mkdir -p "$APP/Contents/MacOS" build/obj

build_arch() {
    local target="$1-apple-macos$MIN_MACOS"
    clang -O2 -Wall -target "$target" -c Sources/OffsetVFS.c -o "build/obj/OffsetVFS-$1.o"
    swiftc -O -swift-version 5 -target "$target" \
        -import-objc-header Sources/OffsetVFS.h \
        Sources/main.swift "build/obj/OffsetVFS-$1.o" \
        -lsqlite3 \
        -o "build/obj/SuperhumanOpenNotifier-$1"
}
build_arch arm64 & ARM_PID=$!
build_arch x86_64 & X86_PID=$!
wait "$ARM_PID"
wait "$X86_PID"
lipo -create build/obj/SuperhumanOpenNotifier-arm64 build/obj/SuperhumanOpenNotifier-x86_64 \
    -output "$APP/Contents/MacOS/SuperhumanOpenNotifier"

# Release builds (VERSION set) must have the icon; local builds can do without it.
if [ -n "$ICON_PID" ] && ! wait "$ICON_PID"; then
    [ -n "${VERSION:-}" ] && { echo "error: couldn't download the icon from superhuman.com" >&2; exit 1; }
    echo "warning: couldn't download the icon from superhuman.com; building without it" >&2
fi

cp Info.plist "$APP/Contents/Info.plist"
if [ -f "$ICON" ]; then
    mkdir -p "$APP/Contents/Resources"
    cp "$ICON" "$APP/Contents/Resources/AppIcon.icns"
    plutil -replace CFBundleIconFile -string AppIcon "$APP/Contents/Info.plist"
fi
if [ -n "${VERSION:-}" ]; then
    plutil -replace CFBundleShortVersionString -string "$VERSION" "$APP/Contents/Info.plist"
    plutil -replace CFBundleVersion -string "$VERSION" "$APP/Contents/Info.plist"
fi
codesign --force --sign - "$APP"
echo "Built $APP"
