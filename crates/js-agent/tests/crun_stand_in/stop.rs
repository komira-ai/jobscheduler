//! Stopping, killing and removing a container that runs, and removals that fail.

use std::os::unix::fs::PermissionsExt as _;
use std::sync::Arc;
use std::time::Duration;

use js_agent::crun::Hooks;

use js_agent::lifecycle::{Exit, RunHandle, Runtime, Status};

use crate::node::{LONG, NoImages, Node};

/// Stages the run `run`, starts it once it can say it is up, and waits for that.
fn started_and_up(node: &Node, runtime: &mut js_agent::crun::CrunRuntime, run: &str) -> RunHandle {
    let id = runtime.stage(&node.spec(run)).expect("staged");
    node.pipe(&id.0);
    runtime.start_staged(&id).expect("started");
    node.up(&id);
    id
}

fn exited(code: i32) -> Status {
    Status::Exited(Exit {
        code,
        oom_killed: false,
    })
}

/// Proves a stop sends SIGTERM first: a job that handles it and exits when it comes ends
/// with its own status (143 here, the status of the stand-in's handler) within a grace no
/// test waits out, a second stop of what has ended is nothing, a running container names
/// its container cgroup once `crun` has made it and none once it ended. Catches a stop
/// that kills at once, or waits the grace out.
#[test]
fn a_stop_gives_a_job_that_handles_sigterm_the_chance_to_end() {
    let node = Node::new("stop-term");
    let mut runtime = node.open();
    let id = started_and_up(&node, &mut runtime, "r1-hold");
    let ctr = node.cgroup_of(&id.0).join("ctr");
    assert_eq!(runtime.cgroup(&id), None);
    assert_eq!(runtime.poll(&id), Ok(Status::Running));
    assert!(!runtime.supports_gpus());
    std::fs::create_dir(&ctr).expect("the container's cgroup");
    assert_eq!(runtime.cgroup(&id), Some(ctr));
    assert_eq!(runtime.list_labelled().expect("lists")[0].running_ms, 0);
    assert_eq!(runtime.stop(&id, LONG), Ok(()));
    assert_eq!(runtime.stop(&id, LONG), Ok(()));
    assert_eq!(runtime.poll(&id), Ok(exited(143)));
    assert_eq!(runtime.cgroup(&id), None);
    assert_eq!(runtime.stop(&id, LONG), Ok(()));
    assert_eq!(runtime.remove(&id), Ok(()));
    assert_eq!(runtime.stop(&id, LONG), Ok(()));
}

/// Proves the kill when the grace is spent: a job that ignores SIGTERM and holds until the
/// lease's `cgroup.kill` is written is stopped with a grace of zero, the runtime writes
/// that file, and the container ends with 137. Catches a stop that returns with the job
/// still running.
#[test]
fn a_job_that_ignores_sigterm_is_ended_through_the_lease_cgroup() {
    let node = Node::new("stop-kill");
    let mut runtime = node.open();
    let id = started_and_up(&node, &mut runtime, "r2-stubborn");
    assert_eq!(runtime.stop(&id, std::time::Duration::ZERO), Ok(()));
    assert_eq!(runtime.poll(&id), Ok(exited(137)));
    assert_eq!(runtime.remove(&id), Ok(()));
}

/// Proves a `crun kill` that never answers does not stall the stop: with the call limit
/// given as zero the hung `crun` is given up at once, the grace (zero) is spent, and the
/// lease's `cgroup.kill` ends the job with 137. Catches a stop that waits on a hung `crun`
/// for ever, and one that gives up on the job when the signal could not be sent.
#[test]
fn a_crun_kill_that_hangs_is_given_up_and_the_job_ended_through_the_cgroup() {
    let node = Node::new("stop-hung-kill");
    let hooks = Hooks {
        call_limit: Duration::ZERO,
        ..Node::hooks(LONG, LONG)
    };
    let mut runtime = node.open_with(hooks, Arc::new(NoImages));
    let id = started_and_up(&node, &mut runtime, "r9-killhang");
    assert_eq!(runtime.stop(&id, Duration::ZERO), Ok(()));
    assert_eq!(runtime.poll(&id), Ok(exited(137)));
    assert_eq!(runtime.remove(&id), Ok(()));
}

