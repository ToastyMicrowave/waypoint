//! Developer Disk Image (DDI) handling.
//!
//! Why this exists: the location services (`com.apple.dt.simulatelocation` and the DVT
//! `LocationSimulation` channel) are not on a stock iPhone. They live on the DDI, a disk
//! image that Xcode mounts when you use a phone for development. Until it is mounted,
//! lockdownd simply refuses to start those services.
//!
//! * iOS < 17: one image per iOS version (`DeveloperDiskImage.dmg` + `.signature`),
//!   mounted as type "Developer".
//! * iOS 17+: one universal "personalized" image (`Image.dmg`, `Image.dmg.trustcache`,
//!   `BuildManifest.plist`). Before mounting, the phone needs an Apple-signed manifest
//!   for *its* chip ID; idevice asks the phone first and falls back to Apple's TSS server.
//!
//! The mount lasts until the phone reboots, so this normally runs once per boot.

use std::path::{Path, PathBuf};

use idevice::{
    IdeviceError, IdeviceService, core_device_proxy::CoreDeviceProxy, cryptexd,
    mobile_image_mounter::ImageMounter, provider::IdeviceProvider, rsd::RsdHandshake,
};
use tracing::{debug, info, warn};

use crate::device::DeviceInfo;
use crate::{Error, Result};

/// GUESS (unverified from the build sandbox, which cannot reach GitHub raw): this is the
/// repo pymobiledevice3's `auto-mount` and StikDebug pull from.
/// Where Xcode 15+ unpacks the universal iOS DDI. Newer iOS releases ship their DDI
/// as a "Cryptex1" bundle here, which only Xcode installs; the community mirror may lag.
pub const XCODE_DDI_RESTORE_DIR: &str = "/Library/Developer/DeveloperDiskImages/iOS_DDI/Restore";

pub const DEFAULT_DDI_BASE_URL: &str =
    "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main";

