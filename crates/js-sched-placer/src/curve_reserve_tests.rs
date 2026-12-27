//! The start a waiting job holds a host for and the end it is told to have, read to the
//! millisecond from the sums and curves the fit test reads (`jobs_backfill`). The rig is that of
//! the parent module: hosts of 88 cores busy with jobs of `fill` (4 cores for 40 s) and, for the
//! start past 128 s, with jobs of `ward` (4 cores for 200 s), and a `compile` (22 cores for 60 s)
//! that fits no host now. Every pass is at a farm time the test sets, half a second after
//! [`NOW_MS`], so that no start or end is a whole second.

use std::collections::BTreeMap;

use js_jobs::{JobId, JobRecord, NewJob};
use js_types::HostId;

use super::{MEASURED, NOW_MS, Scene, at, host, mode};
use crate::engine::jobs_walker::walker;
use crate::sizes::curve_rig::{busy_until, queued_of, spec_of_class, teach, teach_ends};
use crate::sizes::{Curves, bounds_of};

/// The farm time of the walks, in milliseconds: not a whole second after [`NOW_MS`].
const WALK_MS: u64 = NOW_MS + 500;

/// What `scene` holds for the first job of `queue`, which waits when walked at [`WALK_MS`], on each of
/// its hosts alone: the start the walk tells for it there, in milliseconds from then.
fn starts(scene: &mut Scene, queue: &mut Vec<JobRecord>) -> BTreeMap<HostId, u64> {
    let (placed, waiting) = scene.walk(queue, WALK_MS, None);
    assert_eq!(placed, Vec::new());
    assert_eq!(waiting.len(), 1, "{waiting:?}");
    let now = at(WALK_MS);
    let record = queue[0].clone();
    let walker = scene
        .engine
        .shaped(walker(&record, now).unwrap(), &record, now);
    let mut starts = BTreeMap::new();
    for on in scene.names.clone() {
        let hosts = [host(on)];
        starts.extend(scene.engine.reservation(&walker, (hosts.iter(), false)));
    }
    starts
}

/// Whether the compile of a scene of one host `a` holding `holds`, passed at `offset_ms` after
/// [`WALK_MS`], is placed on it.
fn placed_at(holds: (&str, usize, u64), offset_ms: u64) -> bool {
    let mut scene = Scene::new(mode(Curves::On), &[("a", 0, 0)]);
    scene.hold("a", (holds.0, holds.1), holds.2);
    let mut queue = scene.queue(("compile", 1), "compile");
    let (placed, _) = scene.pass(&mut queue, WALK_MS + offset_ms, None);
    placed == vec![(JobId::parse("compile-00").unwrap(), host("a"))]
}

/// Asserts the start a waiting job holds a host for is the first moment the fit test accepts it, to
/// the millisecond: 19 jobs of `fill` (76 000 m of the 88 000) of 30 s, 20 s and 39 s of their 40 s
/// leave room for a compile of 22 000 m from 9.5 s, 19.5 s and 0.5 s after a walk half a second
/// into a second, and a pass at that moment places the compile on the host while a pass a
/// millisecond before does not. On the three hosts of the measured shape, which free 10 s, 20 s and 30
/// s after [`NOW_MS`], the starts are 9.5 s, 19.5 s and 29.5 s, and the walk holds the first host at
/// the first. Catches a start rounded to a slot, one that is not the first moment the fit test
/// accepts, and a start read from other curves than the fit's.
#[test]
fn a_waiting_jobs_start_is_the_first_moment_the_fit_test_accepts_it_to_the_millisecond() {
    for (age_s, start) in [(30, 9_500), (20, 19_500), (39, 500)] {
        let mut scene = Scene::new(mode(Curves::On), &[("a", 19, age_s)]);
        let mut queue = scene.queue(("compile", 1), "compile");
        assert_eq!(
            starts(&mut scene, &mut queue),
            BTreeMap::from([(host("a"), start)]),
            "fills {age_s} s old"
        );
        assert!(
            !placed_at(("fill", 19, age_s), start - 1),
            "{age_s} s old, 1 ms before {start} ms"
        );
        assert!(
            placed_at(("fill", 19, age_s), start),
            "{age_s} s old, at {start} ms"
        );
    }
    let mut scene = Scene::new(mode(Curves::On), &MEASURED);
    let mut queue = scene.queue(("compile", 1), "compile");
    let told = starts(&mut scene, &mut queue);
    let expected = [("a", 9_500), ("b", 19_500), ("c", 29_500)];
    assert_eq!(told, expected.map(|(on, ms)| (host(on), ms)).into());
    let hosts: Vec<HostId> = scene.names.iter().map(|on| host(on)).collect();
    let now = at(WALK_MS);
    let record = queue[0].clone();
    let walker = scene
        .engine
        .shaped(walker(&record, now).unwrap(), &record, now);
    let held = scene.engine.reservation(&walker, (hosts.iter(), false));
    assert_eq!(held, BTreeMap::from([(host("a"), 9_500)]));
}

/// Asserts a start is not held to 128 s: a host whose 22 cores of 4 are held by jobs of `ward`, 20
/// s into their 200 s, leaves a compile no room for 179.5 s after a walk half a second into a second,
/// when they end, and it holds the host at that start; a pass at that moment places it and one a
/// millisecond before does not. Catches a start capped at the end of a horizon of 128 s, where the
/// curves say the job fits from no earlier start.
#[test]
fn a_reservation_is_told_beyond_128_seconds_to_the_millisecond() {
    let mut scene = Scene::new(mode(Curves::On), &[("a", 0, 0)]);
    scene.hold("a", ("ward", 22), 20);
    let mut queue = scene.queue(("compile", 1), "compile");
    let told = starts(&mut scene, &mut queue);
    assert_eq!(told, BTreeMap::from([(host("a"), 179_500)]));
    assert!(!placed_at(("ward", 22, 20), 179_499));
    assert!(placed_at(("ward", 22, 20), 179_500));
}

