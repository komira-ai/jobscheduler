//! The driver of the black-box test of the released js-agent: the program the Buck2 target
//! `//crates/js-blackbox:released_blackbox` (a buildrules `blackbox_test`, BUCK beside
//! Cargo.toml) runs once the blackbox runner has unpacked the released js-agent `.deb` onto the
//! build farm's base image. The runner calls it with one argument, the root the package was put
//! onto (`/` on the farm); the test is its exit status.
//!
//! The driver drives the released program only from outside: it runs the agent the package
//! ships, with the farm's connection and identity flags (`farm/js-agent.flags`) and `--no-jobs`,
//! against this repository's js-lease-server, which it runs with the control host's command line
//! (`farm/js-server.args`) behind a TCP relay that can also send the agent to a stand-in
//! answering errors in the server's place, and reads the job service's host list, the server's
//! metrics (how many of the agent's requests it answered) and the agent's health route
//! (scenarios.rs, faults.rs). The agent reaches the server by a name that a hosts
//! file of the driver's gives (namespace.rs): the driver first makes a user and a mount namespace
//! of its own and binds that file over the job's /etc/hosts there, so that it can take the name
//! away. The pass conditions are the constants of the library (`js_blackbox`), measured on the
//! system's monotonic clock with a probe every second.
//!
//! It is a `[[bin]]` (Cargo.toml) and not a test target because buildrules compiles every test
//! target with libtest's harness, whose `main` would take the root for a test name filter. It is
//! not shipped, and nothing but the runner calls it: any other command line is refused.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; the update hook's driver stops the agent and starts another program, this one only starts it again"
)]
#[path = "driver/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[path = "driver/faults.rs"]
mod faults;
#[cfg(target_os = "linux")]
#[path = "driver/host.rs"]
mod host;
#[cfg(target_os = "linux")]
#[path = "driver/namespace.rs"]
mod namespace;
#[cfg(target_os = "linux")]
#[path = "driver/pki.rs"]
mod pki;
#[cfg(target_os = "linux")]
#[path = "driver/scenarios.rs"]
mod scenarios;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver submits no job, so it gives no client a class"
)]
#[path = "driver/server.rs"]
mod server;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the stand-ins' module; this driver sends the agent to the answering one alone"
)]
#[path = "driver/stub.rs"]
mod stub;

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
    // First, while the driver has one thread: the namespaces the hosts file is bound in.
    namespace::enter();
    scenarios::run(root)
}
