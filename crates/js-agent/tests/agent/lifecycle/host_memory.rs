//! A job the kernel's OOM killer ended for its host's memory, through the lifecycle: its result
//! is a plain failure with its exit status and says so (`host_memory`), which the server reads
//! to run the job again on another host (`docs/design/memory-over-time.md`, build step 1a); a
//! job that failed or was stopped another way never says it; and the flag is kept with the
//! result in the state root across a restart.

use std::fs;

use js_agent_wire::{Command, Outcome};
use serde_json::Value;

use super::per_job::{job_start, listing, start};
use super::{Harness, names};

/// Proves that a job whose runtime says its host's memory killed it is listed with a `failed`
/// result, its exit status 137 and `host_memory` set; that a job that exited 137 without it,
/// and a job the server stopped while its runtime said so, are listed without it (the stop,
/// not the host, ended the second); that the flag is written with the held result and read
/// back after a restart; and that a held result an earlier release wrote, without the key,
/// reads back without the flag. Catches a host-memory kill reported as a plain failure (the
/// server would fail the job for its host's fault), a flag on a result the agent's own stop
/// ended, and a flag lost on a restart.
#[test]
fn a_kill_for_host_memory_is_listed_failed_with_the_flag_and_kept_across_a_restart() {
    let mut h = Harness::new("host-memory");
    for job_id in ["j1", "j2", "j3"] {
        assert_eq!(
            names(&h.apply(vec![job_start(start(job_id))])),
            [format!("started {job_id}")]
        );
    }
    h.fake.kill_for_host_memory("j1");
    h.fake.exit("j1", 137);
    h.fake.exit("j2", 137);
    h.fake.kill_for_host_memory("j3");
    h.apply(vec![Command::JobStop {
        job_id: "j3".to_owned(),
        reason: None,
    }]);
    let events = names(&h.life.step());
    for job_id in ["j1", "j2", "j3"] {
        assert!(events.contains(&format!("result {job_id}")), "{events:?}");
    }

    let killed = listing(&h, "j1").result.expect("a result");
    assert_eq!(
        (killed.outcome, killed.exit_code),
        (Outcome::Failed, Some(137))
    );
    assert!(killed.host_memory, "the host's memory killed j1");
    let plain = listing(&h, "j2").result.expect("a result");
    assert_eq!(
        (plain.outcome, plain.exit_code),
        (Outcome::Failed, Some(137))
    );
    assert!(!plain.host_memory, "j2 exited 137 by itself");
    let stopped = listing(&h, "j3").result.expect("a result");
    assert_eq!(stopped.outcome, Outcome::Killed);
    assert!(!stopped.host_memory, "a stop ended j3");

    let file = h.dir.path("state").join("held").join("j1.json");
    let mut stored: Value = serde_json::from_str(&fs::read_to_string(&file).unwrap()).unwrap();
    assert_eq!(stored["host_memory"], true);
    let other = h.dir.path("state").join("held").join("j2.json");
    let other: Value = serde_json::from_str(&fs::read_to_string(&other).unwrap()).unwrap();
    assert!(other.get("host_memory").is_none(), "{other}");

    h.restart().expect("restarted");
    let kept = listing(&h, "j1").result.expect("the result is held");
    assert_eq!((kept.outcome, kept.exit_code), (Outcome::Failed, Some(137)));
    assert!(kept.host_memory, "the flag survives the restart");

    // The file of an earlier release has no flag, and is read back without it.
    stored.as_object_mut().unwrap().remove("host_memory");
    fs::write(&file, stored.to_string()).unwrap();
    h.restart().expect("restarted on the earlier file");
    let earlier = listing(&h, "j1").result.expect("the result is held");
    assert_eq!(earlier.outcome, Outcome::Failed);
    assert!(
        !earlier.host_memory,
        "an earlier release's file has no flag"
    );
}
