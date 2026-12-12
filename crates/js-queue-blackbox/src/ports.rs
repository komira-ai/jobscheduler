//! The loopback ports the driver gives the server, chosen together so that no two are the same.
//!
//! A port the kernel picks for a listener that is closed at once is free again, and the next
//! pick may return it: ports picked one after another that way can repeat. The server is
//! refused when two of its addresses are one (`server.agent_listen` must differ from
//! `server.listen`), and two listeners of its own cannot share a port. So the driver takes
//! every port a server needs from one [`Reserved`], whose listeners are all open while the
//! kernel picks, and drops it before it starts the server, which then binds them.

use std::io;
use std::net::{Ipv4Addr, TcpListener};

/// Loopback ports held open by listeners of the driver's own until this is dropped: no two
/// the same, and none of them another listener's while it is held.
#[derive(Debug)]
pub struct Reserved {
    listeners: Vec<TcpListener>,
}

impl Reserved {
    /// `count` ports of `127.0.0.1`, each picked by the kernel while the ports picked before it
    /// are still held.
    ///
    /// # Errors
    ///
    /// The error of the bind that failed.
    pub fn loopback(count: usize) -> io::Result<Self> {
        let listeners = (0..count)
            .map(|_| TcpListener::bind((Ipv4Addr::LOCALHOST, 0)))
            .collect::<io::Result<Vec<_>>>()?;
        Ok(Self { listeners })
    }

    /// The ports, in the order they were picked.
    ///
    /// # Errors
    ///
    /// The error of reading a listener's address.
    pub fn ports(&self) -> io::Result<Vec<u16>> {
        self.listeners
            .iter()
            .map(|listener| listener.local_addr().map(|addr| addr.port()))
            .collect()
    }
}

#[cfg(test)]
mod tests {
    //! The only tests of this crate that open sockets: listeners of `127.0.0.1` on ports the
    //! kernel picks.

    use std::collections::BTreeSet;
    use std::io::ErrorKind;
    use std::net::{Ipv4Addr, TcpListener};

    use super::Reserved;

    /// How many ports the tests reserve: more than the five a server is given.
    const COUNT: usize = 16;

    // One test holds and then lets go, so that no other test of the binary can pick a port in
    // between: the tests run on threads of one process, and this is the only one that binds.
    #[test]
    fn reserved_ports_are_all_different_held_from_other_listeners_and_free_once_dropped() {
        let reserved = Reserved::loopback(COUNT).expect("reserved");
        let ports = reserved.ports().expect("ports");
        assert_eq!(ports.len(), COUNT);
        assert_eq!(ports.iter().collect::<BTreeSet<_>>().len(), COUNT);
        for port in &ports {
            let refused = TcpListener::bind((Ipv4Addr::LOCALHOST, *port)).expect_err("held");
            assert_eq!(refused.kind(), ErrorKind::AddrInUse, "port {port}");
        }
        drop(reserved);
        for port in &ports {
            TcpListener::bind((Ipv4Addr::LOCALHOST, *port)).expect("free once dropped");
        }
    }

    #[test]
    fn reserving_no_ports_gives_none() {
        let reserved = Reserved::loopback(0).expect("reserved");
        assert_eq!(reserved.ports().expect("ports"), Vec::<u16>::new());
    }
}
