//! `waypoint` - phase 1 CLI. A thin shell over `waypoint-core`.

use std::io::Write;
use std::net::IpAddr;
use std::path::PathBuf;

use anyhow::{Context, Result, bail};
use clap::{Parser, Subcommand};
use waypoint_core::{
    ddi::{self, DdiSource, MountOutcome},
    device::{self, DeviceInfo, Target},
    location::{Coordinate, LocationSession, Transport},
};

#[derive(Parser)]
#[command(name = "waypoint", version, about = "Set or clear an iPhone's simulated location")]
struct Cli {
    /// Device UDID (default: first USB device usbmuxd sees)
    #[arg(long, global = true, env = "WAYPOINT_UDID")]
    udid: Option<String>,

    /// Connect over TCP to this address instead of usbmuxd (needs --pairing-file)
    #[arg(long, global = true, requires = "pairing_file")]
    host: Option<IpAddr>,

    /// Pairing file for --host (see `export-pairing`)
    #[arg(long, global = true)]
    pairing_file: Option<PathBuf>,

    /// Where Developer Disk Image files are cached
    #[arg(long, global = true, env = "WAYPOINT_DDI_DIR")]
    ddi_dir: Option<PathBuf>,

    /// Xcode's unpacked DDI Restore directory (Cryptex1 fallback for new iOS)
    #[arg(long, global = true)]
    xcode_ddi: Option<PathBuf>,

    /// Never download the DDI; fail if it is not in --ddi-dir
    #[arg(long, global = true)]
    offline: bool,

    /// More logging (-v info, -vv debug, -vvv trace)
    #[arg(short, long, global = true, action = clap::ArgAction::Count)]
    verbose: u8,

    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    /// List devices usbmuxd can see
    Devices,
    /// Show iOS version, Developer Mode and DDI state
    Info,
    /// Mount the Developer Disk Image if it is not mounted yet
    Mount {
        /// Install even if a DDI is already mounted (e.g. CoreDevice got there first).
        /// Re-runs the full Xcode cryptex -> TSS -> cryptexd path; mainly for testing.
        #[arg(long)]
        force: bool,
        /// Uninstall the current DDI cryptex first, then install ours (testing aid).
        #[arg(long)]
        reinstall: bool,
    },
    /// Set the simulated location
    #[command(allow_negative_numbers = true)]
    Set {
        latitude: f64,
        longitude: f64,
        /// Skip the DDI check/mount step
        #[arg(long)]
        no_mount: bool,
        /// iOS 17+: exit right after setting instead of holding the connection open.
        /// Use this to test whether the location survives the connection closing.
        #[arg(long)]
        exit: bool,
    },
    /// Stop simulating; the phone goes back to its real location
    Clear,
    /// Write this Mac's pairing record for the device to a file (for phase 4 / --host).
    /// The file contains private keys: keep it private.
    ExportPairing {
        #[arg(short, long, default_value = "waypoint.mobiledevicepairing")]
        out: PathBuf,
    },
}

#[tokio::main]
async fn main() {
    let cli = Cli::parse();
    let filter = match cli.verbose {
        0 => "warn",
        1 => "info,waypoint_core=info",
        2 => "info,waypoint_core=debug,idevice=debug",
        _ => "trace",
    };
    tracing_subscriber::fmt()
        .with_env_filter(
            tracing_subscriber::EnvFilter::try_from_default_env()
                .unwrap_or_else(|_| filter.into()),
        )
        .with_writer(std::io::stderr)
        .init();

    if let Err(e) = run(cli).await {
        eprintln!("error: {e:#}");
        std::process::exit(1);
    }
}

fn target(cli: &Cli) -> Target {
    match (&cli.host, &cli.pairing_file) {
        (Some(addr), Some(pf)) => Target::Network {
            addr: *addr,
            pairing_file: pf.clone(),
        },
        _ => Target::Usbmuxd {
            udid: cli.udid.clone(),
        },
    }
}

fn ddi_source(cli: &Cli) -> DdiSource {
    let dir = cli.ddi_dir.clone().unwrap_or_else(|| {
        let home = std::env::var_os("HOME").map(PathBuf::from).unwrap_or_default();
        if cfg!(target_os = "macos") {
            home.join("Library/Caches/waypoint/ddi")
        } else {
            home.join(".cache/waypoint/ddi")
        }
    });
    DdiSource {
        dir,
        allow_download: !cli.offline,
        base_url: ddi::DEFAULT_DDI_BASE_URL.into(),
        xcode_restore_dir: cli
            .xcode_ddi
            .clone()
            .unwrap_or_else(|| ddi::XCODE_DDI_RESTORE_DIR.into()),
    }
}

