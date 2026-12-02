//! The real agent's bound on its jobs by the server's silence, over the lifecycle alone.

use super::*;

fn host() -> HostId {
    HostId::new("h000").expect("a host id")
}

fn capacity() -> Resources {
    Resources::new(8_000, 16 << 30, 1, Some("gpu-a".to_owned())).expect("resources")
}

/// A scratch and a state root under a directory of the test's own.
fn roots(dir: &TestDir) -> (TestDir, TestDir) {
    let scratch = private_dir(dir.path(), "scratch").expect("a private scratch root");
    let state = private_dir(dir.path(), "state").expect("a private state root");
    (scratch, state)
}

/// Asserts which limits the lifecycle takes: one that the stop grace leaves room in, and
/// none (which clears the limit), are taken; the limit of the design's minimum, ten minutes,
/// is refused by an agent whose stop grace is an hour. Catches a refused welcome that is
/// handed on as taken, and a limit the lifecycle's own check never sees.
#[test]
fn a_limit_the_stop_grace_leaves_no_room_in_is_not_taken() {
    let dir = TestDir::under(std::env::temp_dir(), "real-silence-limit");
    let ten_minutes = Some(Duration::from_secs(600));
    let mut small = RealAgent::new(dir.path(), &host(), &capacity()).expect("a real agent");
    assert!(small.set_silence_limit(ten_minutes));
    assert!(small.set_silence_limit(None));

    let other = TestDir::under(std::env::temp_dir(), "real-silence-limit-long-grace");
    let hour = Duration::from_secs(3_600);
    let mut slow = RealAgent::start(roots(&other), &capacity(), hour).expect("a real agent");
    assert!(!slow.set_silence_limit(ten_minutes));
    assert!(slow.set_silence_limit(None));
}
