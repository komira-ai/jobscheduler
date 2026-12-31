//! The host start lock over a stand-in `crun` script, with a lock file in the test's own
//! directory: when a run holds it and when it lets it go. The stand-in waits on named pipes
//! the test opens, so every step is an event and nothing waits for a clock.

use std::cell::RefCell;
use std::fs::{File, TryLockError};
use std::io::Write as _;
use std::os::fd::OwnedFd;
use std::sync::mpsc::Sender;
use std::thread::JoinHandle;

use super::*;
use crate::oci::HOST_LEASE_MARKER;
use crate::oci::crun::{Crun, RunEnd, no_scrub};
use crate::test_dir::TestDir;

/// A run's future, as [`Stage::drive`] hands it to the test.
type Ran = std::pin::Pin<Box<dyn Future<Output = RunEnd>>>;

thread_local! {
    /// Where [`forked_while_held`] sends a copy of the lock's descriptor taken on this thread:
    /// set on a run's thread by [`Stage::start_forked`], unset on every other.
    static FORK: RefCell<Option<Sender<File>>> = const { RefCell::new(None) };
}

/// Called by [`lock_file`] in the test build once it holds the lock. On a run's thread that
/// [`Stage::start_forked`] started, it sends the test a copy of the lock's descriptor (a
/// `dup`, of the same open file description): what a child that another thread of the daemon
/// forks while the lock is held has, every descriptor close-on-exec or not, until it execs.
/// `crun` is started that way (the `runc` crate's `pre_exec` makes std fork), and so is every
/// other program the daemon or a test binary runs. On every other thread it does nothing.
pub(super) fn forked_while_held(lock: &File) {
    FORK.with_borrow(|to| {
        if let Some(to) = to {
            let copy = lock.try_clone().expect("a copy of the lock's descriptor");
            to.send(copy).expect("the test waits for the copy");
        }
    });
}

/// A lease directory (with a bundle directory, and the host lease marker for a host lease)
/// and the lock its host start takes, in the test's directory.
struct Stage {
    dir: TestDir,
    lease: PathBuf,
    lock: PathBuf,
}

fn stage(name: &str, host: bool) -> Stage {
    let dir = crate::unit_dir(&format!("start-lock-{name}"));
    let lease = dir.join("lease");
    std::fs::create_dir_all(lease.join("bundle")).expect("lease");
    if host {
        std::fs::write(lease.join(HOST_LEASE_MARKER), b"").expect("the marker");
    }
    let lock = dir.join("host-start.lock");
    Stage { dir, lease, lock }
}

impl Stage {
    /// A named pipe `name` in the test's directory.
    fn pipe(&self, name: &str) -> PathBuf {
        let path = self.dir.join(name);
        rustix::fs::mknodat(
            rustix::fs::CWD,
            &path,
            rustix::fs::FileType::Fifo,
            rustix::fs::Mode::from_raw_mode(0o600),
            0,
        )
        .expect("a named pipe");
        path
    }

    /// A `crun` that writes the `--pid-file` it was given (`none` without one) to `pid-arg`
    /// in the test's directory, then runs `body`, in which `$pid` is that path; locking
    /// this stage's lock for a host lease.
    fn crun(&self, body: &str) -> Crun {
        let program = self.dir.join("crun");
        let script = format!(
            "#!/bin/sh\npid=none\nfor a in \"$@\"; do [ \"$prev\" = --pid-file ] && pid=$a; \
             prev=$a; done\necho \"$pid\" > {}\n{body}\n",
            self.dir.join("pid-arg").display()
        );
        js_testkit::spawn::install_script(&program, &script, "755");
        Crun::new(program, no_scrub, None).with_start_lock(Some(self.lock.clone()))
    }

    /// What the stand-in said its `--pid-file` was, or `None` if it never ran.
    fn pid_arg(&self) -> Option<String> {
        std::fs::read_to_string(self.dir.join("pid-arg")).ok()
    }

