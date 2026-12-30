//! The driver of the black-box test `//crates/js-server-blackbox:recorded` of the released
//! js-lease-server's placement (a buildrules `blackbox_test`, BUCK beside Cargo.toml): the program
//! the blackbox runner runs once it has unpacked the released server and a Postgres onto the build
//! farm's base image, with the root they were put onto (`/` on the farm) as its one argument. The
//! test is its exit status. Its scenario is `driver/recorded.rs`; what it shares with
//! `js-server-blackbox-placer` and `js-server-blackbox-restart` is in `driver/` (`entry.rs`
//! says what the driver does).
//!
//! It is a `[[bin]]` (Cargo.toml) and not a test target because buildrules compiles every test
//! target with libtest's harness, whose `main` would take the root for a test name filter. It is
//! not shipped, and nothing but the runner calls it: any other command line is refused.

use std::process::ExitCode;

#[cfg(target_os = "linux")]
#[path = "driver/entry.rs"]
mod entry;
#[cfg(target_os = "linux")]
#[path = "driver/host.rs"]
mod host;
#[cfg(target_os = "linux")]
#[path = "driver/jobs.rs"]
mod jobs;
#[cfg(target_os = "linux")]
#[path = "driver/pki.rs"]
mod pki;
#[cfg(target_os = "linux")]
#[path = "driver/placer.rs"]
mod placer;
#[cfg(target_os = "linux")]
#[path = "driver/postgres.rs"]
mod postgres;
#[cfg(target_os = "linux")]
#[path = "driver/recorded.rs"]
mod recorded;
#[cfg(target_os = "linux")]
#[path = "driver/restart.rs"]
mod restart;
#[cfg(target_os = "linux")]
#[path = "driver/rig.rs"]
mod rig;
#[cfg(target_os = "linux")]
#[path = "driver/server.rs"]
mod server;
#[cfg(target_os = "linux")]
#[path = "driver/stand_in.rs"]
mod stand_in;

fn main() -> ExitCode {
    drive("recorded")
}

#[cfg(not(target_os = "linux"))]
fn drive(_scenario: &str) -> ExitCode {
    eprintln!("js-server-blackbox-recorded: the black-box tests run on Linux only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(scenario: &str) -> ExitCode {
    entry::main(scenario)
}
