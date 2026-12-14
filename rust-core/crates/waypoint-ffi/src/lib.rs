//! C ABI for the iOS app. Header: `include/waypoint.h` (hand-written, keep in sync).
//!
//! Threading model: one process-wide multi-thread Tokio runtime owned by this library.
//! Every exported function is *blocking*: it `block_on`s the runtime and returns when
//! the device answered. Swift must call them off the main thread (the Swift wrapper
//! uses a serial dispatch queue). That keeps the C surface free of callbacks and
//! futures, which are the painful part of async FFI, at the cost of one parked thread
//! per in-flight call, which for an app with one session is nothing.
//!
//! Errors: functions return `WP_OK` (0) or a negative code, and if `err_out` is not
//! null they store a heap C string with the message there. Free it with
//! `wp_string_free`. Panics are caught at the boundary and reported as `WP_ERR_PANIC`;
//! unwinding into Swift would be undefined behaviour.

pub mod loopback;

use std::ffi::{CStr, CString, c_char};
use std::io::Write;
use std::net::IpAddr;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::sync::{Mutex, OnceLock};
use std::time::Duration;

use tokio::runtime::Runtime;
use waypoint_core::{
    Error,
    ddi::{self, DdiSource, MountOutcome},
    device::{self, Target},
    location::{Coordinate, LocationSession},
};

pub const WP_OK: i32 = 0;
pub const WP_ERR: i32 = -1;
pub const WP_ERR_ARG: i32 = -2;
pub const WP_ERR_PANIC: i32 = -3;
pub const WP_ERR_CLOSED: i32 = -4;
pub const WP_ERR_DEV_MODE_OFF: i32 = -5;
pub const WP_ERR_DDI_MISSING: i32 = -6;
pub const WP_ERR_TIMEOUT: i32 = -7;

/// Matches Swift's `Coordinate` and C's `WpCoordinate`: two doubles, no padding.
#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct WpCoordinate {
    pub latitude: f64,
    pub longitude: f64,
}

/// Opaque to C. A `Mutex<Option<..>>` so `close` can take the session out while other
/// threads that still hold the pointer get `WP_ERR_CLOSED` instead of a use-after-free.
pub struct WpSession {
    inner: Mutex<Option<LocationSession>>,
}

/// Connecting to an address nothing answers on (VPN off, wrong VPN on) would otherwise
/// hang on the OS TCP timeout, which on iOS is over a minute. These bound each call.
const CONNECT_TIMEOUT: Duration = Duration::from_secs(15);
/// Mounting uploads ~17 MB over the userspace tunnel and asks Apple's TSS server.
/// RemotePairing connects may include a one-off port scan (see `rp::find_port`).
const RP_CONNECT_TIMEOUT: Duration = Duration::from_secs(120);
const DDI_TIMEOUT: Duration = Duration::from_secs(180);

/// Stack for the thread that drives each call. idevice's connection futures are big
/// (TLS, XPC, the userspace TCP stack), and polling them needs more stack than an
/// iOS dispatch worker thread has (512 KB): `wp_rp_probe` overflowed it and the app
/// died with EXC_BAD_ACCESS in the stack guard page. 16 MB is generous and only
/// reserved address space until touched.
const CALL_STACK: usize = 16 * 1024 * 1024;

/// Run `make()`'s future to completion on a fresh big-stack thread, bounded by `limit`.
/// The future is created on that thread, so it need not be `Send`.
fn timed<T: Send, F, Fut>(limit: Duration, what: &str, make: F) -> Result<T, (i32, String)>
where
    F: FnOnce() -> Fut + Send,
    Fut: std::future::Future<Output = Result<T, Error>>,
{
    let res = std::thread::scope(|scope| {
        std::thread::Builder::new()
            .name("waypoint-call".into())
            .stack_size(CALL_STACK)
            .spawn_scoped(scope, move || {
                rt().block_on(async { tokio::time::timeout(limit, Box::pin(make())).await })
            })
            .map(|h| h.join())
    });
    match res {
        Ok(Ok(Ok(r))) => r.map_err(core_err),
        Ok(Ok(Err(_))) => Err((
            WP_ERR_TIMEOUT,
            format!("{what} timed out after {} s (is the loopback VPN connected?)", limit.as_secs()),
        )),
        Ok(Err(_)) => Err((WP_ERR_PANIC, format!("{what}: worker thread panicked"))),
        Err(e) => Err((WP_ERR, format!("{what}: could not start worker thread: {e}"))),
    }
}

