#!/bin/zsh
# Copy Xcode's iOS Developer Disk Image (a Cryptex1 bundle on iOS 27, ~34 MB) into
# app/Resources/DDI so it ships inside Waypoint.app. The phone needs it to mount
# developer services after every reboot, with no Mac around.
# Re-run after updating Xcode (a new iOS major may need a new DDI).
# Apple's files: not committed (see .gitignore).
set -euo pipefail
SRC=${1:-/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore}
DST="${0:A:h}/../Resources/DDI"
[[ -f "$SRC/BuildManifest.plist" ]] || { echo "No DDI at $SRC. Open Xcode once with the phone plugged in, or run: xcodebuild -downloadPlatform iOS" >&2; exit 1; }
rm -rf "$DST"; mkdir -p "$DST"
cp -R "$SRC"/ "$DST"/
du -sh "$DST"
