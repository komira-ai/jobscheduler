//! The Linux guest's boot of `serve`: the order of its disks, dial and reboot, over a
//! recording system and sockets made in the test. No disk is touched, no virtio socket
//! opened and nothing rebooted.

use std::cell::{Cell, RefCell};
use std::collections::VecDeque;
use std::ffi::OsStr;
use std::io::{Cursor, Read, Write};
use std::path::PathBuf;
use std::rc::Rc;

use js_guest::wire::{
    End, GuestMsg, HostMsg, Refusal, RunRequest, VERSION, read_frame, write_frame,
};

use super::*;
use crate::guest_system::{CommandSystem, Tools};
use crate::test_dir::TestDir;

pub(super) const TOKEN: [u8; TOKEN_LEN] = [0x5a; TOKEN_LEN];
pub(super) const INPUTS_DISK: &str = "/dev/disk/by-id/virtio-inputs";
pub(super) const OUTPUTS_DISK: &str = "/dev/disk/by-id/virtio-outputs";

pub(super) type Log = Rc<RefCell<Vec<String>>>;

/// A recording [`GuestSystem`]. The host's end of the connection it is given is read
/// without waiting at each call, so the bytes the guest had sent by then are known: that
/// is how a test tells what the host could already have read when the call was made. Making
/// directories is done for real, below the test's scratch directory.
pub(super) struct Fake {
    pub(super) log: Log,
    host: Option<UnixStream>,
    pub(super) received: RefCell<Vec<u8>>,
    pub(super) seen: RefCell<Vec<(String, usize)>>,
    /// A call that starts with this fails (empty: none does).
    fail: String,
}

impl Fake {
    pub(super) fn new(log: &Log) -> Self {
        Self {
            log: Rc::clone(log),
            host: None,
            received: RefCell::default(),
            seen: RefCell::default(),
            fail: String::new(),
        }
    }

    pub(super) fn watching(mut self, host: UnixStream) -> Self {
        host.set_nonblocking(true).expect("nonblocking");
        self.host = Some(host);
        self
    }

    pub(super) fn failing(mut self, call: impl Into<String>) -> Self {
        self.fail = call.into();
        self
    }

    fn note(&self, call: String) -> Result<(), String> {
        if let Some(mut host) = self.host.as_ref() {
            let mut buf = [0u8; 4096];
            loop {
                match host.read(&mut buf) {
                    Ok(0) => break,
                    Ok(n) => self.received.borrow_mut().extend_from_slice(&buf[..n]),
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                    Err(e) => panic!("reading the host's end: {e}"),
                }
            }
        }
        self.seen
            .borrow_mut()
            .push((call.clone(), self.received.borrow().len()));
        self.log.borrow_mut().push(call.clone());
        if !self.fail.is_empty() && call.starts_with(self.fail.as_str()) {
            return Err("refused".to_owned());
        }
        Ok(())
    }
}

impl GuestSystem for Fake {
    fn mount(&self, device: &Path, target: &Path, read_only: bool) -> Result<(), String> {
        let how = if read_only { "ro" } else { "rw" };
        self.note(format!(
            "mount {how} {} {}",
            device.display(),
            target.display()
        ))
    }
    fn mount_read_only(&self, device: &Path, target: &Path, no_exec: bool) -> Result<(), String> {
        let exec = if no_exec { " noexec" } else { "" };
        self.note(format!(
            "mount-tree {} {}{exec}",
            device.display(),
            target.display()
        ))
    }
    fn bind(&self, source: &Path, target: &Path) -> Result<(), String> {
        self.note(format!("bind {} {}", source.display(), target.display()))
    }
    fn make_dirs(&self, path: &Path) -> Result<(), String> {
        self.note(format!("mkdir {}", path.display()))?;
        std::fs::create_dir_all(path).map_err(|e| e.to_string())
    }
    fn mkfs_ext4(&self, device: &Path) -> Result<(), String> {
        self.note(format!("mkfs {}", device.display()))
    }
    fn umount(&self, target: &Path) -> Result<(), String> {
        self.note(format!("umount {}", target.display()))
    }
    fn sync(&self) -> Result<(), String> {
        self.note("sync".to_owned())
    }
    fn reboot(&self) -> Result<(), String> {
        self.note("reboot".to_owned())
    }
}