#[derive(Debug, Clone)]
pub struct DdiSource {
    /// Local cache. Files are looked for here first and downloaded into it if allowed.
    pub dir: PathBuf,
    pub allow_download: bool,
    pub base_url: String,
    /// Xcode's unpacked DDI `Restore` dir, used for the Cryptex1 fallback.
    pub xcode_restore_dir: PathBuf,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MountOutcome {
    AlreadyMounted,
    Mounted,
}

pub async fn is_mounted(provider: &dyn IdeviceProvider, info: &DeviceInfo) -> Result<bool> {
    let mut mounter = ImageMounter::connect(provider).await?;
    let kind = if info.is_modern() { "Personalized" } else { "Developer" };
    match mounter.lookup_image(kind).await {
        Ok(_) => return Ok(true),
        Err(IdeviceError::NotFound) => {}
        Err(e) => return Err(e.into()),
    }
    if info.is_modern() {
        return Ok(installed_cryptex(provider).await?.is_some());
    }
    Ok(false)
}

/// The DDI installed through cryptexd (newer iOS), as "identifier version".
/// Errors from devices that have no cryptexd are treated as "none".
pub async fn installed_cryptex(provider: &dyn IdeviceProvider) -> Result<Option<String>> {
    let (mut adapter, mut handshake) = match rsd(provider).await {
        Ok(v) => v,
        Err(e) => {
            debug!("no RSD for cryptex check: {e}");
            return Ok(None);
        }
    };
    if !handshake.services.contains_key("com.apple.security.cryptexd.remote") {
        return Ok(None);
    }
    match cryptexd::installed_ddi(&mut adapter, &mut handshake).await {
        Ok(c) => Ok(c.map(|c| format!("{} {}", c.identifier, c.version))),
        Err(e) => {
            debug!("cryptexd installed_ddi failed: {e}");
            Ok(None)
        }
    }
}

async fn rsd(
    provider: &dyn IdeviceProvider,
) -> Result<(idevice::tcp::handle::AdapterHandle, RsdHandshake)> {
    let proxy = CoreDeviceProxy::connect(provider).await?;
    let port = proxy.tunnel_info().server_rsd_port;
    let mut adapter = proxy.create_software_tunnel()?.to_async_handle();
    let stream = adapter.connect(port).await?;
    let handshake = RsdHandshake::new(stream).await?;
    Ok((adapter, handshake))
}

/// Whether the phone's RSD handshake lists cryptexd with the CryptexInstall feature.
pub async fn supports_cryptex_install(provider: &dyn IdeviceProvider) -> bool {
    match rsd(provider).await {
        Ok((_a, h)) => h
            .services
            .get("com.apple.security.cryptexd.remote")
            .and_then(|s| s.features.as_ref())
            .is_some_and(|f| f.iter().any(|x| x == cryptexd::FEATURE_CRYPTEX_INSTALL)),
        Err(e) => {
            debug!("RSD unavailable for cryptex probe: {e}");
            false
        }
    }
}

/// Install the DDI the way current Xcode does on new iOS: personalize the Cryptex1
/// bundle from Xcode's Restore dir via Apple TSS and hand it to cryptexd.
pub async fn install_cryptex(provider: &dyn IdeviceProvider, restore_dir: &Path) -> Result<String> {
    if !restore_dir.join("BuildManifest.plist").exists() {
        return Err(Error::DdiMissing(format!(
            "{} not found. Install Xcode (26+), open it once with the iPhone plugged in, \
             or run `xcodebuild -downloadPlatform iOS`",
            restore_dir.join("BuildManifest.plist").display()
        )));
    }
    let assets = cryptexd::Cryptex1Assets::load(restore_dir).await?;
    // The 17 MB upload rides a userspace TCP stack over the CoreDevice tunnel. Seen on
    // 2026-12-14: about 1 in 3 installs right after an uninstall timed out mid-transfer,
    // and a retry on a fresh tunnel then worked. So: up to 3 tries, each on a new tunnel.
    let mut attempt = 0;
    let result = loop {
        attempt += 1;
        let (mut adapter, mut handshake) = rsd(provider).await?;
        match cryptexd::install_ddi(&mut adapter, &mut handshake, &assets).await {
            Err(e) if attempt < 3 && is_transient(&e) => {
                warn!("cryptex install attempt {attempt} failed ({e}); retrying on a new tunnel");
                tokio::time::sleep(std::time::Duration::from_millis(500 * attempt)).await;
            }
            other => break other,
        }
    };
    match result {
        Ok(c) => Ok(format!("{} {}", c.identifier, c.version)),
        // Someone else (usually macOS CoreDevice) installed it between our check and
        // our install. cryptexd says EEXIST (17) only after TSS signing and upload,
        // so this still means everything on our side worked. Not an error.
        Err(e) if is_cryptex_exists(&e) => {
            info!("cryptexd: DDI cryptex already exists, treating as mounted");
            Ok(installed_cryptex(provider)
                .await?
                .unwrap_or_else(|| "com.apple.MobileAsset.DDI (already installed)".into()))
        }
        Err(e) => Err(e.into()),
    }
}

pub(crate) fn is_transient(e: &IdeviceError) -> bool {
    let s = e.to_string();
    s.contains("timed out") || s.contains("timeout") || s.contains("socket io failed")
}

pub(crate) fn is_cryptex_exists(e: &IdeviceError) -> bool {
    let s = e.to_string();
    s.contains("com.apple.security.cryptex: 17") || s.contains("cryptex already exists")
}

/// Remove the installed DDI cryptex (it would vanish at the next reboot anyway).
/// Testing aid: lets `mount` run the real install path even though macOS CoreDevice
/// mounts the DDI on its own whenever the phone connects to a Mac with Xcode.
pub async fn uninstall_cryptex(provider: &dyn IdeviceProvider) -> Result<bool> {
    use idevice::RsdService as _;
    let (mut adapter, mut handshake) = rsd(provider).await?;
    let Some(c) = cryptexd::installed_ddi(&mut adapter, &mut handshake).await? else {
        return Ok(false);
    };
    let client: cryptexd::CryptexdClient<Box<dyn idevice::ReadWrite>> =
        cryptexd::CryptexdClient::connect_rsd(&mut adapter, &mut handshake).await?;
    client.uninstall(&c.identifier, Some(&c.version)).await?;
    Ok(true)
}

/// Chip/board IDs the phone reports, for diagnosing manifest mismatches.
pub async fn personalization_ids(provider: &dyn IdeviceProvider) -> Result<String> {
    let mut m = ImageMounter::connect(provider).await?;
    let ids = m.query_personalization_identifiers(None).await?;
    let get = |k: &str| ids.get(k).and_then(|v| v.as_unsigned_integer()).map(|v| format!("{v:#x}"));
    Ok(format!(
        "BoardId={} ChipID={}",
        get("BoardId").unwrap_or_else(|| "?".into()),
        get("ChipID").unwrap_or_else(|| "?".into())
    ))
}

pub async fn ensure_mounted(
    provider: &dyn IdeviceProvider,
    info: &DeviceInfo,
    src: &DdiSource,
    mut progress: impl FnMut(usize, usize),
) -> Result<MountOutcome> {
    if info.developer_mode == Some(false) {
        return Err(Error::DeveloperModeOff);
    }
    if is_mounted(provider, info).await? {
        debug!("DDI already mounted");
        return Ok(MountOutcome::AlreadyMounted);
    }

    let mut mounter = ImageMounter::connect(provider).await?;

    if info.is_modern() && supports_cryptex_install(provider).await {
        // Confirmed on iOS 27.2.1 (2026-12-14): the DDI is a Cryptex1
        // (com.apple.MobileAsset.DDI) and the community personalized manifest has no
        // identity for that phone. Go straight to the cryptex route when the phone
        // advertises it.
        info!("phone advertises cryptexd CryptexInstall; installing DDI cryptex from Xcode");
        let installed = install_cryptex(provider, &src.xcode_restore_dir).await?;
        info!("installed {installed}");
    } else if info.is_modern() {
        let rel = "PersonalizedImages/Xcode_iOS_DDI_Personalized";
        let image = fetch(src, rel, "Image.dmg").await?;
        let trust_cache = fetch(src, rel, "Image.dmg.trustcache").await?;
        let manifest = fetch(src, rel, "BuildManifest.plist").await?;
        let chip_id = info
            .unique_chip_id
            .ok_or_else(|| Error::DdiMissing("device did not report UniqueChipID".into()))?;

        info!("mounting personalized DDI ({} MB)", image.len() / 1_000_000);
        // The callback is Fn, so funnel progress through a RefCell.
        let cell = std::cell::RefCell::new(&mut progress);
        let res = mounter
            .mount_personalized_with_callback(
                provider,
                image,
                trust_cache,
                &manifest,
                None,
                chip_id,
                |((n, d), ())| {
                    (cell.borrow_mut())(n, d);
                    async {}
                },
                (),
            )
            .await;
        match res {
            Ok(()) => {}
            // The manifest has no build identity for this phone's board/chip (new
            // hardware or new iOS): fall back to Xcode's Cryptex1 bundle.
            Err(IdeviceError::BadBuildManifest) => {
                let ids = personalization_ids(provider).await.unwrap_or_default();
                warn!("personalized manifest has no identity for this phone ({ids}); trying Xcode cryptex");
                let installed = install_cryptex(provider, &src.xcode_restore_dir)
                    .await
                    .map_err(|e| Error::DdiMissing(format!(
                        "community manifest does not cover this phone ({ids}), and the Xcode \
                         cryptex fallback failed: {e}"
                    )))?;
                info!("installed {installed}");
            }
            Err(e) => return Err(e.into()),
        }
    } else {
        // "16.4.1" -> "16.4": the repo keys images by major.minor.
        let mm: String = info
            .product_version
            .split('.')
            .take(2)
            .collect::<Vec<_>>()
            .join(".");
        let rel = format!("DeveloperDiskImages/{mm}");
        let image = fetch(src, &rel, "DeveloperDiskImage.dmg").await?;
        let sig = fetch(src, &rel, "DeveloperDiskImage.dmg.signature").await?;
        info!("mounting developer DDI for iOS {mm}");
        mounter.mount_developer(&image, sig).await?;
    }
    Ok(MountOutcome::Mounted)
}

async fn fetch(src: &DdiSource, rel_dir: &str, name: &str) -> Result<Vec<u8>> {
    let local = src.dir.join(rel_dir).join(name);
    if let Ok(bytes) = tokio::fs::read(&local).await {
        debug!("using cached {}", local.display());
        return Ok(bytes);
    }
    if !src.allow_download {
        return Err(Error::DdiMissing(format!(
            "{} (download disabled)",
            local.display()
        )));
    }
    download_to(&format!("{}/{rel_dir}/{name}", src.base_url), &local).await
}

#[cfg(feature = "download")]
async fn download_to(url: &str, dest: &Path) -> Result<Vec<u8>> {
    info!("downloading {url}");
    let resp = reqwest::get(url)
        .await
        .and_then(|r| r.error_for_status())
        .map_err(|e| Error::Download(format!("{url}: {e}")))?;
    let bytes = resp
        .bytes()
        .await
        .map_err(|e| Error::Download(format!("{url}: {e}")))?
        .to_vec();
    if let Some(parent) = dest.parent() {
        tokio::fs::create_dir_all(parent).await?;
    }
    // Write to a temp name then rename, so a killed download never leaves a truncated
    // file that later looks like a valid cache hit.
    let tmp = dest.with_extension("part");
    tokio::fs::write(&tmp, &bytes).await?;
    tokio::fs::rename(&tmp, dest).await?;
    Ok(bytes)
}

#[cfg(not(feature = "download"))]
async fn download_to(url: &str, _dest: &Path) -> Result<Vec<u8>> {
    Err(Error::DdiMissing(format!("{url} (built without download support)")))
}