/// Proves a stop that cannot end the job is an error, not a success: a job that is not
/// ended by the kill within the wait (given as zero) fails the stop saying it still runs;
/// removing it then ends it by force, and the lease is gone. Catches a stop that reports an
/// ended job that runs, and a removal that waits for ever.
#[test]
fn a_job_the_kill_does_not_end_fails_the_stop_and_is_ended_by_force_on_removal() {
    let node = Node::new("stop-stuck");
    let mut runtime = node.open_impatient();
    let id = started_and_up(&node, &mut runtime, "r3-stuck");
    let why = runtime
        .stop(&id, std::time::Duration::ZERO)
        .expect_err("still runs");
    assert!(why.to_string().contains("still runs"), "{why}");
    assert_eq!(runtime.remove(&id), Ok(()));
    assert_eq!(runtime.poll(&id), Ok(Status::Gone));
    assert!(!node.lease_of(&id.0).exists());
}

/// Proves a stop whose kill cannot be written (the lease's cgroup is gone) is an error
/// naming the cgroup, and that removing the run still works. Catches a stop that says it
/// stopped a job it could not signal.
#[test]
fn a_kill_that_cannot_be_written_fails_the_stop() {
    let node = Node::new("stop-no-cgroup");
    let mut runtime = node.open_impatient();
    let id = started_and_up(&node, &mut runtime, "r4-stuck");
    std::fs::remove_dir_all(node.cgroup_of(&id.0)).expect("remove the cgroup");
    let why = runtime
        .stop(&id, std::time::Duration::ZERO)
        .expect_err("not killed");
    assert!(why.to_string().contains("kill the lease's cgroup"), "{why}");
    assert_eq!(runtime.remove(&id), Ok(()));
}

/// Proves a removal that fails keeps the container, so that it is tried again: `crun` that
/// cannot delete it (the node has a file `delete-fails`), and a lease directory that cannot
/// be removed (its parent is not writable) each fail with their reason, the container is
/// still listed, and the removal succeeds once the cause is gone. Catches a container
/// forgotten while its files are still on the disk.
#[test]
fn a_removal_that_fails_leaves_the_container_to_be_removed_again() {
    let node = Node::new("stop-removal");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r5-exit"))
        .expect("started");
    runtime.wait_ended(&id);

    let marker = node.dir.join("delete-fails");
    std::fs::write(&marker, b"").expect("marker");
    let why = runtime.remove(&id).expect_err("not deleted");
    assert!(why.to_string().contains("delete the container"), "{why}");
    std::fs::remove_file(&marker).expect("marker");

    let readable = std::fs::Permissions::from_mode(0o555);
    std::fs::set_permissions(&node.scratch, readable).expect("mode");
    let why = runtime.remove(&id).expect_err("not removed");
    assert!(
        why.to_string().contains("remove the lease directory"),
        "{why}"
    );
    assert_eq!(runtime.list_labelled().expect("lists").len(), 1);
    std::fs::set_permissions(&node.scratch, std::fs::Permissions::from_mode(0o755)).expect("mode");
    assert_eq!(runtime.remove(&id), Ok(()));
    assert!(runtime.list_labelled().expect("lists").is_empty());
}

/// Proves a removal whose job's temporary directory cannot be removed (a directory in it the
/// agent cannot write) fails with that reason and keeps the container listed, so that it is
/// tried again, and succeeds once the cause is gone, leaving no temporary directory. Catches a
/// container forgotten while its job's `/tmp` is still on the disk.
#[test]
fn a_tmp_directory_that_cannot_be_removed_leaves_the_container_to_be_removed_again() {
    let node = Node::new("stop-tmp-removal");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r6-exit"))
        .expect("started");
    runtime.wait_ended(&id);
    let tmp = node
        .lease_of(&id.0)
        .with_file_name(format!(".tmp-{}", id.0));
    let inside = tmp.join("tmp");
    std::fs::write(inside.join("left"), b"what the job wrote").expect("a file");
    std::fs::set_permissions(&inside, std::fs::Permissions::from_mode(0o555)).expect("mode");
    let why = runtime.remove(&id).expect_err("not removed");
    assert!(
        why.to_string()
            .contains("remove the job's temporary directory"),
        "{why}"
    );
    assert_eq!(runtime.list_labelled().expect("lists").len(), 1);
    std::fs::set_permissions(&inside, std::fs::Permissions::from_mode(0o755)).expect("mode");
    assert_eq!(runtime.remove(&id), Ok(()));
    assert!(!tmp.exists());
    assert!(runtime.list_labelled().expect("lists").is_empty());
}

