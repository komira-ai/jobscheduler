//! A host whose jobs' slice sits near its cap with its swap full, under `--placement-curves on` on
//! a host judged by the memory sum (`memory_room`, `docs/design/memory-host-charge.md`): its
//! reading, the non-file memory and the swap in use together, is past the memory it can book, so
//! the walk sees no room there, whether the reading came with the last heartbeat or a while ago.
//! The last reading of a host the walk judges stands until a newer one comes: a late heartbeat, a
//! heartbeat with no reading and a walk that did not hold the host leave it standing, and none of
//! them reads as room.
//!
//! The figures are the farm's (MEASURED: an all-in-one Linux node of 251 GiB, read on the node
//! while the package still capped its jobs' slice at `MemoryMax=85%`, 219,119 MiB): the slice
//! held 213 GiB, and 63 of the node's 64 GiB of swap were in use. The 219,119 MiB the rig's host
//! offers is that measured cap kept as a test figure; the package sets no such cap now. The rig is `memory_room_tests`'s: one job of `compile` 30 s
//! old runs on host `a` (1 GiB for its next 30 s), and each queued job of `compile` is tested by
//! its curve, 10 GiB for its first 20 s, and books 12.25 GiB flat, so the flat
//! sum of the host's bookings alone leaves room for a dozen of them. When the first of them is
//! refused, the jobs behind it, of the same size, are not offered the host.
//!
//! A reading no job ran in is the host's own use and no job's, and never raises the sum
//! (`docs/design/memory-host-charge.md`), so each host the readings here must count in full also
//! holds a `keeper`, a job of no memory, no class and an age well before the first reading: it
//! had started by every reading, so the readings count in full and the figures are as they would
//! be with the farm's real jobs beside.

use js_jobs::{Booked, JobId};
use js_types::sched::usage::NodeLoad;

use super::tests::{
    Figures, charge, flat_of, memory_refusal, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::Engine;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::queued_of;

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the room holds host `a` to: the jobs' slice's cap.
const ROOM: u64 = 219_119 * MIB;

/// The memory host `a` has.
const HOST: u64 = 251 * GIB;

/// The non-file memory the full host shows: what its jobs' slice held.
const SLICE: u64 = 213 * GIB;

/// The swap the full host has in use, of 64 GiB.
const SWAPPED: u64 = 63 * GIB;

/// How many jobs of `compile` the walks offer.
const QUEUED: usize = 20;

/// Host `on` heard at `at_ms` with reading `seq`, which shows `used` bytes of non-file memory and
/// `swapped` bytes of swap in use.
fn hear(engine: &mut Engine, on: &str, (seq, used, swapped): (u64, u64, u64), at_ms: u64) {
    let load = NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: used,
        host_swap_used_bytes: swapped,
        ..NodeLoad::default()
    };
    engine.heard(&host(on), Some(&load), at(at_ms));
}

/// How old the `keeper` is at [`NOW_MS`]: it started at 1 000 s, before the earliest reading here
/// (the hour-old one, at 1 400 s).
const KEEPER_AGE_MS: u64 = 4_000_000;

/// A job `keeper-<on>` on `on` that books and holds no memory and has no class, started before
/// every reading here, so a reading of `on` has a job in it and counts in full. It adds nothing to
/// the sum: the figures are those of the host with its readings alone.
fn keep(engine: &mut Engine, on: &str) {
    let name = format!("keeper-{on}");
    running(engine, (on, &name), (None, 0), Some(KEEPER_AGE_MS));
}

/// Hosts `a` and `b`, named for memory, with one job of `compile` 30 s old running on `a`, and
/// the `keeper` on `a`: the engine, its tables and what the job books.
fn scene() -> (Engine, Tables, Booked) {
    let (mut engine, tables) = world((Curves::On, naming(&["a", "b"])), &["a", "b"], HOST);
    let flat = flat_of("compile", HOST);
    let model = queued_of(&tables, "model", "compile");
    let held = (Some(&model), flat);
    let booked = running(&mut engine, ("a", "run-1"), held, Some(30_000));
    keep(&mut engine, "a");
    (engine, tables, booked)
}

