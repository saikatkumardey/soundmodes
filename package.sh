#!/bin/sh
# Packs SoundModes.app two ways: SoundModes-$VERSION.zip (one Gatekeeper prompt) and a drag-to-Applications .dmg.
set -e
cd "$(dirname "$0")"
V=${VERSION:-0.1}
ditto -c -k --keepParent SoundModes.app "SoundModes-$V.zip"
STAGE=$(mktemp -d)
cp -R SoundModes.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname SoundModes -srcfolder "$STAGE" -ov -format UDZO "SoundModes-$V.dmg"
rm -rf "$STAGE"
echo "Built SoundModes-$V.zip and SoundModes-$V.dmg"
