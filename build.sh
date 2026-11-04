#!/bin/zsh
# Build "TV Fotos.app" (universal: Apple silicon + Intel) into ~/Applications.
set -e
SRC=${0:A:h}
APP=~/Applications/"TV Fotos.app"
BUILD=$(mktemp -d)
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
for arch in arm64 x86_64; do
  swiftc -O -parse-as-library -target $arch-apple-macos14 "$SRC"/Sources/*.swift -o "$BUILD/TVFotos-$arch"
done
lipo -create "$BUILD"/TVFotos-* -output "$APP/Contents/MacOS/TVFotos"
rm -rf "$BUILD"
cp -R "$SRC"/Resources/*.lproj "$APP/Contents/Resources/"
cp "$SRC/AppIcon.icns" "$SRC/Resources/Credits.rtf" "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key><string>TV Fotos</string>
  <key>CFBundleDisplayName</key><string>TV Fotos</string>
  <key>CFBundleIdentifier</key><string>dk.fo-to.tvfotos</string>
  <key>CFBundleExecutable</key><string>TVFotos</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>1.1.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleLocalizations</key><array><string>en</string><string>pl</string><string>da</string></array>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSPrincipalClass</key><string>NSApplication</string>
  <key>NSHumanReadableCopyright</key><string>© 2026 Foto Tomasz · fo-to.dk</string>
  <key>NSLocalNetworkUsageDescription</key><string>TV Fotos finds TVs on your home network and sends them the photo show.</string>
  <key>NSBonjourServices</key><array><string>_googlecast._tcp</string><string>_airplay._tcp</string></array>
</dict>
</plist>
EOF
codesign --force --sign - "$APP"
echo "Built: $APP"
