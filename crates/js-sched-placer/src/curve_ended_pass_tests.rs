//! What a curve host's CPU sum holds of a job whose allocation is not freed yet though its host has
//! reported its end, through whole passes over the job tables: a host of 88 cores, and a class
//! `compile` whose runs use four cores for their first 200 s and a quarter core to 240 s. The sum
//! is over running jobs, so such a job is no term of it, and what it used of the newest window is
//! not left in the reading's correction; a job that ended any other way may still run, and stays.

use std::time::Duration;

use js_jobs::{
    AllocationRecord, AttemptOutcome, AttemptRecord, EndReason, JobEnd, JobId, JobState, NewJob,
    Output, ResourceUsage,
};
use js_state::Clock as _;

use super::super::tests::reading;
use super::{MIB, NOW_MS, Silent, offering, pass, placer_in, running};
use crate::curves::CurveSettings;
use crate::engine::rig::{Tables, at, host, store};
use crate::place::SchedPlacer;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{busy_until, spec_of_class, teach};

/// What a job of `compile` is charged in its first 200 s, in millicores.
const COMPILE: u64 = 4_000;

/// A placer that books the host `a` by curve, with `compile` taught (24 runs). The runs are recorded
/// in tables of their own: they take longer than the store's clock may run before [`NOW_MS`].
fn placer() -> SchedPlacer {
    let (placer, _clock) = placer_in(Curves::On, CurveSettings::default());
    let points = busy_until(200, 64, 240);
    teach(
        placer.engine().sizes(),
        &Tables::new(),
        ("compile", 24),
        &points,
    );
    placer
}

/// Moves the store's clock to `ms`, which it must not have passed by more than the millisecond each
/// commit of the events of one instant takes.
fn clock_to(tables: &Tables, ms: u64) {
    tables.set_ms(ms);
    let now = tables.clock.now().as_duration().as_millis();
    let past = now.checked_sub(u128::from(ms));
    assert!(past.is_some_and(|past| past < 50), "{now} for {ms}");
}

/// Records the running job `id` of `compile` on `a`, started at the store's time now: its
/// allocation.
fn compile(tables: &Tables, id: &str) -> AllocationRecord {
    running(tables, (id, "compile"), (COMPILE, true))
}

/// An exit with code 0 after `cpu` of CPU time, or with no usage reported.
fn exit(cpu: Option<Duration>) -> JobEnd {
    let usage = cpu.map(|cpu_time| ResourceUsage {
        cpu_time,
        peak_memory_bytes: 64 * MIB,
        cpu_throttle: None,
        cpu_pressure_some: None,
        cpu_peak: None,
        peak_swap_bytes: None,
        peak_open_files: None,
    });
    let output = Output {
        usage,
        ..Output::default()
    };
    JobEnd::Exited {
        exit_code: 0,
        output,
    }
}

fn job(id: &str) -> JobId {
    JobId::parse(id).unwrap()
}

/// Queues the job `id` that names `cpu` millicores and 64 MiB.
fn queue(tables: &Tables, id: &str, cpu: u64) {
    let new = NewJob {
        id: Some(job(id)),
        spec: spec_of_class(id, cpu, 64 * MIB),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
}

/// The sum of `a` as the last walk began: now, and 60 s ahead.
fn sum(placer: &SchedPlacer) -> [u64; 2] {
    let table = placer.engine().book.tables[&host("a")].clone();
    [0, 60_000].map(|at_ms| table.total_at(at_ms))
}

/// `a` is read twice, the newest window 5 s long and closed at [`NOW_MS`], with `used` millicores
/// busy over it.
fn read(placer: &SchedPlacer, used: u64) {
    let mut engine = placer.engine();
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, used)), at(NOW_MS));
}

/// How long each of 16 compiles of one host ran and how long before a pass it had ended, in
/// milliseconds, none of them freed yet: recorded on a farm host as one pass ran, 5 other jobs
/// running beside them.
const RECORDED: [(u64, u64); 16] = [
    (56_500, 55_000),
    (56_400, 55_000),
    (40_400, 55_000),
    (50_800, 45_000),
    (59_100, 45_000),
    (98_100, 45_000),
    (66_900, 45_000),
    (67_000, 45_000),
    (51_100, 45_000),
    (93_300, 34_000),
    (73_500, 22_000),
    (120_600, 22_000),
    (33_800, 22_000),
    (35_600, 11_000),
    (44_200, 8_000),
    (41_700, 8_000),
];

