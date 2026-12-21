//! What a curve host's own use (its system and services, with no job running) does to its CPU
//! sum: a host of 28 cores (28 000 m, the limit of its sum) and a class `whole` whose runs used
//! all 28 cores for their first 40 s, so a job of it is the host's cores there. The host's reading
//! is its whole use, and the sum is over jobs: a reading in which no job ran adds nothing above 0.

use std::collections::BTreeMap;

use js_jobs::{JobId, JobRecord, Needs};
use js_sched::RefusalKind;
use js_types::Resources;

use super::{GIB, NOW_MS, engine_in, live, mode, reading, walk};
use crate::curves::CurveSettings;
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{busy_until, queued_of, teach};

/// The cores of the host of these tests, in millicores: the limit of its sum.
const CORES: u64 = 28_000;

/// What the host uses of its own with no job running, in millicores: 1.32 cores.
const OWN: u64 = 1_320;

/// An engine over the one host `m` of [`CORES`] and 88 GiB, under `--placement-curves on`, with
/// the class `whole` taught: 24 runs at 28 cores (448 sixteenths) for 40 s, then a quarter core
/// to 140 s.
fn whole_host(tables: &Tables) -> Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &[]);
    engine.host_up(&host("m"), &capped_shape(CORES, 88 * GIB), at(0));
    teach(
        engine.sizes(),
        tables,
        ("whole", 24),
        &busy_until(40, 448, 140),
    );
    engine
}

/// Host `m` is read at `at_ms`, the reading numbered `seq`, its busy time since its agent started
/// `total` millicore-windows: over the 5 s since the reading before, the difference of the two.
fn read(engine: &mut Engine, (seq, total): (u64, u64), at_ms: u64) {
    engine.heard(&host("m"), Some(&reading(seq, total)), at(at_ms));
}

/// What a `cpu-curve` refusal names: the job, what the sum counted, what the job added and the
/// limit, with the offset the sum was largest at and the readings' correction there.
type Said = ((String, u64, u64, u64), (u64, i128));

/// The latest `cpu-curve` refusal of `m` ([`Said`]).
fn refused(engine: &mut Engine) -> Option<Said> {
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host("m"), RefusalKind::CpuCurve)?;
    let terms = figures.terms.as_ref()?;
    let counted = (job.to_string(), figures.counted, figures.new, figures.limit);
    Some((counted, (terms.offset_ms, terms.correction)))
}

/// Asserts that a job whose curve is the host's whole cores is placed on a host with no job
/// running whose reading shows only the host's own use: `m` read at 1320 m with nothing on it has
/// a sum of 0 now and no correction, and a job of `whole` (28 000 m for its first 40 s, the
/// host's cores) is placed there, with no `cpu-curve` refusal. Catches an idle host's own use
/// counted in its sum as a reading correction, which refused the job on every pass with
/// `counted 1320m + new 28000m > limit 28000m`, so that a job held to a host's cores never fit a
/// live host.
#[test]
fn a_job_whose_curve_is_the_hosts_cores_is_placed_on_a_host_with_no_job_running() {
    let tables = Tables::new();
    let mut engine = whole_host(&tables);
    read(&mut engine, (1, 0), NOW_MS - 5_000);
    read(&mut engine, (2, OWN), NOW_MS);
    let job = queued_of(&tables, "new-whole", "whole");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["m"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(job.id.clone(), host("m"))]));
    assert_eq!(refused(&mut engine), None);
    let table = engine.book.tables[&host("m")].clone();
    assert_eq!(table.correction_at(0), 0);
    assert_eq!(
        table.total_at(0),
        CORES,
        "the job alone, at the host's cores"
    );
    assert_eq!(
        table.total_at(40_000),
        250,
        "the job's quarter core after its 40 s"
    );
}

/// Asserts that beside a running job the whole-host job waits, and is placed once that job ends
/// and the next reading has no job in it: `m` runs a job of 1000 m (no class, charged it for its
/// life, 60 s old) and is read at 2320 m (the job and the host's own 1320 m), so the whole-host
/// job is refused as `cpu-curve` at offset 0 with 2320 m counted (the job's 1000 m and the
/// reading's +1320 m, which with a job in the reading cannot be told from the job's own use beyond
/// its figure), 28 000 m new and the limit of 28 000 m. The job ends; the next reading, 5 s on,
/// shows the host's own 1320 m alone, and the whole-host job is placed. Catches a whole-host job
/// placed beside a running job, and one that still waits once the host holds no job.
#[test]
fn beside_a_running_job_the_whole_host_job_waits_and_is_placed_once_the_job_ends() {
    let tables = Tables::new();
    let mut engine = whole_host(&tables);
    live(&mut engine, "m", ("held", 1_000), (None, Some(60_000)));
    read(&mut engine, (1, 0), NOW_MS - 5_000);
    read(&mut engine, (2, 1_000 + OWN), NOW_MS);
    let job = queued_of(&tables, "new-whole", "whole");
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["m"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let counted = ("new-whole".to_owned(), 1_000 + OWN, CORES, CORES);
    let correction = i128::from(OWN);
    assert_eq!(refused(&mut engine), Some((counted, (0, correction))));

    let held = JobId::parse("held").unwrap();
    engine.job_failed(&held);
    engine.book.live.remove(&held);
    let later = NOW_MS + 5_000;
    read(&mut engine, (3, 1_000 + 2 * OWN), later);
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["m"], later));
    assert_eq!(placed, BTreeMap::from([(job.id.clone(), host("m"))]));
    assert_eq!(refused(&mut engine), None);
}

/// Asserts that a reading with no job in it still lowers the sum: `m` holds a job placed and not
/// started (no class, 8000 m for its life), which no reading holds, and reads 1320 m. The sum now
/// is the job's 8000 m, not 9320 m, and a job naming 20 000 m is placed beside it (28 000 m, the
/// cores); one naming 20 001 m is refused as `cpu-curve` with 8000 m counted and no correction.
/// Catches a job placed and not started taken for one in the reading, which would count the
/// host's own use beside it.
#[test]
fn a_job_not_started_is_not_in_the_reading_and_the_hosts_own_use_is_not_counted_beside_it() {
    for (cpu, fits) in [(20_000, true), (20_001, false)] {
        let tables = Tables::new();
        let mut engine = whole_host(&tables);
        live(&mut engine, "m", ("placed", 8_000), (None, None));
        read(&mut engine, (1, 0), NOW_MS - 5_000);
        read(&mut engine, (2, OWN), NOW_MS);
        let job = named(&tables, "named", cpu);
        let (placed, _) = walk(&mut engine, std::slice::from_ref(&job), (&["m"], NOW_MS));
        assert_eq!(placed.contains_key(&job.id), fits, "{cpu} m");
        let counted = ("named".to_owned(), 8_000, cpu, CORES);
        let expected = (!fits).then_some((counted, (0, 0)));
        assert_eq!(refused(&mut engine), expected, "{cpu} m");
    }
}

/// A queued job of the tables that names `cpu` millicores and 1 GiB.
fn named(tables: &Tables, id: &str, cpu: u64) -> JobRecord {
    let needs = Needs::Shape(Resources::new(cpu, GIB, 0, None).unwrap());
    tables.submit_with(id, needs, 600)
}
