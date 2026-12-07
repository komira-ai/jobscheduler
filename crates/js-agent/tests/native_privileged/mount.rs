//! A native job's Unix sockets and mounts, for real, as root: a job run by the real supervisor
//! as a pool account under its Seatbelt profile, on an agent whose ceiling is `loopback`, binds
//! and connects a Unix socket in its run directory when its level is `loopback_unix` and not
//! when it is `none`; and a job started with `local_mounts` mounts an NFS export served from
//! `127.0.0.1` (by a small NFSv3 server this file runs) and a disk image attached with
//! `hdiutil`, at directories below its run directory, as its slot account, and not without it.
//! A mount a job leaves is gone when the run is removed, and the pool starts the next job. And
//! nothing wider: a `loopback_unix` job cannot connect to a Unix socket outside its run
//! directory, and a job with `local_mounts` cannot mount at its run directory or above it.
//!
//! Each test needs root for what the other tests of this package need it for: the pool makes
//! and deletes the accounts the jobs run as. The mounts themselves are the job's own, made as
//! the slot account, so what these tests measure is whether the profile and the system let a
//! non-root account do it. A job whose step fails prints what the step said, and a failed
//! assertion prints the job's log, so a red run says why.
//!
//! As in `loopback.rs`, the sandbox answers about one allowed loopback connect in 400 with
//! `EPERM` on a hosted runner, so a socket step makes eight tries: an allowed step needs seven
//! of them to work with every failure `EPERM`, and a refused step needs all eight refused with
//! `EPERM`.

use std::io::{self, Read, Write};
use std::net::{TcpListener, TcpStream, UdpSocket};
use std::os::unix::fs::PermissionsExt as _;
use std::os::unix::net::UnixListener;
use std::path::Path;
use std::process::Command;

use js_agent::lifecycle::{Body, RunHandle, Runtime, Status};
use js_agent::native::{Ceiling, NativeRuntime};
use js_agent_wire::NetworkLevel;

use super::{exited, fixture, home_of, runtime_with, settle, spec};

/// The job of the socket tests: `WANT WHAT [PATH]`. `WHAT` is `tcp` (listen on `127.0.0.1:0`,
/// connect to that listener and accept), `unix` (listen on a Unix socket named `s.sock` in the
/// working directory, which is the run directory, connect to it and accept) or `peer` (connect
/// to the Unix socket at `PATH`, which another process listens on). `WANT` is `allowed` (exit 0
/// when seven of eight tries work and every failure is `EPERM`) or `refused` (exit 0 when all
/// eight fail with `EPERM`). It prints the count and the errnos.
const SOCKETS: &str = r#"use IO::Socket::IP;
use IO::Socket::UNIX;
my ($want, $what, $path) = @ARGV;
sub once {
    if ($what eq "peer") {
        IO::Socket::UNIX->new(Peer => $path) or return $! + 0;
        return 0;
    }
    if ($what eq "tcp") {
        my $l = IO::Socket::IP->new(Listen => 1, LocalHost => "127.0.0.1", LocalPort => 0) or return $! + 0;
        my $c = IO::Socket::IP->new(PeerHost => "127.0.0.1", PeerPort => $l->sockport) or return $! + 0;
        $l->accept or return $! + 0;
        return 0;
    }
    unlink "s.sock";
    my $l = IO::Socket::UNIX->new(Local => "s.sock", Listen => 1) or return $! + 0;
    my $c = IO::Socket::UNIX->new(Peer => "s.sock") or return $! + 0;
    $l->accept or return $! + 0;
    unlink "s.sock";
    return 0;
}
my ($ok, @errs) = (0);
for (1 .. 8) { my $e = once(); if ($e == 0) { $ok++ } else { push @errs, $e } }
print "$ok @errs\n";
my $other = grep { $_ != 1 } @errs;
if ($want eq "allowed") { exit($other ? 2 : ($ok >= 7 ? 0 : 1)) }
exit(($ok == 0 && !$other) ? 0 : 1);
"#;

/// The name of the one file the NFS server holds.
const FILE_NAME: &str = "greeting.txt";
/// What the file holds.
const FILE_BODY: &str = "served over nfs\n";

/// A runtime whose ceiling is `loopback`.
fn loopback_runtime() -> NativeRuntime {
    runtime_with(fixture(), |config| config.network = Ceiling::Loopback)
}

/// How a job ended, what it printed on its standard output, and a line that says both and its
/// standard error, for the message of an assertion.
struct Outcome {
    status: Status,
    stdout: String,
    said: String,
}

