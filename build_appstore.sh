#!/bin/bash
set -e

APP_NAME="KeySound"
APP_BUNDLE="${APP_NAME}-AppStore.app"
BUILD_DIR=".build/release"

echo "Building App Store target (StoreKit 2 enabled)..."
swift build -c release

echo "Creating $APP_BUNDLE..."
rm -rf "$APP_BUNDLE"
mkdir -p "$APP_BUNDLE/Contents/MacOS"
mkdir -p "$APP_BUNDLE/Contents/Resources"

cp "$BUILD_DIR/$APP_NAME" "$APP_BUNDLE/Contents/MacOS/"
cp -r "Sources/Sounds" "$APP_BUNDLE/Contents/Resources/"
cp -r "Sources/Recipes" "$APP_BUNDLE/Contents/Resources/"
if [ -f "KeySound.icns" ]; then
    cp "KeySound.icns" "$APP_BUNDLE/Contents/Resources/AppIcon.icns"
fi

cat > "$APP_BUNDLE/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>com.keysound.KeySound</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>2</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>LSApplicationCategoryType</key>
    <string>public.app-category.utilities</string>
    <key>LSMinimumSystemVersion</key>
    <string>12.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

SIGN_IDENTITY="Apple Development: Cai Chen (5YV7V7D8C7)"
if ! security find-identity -v -p codesigning | grep -q "$SIGN_IDENTITY"; then
    SIGN_IDENTITY="-"
fi

echo "Signing $APP_BUNDLE with: $SIGN_IDENTITY (App Sandbox entitlements)"
codesign --force --deep --options runtime --entitlements KeySound-AppStore.entitlements --sign "$SIGN_IDENTITY" "$APP_BUNDLE"

echo "Verifying signature..."
codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"

echo "Done! App Store test bundle created at: $(pwd)/$APP_BUNDLE"
