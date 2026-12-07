//! The address of a virtio socket, shared by the two ends a macOS guest has: the client that
//! reaches the host ([`crate::probe_host`]) and the listener the host reaches
//! ([`crate::shutdown`]), and the dial a Linux guest makes to the host ([`connect_host`]).
//!
//! The two systems lay `struct sockaddr_vm` out differently: macOS starts it with a length
//! byte ([`sockaddr_vm_macos`]), Linux with the family as a 16-bit integer
//! ([`sockaddr_vm_linux`]). [`sockaddr_vm`] is the one of the system the code runs on.

/// The address family of virtio sockets. UNCERTAIN: this is the value `<sys/vsock.h>` of
/// the macOS SDK gives `AF_VSOCK` (as on Linux). Whether a macOS guest's kernel serves the
/// family to a process at all is what a run in a guest answers; a `socket` call that
/// fails is reported as such, not guessed around.
pub const AF_VSOCK: i32 = 40;
/// The host's context id.
pub const HOST_CID: u32 = 2;
/// "Any context": the address a listener binds, so that it accepts whoever connects.
pub const CID_ANY: u32 = u32::MAX;
/// The size of `struct sockaddr_vm`.
pub const SOCKADDR_VM_LEN: usize = 16;

/// The bytes of a `struct sockaddr_vm` for `cid` and `port` on the system this is built
/// for: [`sockaddr_vm_linux`] on Linux, [`sockaddr_vm_macos`] elsewhere.
#[must_use]
#[cfg(target_os = "linux")]
pub fn sockaddr_vm(cid: u32, port: u32) -> [u8; SOCKADDR_VM_LEN] {
    sockaddr_vm_linux(cid, port)
}

/// The bytes of a `struct sockaddr_vm` for `cid` and `port` on the system this is built
/// for: [`sockaddr_vm_linux`] on Linux, [`sockaddr_vm_macos`] elsewhere.
#[must_use]
#[cfg(not(target_os = "linux"))]
pub fn sockaddr_vm(cid: u32, port: u32) -> [u8; SOCKADDR_VM_LEN] {
    sockaddr_vm_macos(cid, port)
}

/// The bytes of a macOS `struct sockaddr_vm` for `cid` and `port`. UNCERTAIN: the layout is
/// the macOS SDK's as read from `<sys/vsock.h>`: a length byte, the family byte, two reserved
/// bytes, then the port and the context id as native (little-endian on Apple silicon)
/// 32-bit integers.
#[must_use]
pub fn sockaddr_vm_macos(cid: u32, port: u32) -> [u8; SOCKADDR_VM_LEN] {
    let mut addr = [0u8; SOCKADDR_VM_LEN];
    addr[0] = SOCKADDR_VM_LEN as u8;
    addr[1] = AF_VSOCK as u8;
    addr[4..8].copy_from_slice(&port.to_le_bytes());
    addr[8..12].copy_from_slice(&cid.to_le_bytes());
    addr
}

/// The bytes of a Linux `struct sockaddr_vm` for `cid` and `port` (`<linux/vm_sockets.h>`):
/// `svm_family` as a native-endian 16-bit integer, `svm_reserved1` (two zero bytes),
/// `svm_port` and `svm_cid` as native-endian 32-bit integers, and four zero bytes of
/// `svm_zero`.
#[must_use]
pub fn sockaddr_vm_linux(cid: u32, port: u32) -> [u8; SOCKADDR_VM_LEN] {
    let mut addr = [0u8; SOCKADDR_VM_LEN];
    addr[0..2].copy_from_slice(&(AF_VSOCK as u16).to_ne_bytes());
    addr[4..8].copy_from_slice(&port.to_ne_bytes());
    addr[8..12].copy_from_slice(&cid.to_ne_bytes());
    addr
}

/// Connects to `port` of the host ([`HOST_CID`]) over `AF_VSOCK`, as a Linux guest does.
///
/// The connected socket is returned as a [`UnixStream`](std::os::unix::net::UnixStream):
/// that type only wraps a socket descriptor, and its reads, writes, timeouts, duplication
/// and shutdown are the system calls any stream socket takes, so the agent's
/// [`Stream`](crate::server::Stream) needs no second implementation for this family.
///
/// # Errors
/// The socket could not be made (the kernel has no virtio sockets), or the connection
/// failed (the host is not listening yet).
#[cfg(target_os = "linux")]
pub fn connect_host(port: u32) -> std::io::Result<std::os::unix::net::UnixStream> {
    dial(AF_VSOCK, &sockaddr_vm_linux(HOST_CID, port))
}

