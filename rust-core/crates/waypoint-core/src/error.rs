use idevice::IdeviceError;

pub type Result<T, E = Error> = std::result::Result<T, E>;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("device error: {0}")]
    Device(#[from] IdeviceError),

    #[error("no device found{0}")]
    NoDevice(String),

    #[error("could not read iOS version from device (got {0:?})")]
    BadVersion(String),

    #[error(
        "Developer Mode is off. On the iPhone: Settings > Privacy & Security > Developer Mode, \
         turn it on and reboot"
    )]
    DeveloperModeOff,

    #[error("Developer Disk Image files missing: {0}")]
    DdiMissing(String),

    #[error("download failed: {0}")]
    Download(String),

    #[error("io error: {0}")]
    Io(#[from] std::io::Error),

    #[error("invalid coordinate: {0}")]
    BadCoordinate(String),

    #[error("location session has shut down")]
    SessionClosed,

    #[error("{0}")]
    Other(String),
}

impl From<std::net::AddrParseError> for Error {
    fn from(e: std::net::AddrParseError) -> Self {
        Error::Other(format!("bad address from device: {e}"))
    }
}
