//! What a driver does in its job: write a file with its mode, read what a program wrote to its
//! log since it started, ask a plain-HTTP route on the loopback, pick a random token, wait on the
//! system's clock. Each failure says what it was doing. Nothing here needs root: the job is an
//! ordinary user, and every file is the job's own. No port is picked here: a program under test
//! binds port 0 and says where it listens (`js_blackbox::health_route`), and the server's clients
//! dial relays of the driver's (`server.rs`).

use std::fs;
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::time::Duration;

/// How long one plain-HTTP probe may take to connect, and then to be answered.
const PROBE_LIMIT: Duration = Duration::from_secs(5);

/// Writes `contents` to `path` (making its directory), with `mode`.
pub fn put(path: &Path, contents: impl AsRef<[u8]>, mode: u32) {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).unwrap_or_else(|e| panic!("make {}: {e}", parent.display()));
    }
    fs::write(path, contents).unwrap_or_else(|e| panic!("write {}: {e}", path.display()));
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .unwrap_or_else(|e| panic!("chmod {}: {e}", path.display()));
}

/// Makes the directory `path` (and its parents), with `mode`.
pub fn directory(path: &Path, mode: u32) {
    fs::create_dir_all(path).unwrap_or_else(|e| panic!("make {}: {e}", path.display()));
    fs::set_permissions(path, fs::Permissions::from_mode(mode))
        .unwrap_or_else(|e| panic!("chmod {}: {e}", path.display()));
}

/// `GET path` on `addr` over plain HTTP: the status and the body.
///
/// # Errors
///
/// A line saying why there is no answer (nothing listening, no answer within
/// [`PROBE_LIMIT`], an answer that is not HTTP).
pub fn http_get(addr: SocketAddr, path: &str) -> Result<(u16, String), String> {
    let mut stream = TcpStream::connect_timeout(&addr, PROBE_LIMIT)
        .map_err(|e| format!("GET {addr}{path}: {e}"))?;
    stream
        .set_read_timeout(Some(PROBE_LIMIT))
        .and_then(|()| stream.set_write_timeout(Some(PROBE_LIMIT)))
        .map_err(|e| format!("GET {addr}{path}: {e}"))?;
    write!(
        stream,
        "GET {path} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n"
    )
    .map_err(|e| format!("GET {addr}{path}: {e}"))?;
    let mut answer = String::new();
    stream
        .read_to_string(&mut answer)
        .map_err(|e| format!("GET {addr}{path}: {e}"))?;
    let status = answer
        .split(' ')
        .nth(1)
        .and_then(|s| s.parse::<u16>().ok())
        .ok_or_else(|| format!("GET {addr}{path}: not an HTTP answer: {answer:?}"))?;
    let body = answer
        .split_once("\r\n\r\n")
        .map_or("", |(_, body)| body)
        .trim()
        .to_owned();
    Ok((status, body))
}

/// 32 random bytes from the kernel, in hex: a token of the test's.
pub fn random_hex() -> String {
    let mut bytes = [0u8; 32];
    std::io::Read::read_exact(
        &mut std::fs::File::open("/dev/urandom").expect("open /dev/urandom"),
        &mut bytes,
    )
    .expect("read /dev/urandom");
    hex::encode(bytes)
}

/// The size of the file at `path`, 0 when there is none: where what a program started now writes
/// to its end begins.
pub fn end_of(path: &Path) -> u64 {
    fs::metadata(path).map_or(0, |m| m.len())
}

/// What was written to `path` from byte `from` on ([`end_of`] before the writer started), empty
/// when the file cannot be read.
pub fn written_since(path: &Path, from: u64) -> String {
    let bytes = fs::read(path).unwrap_or_default();
    let from = usize::try_from(from).map_or(bytes.len(), |from| from.min(bytes.len()));
    String::from_utf8_lossy(&bytes[from..]).into_owned()
}

/// Runs `body` with a watch on the system's monotonic clock, probing every
/// [`js_blackbox::PROBE_EVERY`].
pub fn watch<R>(body: impl FnOnce(&mut js_blackbox::Watch<'_>) -> R) -> R {
    let clock = js_system_clock::SystemMonotonic::default();
    let mut pause = std::thread::sleep;
    let mut watch = js_blackbox::Watch::new(&clock, &mut pause, js_blackbox::PROBE_EVERY);
    body(&mut watch)
}