/// Makes a stream socket of address family `family` and connects it to `addr`, the bytes
/// of that family's `struct sockaddr`. The descriptor is closed again when the connection
/// fails.
///
/// # Errors
/// The socket could not be made (the kernel does not know the family), or the connection
/// failed.
#[cfg(target_os = "linux")]
fn dial(family: i32, addr: &[u8]) -> std::io::Result<std::os::unix::net::UnixStream> {
    use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};

    // SAFETY: `socket` takes three integers and returns a new descriptor or -1.
    let raw = unsafe { libc::socket(family, libc::SOCK_STREAM | libc::SOCK_CLOEXEC, 0) };
    if raw < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: `raw` is a descriptor `socket` just returned and nothing else owns.
    let fd = unsafe { OwnedFd::from_raw_fd(raw) };
    // SAFETY: `addr` is a readable buffer and its own length is passed; `fd` is the socket
    // made above.
    let rc = unsafe {
        libc::connect(
            fd.as_raw_fd(),
            addr.as_ptr().cast(),
            addr.len() as libc::socklen_t,
        )
    };
    if rc != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(std::os::unix::net::UnixStream::from(fd))
}

/// Sets the receive and send timeouts of the socket `fd`, so that a peer that stops
/// answering cannot hold a read or a write for good.
///
/// # Errors
/// The `errno` of the failed `setsockopt`.
pub fn set_io_timeout(fd: std::os::fd::RawFd, timeout: std::time::Duration) -> Result<(), i32> {
    let tv = libc::timeval {
        tv_sec: libc::time_t::try_from(timeout.as_secs()).unwrap_or(libc::time_t::MAX),
        // Under a million, so it fits the 32-bit type of macOS as well as the 64-bit one of Linux.
        tv_usec: timeout.subsec_micros() as libc::suseconds_t,
    };
    for option in [libc::SO_RCVTIMEO, libc::SO_SNDTIMEO] {
        // SAFETY: `tv` is a `timeval` and its size is passed; `fd` is the caller's socket.
        let rc = unsafe {
            libc::setsockopt(
                fd,
                libc::SOL_SOCKET,
                option,
                std::ptr::from_ref(&tv).cast(),
                std::mem::size_of::<libc::timeval>() as libc::socklen_t,
            )
        };
        if rc != 0 {
            return Err(std::io::Error::last_os_error().raw_os_error().unwrap_or(0));
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Read;
    use std::os::fd::AsRawFd;
    use std::os::unix::net::UnixStream;
    use std::time::Duration;

    /// Catches a timeout that is not applied (a silent peer would hold the listener for
    /// good) and a descriptor that is not a socket being reported as success.
    #[test]
    fn a_silent_peer_times_out_and_a_bad_descriptor_is_an_error() {
        let (mut a, _b) = UnixStream::pair().expect("pair");
        set_io_timeout(a.as_raw_fd(), Duration::from_millis(50)).expect("set");
        let e = a.read(&mut [0u8; 1]).expect_err("times out");
        assert_eq!(e.kind(), std::io::ErrorKind::WouldBlock);
        assert_eq!(set_io_timeout(-1, Duration::from_secs(1)), Err(libc::EBADF));
    }

    /// Catches an address with the port and the context id swapped, or a wrong length or
    /// family byte: the client and the listener build the same bytes, so a swap would
    /// still look consistent end to end and fail only in a guest.
    #[test]
    fn the_macos_address_has_the_length_family_port_and_context_id_in_their_places() {
        let a = sockaddr_vm_macos(HOST_CID, 5000);
        assert_eq!(a[0], 16);
        assert_eq!(a[1], 40);
        assert_eq!(a[2..4], [0, 0]);
        assert_eq!(a[4..8], 5000u32.to_le_bytes());
        assert_eq!(a[8..12], 2u32.to_le_bytes());
        assert_eq!(a[12..], [0, 0, 0, 0]);
        assert_eq!(sockaddr_vm_macos(CID_ANY, 5001)[8..12], [0xff; 4]);
    }

    /// Catches the macOS layout (a length byte first) handed to a Linux kernel, which reads
    /// the first two bytes as the family and refuses the connection, and a port and a
    /// context id swapped: the bytes are the 16-bit family, two reserved zero bytes, the
    /// port, the context id and four zero bytes, all native-endian.
    #[test]
    fn the_linux_address_has_the_family_port_and_context_id_in_their_places() {
        let a = sockaddr_vm_linux(HOST_CID, 5002);
        assert_eq!(SOCKADDR_VM_LEN, 16);
        assert_eq!(a[0..2], 40u16.to_ne_bytes());
        assert_eq!(a[2..4], [0, 0]);
        assert_eq!(a[4..8], 5002u32.to_ne_bytes());
        assert_eq!(a[8..12], 2u32.to_ne_bytes());
        assert_eq!(a[12..16], [0, 0, 0, 0]);
        assert_eq!(sockaddr_vm_linux(CID_ANY, 1)[8..12], [0xff; 4]);
    }

    /// Catches `sockaddr_vm` answering with the layout of another system than the one it
    /// is built for, which the callers (the macOS probes) would not notice off a guest.
    #[test]
    fn the_address_of_this_system_is_its_own_layout() {
        #[cfg(target_os = "linux")]
        let own = sockaddr_vm_linux(HOST_CID, 7);
        #[cfg(not(target_os = "linux"))]
        let own = sockaddr_vm_macos(HOST_CID, 7);
        assert_eq!(sockaddr_vm(HOST_CID, 7), own);
    }

    /// The bytes of a `struct sockaddr_un` for `path`: the family as a native 16-bit
    /// integer, the path, a NUL.
    #[cfg(target_os = "linux")]
    fn sockaddr_un(path: &std::path::Path) -> Vec<u8> {
        use std::os::unix::ffi::OsStrExt;
        let mut addr = (libc::AF_UNIX as u16).to_ne_bytes().to_vec();
        addr.extend_from_slice(path.as_os_str().as_bytes());
        addr.push(0);
        addr
    }

    /// A scratch directory whose name is short: a socket path holds about 100 bytes, so the
    /// socket inside is named with one letter.
    #[cfg(target_os = "linux")]
    fn short_dir(name: &str) -> crate::test_dir::TestDir {
        crate::test_dir::TestDir::under(std::env::temp_dir(), name)
    }

    /// Proves the dial connects a stream socket of the family it is given to the address
    /// it is given, and the connection carries bytes both ways. Catches a dial that
    /// ignores the family or the address length, or hands back a socket that is not
    /// connected.
    #[cfg(target_os = "linux")]
    #[test]
    fn the_dial_connects_to_the_address_it_is_given() {
        use std::io::Write;
        use std::os::unix::net::UnixListener;
        let dir = short_dir("kg-dial");
        let path = dir.join("s");
        let listener = UnixListener::bind(&path).expect("bind");
        let mut client = dial(libc::AF_UNIX, &sockaddr_un(&path)).expect("dial");
        let (mut server, _) = listener.accept().expect("accept");
        client.write_all(b"ping").expect("write");
        let mut got = [0u8; 4];
        server.read_exact(&mut got).expect("read");
        assert_eq!(&got, b"ping");
    }

    /// Proves a family the kernel does not know fails at `socket`, with the error the
    /// kernel gave. Catches a failed `socket` call going on to `connect` on descriptor -1.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_family_the_kernel_does_not_know_is_an_error() {
        let e = dial(12345, &[0u8; 16]).expect_err("no such family");
        assert_eq!(e.raw_os_error(), Some(libc::EAFNOSUPPORT));
    }

    /// Proves a path nobody listens on fails at `connect` with the kernel's error, on every
    /// try. The descriptor is an `OwnedFd` until the connection is made, so each failed try
    /// closes it on the way out. Catches a failed connection reported as success.
    #[cfg(target_os = "linux")]
    #[test]
    fn a_connection_that_fails_is_an_error() {
        let dir = short_dir("kg-nolisten");
        let addr = sockaddr_un(&dir.join("none"));
        for _ in 0..3 {
            let e = dial(libc::AF_UNIX, &addr).expect_err("nobody listens");
            assert_eq!(e.raw_os_error(), Some(libc::ENOENT));
        }
    }

    /// Runs `connect_host` on whatever host this is: a guest with a host listening
    /// connects, anything else fails, and both are valid. Catches a `connect_host` that
    /// panics, or that was never run by any test.
    #[cfg(target_os = "linux")]
    #[test]
    fn connect_host_answers_with_a_stream_or_an_error_on_any_host() {
        // `None` is a connection, `Some(Some(errno))` a refusal by the kernel; an error with
        // no `errno` (`Some(None)`) is neither and is what fails.
        let outcome = connect_host(5002).err().map(|e| e.raw_os_error());
        assert_ne!(outcome, Some(None));
    }
}
