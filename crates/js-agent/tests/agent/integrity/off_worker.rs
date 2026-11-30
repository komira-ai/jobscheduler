//! The checks that read the host off the worker ([`Integrity::reading_off`]): a poll never
//! waits for the read, answers a wait of no time while it is out, and judges the reading once
//! it is in against every container the polls named while it was out. The thread of the
//! reads sees a host the test sets and can hold its read of the process table; every wait
//! for that thread is a hang guard, never a time the test expects.

use std::collections::BTreeSet;
use std::path::Path;
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Condvar, Mutex, PoisonError};
use std::time::Duration;

use js_agent::integrity::{FakeHost, HostView, Integrity, Mount, Process, Watched, code};
use js_agent::lifecycle::{CheckFinding, CheckHook as _, Checked, Finished, RunHandle, Wake};

use super::{JOB_UID, process, said, started};

/// How long a test waits for the thread of the reads before it fails: a guard against a
/// hang, not a time the test expects.
const GUARD: Duration = Duration::from_secs(120);

/// The settle wait of the tests that look twice.
const WAIT: Duration = Duration::from_millis(300);

/// A control group below the agent's own service, where a job's leftover can be.
const LEFT: &str = "0::/system.slice/agent.service/left";

/// The control group of the processes of the container `c2`.
const C2: &str = "0::/system.slice/agent.service/c2";

/// What the test and the thread of the reads share.
#[derive(Default)]
struct State {
    /// The process table the reads see.
    processes: Vec<Process>,
    /// The read of the process table waits while this holds.
    shut: bool,
    /// How many reads of the process table began.
    reads: usize,
    /// Making the view panics.
    broken: bool,
}

/// The host of the thread of the reads, as the test sets it.
#[derive(Clone, Default)]
struct Shared(Arc<(Mutex<State>, Condvar)>);

impl Shared {
    /// A host with the quiet host's processes and the read of the process table held.
    fn shut() -> Self {
        let shared = Self::default();
        let quiet = FakeHost::quiet().processes().unwrap();
        shared.set(|state| {
            state.processes = quiet;
            state.shut = true;
        });
        shared
    }

    /// Changes the host and tells the thread.
    fn set(&self, change: impl FnOnce(&mut State)) {
        let (lock, turn) = &*self.0;
        change(&mut lock.lock().unwrap_or_else(PoisonError::into_inner));
        turn.notify_all();
    }

    /// Waits until `n` reads of the process table have begun.
    fn wait_reads(&self, n: usize) {
        let (lock, turn) = &*self.0;
        let state = lock.lock().unwrap_or_else(PoisonError::into_inner);
        let (state, waited) = turn
            .wait_timeout_while(state, GUARD, |state| state.reads < n)
            .unwrap_or_else(PoisonError::into_inner);
        drop(state);
        assert!(!waited.timed_out(), "the thread never began read {n}");
    }

    /// What the checks make their views of the host with, on the thread of the reads.
    fn views(&self) -> Arc<dyn Fn() -> Box<dyn HostView> + Send + Sync> {
        let shared = self.clone();
        Arc::new(move || {
            let broken = shared
                .0
                .0
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .broken;
            assert!(!broken, "the view of the host cannot be made");
            Box::new(Seen {
                quiet: FakeHost::quiet(),
                shared: shared.clone(),
            })
        })
    }
}

/// The host as the thread of the reads sees it: the quiet host, with the process table the
/// test sets.
struct Seen {
    quiet: FakeHost,
    shared: Shared,
}

impl HostView for Seen {
    fn processes(&self) -> Result<Vec<Process>, String> {
        let (lock, turn) = &*self.shared.0;
        let mut state = lock.lock().unwrap_or_else(PoisonError::into_inner);
        state.reads += 1;
        turn.notify_all();
        let (state, _) = turn
            .wait_timeout_while(state, GUARD, |state| state.shut)
            .unwrap_or_else(PoisonError::into_inner);
        Ok(state.processes.clone())
    }

    fn mounts(&self) -> Result<Vec<Mount>, String> {
        self.quiet.mounts()
    }