fn rt() -> &'static Runtime {
    static RT: OnceLock<Runtime> = OnceLock::new();
    RT.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("waypoint-rt")
            .thread_stack_size(8 * 1024 * 1024)
            .enable_all()
            .build()
            .expect("tokio runtime")
    })
}

// ---------------------------------------------------------------------------------
// helpers

unsafe fn cstr<'a>(p: *const c_char) -> Option<&'a str> {
    if p.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(p) }.to_str().ok()
}

fn put_err(err_out: *mut *mut c_char, msg: impl AsRef<str>) {
    if err_out.is_null() {
        return;
    }
    let s = CString::new(msg.as_ref().replace('\0', " ")).unwrap_or_default();
    unsafe { *err_out = s.into_raw() };
}

fn code_for(e: &Error) -> i32 {
    match e {
        Error::DeveloperModeOff => WP_ERR_DEV_MODE_OFF,
        Error::DdiMissing(_) => WP_ERR_DDI_MISSING,
        Error::SessionClosed => WP_ERR_CLOSED,
        _ => WP_ERR,
    }
}

/// Run `f`, map `Err` to a code + message, and turn a panic into `WP_ERR_PANIC`.
fn guard(err_out: *mut *mut c_char, f: impl FnOnce() -> Result<i32, (i32, String)>) -> i32 {
    match catch_unwind(AssertUnwindSafe(f)) {
        Ok(Ok(code)) => code,
        Ok(Err((code, msg))) => {
            put_err(err_out, msg);
            code
        }
        Err(p) => {
            let msg = p
                .downcast_ref::<&str>()
                .map(|s| s.to_string())
                .or_else(|| p.downcast_ref::<String>().cloned())
                .unwrap_or_else(|| "unknown panic".into());
            put_err(err_out, format!("internal error (panic): {msg}"));
            WP_ERR_PANIC
        }
    }
}

fn core_err(e: Error) -> (i32, String) {
    (code_for(&e), e.to_string())
}

fn arg_err(what: &str) -> (i32, String) {
    (WP_ERR_ARG, format!("invalid argument: {what}"))
}

unsafe fn target(host: *const c_char, pairing: *const c_char) -> Result<Target, (i32, String)> {
    let host = unsafe { cstr(host) }.ok_or_else(|| arg_err("host"))?;
    let addr: IpAddr = host.parse().map_err(|_| arg_err("host is not an IP address"))?;
    let pairing = unsafe { cstr(pairing) }.ok_or_else(|| arg_err("pairing file path"))?;
    Ok(Target::Network { addr, pairing_file: PathBuf::from(pairing) })
}

// ---------------------------------------------------------------------------------
// logging

/// level: 1 error, 2 warn, 3 info, 4 debug, 5 trace.
pub type WpLogCallback = extern "C" fn(level: i32, message: *const c_char);

struct CallbackWriter {
    cb: WpLogCallback,
    buf: Vec<u8>,
}

