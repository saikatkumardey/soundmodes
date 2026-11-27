#!/bin/sh
# Packs SoundModes.app into a drag-to-Applications disk image: SoundModes-$VERSION.dmg
set -e
cd "$(dirname "$0")"
V=${VERSION:-0.1}
STAGE=$(mktemp -d)
cp -R SoundModes.app "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname SoundModes -srcfolder "$STAGE" -ov -format UDZO "SoundModes-$V.dmg"
rm -rf "$STAGE"
echo "Built SoundModes-$V.dmg"
