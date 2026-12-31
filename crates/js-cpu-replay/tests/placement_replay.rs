//! The placement replay gate (`docs/design/placement-replay.md`): recorded farm runs placed again
//! through the placer's own engine, what really ran measured in both directions, and held to the
//! baselines checked in beside the runs.
//!
//! The gate is a test for each part of the farm's recorded runs it measures, each held to the
//! baseline beside its runs:
//!
//! - `the_recorded_farm_cancelled_coverage_compiles_replay_within_their_baseline`: 2026-12-28
//!   20:19Z to 20:24Z of `fixtures/placement.runs.gz`, when coverage compiles whose classes had
//!   each ended only cancelled runs were placed together, to
//!   `fixtures/placement.cancelled.baseline`;
//! - `the_recorded_farm_coverage_compiles_incident_replays_within_its_baseline`: the incident of
//!   `fixtures/placement.incident.runs.gz`, 2026-12-29 21:00Z to 22:30Z, when a build host took
//!   coverage compiles charged another class's curve, to `fixtures/placement.incident.baseline`;
//! - `the_recorded_farm_engine_compiles_replay_within_their_baseline`: 2026-12-30 20:00Z to
//!   21:30Z of `fixtures/placement.engine.runs.gz`, when a build host took compiles that held far
//!   more than their curves and went to swap, to `fixtures/placement.engine.baseline`; its hosts
//!   hold what a host of the farm read outside its jobs;
//! - `the_recorded_farm_evening_replays_within_its_baseline`: the evening of
//!   `fixtures/placement.runs.gz`, 2026-12-28 17:00Z to 21:00Z, to
//!   `fixtures/placement.evening.baseline`;
//! - `the_recorded_farm_hours_of_cpu_refused_on_idle_cores_replay_within_their_baseline`: the
//!   hours of `fixtures/placement.cpu-incident.runs.gz`, 2026-12-29 14:00Z to 16:00Z, in which
//!   the placer refused jobs for CPU on hosts with idle cores, to
//!   `fixtures/placement.cpu-incident.baseline`;
//! - `the_recorded_farm_night_replays_within_its_baseline`: the night of
//!   `fixtures/placement.runs.gz`, 23:00Z to 03:00Z, to `fixtures/placement.night.baseline`.
//!
//! The tests on made-up runs show the replay and its measure see each kind of defect: a placer
//! that books runs far below what they hold packs hosts past their memory, one that books runs
//! far above keeps them waiting while hosts have room, and a host's memory outside its jobs counts
//! in its real memory.

mod placement;

use js_cpu_replay::runs::{Host, Run, RunEnd, Runs};
use js_sched_placer::sizes::ColdSize;
use js_types::{CpuSeries, MemorySeries};

use placement::gate::{self, HELD, OVER_MEMORY, Tolerance};
use placement::measure::{Report, at_age, utc};
use placement::replay::{MIB, Settings, replay};

const GIB: u64 = 1 << 30;

/// The memory the machine the farm's job server ran on had, 30.4 GiB (its `MemTotal`, no container
/// limit on the server): what the server read as its memory limit, so the class profiles were
/// bounded by a quarter of it, as the replay bounds them.
const SERVER_MEMORY: u64 = 304 * GIB / 10;

/// The farm's recorded runs: its Linux x86-64 hosts that ran work, sampled (the design page,
/// section 6, says which and how), the runs they ran from 2026-12-28 17:00Z to 2026-12-29 03:00Z,
/// and the runs of the day before that teach the placer.
const RECORDED: &[u8] = include_bytes!("fixtures/placement.runs.gz");

/// The figures the replay of the cancelled coverage compiles gives at the placer that charges a job
/// at least the lower bound its own class's cancelled runs measured and ends the memory chain at a
/// class whose only runs were cancelled (no host above its capacity; the placer of #1578 stood
/// above its capacity plus its swap for 90 host-seconds), which the gate holds it to.
const CANCELLED_BASELINE: &str = include_str!("fixtures/placement.cancelled.baseline");

/// The farm's recorded runs of the hours in which the placer refused jobs for CPU on hosts with
/// idle cores: its ten 112-core hosts (the design page, section 6, says how they were taken), the
/// runs they ran from 2026-12-29 13:00Z to 16:00Z, and the runs of the day before that teach
/// the placer. Each run carries how long its tasks waited for a CPU.
const CPU_INCIDENT_RECORDED: &[u8] = include_bytes!("fixtures/placement.cpu-incident.runs.gz");

