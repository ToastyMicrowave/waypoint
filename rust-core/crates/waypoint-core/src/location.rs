//! Setting and clearing the simulated location.
//!
//! Two transports, picked by iOS version, exactly as pymobiledevice3 does:
//!
//! * **iOS < 17 ("legacy")**: lockdown service `com.apple.dt.simulatelocation` (from the
//!   DDI). Tiny binary protocol: `u32 0` + length-prefixed lat/lon strings to set,
//!   `u32 1` to clear. Fire-and-forget; the location persists after we disconnect.
//!   pymobiledevice3: `developer simulate-location set`.
//!
//! * **iOS 17+ ("dvt")**: there is no plain lockdown port any more. We open a
//!   CoreDeviceProxy tunnel, run a userspace TCP stack over it (no root, no utun),
//!   do the RemoteServiceDiscovery handshake, connect to the Instruments remote server
//!   (DVT) and open its `LocationSimulation` channel, then call
//!   `simulateLocationWithLatitude:longitude:` / `stopLocationSimulation`.
//!   pymobiledevice3: `developer dvt simulate-location set`.
//!
//! The DVT simulation is tied to the connection: the session must stay open for the
//! location to stay put (UNVERIFIED on your device; `waypoint set --exit` lets you test
//! it). That is why this is an actor that owns the connection on its own task rather
//! than a one-shot function: phase 4's app needs exactly this long-lived handle.

use std::time::Duration;

use idevice::{
    IdeviceService, RsdService,
    core_device_proxy::CoreDeviceProxy,
    dvt::{location_simulation::LocationSimulationClient, remote_server::RemoteServerClient},
    provider::IdeviceProvider,
    rsd::RsdHandshake,
    services::simulate_location::LocationSimulationService,
};
use std::net::IpAddr;

use idevice::remote_pairing::RpPairingFile;
use tokio::sync::{mpsc, oneshot};
use tracing::{debug, warn};

use crate::device::DeviceInfo;
use crate::{Error, Result};