/// Starts `program args` as a job at `level` with `local_mounts`.
fn start(
    rt: &mut NativeRuntime,
    run_id: &str,
    level: NetworkLevel,
    local_mounts: bool,
    program: &str,
    args: &[&str],
) -> RunHandle {
    let mut run = spec(fixture(), run_id, program, args);
    let Body::Native(body) = &mut run.body else {
        panic!("a native body");
    };
    body.network = level;
    body.local_mounts = local_mounts;
    rt.create_and_start(&run).unwrap()
}

/// Waits for the run `id` to end and reads its log, leaving the run in place.
fn finish(rt: &mut NativeRuntime, id: &RunHandle, run_id: &str) -> Outcome {
    let status = settle(rt, id);
    let tail = rt.log_tail(id).unwrap().unwrap();
    let said = format!(
        "{run_id}: {status:?}: stdout {:?} stderr {:?}",
        tail.stdout.trim(),
        tail.stderr.trim()
    );
    Outcome {
        status,
        stdout: tail.stdout,
        said,
    }
}

/// Runs `program args` as a job at `level` with `local_mounts` to its end and removes it.
fn run_job(
    rt: &mut NativeRuntime,
    run_id: &str,
    level: NetworkLevel,
    local_mounts: bool,
    program: &str,
    args: &[&str],
) -> Outcome {
    let id = start(rt, run_id, level, local_mounts, program, args);
    let outcome = finish(rt, &id, run_id);
    rt.remove(&id).unwrap();
    outcome
}

/// Runs the socket job `want what` at `level` and asserts that it exited 0.
fn sockets(rt: &mut NativeRuntime, run_id: &str, level: NetworkLevel, want: &str, what: &str) {
    sockets_at(rt, run_id, level, &[want, what]);
}

/// Runs the socket job with `args` (`WANT WHAT [PATH]`) at `level` and asserts that it exited 0.
fn sockets_at(rt: &mut NativeRuntime, run_id: &str, level: NetworkLevel, args: &[&str]) {
    let mut argv = vec!["-e", SOCKETS];
    argv.extend_from_slice(args);
    let outcome = run_job(rt, run_id, level, false, "/usr/bin/perl", &argv);
    assert_eq!(outcome.status, exited(0), "{}", outcome.said);
}

/// Asserts that a job of the level `loopback_unix` listens on 127.0.0.1:0 and reaches its own
/// listener there, and binds a Unix socket in its run directory, connects to it and accepts.
/// Catches a level that gives a job its loopback and no Unix socket, so a build that
/// talks to a daemon it starts over a Unix socket in its own directory cannot run.
#[test]
#[ignore = "needs root and creates users"]
fn a_loopback_unix_job_uses_tcp_on_loopback_and_a_unix_socket_in_its_run_directory() {
    let mut rt = loopback_runtime();
    sockets(
        &mut rt,
        "sock-lu-tcp",
        NetworkLevel::LoopbackUnix,
        "allowed",
        "tcp",
    );
    sockets(
        &mut rt,
        "sock-lu-unix",
        NetworkLevel::LoopbackUnix,
        "allowed",
        "unix",
    );
}

/// Asserts that a job of the level `loopback_unix` cannot connect to a Unix socket outside its
/// run directory: this test listens on a socket in the fixture's root, mode 0777 in a directory
/// every user may search (so the system would let the slot account connect, and a connect
/// writes no file), and every try of the job to connect to it is refused with `EPERM`. Catches
/// Unix socket rules wider than the run directory, which would let a job reach another
/// account's program or a daemon of the Mac over its socket.
#[test]
#[ignore = "needs root and creates users"]
fn a_loopback_unix_job_cannot_connect_to_a_unix_socket_outside_its_run_directory() {
    let mut rt = loopback_runtime();
    let outside = fixture().root.join("peer.sock");
    let listener = UnixListener::bind(&outside).unwrap();
    std::fs::set_permissions(&outside, std::fs::Permissions::from_mode(0o777)).unwrap();
    let path = outside.to_str().unwrap();
    let args = ["refused", "peer", path];
    sockets_at(&mut rt, "sock-lu-out", NetworkLevel::LoopbackUnix, &args);
    drop(listener);
    std::fs::remove_file(&outside).unwrap();
}

/// Asserts that a job of the level `none` still has its loopback and has no Unix socket: the
/// TCP step works and every try to bind a Unix socket in its run directory is refused with
/// `EPERM`. Catches the Unix socket rules given to a level that did not ask for them.
#[test]
#[ignore = "needs root and creates users"]
fn a_none_job_has_loopback_tcp_and_no_unix_socket() {
    let mut rt = loopback_runtime();
    sockets(&mut rt, "sock-off-tcp", NetworkLevel::Off, "allowed", "tcp");
    sockets(
        &mut rt,
        "sock-off-unix",
        NetworkLevel::Off,
        "refused",
        "unix",
    );
}

