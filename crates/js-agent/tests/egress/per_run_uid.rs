//! Each run's job is a host user of its own: real containers started by the agent's
//! `CrunRuntime` (no egress: the jobs have loopback only) run as the host id of their slot's
//! container user (`js_contain::ActionUser`), and the files the runtime gives one run's job
//! (its run files directory, `0500`, and the files in it, `0400`) are that id's, so the job of
//! another run cannot open them even when they are bound into its container.

use std::os::unix::fs::{MetadataExt as _, PermissionsExt as _};
use std::path::{Path, PathBuf};
use std::time::Duration;

use js_agent::lifecycle::{Exit, ResolvedMount, RunHandle, RunSpec, Runtime as _, Status};
use js_agent_wire::RunFile;
use js_contain::subids::{IdFiles, user_ids};

use crate::container::{RuntimeHost, job_user};
use crate::sys::{eventually, serial};

/// How long a job is given to say it is up: far longer than a start takes, so only a job
/// that never comes up runs out of it.
const UP: Duration = Duration::from_secs(120);

/// The script of a job that holds: it says it is up in its scratch directory and sleeps
/// until it is stopped.
const HOLD: &str = "echo up > /scratch/up; exec sleep 600";

/// What the secret file of a run holds.
const SECRET: &str = "the-secret-of-run-a";

/// The first ids of the job user's subordinate ranges.
fn subordinate() -> (u32, u32) {
    let (uid, gid) = job_user();
    let ids = user_ids(&IdFiles::system(), uid, gid).expect("the job user's ranges");
    (ids.sub_uid, ids.sub_gid)
}

/// The run `run_id` of `script` in the slot `slot`.
fn in_slot(host: &RuntimeHost, run_id: &str, script: &str, slot: u32) -> RunSpec {
    RunSpec {
        slot,
        ..host.spec(run_id, script)
    }
}

/// Starts `spec` and waits until its job says it is up.
fn up(host: &mut RuntimeHost, spec: &RunSpec) -> RunHandle {
    let id = host
        .runtime
        .create_and_start(spec)
        .unwrap_or_else(|why| panic!("{} started: {why}", spec.run_id));
    let said = spec.scratch.join("up");
    assert!(
        eventually(UP, || said.exists()),
        "{} never came up",
        spec.run_id
    );
    id
}

/// The real, effective, saved and file-system ids of the process `pid` named by its
/// `/proc/<pid>/status` line `field` (`Uid` or `Gid`).
fn ids_of(pid: &str, field: &str) -> Vec<u32> {
    let status = std::fs::read_to_string(format!("/proc/{pid}/status")).expect("its status");
    let line = status
        .lines()
        .find_map(|line| line.strip_prefix(&format!("{field}:")))
        .unwrap_or_else(|| panic!("no {field} line in\n{status}"));
    line.split_whitespace()
        .map(|id| id.parse().expect("an id"))
        .collect()
}

/// The processes of the run `id`'s container, from its cgroup.
fn processes(host: &mut RuntimeHost, id: &RunHandle) -> Vec<String> {
    let cgroup = host.runtime.cgroup(id).expect("the container's cgroup");
    let procs = std::fs::read_to_string(cgroup.join("cgroup.procs")).expect("its processes");
    procs.lines().map(str::to_owned).collect()
}

/// Asserts every process of the run `id` is the host user `(uid, gid)`, as each of its ids.
fn runs_as(host: &mut RuntimeHost, id: &RunHandle, (uid, gid): (u32, u32)) {
    let pids = processes(host, id);
    assert!(!pids.is_empty(), "the container {} has processes", id.0);
    for pid in pids {
        assert_eq!(
            ids_of(&pid, "Uid"),
            [uid; 4],
            "the uids of {pid} of {}",
            id.0
        );
        assert_eq!(
            ids_of(&pid, "Gid"),
            [gid; 4],
            "the gids of {pid} of {}",
            id.0
        );
    }
}

/// Stops and removes the run `id`.
fn ended(host: &mut RuntimeHost, id: &RunHandle) {
    host.runtime.stop(id, Duration::ZERO).expect("stopped");
    host.runtime.wait_ended(id);
    host.runtime.remove(id).expect("removed");
}

/// Waits for the run `id` to end; its status and what it printed to its streams.
fn exited(host: &mut RuntimeHost, id: &RunHandle) -> (Status, String) {
    host.runtime.wait_ended(id);
    let status = host.runtime.poll(id).expect("polled");
    let tail = host
        .runtime
        .log_tail(id)
        .expect("a tail")
        .unwrap_or_default();
    (status, format!("{}{}", tail.stdout, tail.stderr))
}

/// The files directory of the run `run_id`, holding its secret file `secret`.
fn files_of(host: &RuntimeHost, run_id: &str) -> PathBuf {
    let files = host.files.as_ref().expect("a run files root");
    let secret = RunFile {
        name: "secret".to_owned(),
        contents: SECRET.to_owned(),
    };
    files.write(run_id, &[secret]).expect("the run's files")
}

