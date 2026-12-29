//! The `recorded` test's judge on its own: the plan of the farm's recorded evening burst read from
//! js-cpu-replay's file of runs, what a run measures as a stand-in plays it, and the verdict on
//! what the hosts held, on the burst as the farm itself placed it and on runs written out here.
//! Nothing here waits, starts a program or opens a socket. The counts and sizes asserted of the
//! recorded runs are the checked-in file's: a new file of runs changes them with it.

use std::collections::BTreeMap;
use std::io::Write;
use std::sync::OnceLock;

use flate2::Compression;
use flate2::write::GzEncoder;
use js_cpu_replay::runs::{Host as FileHost, Run, RunEnd, Runs};
use js_server_blackbox::held::{Held, LIMITS, Limits, Placements, gib, judge};
use js_server_blackbox::measured::{Measured, Outcome};
use js_server_blackbox::profile::{Class, GIB, JobName, MIB, Phase};
use js_server_blackbox::recorded::{
    EVENING_BURST, Host, Part, Plan, RECORDED, ReadError, SIZE_CLASS_LABEL, SIZE_FALLBACK_LABEL,
    class_name, read, submit_of,
};
use js_types::{CpuSeries, MemorySeries};

/// The farm's recorded runs, read once: every test here only reads them.
fn recorded() -> &'static Runs {
    static RUNS: OnceLock<Runs> = OnceLock::new();
    RUNS.get_or_init(|| read(RECORDED).expect("the recorded runs read"))
}

/// The plan of the evening burst, made once: every test here only reads it.
fn burst() -> &'static Plan {
    static PLAN: OnceLock<Plan> = OnceLock::new();
    PLAN.get_or_init(|| Plan::of(recorded(), EVENING_BURST))
}

/// The length of the evening burst, in milliseconds: from its opening to its close.
const BURST_MS: u64 = EVENING_BURST.close_ms - EVENING_BURST.open_ms;

/// The played runs of `plan` that `keep` selects (by their place in the play), each started on
/// the host the farm ran it on at the time the farm started it, and ended when its run ended.
fn as_the_farm_placed(plan: &Plan, keep: impl Fn(usize) -> bool) -> Placements {
    let mut placements = Placements::new();
    let kept = plan.play.iter().enumerate().filter(|(at, _)| keep(*at));
    for (_, job) in kept {
        let run = &job.run;
        let start = run.arrive_ms + run.wait_ms + run.start_ms - plan.part.open_ms;
        let host = &plan.hosts[usize::try_from(run.host).expect("a host index")].name;
        placements.start(host, &job.id, start).expect("one start");
        assert!(placements.end(host, &job.id, start + run.wall_ms));
    }
    placements
}

/// A run written out here: arriving at `arrive_ms`, running `wall_ms`, of class `class`, with no
/// series, holding `peak_mib` and using a core.
fn run(arrive_ms: u64, wall_ms: u64, class: u32, peak_mib: u64) -> Run {
    Run {
        arrive_ms,
        wait_ms: 0,
        start_ms: 0,
        wall_ms,
        end: RunEnd::Ok,
        class,
        target: None,
        kind: None,
        client: 0,
        priority: 0,
        asked_milli: 0,
        asked_mib: 0,
        wall_limit_secs: 600,
        booked_milli: 1000,
        booked_mib: peak_mib,
        host: 0,
        cpu_usec: wall_ms * 1000,
        peak_mib,
        peak_swap_mib: None,
        cpu_series: None,
        memory_series: None,
        waited_usec: None,
    }
}

/// Runs written out here on two hosts of 16 cores, 10 GiB of memory and 2 GiB of swap, the
/// second with no memory cap reported.
fn runs_of(runs: Vec<Run>) -> Runs {
    let host = |cap| FileHost {
        cpu_millis: 16_000,
        memory_bytes: 10 * GIB,
        swap_bytes: 2 * GIB,
        memory_cap_bytes: cap,
    };
    Runs {
        origin_ms: 0,
        window_ms: (0, 0),
        hosts: vec![host(Some(10 * GIB)), host(None)],
        names: BTreeMap::new(),
        runs,
    }
}

