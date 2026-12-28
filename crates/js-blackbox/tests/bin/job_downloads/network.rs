//! The network a job's download goes to, in the guest, which has none: a second network namespace
//! joined to the guest's own by a veth pair, with an address each for the store and the two
//! download hosts. The agent's firewall refuses a job every address of the guest itself, so what a
//! job may reach is on another side of the guest's forwarding, as a farm host's endpoints are.
//!
//! The addresses are of TEST-NET-1 (RFC 5737); each port is one the kernel picked.

use std::collections::BTreeMap;
use std::fs::File;
use std::io::{Read as _, Write as _};
use std::net::{Ipv4Addr, SocketAddr, TcpListener, TcpStream};
use std::sync::Arc;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

use nix::sched::{CloneFlags, setns};

use crate::system::run;

/// The second namespace's name.
pub const NAMESPACE: &str = "blackbox-hosts";

/// The guest's end of the pair, and its address with the network's length.
const NEAR: (&str, &str) = ("bb-near", "192.0.2.1/24");

/// The other end.
const FAR: &str = "bb-far";

/// The store's address.
pub const STORE: Ipv4Addr = Ipv4Addr::new(192, 0, 2, 10);

/// The address of the download host the allow-list admits first.
pub const ADMITTED: Ipv4Addr = Ipv4Addr::new(192, 0, 2, 20);

/// The address of the download host the allow-list never admits.
pub const UNLISTED: Ipv4Addr = Ipv4Addr::new(192, 0, 2, 30);

/// How long a host waits for a request's bytes on a connection it took.
const REQUEST_WITHIN: Duration = Duration::from_secs(30);

/// Makes the namespace and its addresses.
///
/// # Errors
///
/// A line naming the command that failed.
pub fn make() -> Result<(), String> {
    let ip = |line: &str| run("ip", &line.split(' ').collect::<Vec<_>>()).map(|_| ());
    let (near, address) = NEAR;
    ip(&format!("netns add {NAMESPACE}"))?;
    ip(&format!(
        "link add {near} type veth peer name {FAR} netns {NAMESPACE}"
    ))?;
    ip(&format!("addr add {address} dev {near}"))?;
    ip(&format!("link set {near} up"))?;
    for host in [STORE, ADMITTED, UNLISTED] {
        ip(&format!("-n {NAMESPACE} addr add {host}/24 dev {FAR}"))?;
    }
    ip(&format!("-n {NAMESPACE} link set lo up"))?;
    ip(&format!("-n {NAMESPACE} link set {FAR} up"))
}

/// A listener on a port of `address` the kernel picks, in the namespace: a socket stays in the
/// namespace it was made in, so a thread enters it, binds, and ends.
fn listen(address: Ipv4Addr) -> Result<TcpListener, String> {
    let bind = move || {
        let path = format!("/run/netns/{NAMESPACE}");
        let namespace = File::open(&path).map_err(|e| format!("open {path}: {e}"))?;
        setns(&namespace, CloneFlags::CLONE_NEWNET).map_err(|e| format!("enter {path}: {e}"))?;
        TcpListener::bind((address, 0)).map_err(|e| format!("bind {address}: {e}"))
    };
    std::thread::spawn(bind)
        .join()
        .map_err(|_| format!("the thread that binds {address} panicked"))?
}

/// A download host: plain HTTP, serving its files to every `GET`, until the driver ends.
pub struct DownloadHost {
    /// Where it listens.
    pub at: SocketAddr,
    taken: Arc<AtomicU64>,
}

impl DownloadHost {
    /// Starts a host at `address` that serves `files`, each at its path.
    ///
    /// # Errors
    ///
    /// A line, when the address cannot be bound in the namespace.
    pub fn start(
        address: Ipv4Addr,
        files: BTreeMap<&'static str, &'static [u8]>,
    ) -> Result<DownloadHost, String> {
        let listener = listen(address)?;
        let at = listener
            .local_addr()
            .map_err(|e| format!("the address of {address}: {e}"))?;
        let taken = Arc::new(AtomicU64::new(0));
        let count = Arc::clone(&taken);
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                count.fetch_add(1, Ordering::SeqCst);
                if let Err(why) = serve(stream, &files) {
                    println!("the download host {at}: {why}");
                }
            }
        });
        Ok(DownloadHost { at, taken })
    }

    /// The URL of the file at `path`.
    pub fn url(&self, path: &str) -> String {
        format!("http://{}{path}", self.at)
    }

    /// The connections it has taken.
    pub fn taken(&self) -> u64 {
        self.taken.load(Ordering::SeqCst)
    }
}

/// Answers the one request of `stream`.
fn serve(mut stream: TcpStream, files: &BTreeMap<&str, &[u8]>) -> std::io::Result<()> {
    stream.set_read_timeout(Some(REQUEST_WITHIN))?;
    let mut request = Vec::new();
    let mut part = [0u8; 1024];
    while !request.windows(4).any(|end| end == b"\r\n\r\n") {
        match stream.read(&mut part)? {
            0 => return Ok(()),
            n => request.extend_from_slice(&part[..n]),
        }
    }
    let request = String::from_utf8_lossy(&request).into_owned();
    let path = request.split(' ').nth(1).unwrap_or_default();
    let (status, body) = match files.get(path) {
        Some(body) => ("200 OK", *body),
        None => ("404 Not Found", &b""[..]),
    };
    write!(
        stream,
        "HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    )?;
    stream.write_all(body)
}