/// The figures the replay of the CPU incident's hours gives with the placer that charges a host's
/// waiting only beyond its idle cores, which the gate holds it to.
const CPU_INCIDENT_BASELINE: &str = include_str!("fixtures/placement.cpu-incident.baseline");

/// The farm's recorded runs of the coverage compiles' incident: every Linux x86-64 host of the pool
/// that ran work (the design page, section 6, says why all of them), the runs they ran from
/// 2026-12-29 20:00Z to 22:30Z, and the runs from 02:00Z that teach the placer.
const INCIDENT_RECORDED: &[u8] = include_bytes!("fixtures/placement.incident.runs.gz");

/// The figures the replay of the incident gives at the placer that also charges a running job at
/// least its own fresh memory report until its predicted end (no host above capacity), which the
/// gate holds it to. The placer before it, which faded the report to the curve over 62 s, gave 110
/// host-seconds above capacity; before the lower bound of a class's cancelled runs, 185; before
/// reading a young job's memory by the runs that go on past its age, 350; without the charge of a
/// class that kept no curve, 330, since no class is let go here. Under the earlier 256 MiB bound
/// the placer without that charge gave 920 host-seconds above capacity on this part, and with
/// it 170.
const INCIDENT_BASELINE: &str = include_str!("fixtures/placement.incident.baseline");

/// The farm's recorded runs of the engine compiles that went to swap: the three hosts of the pool
/// whose runs held the most memory together in the window, the compiles' host among them, the runs
/// they ran from 2026-12-30 19:00Z to 21:30Z, and the runs from 03:00Z that teach the placer (the
/// design page, section 6).
const ENGINE_RECORDED: &[u8] = include_bytes!("fixtures/placement.engine.runs.gz");

/// The figures the replay of the engine compiles gives at the placer that charges a running job
/// at least its own fresh memory report until its predicted end, which the gate holds it to: no
/// host's real memory above its capacity, as at the placer before it.
const ENGINE_BASELINE: &str = include_str!("fixtures/placement.engine.baseline");

/// The part of the engine compiles' recorded runs the gate measures, in milliseconds since the
/// Unix epoch: 2026-12-30 20:00Z to 21:30Z. On the farm, eight engine compiles were placed on one
/// host at 20:35-20:36Z, each charged its class's curve, and each then held far more than it (one
/// 27 GiB against a 10 GiB curve); at 20:52Z the host had 176 GiB resident and 57 GiB in swap.
/// Their reports counted only now and faded to their curves over 62 s, so the walk went on
/// placing onto the memory they held.
const ENGINE: (u64, u64) = (1_798_660_800_000, 1_798_666_200_000);

/// The part of the incident's recorded runs the gate measures, in milliseconds since the Unix
/// epoch: 2026-12-29 21:00Z to 22:30Z. On the farm, a build host took coverage compiles at 21:31Z
/// whose classes' curves the profiles' old bound had dropped, so they were charged another
/// class's. The replay bounds the profiles by the server's budget, which lets no class go here, so
/// the incident does not happen in it: the part holds the placer to the farm's load of those
/// hours, a guard that no change does worse there.
const INCIDENT: (u64, u64) = (1_798_578_000_000, 1_798_583_400_000);

/// The figures the replay of the evening gives with the placer that charges a host's waiting only
/// beyond its idle cores, which the gate holds it to.
const EVENING_BASELINE: &str = include_str!("fixtures/placement.evening.baseline");

/// The figures the replay of the night gives with the placer that charges a host's waiting only
/// beyond its idle cores, which the gate holds it to.
const NIGHT_BASELINE: &str = include_str!("fixtures/placement.night.baseline");

/// The evening the gate measures, in milliseconds since the Unix epoch: 2026-12-28 17:00Z to
/// 21:00Z, the burst of 19:20Z and what followed it. The farm had no run waiting from 17:00Z.
const EVENING: (u64, u64) = (1_798_477_200_000, 1_798_491_600_000);

/// The CPU incident's hours the gate measures, in milliseconds since the Unix epoch: 2026-12-29
/// 14:00Z to 16:00Z, in which the placer refused jobs for CPU on hosts about half busy, their
/// tasks having waited for a CPU while cores stood idle.
const CPU_INCIDENT: (u64, u64) = (1_798_552_800_000, 1_798_560_000_000);

/// The night the gate measures, in milliseconds since the Unix epoch: 2026-12-28 23:00Z to
/// 2026-12-29 03:00Z, the busiest hours of the recorded day and the burst of 01:50Z. The farm had
/// no run waiting from 22:00Z.
const NIGHT: (u64, u64) = (1_798_498_800_000, 1_798_513_200_000);

