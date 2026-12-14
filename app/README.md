# Waypoint app shell (phase 2)

SwiftUI + MapKit UI with a stubbed location backend. No device services yet.

## Build
    brew install xcodegen
    cd app && xcodegen generate && open Waypoint.xcodeproj
Set your Team in Signing & Capabilities, pick your iPhone or a simulator, Run.

## Layout
- `App/` – entry point, `AppModel` (pin, status, Start/Stop logic)
- `Map/` – map view (tap to pin), bottom control panel
- `Search/` – place autocomplete; also accepts a pasted `lat, lon`
- `Simulation/` – `Coordinate`, `LocationSimulating` protocol, `StubLocationService`

## Phase 3 hook
Write `RustLocationService: LocationSimulating` that calls the C FFI, and swap it
in `WaypointApp.swift`. Nothing else in the UI should need to change.

## Background keep-alive
The simulated location only holds while the DVT connection is open (measured on
iOS 27.2.1), so the app must keep running. `BackgroundKeeper` runs continuous
location updates plus a `CLBackgroundActivitySession` while a simulation is active.
Permission flow: When In Use on launch, upgrade prompt to Always on first Start.

## Guesses to confirm
- iOS 17 minimum (needed for `MapReader`, `CLBackgroundActivitySession`); target phone runs 27.2.1
- Bundle ID `com.toastymicrowave.waypoint`
- Portrait-only iPhone
