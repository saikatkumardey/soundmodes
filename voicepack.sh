#!/bin/sh
# Builds the optional voice pack (VoicePack.zip: DeepFilterNet C library + model, MIT/Apache-2.0)
# and pins its SHA-256 in main.swift. Upload the zip as a release asset named VoicePack.zip.
# --install also unpacks it locally, skipping the in-app download.
set -e
cd "$(dirname "$0")"
DF=${DF:-../DeepFilterNet}
(cd "$DF" && cargo build --release -p deep_filter --no-default-features --features capi)
rm -f VoicePack.zip
zip -X -j -q VoicePack.zip "$DF/target/release/libdf.dylib" "$DF/models/DeepFilterNet3_onnx.tar.gz" \
  "$DF/LICENSE-MIT" "$DF/LICENSE-APACHE"
SUM=$(shasum -a 256 VoicePack.zip | cut -d' ' -f1)
sed -i '' "s/static let sha256 = \".*\"/static let sha256 = \"$SUM\"/" main.swift
echo "VoicePack.zip $(du -h VoicePack.zip | cut -f1) sha256 $SUM (pinned in main.swift; rebuild the app)"
if [ "$1" = --install ]; then
  D="$HOME/Library/Application Support/SoundModes/VoicePack"
  rm -rf "$D"; mkdir -p "$D"; ditto -x -k VoicePack.zip "$D"
fi