/// Walks [`QUEUED`] jobs of `compile`, `<prefix>-<n>`, over host `a` at [`NOW_MS`]: where they
/// were placed, and the `memory-curve` refusal the walk booked last for `a`, if any.
fn offer(
    (engine, tables, booked): &mut (Engine, Tables, Booked),
    prefix: &str,
) -> (Vec<String>, Option<Figures>) {
    let id = |n: usize| format!("{prefix}-{n:02}");
    let queued: Vec<_> = (1..=QUEUED)
        .map(|n| queued_of(tables, &id(n), "compile"))
        .collect();
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(engine, &queued, &open, &[("a", *booked)], NOW_MS);
    (placed_on(&decided), memory_refusal(engine, "a"))
}

/// What the walk of [`offer`] says of the full host: no job placed, and the first, `<prefix>-01`,
/// refused as `memory-curve` at offset 0 with `counted` bytes counted, the job's 10 GiB new and the
/// slice's cap the limit.
fn refused(prefix: &str, counted: u64) -> (Vec<String>, Option<Figures>) {
    let job = format!("{prefix}-01");
    (Vec::new(), Some((job, counted, 10 * GIB, ROOM)))
}

/// [`refused`] with the host's whole reading counted, 276 GiB: the running job's 1 GiB charge and
/// the 275 GiB the reading shows beyond it (the reading saw the job, so it is netted by its 1 GiB).
fn refused_full(prefix: &str) -> (Vec<String>, Option<Figures>) {
    refused(prefix, SLICE + SWAPPED)
}

/// Asserts the farm's case with a heartbeat on time: host `a` heard 1 s before the walk with its
/// slice at 213 GiB and 63 GiB of swap in use takes none of 20 jobs, the first refused as
/// `memory-curve` with 276 GiB counted, and the host term of its sum is the reading less the
/// running job's 1 GiB, the swap in it. Catches a host whose reading is past its limit seen to have
/// room, and a host term that leaves the swap in use out.
#[test]
fn a_host_near_its_limit_with_its_swap_full_takes_no_job() {
    let mut full = scene();
    hear(&mut full.0, "a", (1, SLICE, SWAPPED), NOW_MS - 1_000);
    assert_eq!(offer(&mut full, "c"), refused_full("c"));
    let host_term = charge(&full.0, "a").map(|held| held.correction_at(0));
    assert_eq!(host_term, i64::try_from(SLICE + SWAPPED - GIB).ok());
}

/// Asserts the farm's case with a late heartbeat: host `a`, whose last reading (its slice at 213
/// GiB, 63 GiB of swap in use) came 20 s before the walk, past the 15 s a reading was fresh for,
/// still takes none of 20 jobs, the first refused as `memory-curve` with the same 276 GiB counted;
/// so does it when two heartbeats since brought no reading, and when the reading came an hour
/// before the walk, with 277 GiB counted (the running job started after that reading, so it is
/// charged its 1 GiB on top of it, not netted from it). Catches a host whose agent is late (a
/// thrashing host's agent samples and sends slowly) put back on the flat sum of its bookings
/// (12.25 GiB each, which leaves room for a dozen jobs on 219,119 MiB), and a heartbeat with no
/// reading taken as an empty host.
#[test]
fn a_late_heartbeat_leaves_the_full_reading_standing() {
    let full = SLICE + SWAPPED;
    for (heard_ms, counted) in [(NOW_MS - 20_000, full), (NOW_MS - 3_600_000, full + GIB)] {
        let mut late = scene();
        hear(&mut late.0, "a", (1, SLICE, SWAPPED), heard_ms);
        assert_eq!(offer(&mut late, "c"), refused("c", counted), "{heard_ms}");
    }
    let mut unread = scene();
    hear(&mut unread.0, "a", (1, SLICE, SWAPPED), NOW_MS - 20_000);
    unread.0.heard(&host("a"), None, at(NOW_MS - 10_000));
    unread.0.heard(&host("a"), None, at(NOW_MS - 1_000));
    assert_eq!(offer(&mut unread, "c"), refused_full("c"));
}

