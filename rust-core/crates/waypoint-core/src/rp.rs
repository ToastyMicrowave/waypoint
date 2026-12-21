//! RemotePairing ("RPPairing") path to developer services: the iOS 27 way.
//!
//! Why this exists: on iOS 27, lockdownd answers `GetValue` over the loopback VPN but
//! hangs up on `StartSession` (seen 2026-12-14 on 27.2.1, and the same failure is
//! reported by other on-device tools). Without a lockdown session there is no
//! CoreDeviceProxy, so the phase 1 route is dead on-device.
//!
//! What CoreDevice itself uses over the network instead is `remotepairingd`:
//! 1. TCP to the device's RemotePairing port (49152), "RPPairing" framed messages.
//! 2. pair-verify with an Ed25519 identity the device already trusts
//!    (an [`RpPairingFile`], made once by [`pair_via_lockdown`]).
//! 3. `createListener` → the device opens a one-off TCP port.
//! 4. TLS-PSK (key from step 2) + CDTunnel handshake on that port → an IPv6 packet
//!    tunnel, the same thing CoreDeviceProxy hands out over USB.
//! 5. Userspace TCP stack over it → RSD handshake → DVT, unchanged from phase 1.

use std::net::IpAddr;
use std::path::Path;

use idevice::{
    IdeviceService,
    provider::IdeviceProvider,
    remote_pairing::{
        RemotePairingClient, RemotePairingLockdownService, RpPairingFile, RpPairingSocket,
        connect_tls_psk_tunnel_native,
    },
    rsd::RsdHandshake,
    tcp::{adapter::Adapter, handle::AdapterHandle},
};
use std::sync::atomic::{AtomicU16, Ordering};
use std::time::Duration;

use tokio::net::TcpStream;
use tokio::time::timeout;
use tracing::{debug, info};

use crate::{Error, Result};

/// remotepairingd's traditional TCP port. Since iOS 26 the device may instead pick a
/// port at boot (advertised over Bonjour as `_remotepairing._tcp`), so this is only the
/// first guess; see [`find_port`].
pub const RP_PORT: u16 = 49152;

/// Last port that worked (0 = unknown). The app persists it between launches.
static KNOWN_PORT: AtomicU16 = AtomicU16::new(0);

pub fn set_port_hint(port: u16) {
    KNOWN_PORT.store(port, Ordering::Relaxed);
}
pub fn known_port() -> u16 {
    KNOWN_PORT.load(Ordering::Relaxed)
}

/// Does `port` speak RPPairing? Connect and run the plain-text handshake.
async fn is_rp_port(addr: IpAddr, port: u16) -> bool {
    let check = async {
        let tcp = TcpStream::connect((addr, port)).await.ok()?;
        let mut c = RemotePairingClient::new(RpPairingSocket::new(tcp), HOST_NAME);
        c.attempt_pair_verify().await.ok()
    };
    matches!(timeout(Duration::from_secs(3), check).await, Ok(Some(_)))
}

/// Find remotepairingd's port: the remembered one, then 49152, then a scan of the
/// dynamic range (49152 to 65535). Open ports are confirmed with an RPPairing
/// handshake, because lockdownd (62078) and others are open too.
///
/// The scan is slow-ish (iOS rate-limits RSTs from closed ports, so some connects
/// have to time out), roughly 20 to 60 s, and runs once; the result is remembered.
pub async fn find_port(addr: IpAddr) -> Result<u16> {
    for p in [known_port(), RP_PORT] {
        if p != 0 && is_rp_port(addr, p).await {
            set_port_hint(p);
            return Ok(p);
        }
    }
    // lockdownd's port is always open. If even that doesn't answer, the loopback
    // isn't working, and a scan would only burn a minute on timeouts.
    if !matches!(
        timeout(Duration::from_secs(4), TcpStream::connect((addr, 62078))).await,
        Ok(Ok(_))
    ) {
        return Err(Error::NoDevice(format!(
            ": nothing answers at {addr}. Connecting needs the iPhone joined to a Wi-Fi network \
             (iOS refuses developer connections otherwise) and the WireGuard Waypoint tunnel on"
        )));
    }
    info!("RemotePairing is not on {RP_PORT}; scanning the phone's ports");
    let started = std::time::Instant::now();
    let mut open = Vec::new();
    let mut set = tokio::task::JoinSet::new();
    let mut next: u32 = 49153;
    const PARALLEL: usize = 384;
    loop {
        while set.len() < PARALLEL && next <= 65535 {
            let port = next as u16;
            next += 1;
            if port == 62078 {
                continue; // lockdownd
            }
            set.spawn(async move {
                let ok = matches!(
                    timeout(Duration::from_millis(900), TcpStream::connect((addr, port))).await,
                    Ok(Ok(_))
                );
                (port, ok)
            });
        }
        match set.join_next().await {
            Some(Ok((port, true))) => open.push(port),
            Some(_) => {}
            None => break,
        }
    }
    info!("port scan took {:.1} s, open: {open:?}", started.elapsed().as_secs_f64());
    for p in open {
        if is_rp_port(addr, p).await {
            info!("RemotePairing found on port {p}");
            set_port_hint(p);
            return Ok(p);
        }
    }
    Err(Error::NoDevice(
        ": the phone isn't offering RemotePairing on any port right now. \
         If Wi-Fi is off, turn it on (it doesn't need to be connected to a network)"
            .into(),
    ))
}
/// How this host introduces itself to the phone. Also seeds the pairing identifier.
pub const HOST_NAME: &str = "Waypoint";

