//! Coverage compiles whose own runs were measured, under `--placement-curves on`, once the bound of
//! the profiles has dropped their classes (`docs/design/memory-host-charge.md`, section 3.4): the
//! profiles keep at most 256 MiB, and once a farm's classes fill them the classes whose last run
//! ended earliest go, while the summaries the flat sizes read keep them.
//!
//! The rig is `sql_linked_tests` of a build farm as the job store's rows recorded it over one day:
//! its coverage compiles of fourteen test files ([`FILES`]) ran together a few times, each run
//! succeeding with a whole memory series that held 13,103 to 20,479 MiB for 576 to 1,016 s. Its
//! test compiles of the same files (the same program, under `tests/`) ran far more often; the 64
//! last to end before the placements are modelled on the figure every placement of the night read,
//! [`TESTS_PEAK_MIB`] at 400 s, and end with it ([`tests_points`]). Hours after the coverage
//! compiles' last run, the bound has dropped their own classes and their target class (the
//! target's coverage compiles) and keeps the target kind class (every compile of the target),
//! whose last 64 runs are the test compiles.
//!
//! On the farm every placement of such a compile, whatever its file, logged `sized_from` `class`
//! and `memory_peak_bytes` 4,472,176,640 at `memory_peak_offset_ms` 400,000: the target kind
//! class's curve, the test compiles', in place of what the compile's own runs measured. A build
//! host took 14 of them within five minutes, and each held 10.6 to 17 GB.

use std::collections::BTreeSet;

use js_jobs::{JobId, JobRecord};
use js_sizing::Day;

use super::super::Engine;
use super::tests::{charge, naming, open_of, placed_on, walk, world};
use crate::engine::rig::Tables;
use crate::sizes::curve_rig::{memory_run_of, queued_spec, run_booking, spec_of_action};
use crate::sizes::{Curves, JobSizes, SizedFrom};

/// The farm time of the walks, in milliseconds: after every run the rig teaches (73,336 s of
/// runs, the memory rig's own classes' included), within their day.
const NOW_MS: u64 = 84_000_000;

const MIB: u64 = 1 << 20;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 << 30;

/// What a build host of the farm books (`memory_capacity_bytes` of its placement lines).
const ROOM: u64 = 228_653_490_176;

/// The seconds of a point of the runs' memory series, as the farm's agents sent them.
const EVERY: u32 = 8;

/// The host the walks offer.
const ON: &str = "build-host";

/// The `size-class` label of `sql_linked_tests`'s coverage compiles: their target, kind and `cov`.
const COV: &str = "sql-linked-tests.mojo-compile.cov.build";

/// The `size-class` label of `sql_linked_tests`'s test compiles: their target, kind and `tests`.
const TESTS: &str = "sql-linked-tests.mojo-compile.tests.build";

/// The `size-fallback` label of every Mojo compile: its kind.
const KIND: &str = "mojo-compile.build.kind";

/// The program of every Mojo compile, as its history key names it.
const COMPILE: &str = "komira/tools/build/mojo/__mojo_compile__/mojo_compile";

/// The most a test compile's curve reaches, in MiB: 4,472,176,640 bytes, the `memory_peak_bytes`
/// of every placement of the night.
const TESTS_PEAK_MIB: u32 = 4_265;

/// The coverage compiles of `sql_linked_tests` as the job store's rows recorded them, by test file
/// (`test_run_sql_` left out), in the order a build host took them: each run's most memory in MiB
/// (its memory series' largest point) and its seconds, oldest first.
const FILES: [(&str, &[(u32, u32)]); 14] = [
    ("multifile", &[(17_088, 778)]),
    (
        "joins",
        &[(16_557, 889), (16_638, 747), (14_877, 886), (15_865, 691)],
    ),
    ("iceberg", &[(18_719, 690)]),
    (
        "csv",
        &[(16_253, 751), (16_173, 782), (18_393, 917), (15_879, 835)],
    ),
    (
        "window",
        &[(16_243, 758), (15_672, 809), (15_160, 851), (17_563, 791)],
    ),
    (
        "distinct",
        &[(14_479, 876), (14_997, 827), (16_747, 807), (18_948, 837)],
    ),
    (
        "topn",
        &[(16_980, 934), (16_132, 895), (16_011, 987), (13_821, 788)],
    ),
    (
        "union_all",
        &[(15_671, 1_016), (16_976, 898), (13_898, 919), (15_569, 699)],
    ),
    (
        "correlated",
        &[(14_725, 1_011), (16_832, 799), (15_897, 830), (16_464, 712)],
    ),
    (
        "int_sum",
        &[(15_866, 831), (13_103, 926), (17_283, 952), (16_773, 810)],
    ),
    (
        "group_keys",
        &[(15_641, 781), (16_468, 863), (18_912, 778), (16_759, 782)],
    ),
    (
        "window_frames",
        &[(18_756, 821), (18_672, 744), (20_479, 947), (15_954, 682)],
    ),
    (
        "copy_partitioned",
        &[(16_031, 828), (19_184, 779), (17_556, 815), (15_213, 782)],
    ),
    (
        "join_kinds",
        &[(16_406, 862), (18_410, 800), (13_828, 940), (15_824, 576)],
    ),
];

