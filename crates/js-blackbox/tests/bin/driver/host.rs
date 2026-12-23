//! What a driver does in its job: write a file with its mode, ask a plain-HTTP route on the
//! loopback, pick free ports and a random token, wait on the system's clock. Each failure says what it was doing. Nothing here needs root: the job is an
//! ordinary user, and every file is the job's own.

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

/// A port no one listens on, on the loopback, picked by the kernel.
pub fn free_port() -> u16 {
    let [port] = free_ports();
    port
}

/// `N` ports no one listens on, on the loopback, picked by the kernel and all different. Each
/// port's listener is kept until the last port is picked, so the kernel cannot give out one
/// number twice. Ports picked one at a time, each listener dropped before the next pick, can
/// repeat, and a server given two equal ports binds the first and fails the second with
/// "Address already in use".
pub fn free_ports<const N: usize>() -> [u16; N] {
    let held: [std::net::TcpListener; N] =
        std::array::from_fn(|_| std::net::TcpListener::bind("127.0.0.1:0").expect("a free port"));
    held.each_ref()
        .map(|listener| listener.local_addr().expect("a free port's address").port())
}

/// Runs `body` with a watch on the system's monotonic clock, probing every
/// [`js_blackbox::PROBE_EVERY`].
pub fn watch<R>(body: impl FnOnce(&mut js_blackbox::Watch<'_>) -> R) -> R {
    let clock = js_system_clock::SystemMonotonic::default();
    let mut pause = std::thread::sleep;
    let mut watch = js_blackbox::Watch::new(&clock, &mut pause, js_blackbox::PROBE_EVERY);
    body(&mut watch)
}

#[cfg(test)]
mod tests {
    use std::collections::BTreeSet;

    /// Asks for 512 ports at once: every port differs from the others, and none is 0. Listeners
    /// held together cannot share a port; 512 ports picked one at a time, each listener dropped
    /// before the next pick, repeat a number in nearly every run on Linux's default port range.
    #[test]
    fn free_ports_are_all_different() {
        let ports: [u16; 512] = super::free_ports();
        let different: BTreeSet<u16> = ports.into_iter().collect();
        assert_eq!(different.len(), ports.len(), "a port repeats: {ports:?}");
        assert!(!different.contains(&0), "port 0 among {ports:?}");
    }
}