    fn users(&self) -> Result<BTreeSet<String>, String> {
        self.quiet.users()
    }

    fn groups(&self) -> Result<BTreeSet<String>, String> {
        self.quiet.groups()
    }

    fn modules(&self) -> Result<BTreeSet<String>, String> {
        self.quiet.modules()
    }

    fn watched(&self, dir: &Path) -> Result<Watched, String> {
        self.quiet.watched(dir)
    }

    fn link(&self, path: &str) -> Result<String, String> {
        self.quiet.link(path)
    }

    fn file(&self, path: &str) -> Result<String, String> {
        self.quiet.file(path)
    }
}

/// The checks over the quiet host, reading off the worker on `shared`, and the rings of
/// their wake.
fn reading_off(shared: &Shared, settle: Duration) -> (Integrity, Receiver<()>) {
    let (rang, rings) = mpsc::channel();
    let wake = Wake::new(move || {
        let _ = rang.send(());
    });
    let checks = started(&FakeHost::quiet(), vec![])
        .with_settle(settle)
        .reading_off(shared.views(), wake);
    (checks, rings)
}

/// Waits for the checks' ring: a reading is in.
fn rung(rings: &Receiver<()>) {
    rings.recv_timeout(GUARD).expect("the reading rang");
}

/// What the checks answer when polled after the run `run_id` with the containers `live`
/// still on the host.
fn polled(checks: &mut Integrity, run_id: &str, live: &[&str]) -> Checked {
    let live: Vec<RunHandle> = live.iter().map(|id| RunHandle((*id).to_owned())).collect();
    checks.poll(&Finished {
        run_id,
        live: &live,
        slot: None,
        live_slots: &[],
        held_mounts: &[],
    })
}

/// Asserts that a poll answers at once while the thread is inside its read of the process
/// table (a wait of no time, at the ask and again while the read is held), and that the
/// poll after the reading rang gives the verdict: a clean host passes. Catches a poll that
/// waits for the read on the caller's thread, and one that judges before the reading is in.
#[test]
fn a_poll_answers_at_once_while_the_reading_is_out_and_judges_once_it_is_in() {
    let shared = Shared::shut();
    let (mut checks, rings) = reading_off(&shared, Duration::ZERO);
    assert_eq!(
        polled(&mut checks, "r1", &[]),
        Checked::Wait(Duration::ZERO)
    );
    shared.wait_reads(1);
    assert_eq!(
        polled(&mut checks, "r1", &[]),
        Checked::Wait(Duration::ZERO)
    );
    shared.set(|state| state.shut = false);
    rung(&rings);
    assert_eq!(polled(&mut checks, "r1", &[]), Checked::Done(Ok(())));
    assert!(checks.notes().is_empty());
}

/// Asserts that a process the read saw in the container `c2` is not a leftover of the run
/// checked when a poll named `c2` while the reading was out, though neither the poll that
/// asked nor the one that judges names it (the container was made and removed while the
/// thread read); and that the same process is the `process-as-job-user` it is when no poll
/// named its container. Catches a reading judged against the books of the poll that judges
/// alone, which calls the processes of a start made during the read a leftover.
#[test]
fn a_container_named_while_the_reading_was_out_is_not_a_leftover() {
    let shared = Shared::shut();
    shared.set(|state| state.processes.push(process(300, 100, JOB_UID, 900, C2)));
    let (mut checks, rings) = reading_off(&shared, Duration::ZERO);
    assert_eq!(
        polled(&mut checks, "r1", &[]),
        Checked::Wait(Duration::ZERO)
    );
    shared.wait_reads(1);
    assert_eq!(
        polled(&mut checks, "r1", &["c2"]),
        Checked::Wait(Duration::ZERO)
    );
    shared.set(|state| state.shut = false);
    rung(&rings);
    assert_eq!(polled(&mut checks, "r1", &[]), Checked::Done(Ok(())));

    let shared = Shared::shut();
    shared.set(|state| state.processes.push(process(300, 100, JOB_UID, 900, C2)));
    let (mut checks, rings) = reading_off(&shared, Duration::ZERO);
    assert_eq!(
        polled(&mut checks, "r1", &[]),
        Checked::Wait(Duration::ZERO)
    );
    shared.set(|state| state.shut = false);
    rung(&rings);
    let Checked::Done(Err(found)) = polled(&mut checks, "r1", &[]) else {
        panic!("a process of no container named is judged");
    };
    assert_eq!(
        said(&found),
        (
            true,
            code::PROCESS_AS_JOB_USER,
            "pid 300 (stray, state S, cgroup 0::/system.slice/agent.service/c2, owner 65534) is running after job r1".to_owned()
        )
    );
}