/// The mount table as the system lists it, as root: the mount points at or below `dir`.
fn mounted_below(dir: &Path) -> Vec<String> {
    let listing = Command::new("/sbin/mount").output().unwrap();
    assert!(listing.status.success(), "mount: {:?}", listing.status);
    String::from_utf8_lossy(&listing.stdout)
        .lines()
        .filter_map(|line| {
            let (_, rest) = line.split_once(" on ")?;
            let (point, _) = rest.rsplit_once(" (")?;
            Path::new(point).starts_with(dir).then(|| point.to_owned())
        })
        .collect()
}

/// A shell script that makes the directory `m` in the run directory and mounts the NFS export
/// of the server on `port` there, then runs `then`. It exits 3 when the directory cannot be
/// made and 4 when the mount fails, so a status says which step stopped the job.
fn nfs_script(port: u16, then: &str) -> String {
    let mount = mount_nfs(port, "m");
    format!("mkdir m || exit 3; {mount} || exit 4; {then}")
}

/// The command that mounts the NFS export of the server on `port` at `point`, a word of the
/// shell (quoted by the caller where it needs it).
fn mount_nfs(port: u16, point: &str) -> String {
    format!(
        "/sbin/mount_nfs -o vers=3,tcp,port={port},mountport={port},nolocks,locallocks,\
         soft,intr,timeo=10,retrans=2 127.0.0.1:/ {point}"
    )
}

/// Asserts that a job started with `local_mounts` mounts the NFS export of a server on
/// 127.0.0.1 at a directory it makes in its run directory, as its slot account, reads the
/// file the export holds through the mount, and unmounts it again: it exits 0 and its log
/// holds the file's contents. Catches a profile that refuses a mount to the account.
#[test]
#[ignore = "needs root and creates users"]
fn a_job_with_local_mounts_mounts_an_nfs_export_below_its_run_directory_and_unmounts_it() {
    let port = serve_nfs().unwrap();
    let mut rt = loopback_runtime();
    let then = format!("cat m/{FILE_NAME} || exit 5; /sbin/umount m || exit 6");
    let script = nfs_script(port, &then);
    let outcome = run_job(
        &mut rt,
        "mnt-nfs",
        NetworkLevel::Off,
        true,
        "/bin/sh",
        &["-c", &script],
    );
    assert_eq!(outcome.status, exited(0), "{}", outcome.said);
    assert!(outcome.stdout.contains(FILE_BODY), "{}", outcome.said);
}

/// Asserts that the same job without `local_mounts` cannot mount: the directory is made and
/// the mount is refused (exit 4, the status of the mount step). Catches a mount that a job
/// gets without asking for it.
#[test]
#[ignore = "needs root and creates users"]
fn a_job_without_local_mounts_cannot_mount_an_nfs_export() {
    let port = serve_nfs().unwrap();
    let mut rt = loopback_runtime();
    let script = nfs_script(port, &format!("cat m/{FILE_NAME}"));
    let outcome = run_job(
        &mut rt,
        "mnt-nfs-refused",
        NetworkLevel::Off,
        false,
        "/bin/sh",
        &["-c", &script],
    );
    assert_eq!(outcome.status, exited(4), "{}", outcome.said);
}

/// Asserts that a job started with `local_mounts` cannot mount the export at its run directory
/// itself, nor at its account's home, the directory above it: each is a directory its slot
/// account owns, as one below its run directory is, so only the profile refuses the mount.
/// Both mounts are refused (exit 4, the status of the mount step); a mount that went through
/// would be undone and exit 0. Catches mount rules wider than strictly below the run
/// directory, which would let a job cover its run directory or a directory outside it with a
/// file system of its own.
#[test]
#[ignore = "needs root and creates users"]
fn a_job_with_local_mounts_cannot_mount_at_or_above_its_run_directory() {
    let port = serve_nfs().unwrap();
    let mut rt = loopback_runtime();
    let mount_at = |point: &str| {
        let mount = mount_nfs(port, point);
        format!("{mount} || exit 4; /sbin/umount {point}")
    };
    let cases = [
        ("mnt-at-run", mount_at("\"$PWD\"")),
        ("mnt-at-home", mount_at("\"$PWD/..\"")),
    ];
    for (run_id, script) in cases {
        let outcome = run_job(
            &mut rt,
            run_id,
            NetworkLevel::Off,
            true,
            "/bin/sh",
            &["-c", &script],
        );
        assert_eq!(outcome.status, exited(4), "{}", outcome.said);
    }
}