/// A [`Tools`] that records each command line and succeeds.
#[derive(Default)]
pub(super) struct Recording(pub(super) RefCell<Vec<String>>);

impl Tools for Recording {
    fn run(&self, program: &str, args: &[&OsStr]) -> Result<(), String> {
        let mut line = program.to_owned();
        for a in args {
            line.push(' ');
            line.push_str(&a.to_string_lossy());
        }
        self.0.borrow_mut().push(line);
        Ok(())
    }
}

/// A scratch inputs and outputs directory and the arguments that serve them over `transport`
/// with both disks.
pub(super) struct Boot {
    dir: TestDir,
    pub(super) args: ServeArgs,
}

impl Boot {
    pub(super) fn new(transport: Transport) -> Self {
        let dir = TestDir::under(std::env::temp_dir(), "kbf-guest-serve-linux");
        let inputs = dir.join("inputs");
        let outputs = dir.join("outputs");
        std::fs::create_dir_all(&inputs).expect("inputs");
        std::fs::create_dir_all(&outputs).expect("outputs");
        let args = ServeArgs {
            transport,
            token_file: PathBuf::from("/dev/disk/by-id/virtio-seed"),
            inputs,
            outputs,
            inputs_disk: Some(INPUTS_DISK.into()),
            outputs_disk: Some(OUTPUTS_DISK.into()),
            workdir: None,
        };
        Self { dir, args }
    }

    /// The path `name` below the boot's scratch directory.
    pub(super) fn under(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }
}

/// A command that ends at once.
pub(super) fn true_command() -> RunRequest {
    RunRequest {
        argv: vec!["/bin/sh".into(), "-c".into(), "true".into()],
        env: vec![("PATH".into(), "/usr/bin:/bin".into())],
        ..RunRequest::default()
    }
}

/// A connection pair whose host end already holds the host's `Hello` (with the right
/// token) and, when `run` is given, its `Run`: the guest end can be served on one thread.
pub(super) fn scripted(run: Option<RunRequest>) -> (UnixStream, UnixStream) {
    let (mut host, guest) = UnixStream::pair().expect("socket pair");
    let hello = HostMsg::Hello {
        version: VERSION,
        token: TOKEN,
    };
    write_frame(&mut host, &hello.encode()).expect("hello");
    if let Some(run) = run {
        write_frame(&mut host, &HostMsg::Run(run).encode()).expect("run");
    }
    (host, guest)
}

/// What the guest wrote, as messages with the offset each one ends at.
pub(super) fn guest_messages(bytes: &[u8]) -> Vec<(GuestMsg, usize)> {
    let mut cursor = Cursor::new(bytes);
    let mut out = Vec::new();
    while (cursor.position() as usize) < bytes.len() {
        let msg = GuestMsg::decode(&read_frame(&mut cursor).expect("frame")).expect("message");
        out.push((msg, cursor.position() as usize));
    }
    out
}

/// A dial that hands out `streams` in order and logs each try to `log`; once they are
/// used up it fails.
pub(super) fn dialing(
    streams: Vec<UnixStream>,
    log: &Log,
) -> impl FnMut(u32) -> io::Result<UnixStream> + use<> {
    let log = Rc::clone(log);
    let mut streams = VecDeque::from(streams);
    move |port| {
        log.borrow_mut().push(format!("dial {port}"));
        streams
            .pop_front()
            .ok_or_else(|| io::Error::other("the host is not there"))
    }
}

/// A bind that fails with `message`.
pub(super) fn failing_bind(message: &'static str) -> Bind {
    Box::new(move |_| Err(message.to_owned()))
}