/// Asserts the sum of a host rebuilt from the leases and runs recorded on one ([`RECORDED`]): 5
/// running compiles and 16 whose exits the host reported 8 to 55 s ago and has not confirmed
/// removed. The host is booked the 5 that run, 20 000 m now and 60 s ahead, though the store and
/// the scheduler still hold all 21 bookings, and a job of 30 000 m is placed there. Catches the 16
/// charged as if they ran (84 000 m of 88 000 m, the job refused on a host running 20 000 m), and
/// their bookings counted as leases of the scheduler's once they are no jobs of the sum.
#[test]
fn jobs_whose_exit_the_host_reported_are_not_charged_and_a_waiting_job_takes_their_room() {
    let tables = Tables::new();
    let placer = placer();
    // The starts and the ends in the order of the clock: (when, the job, whether it ends).
    let mut events: Vec<(u64, String, bool)> = Vec::new();
    for (index, (ran, ago)) in RECORDED.into_iter().enumerate() {
        let id = format!("ended-{index:02}");
        events.push((NOW_MS - ago - ran, id.clone(), false));
        events.push((NOW_MS - ago, id, true));
    }
    events.extend((0..5).map(|index| (NOW_MS - 20_000, format!("runs-{index}"), false)));
    events.sort();
    for (when, id, ends) in events {
        clock_to(&tables, when);
        if ends {
            let cpu = Duration::from_secs(200);
            tables.jobs.end_job(&job(&id), exit(Some(cpu))).unwrap();
        } else {
            compile(&tables, &id);
        }
    }
    clock_to(&tables, NOW_MS);
    queue(&tables, "next", 30_000);
    let placed = pass(&placer, &tables, offering(96_800), &Silent);
    assert_eq!(placed, [job("next")]);
    let sums = placer.curve_view().unwrap().host_sums;
    assert_eq!(sums[&host("a")].now, 5 * COMPILE + 30_000);
    assert!(pass(&placer, &tables, offering(96_800), &Silent).is_empty());
    assert_eq!(sum(&placer), [5 * COMPILE + 30_000; 2]);
}

/// Asserts that what an ended job used of the newest window is taken out of the reading by its own
/// measured CPU time, so it stays in no part of the sum: beside a running compile (4000 m), `long`
/// ran 57.5 s at a mean of 6000 m and ended halfway through the 5 s window (3000 m of it), `short`
/// used 2.001 s of CPU time in the one second it ran inside the window (400 m of it), and `before`
/// ended as the window opened (none of it). The window reads 8400 m and the sum is the running
/// compile's 4000 m with the 1000 m the window shows beyond the jobs, now, and 4020 m 60 s ahead
/// (2 % of the 1000 m). Catches an ended job's past use left in the correction,
/// its mean charged for the whole window, and use of before the window taken out of it.
#[test]
fn what_an_ended_job_used_of_the_window_is_taken_out_of_the_reading() {
    let tables = Tables::new();
    let placer = placer();
    clock_to(&tables, NOW_MS - 60_000);
    for id in ["before", "long", "runs"] {
        compile(&tables, id);
    }
    let end = |id: &str, at_ms: u64, cpu_ms: u64| {
        clock_to(&tables, at_ms);
        let cpu = Some(Duration::from_millis(cpu_ms));
        tables.jobs.end_job(&job(id), exit(cpu)).unwrap();
    };
    end("before", NOW_MS - 5_000, 330_000);
    clock_to(&tables, NOW_MS - 4_000);
    compile(&tables, "short");
    end("short", NOW_MS - 3_000, 2_001);
    end("long", NOW_MS - 2_500, 345_000);
    clock_to(&tables, NOW_MS);
    read(&placer, 8_400);
    assert!(pass(&placer, &tables, offering(96_800), &Silent).is_empty());
    assert_eq!(sum(&placer), [5_000, 4_020]);
}

/// Asserts that an ended job that reported no usage is no term either, and that its unknown use of
/// the window stays in the correction, which fades: beside a running compile, `silent` ended
/// halfway through a window that reads 7000 m, and the sum is 7000 m now (4000 m and the
/// correction's 3000 m) and 4060 m 60 s ahead (2 % of the correction). Catches a guess of the use
/// of a job nothing was measured of, and such a job still charged its curve.
#[test]
fn an_ended_job_with_no_usage_is_not_charged_and_its_use_stays_in_the_reading() {
    let tables = Tables::new();
    let placer = placer();
    clock_to(&tables, NOW_MS - 60_000);
    compile(&tables, "runs");
    compile(&tables, "silent");
    clock_to(&tables, NOW_MS - 2_500);
    tables.jobs.end_job(&job("silent"), exit(None)).unwrap();
    clock_to(&tables, NOW_MS);
    read(&placer, 7_000);
    assert!(pass(&placer, &tables, offering(96_800), &Silent).is_empty());
    assert_eq!(sum(&placer), [7_000, 4_060]);
}

