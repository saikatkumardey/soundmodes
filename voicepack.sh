#!/bin/sh
# Downloads what "Background: Removed" needs into VoicePack/: the DPDFNet voice model (Apache-2.0) and ONNX Runtime (MIT).
# build.sh puts them in the app. Every file is pinned and checked.
# Keep ONNX Runtime at 1.23.2 unless you've checked: newer Mac builds (1.32 for one) send usage data to Microsoft by default.
set -e
cd "$(dirname "$0")"
ORT=1.23.2 DPDF=dd6818d00f50c836fed43a6243ebe49116de5964
TMP=$(mktemp -d)
curl -fsSL -o "$TMP/ort.tgz" "https://github.com/microsoft/onnxruntime/releases/download/v$ORT/onnxruntime-osx-arm64-$ORT.tgz"
curl -fsSL -o "$TMP/dpdfnet.onnx" "https://huggingface.co/Ceva-IP/DPDFNet/resolve/$DPDF/onnx/dpdfnet8_48khz_hr.onnx"
curl -fsSL -o "$TMP/LICENSE" https://raw.githubusercontent.com/ceva-ip/DPDFNet/9bd9844a227bb6aa57e55588d8d0e961fcff1c46/LICENSE
shasum -a 256 -c - <<EOF
b4d513ab2b26f088c66891dbbc1408166708773d7cc4163de7bdca0e9bbb7856  $TMP/ort.tgz
7b3afbb260a08fe9af3d16e3bda992971be1e7e951d1dee7c2d235f5c43f5631  $TMP/dpdfnet.onnx
c71d239df91726fc519c6eb72d318ec65820627232b2f796219e87dcf35d0ab4  $TMP/LICENSE
EOF
tar xzf "$TMP/ort.tgz" -C "$TMP"
SRC="$TMP/onnxruntime-osx-arm64-$ORT" OUT="$TMP/VoicePack"
mkdir -p "$OUT/licenses"
cp "$SRC"/include/onnxruntime_c_api.h "$SRC"/include/onnxruntime_ep_c_api.h "$TMP/dpdfnet.onnx" "$OUT/"
cp "$SRC/lib/libonnxruntime.$ORT.dylib" "$OUT/libonnxruntime.dylib"
install_name_tool -id @rpath/libonnxruntime.dylib "$OUT/libonnxruntime.dylib" 2>/dev/null
cp "$TMP/LICENSE" "$OUT/licenses/DPDFNet-LICENSE.txt"
cp "$SRC/LICENSE" "$OUT/licenses/ONNXRuntime-LICENSE.txt"
cp "$SRC/ThirdPartyNotices.txt" "$OUT/licenses/ONNXRuntime-ThirdPartyNotices.txt"
mv "$OUT" VoicePack   # last, so a failed download never leaves half a pack
echo "Built VoicePack"
