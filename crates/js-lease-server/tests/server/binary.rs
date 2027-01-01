//! The program itself, run as a child process: it listens, serves, and exits 0 on
//! SIGTERM after finishing; its refusals exit 2.

use std::ffi::OsString;
use std::io::{BufRead, BufReader};
use std::net::SocketAddr;
use std::process::{Child, Command, Stdio};
use std::time::Duration;

use rustix::process::{Pid, Signal, kill_process};

use crate::support::{Scratch, TOKEN, base_args, forget_addrs, request, trust_program, trusted};

const PROGRAM: &str = env!("CARGO_BIN_EXE_js-lease-server");

/// How long the test waits for the program to print its address before it gives up.
/// Only a hang reaches it; a program that is working prints at once.
const START_LIMIT: Duration = Duration::from_secs(60);

/// A child process that is killed and reaped when the guard is dropped, so a failed
/// assertion leaves no server behind holding its files.
pub(crate) struct Guard(pub(crate) Child);

impl Drop for Guard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

/// The lines a child process printed on one of its streams, read as they come.
pub(crate) struct Lines(std::sync::mpsc::Receiver<String>);

impl Lines {
    /// The lines `stream` yields, from a thread that reads it to its end.
    pub(crate) fn of(stream: impl std::io::Read + Send + 'static) -> Self {
        let (sender, lines) = std::sync::mpsc::channel();
        std::thread::spawn(move || {
            for line in BufReader::new(stream).lines().map_while(Result::ok) {
                if sender.send(line).is_err() {
                    break;
                }
            }
        });
        Self(lines)
    }

    /// The next line. Only a hang reaches the limit: a program that is working prints at once.
    pub(crate) fn next(&self) -> String {
        self.0
            .recv_timeout(START_LIMIT)
            .expect("the program printed a line")
    }

    /// The first line from here on that contains `needle`.
    pub(crate) fn until(&self, needle: &str) -> String {
        loop {
            let line = self.next();
            if line.contains(needle) {
                return line;
            }
        }
    }

    /// Every line left, read to the end of the stream: call it once the program has ended.
    pub(crate) fn rest(&self) -> Vec<String> {
        self.0.iter().collect()
    }
}

/// Starts the program on `args` (the program name first) with a timer that never fires
/// in a test, standard error going to `stderr`, and returns it with what it prints on
/// standard output.
pub(crate) fn spawn(args: &[OsString], stderr: Stdio) -> (Guard, Lines) {
    let mut child = Guard(
        Command::new(PROGRAM)
            .args(&args[1..])
            .args(["--tick", "1h", "--drain-hold", "1ms"])
            .stdout(Stdio::piped())
            .stderr(stderr)
            .spawn()
            .unwrap(),
    );
    let stdout = child.0.stdout.take().unwrap();
    (child, Lines::of(stdout))
}

/// The address a line of the form `<prefix><address>` names.
fn address_in(line: &str, prefix: &str) -> SocketAddr {
    line.trim().strip_prefix(prefix).unwrap().parse().unwrap()
}

/// The address of the readiness route that a line `ready on <address>` of a program names.
/// The route is plain HTTP, so the address is forgotten as a TLS server's: the system can give
/// the route a port an earlier TLS server of this test binary had.
pub(crate) fn ready_address(line: &str) -> SocketAddr {
    let addr = address_in(line, "ready on ");
    forget_addrs(&[addr]);
    addr
}

/// The address that a line `listening on <address>` of the program started on `args` names,
/// recorded as a TLS server's when `args` name its certificate and forgotten as one otherwise
/// ([`trust_program`]), so that [`request`] speaks to it as it serves.
pub(crate) fn listen_address(args: &[OsString], line: &str) -> SocketAddr {
    let addr = address_in(line, "listening on ");
    trust_program(args, addr);
    addr
}

/// [`launch`], and the address of the readiness route as well when the program has one
/// (`--ready-listen`), which it prints before the address it listens on.
pub(crate) fn launch_with_ready(
    args: &[OsString],
    stderr: Stdio,
) -> (Guard, SocketAddr, Option<SocketAddr>) {
    let (child, lines) = spawn(args, stderr);
    let mut line = lines.next();
    let ready = line.starts_with("ready on ").then(|| ready_address(&line));
    if ready.is_some() {
        line = lines.next();
    }
    (child, listen_address(args, &line), ready)
}

