//! Which hosts the walk charges by the mean charge and which it refuses for want of swap
//! (`docs/design/memory-host-charge.md`, section 6, step D): a judged host whose agent's last
//! hello reported swap (`swap-bytes`, more than 0) and zswap on (`zswap`), or a Mac's compressor
//! and swap active (`compressor` `true`), takes the mean charge ([`super::super::memory_mean`]);
//! a judged host whose hello said neither is charged nothing, and every queued job is refused there
//! as `memory-no-swap` with the facts the hello stated. The rig is the memory charge's own
//! ([`super::tests`]): `compile` holds 10 GiB for 20 s and then 1 GiB to its 60th second in each
//! of its 24 runs, which all weigh alike, so its mean row from age 0 is 10 GiB for ten slots and
//! 1 GiB for twenty. Its runs never hold more later than at a slot's start, so its remaining row
//! from age 0, which a job on a host is charged by, is the same row.

use std::collections::BTreeMap;

use js_caps::{COMPRESSOR, FLAG_SET, SWAP_BYTES, ZSWAP};
use js_sched::RefusalKind;
use js_sizing::MEMORY_SLOTS;
use js_types::{HostId, Resources, Shape};

use super::HostCharge;
use super::tests::{
    Figures, charge, flat_of, hear, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::Engine;
use crate::engine::jobs_walker::walker;
use crate::engine::rig::{at, host, unswapped_shape};
use crate::room::Room;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
use crate::sizes::{Curves, bounds_of, day_of};

/// The farm time of the walks, in milliseconds: the memory charge's tests' time.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// The memory the room holds each open host to.
const ROOM: u64 = 20 * GIB;

/// The memory the scheduler's hosts have.
const BIG: u64 = 256 * GIB;

/// The swap the farm's nodes have: a 64 GiB file.
const SWAP: &str = "68719476736";

/// The swap facts of a hello that states none, as a `memory-no-swap` refusal says them.
const NO_FACTS: &str = "swap-bytes=none zswap=none compressor=none";

/// A refusal for want of swap as the pass counts it: how many, the latest job and the facts.
type NoSwap = (u64, String, String);

/// The swap facts a Linux host's hello states, as capability keys and values.
type Facts<'a> = &'a [(&'a str, &'a str)];

/// A host of [`BIG`] whose agent reports its memory cap ([`unswapped_shape`]) and `facts` beside
/// it: with no facts, a host that reports no swap.
fn shape_with(facts: &[(&str, &str)]) -> Shape {
    let unswapped = unswapped_shape(88_000, BIG);
    let mut caps: BTreeMap<String, String> = unswapped.capabilities().clone();
    caps.extend(
        facts
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned())),
    );
    Shape::new(Resources::new(88_000, BIG, 0, None).unwrap(), caps)
}

/// A Mac of [`BIG`]: its agent reports the compressor as `compressor` and no memory cap.
fn mac_shape(compressor: &str) -> Shape {
    let caps = BTreeMap::from([
        ("arch".to_owned(), "aarch64".to_owned()),
        (COMPRESSOR.to_owned(), compressor.to_owned()),
    ]);
    Shape::new(Resources::new(88_000, BIG, 0, None).unwrap(), caps)
}

/// The facts of a host with a 64 GiB swap file and zswap on.
fn swapped() -> [(&'static str, &'static str); 2] {
    [(SWAP_BYTES, SWAP), (ZSWAP, FLAG_SET)]
}

/// Host `on` says hello again reporting `facts` (none: no swap) beside its memory cap.
fn hello(engine: &mut Engine, on: &str, facts: &[(&str, &str)]) {
    engine.host_up(&host(on), &shape_with(facts), at(0));
}

/// A row given as runs of slots, `(slots, bytes)` each, with 0 from there to the last slot.
fn row(parts: &[(usize, u64)]) -> Vec<u64> {
    let mut slots: Vec<u64> = parts
        .iter()
        .flat_map(|&(count, bytes)| std::iter::repeat_n(bytes, count))
        .collect();
    slots.resize(MEMORY_SLOTS, 0);
    slots
}

/// What `compile` charges a job from age 0 by the mean charge: 10 GiB for ten slots, 1 GiB for
/// twenty, nothing after. A job on a host is charged its remaining row, which for `compile` from
/// age 0 is this mean row: no run holds more later than at a slot's start.
fn compile_mean() -> Vec<u64> {
    row(&[(10, 10 * GIB), (20, GIB)])
}