    /// `crun.run` over the lease, on a thread of its own with a runtime of its own.
    fn start(&self, crun: Crun) -> JoinHandle<RunEnd> {
        self.drive(crun, None, |runtime, ran| runtime.block_on(ran))
    }

    /// `crun.run` as [`Stage::start`] runs it, with the copy of its lock's descriptor a child
    /// forked while the lock is held has ([`forked_while_held`]): returns once the run holds
    /// the lock, with the copy, which stays open until the test drops it.
    fn start_forked(&self, crun: Crun) -> (JoinHandle<RunEnd>, File) {
        let (to, copy) = std::sync::mpsc::channel();
        let running = self.drive(crun, Some(to), |runtime, ran| runtime.block_on(ran));
        (running, copy.recv().expect("the run takes the lock"))
    }

    /// `crun.run` over the lease, on a thread of its own with a runtime of its own (its lock's
    /// descriptor copied to `fork`, if given), driven by `with`: given the runtime and the
    /// run's future, its result is the thread's.
    fn drive<T: Send + 'static>(
        &self,
        crun: Crun,
        fork: Option<Sender<File>>,
        with: impl FnOnce(&tokio::runtime::Runtime, Ran) -> T + Send + 'static,
    ) -> JoinHandle<T> {
        let (dir, lease) = (self.dir.to_path_buf(), self.lease.clone());
        std::thread::spawn(move || {
            FORK.set(fork);
            let report = File::create(dir.join("report")).expect("the report");
            let out = OwnedFd::from(File::create(dir.join("out")).expect("stdout"));
            let err = OwnedFd::from(File::create(dir.join("err")).expect("stderr"));
            let runtime = tokio::runtime::Builder::new_current_thread()
                .enable_all()
                .build()
                .expect("a runtime");
            let ran = Box::pin(async move {
                let bundle = lease.join("bundle");
                crun.run(&lease, "job-1", &bundle, report, out, err).await
            });
            with(&runtime, ran)
        })
    }

    /// The lock, opened by the test: a handle of its own, so its `flock` contends with the
    /// run's.
    fn probe(&self) -> File {
        File::options()
            .read(true)
            .open(&self.lock)
            .expect("the lock is made")
    }
}

/// Opens the named pipe `path` for writing, which waits until the stand-in has opened it for
/// reading (so it is running and at that step), and writes a line to it.
fn release(path: &Path) {
    let mut pipe = File::options()
        .write(true)
        .open(path)
        .expect("the stand-in waits");
    writeln!(pipe, "go").expect("write to the stand-in");
}

/// Opens the named pipe `path` for writing without writing to it: returns once the stand-in
/// waits on it.
fn reached(path: &Path) -> File {
    File::options()
        .write(true)
        .open(path)
        .expect("the stand-in waits")
}

/// Proves a host start holds the lock from before `crun` runs until `crun` has written its
/// pid file, and lets it go while `crun` still runs: while the stand-in waits before its
/// pid file the lock is taken, and once it has written it the test takes the lock while the
/// stand-in waits to end. `crun` was given the lease's `crun.pid`. Catches host starts that
/// do not serialize `crun`'s `/dev` step (no lock, or one taken after `crun` started) and a
/// lock kept for the whole run, which would hold every other host start on the node behind
/// a running job.
#[test]
fn a_host_start_holds_the_lock_until_crun_has_written_its_pid_file() {
    let s = stage("held", true);
    let (go, end) = (s.pipe("go"), s.pipe("end"));
    let body = format!(
        "read x < {}\necho 1 > \"$pid\"\nread y < {}",
        go.display(),
        end.display()
    );
    let running = s.start(s.crun(&body));
    let waiting = reached(&go);
    let probe = s.probe();
    assert!(
        matches!(probe.try_lock(), Err(TryLockError::WouldBlock)),
        "the lock is free while crun is at its /dev step"
    );
    writeln!(&waiting, "go").expect("write to the stand-in");
    drop(waiting);
    // Returns once the run lets the lock go: the stand-in waits on `end` until it does.
    probe.lock().expect("the lock is let go");
    probe.unlock().expect("unlock");
    release(&end);
    assert_eq!(running.join().expect("the run"), RunEnd::Exited(0));
    let pid_file = s.lease.join("crun.pid");
    assert_eq!(s.pid_arg(), Some(format!("{}\n", pid_file.display())));
    assert_eq!(std::fs::read_to_string(&pid_file).expect("written"), "1\n");
}

