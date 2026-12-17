//! The pools of threads that make the agent's calls that may wait on a disk, a process or a
//! file system, off the lifecycle's worker. Each pool has its own threads, so a call that
//! hangs in one never delays the calls of another:
//!
//! - `js-lookups`: the lookups of a job's host paths (`crun`'s file systems);
//! - `js-paths`: the mounts of an assembly and the check of a job's sources after it ended;
//! - `js-probe`: not a pool: each probe of a mount root that is not ready runs on a thread of
//!   its own ([`run_alone`]), which ends with it (`crun`'s file systems, which ask at most
//!   `crun::fs::PROBES_HELD` probes of a root that answers none);
//! - `js-create`: the make and start of a lease (`crun`'s creates);
//! - `js-remove`: the removal of a lease once its job ended (`crun`'s removals, and the
//!   native runtime's on a Mac, `native/removing.rs`);
//! - `js-scratch`: the removal of a finished run's scratch directory and the directories
//!   beside it (the lifecycle's own, [`Lifecycle::with_cleanup_threads`]).
//!
//! A call on a FUSE file system blocks in the kernel until the file system answers, and one
//! that has hung never returns. A pool has a fixed number of threads ([`THREADS`]; more for
//! `js-lookups`) and makes none on demand, so a hung provider holds at most those threads of
//! each; every call waits for a thread in the order it was asked, and the caller gives up on
//! its answer at a deadline of its own clock ([`Pending::poll`]) whether or not a thread ever
//! took it. A thread stuck in the kernel stays stuck until the file system answers or is
//! unmounted: a probe has a thread of its own for that, so the probes a file system read and
//! never answered hold only their own threads, never one a later probe needs.
//!
//! A task that answered rings the pool's [`Wake`] ([`Pool::set_wake`]), so the lifecycle's
//! worker asks for the answer at once instead of at its next step; so does a task that lost
//! its answer by a panic, whose loss the worker then hears at once.
//!
//! A task logs to the tracing dispatcher of the thread that asked for it ([`Pool::run`]), not
//! to the pool thread's own default.
//!
//! [`Lifecycle::with_cleanup_threads`]: crate::lifecycle::Lifecycle::with_cleanup_threads

use std::io;
use std::panic::AssertUnwindSafe;
use std::sync::mpsc::{self, Receiver, Sender, TryRecvError};
use std::sync::{Arc, Mutex, PoisonError};

use crate::lifecycle::Wake;

/// The threads of each pool of a node but the lookups' (`js-lookups`, which has one for each
/// host path a start may name: `crun::fs::LOOKUP_THREADS`).
pub(crate) const THREADS: usize = 4;

/// What a thread of the pool runs.
type Task = Box<dyn FnOnce() + Send>;

/// The pool: a queue of calls and the threads that take them.
#[derive(Debug)]
pub(crate) struct Pool {
    work: Sender<Task>,
    /// Rung once a task has answered.
    wake: Wake,
}

impl Pool {
    /// A pool of `threads` threads named `name`.
    ///
    /// # Errors
    /// A thread could not be made.
    pub(crate) fn named(threads: usize, name: &str) -> io::Result<Self> {
        let (work, queue) = mpsc::channel::<Task>();
        let queue = Arc::new(Mutex::new(queue));
        let spawned = (0..threads).try_for_each(|_| {
            let queue = Arc::clone(&queue);
            let thread = std::thread::Builder::new().name(name.to_owned());
            thread.spawn(move || serve(&queue)).map(drop)
        });
        spawned.map(|()| Self {
            work,
            wake: Wake::default(),
        })
    }

    /// Rings `wake` whenever a task asked from now on has answered.
    pub(crate) fn set_wake(&mut self, wake: Wake) {
        self.wake = wake;
    }

    /// Asks a thread of the pool to run `task`, whose answer the caller waits for until
    /// `deadline_ms` of its own clock.
    pub(crate) fn run<T: Send + 'static>(
        &self,
        deadline_ms: u64,
        task: impl FnOnce() -> T + Send + 'static,
    ) -> Pending<T> {
        let (task, pending) = answered(self.wake.clone(), deadline_ms, task);
        // A queue no thread takes from any more drops the task, and its answer with it:
        // the caller hears that it is lost.
        let _ = self.work.send(task);
        pending
    }
}

