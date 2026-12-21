#!/bin/sh
# Rebuild Waypoint and install it on the iPhone, renewing the 7-day free signing.
#
# Xcode keeps reusing its cached provisioning profile until that profile expires, so
# a plain rebuild does NOT extend the 7 days. This moves aside any cached Waypoint
# profile with less than 3 days left, so Xcode makes a fresh one.
#
#   app/scripts/reinstall.sh [device-udid]   (phone on the same Wi-Fi or USB)
set -eu
cd "$(dirname "$0")/.."
BUNDLE=$(awk -F' *= *' '/WAYPOINT_BUNDLE_ID/{print $2}' Config/Local.xcconfig)
PROFILES="$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
SOON=$(( $(date +%s) + 3*24*3600 ))
for f in "$PROFILES"/*.mobileprovision; do
    [ -e "$f" ] || continue
    p=$(security cms -D -i "$f" 2>/dev/null) || continue
    case "$(echo "$p" | plutil -extract Entitlements.application-identifier raw - 2>/dev/null)" in
        *".$BUNDLE") ;;
        *) continue ;;
    esac
    exp=$(echo "$p" | plutil -extract ExpirationDate raw -)
    if [ "$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "$exp" +%s)" -lt "$SOON" ]; then
        echo "profile expires $exp; asking Xcode for a new one"
        mkdir -p "$PROFILES/expired" && mv "$f" "$PROFILES/expired/"
    fi
done
../rust-core/scripts/build-xcframework.sh >/dev/null
xcodegen generate -q
xcodebuild -project Waypoint.xcodeproj -scheme Waypoint -destination 'generic/platform=iOS' \
    -derivedDataPath build -allowProvisioningUpdates build | grep -E 'error:|BUILD'
APP=build/Build/Products/Debug-iphoneos/Waypoint.app
echo "signed until $(security cms -D -i "$APP/embedded.mobileprovision" | plutil -extract ExpirationDate raw -)"
UDID=${1:-$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && $0 !~ /unavailable/ {for(i=1;i<=NF;i++) if ($i ~ /^[0-9A-F]{8}-/) {print $i; exit}}')}
xcrun devicectl device install app --device "$UDID" "$APP"
