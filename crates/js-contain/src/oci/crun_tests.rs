//! The tests of [`super`]: how `crun`'s exit status is read, the drop to the job user, the
//! failed `crun delete` and `crun kill` of a container whose state is gone, and the wait for a
//! path to go.

use std::cell::Cell;
use std::time::Duration;

use super::*;

/// Catches `crun`'s status being read as anything but a shell reads it: an exit code
/// as it is, a death by signal `n` as `128 + n` (what the OOM classification looks for
/// at 137), so a killed `crun` is not an exit 0.
#[test]
fn a_status_is_the_exit_code_or_128_plus_the_signal() {
    assert_eq!(code_of(ExitStatus::from_raw(3 << 8)), 3);
    assert_eq!(code_of(ExitStatus::from_raw(0)), 0);
    assert_eq!(code_of(ExitStatus::from_raw(9)), 137);
    assert_eq!(code_of(ExitStatus::from_raw(15)), 143);
}

/// Catches a `crun` that is aborted (its future dropped, which `Running::force` does
/// when the grace after `cgroup.kill` runs out) and is still there, alive or a
/// zombie, when the drop returns: the clean then ran `crun delete` beside a
/// `crun run` that had not been reaped. Each round polls `execute` once (which
/// spawns `sleep`, no timer: a zero timeout polls its future first), finds the new
/// child in the thread's `children` list, drops the future, and looks for the pid at
/// once. Rounds repeat so a child that dies fast enough on its own cannot hide a
/// driver that does not wait.
#[test]
fn a_dropped_crun_is_reaped_before_the_drop_returns() {
    let children = format!(
        "/proc/self/task/{}/children",
        rustix::thread::gettid().as_raw_nonzero()
    );
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("runtime");
    let mut seen = std::collections::HashSet::new();
    for round in 0..25 {
        let mut command = Command::new("sleep");
        command.arg("600");
        let spawner = KillOnDrop(Crun::new(PathBuf::from("sleep"), super::no_scrub, None));
        let mut run = Box::pin(spawner.execute(command));
        let polled =
            runtime.block_on(async { tokio::time::timeout(Duration::ZERO, &mut run).await });
        assert!(polled.is_err(), "round {round}: sleep 600 ended");
        let listed = std::fs::read_to_string(&children).expect("the thread's children");
        let new: Vec<_> = listed
            .split_whitespace()
            .filter(|p| seen.insert((*p).to_owned()))
            .collect();
        assert_eq!(
            new.len(),
            1,
            "round {round}: new children {new:?} of {listed:?}"
        );
        let pid = new[0];
        drop(run);
        assert!(
            !Path::new("/proc").join(pid).exists(),
            "round {round}: pid {pid} is still there after its future was dropped"
        );
    }
}

/// Catches a wait for a killed child that returns early or never returns: with the
/// limit passed it gives up on a child that still runs (and leaves it running), and
/// with room it returns once the killed child has been reaped.
#[test]
fn the_wait_for_a_child_is_bounded_and_ends_when_it_is_reaped() {
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("runtime");
    runtime.block_on(async {
        let mut child = Command::new("sleep").arg("600").spawn().expect("sleep");
        wait_exited(&mut child, Duration::from_millis(20));
        assert!(
            matches!(child.try_wait(), Ok(None)),
            "a child that was not killed is gone"
        );
        child.start_kill().expect("kill");
        wait_exited(&mut child, Duration::from_secs(30));
        assert!(
            matches!(child.try_wait(), Ok(Some(_))),
            "the killed child is not reaped"
        );
    });
}