/// What a test does to a job that runs, so its allocation is releasing.
type Act = Box<dyn Fn(&Tables, &JobId)>;

/// Asserts that a job whose host has not said it ended stays charged while its allocation is
/// releasing: one asked to be cancelled, one lost, one whose host was silent, one cancelled, and
/// one whose attempt was stopped and queued again are each a compile's 4000 m, now and 60 s ahead.
/// Catches a releasing allocation taken for an ended container, which would book a host past what
/// still runs on it.
#[test]
fn a_releasing_job_its_host_has_not_reported_ended_stays_charged() {
    let stopped = AttemptRecord {
        outcome: AttemptOutcome::HostLost,
        exit_code: None,
        reason: None,
        start_failure: None,
        start_failure_detail: None,
        usage: None,
    };
    let cancelled = JobEnd::Cancelled {
        exit_code: None,
        output: Output::default(),
    };
    let cases: [(&str, Act); 5] = [
        (
            "cancel asked",
            Box::new(|tables, id| {
                tables.jobs.request_cancel(id).unwrap();
                tables.jobs.mark_releasing(id).unwrap();
            }),
        ),
        (
            "cancelled",
            Box::new(move |tables, id| {
                tables.jobs.request_cancel(id).unwrap();
                tables.jobs.end_job(id, cancelled.clone()).unwrap();
            }),
        ),
        (
            "host silent",
            Box::new(|tables, id| drop(tables.jobs.end_job(id, JobEnd::HostSilent).unwrap())),
        ),
        (
            "lost",
            Box::new(|tables, id| drop(tables.jobs.end_job(id, JobEnd::Lost).unwrap())),
        ),
        (
            "queued again",
            Box::new(move |tables, id| {
                let later = store(NOW_MS + 600_000);
                tables.jobs.retry_txn(id, stopped.clone(), later).unwrap();
            }),
        ),
    ];
    for (case, act) in cases {
        let tables = Tables::new();
        let placer = placer();
        clock_to(&tables, NOW_MS - 60_000);
        compile(&tables, "releasing");
        clock_to(&tables, NOW_MS - 10_000);
        act(&tables, &job("releasing"));
        clock_to(&tables, NOW_MS);
        assert!(pass(&placer, &tables, offering(96_800), &Silent).is_empty());
        assert_eq!(sum(&placer), [COMPILE; 2], "{case}");
    }
}

/// Asserts when the record of a job the engine has already read is read again: not while its
/// allocation is booked; once its allocation is releasing, at each pass until a read finds the end
/// (one that fails leaves the job charged), and not after. A job that failed is as ended as one
/// that succeeded, one freed is gone, and its memory stays in the host's memory sum until then.
/// Catches an end never seen because the start was known, a failed read that drops the charge, and
/// a read of every ended job at every pass.
#[test]
fn an_ended_jobs_record_is_read_again_until_its_end_is_found() {
    let tables = Tables::new();
    let placer = placer();
    clock_to(&tables, NOW_MS - 60_000);
    let booked = compile(&tables, "ends");
    placer.read_live_curves(&tables.jobs, std::slice::from_ref(&booked));
    let charged = || {
        let table = placer.engine().table_of(&host("a"), at(NOW_MS));
        [0, 60_000].map(|at_ms| table.total_at(at_ms))
    };
    let reads = |row: &AllocationRecord| {
        let _ = tables.store.take_reads();
        placer.read_live_curves(&tables.jobs, std::slice::from_ref(row));
        tables.store.take_reads().len()
    };
    assert_eq!((reads(&booked), charged()), (0, [COMPILE; 2]));
    clock_to(&tables, NOW_MS - 10_000);
    let failed = JobEnd::Exited {
        exit_code: 1,
        output: Output::default(),
    };
    let ended = tables.jobs.end_job(&job("ends"), failed).unwrap();
    assert_eq!(ended.state, JobState::Failed);
    let row = |tables: &Tables| tables.jobs.get_allocation(&job("ends")).unwrap().unwrap();
    let releasing = row(&tables);
    tables.store.fail_read_after(0);
    placer.read_live_curves(&tables.jobs, std::slice::from_ref(&releasing));
    assert_eq!(charged(), [COMPILE; 2], "the read failed");
    assert_eq!((reads(&releasing), charged()), (1, [0; 2]));
    assert_eq!((reads(&releasing), charged()), (0, [0; 2]));
    assert_eq!(
        placer.engine().book.live[&job("ends")].memory_bytes,
        64 * MIB
    );
    tables.jobs.free(&job("ends"), EndReason::Exited).unwrap();
    assert_eq!(reads(&row(&tables)), 0);
    assert!(placer.engine().book.live.is_empty());
}