/// The end the walk tells of `record` at [`NOW_MS`], with the ends of its CPU and memory curves.
fn ended(scene: &mut Scene, record: &JobRecord) -> (Option<u64>, (u64, u64)) {
    let now = at(NOW_MS);
    let shaped = scene
        .engine
        .shaped(walker(record, now).unwrap(), record, now);
    let ends = (shaped.cpu_term().end_ms(), shaped.memory.end_ms());
    (scene.engine.job_end(&shaped, now), ends)
}

/// Begins a walk at [`NOW_MS`] of `queued` over the hosts of `scene`, as a pass does before it
/// reads the ends of its jobs.
fn begin(scene: &mut Scene, queued: &[JobRecord]) {
    let hosts: Vec<HostId> = scene.names.iter().map(|on| host(on)).collect();
    scene
        .engine
        .begin_curve_walk(hosts.iter(), queued, at(NOW_MS));
    let bounds = bounds_of(scene.engine.capacities());
    scene.engine.sizes().set_bounds(bounds);
}

/// Asserts a job ends where the later of its CPU curve and its memory curve ends, however long
/// the runs of its class were, and where the walk reads its fit: a job of `pin` and one of `slow`
/// (both curves end together) at 6 s and 30 s; one whose runs lasted 300 s and whose CPU curve
/// ends at 300 s and memory at 200 s, ends at 300 s, and one whose memory ends at 300 s and CPU at
/// 200 s, at 300 s too (each end is that of the curve the fit tests, 4 s a point). A job whose class
/// has a CPU curve and no memory run, one of a class that has no run, and one that names its CPU
/// have none, and under `--placement-curves off` no job has. Catches an end read from a curve other
/// than the one the fit reads, one that stops at 128 s, and a job told an end by one of its two
/// curves alone.
#[test]
fn a_job_ends_where_the_later_of_its_cpu_and_memory_curves_ends_whatever_their_length() {
    let mut scene = Scene::new(mode(Curves::On), &[("a", 0, 0)]);
    teach_ends(
        scene.engine.sizes(),
        &scene.tables,
        ("cpulast", 24),
        (300, 300, 200),
    );
    teach_ends(
        scene.engine.sizes(),
        &scene.tables,
        ("memlast", 24),
        (300, 200, 300),
    );
    let classes = ["pin", "slow", "cpulast", "memlast", "compile", "unheard"];
    let queued: Vec<JobRecord> = classes
        .iter()
        .map(|class| queued_of(&scene.tables, &format!("{class}-job"), class))
        .collect();
    let spec = spec_of_class("named", 22_000, 1 << 30);
    let new = NewJob {
        id: Some(JobId::parse("named-00").unwrap()),
        spec,
        priority: 0,
        client: None,
    };
    let named = scene.tables.jobs.insert_queued(new).unwrap().record;
    let walked = [queued.clone(), vec![named.clone()]].concat();
    begin(&mut scene, &walked);
    let mut ends = |at: usize| ended(&mut scene, &queued[at]);
    assert_eq!(ends(0), (Some(6_000), (6_000, 6_000)));
    assert_eq!(ends(1), (Some(30_000), (30_000, 30_000)));
    assert_eq!(ends(2), (Some(300_000), (300_000, 200_000)));
    assert_eq!(ends(3), (Some(300_000), (200_000, 300_000)));
    assert_eq!(ends(4).0, None, "a CPU curve and no memory run");
    assert_eq!(ends(5).0, None, "no run at all");
    assert_eq!(ended(&mut scene, &named).0, None, "it names its CPU");

    let mut off = Scene::new(mode(Curves::Off), &[("a", 0, 0)]);
    let pin = queued_of(&off.tables, "pin-job", "pin");
    begin(&mut off, std::slice::from_ref(&pin));
    assert_eq!(ended(&mut off, &pin).0, None, "no curves");
}

/// Asserts that a job that waits behind one that holds a curve host holds none itself, and that no
/// host is searched for its start: over the three hosts of the measured shape, a compile that fits
/// no host now searches the three and holds `a`, and each large job behind it, of a class of its
/// own so that none waits as the size of another, searches none and holds none, whether 1 or 30
/// wait behind it. Catches a walk that searches the hosts' sums for each job that waits and then
/// drops what it found, and one that holds a second host for a job behind the first.
#[test]
fn a_job_behind_one_that_holds_searches_no_host_for_its_start() {
    for behind in [1, 30] {
        let mut scene = Scene::new(mode(Curves::On), &MEASURED);
        let mut queue = scene.queue(("compile", 1), "compile");
        for at in 0..behind {
            let class = format!("large-{at:02}");
            // Each class runs one point (2 s) longer than the one before: no two are the same size.
            let points = busy_until(60, 352, 142 + 2 * at);
            teach(scene.engine.sizes(), &scene.tables, (&class, 2), &points);
            queue.push(queued_of(&scene.tables, &format!("behind-{at:02}"), &class));
        }
        let (placed, waiting) = scene.pass(&mut queue, NOW_MS, None);
        assert_eq!(placed, Vec::new(), "{behind}");
        assert_eq!(waiting.len(), behind + 1, "{behind}");
        let held: Vec<&HostId> = scene.engine.book.held.keys().collect();
        assert_eq!(held, [&host("a")], "{behind}");
        assert_eq!(scene.engine.start_searches, 3, "{behind}");
    }
}
