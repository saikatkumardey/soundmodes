#!/bin/sh
# Builds VoicePack.zip: the DeepFilterNet C library, its model and licences (MIT/Apache-2.0).
# build.sh puts them in the app. Needs Rust. Clones DeepFilterNet next to this folder if it isn't there (or set DF=path).
set -e
cd "$(dirname "$0")"
DF=${DF:-../DeepFilterNet}
if [ ! -d "$DF" ]; then
  git clone --filter=blob:none https://github.com/Rikorose/DeepFilterNet.git "$DF"
  git -C "$DF" checkout -q 7b14b895fe7fc42cab72b4a4c1e49c982bd6404b
fi
(cd "$DF" && cargo build --release -p deep_filter --no-default-features --features capi)
rm -f VoicePack.zip
zip -X -j -q VoicePack.zip "$DF/target/release/libdf.dylib" "$DF/models/DeepFilterNet3_onnx.tar.gz" \
  "$DF/LICENSE-MIT" "$DF/LICENSE-APACHE"
echo "Built VoicePack.zip"
