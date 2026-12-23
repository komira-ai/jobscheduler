//! A relay on the loopback: a port the test binds once (port 0, the kernel's pick) and holds for
//! as long as the relay lives, whose connections are passed on to wherever the test points it.
//!
//! It is how a test keeps the address its clients dial across a restart of the server behind
//! it, without handing the server a port number to bind later: a number picked by binding port
//! 0 and closing the socket again is free until the server binds it, and any other program (a
//! test running beside this one, a connection's source port) can take it in between, which ends
//! the server's start with "Address already in use". Behind a relay the server binds port 0
//! itself at every start, says where it listens, and the test points the relay there
//! ([`Relay::to`]). The relay is also how a test makes the server unreachable ([`Relay::cut`]).
//!
//! Each connection is copied both ways on two threads of its own, and the end of one way is
//! passed on as the end of the other side's writing (a half close). A change of where the relay
//! sends connections, and its drop, end every connection it holds, so the next one goes the new
//! way. A connection the relay has nowhere to send, or whose target refuses it, is accepted and
//! closed at once, as a server that is gone drops it.

use std::io;
use std::net::{Ipv4Addr, Shutdown, SocketAddr, TcpListener, TcpStream};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread::{self, JoinHandle};

/// Where the relay sends connections, and the ones it holds.
#[derive(Default)]
struct Ways {
    /// The target of new connections; none while the relay is cut.
    to: Option<SocketAddr>,
    /// Both ends of every connection passed on, for a change to end them.
    open: Vec<TcpStream>,
    /// The relay was dropped: its accept loop ends at its next connection.
    stopped: bool,
}

/// A relay from a loopback port of its own to a target the test sets and changes.
pub struct Relay {
    addr: SocketAddr,
    ways: Arc<Mutex<Ways>>,
    accepting: Option<JoinHandle<()>>,
}

impl Relay {
    /// Listens on a port of `127.0.0.1` the kernel picks, with no target yet: until
    /// [`Relay::to`], every connection is accepted and closed.
    ///
    /// # Panics
    ///
    /// When no loopback port can be bound.
    #[must_use]
    pub fn start() -> Self {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).expect("the relay's port");
        let addr = listener.local_addr().expect("the relay's address");
        let ways = Arc::new(Mutex::new(Ways::default()));
        let shared = Arc::clone(&ways);
        let accepting = thread::spawn(move || accept(&listener, &shared));
        Self {
            addr,
            ways,
            accepting: Some(accepting),
        }
    }

    /// The relay's own address, the same for as long as it lives.
    #[must_use]
    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    /// Sends every new connection to `to`, and ends the connections it holds. Once this returns
    /// no connection reaches the previous target through the relay.
    pub fn to(&self, to: SocketAddr) {
        self.change(Some(to));
    }

    /// Sends new connections nowhere (each is accepted and closed), and ends the ones it holds:
    /// the target is unreachable.
    pub fn cut(&self) {
        self.change(None);
    }

    fn change(&self, to: Option<SocketAddr>) {
        let mut ways = lock(&self.ways);
        ways.to = to;
        end_all(&mut ways);
    }
}

impl Drop for Relay {
    /// Ends every connection the relay holds, and closes its port once its accept loop has
    /// ended.
    fn drop(&mut self) {
        {
            let mut ways = lock(&self.ways);
            ways.stopped = true;
            end_all(&mut ways);
        }
        // The accept loop looks at `stopped` when its next connection comes: this one.
        let _ = TcpStream::connect(self.addr);
        let _ = self.accepting.take().map(JoinHandle::join);
    }
}

fn lock(ways: &Mutex<Ways>) -> MutexGuard<'_, Ways> {
    ways.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Ends both ways of every connection held.
fn end_all(ways: &mut Ways) {
    for stream in ways.open.drain(..) {
        let _ = stream.shutdown(Shutdown::Both);
    }
}

/// Takes the connections of `listener` until the relay is dropped. The target is read, the
/// connection to it made and the connection kept under one lock, so a change of target never
/// lets a connection through to the target it replaced.
fn accept(listener: &TcpListener, ways: &Mutex<Ways>) {
    for inbound in listener.incoming().flatten() {
        let mut held = lock(ways);
        if held.stopped {
            break;
        }
        // No target, or a target that refuses: the connection is closed as it is dropped.
        let outbound = held.to.and_then(|to| TcpStream::connect(to).ok());
        if let Some(outbound) = outbound {
            // A connection that cannot be split into its two ways is closed the same way.
            let _ = forward(&mut held, inbound, outbound);
        }
    }
}

/// Copies both ways between `inbound` and `outbound`, each on a thread of its own, and keeps
/// both ends in `ways` so that a change ends them.
fn forward(ways: &mut Ways, inbound: TcpStream, outbound: TcpStream) -> io::Result<()> {
    let (inbound_reader, outbound_reader) = (inbound.try_clone()?, outbound.try_clone()?);
    let (inbound_held, outbound_held) = (inbound.try_clone()?, outbound.try_clone()?);
    ways.open.retain(|stream| stream.peer_addr().is_ok());
    ways.open.push(inbound_held);
    ways.open.push(outbound_held);
    thread::spawn(move || pipe(inbound_reader, outbound));
    thread::spawn(move || pipe(outbound_reader, inbound));
    Ok(())
}

