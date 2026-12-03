//! `stop_all` on the command line: one `stop` call for every container, so the containers
//! share one grace, and a stop of each alone with no grace when that call fails.

use std::time::Duration;

use js_agent::lifecycle::{Exit, RunHandle, Runtime, Status};

use super::super::{docker, open};
use super::{start, strings};

fn killed() -> Result<Status, js_agent::lifecycle::RuntimeError> {
    Ok(Status::Exited(Exit {
        code: 137,
        oom_killed: false,
    }))
}

/// Asserts that several containers are stopped by one `stop` call that names them all after
/// the dashes, with the grace rounded up to whole seconds, and that each answers on its own.
/// It catches a stop of every job that gives each its own grace, one call after another,
/// so that the graces add up past the server's silence limit.
#[test]
fn one_stop_call_names_every_container_and_gives_them_one_grace() {
    let world = docker();
    let mut rt = open(&world);
    let ids = [
        start(&mut rt, &world, "r1"),
        start(&mut rt, &world, "r2"),
        start(&mut rt, &world, "r3"),
    ];
    let answers = rt.stop_all(&ids, Duration::from_millis(1500));
    assert_eq!(answers, [Ok(()), Ok(()), Ok(())]);
    assert_eq!(
        world.calls_of("stop"),
        [strings(&[
            "stop", "--time", "2", "--", &ids[0].0, &ids[1].0, &ids[2].0
        ])]
    );
    for id in &ids {
        assert_eq!(rt.poll(id), killed());
    }
}

/// Asserts that when the one call fails because a container of the list is gone, each
/// container is then stopped alone with no grace, and neither the gone one nor the one the
/// call stopped is a failure. It catches a failed call taken as the failure of every job,
/// and a second round that gives each job a grace of its own again.
#[test]
fn a_failed_call_stops_each_container_alone_with_no_grace() {
    let world = docker();
    let mut rt = open(&world);
    let ids = [start(&mut rt, &world, "r1"), start(&mut rt, &world, "r2")];
    world.vanish("r2");
    let answers = rt.stop_all(&ids, Duration::from_secs(10));
    assert_eq!(answers, [Ok(()), Ok(())]);
    assert_eq!(
        world.calls_of("stop"),
        [
            strings(&["stop", "--time", "10", "--", &ids[0].0, &ids[1].0]),
            strings(&["stop", "--time", "0", "--", &ids[0].0]),
            strings(&["stop", "--time", "0", "--", &ids[1].0]),
        ]
    );
    assert_eq!(rt.poll(&ids[0]), killed());
}

/// Asserts that a container that is still there and cannot be stopped alone either is the
/// one failure, under its own id, and the others are not. It catches an answer given to the
/// wrong job.
#[test]
fn a_container_that_cannot_be_stopped_is_the_only_failure() {
    let world = docker();
    let mut rt = open(&world);
    let ids = [start(&mut rt, &world, "r1"), start(&mut rt, &world, "r2")];
    world.fail("stop", 2);
    let answers = rt.stop_all(&ids, Duration::from_secs(1));
    assert_eq!(
        answers[0].as_ref().unwrap_err().0,
        "stop: /bin/sh: exit status: 1"
    );
    assert_eq!(answers[1], Ok(()));
    assert_eq!(world.calls_of("stop").len(), 3);
    assert_eq!(rt.poll(&ids[1]), killed());
}

/// Asserts that an id that is not a container id is refused under its own place and left
/// out of the call, and that a list with no container id makes no call at all, nor does an
/// empty list. It catches a malformed id handed to the engine, where it could name an
/// option or another container.
#[test]
fn an_id_that_is_not_a_container_id_is_refused_and_left_out() {
    let world = docker();
    let mut rt = open(&world);
    let bad = RunHandle("x".to_owned());
    let answers = rt.stop_all(std::slice::from_ref(&bad), Duration::from_secs(1));
    assert_eq!(answers.len(), 1);
    assert_eq!(answers[0].as_ref().unwrap_err().0, "not a container id");
    assert!(rt.stop_all(&[], Duration::from_secs(1)).is_empty());
    assert!(world.calls_of("stop").is_empty());

    let good = start(&mut rt, &world, "r1");
    let missing = RunHandle(format!("{:064x}", 4096));
    let answers = rt.stop_all(
        &[bad.clone(), good.clone(), missing.clone()],
        Duration::from_secs(1),
    );
    assert_eq!(answers[0].as_ref().unwrap_err().0, "not a container id");
    assert_eq!(answers[1..], [Ok(()), Ok(())]);
    assert_eq!(
        world.calls_of("stop"),
        [
            strings(&["stop", "--time", "1", "--", &good.0, &missing.0]),
            strings(&["stop", "--time", "0", "--", &good.0]),
            strings(&["stop", "--time", "0", "--", &missing.0]),
        ]
    );
}
