//! The placement replay gate (`docs/design/placement-replay.md`): recorded farm runs placed again
//! through the placer's own engine, what really ran measured in both directions, and held to the
//! baseline checked in beside the runs.
//!
//! The tests on made-up runs show the replay and its measure see each kind of defect: a placer
//! that books runs far below what they hold packs hosts past their memory, and one that books runs
//! far above keeps them waiting while hosts have room.

mod placement;

use js_cpu_replay::runs::{Host, Run, RunEnd, Runs};
use js_sched_placer::sizes::ColdSize;
use js_types::{CpuSeries, MemorySeries};

use placement::gate::{self, HELD, Tolerance};
use placement::measure::{Report, at_age, utc};
use placement::replay::{MIB, Settings, replay};

const GIB: u64 = 1 << 30;

/// The settings of the replays of made-up runs: the farm's flags, a beat every 5 s, a hindsight
/// judgement every beat, the replay opening 10 minutes before the window.
const MADE_UP: Settings = Settings {
    memory_percent: 100,
    cold: ColdSize {
        cpu_millis: 4000,
        memory_bytes: 4 * GIB,
    },
    cpu_slack_permille: 100,
    nonjob_bytes: 0,
    tick_ms: 5000,
    lead_ms: 600_000,
    room_every: 1,
    drain_ms: 4 * 3_600_000,
};

/// A host of 16 cores and 64 GiB whose agent reports its memory as its jobs' cap and a swap of
/// 16 GiB.
fn small_host() -> Host {
    Host {
        cpu_millis: 16_000,
        memory_bytes: 64 * GIB,
        swap_bytes: 16 * GIB,
        memory_cap_bytes: Some(64 * GIB),
    }
}

/// A run of class `class` (its kind 1) that arrives at `arrive_ms` and runs `wall_secs`, holding
/// `memory_mib` and using half a core all along, recorded at a granularity of 8 s; it asks for
/// nothing and ran on host 0 booked a core and its memory.
fn run(arrive_ms: u64, class: u32, (wall_secs, memory_mib): (u64, u32)) -> Run {
    let points = usize::try_from(wall_secs.div_ceil(8)).unwrap();
    Run {
        arrive_ms,
        wait_ms: 0,
        start_ms: 0,
        wall_ms: wall_secs * 1000,
        end: RunEnd::Ok,
        class,
        target: None,
        kind: Some(1),
        client: 0,
        priority: 0,
        asked_milli: 0,
        asked_mib: 0,
        wall_limit_secs: 3600,
        booked_milli: 1000,
        booked_mib: u64::from(memory_mib),
        host: 0,
        cpu_usec: wall_secs * 500_000,
        peak_mib: u64::from(memory_mib),
        peak_swap_mib: None,
        cpu_series: CpuSeries::new(8, vec![8; points], wall_secs * 1_000_000, false),
        memory_series: MemorySeries::new(8, vec![memory_mib; points], wall_secs * 1_000_000, false),
    }
}

/// The window of the made-up runs: from the first hour to the second.
const WINDOW: (u64, u64) = (3_600_000, 7_200_000);

/// Made-up runs on two small hosts: `taught`, which end before the replay opens, then `window`.
fn runs_of(taught: Vec<Run>, window: Vec<Run>) -> Runs {
    let mut runs: Vec<Run> = taught.into_iter().chain(window).collect();
    runs.sort_by_key(|run| run.arrive_ms);
    Runs {
        origin_ms: 1_798_416_000_000,
        window_ms: WINDOW,
        hosts: vec![small_host(), small_host()],
        names: Default::default(),
        runs,
    }
}

/// Thirty runs of class 0 that held 1 GiB for a minute, which the placer learns its class from.
fn small_runs() -> Vec<Run> {
    (0..30).map(|at| run(at * 10_000, 0, (60, 1024))).collect()
}

/// Twenty runs of class 0 at the window's start that hold 20 GiB for ten minutes: what the
/// placer's history of their class says is far below what they hold.
fn burst_of_large_runs() -> Vec<Run> {
    (0..20)
        .map(|_| run(WINDOW.0, 0, (600, 20 * 1024)))
        .collect()
}

