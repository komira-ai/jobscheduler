//! The driver of the black-box test of the released js-agent: the program the Buck2 target
//! `//crates/js-blackbox:released_blackbox` (a buildrules `blackbox_test`, BUCK beside
//! Cargo.toml) runs once the blackbox runner has unpacked the released js-agent `.deb` onto the
//! build farm's base image. The runner calls it with one argument, the root the package was put
//! onto (`/` on the farm); the test is its exit status.
//!
//! The driver drives the released program only from outside: it runs the agent the package
//! ships, with the farm's connection and identity flags (`farm/js-agent.flags`) and `--no-jobs`,
//! against this repository's js-lease-server, which it runs with the control host's command line
//! (`farm/js-server.args`) behind a TCP switch, and reads the job service's host list and the
//! agent's health route (scenarios.rs). The pass conditions are the constants of the library
//! (`js_blackbox`), measured on the system's monotonic clock with a probe every second.
//!
//! It is a `[[bin]]` (Cargo.toml) and not a test target because buildrules compiles every test
//! target with libtest's harness, whose `main` would take the root for a test name filter. It is
//! not shipped, and nothing but the runner calls it: any other command line is refused.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[path = "driver/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[path = "driver/host.rs"]
mod host;
#[cfg(target_os = "linux")]
#[path = "driver/scenarios.rs"]
mod scenarios;
#[cfg(target_os = "linux")]
#[path = "driver/server.rs"]
mod server;

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-blackbox-driver: usage: js-blackbox-driver ROOT (an absolute path); the black-box test is the Buck2 target //crates/js-blackbox:released_blackbox, run with `buck2 test` on the build farm";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [root] if root.starts_with('/') => drive(std::path::Path::new(root)),
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn drive(_root: &std::path::Path) -> ExitCode {
    eprintln!("js-blackbox-driver: the black-box test runs on Linux only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    scenarios::run(root)
}

/// 32 random bytes from the kernel, in hex: a token of the test's.
#[cfg(target_os = "linux")]
fn random_hex() -> String {
    let mut bytes = [0u8; 32];
    std::io::Read::read_exact(
        &mut std::fs::File::open("/dev/urandom").expect("open /dev/urandom"),
        &mut bytes,
    )
    .expect("read /dev/urandom");
    hex::encode(bytes)
}

/// A port no one listens on, on the loopback, picked by the kernel.
#[cfg(target_os = "linux")]
fn free_port() -> u16 {
    std::net::TcpListener::bind("127.0.0.1:0")
        .and_then(|l| l.local_addr())
        .expect("a free port")
        .port()
}

/// Runs `body` with a watch on the system's monotonic clock, probing every
/// [`js_blackbox::PROBE_EVERY`].
#[cfg(target_os = "linux")]
fn watch<R>(body: impl FnOnce(&mut js_blackbox::Watch<'_>) -> R) -> R {
    let clock = js_system_clock::SystemMonotonic::default();
    let mut pause = std::thread::sleep;
    let mut watch = js_blackbox::Watch::new(&clock, &mut pause, js_blackbox::PROBE_EVERY);
    body(&mut watch)
}
