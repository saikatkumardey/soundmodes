#!/bin/sh
# Builds SoundModes.app with only the Command Line Tools (no Xcode needed).
# The first build also makes VoicePack.zip (DeepFilterNet), which needs Rust; see voicepack.sh.
set -e
cd "$(dirname "$0")"
APP=SoundModes.app
[ -f VoicePack.zip ] || ./voicepack.sh
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources/DeepFilterNet" "$APP/Contents/Frameworks"
cp AppIcon.icns "$APP/Contents/Resources/"
unzip -q VoicePack.zip libdf.dylib -d "$APP/Contents/Frameworks"
unzip -q VoicePack.zip DeepFilterNet3_onnx.tar.gz -d "$APP/Contents/Resources"
unzip -q VoicePack.zip 'LICENSE-*' -d "$APP/Contents/Resources/DeepFilterNet"
strip -x "$APP/Contents/Frameworks/libdf.dylib" 2>/dev/null
install_name_tool -id @rpath/libdf.dylib "$APP/Contents/Frameworks/libdf.dylib" 2>/dev/null
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.2 \
  main.swift -o "$APP/Contents/MacOS/SoundModes"
cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>io.github.saikatkumardey.soundmodes</string>
  <key>CFBundleName</key><string>SoundModes</string>
  <key>CFBundleExecutable</key><string>SoundModes</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${VERSION:-0.1}</string>
  <key>LSMinimumSystemVersion</key><string>14.2</string>
  <key>LSUIElement</key><true/>
  <key>NSAudioCaptureUsageDescription</key><string>SoundModes processes system audio to apply EQ and effects.</string>
</dict></plist>
EOF
codesign --force -s - "$APP/Contents/Frameworks/libdf.dylib"
codesign --force -s - "$APP"
echo "Built $APP"