/// Proves a pid file an earlier start left in the lease directory does not end the hold at
/// once: it is removed before `crun` runs, and the lock stays taken while the stand-in, which
/// writes none, waits. Catches a start that takes the old file for `crun`'s and lets the lock
/// go before `crun` has passed its `/dev` step.
#[test]
fn a_pid_file_left_by_an_earlier_start_does_not_end_the_hold() {
    let s = stage("stale", true);
    std::fs::write(s.lease.join("crun.pid"), b"41\n").expect("an old pid file");
    let go = s.pipe("go");
    let running = s.start(s.crun(&format!("read x < {}\nexit 0", go.display())));
    let waiting = reached(&go);
    assert!(
        !s.lease.join("crun.pid").exists(),
        "the old pid file is left"
    );
    assert!(
        matches!(s.probe().try_lock(), Err(TryLockError::WouldBlock)),
        "the old pid file let the lock go"
    );
    writeln!(&waiting, "go").expect("write to the stand-in");
    drop(waiting);
    assert_eq!(running.join().expect("the run"), RunEnd::Exited(0));
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the run"
    );
}

/// Proves a host start whose `crun` ends without writing a pid file (it failed at its start,
/// as a `crun` that cannot make the container does) lets the lock go when it ends, and its
/// status is `crun`'s. Catches a lock that only a pid file lets go, which would hold every
/// later host start on the node for ever after one failed start.
#[test]
fn a_host_start_lets_the_lock_go_when_crun_ends_without_a_pid_file() {
    let s = stage("failed", true);
    let running = s.start(s.crun("exit 3"));
    assert_eq!(running.join().expect("the run"), RunEnd::Exited(3));
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the run"
    );
    assert!(!s.lease.join("crun.pid").exists());
}

/// Proves a contained lease's run takes no lock and gives `crun` no pid file: while its
/// stand-in runs, no lock file has been made. Catches contained starts made to wait behind
/// host starts, or each other, for a step only a host container's `crun` takes.
#[test]
fn a_contained_start_takes_no_lock_and_gives_crun_no_pid_file() {
    let s = stage("contained", false);
    let go = s.pipe("go");
    let running = s.start(s.crun(&format!("read x < {}\nexit 0", go.display())));
    let waiting = reached(&go);
    assert!(!s.lock.exists(), "a contained start made the lock");
    writeln!(&waiting, "go").expect("write to the stand-in");
    drop(waiting);
    assert_eq!(running.join().expect("the run"), RunEnd::Exited(0));
    assert_eq!(s.pid_arg(), Some("none\n".to_owned()));
}

/// Proves a host start whose lock cannot be opened (its directory is missing) fails, saying
/// which lock and why, and never starts `crun`. Catches a host start that goes on without the
/// lock, and so can still race another one on the node.
#[test]
fn a_host_start_fails_without_starting_crun_when_its_lock_cannot_be_opened() {
    let mut s = stage("no-lock", true);
    s.lock = s.dir.join("missing").join("host-start.lock");
    let running = s.start(s.crun("exit 0"));
    assert_eq!(
        running.join().expect("the run"),
        RunEnd::Failed(format!(
            "crun run: Error occurs with fs: the host start lock {}: No such file or directory \
             (os error 2)",
            s.lock.display()
        ))
    );
    assert_eq!(s.pid_arg(), None, "crun was started");
}