/// Asserts that a job that mounts the export and exits with it still mounted leaves nothing
/// mounted below its account's home once the run is removed, that the removal deletes the
/// home (an account whose mount would not go is held, and its home kept), and that the pool
/// runs the next job. Catches a mount that outlives its run and leaves its slot unusable.
#[test]
#[ignore = "needs root and creates users"]
fn a_mount_a_job_leaves_is_gone_when_the_run_is_removed_and_the_next_job_runs() {
    let fixture = fixture();
    let port = serve_nfs().unwrap();
    let mut rt = loopback_runtime();
    let script = nfs_script(port, &format!("cat m/{FILE_NAME} || exit 5"));
    let id = start(
        &mut rt,
        "mnt-left",
        NetworkLevel::Off,
        true,
        "/bin/sh",
        &["-c", &script],
    );
    let outcome = finish(&mut rt, &id, "mnt-left");
    assert_eq!(outcome.status, exited(0), "{}", outcome.said);
    assert!(outcome.stdout.contains(FILE_BODY), "{}", outcome.said);
    let home = home_of(fixture);
    rt.remove(&id).unwrap();
    assert_eq!(
        mounted_below(&home),
        Vec::<String>::new(),
        "mounts left below {}",
        home.display()
    );
    assert!(!home.exists(), "the home {} is left", home.display());

    let next = run_job(
        &mut rt,
        "mnt-next",
        NetworkLevel::Off,
        false,
        "/bin/echo",
        &["usable"],
    );
    assert_eq!(next.status, exited(0), "{}", next.said);
    assert_eq!(next.stdout.trim(), "usable", "{}", next.said);
}

/// Asserts that a job started with `local_mounts` copies a one-megabyte disk image into its run
/// directory, attaches the copy with `hdiutil attach -mountpoint` at a directory it makes there,
/// writes a file on it and reads that back, and detaches it: it exits 0, its log holds what it
/// wrote, and nothing is mounted below its home when it has ended. The image is made here, as
/// root, before the job starts: a job may attach an image below its run directory, which is
/// what local mounts give it, and `hdiutil create -fs` is refused to it (`Operation not
/// permitted`). Catches a profile that lets a job mount a network file system and not a disk
/// image. Each step has its own exit status (3 to 8) so a red run names the step.
#[test]
#[ignore = "needs root and creates users"]
fn a_job_with_local_mounts_attaches_a_disk_image_below_its_run_directory() {
    let fixture = fixture();
    let mut rt = loopback_runtime();
    let images = fixture.root.join("images");
    std::fs::create_dir(&images).unwrap();
    std::fs::set_permissions(&images, std::fs::Permissions::from_mode(0o755)).unwrap();
    let image = images.join("img.dmg");
    let made = Command::new("/usr/bin/hdiutil")
        .args(["create", "-size", "1m", "-fs", "HFS+", "-volname", "t"])
        .arg(&image)
        .output()
        .unwrap();
    assert!(made.status.success(), "hdiutil create: {made:?}");
    std::fs::set_permissions(&image, std::fs::Permissions::from_mode(0o644)).unwrap();
    let script = format!(
        "/bin/cp '{}' img.dmg || exit 3; \
         mkdir m || exit 4; \
         /usr/bin/hdiutil attach -nobrowse -mountpoint m img.dmg || exit 5; \
         echo from-disk-image > m/f || exit 6; \
         cat m/f || exit 7; \
         /usr/bin/hdiutil detach m || exit 8",
        image.display()
    );
    let id = start(
        &mut rt,
        "mnt-dmg",
        NetworkLevel::Off,
        true,
        "/bin/sh",
        &["-c", &script],
    );
    let outcome = finish(&mut rt, &id, "mnt-dmg");
    let home = home_of(fixture);
    let left = mounted_below(&home);
    rt.remove(&id).unwrap();
    assert_eq!(outcome.status, exited(0), "{}", outcome.said);
    assert!(
        outcome.stdout.contains("from-disk-image"),
        "{}",
        outcome.said
    );
    assert_eq!(left, Vec::<String>::new(), "mounts left: {}", outcome.said);
}

// The NFS server: ONC RPC (RFC 1831) over TCP with record marking and over UDP, the MOUNT
// protocol version 3 (RFC 1813 appendix I) and NFS version 3 (RFC 1813), serving one
// read-only directory that holds one file, so that `mount_nfs` of the system has something to
// mount. XDR (RFC 4506) is encoded by hand.