/// Catches the caller's environment scrub missing from a path that starts a program:
/// the async spawner (`run`, `kill` and the helper run go through it, and the child
/// sees the change) and the blocking calls (`delete`, the blocking helper run). A
/// stand-in runtime that exits 0 is run by the blocking path.
#[test]
fn the_environment_scrub_is_applied_to_every_program_started() {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static CALLS: AtomicUsize = AtomicUsize::new(0);
    fn mark(command: &mut std::process::Command) {
        CALLS.fetch_add(1, Ordering::SeqCst);
        command.env("JS_SCRUBBED", "yes");
    }
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("runtime");
    let mut command = Command::new("printenv");
    command
        .arg("JS_SCRUBBED")
        .stdout(std::process::Stdio::piped());
    let (status, _, out, _) = runtime
        .block_on(KillOnDrop(Crun::new(PathBuf::from("printenv"), mark, None)).execute(command))
        .expect("printenv");
    assert!(status.success());
    assert_eq!(out, "yes\n", "the child did not see the scrub");
    assert_eq!(CALLS.load(Ordering::SeqCst), 1);

    let crun = Crun::new(PathBuf::from("true"), mark, None);
    let lease = crate::unit_dir("crun-scrub");
    crun.delete_blocking(&lease, "c").expect("true exits 0");
    assert_eq!(CALLS.load(Ordering::SeqCst), 2);
    crun.run_helper_blocking(&lease.join("state"), "h", &lease.join("bundle"))
        .expect("true exits 0");
    assert_eq!(CALLS.load(Ordering::SeqCst), 3);
    // The default changes nothing.
    let mut plain = std::process::Command::new("true");
    no_scrub(&mut plain);
    assert_eq!(plain.get_envs().count(), 0);
}

/// Catches a hung `crun` stalling its caller: a command that has not ended within the
/// limit (given as zero, so a `crun` that sleeps has not) is killed and fails saying so,
/// for the blocking calls; one that ends is read as before.
#[test]
fn a_crun_that_does_not_end_is_killed_and_fails() {
    let dir = crate::unit_dir("crun-hung");
    let lease: &Path = &dir;
    let run = |name: &str, body: &str, limit: Duration| {
        let program = lease.join(name);
        js_testkit::spawn::install_script(&program, body, "755");
        let crun = Crun::new(program, no_scrub, None);
        crun.stdout_within(lease, &["state", "c"], "state", limit)
    };
    let why = run("hung", "#!/bin/sh\nexec sleep 600\n", Duration::ZERO).expect_err("killed");
    assert!(why.contains("did not finish"), "{why}");
    // With a generous limit, a command that takes a moment still returns its output.
    let said = run(
        "slow",
        "#!/bin/sh\nsleep 0.3\necho done\n",
        Duration::from_secs(600),
    );
    assert_eq!(said.expect("it ends in time"), "done\n");
    let body = "#!/bin/sh\necho out\necho oops >&2\nexit 3\n";
    let why = run("quick", body, Duration::from_secs(600)).expect_err("exit 3");
    assert!(why.contains("oops"), "{why}");
    assert!(why.contains('3'), "{why}");
    // A program that is not there never starts: the call fails naming it.
    let absent = lease.join("absent");
    let crun = Crun::new(absent.clone(), no_scrub, None);
    let why = crun
        .stdout_within(lease, &["state", "c"], "state", Duration::from_secs(600))
        .expect_err("no such program");
    assert!(
        why.starts_with(&format!("run {}: ", absent.display())),
        "{why}"
    );
}

/// Catches a hung `crun` left running when the kernel refuses a handle on it
/// (`pidfd_open` failed): the child is killed and reaped at once, and the call returns an
/// error naming the failure, whatever the limit. The child holds the write end of a pipe
/// the test keeps the read end of, so the read ends only when the child is gone; and it
/// is gone before the call returns.
#[test]
fn a_crun_is_killed_and_the_call_fails_when_there_is_no_pidfd() {
    use std::io::Read as _;
    let (mut reader, writer) = std::io::pipe().expect("pipe");
    let child = {
        let mut command = std::process::Command::new("sleep");
        command.arg("600").stdout(writer);
        command.spawn().expect("sleep")
    };
    let refused = Err(rustix::io::Errno::MFILE);
    let why = output_within_by(child, Duration::from_secs(600), refused).expect_err("failed");
    assert!(why.to_string().contains("pidfd_open failed"), "{why}");
    let mut rest = Vec::new();
    reader
        .read_to_end(&mut rest)
        .expect("the pipe ends with the child");
}