/// A pause that adds one to `pauses` each time it is called.
pub(super) fn counting(pauses: &Rc<Cell<u32>>) -> Box<dyn FnMut()> {
    let pauses = Rc::clone(pauses);
    Box::new(move || pauses.set(pauses.get() + 1))
}

/// Serves `args` over a vsock dial that hands out `streams`; the pauses are counted.
pub(super) fn serve_dialed(
    system: &dyn GuestSystem,
    args: ServeArgs,
    streams: Vec<UnixStream>,
    log: &Log,
    pauses: &Rc<Cell<u32>>,
) -> Result<(), String> {
    let mut links = Links {
        bind: failing_bind("no socket in a vsock boot"),
        dial: Box::new(dialing(streams, log)),
        pause: counting(pauses),
    };
    serve(system, args, TOKEN, &mut links)
}

/// Proves that after the guest has served the host's command over the dial it syncs,
/// unmounts the outputs and reboots, in that order, and that each of those calls came after
/// the `Exited` frame was already on the connection. The host's end stays open, so the
/// agent did not wait for the host to close first. Catches a reboot that cuts off the
/// report of the run, outputs left mounted at the reboot, and an agent that waits for the
/// host to close the connection while the host waits for the guest to go away.
#[test]
fn the_dial_serves_the_command_then_syncs_unmounts_the_outputs_and_reboots() {
    let boot = Boot::new(Transport::Vsock(5002));
    let log = Log::default();
    let (host, guest) = scripted(Some(true_command()));
    let system = Fake::new(&log).watching(host.try_clone().expect("clone"));
    let outputs = boot.args.outputs.clone();
    serve_dialed(&system, boot.args, vec![guest], &log, &Rc::default()).expect("served");

    let after_run = [
        "sync".to_owned(),
        format!("umount {}", outputs.display()),
        "reboot".to_owned(),
    ];
    let log = log.borrow();
    assert_eq!(log[log.len() - 3..], after_run);
    let received = system.received.borrow();
    let messages = guest_messages(&received);
    assert!(matches!(messages[0].0, GuestMsg::Ready { .. }));
    assert!(matches!(messages[1].0, GuestMsg::Started { .. }));
    let (exited, end) = &messages[2];
    let GuestMsg::Exited(exit) = exited else {
        panic!("not Exited: {exited:?}");
    };
    assert_eq!(exit.end, End::Exited(0));
    assert_eq!(messages.len(), 3);
    for (call, seen) in system.seen.borrow().iter().skip(3) {
        assert!(seen >= end, "{call} came before Exited was sent");
    }
    drop(host);
}

/// Proves a dial boot given no disks mounts and formats nothing, serves the command, and
/// still syncs, unmounts the outputs and reboots. Catches a boot that needs both disks to
/// run, and one that skips the end of the boot when it prepared nothing.
#[test]
fn a_dial_without_disks_prepares_nothing_and_still_reboots() {
    let mut boot = Boot::new(Transport::Vsock(5002));
    boot.args.inputs_disk = None;
    boot.args.outputs_disk = None;
    let outputs = boot.args.outputs.clone();
    let log = Log::default();
    let (_host, guest) = scripted(Some(true_command()));
    let system = Fake::new(&log);
    serve_dialed(&system, boot.args, vec![guest], &log, &Rc::default()).expect("served");

    assert_eq!(
        *log.borrow(),
        [
            "dial 5002".to_owned(),
            "sync".to_owned(),
            format!("umount {}", outputs.display()),
            "reboot".to_owned(),
        ]
    );
}

