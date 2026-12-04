//! The driver of the black-box contract tests of the released js-lease-server's placement: the
//! program the Buck2 targets `//crates/js-server-blackbox:placer` and
//! `//crates/js-server-blackbox:restart` (buildrules `blackbox_test`s, BUCK beside Cargo.toml) run
//! once the blackbox runner has unpacked the released server and a Postgres onto the build farm's
//! base image. The runner calls it with the scenario the target names and the root the packages
//! were put onto (`/` on the farm); the test is its exit status.
//!
//! The driver drives the released server only from outside: it starts the program the package put
//! under the root as a child process, with the control host's command line (js-blackbox's
//! `farm/js-server.args`) over a Postgres it starts beside it, plays three stand-in agents on the
//! agent wire (stand_in.rs), submits jobs on the job service's gateway (jobs.rs), and reads the
//! server's metrics. What passes is decided by the library (`js_server_blackbox`).
//!
//! It is a `[[bin]]` (Cargo.toml) and not a test target because buildrules compiles every test
//! target with libtest's harness, whose `main` would take the arguments for a test name filter.
//! It is not shipped, and nothing but the runner calls it: any other command line is refused.

use std::process::ExitCode;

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

/// What a run that is not the blackbox runner's says.
const NOT_THE_RUNNER: &str = "js-server-blackbox-driver: usage: js-server-blackbox-driver placer|restart ROOT (an absolute path); the black-box tests are the Buck2 targets //crates/js-server-blackbox:placer and :restart, run with `buck2 test` on the build farm";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.as_slice() {
        [scenario, root]
            if root.starts_with('/') && matches!(scenario.as_str(), "placer" | "restart") =>
        {
            drive(scenario, std::path::Path::new(root))
        }
        _ => {
            eprintln!("{NOT_THE_RUNNER}");
            ExitCode::from(2)
        }
    }
}

#[cfg(not(target_os = "linux"))]
fn drive(_scenario: &str, _root: &std::path::Path) -> ExitCode {
    eprintln!("js-server-blackbox-driver: the black-box tests run on Linux only");
    ExitCode::FAILURE
}

#[cfg(target_os = "linux")]
fn drive(scenario: &str, root: &std::path::Path) -> ExitCode {
    let scratch = js_testkit::dir::TestDir::under(std::env::temp_dir(), "js-server-blackbox");
    let mut rig = rig::Rig::start(root, scratch.path());
    let verdict = match scenario {
        "placer" => placer::run(&mut rig),
        _ => restart::run(&mut rig),
    };
    match verdict {
        Ok(()) => {
            println!("PASS {scenario}");
            ExitCode::SUCCESS
        }
        Err(why) => {
            println!("FAIL {scenario}: {why}\n{}", rig.server.log());
            ExitCode::FAILURE
        }
    }
}