/// Catches the privilege drop applied to a daemon that is not root, or without a job
/// user (`setresuid` would fail, or change nothing wanted), and the drop's environment:
/// only `PATH` (the id tools' directories) and `HOME=/`, never the daemon's own.
#[test]
fn the_job_drop_is_made_only_for_a_root_daemon_with_a_job_user() {
    let path = std::ffi::OsStr::new("/id/tools");
    assert!(JobDrop::new(None, Some(path), 0).is_none());
    assert!(JobDrop::new(Some((900, 900)), Some(path), 1000).is_none());
    assert!(JobDrop::new(Some((0, 0)), Some(path), 0).is_none());
    assert!(JobDrop::new(Some((0, 900)), Some(path), 0).is_none());
    assert!(JobDrop::new(Some((900, 0)), Some(path), 0).is_none());
    let drop = JobDrop::new(Some((900, 901)), Some(path), 0).expect("root with a job user");
    assert_eq!((drop.uid, drop.gid), (900, 901));

    let mut command = std::process::Command::new("true");
    command
        .env("XDG_RUNTIME_DIR", "/run/user/0")
        .env("TOKEN", "x");
    fn mark(command: &mut std::process::Command) {
        command.env("MARKED", "yes");
    }
    let launch = Launch {
        scrub: mark,
        job: Some(&drop),
    };
    launch.apply(&mut command);
    let envs: Vec<_> = command.get_envs().collect();
    assert_eq!(
        envs,
        [
            (
                std::ffi::OsStr::new("HOME"),
                Some(std::ffi::OsStr::new("/"))
            ),
            (std::ffi::OsStr::new("PATH"), Some(path)),
        ],
        "the caller's scrub runs first and env_clear leaves exactly the allowlist"
    );
    assert_eq!(command.get_current_dir(), Some(Path::new("/")));
}

/// Catches a backend that runs anything but the configured runtime path, or makes a
/// copy of it: a stand-in at a path of the test is run by `delete` and by the helper
/// run under exactly that path (`$0`), and no other file named `crun` is made beside
/// the lease or its state.
#[test]
fn the_configured_runtime_path_is_what_runs_and_no_copy_is_made() {
    let dir = crate::unit_dir("crun-path");
    let program = dir.join("my-runtime");
    let seen = dir.join("seen");
    js_testkit::spawn::install_script(
        &program,
        &format!("#!/bin/sh\necho \"$0\" >> {}\n", seen.display()),
        "755",
    );
    let crun = Crun::new(program.clone(), no_scrub, None);
    let lease = dir.join("lease");
    crun.delete_blocking(&lease, "c").expect("runs");
    crun.run_helper_blocking(&lease.join("state"), "h", &lease.join("bundle"))
        .expect("runs");
    let said = std::fs::read_to_string(&seen).expect("recorded");
    let path = program.display().to_string();
    assert_eq!(said, format!("{path}\n{path}\n"));
    let mut names: Vec<String> = std::fs::read_dir(&*dir)
        .expect("dir")
        .map(|e| e.expect("entry").file_name().to_string_lossy().into_owned())
        .collect();
    names.sort();
    assert_eq!(
        names,
        ["my-runtime", "seen"],
        "a copy or other file was made"
    );
}

/// Catches the drop's order and its stop at the first failure, with the real calls as an
/// ordinary user (setting one's own ids is allowed; another gid and `setgroups` are not
/// without privilege, so the failures are the kernel's): a failing `groups` ends it
/// before any id call (and no id changed), a gid that is not ours ends it before the uid,
/// and our own ids pass. Run as root, the "not ours" calls succeed, so each result is
/// compared with whether this process is root.
#[test]
fn the_drop_stops_at_the_first_failing_call() {
    let (uid, gid) = (
        rustix::process::getuid().as_raw(),
        rustix::process::getgid().as_raw(),
    );
    let root = uid == 0;
    let boom = || Err(std::io::Error::other("groups"));
    let failed = drop_ids(uid, gid + 1, boom).expect_err("groups first");
    assert_eq!(failed.to_string(), "groups");
    assert_eq!(rustix::process::getgid().as_raw(), gid);
    assert!(drop_ids(uid, gid, || Ok(())).is_ok());
    let other_gid = drop_ids(uid, gid + 1, || Ok(()));
    assert_eq!(other_gid.is_ok(), root);
    // The real `setgroups`, and the closure given to the child, as an ordinary user.
    assert_eq!(clear_groups().is_ok(), root);
    let job = JobDrop::new(Some((uid, gid)), None, 0).expect("root daemon");
    assert_eq!(job.in_child()().is_ok(), root);
}