/// A part of runs written out here: from 1,000 s to 2,000 s of their file, four runs of a class
/// teaching.
const PART: Part = Part {
    open_ms: 1_000_000,
    close_ms: 2_000_000,
    keep: 4,
};

/// The whole of [`PART`], in milliseconds.
const PART_MS: u64 = PART.close_ms - PART.open_ms;

/// Each of `jobs` (an id and when it starts) started on `host-1` and ended when its run ended in
/// `plan`.
fn placed(plan: &Plan, jobs: &[(&str, u64)]) -> Placements {
    let mut placements = Placements::new();
    for (id, start) in jobs {
        let (job, _) = plan.job(id).expect("a job of the plan");
        placements.start("host-1", id, *start).expect("one start");
        assert!(placements.end("host-1", id, start + job.run.wall_ms));
    }
    placements
}

// ---- the recorded runs and the plan of the evening burst --------------------------------------

/// Asserts that js-cpu-replay's file of runs reads with its own reader: three hosts of 112 cores,
/// about 213 GiB and 64 GiB of swap, and its 105,451 runs.
#[test]
fn the_recorded_runs_read_with_the_replays_own_reader() {
    let runs = recorded();
    assert_eq!(runs.runs.len(), 105_451);
    assert_eq!(runs.hosts.len(), 3);
    for host in &runs.hosts {
        assert_eq!(host.cpu_millis, 112_000);
        assert_eq!(host.swap_bytes, 68_719_472_640);
        assert_eq!(host.memory_cap_bytes, Some(host.memory_bytes));
    }
}

/// Asserts that bytes that are not gzip'd text, and gzip'd text that is not a file of runs, are
/// refused, each by what is wrong.
#[test]
fn a_file_that_is_not_gzipd_runs_is_refused() {
    let unpack = read(b"not gzip'd").expect_err("not gzip'd");
    assert!(matches!(unpack, ReadError::Unpack(_)), "{unpack}");
    assert!(
        unpack
            .to_string()
            .starts_with("the file of runs does not unpack: "),
        "{unpack}"
    );
    let mut gz = GzEncoder::new(Vec::new(), Compression::default());
    gz.write_all(b"# not runs\n").expect("gzip");
    let text = read(&gz.finish().expect("gzip")).expect_err("not runs");
    assert_eq!(
        text.to_string(),
        "the file of runs does not read: the first line is not \"# js-cpu-replay runs 1\""
    );
}

/// Asserts the plan of the evening burst: the three hosts named `host-1` to `host-3` with the
/// cores, memory and swap the file records; the 1,458 runs that arrived from its opening to its
/// close played in arrival order; the 6,437 runs that teach, each ended before the opening, in
/// the order they ended; and the three runs running at the opening in neither.
#[test]
fn the_evening_burst_plays_its_runs_on_host_1_to_3_after_the_runs_that_teach() {
    let plan = burst();
    let memory = [228_645_044_224, 228_646_187_008, 228_653_490_176];
    let hosts: Vec<Host> = memory
        .iter()
        .enumerate()
        .map(|(at, memory_bytes)| Host {
            name: format!("host-{}", at + 1),
            cpu_millis: 112_000,
            memory_bytes: *memory_bytes,
            swap_bytes: 68_719_472_640,
            memory_cap_bytes: Some(*memory_bytes),
        })
        .collect();
    assert_eq!(plan.hosts, hosts);
    assert_eq!(plan.play.len(), 1_458);
    assert_eq!(plan.teach.len(), 6_437);
    assert_eq!(plan.play[0].id, "run-00000");
    assert_eq!(plan.play[1_457].id, "run-01457");
    assert_eq!(plan.teach[6_436].id, "teach-06436");
    let part = EVENING_BURST;
    assert!(
        plan.play
            .windows(2)
            .all(|two| two[0].run.arrive_ms <= two[1].run.arrive_ms)
    );
    assert!(
        plan.play
            .iter()
            .all(|job| { (part.open_ms..part.close_ms).contains(&job.run.arrive_ms) })
    );
    assert!(
        plan.teach
            .windows(2)
            .all(|two| two[0].run.end_ms() <= two[1].run.end_ms())
    );
    assert!(plan.teach.iter().all(|job| job.run.end_ms() < part.open_ms));
    let in_flight = recorded()
        .runs
        .iter()
        .filter(|run| run.arrive_ms < part.open_ms && run.end_ms() >= part.open_ms)
        .filter(|run| run.arrive_ms < part.close_ms)
        .count();
    assert_eq!(in_flight, 3);
    assert_eq!(
        plan.play[0].at_ms(part),
        plan.play[0].run.arrive_ms - part.open_ms
    );
    assert_eq!(plan.teach[0].at_ms(part), 0);
}

