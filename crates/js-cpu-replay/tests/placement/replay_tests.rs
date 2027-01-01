//! The host's waited share on runs given by hand: the most of its running runs' shares, at most
//! the whole step.

use js_cpu_replay::runs::{Run, RunEnd};
use js_types::{CpuSeries, MemorySeries};

use super::{Placed, waited_share};

/// A run of `wall_secs` of class 0, with no waiting recorded.
fn run_of(wall_secs: u64) -> Run {
    Run {
        arrive_ms: 0,
        wait_ms: 0,
        start_ms: 0,
        wall_ms: wall_secs * 1000,
        end: RunEnd::Ok,
        class: 0,
        target: None,
        kind: Some(1),
        client: 0,
        priority: 0,
        asked_milli: 0,
        asked_mib: 0,
        wall_limit_secs: 3600,
        booked_milli: 1000,
        booked_mib: 100,
        host: 0,
        cpu_usec: wall_secs * 500_000,
        peak_mib: 100,
        peak_swap_mib: None,
        cpu_series: CpuSeries::new(8, vec![8; 2], wall_secs * 1_000_000, false),
        memory_series: MemorySeries::new(8, vec![100; 2], wall_secs * 1_000_000, false),
        waited_usec: None,
    }
}

#[test]
fn a_hosts_waited_share_is_the_most_of_its_running_runs_and_at_most_the_whole_step() {
    let at = Placed {
        host: 0,
        placed_ms: 0,
        started_ms: 0,
        ends_ms: 10_000,
    };
    let waited = |usec| Run {
        waited_usec: usec,
        ..run_of(10)
    };
    // A quarter, a half, twice its run, and none recorded.
    let runs = [
        waited(Some(2_500_000)),
        waited(Some(5_000_000)),
        waited(Some(20_000_000)),
        waited(None),
    ];
    assert_eq!(waited_share(&runs, &[]), 0);
    assert_eq!(waited_share(&runs, &[(3, at)]), 0);
    assert_eq!(waited_share(&runs, &[(0, at), (3, at)]), 250_000);
    assert_eq!(waited_share(&runs, &[(0, at), (1, at)]), 500_000);
    assert_eq!(waited_share(&runs, &[(0, at), (2, at)]), 1_000_000);
    // A run of no wall time counts as one of a millisecond.
    let instant = Run {
        waited_usec: Some(1),
        wall_ms: 0,
        ..run_of(10)
    };
    assert_eq!(waited_share(&[instant], &[(0, at)]), 1_000);
}
