//! Two ways a curve host could be booked past its CPU room, each through the code that books it:
//! two servers placing on one curve host at once (an update runs the new server beside the old
//! one), each judging the host by its own table, through whole passes over one in-memory store;
//! and a job placed and not started under a reading that shows the running jobs above their
//! bookings, through the engine's table and walk.

use std::cell::{Cell, RefCell};
use std::collections::{BTreeMap, BTreeSet};
use std::time::Duration;

use js_jobs::{Capacity, JobId, JobRecord, JobState, NewJob};
use js_registry::Placer;
use js_sched::RefusalKind;
use js_types::{HostId, ManualClock, Resources, Shape, Timestamp};

use super::tests::{NOW_MS, engine_in, live, mode, reading, refusal, walk};
use crate::curves::{CurveHosts, CurveSettings};
use crate::engine::jobs::{JobHosts, JobStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, at, host};
use crate::place::SchedPlacer;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{
    GRANULARITY, booking, burst_at, queued_of, run_booking, series_run, spec_of_class,
};

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The cores of the host `a` of the tests (88) times the default CPU slack: 96 800 m.
const LIMIT: u64 = 96_800;

/// A sink that ignores whatever a pass tells it.
struct Silent;

impl PassMetrics for Silent {
    fn job_placed(&self, _: Duration) {}
    fn store_write_failed(&self) {}
}