/// The points of a test compile's memory series: 3,764 MiB for 400 s, then its most for its last
/// 8 s, so its curve reaches [`TESTS_PEAK_MIB`] at 400,000 ms.
fn tests_points() -> Vec<u32> {
    [vec![3_764; 50], vec![TESTS_PEAK_MIB]].concat()
}

/// The history key of `sql_linked_tests`'s compile of `test` under `dir` (`cov` or `tests`).
fn action(dir: &str, test: &str) -> String {
    let test = format!("test_run_sql_{test}");
    format!("komira//src/sql_shell:sql_linked_tests {COMPILE} {dir}/tests/{test}/{test}")
}

/// Teaches the engine the run `id` of the action `key` of target class `class`, whose memory series
/// is `points` MiB at [`EVERY`] seconds a point; the run's record.
fn teach_run(
    engine: &mut Engine,
    tables: &Tables,
    (id, key, class): (&str, &str, &str),
    points: &[u32],
) -> JobRecord {
    let spec = spec_of_action(key, (class, KIND));
    let job = memory_run_of(tables, (id, spec), (EVERY, points));
    assert!(engine.sizes().observe(&job, run_booking()), "{id}");
    job
}

/// When `job` ended, in milliseconds on the store's clock.
fn ended_ms(job: &JobRecord) -> u64 {
    let ended = job.result.as_ref().unwrap().timing.ended_at;
    u64::try_from(ended.as_duration().as_millis()).unwrap()
}

/// An engine over one build host, its memory judged by curve, taught every coverage compile of
/// [`FILES`] and then 64 test compiles of the target, whose profiles have since dropped every class
/// the coverage compiles alone taught: their own classes and their target class.
fn farm() -> (Engine, Tables) {
    let (mut engine, tables) = world((Curves::On, naming(&[ON])), &[ON], BIG);
    let mut last = 0;
    for (test, runs) in FILES {
        for (n, (mib, secs)) in runs.iter().enumerate() {
            let points = vec![*mib; secs.div_ceil(EVERY) as usize];
            let run = (&*format!("cov-{test}-{n}"), &*action("cov", test), COV);
            last = ended_ms(&teach_run(&mut engine, &tables, run, &points));
        }
    }
    for n in 0..64 {
        let (test, _) = FILES[n % FILES.len()];
        let run = (&*format!("tests-{n}"), &*action("tests", test), TESTS);
        teach_run(&mut engine, &tables, run, &tests_points());
    }
    engine.sizes().drop_profiles_ended_by(last);
    (engine, tables)
}

/// The queued coverage compile of `test`.
fn queued(tables: &Tables, test: &str) -> JobRecord {
    let spec = spec_of_action(&action("cov", test), (COV, KIND));
    queued_spec(tables, test, spec)
}

/// The charge of `job` on the host at each of `ages_ms` after the last walk.
fn terms(engine: &Engine, job: &str, ages_ms: &[u64]) -> Vec<u64> {
    let held = charge(engine, ON).unwrap();
    let job = JobId::parse(job).unwrap();
    ages_ms
        .iter()
        .map(|age| held.job_at(&job, *age).unwrap())
        .collect()
}

/// The largest of the last memory samples of `key`'s class: the most its own runs measured.
fn most_of(engine: &mut Engine, key: &js_sizing::Key) -> u64 {
    engine.sizes().class_max_memory_of(key, Day(0)).unwrap()
}