/// An engine in mode `curves` over hosts `a` and `b`, both named for memory, saying hello as
/// `shapes` (`a`'s, `b`'s), each running a job of `compile` that started at [`NOW_MS`] and one
/// that named 3 GiB, and each read 1 s before [`NOW_MS`] at 1 GiB in use. The charges of `a` and
/// `b` as a walk at [`NOW_MS`] that places nothing finds them.
fn charges_of(curves: Curves, shapes: [Shape; 2]) -> (Option<HostCharge>, Option<HostCharge>) {
    let (mut engine, tables) = world((curves, naming(&["a", "b"])), &["a", "b"], BIG);
    let model = queued_of(&tables, "model", "compile");
    let flat = flat_of("compile", BIG);
    for (on, shape) in ["a", "b"].into_iter().zip(shapes) {
        engine.host_up(&host(on), &shape, at(0));
        let new = format!("new-{on}");
        running(&mut engine, (on, &new), (Some(&model), flat), Some(0));
        let named = format!("named-{on}");
        running(&mut engine, (on, &named), (None, 3 * GIB), Some(0));
        hear(&mut engine, on, (1, GIB), NOW_MS - 1_000);
    }
    let open = open_of(&[("a", Some(ROOM)), ("b", Some(ROOM))]);
    assert!(walk(&mut engine, &[], &open, &[], NOW_MS).is_empty());
    (charge(&engine, "a"), charge(&engine, "b"))
}

/// [`charges_of`] for Linux hosts reporting `facts_a` and `facts_b`.
fn charges(
    curves: Curves,
    (facts_a, facts_b): (Facts<'_>, Facts<'_>),
) -> (Option<HostCharge>, Option<HostCharge>) {
    charges_of(curves, [shape_with(facts_a), shape_with(facts_b)])
}

/// `row` with `bytes` added at every slot.
fn plus(row: Vec<u64>, bytes: u64) -> Vec<u64> {
    row.into_iter().map(|slot| slot + bytes).collect()
}

/// The charge of a host whose jobs add `jobs`, read at 1 GiB with none of them seen.
fn charged(jobs: Vec<u64>) -> HostCharge {
    HostCharge {
        jobs,
        leases: 0,
        residual: GIB,
        limit: ROOM,
    }
}

/// The charge of `a` or `b` of [`charges_of`] when it takes the mean charge.
fn mean_charged() -> HostCharge {
    charged(plus(compile_mean(), 3 * GIB))
}

/// Asserts a judged host whose agent reports a 64 GiB swap file and zswap on is charged by the
/// mean charge: on `a` and on `b` alike, a `compile` job that just started adds its remaining row,
/// 10 GiB for ten slots and 1 GiB for twenty with no margin, and a job that named 3 GiB adds 3
/// GiB at every slot, each charge compared whole. Catches a host that reports both facts charged by
/// anything but the mean row, or kept out of the walk's charges.
#[test]
fn a_judged_host_reporting_swap_and_zswap_takes_the_mean_charge() {
    let (a, b) = charges(Curves::On, (&swapped(), &swapped()));
    assert_eq!(a, Some(mean_charged()));
    assert_eq!(b, Some(mean_charged()));
}

/// The jobs of `queued` a walk over host `a` alone, saying hello as `shape` and read 9 GiB in
/// use, places under `curves`, the `memory-curve` refusal of `a` and its refusal for want of swap.
fn placed_as(
    curves: Curves,
    shape: &Shape,
    queued: &[&str],
) -> (Vec<String>, Option<Figures>, Option<NoSwap>) {
    let (mut engine, tables) = world((curves, naming(&["a"])), &["a"], BIG);
    engine.host_up(&host("a"), shape, at(0));
    let queued: Vec<_> = queued
        .iter()
        .map(|id| queued_of(&tables, id, "compile"))
        .collect();
    hear(&mut engine, "a", (1, 9 * GIB), NOW_MS - 1_000);
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(&mut engine, &queued, &open, &[], NOW_MS);
    let refused = engine.take_refused();
    let curve = refused
        .latest(&host("a"), RefusalKind::MemoryCurve)
        .map(|(job, figures)| (job.to_string(), figures.counted, figures.new, figures.limit));
    let no_swap = refused
        .no_swap(&host("a"))
        .map(|(count, job, facts)| (*count, job.to_string(), facts.clone()));
    (placed_on(&decided), curve, no_swap)
}

