use std::sync::mpsc::{self, RecvTimeoutError};
use std::thread;
use std::time::Duration;

use super::*;
use crate::util::blocking;

/// The longest the runtime's one blocking thread stays taken when the test does not let it
/// go first: the bound of a failing run, which a passing one never reaches.
const TAKEN: Duration = Duration::from_secs(5);

/// Asserts that a blocking call made inside [`on_host_lane`] is answered while the runtime's
/// one thread for blocking calls is taken, on a thread that is neither that one nor the
/// task's, and that the mark of the lane holds only inside it. It catches a lane that hands
/// its work to the shared pool, which waits there behind whatever holds it: the thread would
/// then be let go only by its bound, not by the test.
#[test]
fn a_call_on_the_lane_is_answered_while_the_shared_pool_is_taken() {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(1)
        .max_blocking_threads(1)
        .build()
        .unwrap();
    let (release, released) = mpsc::channel::<()>();
    let (started, began) = mpsc::channel::<thread::ThreadId>();
    let taken = runtime.spawn_blocking(move || {
        started.send(thread::current().id()).unwrap();
        released.recv_timeout(TAKEN)
    });
    let shared = began.recv().unwrap();
    let (ran_on, marked, outside) = runtime.block_on(async {
        let (ran_on, marked) = on_host_lane(async {
            let ran_on = blocking(|| thread::current().id()).await;
            (ran_on, on_lane())
        })
        .await;
        (ran_on, marked, on_lane())
    });
    drop(release);
    let let_go = runtime.block_on(taken).unwrap();
    assert_eq!(
        let_go,
        Err(RecvTimeoutError::Disconnected),
        "let go by the test"
    );
    assert_ne!(ran_on, shared);
    assert_ne!(ran_on, thread::current().id());
    assert!(marked);
    assert!(!outside);
}

/// Asserts that a panic in work on the lane reaches the caller as a panic, and that the lane
/// still answers after it. It catches a lane that swallows a panic (the caller would wait for
/// ever) and one whose thread a panic ends.
#[tokio::test]
async fn a_panic_on_the_lane_is_raised_in_the_caller_and_the_lane_goes_on() {
    fn fail() {
        panic!("the work failed");
    }
    for _ in 0..THREADS + 1 {
        let panicked = tokio::spawn(on_host_lane(blocking(fail))).await;
        assert!(panicked.unwrap_err().is_panic());
    }
    assert_eq!(on_host_lane(blocking(|| 7)).await, 7);
}
