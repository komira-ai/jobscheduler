//! Small helpers shared by the modules.

use std::future::pending;
use std::panic::{AssertUnwindSafe, catch_unwind, resume_unwind};
use std::sync::atomic::{AtomicU64, Ordering};

use tokio::sync::oneshot;
use tokio::task::spawn_blocking;

/// The calls of [`blocking`] the process has made: each one a task on the runtime's pool for
/// blocking calls, what `js_blocking_tasks_total` serves.
static BLOCKING_TASKS: AtomicU64 = AtomicU64::new(0);

/// `value` when there is one; otherwise a future that never completes. A channel whose
/// sender is gone has no more to say, and the caller waits on its other events (a
/// shutdown) instead of ending the server or spinning.
pub(crate) async fn or_pending<T>(value: Option<T>) -> T {
    match value {
        Some(value) => value,
        None => pending().await,
    }
}

/// Runs `work` on the runtime's pool for blocking calls and waits for it without holding
/// up a worker: for file writes and syncs, store calls, and any other call that blocks,
/// which an async handler must not make itself. Inside [`crate::host_lane::on_host_lane`] it
/// runs on the host lane's threads instead, which wait behind no other work of the server.
/// A panic in `work` is raised again in the caller. Made while a request is served
/// ([`crate::cost`]), the hand-off and the statements `work` sends are counted as that
/// request's.
pub(crate) async fn blocking<T: Send + 'static>(work: impl FnOnce() -> T + Send + 'static) -> T {
    BLOCKING_TASKS.fetch_add(1, Ordering::Relaxed);
    let spent = crate::cost::handing_off();
    let (answer, answered) = oneshot::channel();
    let job = move || {
        let open = crate::cost::open(spent);
        let done = catch_unwind(AssertUnwindSafe(work));
        // Closed first, so the statements the work sent are on the request's count before the
        // caller has its answer and may read the count.
        drop(open);
        // The caller may have gone (its request was dropped): the answer is then for no one.
        let _ = answer.send(done);
    };
    // Both hand the job off and return at once; the one wait is the answer's, below.
    match crate::host_lane::on_lane() {
        true => crate::host_lane::hand(Box::new(job)),
        false => drop(spawn_blocking(job)),
    }
    // A job is dropped unrun only when the runtime shuts down, which drops this task too.
    match or_pending(answered.await.ok()).await {
        Ok(done) => done,
        Err(failed) => resume_unwind(failed),
    }
}

/// How many tasks [`blocking`] has run on the runtime's pool for blocking calls since the process
/// started, whichever server of the process ran them.
pub(crate) fn blocking_tasks() -> u64 {
    BLOCKING_TASKS.load(Ordering::Relaxed)
}

#[cfg(test)]
mod tests {
    use std::future::Future;
    use std::sync::Mutex;
    use std::task::{Context, Poll, Waker};
    use std::thread::{self, ThreadId};

    use super::*;

    /// Asserts that the work runs on a thread of its own, not on the thread of the task
    /// that awaits it (the single thread of this test's runtime), and that a panic in
    /// the work reaches the caller as a panic, and that the call is counted. It catches a
    /// helper that calls the work inline, which would block the runtime on a file sync, one
    /// that swallows a panic, and one that the count of blocking tasks misses.
    #[tokio::test]
    async fn work_runs_off_the_task_and_its_panic_is_raised() {
        // Both jobs are plain functions, so one instantiation of the helper runs both.
        static RAN_ON: Mutex<Option<ThreadId>> = Mutex::new(None);
        fn record() {
            *RAN_ON.lock().unwrap() = Some(thread::current().id());
        }
        fn fail() {
            panic!("the work failed");
        }
        let jobs: [fn(); 2] = [record, fail];
        let before = blocking_tasks();
        blocking(jobs[0]).await;
        // Other tests of the process run tasks too, so the count is at least one more.
        assert!(blocking_tasks() > before);
        let ran_on = *RAN_ON.lock().unwrap();
        assert!(ran_on.is_some());
        assert_ne!(ran_on, Some(thread::current().id()));
        let panicked = tokio::spawn(blocking(jobs[1])).await;
        assert!(panicked.unwrap_err().is_panic());
    }

    /// Asserts that a value is passed through and that no value never completes.
    #[test]
    fn passes_a_value_and_waits_for_none() {
        let mut cx = Context::from_waker(Waker::noop());
        let mut ready = std::pin::pin!(or_pending(Some(3u8)));
        assert_eq!(ready.as_mut().poll(&mut cx), Poll::Ready(3u8));
        let mut waiting = std::pin::pin!(or_pending(None::<u8>));
        assert_eq!(waiting.as_mut().poll(&mut cx), Poll::Pending);
    }
}