/// The moments of a compile's life the tests read its charge at: its start, the 400th second
/// (where the test compiles' curve is largest), the 600th (past their end) and three hours on.
const AGES_MS: [u64; 4] = [0, 400_000, 600_000, 3 * 3_600_000];

/// Asserts a coverage compile whose own runs were measured is charged the most they measured,
/// whatever its file: `multifile`, `joins` and `iceberg`, whose own classes the profiles dropped,
/// are each charged the most its own runs held (17,088, 16,638 and 18,719 MiB), with no margin, at
/// its start, at 400 s, at 600 s and three hours on, three different figures; their placement lines
/// say `sized_from` `class`. A compile of a file whose own class has never run (`q6`) is charged as
/// a new action: the most its target's coverage compiles held, whose class the profiles dropped as
/// well. Catches the three charged one figure, the target kind class's curve of test compiles
/// (3,764 MiB to 400 s, 4,472,176,640 bytes at 400 s and nothing past 408 s), as the farm's
/// placements logged; and the mean of a compile's runs (15,984 MiB for `joins`, below what its
/// heaviest run held) or a margin on the most.
#[test]
fn a_coverage_compile_whose_own_runs_were_measured_is_charged_them_after_its_profile_is_dropped() {
    let (mut engine, tables) = farm();
    let names = ["multifile", "joins", "iceberg", "q6"];
    let queue: Vec<JobRecord> = names.iter().map(|test| queued(&tables, test)).collect();
    let tests = &names[..3];
    let open = open_of(&[(ON, Some(ROOM))]);
    let decided = walk(&mut engine, &queue, &open, &[], NOW_MS);
    let all: Vec<String> = queue.iter().map(|job| format!("{}@{ON}", job.id)).collect();
    assert_eq!(placed_on(&decided), all);
    let mut figures = BTreeSet::new();
    for (test, job) in tests.iter().zip(&queue) {
        let from = engine.sizes().sized_from(job, Day(0));
        assert_eq!(from, Some(SizedFrom::Class), "{test}");
        let own = most_of(&mut engine, &JobSizes::key_of(job));
        let runs = FILES.iter().find(|(file, _)| file == test).unwrap().1;
        let most = runs.iter().map(|(mib, _)| u64::from(*mib)).max().unwrap();
        assert_eq!(own, most * MIB, "{test}");
        assert_eq!(terms(&engine, test, &AGES_MS), [own; 4], "{test}");
        figures.insert(own);
    }
    assert_eq!(figures.len(), 3);
    let new = &queue[3];
    let target = JobSizes::target_key_of(new).unwrap();
    let kin = most_of(&mut engine, &target);
    assert_eq!(terms(&engine, "q6", &AGES_MS), [kin; 4]);
}

/// Asserts the burst a build host took is charged the most each compile's own runs measured:
/// offered the fourteen coverage compiles of [`FILES`] alone, a host that books 228,653,490,176
/// bytes takes fewer than all of them, each placed one charged the most its own class's runs held
/// for as long as it runs (still at 600 s), and its sum at its largest within what it books.
/// Catches the burst placed whole, each compile charged the test compiles' curve (at most
/// 4,472,176,640 bytes, nothing past 408 s), as the farm placed 14 within five minutes and each
/// held 10.6 to 17 GB.
#[test]
fn the_burst_of_coverage_compiles_is_charged_their_own_runs() {
    let (mut engine, tables) = farm();
    let queue: Vec<JobRecord> = FILES
        .iter()
        .map(|(test, _)| queued(&tables, test))
        .collect();
    let open = open_of(&[(ON, Some(ROOM))]);
    let decided = walk(&mut engine, &queue, &open, &[], NOW_MS);
    assert!(!decided.is_empty());
    assert!(decided.len() < FILES.len(), "{:?}", placed_on(&decided));
    for (job, _, _) in &decided {
        let record = queue.iter().find(|queued| queued.id == *job).unwrap();
        let own = most_of(&mut engine, &JobSizes::key_of(record));
        let at = [0, 600_000];
        assert_eq!(terms(&engine, job.as_str(), &at), [own; 2], "{job}");
    }
    let most = charge(&engine, ON).unwrap().peak().total;
    assert!(most <= ROOM, "{most} bytes at most");
}
