//! The nice a native job runs at, for real, as root: the test process stands in for the agent,
//! which runs at nice -10 (its plist's `Nice`), and every process of the run's account (the
//! supervisor, which inherited -10, and the job it starts) runs at 0, behind the agent.

use std::fs;
use std::os::unix::fs::MetadataExt as _;
use std::process::Command;
use std::time::Duration;

use js_agent::lifecycle::Runtime as _;
use rustix::process::{Pid, getpriority_process, setpriority_process};

use super::{fixture, home_of, runtime, settle, spec, wait_for_processes};

/// This process at a nice of its own until dropped, when it is put back at 0, so a failed
/// assertion leaves no later test of the binary running at the agent's nice.
struct Niced;

impl Niced {
    fn at(nice: i32) -> Self {
        setpriority_process(None, nice).unwrap();
        Self
    }
}

impl Drop for Niced {
    fn drop(&mut self) {
        let _ = setpriority_process(None, 0);
    }
}

/// The nice of every process of `uid`, read with `getpriority` from outside the job's profile;
/// `ps` only lists the processes and their owners.
fn nices_of(uid: u32) -> Vec<i32> {
    let out = Command::new("/bin/ps")
        .args(["-A", "-o", "uid=,pid="])
        .output()
        .unwrap();
    String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .filter_map(|line| {
            let mut words = line.split_whitespace();
            let who: u32 = words.next()?.parse().ok()?;
            let pid = Pid::from_raw(words.next()?.parse().ok()?)?;
            // A process that ended since the listing is skipped; the count is asserted.
            (who == uid).then(|| getpriority_process(Some(pid)).ok())?
        })
        .collect()
}

/// Asserts that a job started by an agent at nice -10 runs at 0, and so do its supervisor and the
/// job's own children: a shell with a sleep in the background is three processes of the run's
/// account, each at 0. Catches a supervisor that passes the agent's nice on to the job (the job
/// would then run as far ahead of other jobs as the agent, and the agent would gain nothing on
/// it), which only root can show: no other user may run at a nice below 0.
#[test]
#[ignore = "needs root and creates users"]
fn a_job_runs_at_nice_zero_behind_an_agent_at_minus_ten() {
    let fixture = fixture();
    let _agent = Niced::at(-10);
    assert_eq!(getpriority_process(None).unwrap(), -10, "the agent's nice");
    let mut rt = runtime(fixture);
    let id = rt
        .create_and_start(&spec(
            fixture,
            "nice",
            "/bin/sh",
            &["-c", "/bin/sleep 600 & wait"],
        ))
        .unwrap();
    let uid = fs::metadata(home_of(fixture)).unwrap().uid();
    wait_for_processes(uid, 3);
    let nices = nices_of(uid);
    rt.stop(&id, Duration::ZERO).unwrap();
    settle(&mut rt, &id);
    rt.remove(&id).unwrap();
    assert_eq!(nices, [0, 0, 0]);
}
