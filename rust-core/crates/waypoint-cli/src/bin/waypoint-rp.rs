//! `waypoint-rp`: RemotePairing (iOS 27) pairing and location test from the Mac.
//!
//!   waypoint-rp pair --host <phone-ip> --pairing-file <lockdown pair record> -o rp.plist
//!   waypoint-rp set  --host <phone-ip> --rp-file rp.plist 48.8584 2.2945
//!
//! `pair` goes through a lockdown session (works from a Mac over Wi-Fi/USB) and makes
//! the phone trust a new RemotePairing identity. `set` then uses only RemotePairing,
//! exactly the path the on-device app needs when lockdown sessions are refused.

use std::net::IpAddr;
use std::path::PathBuf;
use std::time::Instant;

use anyhow::{Context, Result};
use clap::{Parser, Subcommand};
use waypoint_core::{
    device::{self, Target},
    location::{Coordinate, LocationSession},
    rp,
};

#[derive(Parser)]
struct Cli {
    #[arg(long)]
    host: IpAddr,
    #[arg(short, long, action = clap::ArgAction::Count)]
    verbose: u8,
    #[command(subcommand)]
    cmd: Cmd,
}

#[derive(Subcommand)]
enum Cmd {
    Pair {
        #[arg(long)]
        pairing_file: PathBuf,
        #[arg(short, long)]
        out: PathBuf,
    },
    #[command(allow_negative_numbers = true)]
    Set {
        #[arg(long)]
        rp_file: PathBuf,
        latitude: f64,
        longitude: f64,
        /// Seconds to hold before clearing
        #[arg(long, default_value_t = 20)]
        hold: u64,
    },
}

#[tokio::main]
async fn main() -> Result<()> {
    let cli = Cli::parse();
    let filter = match cli.verbose {
        0 => "warn,waypoint_core=info",
        1 => "info",
        _ => "debug",
    };
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::new(filter))
        .with_writer(std::io::stderr)
        .init();

    match cli.cmd {
        Cmd::Pair { pairing_file, out } => {
            let p = device::provider(&Target::Network { addr: cli.host, pairing_file }).await?;
            eprintln!("Pairing. If the iPhone shows a Trust prompt, tap Trust.");
            let rpf = rp::pair_via_lockdown(&*p).await.context("RemotePairing pair")?;
            std::fs::write(&out, rpf.to_bytes())?;
            println!("wrote {}", out.display());
        }
        Cmd::Set { rp_file, latitude, longitude, hold } => {
            let rpf = rp::read_pairing(&rp_file).await?;
            let t0 = Instant::now();
            let s = LocationSession::open_remote_pairing(cli.host, rpf)
                .await
                .context("opening DVT over RemotePairing")?;
            println!("session open in {:.2} s", t0.elapsed().as_secs_f64());
            s.set(Coordinate::new(latitude, longitude)?).await?;
            println!("location set; holding {hold} s");
            tokio::time::sleep(std::time::Duration::from_secs(hold)).await;
            s.clear().await?;
            println!("cleared");
            s.close().await;
        }
    }
    Ok(())
}