/// How often the DVT session re-sends the active coordinate. Mirrors idevice's own
/// `location_simulation` tool (5 s). It doubles as a liveness check: if the tunnel has
/// died we find out within one interval instead of when the user next taps.
const KEEPALIVE: Duration = Duration::from_secs(5);

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Transport {
    Legacy,
    Dvt,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Coordinate {
    pub lat: f64,
    pub lon: f64,
}

impl Coordinate {
    pub fn new(lat: f64, lon: f64) -> Result<Self> {
        if !lat.is_finite() || !(-90.0..=90.0).contains(&lat) {
            return Err(Error::BadCoordinate(format!("latitude {lat} not in [-90, 90]")));
        }
        if !lon.is_finite() || !(-180.0..=180.0).contains(&lon) {
            return Err(Error::BadCoordinate(format!("longitude {lon} not in [-180, 180]")));
        }
        Ok(Self { lat, lon })
    }
}

enum Cmd {
    Set(Coordinate, oneshot::Sender<Result<()>>),
    Clear(oneshot::Sender<Result<()>>),
}

/// A live handle to the phone's location simulation. Cheap to call from any task.
pub struct LocationSession {
    tx: mpsc::Sender<Cmd>,
    transport: Transport,
    task: Task,
}

/// The DVT actor runs on its own OS thread with a current-thread runtime. Reason: the
/// future returned by `RemoteServerClient::connect_rsd` trips a rustc limitation
/// ("implementation of RsdService is not general enough", rust-lang/rust#110338
/// family) when checked for `Send`, so it cannot go through `tokio::spawn`. A
/// dedicated thread does not need `Send` futures, and one thread per live session is
/// fine for an app that only ever has one.
enum Task {
    Tokio(tokio::task::JoinHandle<()>),
    Thread(std::thread::JoinHandle<()>),
}

/// Where the DVT connection's tunnel comes from.
enum DvtSource {
    /// lockdown session → CoreDeviceProxy (USB / Wi-Fi from a Mac; iOS 17 to 26 on-device).
    Lockdown(Box<dyn IdeviceProvider>),
    /// RemotePairing (iOS 27 on-device, where lockdown sessions over the loopback fail).
    RemotePairing { addr: IpAddr, pairing: RpPairingFile },
}

fn spawn_dvt_thread(
    source: DvtSource,
    rx: mpsc::Receiver<Cmd>,
    ready: oneshot::Sender<Result<()>>,
) -> Result<Task> {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()?;
    let handle = std::thread::Builder::new()
        .name("waypoint-dvt".into())
        // idevice's connect futures need far more than the 512 KB an iOS secondary
        // thread gets by default (stack overflow seen on-device).
        .stack_size(16 * 1024 * 1024)
        .spawn(move || rt.block_on(dvt_actor(source, rx, ready)))?;
    Ok(Task::Thread(handle))
}

impl LocationSession {
    pub async fn open(provider: Box<dyn IdeviceProvider>, info: &DeviceInfo) -> Result<Self> {
        let transport = if info.is_modern() { Transport::Dvt } else { Transport::Legacy };
        let (tx, rx) = mpsc::channel(8);
        let (ready_tx, ready_rx) = oneshot::channel();
        let task = match transport {
            Transport::Legacy => Task::Tokio(tokio::spawn(legacy_actor(provider, rx, ready_tx))),
            Transport::Dvt => spawn_dvt_thread(DvtSource::Lockdown(provider), rx, ready_tx)?,
        };
        ready_rx.await.map_err(|_| Error::SessionClosed)??;
        Ok(Self { tx, transport, task })
    }

    /// iOS 27 on-device: open the DVT session through a RemotePairing tunnel.
    pub async fn open_remote_pairing(addr: IpAddr, pairing: RpPairingFile) -> Result<Self> {
        let (tx, rx) = mpsc::channel(8);
        let (ready_tx, ready_rx) = oneshot::channel();
        let task = spawn_dvt_thread(DvtSource::RemotePairing { addr, pairing }, rx, ready_tx)?;
        ready_rx.await.map_err(|_| Error::SessionClosed)??;
        Ok(Self { tx, transport: Transport::Dvt, task })
    }

    pub fn transport(&self) -> Transport {
        self.transport
    }

    /// Whether the location is expected to survive this session closing.
    pub fn persists_after_close(&self) -> bool {
        self.transport == Transport::Legacy
    }

    pub async fn set(&self, c: Coordinate) -> Result<()> {
        let (tx, rx) = oneshot::channel();
        self.tx.send(Cmd::Set(c, tx)).await.map_err(|_| Error::SessionClosed)?;
        rx.await.map_err(|_| Error::SessionClosed)?
    }

    pub async fn clear(&self) -> Result<()> {
        let (tx, rx) = oneshot::channel();
        self.tx.send(Cmd::Clear(tx)).await.map_err(|_| Error::SessionClosed)?;
        rx.await.map_err(|_| Error::SessionClosed)?
    }

    /// True once the underlying connection has died (keepalive failed, phone gone).
    pub fn is_closed(&self) -> bool {
        match &self.task {
            Task::Tokio(h) => h.is_finished(),
            Task::Thread(h) => h.is_finished(),
        }
    }

    /// Drop the connection. Does NOT clear first; call `clear()` if you want that.
    pub async fn close(self) {
        drop(self.tx);
        match self.task {
            Task::Tokio(h) => {
                let _ = h.await;
            }
            Task::Thread(h) => {
                let _ = tokio::task::spawn_blocking(move || h.join()).await;
            }
        }
    }
}

async fn legacy_actor(
    provider: Box<dyn IdeviceProvider>,
    mut rx: mpsc::Receiver<Cmd>,
    ready: oneshot::Sender<Result<()>>,
) {
    // Probe once so `open` fails fast if the DDI is not mounted.
    match LocationSimulationService::connect(&*provider).await {
        Ok(_) => {
            let _ = ready.send(Ok(()));
        }
        Err(e) => {
            let _ = ready.send(Err(e.into()));
            return;
        }
    }
    // The legacy service closes its socket after each command in practice, so connect
    // per command rather than holding one open.
    while let Some(cmd) = rx.recv().await {
        let res = async {
            let mut svc = LocationSimulationService::connect(&*provider).await?;
            match &cmd {
                Cmd::Set(c, _) => svc.set(&c.lat.to_string(), &c.lon.to_string()).await?,
                Cmd::Clear(_) => svc.clear().await?,
            }
            Ok::<_, Error>(())
        }
        .await;
        match cmd {
            Cmd::Set(_, r) | Cmd::Clear(r) => {
                let _ = r.send(res);
            }
        }
    }
}

async fn dvt_actor(
    source: DvtSource,
    mut rx: mpsc::Receiver<Cmd>,
    ready: oneshot::Sender<Result<()>>,
) {
    // Everything below borrows from the locals of this function, which is why the
    // connection lives on its own task instead of in the LocationSession struct.
    let setup = async {
        let (mut adapter, mut handshake, control) = match source {
            DvtSource::Lockdown(provider) => {
                let proxy = CoreDeviceProxy::connect(&*provider).await?;
                let rsd_port = proxy.tunnel_info().server_rsd_port;
                debug!("CoreDeviceProxy tunnel up, RSD port {rsd_port}");
                let mut adapter = proxy.create_software_tunnel()?.to_async_handle();
                let stream = adapter.connect(rsd_port).await?;
                let handshake = RsdHandshake::new(stream).await?;
                (adapter, handshake, None)
            }
            DvtSource::RemotePairing { addr, mut pairing } => {
                let t = crate::rp::open_tunnel(addr, &mut pairing).await?;
                (t.adapter, t.handshake, Some(t.control))
            }
        };
        let mut rs = RemoteServerClient::connect_rsd(&mut adapter, &mut handshake).await?;
        // The remote server sends a capabilities message on channel 0 first; it must be
        // drained before opening channels (same as idevice's tool).
        rs.read_message(0).await?;
        Ok::<_, Error>((adapter, rs, control))
    };
    let (_adapter, mut rs, _control) = match setup.await {
        Ok(v) => v,
        Err(e) => {
            let _ = ready.send(Err(e));
            return;
        }
    };
    let mut ls = match LocationSimulationClient::new(&mut rs).await {
        Ok(ls) => ls,
        Err(e) => {
            let _ = ready.send(Err(e.into()));
            return;
        }
    };
    let _ = ready.send(Ok(()));

    let mut active: Option<Coordinate> = None;
    let mut tick = tokio::time::interval(KEEPALIVE);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    loop {
        tokio::select! {
            cmd = rx.recv() => match cmd {
                None => break, // session dropped
                Some(Cmd::Set(c, r)) => {
                    let res = ls.set(c.lat, c.lon).await.map_err(Error::from);
                    if res.is_ok() { active = Some(c); }
                    let _ = r.send(res);
                }
                Some(Cmd::Clear(r)) => {
                    let res = ls.clear().await.map_err(Error::from);
                    if res.is_ok() { active = None; }
                    let _ = r.send(res);
                }
            },
            _ = tick.tick() => {
                if let Some(c) = active
                    && let Err(e) = ls.set(c.lat, c.lon).await
                {
                    warn!("keepalive failed, closing session: {e}");
                    break;
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Coordinate;

    #[test]
    fn coordinate_bounds() {
        assert!(Coordinate::new(37.3349, -122.0090).is_ok());
        assert!(Coordinate::new(-90.0, 180.0).is_ok());
        assert!(Coordinate::new(90.1, 0.0).is_err());
        assert!(Coordinate::new(0.0, -180.5).is_err());
        assert!(Coordinate::new(f64::NAN, 0.0).is_err());
    }
}