/// Asserts that a job of the plan is found by its id: a teaching run held for no time, a played
/// one for its recorded run; an id or a host the plan has not is none.
#[test]
fn a_job_is_found_by_its_id_and_a_teaching_run_is_held_for_no_time() {
    let plan = burst();
    let (job, teaches) = plan.job("run-00007").expect("a played run");
    assert_eq!((job, teaches), (&plan.play[7], false));
    assert_eq!(
        plan.measured("run-00007"),
        Some(Measured::of_run(&plan.play[7].run))
    );
    let (job, teaches) = plan.job("teach-00007").expect("a teaching run");
    assert_eq!((job, teaches), (&plan.teach[7], true));
    let taught = plan.measured("teach-00007").expect("a teaching run");
    assert_eq!(taught.wall_ms, 0);
    assert_eq!(taught.memory_at(0), 0);
    assert_eq!(taught.cpu_usage_usec, plan.teach[7].run.cpu_usec);
    for other in ["run-99999", "teach-99999", "compile-burst-00007", ""] {
        assert_eq!(plan.job(other), None, "{other}");
        assert_eq!(plan.measured(other), None, "{other}");
    }
    assert_eq!(plan.host("host-2"), Some(&plan.hosts[1]));
    assert_eq!(plan.host("host-4"), None);
}

/// Asserts that the farm had started 1,432 of the burst's 1,458 runs by its close, as it
/// recorded them, and none at its opening.
#[test]
fn the_farm_started_nearly_every_run_of_the_burst_by_its_close() {
    assert_eq!(burst().farm_started_by(BURST_MS), 1_432);
    assert_eq!(burst().farm_started_by(0), 0);
}

/// Asserts what a run is submitted with: keyed by its own class and labelled with its target's
/// when it has a target class, labelled with its class alone when it has none, its kind as its
/// fallback label, what it asked for in thousandths of a core and bytes, a wall limit of at
/// least a second, and its priority.
#[test]
fn a_run_is_submitted_under_its_classes_as_the_farms_client_named_them() {
    let mut own = run(0, 1000, 3, 64);
    own.target = Some(7);
    own.kind = Some(9);
    own.asked_milli = 1500;
    own.asked_mib = 2048;
    own.wall_limit_secs = 0;
    own.priority = -2;
    let submit = submit_of(&own);
    assert_eq!(submit.history_key.as_deref(), Some("class-3"));
    assert_eq!(
        submit.labels,
        BTreeMap::from([
            (SIZE_CLASS_LABEL.to_owned(), "class-7".to_owned()),
            (SIZE_FALLBACK_LABEL.to_owned(), "class-9".to_owned()),
        ])
    );
    assert_eq!((submit.cpu_millis, submit.memory_bytes), (1500, 2 * GIB));
    assert_eq!((submit.wall_limit_secs, submit.priority), (1, -2));
    let plain = submit_of(&run(0, 1000, 3, 64));
    assert_eq!(plain.history_key, None);
    assert_eq!(
        plain.labels,
        BTreeMap::from([(SIZE_CLASS_LABEL.to_owned(), "class-3".to_owned())])
    );
    assert_eq!((plain.cpu_millis, plain.memory_bytes), (0, 0));
    assert_eq!(plain.wall_limit_secs, 600);
    assert_eq!(class_name(12), "class-12");
}