/// Catches a failed `crun delete` taken for a success while the container's state is
/// still there (nothing was deleted, and the state is the lease's to keep until the
/// clean can remove it), one that fails when the state is already gone (the `crun run`
/// that owned it removed it first), and a success that is reported as a failure. A
/// stand-in runtime that exits 1 (or 0) is the `delete`.
#[test]
fn a_failed_delete_is_an_error_unless_the_state_is_gone() {
    let lease = crate::unit_dir("crun-delete");
    let fails = Crun::new(PathBuf::from("false"), no_scrub, None);
    let succeeds = Crun::new(PathBuf::from("true"), no_scrub, None);
    succeeds
        .delete_waiting(&lease, "c", Duration::ZERO)
        .expect("deleted");
    // Gone already: the failure lost the race to the run that owns the state.
    fails
        .delete_waiting(&lease, "c", Duration::ZERO)
        .expect("nothing left to delete");
    std::fs::create_dir_all(state_dir(&lease).join("c")).expect("state");
    let why = fails
        .delete_waiting(&lease, "c", Duration::ZERO)
        .expect_err("the state stays");
    assert!(why.starts_with("crun delete: "), "{why}");
}

/// Catches a terminate of a container that has already ended taken for a failure: a
/// `crun kill` that exits 1 while the container's state is gone (its `crun run` exited
/// and removed it, the status file first) is a success. Catches the other side too: the
/// same failure while the state is still there is an error that names the kill, a kill
/// that exits 0 is a success, and a `crun` that could not be started at all (a file that
/// is not executable) is an error whether or not the state is there. Stand-in runtimes
/// (`false`, `true`, a plain file) are the `kill`.
#[tokio::test]
async fn a_failed_kill_is_a_success_once_the_state_is_gone() {
    let lease = crate::unit_dir("crun-kill");
    let fails = Crun::new(PathBuf::from("false"), no_scrub, None);
    let succeeds = Crun::new(PathBuf::from("true"), no_scrub, None);
    let plain = lease.join("not-a-program");
    std::fs::write(&plain, "").expect("a plain file");
    let unstartable = Crun::new(plain, no_scrub, None);
    succeeds
        .kill_waiting(&lease, "c", 15, Duration::ZERO)
        .await
        .expect("signalled");
    fails
        .kill_waiting(&lease, "c", 15, Duration::ZERO)
        .await
        .expect("the container has ended");
    let why = unstartable
        .kill_waiting(&lease, "c", 15, Duration::ZERO)
        .await
        .expect_err("crun never ran");
    assert_eq!(why, "crun kill: Permission denied (os error 13)");
    std::fs::create_dir_all(state_dir(&lease).join("c")).expect("state");
    let why = fails
        .kill_waiting(&lease, "c", 15, Duration::ZERO)
        .await
        .expect_err("the state stays");
    assert_eq!(
        why,
        r#"crun kill: Runc command failed: status=exit status: 1, stdout="", stderr="""#
    );
    let why = unstartable
        .kill_waiting(&lease, "c", 15, Duration::ZERO)
        .await
        .expect_err("crun never ran");
    assert_eq!(why, "crun kill: Permission denied (os error 13)");
}

/// A stand-in `crun` for the kill of the container `c` of `lease`: each call appends its
/// arguments to the lease's `calls`, then runs `body`, in which `$state` is the
/// container's state directory.
fn kill_stand_in(lease: &Path, body: &str) -> Crun {
    let program = lease.join("crun-stand-in");
    let script = format!(
        "#!/bin/sh\necho \"$*\" >> '{}'\nstate='{}'\n{body}\n",
        lease.join("calls").display(),
        state_dir(lease).join("c").display()
    );
    js_testkit::spawn::install_script(&program, &script, "755");
    Crun::new(program, no_scrub, None)
}