/// Proves a host start whose old pid file cannot be removed (a directory with an entry in it
/// stands at its path) fails, naming the path and why, lets the lock go, and never starts
/// `crun`. Catches a start that runs `crun` with a pid file already there, which would let the
/// lock go before `crun` has passed its `/dev` step.
#[test]
fn a_host_start_fails_without_starting_crun_when_the_old_pid_file_cannot_be_removed() {
    let s = stage("stuck-pid", true);
    let pid_file = s.lease.join("crun.pid");
    std::fs::create_dir_all(pid_file.join("entry")).expect("a directory at the pid file");
    let running = s.start(s.crun("exit 0"));
    assert_eq!(
        running.join().expect("the run"),
        RunEnd::Failed(format!(
            "crun run: Error occurs with fs: {}: Is a directory (os error 21)",
            pid_file.display()
        ))
    );
    assert_eq!(s.pid_arg(), None, "crun was started");
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the failed start"
    );
}

/// Proves a daemon that is not root runs a host lease's `crun` with no lock and no pid file:
/// it cannot make the node's lock, and its `crun` cannot change the host's `/dev`. Catches a
/// host start that fails for want of a lock the daemon could never have taken.
#[test]
fn a_host_start_without_a_lock_runs_crun_as_a_contained_one() {
    let s = stage("unlocked", true);
    let crun = s.crun("exit 0").with_start_lock(None);
    assert_eq!(s.start(crun).join().expect("the run"), RunEnd::Exited(0));
    assert_eq!(s.pid_arg(), Some("none\n".to_owned()));
    assert!(!s.lock.exists(), "a lock was made");
}

/// Proves the node's lock is `/dev/.js-host-start.lock` for a root daemon and that a daemon
/// that is not root has none. Catches a root daemon whose host starts lock nothing, or lock a
/// file another node's agent, or another runtime on this node, does not.
#[test]
fn the_node_lock_is_in_dev_for_a_root_daemon_alone() {
    assert_eq!(
        node_lock(0),
        Some(PathBuf::from("/dev/.js-host-start.lock"))
    );
    assert_eq!(node_lock(1000), None);
}

/// Proves a host start's lock is free once its run has returned, though a child forked while
/// the lock was held still has a copy of its descriptor ([`Stage::start_forked`]), for a
/// start that found an old pid file and whose `crun` ends without writing one: the run of
/// [`a_pid_file_left_by_an_earlier_start_does_not_end_the_hold`], with the copy that another
/// thread's spawn made while it ran still open when it ends. Catches a run that lets the lock
/// go only by closing its descriptor, which leaves the lock held until every forked child
/// has exec'd, so the next host start on the node waits on a child that has nothing to do
/// with it.
#[test]
fn a_run_that_ends_lets_the_lock_go_with_a_forked_copy_open() {
    let s = stage("forked-ended", true);
    std::fs::write(s.lease.join("crun.pid"), b"41\n").expect("an old pid file");
    let (running, copy) = s.start_forked(s.crun("exit 0"));
    assert_eq!(running.join().expect("the run"), RunEnd::Exited(0));
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the run"
    );
    drop(copy);
}

/// Proves a host start whose `crun` writes its pid file lets the lock go, though a child
/// forked while it was held still has a copy of its descriptor: once the run has returned,
/// the lock is free. The run lets it go when it sees the pid file or when `crun` ends,
/// whichever it sees first; both go the same way. Catches a lock let go at the pid file by
/// closing its descriptor alone.
#[test]
fn a_run_whose_crun_wrote_its_pid_file_lets_the_lock_go_with_a_forked_copy_open() {
    let s = stage("forked-pid", true);
    let (running, copy) = s.start_forked(s.crun("echo 1 > \"$pid\"\nexit 0"));
    assert_eq!(running.join().expect("the run"), RunEnd::Exited(0));
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the run"
    );
    drop(copy);
    let pid_file = s.lease.join("crun.pid");
    assert_eq!(std::fs::read_to_string(&pid_file).expect("written"), "1\n");
}