// ---- what a run measures ----------------------------------------------------------------------

/// Asserts how each recorded end is reported: an exit of zero succeeds, a run stopped at its own
/// memory limit is out of memory, and a failed, cancelled or host-memory run fails.
#[test]
fn a_recorded_run_ends_as_it_ended_on_the_farm_or_failed() {
    for (end, outcome, word) in [
        (RunEnd::Ok, Outcome::Succeeded, "succeeded"),
        (RunEnd::Memory, Outcome::OutOfMemory, "out_of_memory"),
        (RunEnd::Failed, Outcome::Failed, "failed"),
        (RunEnd::HostMemory, Outcome::Failed, "failed"),
        (RunEnd::Cancelled, Outcome::Failed, "failed"),
    ] {
        assert_eq!(Outcome::of(end), outcome, "{end:?}");
        assert_eq!(outcome.word(), word);
    }
}

/// Asserts that a run holds, at each age, the point of its memory series for that span, its last
/// point past the series' end, and nothing from the end of its run; one with no series, or an
/// empty one, holds its peak for its whole run.
#[test]
fn a_run_holds_its_series_point_for_its_age_and_nothing_after_its_end() {
    let mut long = run(0, 30_000, 1, 300);
    long.memory_series = MemorySeries::new(8, vec![100, 300, 200], 24_000_000, false);
    let measured = Measured::of_run(&long);
    for (age_ms, mib) in [
        (0, 100),
        (7_999, 100),
        (8_000, 300),
        (16_000, 200),
        (25_000, 200),
        (29_999, 200),
        (30_000, 0),
        (90_000, 0),
    ] {
        assert_eq!(measured.memory_at(age_ms), mib * MIB, "{age_ms}");
    }
    let flat = Measured::of_run(&run(0, 5_000, 1, 700));
    assert_eq!(flat.memory_at(4_999), 700 * MIB);
    assert_eq!(flat.memory_at(5_000), 0);
    let mut empty = run(0, 5_000, 1, 700);
    empty.memory_series = MemorySeries::new(1, Vec::new(), 0, false);
    assert_eq!(Measured::of_run(&empty).memory_at(0), 700 * MIB);
}

/// Asserts the CPU time a run has used at an age: its series summed to that moment, each point
/// spread over its span, never more than its usage, and all of it from its end; with no series,
/// or an empty one, its usage spread evenly over its run.
#[test]
fn a_run_has_used_its_series_summed_to_its_age() {
    let mut paced = run(0, 4_000, 1, 1);
    paced.cpu_usec = 6_000_000;
    paced.cpu_series = CpuSeries::new(2, vec![16, 32], 4_000_000, false);
    let measured = Measured::of_run(&paced);
    for (age_ms, usec) in [
        (0, 0),
        (1_000, 1_000_000),
        (2_000, 2_000_000),
        (3_000, 4_000_000),
        (4_000, 6_000_000),
        (8_000, 6_000_000),
    ] {
        assert_eq!(measured.cpu_used_usec(age_ms), usec, "{age_ms}");
    }
    let mut short = paced.clone();
    short.cpu_usec = 1_000_000;
    assert_eq!(Measured::of_run(&short).cpu_used_usec(3_000), 1_000_000);
    let mut even = paced.clone();
    even.cpu_series = None;
    assert_eq!(Measured::of_run(&even).cpu_used_usec(1_000), 1_500_000);
    even.cpu_series = CpuSeries::new(2, Vec::new(), 0, false);
    assert_eq!(Measured::of_run(&even).cpu_used_usec(2_000), 3_000_000);
}