impl Write for CallbackWriter {
    fn write(&mut self, b: &[u8]) -> std::io::Result<usize> {
        self.buf.extend_from_slice(b);
        Ok(b.len())
    }
    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

impl Drop for CallbackWriter {
    // tracing-subscriber's fmt layer asks for a fresh writer per event, so drop
    // == one complete log line.
    fn drop(&mut self) {
        let line = String::from_utf8_lossy(&self.buf);
        let line = line.trim_end();
        if line.is_empty() {
            return;
        }
        let level = if line.contains("ERROR") {
            1
        } else if line.contains(" WARN") {
            2
        } else if line.contains(" INFO") {
            3
        } else if line.contains("DEBUG") {
            4
        } else {
            5
        };
        if let Ok(c) = CString::new(line.replace('\0', " ")) {
            (self.cb)(level, c.as_ptr());
        }
    }
}

/// Route the core's `tracing` output to `cb`. `max_level` 1..=5 as above. Call once,
/// early; later calls are ignored. Returns WP_OK or WP_ERR if already installed.
#[unsafe(no_mangle)]
pub extern "C" fn wp_set_log_callback(cb: WpLogCallback, max_level: i32) -> i32 {
    use tracing_subscriber::filter::LevelFilter;
    let lvl = match max_level {
        ..=1 => LevelFilter::ERROR,
        2 => LevelFilter::WARN,
        3 => LevelFilter::INFO,
        4 => LevelFilter::DEBUG,
        _ => LevelFilter::TRACE,
    };
    let res = tracing_subscriber::fmt()
        .with_max_level(lvl)
        .with_ansi(false)
        .without_time() // os_log stamps it
        .with_writer(move || CallbackWriter { cb, buf: Vec::with_capacity(256) })
        .try_init();
    if res.is_ok() { WP_OK } else { WP_ERR }
}

// ---------------------------------------------------------------------------------
// one-shot device calls

/// Probe the device. On success `*json_out` gets a JSON object:
/// `{"name":..,"version":"27.2.1","developer_mode":true|false|null,"ddi_mounted":bool}`.
/// Free it with `wp_string_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_probe(
    host: *const c_char,
    pairing_file: *const c_char,
    json_out: *mut *mut c_char,
    err_out: *mut *mut c_char,
) -> i32 {
    guard(err_out, || {
        if json_out.is_null() {
            return Err(arg_err("json_out"));
        }
        let t = unsafe { target(host, pairing_file)? };
        let json = timed(CONNECT_TIMEOUT, "probe", move || async move {
            let p = device::provider(&t).await?;
            let info = device::probe(&*p).await?;
            let mounted = ddi::is_mounted(&*p, &info).await.unwrap_or(false);
            Ok::<_, Error>(format!(
                "{{\"name\":{},\"version\":{},\"developer_mode\":{},\"ddi_mounted\":{}}}",
                json_str(info.name.as_deref()),
                json_str(Some(&info.product_version)),
                info.developer_mode.map_or("null".to_string(), |b| b.to_string()),
                mounted
            ))
        });
        let json = json?;
        unsafe { *json_out = CString::new(json).unwrap_or_default().into_raw() };
        Ok(WP_OK)
    })
}

fn json_str(s: Option<&str>) -> String {
    match s {
        None => "null".into(),
        Some(s) => {
            let mut o = String::with_capacity(s.len() + 2);
            o.push('"');
            for ch in s.chars() {
                match ch {
                    '"' => o.push_str("\\\""),
                    '\\' => o.push_str("\\\\"),
                    c if (c as u32) < 0x20 => o.push_str(&format!("\\u{:04x}", c as u32)),
                    c => o.push(c),
                }
            }
            o.push('"');
            o
        }
    }
}

/// Make sure the Developer Disk Image is mounted. `ddi_dir` must contain Xcode's
/// unpacked `Restore` directory contents (BuildManifest.plist + the Cryptex1 files)
/// for iOS 27-style cryptex DDIs, or the personalized image files
/// (Image.dmg, Image.dmg.trustcache, BuildManifest.plist) under
/// `PersonalizedImages/Xcode_iOS_DDI_Personalized/` for older ones. May be null if you
/// only want to check. Returns 0 already mounted, 1 mounted now, or a negative code.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_ensure_ddi(
    host: *const c_char,
    pairing_file: *const c_char,
    ddi_dir: *const c_char,
    err_out: *mut *mut c_char,
) -> i32 {
    guard(err_out, || {
        let t = unsafe { target(host, pairing_file)? };
        let dir = unsafe { cstr(ddi_dir) }.map(PathBuf::from);
        timed(DDI_TIMEOUT, "DDI mount", move || async move {
            let p = device::provider(&t).await?;
            let info = device::probe(&*p).await?;
            let Some(dir) = dir else {
                return Ok(if ddi::is_mounted(&*p, &info).await? { 0 } else { WP_ERR_DDI_MISSING });
            };
            let src = DdiSource {
                xcode_restore_dir: dir.clone(),
                dir,
                allow_download: false,
                base_url: ddi::DEFAULT_DDI_BASE_URL.into(),
            };
            Ok(match ddi::ensure_mounted(&*p, &info, &src, |_, _| {}).await? {
                MountOutcome::AlreadyMounted => 0,
                MountOutcome::Mounted => 1,
            })
        })
    })
}