/// Starts the program on `args` (the program name first) with a timer that never fires
/// in a test, standard error going to `stderr`, and returns it with the address it
/// printed. A line that names the readiness address before it is skipped.
pub(crate) fn launch(args: &[OsString], stderr: Stdio) -> (Guard, SocketAddr) {
    let (child, listen, _) = launch_with_ready(args, stderr);
    (child, listen)
}

/// Asserts that the real program prints the address it listens on, answers requests
/// with the system clock and a timer, and on SIGTERM stops with status 0.
#[tokio::test]
async fn the_program_serves_and_stops_on_sigterm() {
    let scratch = Scratch::new("binary");
    let (mut child, addr) = launch(&base_args(&scratch), Stdio::null());

    let health = request(addr, "GET", "/healthz", None, None).await;
    assert_eq!(health.status, 200);
    let hosts = request(addr, "GET", "/v1/hosts", Some(TOKEN), None).await;
    assert_eq!(hosts.status, 200, "{}", hosts.body);

    let pid = Pid::from_child(&child.0);
    kill_process(pid, Signal::TERM).unwrap();
    let status = child.0.wait().unwrap();
    assert!(status.success(), "{status:?}");
    assert!(!scratch.state().exists(), "the program made no lease file");
}

/// Asserts that the real program exits 2 and names the flag when a start is refused.
#[test]
fn the_program_refuses_a_loose_token_file() {
    let scratch = Scratch::new("binary_refusal");
    let mut args = base_args(&scratch);
    let loose = scratch.write("loose", TOKEN, 0o644);
    let at = args.iter().position(|arg| arg == "--token-file").unwrap();
    args[at + 1] = loose.into_os_string();
    let out = Command::new(PROGRAM).args(&args[1..]).output().unwrap();
    assert_eq!(out.status.code(), Some(2));
    let err = String::from_utf8(out.stderr).unwrap();
    assert!(err.contains("--token-file"), "{err}");
    assert!(out.stdout.is_empty());
}

/// The certificate the agent TLS flags in `scratch` name, and those flags after the program
/// name, as a program on TLS is started.
fn tls_program(scratch: &Scratch) -> (String, Vec<OsString>) {
    let mut args = vec![OsString::from(PROGRAM)];
    args.extend(crate::agents_support::agent_tls_flags(scratch));
    let cert = std::fs::read_to_string(scratch.path("test-only-cert.pem")).unwrap();
    (cert, args)
}

/// Asserts that the address a plain program prints that it listens on is no TLS server's,
/// even where an earlier TLS server of this test binary was recorded at that port, and that
/// the program's TLS certificate is recorded for it when the program is on TLS. It catches a
/// port the system gives the program again after a TLS server of the tests let it go staying
/// a TLS one, so that a request opens TLS to a plain server and fails its handshake.
#[test]
fn a_listening_address_is_a_tls_server_exactly_when_the_program_names_a_certificate() {
    let addr: SocketAddr = "192.0.2.1:0".parse().unwrap();
    let scratch = Scratch::new("binary_listen_tls");
    let (cert, tls) = tls_program(&scratch);
    assert_eq!(listen_address(&tls, "listening on 192.0.2.1:0\n"), addr);
    assert_eq!(trusted(addr), Some(cert));
    let plain = base_args(&Scratch::new("binary_listen_plain"));
    assert_eq!(listen_address(&plain, "listening on 192.0.2.1:0"), addr);
    assert_eq!(trusted(addr), None);
}

/// Asserts that the readiness route's address is no TLS server's, even where an earlier TLS
/// server of this test binary was recorded at that port: the route is plain HTTP whatever
/// the program's flags. It catches that port staying a TLS one.
#[test]
fn a_ready_address_is_never_a_tls_server() {
    let addr: SocketAddr = "192.0.2.2:0".parse().unwrap();
    let scratch = Scratch::new("binary_ready_tls");
    let (cert, tls) = tls_program(&scratch);
    trust_program(&tls, addr);
    assert_eq!(trusted(addr), Some(cert));
    assert_eq!(ready_address("ready on 192.0.2.2:0"), addr);
    assert_eq!(trusted(addr), None);
}