/// [`placed_as`] for a Linux host reporting `facts`.
fn placed(
    facts: &[(&str, &str)],
    queued: &[&str],
) -> (Vec<String>, Option<Figures>, Option<NoSwap>) {
    placed_as(Curves::On, &shape_with(facts), queued)
}

/// Asserts a judged host that reports no swap is refused for memory and charged nothing: `b`,
/// named for memory and capped, whose hello states neither swap nor zswap, has no charge in the
/// walk (`a`, reporting both, keeps its mean charge), and a walk of a queued job over a host like
/// it places nothing, books no `memory-curve` refusal, and counts 1 refusal for want of swap, of
/// job `c-1`, with the facts text `swap-bytes=none zswap=none compressor=none`. This replaces the earlier test that pinned today's charge for such a host,
/// `a_judged_host_that_reports_no_swap_is_charged_by_today_s_terms`, which asserted the charge
/// with the margin (`x1.2 + 128 MiB`) that is now deleted. Catches a host that reports no swap
/// charged by any terms, or its jobs placed on it.
#[test]
fn a_judged_host_that_reports_no_swap_is_refused_for_memory_not_charged() {
    let (a, b) = charges(Curves::On, (&swapped(), &[]));
    assert_eq!(a, Some(mean_charged()));
    assert_eq!(b, None);
    let (on_a, curve, refused) = placed(&[], &["c-1"]);
    assert!(on_a.is_empty(), "{on_a:?}");
    assert_eq!(curve, None);
    assert_eq!(refused, Some((1, "c-1".to_owned(), NO_FACTS.to_owned())));
}

/// Asserts a host is charged only when it reports both facts, swap of more than 0 bytes and
/// zswap on, and refused for want of swap on any half, with the facts it stated said exactly:
/// swap alone, zswap alone, no swap with zswap on, swap with zswap reported as `false`, and a swap
/// size that is no number each leave `a` with no charge, every queued job refused there as
/// `memory-no-swap` with those facts and none placed. Under `shadow`, which judges no host's
/// memory, the same hellos refuse nothing. Catches a switch on half the facts, a host with no
/// swap to take what the jobs hold beyond their charge that is charged, wrong facts text, and a
/// refusal under `shadow`.
#[test]
fn a_judged_host_with_half_the_swap_facts_is_refused_with_the_facts_it_stated() {
    let cases: [(&[(&str, &str)], &str); 5] = [
        (
            &[(SWAP_BYTES, SWAP)],
            "swap-bytes=68719476736 zswap=none compressor=none",
        ),
        (
            &[(ZSWAP, FLAG_SET)],
            "swap-bytes=none zswap=true compressor=none",
        ),
        (
            &[(SWAP_BYTES, "0"), (ZSWAP, FLAG_SET)],
            "swap-bytes=0 zswap=true compressor=none",
        ),
        (
            &[(SWAP_BYTES, SWAP), (ZSWAP, "false")],
            "swap-bytes=68719476736 zswap=false compressor=none",
        ),
        (
            &[(SWAP_BYTES, "lots"), (ZSWAP, FLAG_SET)],
            "swap-bytes=lots zswap=true compressor=none",
        ),
    ];
    for (facts, text) in cases {
        let (a, _) = charges(Curves::On, (facts, &swapped()));
        assert_eq!(a, None, "{facts:?}");
        let (on_a, curve, refused) = placed(facts, &["c-1"]);
        assert!(on_a.is_empty(), "{facts:?}: {on_a:?}");
        assert_eq!(curve, None, "{facts:?}");
        assert_eq!(refused, Some((1, "c-1".to_owned(), text.to_owned())));
        let under = placed_as(Curves::Shadow, &shape_with(facts), &["c-1"]);
        assert_eq!(under.2, None, "{facts:?}");
    }
    let (a, b) = charges(Curves::Shadow, (&[], &[]));
    assert_eq!(a, Some(mean_charged()));
    assert_eq!(b, Some(mean_charged()));
}