impl JobStarts for Silent {
    fn placed(&self, _: &JobId, _: &HostId) {}
    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// The 24 runs of `early` (a burst of 22 cores from its 20th second, a quarter core otherwise)
/// recorded in `tables`: what a class needs to book its curve.
fn early_runs(tables: &Tables) -> Vec<JobRecord> {
    let points = burst_at(20, 352, 140);
    let granularity = u32::try_from(GRANULARITY).unwrap();
    (0..24)
        .map(|at| {
            let id = format!("early-{at:02}");
            series_run(tables, (&id, "early"), (&points, granularity))
        })
        .collect()
}

/// A server's placer under `--placement-curves on` that books the host `a` of 88 cores by curve,
/// its history taught `runs`, at [`NOW_MS`].
fn server(runs: &[JobRecord]) -> SchedPlacer {
    let clock = ManualClock::new(Timestamp::from_millis(NOW_MS));
    let curve = CurveSettings {
        hosts: CurveHosts::new([host("a")].into_iter().collect()),
        ..CurveSettings::default()
    };
    let placer = SchedPlacer::new(mode(Curves::On), clock).with_curve_settings(curve);
    let caps = BTreeMap::from([("arch".to_owned(), "x86_64".to_owned())]);
    let shape = Shape::new(Resources::new(88_000, 256 * GIB, 0, None).unwrap(), caps);
    placer.engine().host_up(&host("a"), &shape, at(NOW_MS));
    for run in runs {
        assert!(
            placer.engine().sizes().observe(run, run_booking()),
            "{}",
            run.id
        );
    }
    placer
}

/// One pass of `placer` over `tables` with `a` open, held by the store to its 96 800 m (which a
/// curve host's commit lifts) and 256 GiB, telling `starts`: the jobs it placed.
fn pass(placer: &SchedPlacer, tables: &Tables, starts: &dyn JobStarts) -> Vec<JobId> {
    placer.heard(&host("a"), None);
    let capacity = Capacity {
        cpu_millis: LIMIT,
        memory_bytes: 256 * GIB,
        disk_bytes: 0,
        accelerators: 0,
    };
    let offer = OpenHost {
        capacity: Some(capacity),
        ..OpenHost::default()
    };
    let open = BTreeMap::from([(host("a"), offer)]);
    let none = BTreeSet::new();
    let hosts = JobHosts {
        open: &open,
        hello: &none,
        tainted: &none,
        whole: None,
    };
    placer
        .place_jobs_with(&tables.jobs, &hosts, (starts, &Silent))
        .unwrap()
}

/// Records the queued job `id` of `class` that names `cpu` millicores (0: its class's history
/// sizes it) and 64 MiB, at `priority`.
fn submit(tables: &Tables, id: &str, (class, cpu, priority): (&str, u64, i32)) -> JobRecord {
    let new = NewJob {
        id: Some(JobId::parse(id).unwrap()),
        spec: spec_of_class(class, cpu, 64 * MIB),
        priority,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap().record
}

/// [`submit`]: the job `id` of its own class that names `cpu` millicores, at priority 0.
fn named(tables: &Tables, id: &str, cpu: u64) -> JobRecord {
    submit(tables, id, (id, cpu, 0))
}

/// The other server of an update's overlap, run between two commits of one server's pass: at
/// the first commit it is told of, the job `first` of `early` is submitted ahead of every
/// queued job and the other server runs a whole pass, which places it.
struct Overlap<'a> {
    /// The other server.
    other: &'a SchedPlacer,
    /// The store both share.
    tables: &'a Tables,
    /// Whether the other server is still to run.
    pending: Cell<bool>,
    /// What its pass placed.
    placed: RefCell<Vec<JobId>>,
}

impl JobStarts for Overlap<'_> {
    fn placed(&self, _: &JobId, _: &HostId) {
        let run = self.pending.replace(false).then_some(());
        run.into_iter().for_each(|()| {
            submit(self.tables, "first", ("early", 0, 1));
            *self.placed.borrow_mut() = pass(self.other, self.tables, &Silent);
        });
    }

    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// Asserts that two servers placing on one curve host at once never book it past its CPU room.
/// The host `a` (96 800 m) holds a running job that names 60 000 m. Server B's pass decides two
/// placements on its table: `tick` (a job that names 1000 m) and `second` (a job of `early`,
/// whose burst of 22 000 m fits 61 000 m). Between B's two commits, server A runs a pass from
/// its own table: a job of `early` submitted ahead of the queue, `first`, fits (83 000 m at the
/// burst) and is committed, and `second` no longer fits A's table. B's commit of `second`, decided
/// on a picture of the host without `first`, is refused by the store, so `second` stays queued
/// and a later pass of B leaves it queued too; the host's fullest booked slot is then the 83 000 m
/// of the running job, `tick` and `first`, within the 96 800 m, where the two bursts together
/// would book 105 000 m. Catches a store that holds a curve host to no CPU while each server
/// judges the host from its own table.
#[test]
fn two_servers_placing_on_one_curve_host_at_once_never_book_it_past_its_cpu_room() {
    let tables = Tables::new();
    // The runs move the store's clock on by their wall time (56 minutes, ending well before).
    let runs = early_runs(&tables);
    tables.set_ms(NOW_MS - 10_000);
    let (a, b) = (server(&runs), server(&runs));
    let fill = named(&tables, "fill", 60_000);
    tables
        .jobs
        .place(&fill.id, host("a"), booking(60_000, 64 * MIB))
        .unwrap();
    for (from, to) in [
        (JobState::Placed, JobState::Starting),
        (JobState::Starting, JobState::Running),
    ] {
        tables.jobs.transition(&fill.id, from, to).unwrap();
    }
    // Submitted in this order, a second apart, so that B's pass commits `tick` first.
    tables.set_ms(NOW_MS - 2_000);
    let tick = named(&tables, "tick", 1_000);
    tables.set_ms(NOW_MS - 1_000);
    let second = queued_of(&tables, "second", "early");
    tables.set_ms(NOW_MS);

    let overlap = Overlap {
        other: &a,
        tables: &tables,
        pending: Cell::new(true),
        placed: RefCell::new(Vec::new()),
    };
    let by_b = pass(&b, &tables, &overlap);
    let first = JobId::parse("first").unwrap();
    assert_eq!(overlap.placed.into_inner(), vec![first], "server A's pass");
    assert_eq!(by_b, vec![tick.id], "server B's pass");
    let state = |id: &JobId| tables.jobs.get_job(id).unwrap().unwrap().state;
    assert_eq!(state(&second.id), JobState::Queued);

    assert!(pass(&b, &tables, &Silent).is_empty(), "B's next pass");
    assert_eq!(state(&second.id), JobState::Queued);
    let peaks = b.curve_view().unwrap().host_peaks;
    assert_eq!(peaks, BTreeMap::from([(host("a"), 83_000)]));
}

/// A host `a` whose reading shows 40 000 m demanded over a window that opened 5 s ago, holding a
/// job of no class booked 1000 m that started a minute ago and a job of no class booked 30 000 m
/// placed on it before the window opened, started `fresh_age` ms ago (`None`: not started).
fn above_its_booking(fresh_age: Option<u64>) -> super::Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    live(&mut engine, "a", ("hot", 1_000), (None, Some(60_000)));
    live(&mut engine, "a", ("fresh", 30_000), (None, fresh_age));
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 40_000)), at(NOW_MS));
    engine
}