#[test]
fn a_placer_that_books_far_below_what_runs_hold_packs_hosts_past_their_memory() {
    let report = replay(&runs_of(small_runs(), burst_of_large_runs()), MADE_UP);
    assert_eq!(report.window_runs, 20);
    assert_eq!((report.placed, report.never_placed), (20, 0));
    // The history booked each at 1 GiB, so every run was placed at once and both hosts held
    // about 200 GiB of 64.
    assert_eq!(report.wait_job_secs, 0);
    assert!(report.over_memory_secs() > 0, "{report}");
    assert!(report.most_over_memory_bytes() > 100 * GIB, "{report}");
    assert!(report.over_swap_secs() > 0, "{report}");
    assert_eq!(report.room_job_secs, 0);
    let failures = gate::judge(&report, &baseline_of(0, 0));
    assert!(
        failures
            .iter()
            .any(|failure| failure.contains("capacity plus its swap")),
        "{failures:?}"
    );
    assert!(
        failures
            .iter()
            .any(|failure| failure.starts_with("over_memory_host_secs")),
        "{failures:?}"
    );
    assert!(
        report
            .to_string()
            .contains("stretches above capacity:\n  host-"),
        "{report}"
    );
}

#[test]
fn a_placer_that_books_far_above_what_runs_hold_keeps_them_waiting_while_hosts_have_room() {
    // Forty runs that ask for 60 GiB each, booked as asked, and hold 1 GiB.
    let asking: Vec<Run> = (0..40)
        .map(|_| Run {
            asked_milli: 1000,
            asked_mib: 60 * 1024,
            ..run(WINDOW.0, 2, (300, 1024))
        })
        .collect();
    let report = replay(&runs_of(Vec::new(), asking), MADE_UP);
    assert_eq!((report.placed, report.never_placed), (40, 0));
    assert_eq!(report.over_memory_secs(), 0, "{report}");
    // One a host at a time, twenty rounds of five minutes: two runs waited each round's start
    // (2 x 300 s x (0 + 1 + ... + 19), 114,000 run-seconds) while the hosts held 1 GiB of 64.
    assert!(report.room_job_secs >= 100_000, "{report}");
    assert!(report.wait_job_secs >= report.room_job_secs, "{report}");
    assert!(report.makespan_secs >= 20 * 300, "{report}");
    let failures = gate::judge(&report, &baseline_of(0, 0));
    assert_eq!(failures.len(), 1, "{failures:?}");
    assert!(failures[0].starts_with("room_job_secs"), "{failures:?}");
}

#[test]
fn runs_that_ask_for_what_they_hold_and_fit_neither_wait_nor_overfill() {
    let fitting: Vec<Run> = (0..10)
        .map(|at| Run {
            asked_milli: 1000,
            asked_mib: 4096,
            ..run(WINDOW.0 + at * 60_000, 3, (300, 4096))
        })
        .collect();
    let report = replay(&runs_of(Vec::new(), fitting), MADE_UP);
    assert_eq!((report.placed, report.never_placed), (10, 0));
    assert_eq!(report.over_memory_secs(), 0, "{report}");
    assert_eq!(report.room_job_secs, 0, "{report}");
    assert_eq!(report.wait_job_secs, 0, "{report}");
    assert_eq!(report.over_cpu_secs(), 0, "{report}");
    // The last arrives 9 minutes in and runs 5.
    assert_eq!(report.makespan_secs, 9 * 60 + 300);
    assert!(gate::judge(&report, &baseline_of(0, 0)).is_empty());
}

#[test]
fn a_replay_gives_the_same_report_every_time() {
    let runs = runs_of(small_runs(), burst_of_large_runs());
    assert_eq!(replay(&runs, MADE_UP), replay(&runs, MADE_UP));
}

#[test]
fn a_run_holds_its_series_point_at_each_age_and_nothing_past_its_end() {
    let mut recorded = run(0, 0, (20, 100));
    recorded.memory_series = MemorySeries::new(8, vec![100, 300, 200], 20_000_000, false);
    recorded.cpu_series = CpuSeries::new(8, vec![16, 32], 20_000_000, false);
    assert_eq!(at_age(&recorded, 0), (100 * MIB, 1000));
    assert_eq!(at_age(&recorded, 8_000), (300 * MIB, 2000));
    // The last CPU point covers what is left of the run.
    assert_eq!(at_age(&recorded, 19_999), (200 * MIB, 2000));
    assert_eq!(at_age(&recorded, 20_000), (0, 0));
    // No series: the recorded peak and the mean CPU.
    recorded.memory_series = None;
    recorded.cpu_series = None;
    recorded.cpu_usec = 30_000_000;
    assert_eq!(at_age(&recorded, 5_000), (100 * MIB, 1500));
}