/// The ONC RPC program number of the MOUNT protocol.
const MOUNT_PROGRAM: u32 = 100_005;
/// The ONC RPC program number of NFS.
const NFS_PROGRAM: u32 = 100_003;
/// The version of both programs this server speaks.
const VERSION: u32 = 3;
/// The accept status of a call that worked.
const SUCCESS: u32 = 0;
/// The accept status of a call to a program this server does not run.
const PROG_UNAVAIL: u32 = 1;
/// The accept status of a call to a version this server does not run.
const PROG_MISMATCH: u32 = 2;
/// The accept status of a call to a procedure this server does not run.
const PROC_UNAVAIL: u32 = 3;
/// The accept status of a call whose arguments do not parse.
const GARBAGE_ARGS: u32 = 4;
/// The authentication flavor `AUTH_SYS`, the one the mount reply names.
const AUTH_SYS: u32 = 1;
/// The most a record of a call may hold.
const MAX_RECORD: usize = 1 << 20;
/// The bit that marks the last fragment of a record.
const LAST_FRAGMENT: u32 = 0x8000_0000;

/// The MOUNT procedure that mounts a path.
const MNT: u32 = 1;
/// The MOUNT status of a path that is not exported.
const MNT3ERR_NOENT: u32 = 2;

// The NFS procedures this server runs besides `NULL`.
const GETATTR: u32 = 1;
const LOOKUP: u32 = 3;
const ACCESS: u32 = 4;
const READ: u32 = 6;
const READDIR: u32 = 16;
const READDIRPLUS: u32 = 17;
const FSSTAT: u32 = 18;
const FSINFO: u32 = 19;
const PATHCONF: u32 = 20;

/// The NFS status of a call that worked.
const OK: u32 = 0;
/// The NFS status of a name the directory does not hold.
const NOENT: u32 = 2;
/// The NFS status of a directory operation on a file.
const NOTDIR: u32 = 20;
/// The NFS status of a file operation on a directory.
const ISDIR: u32 = 21;
/// The NFS status of a file handle this server did not make.
const STALE: u32 = 70;
/// The access bits granted: read, look up and execute.
const ACCESS_GRANTED: u32 = 1 | 2 | 32;
/// The `FSINFO` property of a file system whose files all have the same properties.
const FSF_HOMOGENEOUS: u32 = 8;
/// The time every file holds, in seconds.
const STAMP: u32 = 1_000_000;

/// The file id of the root directory, which is also its file handle.
const ROOT_ID: u64 = 1;
/// The file id of the file, which is also its file handle.
const FILE_ID: u64 = 2;
/// The entries of the root directory in cookie order: the cookie of the entry at index `n`
/// is `n + 1`.
const ENTRIES: [(&str, u64); 3] = [(".", ROOT_ID), ("..", ROOT_ID), (FILE_NAME, FILE_ID)];

/// The error of an XDR item that runs past the end of the call.
fn short() -> io::Error {
    io::Error::new(io::ErrorKind::UnexpectedEof, "a short XDR item")
}

/// The parameters of a call, read from the front.
struct Xdr<'a> {
    rest: &'a [u8],
}

impl<'a> Xdr<'a> {
    /// The next `n` bytes.
    fn take(&mut self, n: usize) -> io::Result<&'a [u8]> {
        if self.rest.len() < n {
            return Err(short());
        }
        let (head, tail) = self.rest.split_at(n);
        self.rest = tail;
        Ok(head)
    }

    /// An unsigned 32-bit integer.
    fn u32(&mut self) -> io::Result<u32> {
        let mut raw = [0u8; 4];
        raw.copy_from_slice(self.take(4)?);
        Ok(u32::from_be_bytes(raw))
    }

    /// An unsigned 64-bit integer.
    fn u64(&mut self) -> io::Result<u64> {
        let high = self.u32()?;
        let low = self.u32()?;
        Ok((u64::from(high) << 32) | u64::from(low))
    }

    /// Variable-length opaque data: a length, the bytes and the padding to four bytes.
    fn opaque(&mut self) -> io::Result<&'a [u8]> {
        let len = self.u32()? as usize;
        let bytes = self.take(len)?;
        self.take(len.next_multiple_of(4) - len)?;
        Ok(bytes)
    }
}

/// The results of a reply, written at the back.
#[derive(Default)]
struct Out(Vec<u8>);

impl Out {
    /// An unsigned 32-bit integer.
    fn u32(&mut self, value: u32) {
        self.0.extend_from_slice(&value.to_be_bytes());
    }

