#!/bin/zsh
# Build waypoint-ffi for iPhone + Apple-silicon simulator and wrap it as
# app/Frameworks/WaypointCore.xcframework (a static library + header + module map,
# so Swift can `import WaypointCore`). Run from anywhere. Pass --debug for a debug build.
set -euo pipefail
cd "${0:A:h}/.."
PROFILE=release; FLAG=--release
[[ "${1:-}" == "--debug" ]] && { PROFILE=debug; FLAG=; }
export IPHONEOS_DEPLOYMENT_TARGET=17.0
for T in aarch64-apple-ios aarch64-apple-ios-sim; do
  cargo build -p waypoint-ffi $FLAG --target $T
done
OUT=../app/Frameworks/WaypointCore.xcframework
HDR=$(mktemp -d)
cp crates/waypoint-ffi/include/waypoint.h crates/waypoint-ffi/include/module.modulemap "$HDR/"
rm -rf "$OUT"
xcodebuild -create-xcframework \
  -library target/aarch64-apple-ios/$PROFILE/libwaypoint_ffi.a -headers "$HDR" \
  -library target/aarch64-apple-ios-sim/$PROFILE/libwaypoint_ffi.a -headers "$HDR" \
  -output "$OUT"
rm -rf "$HDR"
du -sh "$OUT"
