# Waypoint

Set your iPhone's **system-wide** location from a map on the phone itself, with no Mac in the loop day to day.

Tap a place, tap **Start**, and Apple Maps (and every other app) shows you there within a few seconds. Tap **Stop** and your real location comes back.

It's the same mechanism Xcode and `pymobiledevice3 developer dvt simulate-location` use: the developer `LocationSimulation` service. The difference is that the phone talks to its own developer services through a loopback VPN, the way on-device tools like StikDebug do.

> Tested on an iPhone running **iOS 27.2.1**. It should work on iOS 17 and later. iOS 27 needed a different connection route; see [How it works](#how-it-works).

## What it does

- **Map**: tap to drop a pin, search a place, or paste `lat, lon`.
- **Start / Stop**: sets or clears the simulated location for the whole system.
- **Saved places**: star a pin and pick it again later.
- **GPX routes**: import a `.gpx` (track, route or waypoints) and play it at walking, running, cycling or driving speed, with looping.
- **Shortcuts**: "Simulate saved place", "Simulate coordinate", "Toggle", "Stop".
- **Auto-reconnect**: if the connection drops, it backs off and reconnects to the last location.

## How it works

```mermaid
flowchart LR
    subgraph iPhone
        A[Waypoint app<br/>SwiftUI + MapKit] -->|C FFI| R[waypoint-core<br/>Rust, idevice crate]
        R -->|TCP to 10.7.0.1| W[WireGuard app<br/>tunnel 'Waypoint']
        W -->|encrypted UDP to 127.0.0.1:51830| L[Reflector inside Waypoint<br/>boringtun, swaps src/dst]
        L -->|same packet, addressed back to the phone| W
        W -->|delivered to the phone itself| D[remotepairingd :49152]
        D -->|pair-verify, createListener,<br/>TLS-PSK CDTunnel| T[IPv6 tunnel]
        T --> S[RSD] --> V[DVT LocationSimulation]
    end
```

1. **Loopback.** iOS won't let an app open a TCP connection to its own developer services directly. The workaround is a VPN whose only route is `10.7.0.1`. The official WireGuard app carries the packets to a tiny WireGuard peer *inside Waypoint* on `127.0.0.1`. That peer swaps each packet's source and destination addresses and sends it back. To iOS, the packet now looks like it came from the network, addressed to the phone. (LocalDevVPN used to do this job, but it isn't available in every App Store region.)
2. **RemotePairing (iOS 27).** On iOS 27, `lockdownd` answers simple queries over the loopback but drops `StartSession`, so the classic lockdown → CoreDeviceProxy route fails on-device. Waypoint instead speaks **RemotePairing** to `remotepairingd` on port 49152, the protocol CoreDevice uses over the network:
   1. Pair-verify with an Ed25519 identity the phone already trusts.
   2. Ask the phone to open a one-off listener.
   3. Run TLS-PSK and the CDTunnel handshake on that listener. This gives an IPv6 packet tunnel.
3. **DVT.** A userspace TCP stack inside the tunnel does the RSD handshake, then `com.apple.instruments.dtservicehub`, then `LocationSimulation`. The Developer Disk Image (a Cryptex on iOS 17 and later) must be mounted. Waypoint checks this and mounts it if needed.
4. **Keep-alive.** The simulated location only holds **while the DVT connection stays open**. Close it and iOS reverts. So Waypoint keeps running in the background with the `location` background mode and a `CLBackgroundActivitySession`.

The lockdown + CoreDeviceProxy route is still in place for USB and Wi-Fi use from a Mac (the `waypoint` CLI), and for iOS versions that still accept it.

## Repository layout

```
app/                    SwiftUI app (XcodeGen project)
  Config/               signing: Signing.xcconfig (defaults) + Local.xcconfig (yours, git-ignored)
  Waypoint/             App, Map, Search, Places, Routes, Intents, Setup, Simulation
  scripts/bundle-ddi.sh copies Xcode's DDI into the app (not committed)
rust-core/
  crates/waypoint-core  device connection, DDI mount, location session, RemotePairing
  crates/waypoint-ffi   C ABI for the app (+ the WireGuard loopback reflector)
  crates/waypoint-cli   `waypoint` (lockdown route) and `waypoint-rp` (RemotePairing) for the Mac
  scripts/build-xcframework.sh
```

## Setup

You need a Mac **once**: to build, to sign, and to make the pairing identities. After that, the phone works on its own.

### 1. Phone

- Turn on Developer Mode: Settings > Privacy & Security > Developer Mode, then reboot.
- Install **WireGuard** from the App Store.

### 2. Mac tools

```sh
curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
rustup target add aarch64-apple-ios aarch64-apple-ios-sim
brew install xcodegen cmake
```

You also need Xcode, opened once with the phone plugged in so it trusts the Mac and sets up developer services.

### 3. Pairing

Plug in the phone, unlock it, and accept "Trust This Computer". Then:

1. Get a lockdown pair record for your phone, for example from pymobiledevice3 or from `/var/db/lockdown/<UDID>.plist` (that path needs sudo). Save it as `~/waypoint.mobiledevicepairing`.
2. Build the CLI:
   ```sh
   cd rust-core
   cargo build --release -p waypoint-cli
   ```
3. Make the RemotePairing identity the iOS 27 route needs. Run this over the same Wi-Fi as the phone:
   ```sh
   target/release/waypoint-rp --host <phone-wifi-ip> pair \
       --pairing-file ~/waypoint.mobiledevicepairing -o ~/waypoint-rp.plist
   ```
4. Optional: test from the Mac. This should move Maps to the Eiffel Tower for 20 s:
   ```sh
   target/release/waypoint-rp --host <phone-wifi-ip> set --rp-file ~/waypoint-rp.plist 48.8584 2.2945
   ```

Both files hold private keys. **Treat them like passwords.** Anyone who has them can use developer services on your phone. They are git-ignored.

### 4. Build and install the app

```sh
rust-core/scripts/build-xcframework.sh
app/scripts/bundle-ddi.sh
cp app/Config/Local.xcconfig.example app/Config/Local.xcconfig
cd app && xcodegen generate && open Waypoint.xcodeproj
```

- `app/scripts/bundle-ddi.sh` is optional. It copies Xcode's DDI into the app.
- In `Local.xcconfig`, set your team ID and a bundle ID of your own.

Then run on your phone from Xcode.

### 5. On the phone

1. Open **Waypoint**, then ••• → **Setup**.
2. **Import pairing file**: pick `waypoint-rp.plist` (AirDrop it, or use the Files app). You can import the lockdown record too, but iOS 27 only needs the RP one.
3. **Add tunnel to WireGuard…**: share the generated config into WireGuard, then turn the tunnel on.
4. **Test connection and mount DDI**: it should turn green.
5. Back on the map: drop a pin, tap **Start**, and open Maps.

## Limitations

- **Free Apple ID signing expires every 7 days.** After that the app won't launch until you rebuild it from Xcode. A paid developer account gives a year.
- **The WireGuard tunnel must be on** while you simulate.
- **Waypoint must stay alive.** If iOS kills it, for example under memory pressure, the location reverts. Reopening it reconnects to the last location.
- **DDI mounting** needs Xcode's DDI bundled in the app, plus internet access for Apple's signing server. Normally the DDI stays mounted until a reboot, and Xcode or CoreDevice will have mounted it already.
- **iOS 27 specifics.** Lockdown sessions over the loopback are refused, hence RemotePairing. If you re-pair the phone or reset Location & Privacy, run `waypoint-rp pair` again.
- No x86_64 simulator slice. The simulator build is Apple-silicon only.

## Security notes

- Pairing records and RemotePairing identities grant developer access to the phone. They live only in the app's Application Support folder, with file protection on and excluded from backups.
- The WireGuard keys are generated on the device with CryptoKit. The only time a key leaves Waypoint is the exported tunnel config, which you import into the WireGuard app on the same phone. Don't AirDrop or post that file. The reflector listens only on `127.0.0.1`, the tunnel only routes `10.7.0.1/32`, and no traffic leaves the phone.
- While the tunnel is on, other apps on the phone can also reach the phone's own developer services at `10.7.0.1`. They still need a pairing record to do anything, and the only copy on the phone is inside Waypoint's sandbox. Turn the tunnel off when you're not simulating.
- Never commit or share a pairing record (`*.mobiledevicepairing`) or RemotePairing identity (`waypoint-rp*.plist`). Anyone holding one, on your network, can use your phone's developer services. If one leaks, revoke it on the phone with Settings > General > Transfer or Reset > Reset Location & Privacy, then pair again.
- Logs are kept at info level, so they don't contain device identifiers or keys.
- Nothing is sent to any server, apart from Apple's TSS signing server when a DDI mount is needed.
- See [SECURITY.md](SECURITY.md) to report a vulnerability.

## Roadmap

1. ✅ Rust CLI on the Mac sets and clears the location via `idevice`.
2. ✅ SwiftUI map shell.
3. ✅ Rust as an iOS static library (XCFramework) + C FFI.
4. ✅ Full on-device flow: pairing import, loopback, DDI mount, DVT. Works with the Mac off.
5. ✅ Polish: saved places, GPX routes, Shortcuts, auto-reconnect.
6. ⏳ Optional: Waypoint's own packet-tunnel extension, to replace the WireGuard app (needs a paid developer account for the Network Extension entitlement).

## Credits

- [`idevice`](https://github.com/jkcoxson/idevice) by Jackson Coxson: the device protocol implementation (lockdown, RemotePairing, RSD, DVT, cryptexd).
- [`boringtun`](https://github.com/cloudflare/boringtun): the userspace WireGuard used by the loopback reflector.
- The StikDebug / SideStore community, for the on-device loopback approach.

## Responsible use

Waypoint is for testing and development on devices you own. Faking your location can break the terms of service of apps and games, can get accounts banned, and may be illegal where location is used for safety, attendance, fraud checks or law enforcement. Don't use it to deceive other people or to get around those checks. It comes with no warranty (see the license).

## License

MIT, see [LICENSE](LICENSE). Third-party crates keep their own licenses (idevice: MIT, boringtun: BSD-3-Clause).