/// The incident of the evening the gate measures as a part of its own, in milliseconds since the
/// Unix epoch: 2026-12-28 20:19Z to 20:24Z, when host-1 took coverage compiles whose own classes had
/// ended one run each, cancelled at a peak of about 23 GiB, and stood above its memory plus its
/// swap from 20:22Z.
const CANCELLED: (u64, u64) = (1_798_489_140_000, 1_798_489_440_000);

/// The settings of the replay of [`CANCELLED`]: the farm's, opening where the evening's replay
/// opens (2026-12-28 16:00Z), so that its hosts hold at 20:19Z what they hold in the evening's.
const CANCELLED_FARM: Settings = Settings {
    lead_ms: CANCELLED.0 - EVENING.0 + FARM.lead_ms,
    ..FARM
};

/// What each host of the engine compiles' part holds outside its jobs, in bytes: 26 GiB. It is a
/// stand-in, not the reading of 20:52Z, which no record keeps: the reading of a host of 250.5 GiB
/// that was in swap, taken on 2026-12-30 at 23:15Z, after the window, as the agent measures it (the
/// host's non-file memory less what its jobs' group holds of it). That day's hosts of 250.5 GiB,
/// the part's three among them, read 18.0 to 20.4 GiB with nothing in swap and 25.3 to 35.1 GiB
/// in swap.
const ENGINE_NONJOB: u64 = 26 * GIB;

/// The settings of the replay of [`ENGINE`]: the farm's, each host holding [`ENGINE_NONJOB`]
/// outside its jobs, which its agent reports with every beat and the measure adds to what its runs
/// hold.
const ENGINE_FARM: Settings = Settings {
    nonjob_bytes: ENGINE_NONJOB,
    ..FARM
};

/// The settings of the replays of [`RECORDED`]: the farm's flags (the pool books the memory its
/// hosts report, which the host rows record already cut to the pool's share; a cold job books 4
/// cores and 4 GiB; a CPU slack of 1.1), a beat and a pass every 5 s from the opening as the
/// server's tick and the agents' beat run, a hindsight judgement every 30 s, a step of a minute
/// before the opening, the replay opening an hour before the part it measures and going on at most
/// 6 h after it, and stopping should more than 4,000 runs wait at once: over three times the most
/// the farm had waiting for these hosts at the start of any hour of the recorded day (1,238, at
/// 2026-12-29 02:00Z).
const FARM: Settings = Settings {
    memory_percent: 100,
    cold: ColdSize {
        cpu_millis: 4000,
        memory_bytes: 4 * GIB,
    },
    profile_limit_bytes: SERVER_MEMORY,
    cpu_slack_permille: 100,
    nonjob_bytes: 0,
    tick_ms: 5000,
    teach_tick_ms: 60_000,
    lead_ms: 3_600_000,
    room_every: 6,
    drain_ms: 6 * 3_600_000,
    most_waiting: 4000,
};

/// The runs of `file` (a recorded runs file, compressed), measured from `from_ms` to `to_ms`
/// (since the Unix epoch).
fn recorded(file: &[u8], (from_ms, to_ms): (u64, u64)) -> Runs {
    let mut text = String::new();
    std::io::Read::read_to_string(&mut flate2::read::GzDecoder::new(file), &mut text).unwrap();
    let mut runs = js_cpu_replay::runs::parse(&text).unwrap();
    runs.window_ms = (from_ms - runs.origin_ms, to_ms - runs.origin_ms);
    runs
}

/// What a baseline written from a failing run says above its figures.
fn baseline_comment(part: &str) -> String {
    format!(
        "The placement replay gate's baseline for the {part} (docs/design/placement-replay.md,
section 4): the figures the replay of that part of its recorded runs gives at the placer of the
change that wrote them. A change that moves them past their tolerance writes the figures its run
prints here, and says in its pull request why they moved."
    )
}

/// Replays `part` of `file` under `settings` and holds it to `baseline`, failing with every
/// failure, the report and the figures as a baseline writes them. When it passes, it writes the
/// report and the host-seconds above capacity by run ([`placement::by_job`]) to the process's
/// standard output itself, past the test harness's capture of `println!`, so that the output of
/// the build of `//crates/js-cpu-replay:test`, which is the test binary's own, keeps them.
fn gate_part(part: &str, (file, window, settings): (&[u8], (u64, u64), Settings), baseline: &str) {
    let report = replay(&recorded(file, window), settings);
    let failures = gate::judge(&report, &gate::parse(baseline).unwrap());
    assert!(
        failures.is_empty(),
        "the placement replay gate failed for the {part}:\n{}\n\n{report}\nthe figures, as the \
         baseline writes them:\n{}",
        failures.join("\n"),
        gate::write(&report, &baseline_comment(part))
    );
    let text = format!("the {part}:\n{report}\n{}", report.by_job);
    std::io::Write::write_all(&mut std::io::stdout().lock(), text.as_bytes()).unwrap();
}

