//! A job's non-file memory second by second (`memory_series`), as the runtime recorded it: it
//! is read with the job's usage when the job has ended, listed in its result, and counted in
//! what the result weighs when the log tails are cut to fit a heartbeat; while the job runs, the
//! last point recorded so far is listed as what it holds now (`memory_bytes`).

use js_agent_wire::limits::MAX_MEMORY_BYTES;
use js_agent_wire::{LogTail, MemorySeries};

use super::Harness;
use super::per_job::{job_start, listing, start};

/// A series of 128 points of 512 MiB, as long as a series gets.
fn series() -> MemorySeries {
    MemorySeries {
        granularity_secs: 2,
        points: vec![512; 128],
        run_usec: 256_000_000,
        partial: false,
        counts_swap: false,
    }
}

/// Proves what the runtime recorded of a job's memory reaches the job's listed result, and only
/// that job's: a job whose runtime recorded a series lists it as `memory_series`, and a job
/// whose runtime recorded none lists none. Catches a result that leaves the series out, one
/// that invents an empty series for a job that has none, and the series of one job on another's
/// result.
#[test]
fn a_jobs_memory_series_reaches_its_result_and_an_unrecorded_one_is_absent() {
    let mut h = Harness::new("job-memory-series");
    h.apply(vec![job_start(start("j1")), job_start(start("j2"))]);
    h.fake.report_memory_series("j1", series());
    h.fake.exit("j1", 0);
    h.fake.exit("j2", 0);
    h.life.step();
    let result = |job_id: &str| listing(&h, job_id).result.expect("a result");
    assert_eq!(result("j1").memory_series, Some(series()));
    assert_eq!(result("j2").memory_series, None);
    assert_eq!(result("j1").cpu_series, None);
}

/// Proves a series counts in the weight of the result when the log tails are cut to fit a
/// heartbeat: a budget that holds a job's result with its tail whole, series left out, cuts
/// the tail of the same job once its series is in. Catches a result whose series is sent
/// but not weighed, which would send a heartbeat larger than its budget.
#[test]
fn a_memory_series_is_weighed_with_its_result() {
    let tail = LogTail {
        stdout: "x".repeat(2000),
        ..LogTail::default()
    };
    let cut = |name: &str, with_series: bool, budget: Option<usize>| {
        let mut h = Harness::new(name);
        h.apply(vec![job_start(start("j1"))]);
        h.fake.print("j1", tail.clone());
        if with_series {
            h.fake.report_memory_series("j1", series());
        }
        h.fake.exit("j1", 0);
        h.life.step();
        let result = listing(&h, "j1").result.expect("a result");
        // The key that holds the result in the listing adds 10 bytes to it, and the comma
        // after it one more.
        let weight = serde_json::to_vec(&result).expect("json").len() + 11;
        h.life
            .fit_log_tails(budget.unwrap_or(weight), &mut Vec::new());
        let result = listing(&h, "j1").result.expect("a result");
        (weight, result.log_tail.expect("a tail").truncated)
    };
    let (plain, plain_cut) = cut("weigh-plain-mem", false, None);
    assert!(!plain_cut, "a result that fits its budget keeps its tail");
    let (_, series_cut) = cut("weigh-series-mem", true, Some(plain));
    assert!(series_cut, "the series is part of the weight");
}

/// Proves a running job is listed with what it holds now, the last point of the series its
/// runtime has recorded so far, read at each step that sees it running: 768 MiB from 512, 1024
/// and 768 MiB, then 2048 MiB once the series grows; that a series with no point, a runtime
/// that records none, and a job that has ended list none; and that a figure past the wire's
/// most is listed at that most. Catches the largest point listed as the job's now, a figure
/// kept from an earlier step, one listed for a job that ended (its memory is gone), a 0 invented
/// for a job whose memory is not recorded, and a figure the heartbeat's budget did not weigh.
#[test]
fn a_running_job_lists_the_last_point_of_its_series_as_what_it_holds() {
    const MIB: u64 = 1 << 20;
    let mut h = Harness::new("job-memory-now");
    h.apply(vec![job_start(start("j1")), job_start(start("j2"))]);
    let now = |h: &Harness, job_id: &str| listing(h, job_id).memory_bytes;
    let recorded = |points: Vec<u32>| MemorySeries {
        granularity_secs: 1,
        run_usec: u64::try_from(points.len()).unwrap() * 1_000_000,
        points,
        partial: false,
        counts_swap: false,
    };
    h.fake.report_memory_series("j1", recorded(Vec::new()));
    h.life.step();
    assert_eq!((now(&h, "j1"), now(&h, "j2")), (None, None));
    h.fake
        .report_memory_series("j1", recorded(vec![512, 1024, 768]));
    h.life.step();
    assert_eq!((now(&h, "j1"), now(&h, "j2")), (Some(768 * MIB), None));
    h.fake
        .report_memory_series("j1", recorded(vec![512, 1024, 768, 2048]));
    h.life.step();
    assert_eq!(now(&h, "j1"), Some(2048 * MIB));
    h.fake.report_memory_series("j2", recorded(vec![u32::MAX]));
    h.life.step();
    assert_eq!(now(&h, "j2"), Some(MAX_MEMORY_BYTES));
    h.fake.exit("j1", 0);
    h.life.step();
    assert_eq!(now(&h, "j1"), None);
}
