//! The paths that decide by the host's sums besides a placement on an open host: a job behind the
//! one a host is held for (its memory curve in the host's memory sum from its start), a host not
//! read yet (its sums with no host term), and a host the walk did not offer (its sums built for
//! `/metrics` all the same). The rig and the classes are those of `memory_room_tests`: hosts of 88
//! cores whose agent reports the cap of its jobs and a swap with zswap, named for memory, held to
//! [`ROOM`] of memory, under `--placement-curves on`.

use js_jobs::{AllocationId, Booked, JobId};
use js_sched::RefusalKind;

use super::super::curve_room::LiveJob;
use super::tests::{flat_of, memory_refusal_at, naming, open_of, placed_on, running, walk, world};
use crate::engine::Engine;
use crate::engine::rig::host;
use crate::sizes::curve_rig::{busy_until, queued_of, queued_spec, spec_of_class, teach};
use crate::sizes::{Curves, JobSizes};

/// The farm time of the walks, in milliseconds: that of `memory_room_tests`.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the room holds a host to.
const ROOM: u64 = 20 * GIB;

/// The memory the scheduler's hosts have.
const BIG: u64 = 256 * GIB;

/// Asserts a job behind the one a host is held for is judged by the host's memory sum with the held
/// job's memory curve in it from its start: host `a` (never read) runs a job of `compile` and one
/// of `short`, both just started (12 GiB for 20 s, then 1 GiB to 60 s); a job of `compile` (10 GiB
/// for 20 s) does not fit now (22 GiB) and holds `a` from 20 s, where it fits (11 GiB). A job of
/// `spike` behind it (1 GiB, then 10 GiB from 20 s to 30 s) fits beside the running jobs alone but
/// meets the held job's 10 GiB at 20 s: it is refused as `memory-curve`, 11 GiB counted at 20 s,
/// 10 GiB new, 20 GiB the limit. A job of `link` (1 GiB, then 10 GiB from 40 s) leaves the held
/// job room at every moment (12 GiB at most) and is placed on `a`. Catches a held host whose memory
/// sum leaves out the held job, and one closed to every job behind it whose end is not told.
#[test]
fn a_job_behind_the_held_one_is_judged_by_the_memory_sum_with_the_held_job_in_it() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let mut booked = Vec::new();
    for (name, class) in [("run-1", "compile"), ("run-2", "short")] {
        let model = queued_of(&tables, &format!("{name}-model"), class);
        let held = (Some(&model), flat_of(class, BIG));
        booked.push(("a", running(&mut engine, ("a", name), held, Some(0))));
    }
    let queue = [
        queued_of(&tables, "compile-00", "compile"),
        queued_of(&tables, "spike-00", "spike"),
        queued_of(&tables, "link-00", "link"),
    ];
    let open = open_of(&[("a", Some(ROOM))]);
    let _ = engine.take_refused();
    let decided = walk(&mut engine, &queue, &open, &booked, NOW_MS);
    assert_eq!(placed_on(&decided), ["link-00@a"]);
    let refused = memory_refusal_at(&mut engine, "a");
    let spike = ("spike-00".to_owned(), 11 * GIB, 10 * GIB, ROOM);
    assert_eq!(refused, Some((spike, (20_000, 0))));
}

/// Asserts a host named for memory that has sent no reading yet is held to its memory by its sum,
/// with no host term: host `a`, never read, runs a job of `compile` 30 s old (1 GiB for its next
/// 30 s), which books its class's flat figure, above 10 GiB. A job of `compile` (10 GiB for 20 s)
/// fits its sum (11 GiB of 20 GiB) and is placed, though the flat bookings would refuse it; a
/// second one would take the sum to 21 GiB and is refused as `memory-curve`, 11 GiB counted now.
/// Before, a named
/// host never read kept the flat test. Catches a host judged by its flat bookings until its first
/// reading.
#[test]
fn a_named_host_not_read_yet_is_held_to_its_memory_by_its_sum() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let model = queued_of(&tables, "run-model", "compile");
    let flat = flat_of("compile", BIG);
    assert!(flat + 10 * GIB > ROOM, "{flat}");
    let booked = running(
        &mut engine,
        ("a", "run-1"),
        (Some(&model), flat),
        Some(30_000),
    );
    let queue = [
        queued_of(&tables, "compile-00", "compile"),
        queued_of(&tables, "compile-01", "compile"),
    ];
    let open = open_of(&[("a", Some(ROOM))]);
    let _ = engine.take_refused();
    let decided = walk(&mut engine, &queue, &open, &[("a", booked)], NOW_MS);
    assert_eq!(placed_on(&decided), ["compile-00@a"]);
    let refused = memory_refusal_at(&mut engine, "a");
    let second = ("compile-01".to_owned(), 11 * GIB, 10 * GIB, ROOM);
    assert_eq!(refused, Some((second, (0, 0))));
}