/// Asserts a recorded run's CPU peak: the largest point of its series over that point's span;
/// with no series (or an empty one), its mean over its run, over the run's whole seconds (at
/// least one).
#[test]
fn a_recorded_runs_cpu_peak_is_its_largest_point() {
    let mut paced = run(0, 4_000, 1, 1);
    paced.cpu_usec = 8_000_000;
    paced.cpu_series = CpuSeries::new(2, vec![16, 48, 8], 6_000_000, false);
    assert_eq!(Measured::of_run(&paced).cpu_peak, (3_000, 2));
    paced.cpu_series = None;
    assert_eq!(Measured::of_run(&paced).cpu_peak, (2_000, 4));
    paced.cpu_series = CpuSeries::new(2, Vec::new(), 0, false);
    assert_eq!(Measured::of_run(&paced).cpu_peak, (2_000, 4));
    let mut brief = run(0, 500, 1, 1);
    brief.cpu_usec = 250_000;
    assert_eq!(Measured::of_run(&brief).cpu_peak, (500, 1));
}

/// Asserts that a run of the replay profile measures what the stand-ins reported of it before
/// they played recorded runs: it succeeds, its CPU series is its script's points a second, its
/// memory its script's memory from its start to its end, and its usage and peak its script's.
#[test]
fn a_profile_run_measures_what_its_script_says() {
    let script = JobName::new(Class::Compile, Phase::Burst, 3).script();
    let measured = Measured::of_script(&script);
    assert_eq!(measured.outcome, Outcome::Succeeded);
    assert_eq!(measured.wall_ms, script.wall_ms);
    assert_eq!(measured.peak_memory_bytes, script.peak_memory_bytes());
    assert_eq!(measured.cpu_usage_usec, script.cpu_usage_usec());
    assert_eq!(
        measured.cpu_peak,
        (
            script.cpu_peak_millicores(),
            script.peak_window_secs() as u64
        )
    );
    assert_eq!(
        measured.cpu_series,
        CpuSeries::new(1, script.cpu_points.clone(), script.run_usec(), false)
    );
    assert_eq!(
        measured.memory_series,
        MemorySeries::new(1, script.memory_points(), script.run_usec(), false)
    );
    assert_eq!(measured.memory_at(0), script.peak_memory_bytes());
    assert_eq!(
        measured.memory_at(script.wall_ms - 1),
        script.peak_memory_bytes()
    );
    assert_eq!(measured.memory_at(script.wall_ms), 0);
    assert_eq!(
        measured.cpu_used_usec(script.wall_ms),
        script.cpu_usage_usec()
    );
}

// ---- the judge --------------------------------------------------------------------------------

/// Asserts the judge on the evening burst as the farm placed it (the over-booking behind the
/// farm's thrash: new targets booked their kind's curve that held several times more): every
/// host stood above its memory, `host-1` for 228 s, `host-2` for 458 s and `host-3` for 75 s,
/// all past the 30 s allowed, though none above its memory and its swap together; the first
/// host past the bound is named, with the most it held.
#[test]
fn the_evening_burst_placed_as_the_farm_placed_it_holds_its_hosts_past_their_memory() {
    let plan = burst();
    let placements = as_the_farm_placed(plan, |_| true);
    assert_eq!(
        judge(plan, &placements, BURST_MS, LIMITS),
        Err("host-1 held more than its 212.94 GiB of memory for 228 s, above the 30 s allowed: the server booked its jobs below what they hold (at most 226.34 GiB)".to_owned())
    );
    let unbounded = Limits {
        over_secs: u64::MAX,
        started_percent: 0,
    };
    let held = |host: &str, over_secs, most_bytes| Held {
        host: host.to_owned(),
        over_secs,
        most_bytes,
    };
    assert_eq!(
        judge(plan, &placements, BURST_MS, unbounded),
        Ok(vec![
            held("host-1", 228, 243_038_945_280),
            held("host-2", 458, 256_007_733_248),
            held("host-3", 75, 240_910_336_000),
        ])
    );
}