/// Create an RP pairing record. Needs a working lockdown session, i.e. a Mac with the
/// phone on USB or the same Wi-Fi, and the phone shows a "Trust" prompt.
pub async fn pair_via_lockdown(provider: &dyn IdeviceProvider) -> Result<RpPairingFile> {
    let svc = RemotePairingLockdownService::connect(provider).await?;
    let mut client = svc.into_client(HOST_NAME)?;
    let mut rp = RpPairingFile::generate(HOST_NAME);
    info!("requesting pairing; tap Trust on the iPhone if asked");
    client
        .connect(&mut rp, || async { "000000".to_string() })
        .await?;
    Ok(rp)
}

pub async fn read_pairing(path: &Path) -> Result<RpPairingFile> {
    Ok(RpPairingFile::read_from_file(path).await?)
}

/// A live tunnel. The RPPairing control connection must outlive the tunnel (the
/// device tears the listener down with it), so it is kept here.
pub struct RpTunnel {
    pub control: RemotePairingClient<RpPairingSocket<TcpStream>>,
    pub adapter: AdapterHandle,
    pub handshake: RsdHandshake,
}

/// Steps 1 to 5 above. `addr` is 10.7.0.1 on-device, or the phone's Wi-Fi IP from a Mac.
pub async fn open_tunnel(addr: IpAddr, rp: &mut RpPairingFile) -> Result<RpTunnel> {
    let rp_port = find_port(addr).await?;
    let tcp = match TcpStream::connect((addr, rp_port)).await {
        Ok(t) => t,
        Err(e) => {
            set_port_hint(0);
            return Err(e.into());
        }
    };
    let mut client = RemotePairingClient::new(RpPairingSocket::new(tcp), HOST_NAME);
    client.attempt_pair_verify().await?;
    client.validate_pairing(rp).await.map_err(|e| {
        Error::NoDevice(format!(
            ": the phone rejected Waypoint's RemotePairing identity ({e}). Pair again from the Mac"
        ))
    })?;
    debug!("RPPairing verified");
    let port = client.create_tcp_listener().await?;
    debug!("tunnel listener on port {port}");
    let tcp2 = TcpStream::connect((addr, port)).await?;
    let tun = connect_tls_psk_tunnel_native(tcp2, client.encryption_key()).await?;
    let info = tun.info.clone();
    info!(
        "RP tunnel up: us {} device {} mtu {} rsd {}",
        info.client_address, info.server_address, info.mtu, info.server_rsd_port
    );
    let ours: IpAddr = info.client_address.parse()?;
    let theirs: IpAddr = info.server_address.parse()?;
    let mut adapter = Adapter::new(Box::new(tun.into_inner()), ours, theirs);
    adapter.set_mss((info.mtu as usize).saturating_sub(60));
    let mut adapter = adapter.to_async_handle();
    let stream = adapter.connect(info.server_rsd_port).await?;
    let handshake = RsdHandshake::new(stream).await?;
    Ok(RpTunnel { control: client, adapter, handshake })
}