#[test]
fn the_recorded_farm_cancelled_coverage_compiles_replay_within_their_baseline() {
    gate_part(
        "cancelled coverage compiles",
        (RECORDED, CANCELLED, CANCELLED_FARM),
        CANCELLED_BASELINE,
    );
}

#[test]
fn the_recorded_farm_coverage_compiles_incident_replays_within_its_baseline() {
    gate_part(
        "incident",
        (INCIDENT_RECORDED, INCIDENT, FARM),
        INCIDENT_BASELINE,
    );
}

#[test]
fn the_recorded_farm_engine_compiles_replay_within_their_baseline() {
    gate_part(
        "engine compiles",
        (ENGINE_RECORDED, ENGINE, ENGINE_FARM),
        ENGINE_BASELINE,
    );
}

#[test]
fn the_recorded_farm_evening_replays_within_its_baseline() {
    gate_part("evening", (RECORDED, EVENING, FARM), EVENING_BASELINE);
}

/// The CPU incident's hours: on hosts about half busy whose tasks waited for a CPU, a placer that
/// charges the waiting in full refuses jobs while cores stand idle, and its runs wait far longer
/// than the baseline's room-wait, which is that of a placer that charges the waiting only beyond
/// the idle cores.
#[test]
fn the_recorded_farm_hours_of_cpu_refused_on_idle_cores_replay_within_their_baseline() {
    let hours = (CPU_INCIDENT_RECORDED, CPU_INCIDENT, FARM);
    gate_part("CPU incident", hours, CPU_INCIDENT_BASELINE);
}

#[test]
fn the_recorded_farm_night_replays_within_its_baseline() {
    gate_part("night", (RECORDED, NIGHT, FARM), NIGHT_BASELINE);
}

#[test]
fn each_baseline_names_every_figure_the_gate_holds() {
    for baseline in [
        CANCELLED_BASELINE,
        CPU_INCIDENT_BASELINE,
        ENGINE_BASELINE,
        EVENING_BASELINE,
        INCIDENT_BASELINE,
        NIGHT_BASELINE,
    ] {
        let baseline = gate::parse(baseline).unwrap();
        for name in HELD.map(|(name, _)| name).into_iter().chain([OVER_MEMORY]) {
            assert!(baseline.contains_key(name), "{name}");
        }
    }
}

/// The settings of the replays of made-up runs: the farm's flags, a beat every 5 s, a hindsight
/// judgement every beat, the replay opening 10 minutes before the window.
const MADE_UP: Settings = Settings {
    memory_percent: 100,
    cold: ColdSize {
        cpu_millis: 4000,
        memory_bytes: 4 * GIB,
    },
    profile_limit_bytes: SERVER_MEMORY,
    cpu_slack_permille: 100,
    nonjob_bytes: 0,
    tick_ms: 5000,
    teach_tick_ms: 5000,
    lead_ms: 600_000,
    room_every: 1,
    drain_ms: 4 * 3_600_000,
    most_waiting: 1000,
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
        waited_usec: None,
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
            .any(|failure| failure.contains("real memory stood above its capacity for")),
        "{failures:?}"
    );
    assert!(
        report
            .to_string()
            .contains("stretches above capacity:\n  host-"),
        "{report}"
    );
}

/// A run of class `class` (its kind 1) that arrives at `arrive_ms` and holds `memory_mib` for
/// `wall_secs`, using half a core, recorded a second a point; it ran on host 0 booked a core and
/// its memory.
fn run_by_second(arrive_ms: u64, class: u32, (wall_secs, memory_mib): (u64, u32)) -> Run {
    let points = usize::try_from(wall_secs).unwrap();
    let usec = wall_secs * 1_000_000;
    Run {
        cpu_series: CpuSeries::new(1, vec![8; points], usec, false),
        memory_series: MemorySeries::new(1, vec![memory_mib; points], usec, false),
        ..run(arrive_ms, class, (wall_secs, memory_mib))
    }
}