/// Run A (slot 1) holding its secret file, and up: it read its own secret into its scratch
/// directory first, and its files are its host user's.
fn run_a(host: &mut RuntimeHost, (sub_uid, sub_gid): (u32, u32)) -> (RunHandle, PathBuf) {
    let dir = files_of(host, "a");
    let script = format!("cat /run/js-files/secret > /scratch/read 2>&1; {HOLD}");
    let spec = RunSpec {
        files: Some(dir.clone()),
        ..in_slot(host, "a", &script, 1)
    };
    let id = up(host, &spec);
    let read = std::fs::read_to_string(spec.scratch.join("read")).expect("what A read");
    assert_eq!(read, SECRET, "A reads its own secret");
    let a = (sub_uid + 1001, sub_gid + 1001);
    for (path, mode) in [(dir.join("secret"), 0o400), (dir.clone(), 0o500)] {
        let meta = std::fs::metadata(&path).expect("there");
        assert_eq!((meta.uid(), meta.gid()), a, "{}", path.display());
        assert_eq!(
            meta.permissions().mode() & 0o777,
            mode,
            "{}",
            path.display()
        );
    }
    (id, dir)
}

/// Run B (slot 2), given A's files directory `dir` read-only at `/run/other`, tries to read
/// A's secret and ends; its status and what it printed.
fn run_b_reads(host: &mut RuntimeHost, dir: &Path) -> (Status, String) {
    let script = "cat /run/other/secret; echo \"read: $?\"";
    let spec = RunSpec {
        mounts: vec![ResolvedMount {
            host: dir.to_owned(),
            target: "/run/other".to_owned(),
            ro: true,
        }],
        ..in_slot(host, "b", script, 2)
    };
    let id = host
        .runtime
        .create_and_start(&spec)
        .unwrap_or_else(|why| panic!("B started: {why}"));
    let ended = exited(host, &id);
    host.runtime.remove(&id).expect("removed");
    ended
}

/// Asserts B was refused A's secret: it exited, `cat` said permission denied and failed,
/// and nothing of the secret was printed.
fn refused(status: &Status, out: &str) {
    assert!(
        matches!(status, Status::Exited(Exit { code: 0, .. })),
        "{status:?}: {out}"
    );
    assert!(
        out.contains("cat: can't open '/run/other/secret': Permission denied"),
        "{out}"
    );
    assert!(out.contains("read: 1"), "{out}");
    assert!(!out.contains(SECRET), "{out}");
}

/// Proves two runs that stand at once on one host run as two host users: the processes of
/// the run in slot 1 are `sub_uid + 1001` (each of their uids and gids, read from
/// `/proc/<pid>/status`) and those of the run in slot 2 `sub_uid + 1002`, and what each job
/// wrote in its scratch directory is its own id's. Catches every job of a host run as one
/// host user (`sub_uid + 1000`), which let a job that escapes its container act on another
/// job's files and processes as their owner.
#[test]
#[ignore = "needs root, crun, busybox, a job user: see the module docs"]
fn two_runs_at_once_run_as_two_host_uids_of_their_slots() {
    let _serial = serial();
    let (sub_uid, sub_gid) = subordinate();
    let mut host = RuntimeHost::with_files("uids");
    let one = in_slot(&host, "u1", HOLD, 1);
    let two = in_slot(&host, "u2", HOLD, 2);
    let first = up(&mut host, &one);
    let second = up(&mut host, &two);
    let (a, b) = (
        (sub_uid + 1001, sub_gid + 1001),
        (sub_uid + 1002, sub_gid + 1002),
    );
    runs_as(&mut host, &first, a);
    runs_as(&mut host, &second, b);
    assert_ne!(a.0, b.0);
    for (spec, ids) in [(&one, a), (&two, b)] {
        let meta = std::fs::metadata(spec.scratch.join("up")).expect("written");
        assert_eq!((meta.uid(), meta.gid()), ids, "{}", spec.run_id);
    }
    ended(&mut host, &first);
    ended(&mut host, &second);
}

/// Proves the job of one run cannot open the secret file of another run that stands beside
/// it, even with that run's files directory bound into its container: run A (slot 1) reads
/// its own secret (`0400`, in a `0500` directory, both A's host user's); run B (slot 2), given
/// A's files directory at `/run/other`, is refused (`Permission denied`) and prints none of
/// it. Catches run files given to one host user shared by every job: B was then their owner.
#[test]
#[ignore = "needs root, crun, busybox, a job user: see the module docs"]
fn a_job_cannot_open_the_secret_file_of_another_run_bound_into_it() {
    let _serial = serial();
    let ids = subordinate();
    let mut host = RuntimeHost::with_files("secret");
    let (a, dir) = run_a(&mut host, ids);
    let (status, out) = run_b_reads(&mut host, &dir);
    refused(&status, &out);
    ended(&mut host, &a);
}

/// Proves a secret file widened to `0444` on the host (readable by others) is still refused
/// to the job of another run: B, given A's files directory, cannot enter it (`0500`, its owner
/// A's host user, not B's). Catches a run's files kept from other jobs by the file's mode
/// alone, which a widened mode gives away.
#[test]
#[ignore = "needs root, crun, busybox, a job user: see the module docs"]
fn a_secret_file_widened_to_0444_is_still_refused_to_another_run() {
    let _serial = serial();
    let ids = subordinate();
    let mut host = RuntimeHost::with_files("widened");
    let (a, dir) = run_a(&mut host, ids);
    let secret = dir.join("secret");
    std::fs::set_permissions(&secret, std::fs::Permissions::from_mode(0o444)).expect("widened");
    let (status, out) = run_b_reads(&mut host, &dir);
    refused(&status, &out);
    ended(&mut host, &a);
}
