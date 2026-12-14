# Security policy

## Reporting a vulnerability

Please report security issues privately through GitHub's
[private vulnerability reporting](../../security/advisories/new) for this repository,
not in a public issue. Include steps to reproduce and the iOS version. You should get
a reply within a week.

## Scope

In scope:

- The app leaking pairing records, RemotePairing identities or WireGuard keys
  (to logs, backups, other apps or the network).
- The loopback reflector being reachable from anything other than `127.0.0.1` on the
  phone, or accepting packets from an unauthenticated WireGuard peer.
- Memory-safety bugs at the Swift/Rust FFI boundary.
- Malicious GPX or pairing files causing crashes or code execution.

Out of scope: what Apple's developer services allow once a valid pairing record is
used (that is the purpose of the app), and bugs in third-party crates (please report
those upstream: [idevice](https://github.com/jkcoxson/idevice),
[boringtun](https://github.com/cloudflare/boringtun)).

## What to never share

Pairing records (`*.mobiledevicepairing`, `/var/db/lockdown/*.plist`) and RemotePairing
identities (`waypoint-rp*.plist`) contain private keys that grant developer access to
your phone. Don't attach them to issues. Redact your device's UDID and ECID from logs.

## Dependency checks

`cd rust-core && cargo deny check` checks advisories, licenses and sources. Ignored
advisories are listed with their reason in `rust-core/deny.toml`.