/// Proves a dialed connection whose first request is refused as bad stays open: the next
/// request on it runs, and the boot ends with the reboot after its `Exited`, on one dial.
/// Catches a guest that hangs up (and reboots) on a refusal that ran nothing, which would
/// end the VM before its command ran.
#[test]
fn a_bad_request_over_the_dial_keeps_the_connection_for_the_next() {
    let boot = Boot::new(Transport::Vsock(5002));
    let log = Log::default();
    let (mut host, guest) = scripted(None);
    let mut bad = true_command();
    bad.cwd = "absent".into();
    write_frame(&mut host, &HostMsg::Run(bad).encode()).expect("bad run");
    write_frame(&mut host, &HostMsg::Run(true_command()).encode()).expect("run");
    let system = Fake::new(&log).watching(host.try_clone().expect("clone"));
    serve_dialed(&system, boot.args, vec![guest], &log, &Rc::default()).expect("served");

    let received = system.received.borrow();
    let messages: Vec<GuestMsg> = guest_messages(&received)
        .into_iter()
        .map(|(msg, _)| msg)
        .collect();
    assert_eq!(messages.len(), 4, "{messages:?}");
    assert!(matches!(messages[0], GuestMsg::Ready { .. }));
    assert!(matches!(
        messages[1],
        GuestMsg::Refused {
            reason: Refusal::BadRequest,
            ..
        }
    ));
    assert!(matches!(messages[2], GuestMsg::Started { .. }));
    assert!(matches!(&messages[3], GuestMsg::Exited(exit) if exit.end == End::Exited(0)));
    let log = log.borrow();
    assert_eq!(log.iter().filter(|c| c.starts_with("dial")).count(), 1);
    assert_eq!(log.last().map(String::as_str), Some("reboot"));
    drop(host);
}

/// Proves the disks are made ready before the first dial: the inputs disk is mounted
/// read-only, the outputs disk is formatted and then mounted read-write, and only then does
/// the agent dial, and a host that never answers ends the boot with an error and no reboot.
/// Catches an agent that dials before its outputs exist, a format after the mount, an
/// inputs disk mounted writable, and a reboot of a guest that never ran a command.
#[test]
fn the_disks_are_ready_in_order_before_the_agent_dials() {
    let boot = Boot::new(Transport::Vsock(5002));
    let log = Log::default();
    let system = Fake::new(&log);
    let (inputs, outputs) = (boot.args.inputs.clone(), boot.args.outputs.clone());
    let err = serve_dialed(&system, boot.args, vec![], &log, &Rc::default()).expect_err("no host");

    assert_eq!(
        err,
        "dialing the host on vsock port 5002: the host is not there"
    );
    let log = log.borrow();
    assert_eq!(
        log[..4],
        [
            format!("mount ro {INPUTS_DISK} {}", inputs.display()),
            format!("mkfs {OUTPUTS_DISK}"),
            format!("mount rw {OUTPUTS_DISK} {}", outputs.display()),
            "dial 5002".to_owned(),
        ]
    );
    assert!(log[4..].iter().all(|c| c == "dial 5002"), "{log:?}");
}

/// Proves a disk that cannot be mounted or formatted ends the boot before the next disk
/// and before any dial, naming the disk. Catches an agent that serves a command with no
/// inputs or no place for its outputs.
#[test]
fn a_disk_that_fails_stops_the_boot_before_the_dial() {
    for (failing, expect, calls) in [
        ("mount ro", "mounting the inputs disk: refused", 1),
        ("mkfs", "formatting the outputs disk: refused", 2),
        ("mount rw", "mounting the outputs disk: refused", 3),
    ] {
        let boot = Boot::new(Transport::Vsock(5002));
        let log = Log::default();
        let system = Fake::new(&log).failing(failing);
        let err =
            serve_dialed(&system, boot.args, vec![], &log, &Rc::default()).expect_err("fails");
        assert_eq!(err, expect);
        assert_eq!(log.borrow().len(), calls, "{:?}", log.borrow());
    }
}