/// Copies `from` to `to` until `from` ends, then ends `to`'s writing half.
fn pipe(mut from: TcpStream, mut to: TcpStream) {
    let _ = io::copy(&mut from, &mut to);
    let _ = to.shutdown(Shutdown::Write);
}

#[cfg(test)]
mod tests {
    use std::io::{Read, Write};

    use super::*;

    /// A server on the loopback that answers each connection with `tag`, then sends back what
    /// it reads until the client's writing ends, then closes.
    fn server(tag: &'static str) -> SocketAddr {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).expect("bind");
        let addr = listener.local_addr().expect("address");
        thread::spawn(move || {
            for mut stream in listener.incoming().flatten() {
                thread::spawn(move || {
                    let mut reader = stream.try_clone().expect("clone");
                    let _ = stream.write_all(tag.as_bytes());
                    let _ = io::copy(&mut reader, &mut stream);
                });
            }
        });
        addr
    }

    /// Connects to the relay and reads the server's tag: the connection went through (and the
    /// relay holds it). What it read.
    fn tagged(relay: &Relay) -> (TcpStream, String) {
        let mut stream = TcpStream::connect(relay.addr()).expect("connect");
        let mut tag = [0; 2];
        stream.read_exact(&mut tag).expect("the server's tag");
        (stream, String::from_utf8_lossy(&tag).into_owned())
    }

    /// Whether `stream` was ended: a read finds its end, or the reset of a close.
    fn ended(stream: &mut TcpStream) -> bool {
        matches!(stream.read(&mut [0; 1]), Ok(0) | Err(_))
    }

    /// Catches a relay that loses one way of a connection or does not pass a half close on: the
    /// client's bytes reach the server and the server's come back, and the end of the client's
    /// writing ends the server's answer.
    #[test]
    fn a_connection_goes_through_both_ways_and_its_half_close_too() {
        let relay = Relay::start();
        relay.to(server("a:"));
        let mut stream = TcpStream::connect(relay.addr()).expect("connect");
        stream.write_all(b"ping").expect("write");
        stream.shutdown(Shutdown::Write).expect("half close");
        let mut said = String::new();
        stream.read_to_string(&mut said).expect("read");
        assert_eq!(said, "a:ping");
    }

    /// Catches a change of target that leaves a held connection on the old one, or that sends
    /// new connections to it: the held one ends, the next reaches the new target, at the same
    /// relay address, and the port is the relay's while it lives.
    #[test]
    fn a_new_target_ends_the_held_connections_and_takes_the_new_ones() {
        let relay = Relay::start();
        let addr = relay.addr();
        relay.to(server("a:"));
        let (mut first, tag) = tagged(&relay);
        assert_eq!(tag, "a:");
        relay.to(server("b:"));
        assert!(
            ended(&mut first),
            "the connection to the old target is held"
        );
        let (_second, tag) = tagged(&relay);
        assert_eq!(tag, "b:");
        assert_eq!(relay.addr(), addr);
        assert!(crate::port::is_taken(addr), "the relay's port was free");
    }

    /// Catches a relay with no target, or a cut one, that keeps a connection open (or lets it
    /// through): a new relay and a cut one each end a connection at once, a cut ends the held
    /// ones, and a target set again lets new ones through.
    #[test]
    fn a_relay_with_no_target_ends_connections_until_it_has_one() {
        let relay = Relay::start();
        let mut early = TcpStream::connect(relay.addr()).expect("connect");
        assert!(
            ended(&mut early),
            "a relay with no target held a connection"
        );
        relay.to(server("a:"));
        let (mut held, _) = tagged(&relay);
        relay.cut();
        assert!(ended(&mut held), "a cut relay kept a connection");
        let mut cut = TcpStream::connect(relay.addr()).expect("connect");
        assert!(ended(&mut cut), "a cut relay held a new connection");
        relay.to(server("c:"));
        assert_eq!(tagged(&relay).1, "c:");
    }

    /// Catches a relay that keeps only its last connection, or forgets the ones held beside a
    /// connection that ended: with one connection closed by its client and two still open, a
    /// cut ends both open ones.
    #[test]
    fn a_cut_ends_every_connection_held_at_once() {
        let relay = Relay::start();
        relay.to(server("a:"));
        let (closed, _) = tagged(&relay);
        drop(closed);
        let (mut first, _) = tagged(&relay);
        let (mut second, _) = tagged(&relay);
        relay.cut();
        assert!(ended(&mut first), "a cut kept the first connection");
        assert!(ended(&mut second), "a cut kept the second connection");
    }

    /// Catches a relay that holds a connection its target refused: the connection ends.
    #[test]
    fn a_target_that_refuses_ends_the_connection() {
        let relay = Relay::start();
        relay.to(crate::port::dead_addr());
        let mut stream = TcpStream::connect(relay.addr()).expect("connect");
        assert!(ended(&mut stream), "a refused connection was held");
    }

    /// Catches a drop that leaves the relay's connections open, or hangs: the held connection
    /// ends once the relay is dropped.
    #[test]
    fn a_dropped_relay_ends_its_connections() {
        let relay = Relay::start();
        relay.to(server("a:"));
        let (mut held, _) = tagged(&relay);
        drop(relay);
        assert!(ended(&mut held), "a dropped relay kept a connection");
    }
}