    /// An unsigned 64-bit integer.
    fn u64(&mut self, value: u64) {
        self.0.extend_from_slice(&value.to_be_bytes());
    }

    /// Variable-length opaque data: a length, the bytes and the padding to four bytes.
    fn opaque(&mut self, bytes: &[u8]) {
        self.u32(bytes.len() as u32);
        self.0.extend_from_slice(bytes);
        self.0.resize(self.0.len().next_multiple_of(4), 0);
    }
}

/// The file handle of the file with id `id`: its id in eight bytes.
fn handle_of(id: u64) -> [u8; 8] {
    id.to_be_bytes()
}

/// The id of the file a file handle in the parameters names, or `None` for one that names
/// none of the two files.
fn handle(args: &mut Xdr<'_>) -> io::Result<Option<u64>> {
    let bytes = args.opaque()?;
    let Ok(raw) = <[u8; 8]>::try_from(bytes) else {
        return Ok(None);
    };
    let id = u64::from_be_bytes(raw);
    Ok((id == ROOT_ID || id == FILE_ID).then_some(id))
}

/// The attributes of the file `id` (`fattr3`, 84 bytes): the directory is mode 0555 and the
/// file mode 0444, both owned by root.
fn attrs(out: &mut Out, id: u64) {
    let dir = id == ROOT_ID;
    let size = if dir { 4096 } else { FILE_BODY.len() as u64 };
    out.u32(if dir { 2 } else { 1 });
    out.u32(if dir { 0o555 } else { 0o444 });
    out.u32(if dir { 2 } else { 1 });
    out.u32(0);
    out.u32(0);
    out.u64(size);
    out.u64(size);
    out.u32(0);
    out.u32(0);
    out.u64(1);
    out.u64(id);
    for _ in 0..3 {
        out.u32(STAMP);
        out.u32(0);
    }
}

/// An optional attributes item (`post_op_attr`).
fn post_op(out: &mut Out, id: Option<u64>) {
    match id {
        Some(id) => {
            out.u32(1);
            attrs(out, id);
        }
        None => out.u32(0),
    }
}

/// A reply of the form most NFS results take: the status, the attributes of the file, and
/// what `ok` writes, or for a handle that names no file the status `STALE` and no attributes.
fn on_node(out: &mut Out, id: Option<u64>, ok: impl FnOnce(&mut Out, u64)) {
    match id {
        Some(id) => {
            out.u32(OK);
            post_op(out, Some(id));
            ok(out, id);
        }
        None => {
            out.u32(STALE);
            post_op(out, None);
        }
    }
}

/// `LOOKUP`: `.` and `..` name the root, and the file's name names the file.
fn lookup(out: &mut Out, dir: Option<u64>, name: &[u8]) {
    let Some(dir) = dir else {
        out.u32(STALE);
        post_op(out, None);
        return;
    };
    if dir != ROOT_ID {
        out.u32(NOTDIR);
        post_op(out, Some(dir));
        return;
    }
    let found = if name == b"." || name == b".." {
        Some(ROOT_ID)
    } else if name == FILE_NAME.as_bytes() {
        Some(FILE_ID)
    } else {
        None
    };
    match found {
        Some(id) => {
            out.u32(OK);
            out.opaque(&handle_of(id));
            post_op(out, Some(id));
            post_op(out, Some(dir));
        }
        None => {
            out.u32(NOENT);
            post_op(out, Some(dir));
        }
    }
}

/// `READ`: the bytes of the file from `offset`, at most `count`.
fn read(out: &mut Out, id: Option<u64>, offset: u64, count: u32) {
    if id == Some(ROOT_ID) {
        out.u32(ISDIR);
        post_op(out, id);
        return;
    }
    on_node(out, id, |out, _| {
        let body = FILE_BODY.as_bytes();
        let from = usize::try_from(offset).map_or(body.len(), |at| at.min(body.len()));
        let to = from.saturating_add(count as usize).min(body.len());
        out.u32((to - from) as u32);
        out.u32(u32::from(to == body.len()));
        out.opaque(&body[from..to]);
    });
}

/// `READDIR` and, with `plus`, `READDIRPLUS`: every entry after the one `cookie` names, in
/// one reply.
fn readdir(out: &mut Out, id: Option<u64>, cookie: u64, plus: bool) {
    if id == Some(FILE_ID) {
        out.u32(NOTDIR);
        post_op(out, id);
        return;
    }
    on_node(out, id, |out, _| {
        out.u64(0);
        let after = usize::try_from(cookie).unwrap_or(usize::MAX);
        for (n, (name, fileid)) in ENTRIES.iter().enumerate().skip(after) {
            out.u32(1);
            out.u64(*fileid);
            out.opaque(name.as_bytes());
            out.u64(n as u64 + 1);
            if plus {
                post_op(out, Some(*fileid));
                out.u32(1);
                out.opaque(&handle_of(*fileid));
            }
        }
        out.u32(0);
        out.u32(1);
    });
}