/// Asserts how one node is taken back: `a` reports both facts and a walk charges it the mean
/// row; its agent says hello again with neither (its swap turned off, or the release before) and
/// the next walk gives it no charge and refuses a queued job there as `memory-no-swap` with
/// `swap-bytes=none zswap=none compressor=none`; it reports both again and the walk after charges
/// the mean row again. Catches a host held to the charge, or the refusal, of an earlier hello.
#[test]
fn a_host_that_stops_reporting_swap_is_refused_from_the_next_walk_and_charged_the_mean_again() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let model = queued_of(&tables, "model", "compile");
    let flat = flat_of("compile", BIG);
    running(&mut engine, ("a", "new"), (Some(&model), flat), Some(0));
    let open = open_of(&[("a", Some(ROOM))]);
    let jobs_after = |engine: &mut Engine, facts: &[(&str, &str)]| {
        hello(engine, "a", facts);
        hear(engine, "a", (1, GIB), NOW_MS - 1_000);
        assert!(walk(engine, &[], &open, &[], NOW_MS).is_empty());
        charge(engine, "a").map(|charge| charge.jobs)
    };
    assert_eq!(jobs_after(&mut engine, &swapped()), Some(compile_mean()));
    assert_eq!(jobs_after(&mut engine, &[]), None);
    let queued = [queued_of(&tables, "c-1", "compile")];
    assert!(walk(&mut engine, &queued, &open, &[], NOW_MS).is_empty());
    let refused = engine.take_refused();
    let tally = refused.no_swap(&host("a"));
    let tally = tally.map(|(count, job, facts)| (*count, job.to_string(), facts.clone()));
    assert_eq!(tally, Some((1, "c-1".to_owned(), NO_FACTS.to_owned())));
    assert_eq!(jobs_after(&mut engine, &swapped()), Some(compile_mean()));
}

/// Asserts a queued job is tested by its mean row on a host that takes the mean charge, and the
/// walk counts what it placed there by its remaining row from age 0 (for `compile` the same
/// figures as its mean row): `a`, held to 20 GiB and read at 9 GiB, takes
/// `c-1` (9 GiB and its 10 GiB peak is 19 GiB) and refuses `c-2` at slot 0 as `memory-curve`,
/// counting 19 GiB and adding 10 GiB, with no refusal for want of swap. Catches a queued job
/// tested by a row with a margin or a cap, and a placement added to the host's charge by any row
/// but its remaining row.
#[test]
fn a_queued_job_is_tested_by_its_mean_row_and_counted_by_its_remaining_row() {
    let (on_mean, refused, no_swap) = placed(&swapped(), &["c-1", "c-2"]);
    assert_eq!(on_mean, ["c-1@a"]);
    let figures = ("c-2".to_owned(), 19 * GIB, 10 * GIB, ROOM);
    assert_eq!(refused, Some(figures));
    assert_eq!(no_swap, None);
}

/// Asserts a host that takes the mean charge has no class live floor: `long` holds 1 GiB for
/// 320 s (8 s a point) in each of its 24 runs; a job of it 10 s old runs on `a` and one 200 s old
/// runs on `b` and reports holding 50 GiB. Both report swap and zswap. On `a` the young job is
/// charged at most its class's 1 GiB at every slot, and 1 GiB at slot 0, though its older
/// class-mate holds 50 GiB. Catches a class floor kept on a host that takes the mean charge.
#[test]
fn a_host_that_takes_the_mean_charge_charges_no_class_floor() {
    let names = ["a", "b"];
    let (mut engine, tables) = world((Curves::On, naming(&names)), &names, BIG);
    for n in 0..24 {
        let id = format!("long-{n:02}");
        let job = memory_run_at(&tables, (&id, "long"), (8, &[1_024; 40]));
        assert!(engine.sizes().observe(&job, run_booking()), "{id}");
    }
    hello(&mut engine, "a", &swapped());
    hello(&mut engine, "b", &swapped());
    let model = queued_of(&tables, "model", "long");
    let flat = flat_of("compile", BIG);
    running(
        &mut engine,
        ("a", "young-a"),
        (Some(&model), flat),
        Some(10_000),
    );
    running(
        &mut engine,
        ("b", "old"),
        (Some(&model), flat),
        Some(200_000),
    );
    let held = BTreeMap::from([("old".to_owned(), 50 * GIB)]);
    engine.jobs_memory_heard(&host("b"), &held, at(NOW_MS - 1_000));
    for on in names {
        hear(&mut engine, on, (1, GIB), NOW_MS - 1_000);
    }
    let open = open_of(&[("a", Some(ROOM)), ("b", Some(BIG))]);
    assert!(walk(&mut engine, &[], &open, &[], NOW_MS).is_empty());
    let on_a = charge(&engine, "a").unwrap().jobs;
    assert_eq!(on_a[0], GIB);
    assert!(on_a.iter().all(|slot| *slot <= GIB), "{on_a:?}");
}

