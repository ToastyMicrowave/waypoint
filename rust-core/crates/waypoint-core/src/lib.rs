//! Waypoint core: everything that talks to the iPhone.
//!
//! This crate is deliberately UI-free and CLI-free so that phase 3 can wrap it in a
//! C FFI and build it as an iOS static library. The CLI in `waypoint-cli` is a thin
//! shell over the public API here.
//!
//! Flow, mirroring pymobiledevice3:
//! 1. [`device::Target`] -> an `IdeviceProvider` (usbmuxd on a Mac, or TCP + pairing
//!    file, which is what the on-device build will use over the loopback VPN).
//! 2. [`device::probe`] reads iOS version + Developer Mode state.
//! 3. [`ddi::ensure_mounted`] mounts the Developer Disk Image if it is not already.
//! 4. [`location::LocationSession`] opens the right location service for that iOS
//!    version and exposes `set` / `clear`.

pub mod ddi;
pub mod device;
pub mod error;
pub mod location;
pub mod rp;

pub use error::{Error, Result};