/// `FSSTAT`: a small file system with no free space.
fn fsstat(out: &mut Out, _id: u64) {
    out.u64(1 << 20);
    out.u64(0);
    out.u64(0);
    out.u64(3);
    out.u64(0);
    out.u64(0);
    out.u32(0);
}

/// `FSINFO`: transfers of 64 KiB, directory reads of 4 KiB, no special properties.
fn fsinfo(out: &mut Out, _id: u64) {
    for _ in 0..2 {
        out.u32(65_536);
        out.u32(65_536);
        out.u32(512);
    }
    out.u32(4096);
    out.u64(1 << 40);
    out.u32(1);
    out.u32(0);
    out.u32(FSF_HOMOGENEOUS);
}

/// `PATHCONF`: one link, names of 255 bytes that are never truncated, case-preserving and
/// case-sensitive.
fn pathconf(out: &mut Out, _id: u64) {
    out.u32(1);
    out.u32(255);
    out.u32(1);
    out.u32(1);
    out.u32(0);
    out.u32(1);
}

/// The results of the NFS procedure `procedure`, or `None` for one this server does not run.
fn nfs_call(procedure: u32, args: &mut Xdr<'_>) -> io::Result<Option<Vec<u8>>> {
    let mut out = Out::default();
    match procedure {
        0 => {}
        GETATTR => match handle(args)? {
            Some(id) => {
                out.u32(OK);
                attrs(&mut out, id);
            }
            None => out.u32(STALE),
        },
        LOOKUP => {
            let dir = handle(args)?;
            let name = args.opaque()?;
            lookup(&mut out, dir, name);
        }
        ACCESS => {
            let id = handle(args)?;
            let wanted = args.u32()?;
            on_node(&mut out, id, |out, _| out.u32(wanted & ACCESS_GRANTED));
        }
        READ => {
            let id = handle(args)?;
            let offset = args.u64()?;
            let count = args.u32()?;
            read(&mut out, id, offset, count);
        }
        READDIR | READDIRPLUS => {
            let id = handle(args)?;
            let cookie = args.u64()?;
            readdir(&mut out, id, cookie, procedure == READDIRPLUS);
        }
        FSSTAT => {
            let id = handle(args)?;
            on_node(&mut out, id, fsstat);
        }
        FSINFO => {
            let id = handle(args)?;
            on_node(&mut out, id, fsinfo);
        }
        PATHCONF => {
            let id = handle(args)?;
            on_node(&mut out, id, pathconf);
        }
        _ => return Ok(None),
    }
    Ok(Some(out.0))
}

/// The results of the MOUNT procedure `procedure`, or `None` for one this server does not
/// run: `MNT` of `/` gives the root's file handle and the flavor `AUTH_SYS`, any other path
/// is not exported.
fn mount_call(procedure: u32, args: &mut Xdr<'_>) -> io::Result<Option<Vec<u8>>> {
    let mut out = Out::default();
    match procedure {
        0 => {}
        MNT => {
            if args.opaque()? == b"/" {
                out.u32(OK);
                out.opaque(&handle_of(ROOT_ID));
                out.u32(1);
                out.u32(AUTH_SYS);
            } else {
                out.u32(MNT3ERR_NOENT);
            }
        }
        _ => return Ok(None),
    }
    Ok(Some(out.0))
}

/// An accepted reply to the call `xid`: no verifier, the accept status `stat` and `tail`.
fn accepted(xid: u32, stat: u32, tail: &[u8]) -> Vec<u8> {
    let mut out = Out::default();
    out.u32(xid);
    out.u32(1);
    out.u32(0);
    out.u32(0);
    out.u32(0);
    out.u32(stat);
    out.0.extend_from_slice(tail);
    out.0
}