/// What a queued job of `compile` holds when it waits for hosts `a` and `b`, both named for
/// memory and held to 20 GiB, `a` and `b` saying hello as `shapes` and read at `used` GiB: the
/// starts of its memory there, in slots from now, and the host and start it holds
/// ([`Engine::reservation`]), as the walk's backfill asks at [`NOW_MS`] of the job in the form the
/// walk offers it.
fn reserved(shapes: [Shape; 2], used: [u64; 2]) -> ([Option<usize>; 2], BTreeMap<HostId, usize>) {
    let (mut engine, tables) = world((Curves::On, naming(&["a", "b"])), &["a", "b"], BIG);
    let job = queued_of(&tables, "c-1", "compile");
    for ((on, shape), used) in ["a", "b"].into_iter().zip(shapes).zip(used) {
        engine.host_up(&host(on), &shape, at(0));
        hear(&mut engine, on, (1, used * GIB), NOW_MS - 1_000);
    }
    let open = open_of(&[("a", Some(ROOM)), ("b", Some(ROOM))]);
    engine.set_room(Room::of(&open, &[]));
    let (a, b) = (host("a"), host("b"));
    let hosts = [&a, &b];
    let now = at(NOW_MS);
    engine.begin_curve_walk(hosts.into_iter(), std::slice::from_ref(&job), now);
    let bounds = bounds_of(engine.capacities());
    engine.sizes().set_bounds(bounds);
    let sized = engine.sizes().sized(&job, day_of(now));
    let offered = walker(&sized, now).expect("a job of compile is offered");
    let walker = engine.shaped(offered, &job, now);
    let memory = engine.memory_booking(&walker, &hosts, now);
    let starts = [
        engine.memory_start(&a, &memory),
        engine.memory_start(&b, &memory),
    ];
    let held = engine.reservation(&walker, (hosts.into_iter(), false), now);
    let held = held
        .into_iter()
        .map(|(on, start_ms)| (on, usize::try_from(start_ms / 2_000).unwrap_or(usize::MAX)))
        .collect();
    (starts, held)
}

/// Asserts a job that waits holds a host that takes the mean charge, and has no start on a host
/// that reports no swap: `compile` adds 10 GiB at its peak by its mean row. With both hosts
/// reporting swap and zswap, `a` read at 12 GiB never fits it (12 GiB and 10 GiB is over 20 GiB)
/// and `b` read at 9 GiB fits it from slot 0, so it holds `b` from slot 0. With `b` reporting no
/// swap and both read at 9 GiB, `b` has no start and `a` fits from slot 0, so it holds `a` from
/// slot 0; with neither reporting swap, neither host has a start. Catches a memory start given on
/// a host that is refused for want of swap, and a reservation that holds it.
#[test]
fn a_waiting_job_holds_the_swap_backed_host_it_fits_and_no_host_without_swap_has_a_start() {
    let swap = || shape_with(&swapped());
    let (starts, held) = reserved([swap(), swap()], [12, 9]);
    assert_eq!(starts, [None, Some(0)]);
    assert_eq!(held, BTreeMap::from([(host("b"), 0)]));
    let (starts, held) = reserved([swap(), shape_with(&[])], [9, 9]);
    assert_eq!(starts, [Some(0), None]);
    assert_eq!(held, BTreeMap::from([(host("a"), 0)]));
    let (starts, _) = reserved([shape_with(&[]), shape_with(&[])], [9, 9]);
    assert_eq!(starts, [None, None]);
}

/// Asserts a Mac is judged by its compressor and charged like a swap-backed Linux host: `a`
/// reports `compressor` `true` and no memory cap, `b` reports swap and zswap, and both are charged
/// the same mean charge (the `compile` job's mean row and 3 GiB at every slot). A Mac that
/// reports `compressor` `false` has no charge, and a queued job is refused there as
/// `memory-no-swap` with `swap-bytes=none zswap=none compressor=false`. Catches a Mac not judged
/// without a memory cap, a compressor on charged differently, and one off that is charged.
#[test]
fn a_mac_reporting_the_compressor_takes_the_mean_charge_and_one_reporting_it_off_is_refused() {
    let (a, b) = charges_of(Curves::On, [mac_shape("true"), shape_with(&swapped())]);
    assert_eq!(a, Some(mean_charged()));
    assert_eq!(b, Some(mean_charged()));
    let (a, b) = charges_of(Curves::On, [mac_shape("false"), shape_with(&swapped())]);
    assert_eq!(a, None);
    assert_eq!(b, Some(mean_charged()));
    let (on_a, curve, refused) = placed_as(Curves::On, &mac_shape("false"), &["c-1"]);
    assert!(on_a.is_empty(), "{on_a:?}");
    assert_eq!(curve, None);
    let facts = "swap-bytes=none zswap=none compressor=false";
    assert_eq!(refused, Some((1, "c-1".to_owned(), facts.to_owned())));
    let (on_a, _, refused) = placed_as(Curves::On, &mac_shape("true"), &["c-1"]);
    assert_eq!(on_a, ["c-1@a"]);
    assert_eq!(refused, None);
}

