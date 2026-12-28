#!/bin/sh
# Builds SoundModes.app with only the Command Line Tools (no Xcode needed).
# The first build also downloads VoicePack (the DPDFNet voice model and ONNX Runtime); see voicepack.sh.
set -e
cd "$(dirname "$0")"
APP=SoundModes.app
[ -d VoicePack ] || ./voicepack.sh
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"
cp AppIcon.icns "$APP/Contents/Resources/"
cp VoicePack/libonnxruntime.dylib "$APP/Contents/Frameworks/"
cp -R VoicePack/dpdfnet.onnx VoicePack/licenses "$APP/Contents/Resources/"
swiftc -O -swift-version 5 -parse-as-library -target arm64-apple-macos14.2 \
  -import-objc-header VoicePack/onnxruntime_c_api.h -L VoicePack -lonnxruntime -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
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
codesign --force -s - "$APP/Contents/Frameworks/libonnxruntime.dylib"
codesign --force -s - "$APP"
echo "Built $APP"
