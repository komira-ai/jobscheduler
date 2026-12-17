//! What the drivers of the black-box tests of the released js-lease-server's placement do
//! (`js-server-blackbox-placer` and `js-server-blackbox-restart`, tests/bin/placer.rs and
//! restart.rs): given the root the blackbox runner unpacked the released server and a Postgres
//! onto, start the Postgres, start the server as a child process with the control host's command
//! line (js-blackbox's `farm/js-server.args`) over it, play three stand-in agents on the agent wire
//! (stand_in.rs), submit jobs on the job service's gateway (jobs.rs), read the server's metrics,
//! and run the scenario. What passes is decided by the library (`js_server_blackbox`). A failure
//! says, besides why, the server's and the store's last log lines and how long the driver's
//! cgroup, which holds both, waited for memory while the scenario ran (`js_server_blackbox::stall`).

use std::path::Path;
use std::process::ExitCode;

use crate::rig::Rig;

/// Runs `scenario` (`placer` or `restart`) against the server under the root the command line
/// names, and says `PASS` or `FAIL`: the test is the exit status.
pub fn main(scenario: &str) -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [root] = args.as_slice() else {
        eprintln!(
            "js-server-blackbox-{scenario}: usage: js-server-blackbox-{scenario} ROOT (an absolute path); the black-box test is the Buck2 target //crates/js-server-blackbox:{scenario}, run with `buck2 test` on the build farm"
        );
        return ExitCode::from(2);
    };
    if !root.starts_with('/') {
        eprintln!("js-server-blackbox-{scenario}: ROOT must be an absolute path, not {root:?}");
        return ExitCode::from(2);
    }
    let scratch = js_testkit::dir::TestDir::under(std::env::temp_dir(), "js-server-blackbox");
    let memory_at_start = crate::host::own_memory();
    let mut rig = Rig::start(Path::new(root), scratch.path());
    let verdict = match scenario {
        "placer" => crate::placer::run(&mut rig),
        _ => crate::restart::run(&mut rig),
    };
    match verdict {
        Ok(()) => {
            println!("PASS {scenario}");
            ExitCode::SUCCESS
        }
        Err(why) => {
            let memory = match (memory_at_start, crate::host::own_memory()) {
                (Ok(start), Ok(now)) => now.since(&start),
                (Err(e), _) | (_, Err(e)) => format!("the driver's cgroup's memory: not read: {e}"),
            };
            println!(
                "FAIL {scenario}: {why}\n{memory}\n{}\n{}",
                rig.server.log(),
                rig.postgres.log()
            );
            ExitCode::FAILURE
        }
    }
}