/// The memory a host of [`farm_class`] is held to: 80 GiB.
const HELD_TO: u64 = 80 * GIB;

/// A host `a` named for memory and held to [`HELD_TO`], reporting swap and zswap, that runs
/// eleven jobs of `exec`: `big`, 200 s old and reporting 22 GiB, and `exec-00` to `exec-09`, 10 s
/// old and reporting 5 GiB each; read at 73 GiB in use (the jobs' 72 GiB and 1 GiB beside them).
/// `exec` was taught 24 runs of 320 s: four holding 22 GiB throughout and 20 holding 1.5 GiB, so
/// its runs' 90th percentile is 22 GiB and their mean under 5 GiB; `tiny`, 24 runs holding
/// 200 MiB. The charge of `a`'s jobs at each slot as a walk at [`NOW_MS`] that places nothing
/// finds it, and the jobs a walk then places of one queued job of `tiny`.
fn farm_class() -> (Vec<u64>, Vec<String>) {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    for n in 0..24 {
        let (id, mib) = (
            format!("exec-run-{n:02}"),
            if n < 4 { 22_528 } else { 1_536 },
        );
        let job = memory_run_at(&tables, (&id, "exec"), (8, &[mib; 40]));
        assert!(engine.sizes().observe(&job, run_booking()), "{id}");
        let id = format!("tiny-run-{n:02}");
        let job = memory_run_at(&tables, (&id, "tiny"), (8, &[200; 40]));
        assert!(engine.sizes().observe(&job, run_booking()), "{id}");
    }
    hello(&mut engine, "a", &swapped());
    let model = queued_of(&tables, "model", "exec");
    let flat = flat_of("compile", BIG);
    running(
        &mut engine,
        ("a", "big"),
        (Some(&model), flat),
        Some(200_000),
    );
    let mut held = BTreeMap::from([("big".to_owned(), 22 * GIB)]);
    for n in 0..10 {
        let id = format!("exec-{n:02}");
        running(&mut engine, ("a", &id), (Some(&model), flat), Some(10_000));
        held.insert(id, 5 * GIB);
    }
    engine.jobs_memory_heard(&host("a"), &held, at(NOW_MS - 1_000));
    hear(&mut engine, "a", (1, 73 * GIB), NOW_MS - 1_000);
    let open = open_of(&[("a", Some(HELD_TO))]);
    assert!(walk(&mut engine, &[], &open, &[], NOW_MS).is_empty());
    let jobs = charge(&engine, "a").expect("a is judged").jobs;
    let queued = [queued_of(&tables, "t-1", "tiny")];
    (
        jobs,
        placed_on(&walk(&mut engine, &queued, &open, &[], NOW_MS)),
    )
}

/// Asserts that on a host that takes the mean charge, a job that reports what it holds is charged
/// that report while its class's runs last, never its class's live floor or the 90th percentile
/// of its class's runs: `exec`'s ten young jobs reporting 5 GiB and `big` reporting 22 GiB are
/// charged 72 GiB together at slot 0 and at no slot more, though `big`, in its tail at 22 GiB, is
/// the class's live floor for the young jobs' tails, and the class's 90th percentile is 22 GiB.
/// So a queued job of `tiny` (200 MiB by its mean row) is placed, as the reading (73 GiB of 80)
/// and the mean allow. Catches the class floor or the curve's 90th percentile setting a reported
/// job's charge.
#[test]
fn on_a_host_with_swap_a_reported_job_is_charged_its_report_not_the_class_floor_or_curve() {
    let (jobs, placed) = farm_class();
    assert_eq!(jobs[0], 72 * GIB);
    assert_eq!(jobs.iter().max(), Some(&(72 * GIB)), "{jobs:?}");
    assert_eq!(placed, ["t-1@a"]);
}