// ---------------------------------------------------------------------------------
// location session

/// Connect (lockdown → CoreDeviceProxy → RSD → DVT) and open a location session. The
/// session holds the connection open; the simulated location lasts only while it is
/// open. Returns null on failure (message in `err_out`, code in `code_out` if not null).
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_session_open(
    host: *const c_char,
    pairing_file: *const c_char,
    code_out: *mut i32,
    err_out: *mut *mut c_char,
) -> *mut WpSession {
    let mut out: *mut WpSession = std::ptr::null_mut();
    let code = guard(err_out, || {
        let t = unsafe { target(host, pairing_file)? };
        let session = timed(CONNECT_TIMEOUT, "connecting", move || async move {
            let p = device::provider(&t).await?;
            let info = device::probe(&*p).await?;
            if info.developer_mode == Some(false) {
                return Err(Error::DeveloperModeOff);
            }
            LocationSession::open(p, &info).await
        })?;
        out = Box::into_raw(Box::new(WpSession { inner: Mutex::new(Some(session)) }));
        Ok(WP_OK)
    });
    if !code_out.is_null() {
        unsafe { *code_out = code };
    }
    out
}

fn with_session(
    s: *const WpSession,
    f: impl FnOnce(&LocationSession) -> Result<(), Error>,
) -> Result<i32, (i32, String)> {
    if s.is_null() {
        return Err(arg_err("session is null"));
    }
    let s = unsafe { &*s };
    let guard = s.inner.lock().unwrap_or_else(|e| e.into_inner());
    let sess = guard.as_ref().ok_or((WP_ERR_CLOSED, "session is closed".to_string()))?;
    if sess.is_closed() {
        return Err((WP_ERR_CLOSED, "connection to the device was lost".into()));
    }
    f(sess).map_err(core_err)?;
    Ok(WP_OK)
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_session_set(
    session: *const WpSession,
    coordinate: WpCoordinate,
    err_out: *mut *mut c_char,
) -> i32 {
    guard(err_out, || {
        let c = Coordinate::new(coordinate.latitude, coordinate.longitude).map_err(core_err)?;
        with_session(session, |s| {
            rt().block_on(async {
                tokio::time::timeout(CONNECT_TIMEOUT, s.set(c)).await.unwrap_or(Err(Error::SessionClosed))
            })
        })
    })
}

/// Stop simulating (the phone returns to its real location). The session stays open.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_session_clear(
    session: *const WpSession,
    err_out: *mut *mut c_char,
) -> i32 {
    guard(err_out, || {
        with_session(session, |s| {
            rt().block_on(async {
                tokio::time::timeout(CONNECT_TIMEOUT, s.clear()).await.unwrap_or(Err(Error::SessionClosed))
            })
        })
    })
}

/// True once the connection has died (keepalive failed, VPN dropped, phone locked too
/// long). Cheap; poll it. A null or closed session counts as closed.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_session_is_closed(session: *const WpSession) -> bool {
    if session.is_null() {
        return true;
    }
    let s = unsafe { &*session };
    let g = s.inner.lock().unwrap_or_else(|e| e.into_inner());
    g.as_ref().is_none_or(|s| s.is_closed())
}

/// Drop the connection and free the session. Does NOT clear first: on iOS 17+ the
/// phone reverts to its real location by itself within seconds once it is gone.
/// The pointer is invalid afterwards.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_session_free(session: *mut WpSession) {
    if session.is_null() {
        return;
    }
    let b = unsafe { Box::from_raw(session) };
    let taken = b.inner.lock().unwrap_or_else(|e| e.into_inner()).take();
    if let Some(s) = taken {
        let _ = catch_unwind(AssertUnwindSafe(|| rt().block_on(s.close())));
    }
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_string_free(s: *mut c_char) {
    if !s.is_null() {
        drop(unsafe { CString::from_raw(s) });
    }
}

/// Library version, static string, do not free.
#[unsafe(no_mangle)]
pub extern "C" fn wp_version() -> *const c_char {
    concat!(env!("CARGO_PKG_VERSION"), "\0").as_ptr().cast()
}

// ---------------------------------------------------------------------------------
// RemotePairing (iOS 27 on-device). `rp_file` is the RemotePairing identity made on
// the Mac with `waypoint-rp pair`. These don't touch lockdown at all, because iOS 27
// refuses lockdown sessions that come in through the loopback VPN.