/// A young job of a mixed class on one small host: a class of nine runs of 20 s at 512 MiB and one
/// of 40 s at 30 GiB (class 1), whose job in the window holds 30 GiB for 40 s, arrives 40 s after a
/// job of a class of 60 s runs at 40 GiB (class 3) started on the host's 64 GiB. Booked at the long
/// run's 30 GiB from its first second, it waits for the older job to end, at least the 20 s the
/// older job has left, and the host is never above its memory. Catches a young job booked at the
/// ten runs' mean (3.45 GiB) for its first 20 s, which places it beside the older job at once: 70
/// GiB on 64 until the older job ends.
#[test]
fn a_young_job_of_a_mixed_class_waits_for_a_job_that_ends_within_its_first_seconds() {
    let mut taught: Vec<Run> = (0..9u64)
        .map(|at| run_by_second(at * 60_000, 1, (20, 512)))
        .collect();
    taught.push(run_by_second(9 * 60_000, 1, (40, 30 * 1024)));
    taught.extend((10..14u64).map(|at| run_by_second(at * 60_000, 3, (60, 40 * 1024))));
    let window = vec![
        run_by_second(WINDOW.0, 3, (60, 40 * 1024)),
        run_by_second(WINDOW.0 + 40_000, 1, (40, 30 * 1024)),
    ];
    let runs = Runs {
        hosts: vec![small_host()],
        ..runs_of(taught, window)
    };
    let report = replay(&runs, MADE_UP);
    assert_eq!((report.placed, report.never_placed), (2, 0), "{report}");
    assert_eq!(report.over_memory_secs(), 0, "{report}");
    assert_eq!(report.wait_job_secs, 20, "{report}");
    assert_eq!(report.room_job_secs, 0, "{report}");
}