/// How many times the stand-in of [`kill_stand_in`] was run, each run checked to be the
/// kill of `c` with signal 15.
fn kill_calls(lease: &Path) -> usize {
    let calls = std::fs::read_to_string(lease.join("calls")).unwrap_or_default();
    for call in calls.lines() {
        assert!(call.ends_with(" kill c 15"), "not the kill of c: {call}");
    }
    calls.lines().count()
}

/// The state directory of the container `c` of a new lease `name`, made, with its status
/// file when `recorded`.
fn lease_with_state(name: &str, recorded: bool) -> crate::test_dir::TestDir {
    let lease = crate::unit_dir(name);
    let state = state_dir(&lease).join("c");
    std::fs::create_dir_all(&state).expect("state");
    if recorded {
        std::fs::write(state.join(STATUS_FILE), "{}").expect("status");
    }
    lease
}

/// Catches a terminate that comes after a job is up but before `crun run` has recorded its
/// container (`crun run` writes the status file after the container's process has
/// started): the kill fails on the missing file, and the container, which runs, must still
/// get the signal. The stand-in refuses while there is no status file and writes it as it
/// refuses, as `crun run` does just after such a kill; the terminate is then a success
/// with the signal sent a second time, at the recorded container.
#[tokio::test]
async fn a_kill_before_the_container_is_recorded_reaches_it_once_it_is() {
    let lease = lease_with_state("crun-kill-unrecorded", false);
    let crun = kill_stand_in(
        &lease,
        "[ -e \"$state/status\" ] && exit 0\n: > \"$state/status\"\nexit 1",
    );
    crun.kill_waiting(&lease, "c", 15, Duration::ZERO)
        .await
        .expect("signalled once recorded");
    assert_eq!(kill_calls(&lease), 2);
}

/// Catches a failed kill sent again when nothing changed: the kill of a recorded container
/// that fails is an error after one call, and so is the kill of a container that stays
/// unrecorded (its state there, no status file).
#[tokio::test]
async fn a_failed_kill_is_not_sent_again_unless_the_container_was_recorded_since() {
    let refused = r#"crun kill: Runc command failed: status=exit status: 1, stdout="", stderr="""#;
    for recorded in [true, false] {
        let lease = lease_with_state(&format!("crun-kill-refused-{recorded}"), recorded);
        let crun = kill_stand_in(&lease, "exit 1");
        let why = crun
            .kill_waiting(&lease, "c", 15, Duration::ZERO)
            .await
            .expect_err("the state stays");
        assert_eq!(why, refused, "recorded {recorded}");
        assert_eq!(kill_calls(&lease), 1, "recorded {recorded}");
    }
}

/// Catches the second kill's failure mistaken in either direction: a container recorded
/// after the first kill that then ends before the second (its state removed) is a
/// success; one that stays recorded while the second kill fails is that kill's error (its
/// exit 3, not the first's 1); and
/// a `crun` that cannot be run for the second kill is an error naming that.
#[tokio::test]
async fn the_second_kill_of_a_container_recorded_since_is_judged_as_the_first() {
    let ends = lease_with_state("crun-kill-ends-between", false);
    let crun = kill_stand_in(
        &ends,
        "if [ -e \"$state/status\" ]; then rm -r \"$state\"; exit 1; fi\n\
         : > \"$state/status\"\nexit 1",
    );
    crun.kill_waiting(&ends, "c", 15, Duration::ZERO)
        .await
        .expect("ended between the kills");
    assert_eq!(kill_calls(&ends), 2);

    let stays = lease_with_state("crun-kill-stays", false);
    let crun = kill_stand_in(
        &stays,
        "[ -e \"$state/status\" ] && exit 3\n: > \"$state/status\"\nexit 1",
    );
    let why = crun
        .kill_waiting(&stays, "c", 15, Duration::ZERO)
        .await
        .expect_err("the state stays");
    assert_eq!(
        why,
        r#"crun kill: Runc command failed: status=exit status: 3, stdout="", stderr="""#
    );
    assert_eq!(kill_calls(&stays), 2);

    let unrunnable = lease_with_state("crun-kill-unrunnable", false);
    let crun = kill_stand_in(
        &unrunnable,
        ": > \"$state/status\"\nchmod 644 \"$0\"\nexit 1",
    );
    let why = crun
        .kill_waiting(&unrunnable, "c", 15, Duration::ZERO)
        .await
        .expect_err("crun cannot be run the second time");
    assert_eq!(why, "crun kill: Permission denied (os error 13)");
    assert_eq!(kill_calls(&unrunnable), 1);
}