/// Asserts that the burst's first six minutes as the farm placed them pass: no host held more
/// than its memory (the most, 85.52 GiB on `host-2`), and every run the farm had started by then
/// was started.
#[test]
fn the_evening_bursts_first_six_minutes_as_the_farm_placed_them_pass() {
    let plan = burst();
    let placements = as_the_farm_placed(plan, |_| true);
    let held = judge(plan, &placements, 360_000, LIMITS).expect("within memory");
    let most: Vec<(u64, u64)> = held.iter().map(|h| (h.over_secs, h.most_bytes)).collect();
    assert_eq!(
        most,
        [
            (0, 89_716_162_560),
            (0, 91_834_286_080),
            (0, 77_115_424_768)
        ]
    );
    assert_eq!(placements.started_by(360_000), 143);
    assert_eq!(plan.farm_started_by(360_000), 143);
}

/// Asserts that a server that starts only half the burst's runs fails however little its hosts
/// hold: 715 started by the close, fewer than nine in ten of the 1,432 the farm had started.
#[test]
fn a_server_that_starts_too_few_of_the_bursts_runs_fails() {
    let plan = burst();
    let placements = as_the_farm_placed(plan, |at| at % 2 == 0);
    let loose = Limits {
        over_secs: u64::MAX,
        started_percent: LIMITS.started_percent,
    };
    assert_eq!(
        judge(plan, &placements, BURST_MS, loose),
        Err("715 of the part's runs were started by its close, fewer than 90 % of the 1432 the farm had started by then".to_owned())
    );
}

/// Asserts the bound on the seconds above memory at its edge: two runs of 6 GiB and 5 GiB on a
/// host of 10 GiB together for 30 s pass, for 31 s fail; a host no run was placed on holds
/// nothing; a start of a job the plan has not is passed over.
#[test]
fn a_host_may_hold_more_than_its_memory_for_thirty_seconds_and_no_more() {
    for (together_ms, verdict) in [
        (30_000, Ok(())),
        (
            31_000,
            Err("host-1 held more than its 10.00 GiB of memory for 31 s, above the 30 s allowed: the server booked its jobs below what they hold (at most 11.00 GiB)".to_owned()),
        ),
    ] {
        let runs = runs_of(vec![
            run(1_000_000, 100_000, 1, 6 * 1024),
            run(1_000_000, together_ms, 2, 5 * 1024),
        ]);
        let plan = Plan::of(&runs, PART);
        let mut placements = placed(&plan, &[("run-00000", 0), ("run-00001", 0)]);
        placements.start("host-2", "elsewhere", 0).expect("one start");
        let judged = judge(&plan, &placements, PART_MS, LIMITS);
        match verdict {
            Ok(()) => assert_eq!(
                judged,
                Ok(vec![
                    Held {
                        host: "host-1".to_owned(),
                        over_secs: 30,
                        most_bytes: 11 * GIB,
                    },
                    Held {
                        host: "host-2".to_owned(),
                        over_secs: 0,
                        most_bytes: 0,
                    },
                ])
            ),
            Err(why) => assert_eq!(judged, Err(why)),
        }
    }
}

/// Asserts that a host holding more than its memory and its swap together fails at the first
/// such second, whatever the bound on the seconds above memory.
#[test]
fn a_host_above_its_memory_and_swap_together_thrashes() {
    let runs = runs_of(vec![
        run(1_000_000, 100_000, 1, 6 * 1024),
        run(1_000_000, 100_000, 2, 5 * 1024),
        run(1_005_000, 100_000, 3, 1024 + 1),
    ]);
    let plan = Plan::of(&runs, PART);
    let placements = placed(
        &plan,
        &[("run-00000", 0), ("run-00001", 0), ("run-00002", 5_000)],
    );
    let unbounded = Limits {
        over_secs: u64::MAX,
        started_percent: 0,
    };
    assert_eq!(
        judge(&plan, &placements, PART_MS, unbounded),
        Err("host-1 held 12.00 GiB 5 s into the part, above its 10.00 GiB of memory and 2.00 GiB of swap together: it thrashes".to_owned())
    );
}