unsafe fn rp_args(
    host: *const c_char,
    rp_file: *const c_char,
) -> Result<(IpAddr, PathBuf), (i32, String)> {
    let host = unsafe { cstr(host) }.ok_or_else(|| arg_err("host"))?;
    let addr: IpAddr = host.parse().map_err(|_| arg_err("host is not an IP address"))?;
    let p = unsafe { cstr(rp_file) }.ok_or_else(|| arg_err("rp pairing file path"))?;
    Ok((addr, PathBuf::from(p)))
}

/// `*json_out` = `{"version":"27.2.1","ddi":"com.apple.MobileAsset.DDI 27.2.52.0"|null}`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_rp_probe(
    host: *const c_char,
    rp_file: *const c_char,
    json_out: *mut *mut c_char,
    err_out: *mut *mut c_char,
) -> i32 {
    guard(err_out, || {
        if json_out.is_null() {
            return Err(arg_err("json_out"));
        }
        let (addr, path) = unsafe { rp_args(host, rp_file)? };
        let json = timed(RP_CONNECT_TIMEOUT, "RemotePairing probe", move || async move {
            let mut rpf = waypoint_core::rp::read_pairing(&path).await?;
            let mut t = waypoint_core::rp::open_tunnel(addr, &mut rpf).await?;
            let (v, ddi) = waypoint_core::rp::status(&mut t).await?;
            Ok(format!(
                "{{\"version\":{},\"ddi\":{}}}",
                json_str(v.as_deref()),
                json_str(ddi.as_deref())
            ))
        })?;
        unsafe { *json_out = CString::new(json).unwrap_or_default().into_raw() };
        Ok(WP_OK)
    })
}

/// 0 already mounted, 1 mounted now, negative on error. `ddi_dir` = Restore dir contents.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_rp_ensure_ddi(
    host: *const c_char,
    rp_file: *const c_char,
    ddi_dir: *const c_char,
    err_out: *mut *mut c_char,
) -> i32 {
    guard(err_out, || {
        let (addr, path) = unsafe { rp_args(host, rp_file)? };
        let dir = unsafe { cstr(ddi_dir) }.map(PathBuf::from);
        timed(DDI_TIMEOUT, "DDI mount", move || async move {
            let mut rpf = waypoint_core::rp::read_pairing(&path).await?;
            let mut t = waypoint_core::rp::open_tunnel(addr, &mut rpf).await?;
            if waypoint_core::rp::status(&mut t).await?.1.is_some() {
                return Ok(0);
            }
            let Some(dir) = dir else { return Ok(WP_ERR_DDI_MISSING) };
            let installed = waypoint_core::rp::install_ddi(&mut t, &dir).await?;
            tracing::info!("installed DDI {installed}");
            Ok(1)
        })
    })
}

#[unsafe(no_mangle)]
pub unsafe extern "C" fn wp_rp_session_open(
    host: *const c_char,
    rp_file: *const c_char,
    code_out: *mut i32,
    err_out: *mut *mut c_char,
) -> *mut WpSession {
    let mut out: *mut WpSession = std::ptr::null_mut();
    let code = guard(err_out, || {
        let (addr, path) = unsafe { rp_args(host, rp_file)? };
        let session = timed(RP_CONNECT_TIMEOUT, "connecting", move || async move {
            let rpf = waypoint_core::rp::read_pairing(&path).await?;
            LocationSession::open_remote_pairing(addr, rpf).await
        })?;
        out = Box::into_raw(Box::new(WpSession { inner: Mutex::new(Some(session)) }));
        Ok(WP_OK)
    });
    if !code_out.is_null() {
        unsafe { *code_out = code };
    }
    out
}

/// Remembered RemotePairing port (0 = unknown). The app stores it across launches,
/// because since iOS 26 the port is picked by the phone at boot and finding it
/// takes a port scan.
#[unsafe(no_mangle)]
pub extern "C" fn wp_rp_get_port() -> u16 {
    waypoint_core::rp::known_port()
}

#[unsafe(no_mangle)]
pub extern "C" fn wp_rp_set_port(port: u16) {
    waypoint_core::rp::set_port_hint(port)
}