/// Runs `task` on a thread of its own named `name`, which ends with it, as a pool's thread
/// would ([`Pool::run`]), and rings `wake` once it has answered: for a call that may never
/// return, so that one that hangs holds its own thread and none that a later call needs. A
/// thread that cannot be made drops the task, and its answer with it: the caller hears that it
/// is lost. Only the `crun` runtime's probes, on Linux, ask for one.
#[cfg(target_os = "linux")]
pub(crate) fn run_alone<T: Send + 'static>(
    name: &str,
    wake: &Wake,
    deadline_ms: u64,
    task: impl FnOnce() -> T + Send + 'static,
) -> Pending<T> {
    let (task, pending) = answered(wake.clone(), deadline_ms, task);
    let _ = std::thread::Builder::new()
        .name(name.to_owned())
        .spawn(task);
    pending
}

/// `task` made into what a thread runs, which answers the [`Pending`] it is paired with and
/// then rings `wake`, the answer waited for until `deadline_ms` of the caller's clock.
fn answered<T: Send + 'static>(
    wake: Wake,
    deadline_ms: u64,
    task: impl FnOnce() -> T + Send + 'static,
) -> (Task, Pending<T>) {
    let (answer, answered) = mpsc::channel();
    // The task logs where its caller does: to the caller's own subscriber when it has one
    // (a test's capture), and not to the default of a pool thread, which has none.
    let dispatch = tracing::dispatcher::get_default(Clone::clone);
    let task: Task = Box::new(move || {
        // Made before the answer's sender is taken, so it is dropped after it, whether the
        // task answers or panics: the caller its ring wakes finds the answer or its loss.
        let _ring = Ring(wake);
        let answer = answer;
        let _ = answer.send(tracing::dispatcher::with_default(&dispatch, task));
    });
    let pending = Pending {
        answered,
        deadline_ms,
    };
    (task, pending)
}

/// Rings its wake when it is dropped: at the end of a task, or in its unwinding.
struct Ring(Wake);

impl Drop for Ring {
    fn drop(&mut self) {
        self.0.wake();
    }
}

/// What a thread of the pool does: takes the next task and runs it, until the pool is
/// gone. A task that panics loses its answer and not the thread.
fn serve(queue: &Mutex<Receiver<Task>>) {
    while let Ok(task) = next(queue) {
        let _ = std::panic::catch_unwind(AssertUnwindSafe(task));
    }
}

/// The next task of the queue, waiting for one; an error once the pool is gone.
fn next(queue: &Mutex<Receiver<Task>>) -> Result<Task, mpsc::RecvError> {
    queue.lock().unwrap_or_else(PoisonError::into_inner).recv()
}

/// The answer of a task of the pool, to come.
#[derive(Debug)]
pub(crate) struct Pending<T> {
    answered: Receiver<T>,
    deadline_ms: u64,
}

/// How a [`Pending`] answer stands.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Poll<T> {
    /// The task answered. A later poll of the same answer finds it lost.
    Answered(T),
    /// No answer yet, and the deadline has not passed.
    Waiting,
    /// No answer is to be waited for: the deadline passed, or the task ended without one.
    Unanswered(&'static str),
}

impl<T> Pending<T> {
    /// The answer, if it has come, as of `now_ms` on the clock the deadline was set on.
    pub(crate) fn poll(&self, now_ms: u64) -> Poll<T> {
        match self.answered.try_recv() {
            Ok(answer) => Poll::Answered(answer),
            Err(missing) => match unanswered(&missing, now_ms, self.deadline_ms) {
                None => Poll::Waiting,
                Some(why) => Poll::Unanswered(why),
            },
        }
    }
}

