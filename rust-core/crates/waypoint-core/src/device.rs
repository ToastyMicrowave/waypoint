//! Picking a device and reading what we need to know about it.

use std::net::IpAddr;
use std::path::PathBuf;

use idevice::{
    IdeviceService, lockdown::LockdownClient, mobile_image_mounter::ImageMounter,
    pairing_file::PairingFile,
    provider::{IdeviceProvider, TcpProvider},
};

pub use idevice::provider::IdeviceProvider as IdeviceProviderDyn;

use crate::{Error, Result};

const LABEL: &str = "waypoint";

/// How to reach the phone.
#[derive(Debug, Clone)]
pub enum Target {
    /// Through the host's usbmuxd (USB cable, or Wi-Fi sync that usbmuxd already sees).
    /// `None` picks the first USB device, else the first network one.
    #[cfg(feature = "usbmuxd")]
    Usbmuxd { udid: Option<String> },
    /// Straight TCP to lockdownd with a pairing file. On the phone itself this will be
    /// the loopback VPN address (LocalDevVPN / StikDebug use 10.7.0.1).
    Network { addr: IpAddr, pairing_file: PathBuf },
}

pub async fn provider(target: &Target) -> Result<Box<dyn IdeviceProvider>> {
    match target {
        #[cfg(feature = "usbmuxd")]
        Target::Usbmuxd { udid } => {
            use idevice::usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdConnection};
            let mut mux = UsbmuxdConnection::default().await?;
            let dev = match udid {
                Some(u) => mux
                    .get_device(u)
                    .await
                    .map_err(|_| Error::NoDevice(format!(" with UDID {u}")))?,
                None => {
                    let devs = mux.get_devices().await?;
                    devs.iter()
                        .find(|d| d.connection_type == Connection::Usb)
                        .or_else(|| devs.first())
                        .cloned()
                        .ok_or_else(|| Error::NoDevice(" (is the iPhone plugged in and trusted?)".into()))?
                }
            };
            let addr = UsbmuxdAddr::from_env_var()
                .map_err(|e| Error::NoDevice(format!(": bad USBMUXD_SOCKET_ADDRESS ({e})")))?;
            Ok(Box::new(dev.to_provider(addr, LABEL)))
        }
        Target::Network { addr, pairing_file } => {
            let pairing_file = PairingFile::read_from_file(pairing_file)?;
            Ok(Box::new(TcpProvider {
                addr: *addr,
                scope_id: None,
                pairing_file,
                label: LABEL.into(),
            }))
        }
    }
}

/// Devices usbmuxd currently sees: (udid, "usb" | "network").
#[cfg(feature = "usbmuxd")]
pub async fn list() -> Result<Vec<(String, String)>> {
    use idevice::usbmuxd::{Connection, UsbmuxdConnection};
    let mut mux = UsbmuxdConnection::default().await?;
    Ok(mux
        .get_devices()
        .await?
        .into_iter()
        .map(|d| {
            let kind = match d.connection_type {
                Connection::Usb => "usb".to_string(),
                Connection::Network(ip) => format!("network ({ip})"),
                Connection::Unknown(s) => format!("unknown ({s})"),
            };
            (d.udid, kind)
        })
        .collect())
}

/// Copy the host's pair record for a device out of usbmuxd. This is the file the
/// on-device build will import in phase 4. It holds private keys: treat it like a password.
#[cfg(feature = "usbmuxd")]
pub async fn export_pairing_file(udid: Option<&str>) -> Result<Vec<u8>> {
    use idevice::usbmuxd::UsbmuxdConnection;
    let udid = match udid {
        Some(u) => u.to_string(),
        None => list()
            .await?
            .into_iter()
            .next()
            .map(|(u, _)| u)
            .ok_or_else(|| Error::NoDevice(String::new()))?,
    };
    let mut mux = UsbmuxdConnection::default().await?;
    let pf = mux.get_pair_record(&udid).await?;
    Ok(pf.serialize()?)
}

#[derive(Debug, Clone)]
pub struct DeviceInfo {
    pub name: Option<String>,
    pub product_version: String,
    pub major: u8,
    pub unique_chip_id: Option<u64>,
    /// `None` when the device does not report it (iOS < 16 has no Developer Mode).
    pub developer_mode: Option<bool>,
}

impl DeviceInfo {
    /// iOS 17 moved developer services behind CoreDevice / RemoteServiceDiscovery,
    /// and the DDI became "personalized" (signed per-device by Apple's TSS).
    pub fn is_modern(&self) -> bool {
        self.major >= 17
    }
}

pub async fn probe(provider: &dyn IdeviceProvider) -> Result<DeviceInfo> {
    let mut lockdown = LockdownClient::connect(provider).await?;
    // Some keys are readable without a session, some are not; just start one.
    lockdown
        .start_session(&provider.get_pairing_file().await?)
        .await?;

    let product_version = lockdown
        .get_value(Some("ProductVersion"), None)
        .await?
        .as_string()
        .map(str::to_owned)
        .ok_or_else(|| Error::BadVersion("non-string".into()))?;
    let major = product_version
        .split('.')
        .next()
        .and_then(|m| m.parse().ok())
        .ok_or_else(|| Error::BadVersion(product_version.clone()))?;
    let name = lockdown
        .get_value(Some("DeviceName"), None)
        .await
        .ok()
        .and_then(|v| v.as_string().map(str::to_owned));
    let unique_chip_id = lockdown
        .get_value(Some("UniqueChipID"), None)
        .await
        .ok()
        .and_then(|v| v.as_unsigned_integer());

    let developer_mode = if major >= 16 {
        let mut mounter = ImageMounter::connect(provider).await?;
        Some(mounter.query_developer_mode_status().await?)
    } else {
        None
    };

    Ok(DeviceInfo {
        name,
        product_version,
        major,
        unique_chip_id,
        developer_mode,
    })
}
