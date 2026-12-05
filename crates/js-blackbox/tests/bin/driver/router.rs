//! The forwarder in front of the server's agent port, which the agent reaches the server by: it
//! passes each connection on to the server, to a stand-in that answers in the server's place
//! (`stub.rs`), or to nothing. A change of where it goes ends every connection it holds, so the
//! agent's next request is the first to go the new way.

use std::io;
use std::net::{Shutdown, SocketAddr, TcpListener, TcpStream};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread;

/// Where the router sends connections, and the ones it holds.
#[derive(Default)]
struct Ways {
    to: Option<SocketAddr>,
    open: Vec<TcpStream>,
}

/// The router, forwarding from its own loopback port until the driver ends.
pub struct Router {
    /// The port the agent reaches the server by.
    pub addr: SocketAddr,
    ways: Arc<Mutex<Ways>>,
}

impl Router {
    /// Listens on a free loopback port and sends every connection to `to`.
    ///
    /// # Panics
    ///
    /// When no loopback port can be bound.
    pub fn start(to: SocketAddr) -> Router {
        let listener = TcpListener::bind("127.0.0.1:0").expect("the router's port");
        let addr = listener.local_addr().expect("the router's address");
        let ways = Arc::new(Mutex::new(Ways {
            to: Some(to),
            open: Vec::new(),
        }));
        let accepting = Arc::clone(&ways);
        thread::spawn(move || {
            for inbound in listener.incoming() {
                let Ok(inbound) = inbound else { continue };
                let to = lock(&accepting).to;
                // No way: the connection is dropped, as a server that is gone drops it.
                let Some(to) = to else { continue };
                let Ok(outbound) = TcpStream::connect(to) else {
                    continue;
                };
                if let Err(e) = forward(&accepting, inbound, outbound) {
                    eprintln!("driver: the router cannot forward a connection: {e}");
                }
            }
        });
        Router { addr, ways }
    }

    /// Sends every new connection to `to`, and ends the ones it holds.
    pub fn to(&self, to: SocketAddr) {
        self.change(Some(to));
    }

    /// Takes no connection, and ends the ones it holds: the server is unreachable.
    pub fn cut(&self) {
        self.change(None);
    }

    fn change(&self, to: Option<SocketAddr>) {
        let mut ways = lock(&self.ways);
        ways.to = to;
        for stream in ways.open.drain(..) {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }
}

fn lock(ways: &Mutex<Ways>) -> std::sync::MutexGuard<'_, Ways> {
    ways.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Copies both ways between `inbound` and `outbound`, each on a thread of its own, and keeps the
/// two so that a change of way ends them.
fn forward(ways: &Mutex<Ways>, inbound: TcpStream, outbound: TcpStream) -> io::Result<()> {
    let (inbound_reader, outbound_reader) = (inbound.try_clone()?, outbound.try_clone()?);
    {
        let mut ways = lock(ways);
        ways.open.retain(|stream| stream.peer_addr().is_ok());
        ways.open.push(inbound.try_clone()?);
        ways.open.push(outbound.try_clone()?);
    }
    thread::spawn(move || pipe(inbound_reader, outbound));
    thread::spawn(move || pipe(outbound_reader, inbound));
    Ok(())
}

/// Copies `from` to `to` until `from` ends, then ends `to`'s writing half.
fn pipe(mut from: TcpStream, mut to: TcpStream) {
    let _ = io::copy(&mut from, &mut to);
    let _ = to.shutdown(Shutdown::Write);
}