/// Why an answer that is `missing` at `now_ms` is not to be waited for any more, against
/// `deadline_ms`; `None` while it is.
fn unanswered(missing: &TryRecvError, now_ms: u64, deadline_ms: u64) -> Option<&'static str> {
    match missing {
        TryRecvError::Empty if now_ms < deadline_ms => None,
        TryRecvError::Empty => Some("did not answer in time"),
        TryRecvError::Disconnected => Some("ended without an answer"),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Asserts that a thread of the pool runs every task queued before its pool was dropped,
    /// in order and past one that panics, and then returns because the queue is closed. `serve`
    /// runs on the test's thread, so its loop has ended when the assertion runs; the pool's own
    /// threads end only once their pool is dropped, which nothing waits for. Catches a thread
    /// that stops at a task that panics, one that drops the tasks left in the queue, and one
    /// that does not return once its pool is gone.
    #[test]
    fn a_thread_runs_the_queue_out_and_returns_once_the_pool_is_gone() {
        let (work, queue) = mpsc::channel::<Task>();
        let (ran_to, ran) = mpsc::channel();
        let first = ran_to.clone();
        work.send(Box::new(move || first.send(1).expect("sends")))
            .expect("queues");
        work.send(Box::new(|| panic!("a task that panics")))
            .expect("queues");
        work.send(Box::new(move || ran_to.send(2).expect("sends")))
            .expect("queues");
        drop(work);
        serve(&Mutex::new(queue));
        assert_eq!(ran.try_iter().collect::<Vec<i32>>(), [1, 2]);
    }

    /// Asserts that a task rings the pool's wake once it is done, after its answer is in when
    /// it answers and after its answer is lost when it panics, so that the poll the ring
    /// brings finds the one or the other; the wait for each ring is a hang guard, not a time
    /// the test expects. Catches a panic that rings nobody (its loss heard only at the next
    /// step) and a ring that comes before the answer or its loss is there to find.
    #[test]
    fn a_task_rings_once_its_answer_or_its_loss_is_there() {
        let guard = std::time::Duration::from_secs(120);
        let (rang, rings) = mpsc::channel();
        let mut pool = Pool::named(1, "js-test").expect("a pool");
        pool.set_wake(Wake::new(move || {
            let _ = rang.send(());
        }));
        let answered = pool.run(u64::MAX, || 7);
        rings.recv_timeout(guard).expect("the task rang");
        assert_eq!(answered.poll(0), Poll::Answered(7));
        let lost = pool.run(u64::MAX, || -> u32 { panic!("a task that panics") });
        rings
            .recv_timeout(guard)
            .expect("the task that panicked rang");
        assert_eq!(lost.poll(0), Poll::Unanswered("ended without an answer"));
    }

    /// A writer that keeps what is written; clones share one buffer.
    #[derive(Clone, Default)]
    struct Lines(Arc<Mutex<Vec<u8>>>);

    impl io::Write for Lines {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.0
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .extend_from_slice(bytes);
            Ok(bytes.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    /// Asserts that what a task logs on a thread of the pool reaches the subscriber of the
    /// thread that asked for it, and that a task the same pool thread runs next for a thread
    /// with no subscriber of its own does not reach it, though that subscriber is still live;
    /// the wait for each ring is a hang guard, not a time the test expects. Catches a pool
    /// whose threads log to their own default, which drops every line of a removal off the
    /// worker that a capture of the caller's thread (the Mac runtime's tests of what a run
    /// logs) waits for, and one that keeps an earlier caller's subscriber for a later caller.
    #[test]
    fn a_task_logs_to_the_subscriber_of_the_thread_that_asked_for_it() {
        let guard = std::time::Duration::from_secs(120);
        let (rang, rings) = mpsc::channel();
        let mut pool = Pool::named(1, "js-test").expect("a pool");
        pool.set_wake(Wake::new(move || {
            let _ = rang.send(());
        }));
        let lines = Lines::default();
        let capture = crate::test_tracing::capture(lines.clone(), tracing::Level::INFO);
        let heard = pool.run(u64::MAX, || tracing::info!("from the pool's thread"));
        rings.recv_timeout(guard).expect("the first task rang");
        assert_eq!(heard.poll(0), Poll::Answered(()));
        let unheard = std::thread::scope(|scope| {
            scope
                .spawn(|| pool.run(u64::MAX, || tracing::info!("from a caller with none")))
                .join()
                .expect("the caller with no subscriber")
        });
        rings.recv_timeout(guard).expect("the second task rang");
        assert_eq!(unheard.poll(0), Poll::Answered(()));
        drop(capture);
        assert!(io::Write::flush(&mut lines.clone()).is_ok());
        let logged = String::from_utf8(lines.0.lock().expect("lock").clone()).expect("utf-8");
        assert!(logged.contains("from the pool's thread"), "{logged}");
        assert!(!logged.contains("from a caller with none"), "{logged}");
    }
}