/// The kill of a container that has ended, through [`Crun::kill`] and its own wait for
/// the state: nothing is there, so it is a success at once.
#[tokio::test]
async fn the_kill_of_an_ended_container_is_a_success() {
    let lease = crate::unit_dir("crun-kill-ended");
    let fails = Crun::new(PathBuf::from("false"), no_scrub, None);
    fails.kill(&lease, "c", 15).await.expect("ended");
}

/// A pause that counts its calls in `calls`.
fn counting(calls: &Cell<u32>) -> impl Fn() + '_ {
    move || calls.set(calls.get() + 1)
}

/// Catches a wait for a path that ends at the wrong time: an absent path is gone at
/// once, and a present one is not gone when the limit is zero.
#[test]
fn the_wait_for_a_path_to_go_ends_at_once_or_at_the_limit() {
    let dir = crate::unit_dir("crun-gone");
    let path = dir.join("state");
    assert!(wait_gone(&path, Duration::ZERO));
    std::fs::create_dir(&path).expect("mkdir");
    assert!(!wait_gone(&path, Duration::ZERO));
}

/// Catches a wait that does not look again after a pause: the path goes during the
/// first pause, and the wait returns true after exactly that one pause.
#[test]
fn the_wait_for_a_path_sees_it_go_after_a_pause() {
    let dir = crate::unit_dir("crun-gone-after-pause");
    let path = dir.join("state");
    std::fs::create_dir(&path).expect("mkdir");
    let pauses = Cell::new(0);
    let gone = wait_gone_by(&path, Duration::from_secs(60), &Instant::now, &|| {
        pauses.set(pauses.get() + 1);
        std::fs::remove_dir(&path).expect("removed");
    });
    assert!(gone);
    assert_eq!(pauses.get(), 1);
}

/// Catches a wait that never gives up or gives up early: with a clock that moves one
/// second per reading and a 3 s limit, a path that stays is given up on after exactly
/// two pauses.
#[test]
fn the_wait_for_a_path_gives_up_at_the_limit_by_the_clock() {
    let dir = crate::unit_dir("crun-gone-limit");
    let path = dir.join("state");
    std::fs::create_dir(&path).expect("mkdir");
    let start = Instant::now();
    let readings = Cell::new(0u32);
    let clock = || {
        let at = readings.get();
        readings.set(at + 1);
        start + Duration::from_secs(u64::from(at))
    };
    let pauses = Cell::new(0);
    let gone = wait_gone_by(&path, Duration::from_secs(3), &clock, &counting(&pauses));
    assert!(!gone);
    assert_eq!(pauses.get(), 2);
}

/// Catches a wait that looks at the clock or pauses for a path that is already gone.
#[test]
fn the_wait_for_an_absent_path_does_not_pause() {
    let dir = crate::unit_dir("crun-gone-absent");
    let pauses = Cell::new(0);
    let gone = wait_gone_by(
        &dir.join("none"),
        Duration::from_secs(60),
        &Instant::now,
        &counting(&pauses),
    );
    assert!(gone);
    assert_eq!(pauses.get(), 0);
}

/// The real pause returns (it sleeps a few milliseconds).
#[test]
fn the_real_pause_returns() {
    nap();
}

/// The `Io` hook `crun run` is given has nothing to close once the child has the
/// pipes (the crate calls it for `create` and `exec`, not `run`).
#[tokio::test]
async fn the_pipe_io_has_nothing_to_close_after_the_start() {
    let null = || std::fs::File::open("/dev/null").expect("/dev/null");
    PipeIo {
        stdin: null(),
        stdout: null().into(),
        stderr: null().into(),
    }
    .close_after_start()
    .await;
}
