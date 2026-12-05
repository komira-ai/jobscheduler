//! The driver of the black-box test of the released js-agent's update hook: the program the Buck2
//! target `//crates/js-blackbox:update_hook` (a buildrules `blackbox_test`, BUCK beside
//! Cargo.toml) runs once the blackbox runner has unpacked the released js-agent `.deb` onto the
//! build farm's base image. The runner calls it with one argument, the root the package was put
//! onto (`/` on the farm); the test is its exit status.
//!
//! It drives the package's own `js-agent update-hook` steps (prepare, cutover, verify, rollback,
//! cleanup) as hostkeeper runs them, in hostkeeper's place: it lays out what a host gives the hook
//! (the previous and the staged release, the release link, the state directory, the agent's state
//! root, the host's flags file and the params of an update, update_hook/hook.rs) and runs each
//! step. Around them it runs what the hook works on: the package's agent, running with the
//! host's connection and identity flags and `--no-jobs`, in a session with this repository's
//! js-lease-server, run in the driver's process (driver/agent.rs, driver/server.rs), and a
//! stand-in of systemd: a `systemctl` that the hook runs, which writes down each request, and the
//! driver's side of it, which stops and starts the agent as the unit's stop and start do
//! (update_hook/unit.rs). It first makes a user and a mount namespace of its own (the hook holds
//! its state directory to be root's) and binds a hosts file over the job's /etc/hosts that names
//! the server (driver/namespace.rs).
//!
//! The scenarios and their pass conditions are in update_hook/scenarios.rs: each holds the hook's
//! exit status and report line, its record, the cordon the server lists and the requests made of
//! systemd, never how long a step took.
//!
//! When the program is run by the name `systemctl` it is the stand-in of systemd instead
//! (update_hook/unit.rs), which is how the hook runs the copy the driver puts at
//! /usr/bin/systemctl.
//!
//! It is a `[[bin]]` (Cargo.toml) for the reason the black-box driver is (tests/bin/driver.rs).

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver does not ask how the agent exited"
)]
#[path = "driver/agent.rs"]
mod agent;
#[cfg(target_os = "linux")]
#[path = "update_hook/hook.rs"]
mod hook;
#[cfg(target_os = "linux")]
#[path = "driver/host.rs"]
mod host;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver never takes the server's name away"
)]
#[path = "driver/namespace.rs"]
mod namespace;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the drivers' module; this driver takes the server's identity as PEM alone"
)]
#[path = "driver/pki.rs"]
mod pki;
#[cfg(target_os = "linux")]
#[path = "update_hook/scenarios.rs"]
mod scenarios;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the black-box driver's module; this driver uses its Files and Server alone"
)]
#[path = "driver/server.rs"]
mod server;
#[cfg(target_os = "linux")]
#[allow(
    dead_code,
    reason = "the stand-ins' module; this driver uses the hanging one alone"
)]
#[path = "driver/stub.rs"]
mod stub;
#[cfg(target_os = "linux")]
#[path = "update_hook/unit.rs"]
mod unit;

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-blackbox-update-hook: usage: js-blackbox-update-hook ROOT (an absolute path); the black-box test is the Buck2 target //crates/js-blackbox:update_hook, run with `buck2 test` on the build farm";

fn main() -> ExitCode {
    let mut argv = std::env::args();
    let name = argv.next().unwrap_or_default();
    let args: Vec<String> = argv.collect();
    #[cfg(target_os = "linux")]
    if std::path::Path::new(&name)
        .file_name()
        .is_some_and(|n| n == "systemctl")
    {
        return unit::stand_in(&args);
    }
    #[cfg(not(target_os = "linux"))]
    let _ = name;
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
    eprintln!("js-blackbox-update-hook: the black-box test runs on Linux only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(root: &std::path::Path) -> ExitCode {
    // The driver's own program, which the stand-in of systemd is a copy of; read before the
    // namespaces, which change nothing of it.
    let program = std::env::current_exe().expect("the driver's own program");
    // First, while the driver has one thread: the namespaces.
    namespace::enter();
    scenarios::run(root, &program)
}