/// Asserts that a job placed and not started is never netted away by the reading. Under a
/// reading of 40 000 m, a host whose only started job is booked 1000 m has 39 000 m beyond its
/// started jobs, which the table keeps as 39 000 m at slot 0 beside the 31 000 m of charges (the
/// job not started being in no reading), fading over the slots ahead (29 640 m at slot 1, the
/// larger of that and what the scheduler books beyond the jobs, 0 m past slot 30), so a job that
/// names 30 000 m is refused as `cpu-curve` at slot 0 with 70 000 m counted (it would have been
/// placed on 9000 m, on top of the start), and one of 26 800 m, which fills the host to its
/// 96 800 m at slot 0 and fits every slot after, is placed. Started a second ago, inside the
/// reading's window, the job of 30 000 m is still charged in full beside the 39 000 m (the
/// reading holds little of it); started 6 s ago, before the window opened, the reading holds it,
/// and what is beyond both is 9000 m at slot 0. Catches a reading that nets every live job's
/// charge from it, one that nets a job started inside its window, and one that nets no job's.
#[test]
fn a_job_placed_and_not_started_is_never_netted_away_by_the_reading() {
    let tables = Tables::new();
    let mut engine = above_its_booking(None);
    let table = engine.table_of(&host("a"), at(NOW_MS));
    assert_eq!((table.residual(0), table.charges[0]), (39_000, 31_000));
    assert_eq!((table.above, table.below), (39_000, 0));
    assert_eq!(table.residual(1), 29_640);
    assert_eq!(table.residual(31), table.booked);
    let big = named(&tables, "big", 30_000);
    let (placed, _) = walk(&mut engine, &[big], (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let figures = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    assert_eq!(figures, Some(("big".to_owned(), 70_000, 30_000, LIMIT)));
    let fits = named(&tables, "fits", 26_800);
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&fits), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(fits.id, host("a"))]));

    for (age, above) in [(1_000, 39_000), (6_000, 9_000)] {
        let engine = above_its_booking(Some(age));
        let table = engine.table_of(&host("a"), at(NOW_MS));
        let read = (table.residual(0), table.charges[0]);
        assert_eq!(read, (above, 31_000), "started {age} ms ago");
        assert_eq!(
            (table.above, table.below),
            (above, 0),
            "started {age} ms ago"
        );
    }
}

/// A host `a` whose reading shows 10 000 m demanded, holding a job of no class booked 30 000 m
/// that started a minute ago.
fn below_its_booking() -> super::Engine {
    let mut engine = engine_in(mode(Curves::On), CurveSettings::default(), &["a"]);
    live(&mut engine, "a", ("hot", 30_000), (None, Some(60_000)));
    engine.heard(&host("a"), Some(&reading(1, 0)), at(NOW_MS - 5_000));
    engine.heard(&host("a"), Some(&reading(2, 10_000)), at(NOW_MS));
    engine
}

/// Asserts that a reading below a started job that books flat never lowers it. A host whose only
/// job (30 000 m, of no class, so booked flat, started a minute ago) is read at 10 000 m has
/// nothing below its charge: the table charges it 30 000 m at every slot. A job that names
/// 80 000 m is refused as `cpu-curve` at slot 0 with 30 000 m counted; a job of 66 800 m, which
/// fills the host to its 96 800 m, is placed. The rule before lowered it by the reading (20 000 m
/// below, 10 000 m at slot 0) and refused the job of 80 000 m only at slot 2, so a host whose flat
/// job read low while it waited on I/O took work into the room its burst was about to use.
/// Catches a reading below the charges that lowers a job booked flat.
#[test]
fn a_reading_below_a_started_job_that_books_flat_never_lowers_it() {
    let tables = Tables::new();
    let mut engine = below_its_booking();
    let table = engine.table_of(&host("a"), at(NOW_MS));
    assert_eq!((table.above, table.below), (0, 0));
    let read: Vec<u64> = [0, 1, 2, 31].map(|slot| table.read_charge(slot)).to_vec();
    assert_eq!(read, [30_000, 30_000, 30_000, 30_000]);
    let big = named(&tables, "big", 80_000);
    let (placed, _) = walk(&mut engine, &[big], (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::new());
    let figures = refusal(&mut engine, "a", RefusalKind::CpuCurve);
    assert_eq!(figures, Some(("big".to_owned(), 30_000, 80_000, LIMIT)));
    let fits = named(&tables, "fits", 66_800);
    let (placed, _) = walk(&mut engine, std::slice::from_ref(&fits), (&["a"], NOW_MS));
    assert_eq!(placed, BTreeMap::from([(fits.id, host("a"))]));
}