/// Asserts that a first reading that sees a process that would be a leftover answers the
/// settle wait, that the poll after it asks for the second reading (a wait of no time), and
/// that the second judges only what of the first is still there: a process gone by then
/// passes, one still there is the leftover. Catches a second look taken on the caller's
/// thread, and one judged as a first.
#[test]
fn a_leftover_at_the_first_reading_is_read_again_after_the_wait() {
    for (ends, verdict) in [(true, true), (false, false)] {
        let shared = Shared::shut();
        shared.set(|state| {
            state.processes.push(process(300, 100, JOB_UID, 900, LEFT));
            state.shut = false;
        });
        let (mut checks, rings) = reading_off(&shared, WAIT);
        assert_eq!(
            polled(&mut checks, "r1", &[]),
            Checked::Wait(Duration::ZERO)
        );
        rung(&rings);
        assert_eq!(polled(&mut checks, "r1", &[]), Checked::Wait(WAIT));
        if ends {
            shared.set(|state| state.processes.retain(|process| process.pid != 300));
        }
        assert_eq!(
            polled(&mut checks, "r1", &[]),
            Checked::Wait(Duration::ZERO)
        );
        rung(&rings);
        let Checked::Done(judged) = polled(&mut checks, "r1", &[]) else {
            panic!("the second reading judges");
        };
        assert_eq!(judged.is_ok(), verdict, "{judged:?}");
        shared.wait_reads(2);
    }
}

/// Asserts that a poll for another run than the one whose reading is out forgets that
/// reading and asks for one of its own, which is the one judged: after the reading of r1 is
/// asked, the poll for r2 asks again, and once both readings rang the poll for r2 passes;
/// the poll for r1 after it asks afresh. Catches the reading of one run judged as another's.
#[test]
fn a_poll_for_another_run_forgets_the_reading_out() {
    let shared = Shared::shut();
    let (mut checks, rings) = reading_off(&shared, Duration::ZERO);
    assert_eq!(
        polled(&mut checks, "r1", &[]),
        Checked::Wait(Duration::ZERO)
    );
    assert_eq!(
        polled(&mut checks, "r2", &[]),
        Checked::Wait(Duration::ZERO)
    );
    shared.set(|state| state.shut = false);
    rung(&rings);
    rung(&rings);
    shared.wait_reads(2);
    assert_eq!(polled(&mut checks, "r2", &[]), Checked::Done(Ok(())));
    assert_eq!(
        polled(&mut checks, "r1", &[]),
        Checked::Wait(Duration::ZERO)
    );
}

/// Asserts that a reading the thread lost (making its view panicked) is a check that could
/// not run, named as the process table it could not read, not a pass. Catches a lost
/// reading read as an empty host, and one waited for for ever.
#[test]
fn a_reading_the_thread_lost_is_a_check_that_could_not_run() {
    let shared = Shared::shut();
    shared.set(|state| state.broken = true);
    let (mut checks, rings) = reading_off(&shared, Duration::ZERO);
    assert_eq!(
        polled(&mut checks, "r1", &[]),
        Checked::Wait(Duration::ZERO)
    );
    rung(&rings);
    let Checked::Done(Err(found)) = polled(&mut checks, "r1", &[]) else {
        panic!("a lost reading is judged");
    };
    assert!(matches!(found, CheckFinding::Unchecked { .. }), "{found:?}");
    assert_eq!(
        (found.code(), found.detail()),
        (
            code::PROCESSES_UNREADABLE,
            "the reading of the host ended without an answer"
        )
    );
}