/// Proves a host start whose `crun` is killed (`SIGKILL`, before any pid file) lets the lock
/// go, though a child forked while it was held still has a copy of its descriptor, and its
/// status is the killed `crun`'s (137). Catches a killed `crun` whose start leaves the lock
/// to the forked child.
#[test]
fn a_run_whose_crun_is_killed_lets_the_lock_go_with_a_forked_copy_open() {
    let s = stage("forked-killed", true);
    let (running, copy) = s.start_forked(s.crun("kill -9 $$"));
    assert_eq!(running.join().expect("the run"), RunEnd::Exited(137));
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the run"
    );
    drop(copy);
}

/// Proves a host start whose `crun` cannot be started (its program is not executable) fails
/// saying why, and lets the lock go, though a child forked while it was held still has a copy
/// of its descriptor. Catches a start that fails after taking the lock and leaves it to the
/// forked child.
#[test]
fn a_run_whose_crun_cannot_start_lets_the_lock_go_with_a_forked_copy_open() {
    let s = stage("forked-no-exec", true);
    let program = s.dir.join("crun");
    js_testkit::spawn::install_script(&program, "#!/bin/sh\nexit 0\n", "644");
    let crun = Crun::new(program, no_scrub, None).with_start_lock(Some(s.lock.clone()));
    let (running, copy) = s.start_forked(crun);
    assert_eq!(
        running.join().expect("the run"),
        RunEnd::Failed("crun run: Permission denied (os error 13)".to_owned())
    );
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the failed start"
    );
    drop(copy);
}

/// Proves a host start whose old pid file cannot be removed (a directory with an entry in it
/// stands at its path) fails, never starts `crun`, and lets the lock go, though a child forked
/// while it was held still has a copy of its descriptor. Catches a start that fails between
/// taking the lock and starting `crun` and leaves the lock to the forked child.
#[test]
fn a_start_whose_old_pid_file_stays_lets_the_lock_go_with_a_forked_copy_open() {
    let s = stage("forked-stuck-pid", true);
    let pid_file = s.lease.join("crun.pid");
    std::fs::create_dir_all(pid_file.join("entry")).expect("a directory at the pid file");
    let (running, copy) = s.start_forked(s.crun("exit 0"));
    assert_eq!(
        running.join().expect("the run"),
        RunEnd::Failed(format!(
            "crun run: Error occurs with fs: {}: Is a directory (os error 21)",
            pid_file.display()
        ))
    );
    assert_eq!(s.pid_arg(), None, "crun was started");
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the failed start"
    );
    drop(copy);
}

/// Proves a host start whose run is dropped while `crun` is at its `/dev` step (before any pid
/// file; a run is cancelled that way, and its `crun` killed) lets the lock go, though a child
/// forked while it was held still has a copy of its descriptor: once the dropped run's thread
/// has ended, the lock is free. Catches a cancelled start that leaves the lock to the forked
/// child.
#[test]
fn a_cancelled_run_lets_the_lock_go_with_a_forked_copy_open() {
    let s = stage("forked-cancelled", true);
    let go = s.pipe("go");
    let (to, copy) = std::sync::mpsc::channel();
    let (cancel, cancelled) = tokio::sync::oneshot::channel::<()>();
    let crun = s.crun(&format!("read x < {}\nexit 0", go.display()));
    let running = s.drive(crun, Some(to), move |runtime, mut ran| {
        runtime.block_on(async move {
            let mut cancelled = cancelled;
            std::future::poll_fn(|cx| {
                assert!(
                    ran.as_mut().poll(cx).is_pending(),
                    "the run ended before it was cancelled"
                );
                std::pin::Pin::new(&mut cancelled).poll(cx).map(|_| ())
            })
            .await;
            drop(ran);
        });
    });
    let copy = copy.recv().expect("the run takes the lock");
    let waiting = reached(&go);
    cancel.send(()).expect("the run waits to be cancelled");
    running.join().expect("the cancelled run");
    drop(waiting);
    assert!(
        s.probe().try_lock().is_ok(),
        "the lock is kept after the cancelled run"
    );
    drop(copy);
    assert_eq!(
        s.pid_arg(),
        Some(format!("{}\n", s.lease.join("crun.pid").display()))
    );
}