/// Proves removing a container that still runs ends it first: a job that holds until the
/// lease's `cgroup.kill` is written is removed without a stop, the kill ends it within the
/// wait, and nothing of the lease is left. Catches a removal that leaves a process behind
/// or waits for one.
#[test]
fn removing_a_run_that_runs_kills_it_first() {
    let node = Node::new("stop-remove-running");
    let mut runtime = node.open();
    let id = started_and_up(&node, &mut runtime, "r6-stubborn");
    assert_eq!(runtime.remove(&id), Ok(()));
    assert_eq!(runtime.poll(&id), Ok(Status::Gone));
    assert!(!node.lease_of(&id.0).exists());
}

/// Proves a cgroup that cannot be removed (a container cgroup with something left in it)
/// fails the removal saying so and keeps the container, which is removed once the cgroup
/// can be. Catches a lease forgotten while a cgroup is left.
#[test]
fn a_cgroup_that_cannot_be_removed_keeps_the_container() {
    let node = Node::new("stop-cgroup-left");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r7-exit"))
        .expect("started");
    runtime.wait_ended(&id);
    let stray = node.cgroup_of(&id.0).join("ctr");
    std::fs::create_dir(&stray).expect("a container cgroup");
    std::fs::write(stray.join("stray"), b"").expect("something left");
    let why = runtime.remove(&id).expect_err("not removed");
    assert!(
        why.to_string().contains("remove the lease's cgroup"),
        "{why}"
    );
    assert_eq!(runtime.list_labelled().expect("lists").len(), 1);
    std::fs::remove_file(stray.join("stray")).expect("clear");
    assert_eq!(runtime.remove(&id), Ok(()));
}

/// Proves a lease directory that is already gone is no failure of the removal: the rest of
/// the lease is removed and the container forgotten. Catches a removal that cannot finish
/// because something else removed a directory first.
#[test]
fn a_lease_directory_that_is_already_gone_does_not_fail_the_removal() {
    let node = Node::new("stop-dir-gone");
    let mut runtime = node.open();
    let id = runtime
        .create_and_start(&node.spec("r8-exit"))
        .expect("started");
    runtime.wait_ended(&id);
    std::fs::remove_dir_all(node.lease_of(&id.0)).expect("remove the lease directory");
    assert_eq!(runtime.remove(&id), Ok(()));
    assert!(runtime.list_labelled().expect("lists").is_empty());
}

/// Proves `stop_all` sends SIGTERM to every container and waits for all of them under the one
/// grace: two jobs that handle SIGTERM both end with their own status (143), the answer is
/// a success for each, and nothing is killed. Catches a batch that leaves a container out, and
/// one that kills what would have ended on its own.
#[test]
fn stop_all_lets_every_job_that_handles_sigterm_end_within_the_one_grace() {
    let node = Node::new("stop-all-term");
    let mut runtime = node.open();
    let first = started_and_up(&node, &mut runtime, "t1-hold");
    let second = started_and_up(&node, &mut runtime, "t2-hold");
    let ids = [first.clone(), second.clone()];
    assert_eq!(runtime.stop_all(&ids, LONG), [Ok(()), Ok(())]);
    assert_eq!(runtime.poll(&first), Ok(exited(143)));
    assert_eq!(runtime.poll(&second), Ok(exited(143)));
    assert_eq!(runtime.remove(&first), Ok(()));
    assert_eq!(runtime.remove(&second), Ok(()));
}