/// Asserts that the reading which stood gives way to a newer one, and only to one: host `a`, read
/// full 20 s before the walk, then read 18 s before it with 3 GiB of non-file memory and no swap
/// (itself late), takes the first job of 20 and is charged by the newer reading (host term 2 GiB:
/// 3 GiB less the running job's 1 GiB). Catches a standing reading that outlives a newer one, and
/// a newer reading that is not taken because it is itself late.
#[test]
fn a_newer_reading_replaces_the_one_that_stood() {
    let mut drained = scene();
    hear(&mut drained.0, "a", (1, SLICE, SWAPPED), NOW_MS - 20_000);
    hear(&mut drained.0, "a", (2, 3 * GIB, 0), NOW_MS - 18_000);
    let (placed, _) = offer(&mut drained, "c");
    assert_eq!(placed.first().map(String::as_str), Some("c-01@a"));
    let charged = charge(&drained.0, "a").map(|held| held.correction_at(0));
    assert_eq!(charged, i64::try_from(2 * GIB).ok());
}

/// Asserts that a walk which did not hold host `a` does not forget its reading: read full 1 s
/// before the first walk, `a` is refused there; a walk that offers `b` alone comes between, and
/// the third walk, with no heartbeat since, still refuses `a` the first job with the same 276 GiB
/// counted. Catches the reading of a host dropped when one walk did not offer it, which puts the
/// host back on the flat sum of its bookings until its next reading.
#[test]
fn a_walk_without_the_host_keeps_its_reading() {
    let mut full = scene();
    hear(&mut full.0, "a", (1, SLICE, SWAPPED), NOW_MS - 1_000);
    assert_eq!(offer(&mut full, "c"), refused_full("c"));
    let (engine, tables, _) = &mut full;
    let elsewhere = [queued_of(tables, "b-1", "short")];
    let only_b = open_of(&[("b", Some(ROOM))]);
    let placed = walk(engine, &elsewhere, &only_b, &[], NOW_MS);
    assert_eq!(placed_on(&placed), ["b-1@b"]);
    assert_eq!(offer(&mut full, "d"), refused_full("d"));
}

/// Asserts that a host the engine forgets leaves its reading behind: host `b`, with no job, read
/// full (its slice at 213 GiB, 63 GiB of swap in use) 1 s before the walk, is refused the first
/// job as `memory-curve` with 276 GiB counted; gone and taken up again with no reading since, it
/// is never read, so it keeps the flat test and is placed the job (its flat sum is empty). The host
/// holds a `keeper` while it is read, so the reading counts in full (a reading no job ran in never
/// raises the sum); in the second half the keeper is let go before the host is, as a host the
/// engine still holds a job on is not forgotten. Catches a reading of a host before it went away
/// charged to the host that comes back under its name.
#[test]
fn a_host_the_engine_forgets_leaves_its_reading_behind() {
    let walk_b = |engine: &mut Engine, tables: &Tables| {
        let queued = [queued_of(tables, "c-01", "compile")];
        let open = open_of(&[("b", Some(ROOM))]);
        let placed = walk(engine, &queued, &open, &[], NOW_MS);
        (placed_on(&placed), memory_refusal(engine, "b"))
    };
    let (mut engine, tables, _) = scene();
    keep(&mut engine, "b");
    hear(&mut engine, "b", (1, SLICE, SWAPPED), NOW_MS - 1_000);
    let full = Some(("c-01".to_owned(), SLICE + SWAPPED, 10 * GIB, ROOM));
    assert_eq!(walk_b(&mut engine, &tables), (Vec::new(), full));

    let (mut engine, tables, _) = scene();
    keep(&mut engine, "b");
    hear(&mut engine, "b", (1, SLICE, SWAPPED), NOW_MS - 1_000);
    let keeper = JobId::parse("keeper-b").unwrap();
    engine.job_failed(&keeper);
    engine.book.live.remove(&keeper);
    engine.host_gone(&host("b"));
    engine.host_up(&host("b"), &capped_shape(88_000, HOST), at(NOW_MS - 500));
    let placed = (vec!["c-01@b".to_owned()], None);
    assert_eq!(walk_b(&mut engine, &tables), placed);
}
