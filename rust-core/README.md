# Waypoint — phase 1 CLI

Sets or clears an iPhone's system-wide simulated location from a Mac, using the
[`idevice`](https://crates.io/crates/idevice) crate (pinned to `=0.1.68`).

```
crates/waypoint-core   library: device pick, DDI mount, location session (becomes the iOS static lib in phase 3)
crates/waypoint-cli    `waypoint` binary, thin shell over the core
```

## Prerequisites (Mac)

1. Rust: `curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh`
2. Xcode Command Line Tools (`xcode-select --install`). The `aws-lc-rs` TLS backend builds C code and needs `cmake`: `brew install cmake`.
3. iPhone plugged in by USB, unlocked, "Trust This Computer" accepted.
4. Developer Mode on (iOS 16+): Settings > Privacy & Security > Developer Mode, then reboot.
   If the toggle is missing, open Xcode once with the phone plugged in, which makes it appear.

## Build

This builds the CLI and copies it to `~/.cargo/bin`, which rustup already put on your PATH:

```sh
cargo install --path crates/waypoint-cli
```

## Run (in this order the first time)

Run these one at a time (zsh does not treat `#` as a comment when you type or paste, so there are none in the commands):

1. List devices (UDID, usb/network):
   ```sh
   waypoint devices
   ```
2. iOS version, Developer Mode, DDI mounted?
   ```sh
   waypoint info
   ```
3. Download and mount the DDI (once per phone reboot):
   ```sh
   waypoint mount -v
   ```
4. Set location to the Eiffel Tower, then check Apple Maps. On iOS 17+ it holds the connection; Ctrl-C clears and exits.
   ```sh
   waypoint set 48.8584 2.2945
   ```
5. Back to your real location:
   ```sh
   waypoint clear
   ```

Negative numbers work as-is: `waypoint set -33.8568 151.2153`.

### Experiments I need you to run (they decide phase 4's design)

1. **Does the location survive the connection closing on iOS 17+?**
   `waypoint set 48.8584 2.2945 --exit`, then open Maps and wait 30 s.
   If it snaps back, the on-device app has to keep a live DVT connection the whole time
   (that is what I assumed). If it stays, the app can be fire-and-forget.
2. **Time to Maps.** Time from `location set` printing to the blue dot moving. v1 target is 5 s.
3. **Pairing export.** `waypoint export-pairing -o ~/waypoint.mobiledevicepairing`, then over
   Wi-Fi with the cable unplugged: `waypoint --host <phone-ip> --pairing-file ~/waypoint.mobiledevicepairing info`.
   This exercises the same TCP + pairing-file path the phone will use against itself in phase 4.
   The file contains private keys. Do not commit it or share it.

## How it works

* **iOS < 17**: lockdown service `com.apple.dt.simulatelocation` from the "Developer" DDI.
  Fire-and-forget; persists after disconnect. Same as `pymobiledevice3 developer simulate-location`.
* **iOS 17+**: CoreDeviceProxy tunnel → userspace TCP stack (no root, no utun) →
  RemoteServiceDiscovery handshake → Instruments remote server (DVT) →
  `LocationSimulation` channel → `simulateLocationWithLatitude:longitude:` /
  `stopLocationSimulation`. Same as `pymobiledevice3 developer dvt simulate-location`.
  The session re-sends the coordinate every 5 s, which also detects a dead tunnel.
* **DDI**: personalized image (iOS 17+) or per-version image (< 17), cached in
  `~/Library/Caches/waypoint/ddi`, downloaded from
  `github.com/doronz88/DeveloperDiskImage` if missing. Apple's TSS server signs the
  personalized image for your phone's chip ID, so the first mount needs internet.

## If `mount` fails with "bad build manifest"

That means the community DDI's BuildManifest has no entry for your phone's chip/board
(new hardware or new iOS). `mount` then falls back to the DDI that ships inside Xcode
(`/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore`), installed as a Cryptex1
through `cryptexd`, the way current Xcode does it. For that you need a current Xcode
installed and opened once with the phone plugged in (or `xcodebuild -downloadPlatform iOS`).
Override the path with `--xcode-ddi DIR`.

## Guesses and things I could not verify (no device or GitHub raw access in my build box)

* DDI download URLs (`ddi.rs: DEFAULT_DDI_BASE_URL` and paths) follow the repo layout
  pymobiledevice3/StikDebug use. If a download 404s, drop the files into `--ddi-dir` by hand.
* The legacy path for iOS < 17 is untested. It uses the `major.minor` folder name (`16.4`),
  so point releases without their own image may fail.
* `export-pairing` gives usbmuxd's pair record. Whether that is enough for Wi-Fi/loopback
  lockdown without extra steps (the "jitterbugpair" flow) is what experiment 3 checks.
* The DVT actor runs on its own thread because `connect_rsd`'s future hits a rustc
  `Send` limitation under `tokio::spawn`. Works, but worth a look in phase 3 when the
  FFI picks a runtime model.