/// Proves `stop_all` kills every job that ignores SIGTERM through its own lease cgroup once the
/// grace is spent: two jobs that hold until `cgroup.kill` is written are stopped with a grace
/// of zero, both answer a success and both end with 137. Catches a batch that kills the first
/// survivor and returns, and one that leaves a survivor running.
#[test]
fn stop_all_kills_every_job_that_ignores_sigterm_through_its_lease_cgroup() {
    let node = Node::new("stop-all-kill");
    let mut runtime = node.open();
    let first = started_and_up(&node, &mut runtime, "k1-stubborn");
    let second = started_and_up(&node, &mut runtime, "k2-stubborn");
    let ids = [first.clone(), second.clone()];
    assert_eq!(runtime.stop_all(&ids, Duration::ZERO), [Ok(()), Ok(())]);
    assert_eq!(runtime.poll(&first), Ok(exited(137)));
    assert_eq!(runtime.poll(&second), Ok(exited(137)));
    assert_eq!(runtime.remove(&first), Ok(()));
    assert_eq!(runtime.remove(&second), Ok(()));
}

/// Proves `stop_all` answers for each container on its own and touches only the ones asked:
/// a job killed through its cgroup, a job that ended already, a run made and not started, and
/// a handle the runtime does not hold each get their answer in the order given, and a job that
/// runs and was not named is still running. Catches a stop of a container that was not asked
/// for, and an answer for a container that is gone.
#[test]
fn stop_all_answers_for_each_container_and_stops_only_those_named() {
    let node = Node::new("stop-all-each");
    let mut runtime = node.open();
    let killed = started_and_up(&node, &mut runtime, "e1-stubborn");
    let other = started_and_up(&node, &mut runtime, "e3-stubborn");
    let ended = runtime
        .create_and_start(&node.spec("e4-exit"))
        .expect("started");
    runtime.wait_ended(&ended);
    let staged = runtime.stage(&node.spec("e5-hold")).expect("staged");
    let ids = [
        killed.clone(),
        ended,
        staged,
        RunHandle("js-nobody".to_owned()),
    ];
    let answers = runtime.stop_all(&ids, Duration::ZERO);
    assert_eq!(answers, [Ok(()), Ok(()), Ok(()), Ok(())]);
    assert_eq!(runtime.poll(&killed), Ok(exited(137)));
    assert_eq!(runtime.poll(&other), Ok(Status::Running));
    for id in [&killed, &other] {
        assert_eq!(runtime.remove(id), Ok(()));
    }
}

/// Proves a job whose kill cannot be written (its lease's cgroup is gone) fails its own
/// answer in a batch, naming the cgroup, while a job beside it that ended already answers
/// success, and that both are removed after. Catches an error that spreads to the other
/// answers, and a batch that says it stopped a job it could not signal.
#[test]
fn stop_all_fails_only_the_job_whose_kill_cannot_be_written() {
    let node = Node::new("stop-all-no-cgroup");
    let mut runtime = node.open_impatient();
    let no_cgroup = started_and_up(&node, &mut runtime, "n1-stuck");
    let ended = runtime
        .create_and_start(&node.spec("n2-exit"))
        .expect("started");
    runtime.wait_ended(&ended);
    std::fs::remove_dir_all(node.cgroup_of(&no_cgroup.0)).expect("remove the cgroup");
    let answers = runtime.stop_all(&[no_cgroup.clone(), ended.clone()], Duration::ZERO);
    let why = answers[0].as_ref().expect_err("not killed");
    assert!(why.to_string().contains("kill the lease's cgroup"), "{why}");
    assert_eq!(answers[1], Ok(()));
    for id in [&no_cgroup, &ended] {
        assert_eq!(runtime.remove(id), Ok(()));
    }
}

/// Proves a job the kill does not end fails its own answer in a batch, naming the run, once
/// the wait after the kill (given as zero) is spent, as the stop of one container does.
/// Catches a batch that reports a job that still runs as stopped.
#[test]
fn stop_all_fails_the_job_the_kill_does_not_end() {
    let node = Node::new("stop-all-stuck");
    let mut runtime = node.open_impatient();
    let id = started_and_up(&node, &mut runtime, "u1-stuck");
    let answers = runtime.stop_all(std::slice::from_ref(&id), Duration::ZERO);
    let why = answers[0].as_ref().expect_err("still runs");
    assert!(
        why.to_string().contains("still runs after its kill"),
        "{why}"
    );
    assert_eq!(runtime.remove(&id), Ok(()));
}