/// Asserts the host-seconds above capacity are shared, run by run, by what each run held above the
/// curve it was booked: of twenty runs of 20 GiB for ten minutes, booked by their class's minute
/// at 1 GiB, every run shares the first minute as one whose own class had runs, within its booked
/// curve, and the rest as one older than its booked curve, the two rows hold every host-second
/// above capacity, and all twenty runs are listed. Catches a share given to a run that held no
/// more than its curve, a sample's time counted twice, and a share past a run's curve counted
/// as within it.
#[test]
fn the_host_seconds_above_capacity_are_shared_by_what_each_run_held_above_its_curve() {
    let report = replay(&runs_of(small_runs(), burst_of_large_runs()), MADE_UP);
    let rows: Vec<Vec<&str>> = report
        .by_job
        .lines()
        .take_while(|line| !line.is_empty())
        .filter(|line| line.starts_with("| ") && !line.starts_with("| what"))
        .map(|line| line.trim_matches('|').split(" | ").map(str::trim).collect())
        .collect();
    let named: Vec<(&str, &str)> = rows.iter().map(|row| (row[0], row[1])).collect();
    assert_eq!(
        named,
        vec![
            ("own class had runs; within its booked curve", "20"),
            ("own class had runs; older than its booked curve", "20")
        ],
        "{}",
        report.by_job
    );
    let host_secs: u64 = rows.iter().map(|row| row[2].parse::<u64>().unwrap()).sum();
    assert_eq!(host_secs, report.over_memory_secs(), "{}", report.by_job);
    assert!(
        report
            .by_job
            .contains("the runs with the most of it (20 of 20 on a host above capacity)"),
        "{}",
        report.by_job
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

/// `count` runs on one small host, one every 30 s from the window's start, each asking for and
/// using one core and 1 GiB for ten minutes, a task of each waiting for a CPU `waited_permille`
/// thousandths of its run (none recorded for `None`).
fn one_core_runs(count: u64, waited_permille: Option<u64>) -> Runs {
    let window = (0..count)
        .map(|at| {
            let wall_secs = 600;
            let points = usize::try_from(wall_secs / 8 + 1).unwrap();
            Run {
                asked_milli: 1000,
                asked_mib: 1024,
                cpu_usec: wall_secs * 1_000_000,
                cpu_series: CpuSeries::new(8, vec![16; points], wall_secs * 1_000_000, false),
                waited_usec: waited_permille.map(|permille| wall_secs * 1000 * permille),
                ..run(WINDOW.0 + at * 30_000, 4, (wall_secs, 1024))
            }
        })
        .collect();
    Runs {
        hosts: vec![small_host()],
        ..runs_of(Vec::new(), window)
    }
}

#[test]
fn runs_that_waited_for_a_cpu_while_their_host_had_idle_cores_are_placed_as_if_they_had_not() {
    // Nine runs of a core on 16 cores, each with a task waiting all its run: when the ninth
    // comes, the host reads 8 busy cores and 8 waiting, which its 8 idle cores hold, so it is
    // charged its busy cores and takes the ninth at once, as it would had no task waited.
    let waited = replay(&one_core_runs(9, Some(1000)), MADE_UP);
    assert_eq!((waited.placed, waited.never_placed), (9, 0), "{waited}");
    assert_eq!(waited.wait_job_secs, 0, "{waited}");
    assert_eq!(waited, replay(&one_core_runs(9, None), MADE_UP));
}

#[test]
fn runs_that_waited_for_a_cpu_on_a_host_short_of_cores_hold_back_the_runs_after_them() {
    // Sixteen runs of a core on 16 cores: with no task waiting, all sixteen run at once; with a
    // task of each waiting all its run, the waiting beyond the idle cores is charged, the host is
    // full before its cores are, and the last runs wait for the first to end.
    let unwaited = replay(&one_core_runs(16, None), MADE_UP);
    let waited = replay(&one_core_runs(16, Some(1000)), MADE_UP);
    assert_eq!((unwaited.placed, waited.placed), (16, 16));
    assert_eq!(unwaited.wait_job_secs, 0, "{unwaited}");
    assert!(waited.wait_job_secs > 0, "{waited}");
}

/// The made-up replay of one run at the window's start that asks for 1 GiB and holds it for a
/// minute, on two hosts of 64 GiB with no cap on their jobs that hold `nonjob_bytes` outside
/// their jobs.
fn one_gib_run_beside(nonjob_bytes: u64) -> Report {
    let one = Run {
        asked_milli: 1000,
        asked_mib: 1024,
        ..run(WINDOW.0, 3, (60, 1024))
    };
    let settings = Settings {
        nonjob_bytes,
        ..MADE_UP
    };
    // Hosts that cap their jobs at their memory are charged nothing outside the jobs (the memory
    // they offer is the jobs' slice): these cap nothing.
    let uncapped = Host {
        memory_cap_bytes: None,
        ..small_host()
    };
    let runs = Runs {
        hosts: vec![uncapped, uncapped],
        ..runs_of(Vec::new(), vec![one])
    };
    replay(&runs, settings)
}

#[test]
fn a_host_s_memory_outside_its_jobs_counts_in_its_real_memory_against_its_capacity() {
    // 65 GiB outside the jobs of a 64 GiB host: each host stands 1 GiB above its capacity with no
    // run on it, and the placer, which charges that reading, never places the run.
    let over = one_gib_run_beside(65 * GIB);
    assert_eq!((over.placed, over.never_placed), (0, 1), "{over}");
    for host in &over.hosts {
        assert!(host.over_memory_secs > 0, "{over}");
        assert_eq!(
            host.over_memory_secs, over.hosts[0].over_memory_secs,
            "{over}"
        );
        assert_eq!(host.most_over_memory_bytes, GIB, "{over}");
    }
    assert_eq!(over.most_over_memory_bytes(), GIB);
    // Exactly the capacity outside the jobs is not above it.
    let at = one_gib_run_beside(64 * GIB);
    assert_eq!((at.placed, at.never_placed), (0, 1), "{at}");
    assert_eq!(at.over_memory_secs(), 0, "{at}");
    // With nothing outside the jobs, the run is placed at once and no host stands above.
    let none = one_gib_run_beside(0);
    assert_eq!((none.placed, none.never_placed), (1, 0), "{none}");
    assert_eq!(
        (none.over_memory_secs(), none.wait_job_secs),
        (0, 0),
        "{none}"
    );
}

#[test]
fn a_run_the_memory_outside_the_jobs_leaves_no_room_for_waits_with_no_room_counted() {
    // 63.5 GiB outside the jobs of a 64 GiB host leaves no host room for the run's 1 GiB: the
    // placer, which charges that reading, never places it, and the hindsight finds no host that
    // could have taken it either.
    let report = one_gib_run_beside(63 * GIB + 512 * MIB);
    assert_eq!((report.placed, report.never_placed), (0, 1), "{report}");
    assert_eq!(report.over_memory_secs(), 0, "{report}");
    assert!(report.wait_job_secs > 0, "{report}");
    assert_eq!(report.room_job_secs, 0, "{report}");
}

#[test]
fn a_run_that_arrives_at_the_windows_end_is_left_out_of_the_replay_and_its_figures() {
    let runs = runs_of(
        Vec::new(),
        vec![run(WINDOW.0, 2, (300, 1024)), run(WINDOW.1, 2, (300, 1024))],
    );
    let report = replay(&runs, MADE_UP);
    assert_eq!(
        (
            report.window_runs,
            report.placed,
            report.never_placed,
            report.wait_job_secs
        ),
        (1, 1, 0, 0),
        "{report}"
    );
}

/// Asserts that the replay bounds the placer's class profiles by the budget the server derives
/// from its memory limit, and that the report says what they held: the recorded server's 30.4 GiB
/// gives a budget of 7.6 GiB, a quarter, with nothing let go, and a replay whose limit is a few
/// bytes gives a budget of one byte, under which the classes the runs taught are let go and the
/// gate fails it. Catches a replay whose placer bounds nothing, so that no class is ever let go and
/// no part of a replay can see a class's curve dropped.
#[test]
fn the_replay_bounds_the_class_profiles_by_the_budget_of_the_servers_limit() {
    let runs = runs_of(small_runs(), burst_of_large_runs());
    let report = replay(&runs, MADE_UP);
    let profiles = report.profiles.expect("the placer keeps profiles");
    assert_eq!(profiles.budget_bytes, Some(SERVER_MEMORY / 4), "{report}");
    assert_eq!(
        (
            profiles.released,
            profiles.evicted,
            profiles.over_budget_total
        ),
        (0, 0, 0),
        "{report}"
    );
    assert!(profiles.held_bytes > 0, "{report}");
    assert!(
        gate::judge(
            &report,
            &baseline_of(report.over_memory_secs(), report.room_job_secs)
        )
        .iter()
        .all(|failure| !failure.contains("class profiles")),
    );
    let tiny = Settings {
        profile_limit_bytes: 4,
        ..MADE_UP
    };
    let report = replay(&runs, tiny);
    let profiles = report.profiles.expect("the placer keeps profiles");
    assert_eq!(profiles.budget_bytes, Some(1), "{report}");
    assert!(profiles.evicted > 0, "{report}");
    let failures = gate::judge(
        &report,
        &baseline_of(report.over_memory_secs(), report.room_job_secs),
    );
    assert!(
        failures
            .iter()
            .any(|failure| failure.starts_with("the placer let go")),
        "{failures:?}"
    );
    assert!(
        report
            .to_string()
            .contains(" MiB held of a budget of 0 MiB, 0 classes released, "),
        "{report}"
    );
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

/// A report whose held figures are `over` and `room`, on one host that never passed its swap and
/// stood at most 3 MiB above its capacity.
fn report_of(over: u64, room: u64) -> Report {
    Report {
        hosts: vec![placement::measure::HostReport {
            over_memory_secs: over,
            most_over_memory_bytes: 3 * MIB,
            ..Default::default()
        }],
        room_job_secs: room,
        ..Report::default()
    }
}

#[test]
fn a_baseline_that_names_a_figure_twice_is_refused_naming_the_figure() {
    let twice =
        "# a comment\nover_memory_host_secs 10\nroom_job_secs 5\n\nover_memory_host_secs 0\n";
    assert_eq!(
        gate::parse(twice),
        Err("line 5: over_memory_host_secs is named a second time, first on line 2".to_owned())
    );
    // The same value twice is refused all the same: a second line is an edit to look at.
    let same = "room_job_secs 5\nroom_job_secs 5\n";
    assert_eq!(
        gate::parse(same),
        Err("line 2: room_job_secs is named a second time, first on line 1".to_owned())
    );
    // Each figure once reads, whatever its order.
    let once = "room_job_secs 5\nover_memory_host_secs 10\n";
    assert_eq!(gate::parse(once), Ok(baseline_of(10, 5)));
}

#[test]
fn the_gate_passes_a_report_within_its_tolerance_either_way() {
    assert!(gate::judge(&report_of(10_000, 100_000), &baseline_of(10_000, 100_000)).is_empty());
    // 5% of the baseline either way.
    assert!(gate::judge(&report_of(10_000, 95_000), &baseline_of(10_000, 100_000)).is_empty());
    assert!(gate::judge(&report_of(10_000, 105_000), &baseline_of(10_000, 100_000)).is_empty());
    // The floor where 5% is smaller: 3600 run-seconds.
    assert!(gate::judge(&report_of(0, 3600), &baseline_of(0, 0)).is_empty());
}

#[test]
fn the_gate_fails_a_report_worse_than_its_baseline_in_either_direction() {
    let failures = gate::judge(&report_of(100_000, 105_001), &baseline_of(100_000, 100_000));
    assert_eq!(
        failures,
        ["room_job_secs: 105001, worse than the baseline's 100000 by more than 5000"]
    );
    // Near zero the floor holds: 3601 run-seconds is more than the floor of 3600.
    let failures = gate::judge(&report_of(0, 3601), &baseline_of(0, 0));
    assert_eq!(
        failures,
        ["room_job_secs: 3601, worse than the baseline's 0 by more than 3600"]
    );
}

#[test]
fn the_gate_fails_a_report_better_than_its_baseline_until_the_baseline_is_written() {
    let failures = gate::judge(&report_of(0, 94_999), &baseline_of(0, 100_000));
    assert_eq!(
        failures,
        [
            "room_job_secs: 94999, better than the baseline's 100000 by more than 5000: \
             write the new figures into the baseline"
        ]
    );
}

/// Asserts that the time hosts' real memory stood above their capacity is held to its baseline
/// with no tolerance: a host-second more than the baseline fails, naming the host, how long and
/// how far above, a host-second less fails until the baseline is written, and the baseline's own
/// figure passes. A baseline of 0 fails any host above its capacity at all, however briefly.
/// Catches a tolerance or a floor left on the time above capacity, and a part whose placer stands
/// above its capacity for a few seconds passing.
#[test]
fn the_gate_holds_the_time_above_capacity_to_its_baseline_exactly() {
    let failures = gate::judge(&report_of(100_001, 0), &baseline_of(100_000, 0));
    assert_eq!(
        failures,
        [
            "host-1: its runs' real memory stood above its capacity for 100001 s, at most 3 MiB \
             above (over_memory_host_secs 100001 against the baseline's 100000)"
        ]
    );
    let failures = gate::judge(&report_of(5, 0), &baseline_of(0, 0));
    assert_eq!(
        failures,
        [
            "host-1: its runs' real memory stood above its capacity for 5 s, at most 3 MiB above \
             (over_memory_host_secs 5 against the baseline's 0)"
        ]
    );
    let failures = gate::judge(&report_of(99_999, 0), &baseline_of(100_000, 0));
    assert_eq!(
        failures,
        [
            "over_memory_host_secs: 99999, less than the baseline's 100000: write the new figures \
             into the baseline"
        ]
    );
    assert!(gate::judge(&report_of(100_000, 0), &baseline_of(100_000, 0)).is_empty());
    assert!(gate::judge(&report_of(0, 0), &baseline_of(0, 0)).is_empty());
}

#[test]
fn a_replay_stops_when_more_runs_wait_than_its_bound_and_the_gate_fails_it() {
    // The forty runs of 60 GiB that hold 1 GiB, one a host at a time: 38 wait at the first pass.
    let asking: Vec<Run> = (0..40)
        .map(|_| Run {
            asked_milli: 1000,
            asked_mib: 60 * 1024,
            ..run(WINDOW.0, 2, (300, 1024))
        })
        .collect();
    let bounded = Settings {
        most_waiting: 10,
        ..MADE_UP
    };
    let report = replay(&runs_of(Vec::new(), asking), bounded);
    assert_eq!(report.overflowed_ms, Some(WINDOW.0), "{report}");
    assert_eq!((report.placed, report.never_placed), (2, 38), "{report}");
    assert_eq!(report.most_waiting, 38);
    let failures = gate::judge(&report, &baseline_of(0, 0));
    assert_eq!(
        failures[0],
        format!(
            "38 runs waited at once at {} UTC, past the replay's bound, and it stopped there: the \
             placer keeps runs waiting",
            utc(report.origin_ms, WINDOW.0)
        )
    );
}

#[test]
fn the_gate_fails_a_host_above_its_capacity_plus_its_swap_when_the_baseline_has_none() {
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
fn the_gate_holds_a_hosts_time_above_its_swap_to_the_baselines_and_no_more() {
    let mut report = report_of(10_000, 0);
    report.hosts[0].over_swap_secs = 5;
    report.hosts[0].most_over_swap_bytes = 3 * MIB;
    let owing = |secs: u64| {
        let mut baseline = baseline_of(10_000, 0);
        baseline.insert("over_swap_host_secs".to_owned(), secs);
        gate::judge(&report, &baseline)
    };
    assert_eq!(owing(5), Vec::<String>::new());
    assert_eq!(
        owing(4),
        [
            "host-1: its runs' real memory stood above its capacity plus its swap for 5 s, at \
             most 3 MiB above: the host thrashes"
        ]
    );
    assert_eq!(
        owing(6),
        [
            "over_swap_host_secs: 5, less than the baseline's 6: write the new figures into the baseline"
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
        [("room_job_secs", 50, 3600)]
    );
}