/// iOS version and installed DDI cryptex, read through the tunnel (no lockdown).
pub async fn status(t: &mut RpTunnel) -> Result<(Option<String>, Option<String>)> {
    let version = t
        .handshake
        .properties
        .get("OSVersion")
        .and_then(|v| v.as_string())
        .map(str::to_owned);
    let ddi = if t.handshake.services.contains_key("com.apple.security.cryptexd.remote") {
        idevice::cryptexd::installed_ddi(&mut t.adapter, &mut t.handshake)
            .await?
            .map(|c| format!("{} {}", c.identifier, c.version))
    } else {
        None
    };
    Ok((version, ddi))
}

/// Install the DDI cryptex from Xcode's Restore dir contents (bundled in the app).
/// Same as `ddi::install_cryptex`, but over the RemotePairing tunnel. Needs internet
/// for Apple's TSS signing server.
pub async fn install_ddi(t: &mut RpTunnel, restore_dir: &Path) -> Result<String> {
    if !restore_dir.join("BuildManifest.plist").exists() {
        return Err(Error::DdiMissing(format!("{} has no BuildManifest.plist", restore_dir.display())));
    }
    let assets = idevice::cryptexd::Cryptex1Assets::load(restore_dir).await?;
    let c = idevice::cryptexd::install_ddi(&mut t.adapter, &mut t.handshake, &assets).await?;
    Ok(format!("{} {}", c.identifier, c.version))
}

pub enum DdiOutcome {
    AlreadyMounted,
    MountedNow(String),
    NoBundledImage,
}

/// The bundled image's build, from its BuildManifest ("27B52"), for error messages.
fn bundled_build(restore_dir: &Path) -> Option<String> {
    let v = plist::Value::from_file(restore_dir.join("BuildManifest.plist")).ok()?;
    let d = v.as_dictionary()?;
    let build = d.get("ProductBuildVersion").and_then(|x| x.as_string());
    let ver = d.get("ProductVersion").and_then(|x| x.as_string());
    Some(match (ver, build) {
        (Some(v), Some(b)) => format!("{v} ({b})"),
        (None, Some(b)) | (Some(b), None) => b.to_string(),
        _ => return None,
    })
}

/// Check the DDI and install it if needed, over RemotePairing. Same robustness as the
/// Mac path in `ddi::install_cryptex`: up to 3 tries, each on a fresh tunnel (the
/// 17 MB upload sometimes times out), and "already exists" counts as success.
/// A non-transient failure is reported as a likely version mismatch, which is what
/// happens after an iOS update that the bundled image doesn't cover.
pub async fn ensure_ddi(addr: IpAddr, rp_path: &Path, restore_dir: Option<&Path>) -> Result<DdiOutcome> {
    let mut rp = read_pairing(rp_path).await?;
    let mut t = open_tunnel(addr, &mut rp).await?;
    let (ios, mounted) = status(&mut t).await?;
    if mounted.is_some() {
        return Ok(DdiOutcome::AlreadyMounted);
    }
    let Some(dir) = restore_dir else { return Ok(DdiOutcome::NoBundledImage) };
    let mut attempt = 0;
    loop {
        attempt += 1;
        match install_ddi(&mut t, dir).await {
            Ok(c) => return Ok(DdiOutcome::MountedNow(c)),
            Err(Error::Device(e)) if crate::ddi::is_cryptex_exists(&e) => {
                return Ok(DdiOutcome::AlreadyMounted);
            }
            Err(Error::Device(e)) if attempt < 3 && crate::ddi::is_transient(&e) => {
                tracing::warn!("DDI install attempt {attempt} failed ({e}); retrying on a new tunnel");
                tokio::time::sleep(Duration::from_millis(500 * attempt)).await;
                drop(t);
                t = open_tunnel(addr, &mut rp).await?;
            }
            Err(e) => {
                let bundled = bundled_build(dir).unwrap_or_else(|| "unknown".into());
                let ios = ios.unwrap_or_else(|| "unknown".into());
                return Err(Error::Other(format!(
                    "Couldn't mount the Developer Disk Image ({e}). Waypoint carries the image from \
                     Xcode build {bundled}; this iPhone runs iOS {ios}. After an iOS update this usually \
                     means the image is too old. Fix: update Xcode on the Mac, run app/scripts/bundle-ddi.sh \
                     and reinstall Waypoint. Quicker: plug the iPhone into the Mac with Xcode open once; \
                     the Mac mounts it, and it stays mounted until the next reboot"
                )));
            }
        }
    }
}