async fn run(cli: Cli) -> Result<()> {
    match &cli.cmd {
        Cmd::Devices => {
            let devs = device::list().await.context("talking to usbmuxd")?;
            if devs.is_empty() {
                println!("no devices (plug in the iPhone and tap Trust)");
            }
            for (udid, kind) in devs {
                println!("{udid}\t{kind}");
            }
        }
        Cmd::ExportPairing { out } => {
            let bytes = device::export_pairing_file(cli.udid.as_deref()).await?;
            std::fs::write(out, bytes)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(out, std::fs::Permissions::from_mode(0o600))?;
            }
            println!("wrote {} (mode 600)", out.display());
        }
        Cmd::Info => {
            let p = device::provider(&target(&cli)).await?;
            let info = device::probe(&*p).await?;
            print_info(&info);
            let mounted = ddi::is_mounted(&*p, &info).await?;
            println!("DDI mounted:    {mounted}");
            if info.is_modern() {
                if let Ok(ids) = ddi::personalization_ids(&*p).await {
                    println!("Personalize:    {ids}");
                }
                if let Some(c) = ddi::installed_cryptex(&*p).await? {
                    println!("DDI cryptex:    {c}");
                }
            }
        }
        Cmd::Mount { force, reinstall } => {
            let p = device::provider(&target(&cli)).await?;
            let info = device::probe(&*p).await?;
            if *reinstall {
                let t = std::time::Instant::now();
                let removed = ddi::uninstall_cryptex(&*p).await.context("uninstalling DDI cryptex")?;
                println!("old DDI cryptex removed: {removed}");
                mount(&*p, &info, &ddi_source(&cli)).await?;
                println!("reinstall took {:.1}s", t.elapsed().as_secs_f64());
            } else if *force {
                let src = ddi_source(&cli);
                let installed = ddi::install_cryptex(&*p, &src.xcode_restore_dir)
                    .await
                    .context("force-installing DDI cryptex")?;
                println!("DDI cryptex installed: {installed}");
            } else {
                mount(&*p, &info, &ddi_source(&cli)).await?;
            }
        }
        Cmd::Set {
            latitude,
            longitude,
            no_mount,
            exit,
        } => {
            let coord = Coordinate::new(*latitude, *longitude)?;
            let p = device::provider(&target(&cli)).await?;
            let info = device::probe(&*p).await?;
            if !no_mount {
                mount(&*p, &info, &ddi_source(&cli)).await?;
            }
            let session = LocationSession::open(p, &info)
                .await
                .context("opening location service")?;
            session.set(coord).await.context("setting location")?;
            println!("location set to {}, {} ({:?})", coord.lat, coord.lon, session.transport());

            if session.transport() == Transport::Dvt && !exit {
                println!("holding the connection open; press Ctrl-C to stop and restore");
                tokio::select! {
                    _ = tokio::signal::ctrl_c() => {
                        // Best effort: the tunnel may already be gone.
                        match session.clear().await {
                            Ok(()) => println!("\ncleared"),
                            Err(e) => eprintln!("\nclear failed ({e}); location may revert on its own when the connection drops"),
                        }
                    }
                    _ = wait_closed(&session) => {
                        bail!("connection to the device was lost");
                    }
                }
            }
            session.close().await;
        }
        Cmd::Clear => {
            let p = device::provider(&target(&cli)).await?;
            let info = device::probe(&*p).await?;
            let session = LocationSession::open(p, &info)
                .await
                .context("opening location service (is the DDI mounted? run `waypoint mount`)")?;
            session.clear().await?;
            session.close().await;
            println!("cleared");
        }
    }
    Ok(())
}

async fn wait_closed(s: &LocationSession) {
    while !s.is_closed() {
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
    }
}

fn print_info(info: &DeviceInfo) {
    println!("Name:           {}", info.name.as_deref().unwrap_or("?"));
    println!("iOS:            {}", info.product_version);
    println!(
        "Transport:      {}",
        if info.is_modern() { "DVT over CoreDevice tunnel (iOS 17+)" } else { "lockdown simulatelocation (iOS < 17)" }
    );
    println!(
        "Developer Mode: {}",
        match info.developer_mode {
            Some(true) => "on",
            Some(false) => "OFF",
            None => "n/a",
        }
    );
}

async fn mount(
    p: &dyn waypoint_core::device::IdeviceProviderDyn,
    info: &DeviceInfo,
    src: &DdiSource,
) -> Result<()> {
    let outcome = ddi::ensure_mounted(p, info, src, |n, d| {
        if d > 0 {
            eprint!("\ruploading DDI: {:>5.1}%", n as f64 / d as f64 * 100.0);
            let _ = std::io::stderr().flush();
            if n == d {
                eprintln!();
            }
        }
    })
    .await
    .context("mounting Developer Disk Image")?;
    match outcome {
        MountOutcome::AlreadyMounted => tracing::info!("DDI already mounted"),
        MountOutcome::Mounted => println!("DDI mounted"),
    }
    Ok(())
}
