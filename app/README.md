# Waypoint app

SwiftUI + MapKit front end. The device work happens in `rust-core` (linked as `Frameworks/WaypointCore.xcframework`).
See the [top-level README](../README.md) for setup.

## Build
    ../rust-core/scripts/build-xcframework.sh
    cp Config/Local.xcconfig.example Config/Local.xcconfig   # your team id + bundle id
    xcodegen generate && open Waypoint.xcodeproj

## Layout
- `App/`: entry point, `AppModel` (pin, status, start/stop, routes, reconnect), `AppFiles` (pairing files, paths)
- `Map/`: map view (tap to pin), control panel, route controls
- `Search/`: place autocomplete; also accepts a pasted `lat, lon`
- `Places/`, `Routes/`: saved places, GPX parsing and playback
- `Intents/`: App Intents for Shortcuts
- `Setup/`: pairing import, loopback/WireGuard setup, connection test, logs
- `Simulation/`: `RustLocationService` (FFI), `Loopback` (WireGuard keys and config), `BackgroundKeeper`

## Developer self-test
Launch with `-autotest YES`. The app probes, checks the DDI, sets a location for 20 s, stops, and writes
`Library/Application Support/autotest.log` to its container:

    xcrun devicectl device process launch --terminate-existing --device <UDID> <bundle id> -- -autotest YES