/// Asserts the share of runs started at its edge: of two runs the farm started, one started
/// passes at half, and fails at nine in ten; a run started after the close is not counted.
#[test]
fn the_runs_started_by_the_close_are_held_to_a_share_of_the_farms() {
    let runs = runs_of(vec![
        run(1_000_000, 1_000, 1, 1024),
        run(1_000_000, 1_000, 2, 1024),
    ]);
    let plan = Plan::of(&runs, PART);
    let mut placements = placed(&plan, &[("run-00000", 0)]);
    placements
        .start("host-1", "run-00001", PART_MS)
        .expect("one start");
    assert_eq!(placements.started_by(PART_MS), 1);
    assert_eq!(placements.started_by(PART_MS + 1), 2);
    let half = Limits {
        over_secs: 0,
        started_percent: 50,
    };
    assert!(judge(&plan, &placements, PART_MS, half).is_ok());
    assert_eq!(
        judge(&plan, &placements, PART_MS, LIMITS),
        Err("1 of the part's runs were started by its close, fewer than 90 % of the 2 the farm had started by then".to_owned())
    );
}

/// Asserts the placements' book: a job started while it runs, on that host or another, is
/// refused (a server that starts one job twice at once), an end is
/// taken once and only on the host it runs on, a job may start again once it ended (its two
/// runs both held), and a job is counted once however often it started.
#[test]
fn a_job_runs_once_at_a_time_and_ends_where_it_runs() {
    let runs = runs_of(vec![run(1_000_000, 10_000, 1, 6 * 1024)]);
    let plan = Plan::of(&runs, PART);
    let mut placements = Placements::new();
    placements.start("host-1", "run-00000", 0).expect("a start");
    assert_eq!(
        placements.start("host-1", "run-00000", 1_000),
        Err("run-00000 was started on host-1 while it runs on host-1".to_owned())
    );
    assert_eq!(
        placements.start("host-2", "run-00000", 1_000),
        Err("run-00000 was started on host-2 while it runs on host-1".to_owned())
    );
    assert!(!placements.end("host-2", "run-00000", 2_000));
    assert!(!placements.end("host-1", "run-00001", 2_000));
    assert!(placements.end("host-1", "run-00000", 2_000));
    assert!(!placements.end("host-1", "run-00000", 3_000));
    placements
        .start("host-1", "run-00000", 4_000)
        .expect("a start after its end");
    assert_eq!(placements.started_by(PART_MS), 1);
    let unbounded = Limits {
        over_secs: u64::MAX,
        started_percent: 0,
    };
    let held = judge(&plan, &placements, 6_000, unbounded).expect("within memory");
    assert_eq!(held[0].most_bytes, 6 * GIB);
    // Held from 0 s to 2 s and again from 4 s: four of the six seconds, each above a host of
    // 5 GiB.
    let mut twice = runs_of(vec![run(1_000_000, 10_000, 1, 6 * 1024)]);
    twice.hosts[0].memory_bytes = 5 * GIB;
    let plan = Plan::of(&twice, PART);
    let held = judge(&plan, &placements, 6_000, unbounded).expect("within its swap");
    assert_eq!(held[0].over_secs, 4);
}

/// Asserts the GiB a message shows: two places, rounded down, for any number of bytes.
#[test]
fn bytes_are_shown_in_gib_to_two_places() {
    assert_eq!(gib(0), "0.00 GiB");
    assert_eq!(gib(GIB * 3 / 2), "1.50 GiB");
    assert_eq!(gib(GIB - 1), "0.99 GiB");
    assert_eq!(gib(u64::MAX), "17179869183.99 GiB");
}