/// Proves a host that connects and goes away without running a command is dialed again
/// after a pause, and the command of the second connection is run and reported, with the
/// reboot after it. Catches an agent that gives up, or reboots, after a connection that ran
/// nothing, and one that redials with no pause.
#[test]
fn a_connection_that_ran_nothing_is_dialed_again() {
    let boot = Boot::new(Transport::Vsock(5002));
    let log = Log::default();
    let (silent_host, silent) = scripted(None);
    drop(silent_host);
    let (host, guest) = scripted(Some(true_command()));
    let system = Fake::new(&log).watching(host.try_clone().expect("clone"));
    let pauses = Rc::new(Cell::new(0));
    serve_dialed(&system, boot.args, vec![silent, guest], &log, &pauses).expect("served");

    assert_eq!(pauses.get(), 1);
    let log = log.borrow();
    let dials = log.iter().filter(|c| c.starts_with("dial")).count();
    assert_eq!(dials, 2);
    assert_eq!(log.last().map(String::as_str), Some("reboot"));
    drop(host);
}

/// Proves a sync or an unmount that fails does not keep the guest from rebooting, and a
/// reboot that fails is the boot's error. Catches a guest left up after its run (the host
/// would wait for its VM to end until the limit) and a failed reboot reported as success.
#[test]
fn the_reboot_is_tried_after_a_failed_sync_or_unmount() {
    for failing in ["sync", "umount"] {
        let boot = Boot::new(Transport::Vsock(5002));
        let log = Log::default();
        let (_host, guest) = scripted(Some(true_command()));
        let system = Fake::new(&log).failing(failing);
        serve_dialed(&system, boot.args, vec![guest], &log, &Rc::default()).expect("served");
        assert_eq!(log.borrow().last().map(String::as_str), Some("reboot"));
    }
    let boot = Boot::new(Transport::Vsock(5002));
    let log = Log::default();
    let (_host, guest) = scripted(Some(true_command()));
    let system = Fake::new(&log).failing("reboot");
    let err = serve_dialed(&system, boot.args, vec![guest], &log, &Rc::default())
        .expect_err("reboot fails");
    assert_eq!(err, "rebooting the guest: refused");
}

/// Proves the command lines of a whole boot are the guest's own tools, in order, and that
/// neither the token (as hex) nor the token file's path is on any of them. Catches a
/// token passed to a program, where every process of the guest could read it in
/// `/proc/<pid>/cmdline`.
#[test]
fn no_command_line_of_the_boot_holds_the_token() {
    let boot = Boot::new(Transport::Vsock(5002));
    let log = Log::default();
    let (_host, guest) = scripted(Some(true_command()));
    let system = CommandSystem(Recording::default());
    let (inputs, outputs) = (boot.args.inputs.clone(), boot.args.outputs.clone());
    let token_file = boot.args.token_file.clone();
    serve_dialed(&system, boot.args, vec![guest], &log, &Rc::default()).expect("served");

    let lines = system.0.0.borrow();
    assert_eq!(
        *lines,
        [
            format!("mount -t ext4 -o ro {INPUTS_DISK} {}", inputs.display()),
            format!("mkfs.ext4 -F -q {OUTPUTS_DISK}"),
            format!("mount -t ext4 {OUTPUTS_DISK} {}", outputs.display()),
            "sync".to_owned(),
            format!("umount {}", outputs.display()),
            "systemctl reboot".to_owned(),
        ]
    );
    for line in lines.iter() {
        assert!(!line.contains(&hex::encode(TOKEN)), "{line}");
        assert!(!line.contains(&*token_file.to_string_lossy()), "{line}");
    }
}

/// Proves that a Unix socket served by a Linux guest prepares the disks it was given and
/// serves the host's command, and neither syncs, unmounts nor reboots. Catches a reboot
/// that follows every run on Linux, which would take down the guest of a test or of a host
/// that serves over a socket it made.
#[test]
fn the_unix_socket_is_served_and_never_rebooted() {
    let boot = Boot::new(Transport::Unix(PathBuf::from("/unused/by/the/fake")));
    let socket = boot.args.inputs.with_file_name("agent.sock");
    let listener = UnixListener::bind(&socket).expect("bind");
    let mut host = UnixStream::connect(&socket).expect("connect");
    let hello = HostMsg::Hello {
        version: VERSION,
        token: TOKEN,
    };
    write_frame(&mut host, &hello.encode()).expect("hello");
    write_frame(&mut host, &HostMsg::Run(true_command()).encode()).expect("run");
    drop(host);

    let log = Log::default();
    let system = Fake::new(&log);
    let mut links = Links {
        bind: Box::new(move |_| Ok(listener.try_clone().expect("clone"))),
        dial: Box::new(dialing(vec![], &log)),
        pause: counting(&Rc::default()),
    };
    serve(&system, boot.args.clone(), TOKEN, &mut links).expect("served");

    let log = log.borrow();
    assert_eq!(log.len(), 3, "{log:?}");
    assert!(log[0].starts_with("mount ro "));
    assert!(log[1].starts_with("mkfs "));
    assert!(log[2].starts_with("mount rw "));
}