#[test]
fn times_print_as_utc() {
    assert_eq!(utc(1_798_416_000_000, 0), "2026-12-28 00:00:00");
    assert_eq!(utc(1_798_416_000_000, 69_060_000), "2026-12-28 19:11:00");
    // A leap day, and the day after it.
    assert_eq!(utc(1_835_395_200_000, 3_661_000), "2028-02-29 01:01:01");
    assert_eq!(utc(1_835_395_200_000, 86_400_000), "2028-03-01 00:00:00");
}

/// A baseline whose held figures are `over` and `room`.
fn baseline_of(over: u64, room: u64) -> std::collections::BTreeMap<String, u64> {
    [("over_memory_host_secs", over), ("room_job_secs", room)]
        .into_iter()
        .map(|(name, value)| (name.to_owned(), value))
        .collect()
}

/// A report whose held figures are `over` and `room`, on one host that never passed its swap.
fn report_of(over: u64, room: u64) -> Report {
    Report {
        hosts: vec![placement::measure::HostReport {
            over_memory_secs: over,
            ..Default::default()
        }],
        room_job_secs: room,
        ..Report::default()
    }
}

#[test]
fn the_gate_passes_a_report_within_its_tolerance_either_way() {
    assert!(gate::judge(&report_of(10_000, 100_000), &baseline_of(10_000, 100_000)).is_empty());
    // 5% of the baseline either way.
    assert!(gate::judge(&report_of(10_500, 95_000), &baseline_of(10_000, 100_000)).is_empty());
    // The floor where 5% is smaller: 600 host-seconds and 3600 run-seconds.
    assert!(gate::judge(&report_of(600, 3600), &baseline_of(0, 0)).is_empty());
}

#[test]
fn the_gate_fails_a_report_worse_than_its_baseline_in_either_direction() {
    let failures = gate::judge(&report_of(105_001, 100_000), &baseline_of(100_000, 100_000));
    assert_eq!(
        failures,
        ["over_memory_host_secs: 105001, worse than the baseline's 100000 by more than 5000"]
    );
    let failures = gate::judge(&report_of(100_000, 105_001), &baseline_of(100_000, 100_000));
    assert_eq!(
        failures,
        ["room_job_secs: 105001, worse than the baseline's 100000 by more than 5000"]
    );
    // Near zero the floor holds: 601 host-seconds is more than the floor of 600.
    let failures = gate::judge(&report_of(601, 0), &baseline_of(0, 0));
    assert_eq!(
        failures,
        ["over_memory_host_secs: 601, worse than the baseline's 0 by more than 600"]
    );
}

#[test]
fn the_gate_fails_a_report_better_than_its_baseline_until_the_baseline_is_written() {
    let failures = gate::judge(&report_of(94_999, 100_000), &baseline_of(100_000, 100_000));
    assert_eq!(
        failures,
        [
            "over_memory_host_secs: 94999, better than the baseline's 100000 by more than 5000: \
             write the new figures into the baseline"
        ]
    );
}

#[test]
fn the_gate_fails_a_host_above_its_capacity_plus_its_swap_whatever_the_baseline() {
    let mut report = report_of(10_000, 0);
    report.hosts[0].over_swap_secs = 5;
    report.hosts[0].most_over_swap_bytes = 3 * MIB;
    assert_eq!(
        gate::judge(&report, &baseline_of(10_000, 0)),
        [
            "host-1: its runs' real memory stood above its capacity plus its swap for 5 s, at \
             most 3 MiB above: the host thrashes"
        ]
    );
}

#[test]
fn a_baseline_reads_back_what_was_written_and_names_a_missing_figure() {
    let report = report_of(42, 7);
    let text = gate::write(&report, "the made-up baseline\nof two lines");
    assert!(text.starts_with("# the made-up baseline\n# of two lines\nover_memory_host_secs 42\n"));
    let read = gate::parse(&text).unwrap();
    assert_eq!(read["over_memory_host_secs"], 42);
    assert_eq!(read["room_job_secs"], 7);
    assert!(gate::judge(&report, &read).is_empty());
    assert_eq!(
        gate::parse("\nover 1\nroom x\n"),
        Err("line 3: not a name and a number".to_owned())
    );
    assert_eq!(
        gate::judge(&report, &Default::default()),
        [
            "over_memory_host_secs: the baseline has no figure",
            "room_job_secs: the baseline has no figure"
        ]
    );
    assert_eq!(
        HELD.map(|(name, Tolerance { permille, floor })| (name, permille, floor)),
        [
            ("over_memory_host_secs", 50, 600),
            ("room_job_secs", 50, 3600)
        ]
    );
}
