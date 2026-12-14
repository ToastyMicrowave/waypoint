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
use tokio::net::TcpStream;
use tracing::{debug, info};

use crate::{Error, Result};

/// remotepairingd's TCP port. Same on Wi-Fi and through the loopback VPN.
pub const RP_PORT: u16 = 49152;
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
    let tcp = TcpStream::connect((addr, RP_PORT)).await?;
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