/// Proves a socket that cannot be bound is reported by the transport's own error, after the
/// disks. Catches the bind error being lost.
#[test]
fn a_unix_socket_that_cannot_be_bound_is_reported() {
    let boot = Boot::new(Transport::Unix(PathBuf::from("/unused/by/the/fake")));
    let log = Log::default();
    let system = Fake::new(&log);
    let mut links = Links {
        bind: failing_bind("binding failed"),
        dial: Box::new(dialing(vec![], &log)),
        pause: counting(&Rc::default()),
    };
    let err = serve(&system, boot.args, TOKEN, &mut links).expect_err("no socket");
    assert_eq!(err, "binding failed");
    assert_eq!(log.borrow().len(), 3);
}

/// Proves the retry gives the first connection that works, pausing between tries only,
/// and ends with the last error after the bounded number of tries. Catches a retry that
/// pauses after the last failure, never gives up, or gives up on the first failure (the
/// host may listen a little later than the guest starts).
#[test]
fn dialing_is_retried_a_bounded_number_of_times() {
    let (connection, mut peer) = UnixStream::pair().expect("pair");
    let mut connection = Some(connection);
    let mut failures = 2;
    let mut pauses = 0;
    let mut got = dial_retrying(
        &mut || {
            if failures > 0 {
                failures -= 1;
                Err(io::Error::other("not yet"))
            } else {
                Ok(connection.take().expect("dialed once"))
            }
        },
        &mut || pauses += 1,
        5,
    )
    .expect("third try");
    assert_eq!(pauses, 2);
    got.write_all(b"up").expect("write");
    let mut said = [0u8; 2];
    peer.read_exact(&mut said).expect("read");
    assert_eq!(&said, b"up");

    let (mut tries, mut pauses) = (0, 0);
    let err = dial_retrying(
        &mut || {
            tries += 1;
            Err(io::Error::other(format!("refused {tries}")))
        },
        &mut || pauses += 1,
        4,
    )
    .expect_err("gives up");
    assert_eq!(err.to_string(), "refused 4");
    assert_eq!((tries, pauses), (4, 3));
}

/// Proves the links of a real guest do what their names say, each run once on whatever
/// host this is: `bind` makes a listener on a scratch socket path and reports a second
/// bind of the same path, `dial` gives a connection or an error (a host with no virtio
/// socket cannot do more), and `pause` returns, here with a zero wait. The links of
/// `real()` are built too, with the guest's own wait. Catches links wired to the wrong
/// functions, a `bind` that swallows its error, and a pause that never returns.
#[test]
fn the_real_links_bind_dial_and_pause() {
    let _guest = Links::real();
    let mut links = Links::real_pausing(Duration::ZERO);

    let dir = TestDir::under(std::env::temp_dir(), "kg-links");
    let socket = dir.join("s");
    let listener = (links.bind)(&socket).expect("bound");
    assert!(socket.exists());
    let err = (links.bind)(&socket).expect_err("bound twice");
    assert!(err.starts_with("binding "), "{err}");
    drop(listener);

    // `None` is a connection, `Some(Some(errno))` a refusal by the kernel; an error with no
    // `errno` (`Some(None)`) is neither and is what fails.
    let outcome = (links.dial)(5002).err().map(|e| e.raw_os_error());
    assert_ne!(outcome, Some(None));
    (links.pause)();
}
