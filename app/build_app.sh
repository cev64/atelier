#!/bin/zsh
# Builds Atelier.app (release), ad-hoc signs it and installs it to ~/Applications. Idempotent.
set -euo pipefail

APP_DIR="${0:A:h}"
cd "$APP_DIR"

BUILD_DIR="$APP_DIR/.build"
STAGE="$BUILD_DIR/stage/Atelier.app"
DEST="${ATELIER_INSTALL_DIR:-$HOME/Applications}/Atelier.app"
ICNS="$BUILD_DIR/Atelier.icns"

echo "==> swift build -c release"
swift build -c release
BIN="$(swift build -c release --show-bin-path)/Atelier"

echo "==> app icon"
if [[ ! -f "$ICNS" || "$APP_DIR/make_icon.swift" -nt "$ICNS" ]]; then
    rm -rf "$BUILD_DIR/Atelier.iconset"
    swift "$APP_DIR/make_icon.swift" "$BUILD_DIR/Atelier.iconset"
    iconutil -c icns "$BUILD_DIR/Atelier.iconset" -o "$ICNS"
fi

echo "==> assemble bundle"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "$BIN" "$STAGE/Contents/MacOS/Atelier"
cp "$ICNS" "$STAGE/Contents/Resources/Atelier.icns"
# "Copy Prompt Guide for Claude" (Brand Kit menu) reads this from the bundle.
[[ -f "$APP_DIR/Resources/BrandBrief.md" ]] && cp "$APP_DIR/Resources/BrandBrief.md" "$STAGE/Contents/Resources/"
VERSION="${ATELIER_VERSION:-0.1.0}"
cat > "$STAGE/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>Atelier</string>
    <key>CFBundleDisplayName</key><string>Atelier</string>
    <key>CFBundleIdentifier</key><string>local.atelier.app</string>
    <key>CFBundleExecutable</key><string>Atelier</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleIconFile</key><string>Atelier</string>
    <key>CFBundleShortVersionString</key><string>$VERSION</string>
    <key>CFBundleVersion</key><string>$VERSION</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.graphics-design</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSSupportsAutomaticGraphicsSwitching</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHumanReadableCopyright</key><string>Local build</string>
</dict>
</plist>
PLIST

echo "==> codesign (ad-hoc)"
codesign -s - --force --deep "$STAGE"

echo "==> install to $DEST"
mkdir -p "${DEST:h}"
rm -rf "$DEST"
cp -R "$STAGE" "$DEST"
# Nudge LaunchServices so the Finder/Dock pick up the icon.
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" >/dev/null 2>&1 || true
echo "Installed $DEST"