/// The reply to one call, or `None` when the bytes are not a call that can be answered. Any
/// credential is accepted, `AUTH_NONE` and `AUTH_SYS` among them.
fn answer(call: &[u8]) -> Option<Vec<u8>> {
    let mut args = Xdr { rest: call };
    let xid = args.u32().ok()?;
    if args.u32().ok()? != 0 {
        return None;
    }
    let rpc_version = args.u32().ok()?;
    let program = args.u32().ok()?;
    let version = args.u32().ok()?;
    let procedure = args.u32().ok()?;
    if rpc_version != 2 {
        let mut out = Out::default();
        for word in [xid, 1, 1, 0, 2, 2] {
            out.u32(word);
        }
        return Some(out.0);
    }
    for _ in 0..2 {
        args.u32().ok()?;
        args.opaque().ok()?;
    }
    let served = match (program, version) {
        (MOUNT_PROGRAM, VERSION) => mount_call(procedure, &mut args),
        (NFS_PROGRAM, VERSION) => nfs_call(procedure, &mut args),
        (MOUNT_PROGRAM | NFS_PROGRAM, _) => {
            let mut range = Out::default();
            range.u32(VERSION);
            range.u32(VERSION);
            return Some(accepted(xid, PROG_MISMATCH, &range.0));
        }
        _ => return Some(accepted(xid, PROG_UNAVAIL, &[])),
    };
    Some(match served {
        Ok(Some(results)) => accepted(xid, SUCCESS, &results),
        Ok(None) => accepted(xid, PROC_UNAVAIL, &[]),
        Err(_) => accepted(xid, GARBAGE_ARGS, &[]),
    })
}

/// The next record of a stream, joined from its fragments, or `None` at the end of the
/// stream between records.
fn read_record(stream: &mut impl Read) -> io::Result<Option<Vec<u8>>> {
    let mut record = Vec::new();
    loop {
        let mut head = [0u8; 4];
        match stream.read_exact(&mut head) {
            Ok(()) => {}
            Err(why) if record.is_empty() && why.kind() == io::ErrorKind::UnexpectedEof => {
                return Ok(None);
            }
            Err(why) => return Err(why),
        }
        let word = u32::from_be_bytes(head);
        let len = (word & !LAST_FRAGMENT) as usize;
        if record.len() + len > MAX_RECORD {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "a record too long",
            ));
        }
        let start = record.len();
        record.resize(start + len, 0);
        stream.read_exact(&mut record[start..])?;
        if word & LAST_FRAGMENT != 0 {
            return Ok(Some(record));
        }
    }
}

/// Answers the calls of one TCP connection until the peer closes it.
fn serve_connection(mut stream: TcpStream) -> io::Result<()> {
    while let Some(call) = read_record(&mut stream)? {
        let Some(reply) = answer(&call) else {
            return Ok(());
        };
        let mut framed = Vec::with_capacity(reply.len() + 4);
        framed.extend_from_slice(&(LAST_FRAGMENT | (reply.len() as u32)).to_be_bytes());
        framed.extend_from_slice(&reply);
        stream.write_all(&framed)?;
    }
    Ok(())
}

/// Answers the datagrams of `socket`, one call each.
fn serve_datagrams(socket: &UdpSocket) -> io::Result<()> {
    let mut buffer = vec![0u8; 65_536];
    loop {
        let (len, from) = socket.recv_from(&mut buffer)?;
        if let Some(reply) = answer(&buffer[..len]) {
            socket.send_to(&reply, from)?;
        }
    }
}

/// The most ports [`bind_both`] takes from the system before it gives up.
const PORT_PICKS: usize = 16;

/// A TCP listener on a port of `127.0.0.1` the system chose, and a UDP socket on the same
/// port. The system picks the TCP port alone, so its UDP twin may be taken by another
/// program; then the next pick is tried, at most [`PORT_PICKS`] in all.
fn bind_both() -> io::Result<(TcpListener, u16, UdpSocket)> {
    let mut last = io::Error::new(io::ErrorKind::AddrInUse, "no port was picked");
    for _ in 0..PORT_PICKS {
        let listener = TcpListener::bind("127.0.0.1:0")?;
        let port = listener.local_addr()?.port();
        match UdpSocket::bind(("127.0.0.1", port)) {
            Ok(datagrams) => return Ok((listener, port, datagrams)),
            Err(why) => last = why,
        }
    }
    Err(last)
}

/// Starts the server on `127.0.0.1`, on a port the system chose that serves both TCP and UDP,
/// and returns the port. A thread accepts connections and gives each a thread of its own;
/// the threads end with the test process.
fn serve_nfs() -> io::Result<u16> {
    let (listener, port, datagrams) = bind_both()?;
    std::thread::spawn(move || {
        for stream in listener.incoming().flatten() {
            std::thread::spawn(move || {
                let _ = serve_connection(stream);
            });
        }
    });
    std::thread::spawn(move || {
        let _ = serve_datagrams(&datagrams);
    });
    Ok(port)
}