/// Asserts a host with no reading yet is held to its cores by its CPU sum: host `a`, never read,
/// runs a job that named 80 000 m; a job that names 8000 m fits (88 000 m) and is placed, and one
/// that names 1 m behind it is refused as `cpu-curve`, 88 000 m counted. Catches a host with no
/// reading booked past its cores.
#[test]
fn a_host_not_read_yet_is_held_to_its_cores_by_its_sum() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let named = LiveJob {
        allocation: AllocationId::from_bits([1; 16]),
        host: host("a"),
        flat_millis: 80_000,
        memory_bytes: GIB,
        cpu_keys: None,
        memory_key: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - 10_000),
        ended: None,
    };
    let booked = hold_live(&mut engine, "run-1", named);
    let queue = [("fits-00", 8_000), ("over-00", 1)].map(|(name, millis)| {
        let spec = spec_of_class(name, millis, GIB);
        queued_spec(&tables, name, spec)
    });
    let open = open_of(&[("a", Some(ROOM))]);
    let _ = engine.take_refused();
    let decided = walk(&mut engine, &queue, &open, &[("a", booked)], NOW_MS);
    assert_eq!(placed_on(&decided), ["fits-00@a"]);
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host("a"), RefusalKind::CpuCurve).unwrap();
    let found = (job.as_str(), figures.counted, figures.new, figures.limit);
    assert_eq!(found, ("over-00", 88_000, 1, 88_000));
}

/// `held`, the live job `name`, held by the engine and its scheduler on its host, booking its flat
/// CPU and memory: what it books.
fn hold_live(engine: &mut Engine, name: &str, held: LiveJob) -> Booked {
    let job = JobId::parse(name).unwrap();
    let booked = shape(held.flat_millis, held.memory_bytes);
    engine.take_job(&job, &held.host, booked, Vec::new(), false);
    engine.book.live.insert(job, held);
    booked
}

/// A share booking of `cpu_millis` and `memory_bytes`.
fn shape(cpu_millis: u64, memory_bytes: u64) -> Booked {
    Booked::Shape {
        cpu_millis,
        memory_bytes,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    }
}

/// Asserts what `/metrics` books of a host the walk did not offer (cordoned, draining or held) is
/// its sums at offset 0, as for an offered host, not its flat bookings: host `b`, left out of the
/// walk, runs a job of `fill` 10 s old that books 9000 m (4000 m now by its curve) and 64 MiB for
/// its life, and a job of `compile` 30 s old that books 1000 m for its life and 12 GiB flat (1 GiB
/// now by its curve); never read. Its CPU sum now is 5000 m (flat 10 000 m) and its memory sum now
/// 1 GiB and 64 MiB (flat 12 GiB and 64 MiB), each also the largest total ahead. Catches the flat
/// bookings reported as booked for a host the walk did not offer.
#[test]
fn a_host_the_walk_did_not_offer_books_its_sums_now() {
    let (mut engine, tables) = world((Curves::On, naming(&["a", "b"])), &["a", "b"], BIG);
    teach(
        engine.sizes(),
        &tables,
        ("fill", 24),
        &busy_until(40, 64, 40),
    );
    let fill = queued_of(&tables, "fill-model", "fill");
    let compile = queued_of(&tables, "compile-model", "compile");
    let cpu_job = LiveJob {
        allocation: AllocationId::from_bits([1; 16]),
        host: host("b"),
        flat_millis: 9_000,
        memory_bytes: 64 * MIB,
        cpu_keys: Some(JobSizes::mean_keys_of(&fill)),
        memory_key: None,
        mean_keys: None,
        started_ms: Some(NOW_MS - 10_000),
        ended: None,
    };
    let memory_job = LiveJob {
        allocation: AllocationId::from_bits([2; 16]),
        flat_millis: 1_000,
        memory_bytes: 12 * GIB,
        cpu_keys: None,
        memory_key: Some(JobSizes::key_of(&compile)),
        mean_keys: Some(JobSizes::mean_keys_of(&compile)),
        started_ms: Some(NOW_MS - 30_000),
        ended: None,
        ..cpu_job.clone()
    };
    for (name, held) in [("cpu-1", cpu_job), ("memory-1", memory_job)] {
        hold_live(&mut engine, name, held);
    }
    let open = open_of(&[("a", Some(ROOM))]);
    assert!(walk(&mut engine, &[], &open, &[], NOW_MS).is_empty());
    let cpu = engine.curve_view_of().unwrap().host_sums[&host("b")];
    assert_eq!((cpu.now, cpu.max, cpu.max_offset_ms), (5_000, 5_000, 0));
    let memory = engine.memory_shadow_view().unwrap().hosts[&host("b")].judged;
    let memory = memory.map(|sum| (sum.now, sum.max, sum.max_offset_ms));
    assert_eq!(memory, Some((GIB + 64 * MIB, GIB + 64 * MIB, 0)));
}
