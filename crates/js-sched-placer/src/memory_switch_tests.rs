//! Which charge a host whose memory the walk judges slot by slot is charged by
//! (`docs/design/memory-host-charge.md`, section 6, step C): a host whose agent's last hello
//! reported swap (`swap-bytes`, more than 0) and zswap on (`zswap`) takes the mean charge
//! ([`super::super::memory_mean`]); every other host keeps today's charge ([`super`]). The rig is
//! the memory charge's own ([`super::tests`]): `compile` holds 10 GiB for 20 s and then 1 GiB to
//! its 60th second in each of its 24 runs, which all weigh alike, so its mean row from age 0 is
//! 10 GiB for ten slots and 1 GiB for twenty, and today's charge is each of those with the margin
//! (`x1.2 + 128 MiB`).

use std::collections::BTreeMap;

use js_caps::{FLAG_SET, SWAP_BYTES, ZSWAP};
use js_sizing::MEMORY_SLOTS;
use js_types::{HostId, Resources, Shape};

use super::HostCharge;
use super::tests::{
    Figures, charge, flat_of, hear, low, memory_refusal, naming, open_of, peak, placed_on, running,
    walk, world,
};
use crate::engine::Engine;
use crate::engine::jobs_walker::walker;
use crate::engine::rig::{at, capped_shape, host};
use crate::room::Room;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
use crate::sizes::{Curves, bounds_of, day_of};

/// The farm time of the walks, in milliseconds: the memory charge's tests' time.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the room holds each open host to.
const ROOM: u64 = 20 * GIB;

/// The memory the scheduler's hosts have.
const BIG: u64 = 256 * GIB;

/// The swap the farm's nodes have: a 64 GiB file.
const SWAP: &str = "68719476736";

/// A host of [`BIG`] whose agent reports it as its jobs' cap, and `facts` beside it.
fn shape_with(facts: &[(&str, &str)]) -> Shape {
    let capped = capped_shape(88_000, BIG);
    let mut caps: BTreeMap<String, String> = capped.capabilities().clone();
    caps.extend(
        facts
            .iter()
            .map(|(k, v)| ((*k).to_owned(), (*v).to_owned())),
    );
    Shape::new(Resources::new(88_000, BIG, 0, None).unwrap(), caps)
}

/// The facts of a host with a 64 GiB swap file and zswap on.
fn swapped() -> [(&'static str, &'static str); 2] {
    [(SWAP_BYTES, SWAP), (ZSWAP, FLAG_SET)]
}

/// Host `on` says hello again reporting `facts`.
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
/// twenty, nothing after.
fn compile_mean() -> Vec<u64> {
    row(&[(10, 10 * GIB), (20, GIB)])
}

/// What `compile` charges a job from age 0 by today's charge: each of those with the margin.
fn compile_today() -> Vec<u64> {
    row(&[(10, peak()), (20, low())])
}

/// An engine in mode `curves` over hosts `a` and `b`, both named for memory, `a` saying hello
/// with `facts`, each running a job of `compile` that started at [`NOW_MS`] and one that named
/// 3 GiB, and each read 1 s before [`NOW_MS`] at 1 GiB in use. The charges of `a` and `b` as a
/// walk at [`NOW_MS`] that places nothing finds them.
fn charges(curves: Curves, facts: &[(&str, &str)]) -> (Option<HostCharge>, Option<HostCharge>) {
    let (mut engine, tables) = world((curves, naming(&["a", "b"])), &["a", "b"], BIG);
    hello(&mut engine, "a", facts);
    let model = queued_of(&tables, "model", "compile");
    let flat = flat_of("compile", BIG);
    for on in ["a", "b"] {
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

/// Asserts a judged host whose agent reports a 64 GiB swap file and zswap on is charged by the
/// mean charge: on `a`, a `compile` job that just started adds its mean row, 10 GiB for ten slots
/// and 1 GiB for twenty with no margin, and a job that named 3 GiB adds 3 GiB at every slot; on
/// `b`, whose agent reports neither (as an agent of an earlier release does), the same jobs add
/// today's charge, the `compile` job its rows with the margin. Each charge is compared whole.
/// Catches the switch not made on a host that reports both, and one made on a host that reports
/// neither.
#[test]
fn a_host_reporting_swap_and_zswap_takes_the_mean_charge_and_one_reporting_neither_today_s() {
    let (a, b) = charges(Curves::On, &swapped());
    assert_eq!(a, Some(charged(plus(compile_mean(), 3 * GIB))));
    assert_eq!(b, Some(charged(plus(compile_today(), 3 * GIB))));
}

/// Asserts what a judged host whose agent reports no swap is charged: `b`, named for memory and
/// capped, whose hello states neither swap nor zswap, is charged today's charge, the `compile`
/// job its rows with the margin (`x1.2 + 128 MiB`) and the job that named 3 GiB 3 GiB at every
/// slot, the whole charge compared. The charge with margins this pins is the one to be deleted, so
/// that such a host is refused for memory instead.
#[test]
fn a_judged_host_that_reports_no_swap_is_charged_by_today_s_terms() {
    let (_, b) = charges(Curves::On, &swapped());
    assert_eq!(b, Some(charged(plus(compile_today(), 3 * GIB))));
}

/// Asserts a host takes the mean charge only when it reports both facts, with swap of more than
/// 0 bytes and zswap on, and only where the walk judges its memory: swap alone, zswap alone, no
/// swap with zswap on, swap with zswap reported as anything but on, a swap size that is no
/// number, and both facts under `shadow` (which judges no host's memory) each leave `a` at
/// today's charge, as `b`. Catches a switch on half the facts, on a host with no swap to take
/// what the jobs hold beyond their charge, and one under `shadow`.
#[test]
fn a_host_takes_the_mean_charge_only_when_it_reports_swap_and_zswap_on_and_is_judged() {
    let today = charged(plus(compile_today(), 3 * GIB));
    let cases: [(Curves, &[(&str, &str)]); 6] = [
        (Curves::On, &[(SWAP_BYTES, SWAP)]),
        (Curves::On, &[(ZSWAP, FLAG_SET)]),
        (Curves::On, &[(SWAP_BYTES, "0"), (ZSWAP, FLAG_SET)]),
        (Curves::On, &[(SWAP_BYTES, SWAP), (ZSWAP, "false")]),
        (Curves::On, &[(SWAP_BYTES, "lots"), (ZSWAP, FLAG_SET)]),
        (Curves::Shadow, &swapped()),
    ];
    for (curves, facts) in cases {
        let (a, b) = charges(curves, facts);
        assert_eq!(a.as_ref(), Some(&today), "{facts:?}");
        assert_eq!(b.as_ref(), Some(&today), "{facts:?}");
    }
}

/// Asserts how one node is taken back: `a` reports both facts and a walk charges it the mean
/// row; its agent says hello again with neither (its swap turned off, or the release before) and
/// the next walk charges it today's charge; it reports both again and the walk after charges the
/// mean row again. Catches a host held to the charge of an earlier hello.
#[test]
fn a_host_that_stops_reporting_swap_is_charged_today_s_charge_from_the_next_walk() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let model = queued_of(&tables, "model", "compile");
    let flat = flat_of("compile", BIG);
    running(&mut engine, ("a", "new"), (Some(&model), flat), Some(0));
    let open = open_of(&[("a", Some(ROOM))]);
    let jobs_after = |engine: &mut Engine, facts: &[(&str, &str)]| {
        hello(engine, "a", facts);
        hear(engine, "a", (1, GIB), NOW_MS - 1_000);
        assert!(walk(engine, &[], &open, &[], NOW_MS).is_empty());
        charge(engine, "a").unwrap().jobs
    };
    assert_eq!(jobs_after(&mut engine, &swapped()), compile_mean());
    assert_eq!(jobs_after(&mut engine, &[]), compile_today());
    assert_eq!(jobs_after(&mut engine, &swapped()), compile_mean());
}

/// The jobs of `queued` a walk over host `on` alone places, with `on` read 9 GiB in use and
/// reporting `facts`, and the `memory-curve` refusal of `on`.
fn placed(facts: &[(&str, &str)], queued: &[&str]) -> (Vec<String>, Option<Figures>) {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    hello(&mut engine, "a", facts);
    let queued: Vec<_> = queued
        .iter()
        .map(|id| queued_of(&tables, id, "compile"))
        .collect();
    hear(&mut engine, "a", (1, 9 * GIB), NOW_MS - 1_000);
    let open = open_of(&[("a", Some(ROOM))]);
    let decided = walk(&mut engine, &queued, &open, &[], NOW_MS);
    (placed_on(&decided), memory_refusal(&mut engine, "a"))
}

/// Asserts a queued job is tested by its mean row on a host that takes the mean charge, and the
/// walk counts what it placed there by that row: `a`, held to 20 GiB and read at 9 GiB, takes
/// `c-1` (9 GiB and its 10 GiB peak is 19 GiB) and refuses `c-2` at slot 0, counting 19 GiB and
/// adding 10 GiB; reporting neither fact, it refuses `c-1` at once, counting 9 GiB and adding
/// the peak with the margin (12,416 MiB). Catches a queued job tested by today's charge on a host
/// that takes the mean, and a placement added to the host's charge by today's row (the walk
/// would count 21,632 MiB).
#[test]
fn a_queued_job_is_tested_and_counted_by_its_mean_row_on_a_host_that_takes_the_mean() {
    let (on_mean, refused) = placed(&swapped(), &["c-1", "c-2"]);
    assert_eq!(on_mean, ["c-1@a"]);
    let figures = ("c-2".to_owned(), 19 * GIB, 10 * GIB, ROOM);
    assert_eq!(refused, Some(figures));
    let (on_today, refused) = placed(&[], &["c-1"]);
    assert!(on_today.is_empty(), "{on_today:?}");
    assert_eq!(refused, Some(("c-1".to_owned(), 9 * GIB, peak(), ROOM)));
    assert_eq!(peak(), 12_416 * MIB);
}

/// Asserts a host that takes the mean charge has no class live floor: `long` holds 1 GiB for
/// 320 s (8 s a point) in each of its 24 runs; a job of it 10 s old runs on `a` and on `c`, and one 200 s old
/// runs on `b` and reports holding 50 GiB. On `a`, which reports swap and zswap, the young job is
/// charged at most its class's 1 GiB at every slot; on `c`, which reports neither, today's charge
/// raises it to the 50 GiB its older class-mate holds from the slot it turns 128 s old. Catches
/// the class floor kept on a host that takes the mean charge.
#[test]
fn a_host_that_takes_the_mean_charge_charges_no_class_floor() {
    let names = ["a", "b", "c"];
    let (mut engine, tables) = world((Curves::On, naming(&names)), &names, BIG);
    for n in 0..24 {
        let id = format!("long-{n:02}");
        let job = memory_run_at(&tables, (&id, "long"), (8, &[1_024; 40]));
        assert!(engine.sizes().observe(&job, run_booking()), "{id}");
    }
    hello(&mut engine, "a", &swapped());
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
        ("c", "young-c"),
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
    let open = open_of(&[("a", Some(ROOM)), ("b", Some(BIG)), ("c", Some(ROOM))]);
    assert!(walk(&mut engine, &[], &open, &[], NOW_MS).is_empty());
    let on_a = charge(&engine, "a").unwrap().jobs;
    assert_eq!(on_a[0], GIB);
    assert!(on_a.iter().all(|slot| *slot <= GIB), "{on_a:?}");
    let on_c = charge(&engine, "c").unwrap().jobs;
    assert_eq!(on_c.iter().max(), Some(&(50 * GIB)));
}

/// What a queued job of `compile` holds when it waits for hosts `a` and `b`, both named for
/// memory, held to 20 GiB and read at 9 GiB, `b` reporting `facts`: the starts of its memory
/// there, in slots from now, and the host and start it holds ([`Engine::reservation`]), as the
/// walk's backfill asks at [`NOW_MS`] of the job in the form the walk offers it (sized from its
/// class's history, with its flat booking, which today's charge is capped at).
fn reserved(facts: &[(&str, &str)]) -> ([Option<usize>; 2], BTreeMap<HostId, usize>) {
    let (mut engine, tables) = world((Curves::On, naming(&["a", "b"])), &["a", "b"], BIG);
    hello(&mut engine, "b", facts);
    let job = queued_of(&tables, "c-1", "compile");
    hear(&mut engine, "a", (1, 9 * GIB), NOW_MS - 1_000);
    hear(&mut engine, "b", (1, 9 * GIB), NOW_MS - 1_000);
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
    (starts, held)
}

/// Asserts a job that waits holds a host by its mean row where the host takes the mean charge:
/// `compile` adds 10 GiB at its peak by its mean row, so it fits `b`, which reports swap and
/// zswap, from now (9 GiB and 10 GiB is 19 GiB), and never fits `a` by today's row (9 GiB and
/// 12,416 MiB is over 20 GiB), so it holds `b` from slot 0. With `b` reporting neither fact,
/// it fits neither host at any start, and holds the first host it would fill least, `a`.
/// Catches a reservation that tests a host taking the mean charge by today's row, which would
/// find no start on `b` and hold `a`.
#[test]
fn a_waiting_job_holds_the_host_its_mean_row_fits_on_a_host_that_takes_the_mean() {
    let (starts, held) = reserved(&swapped());
    assert_eq!(starts, [None, Some(0)]);
    assert_eq!(held, BTreeMap::from([(host("b"), 0)]));
    let (starts, held) = reserved(&[]);
    assert_eq!(starts, [None, None]);
    assert_eq!(held, BTreeMap::from([(host("a"), 0)]));
}

/// The memory a host of [`farm_class`] is held to: 80 GiB.
const HELD_TO: u64 = 80 * GIB;

/// A host `a` named for memory and held to [`HELD_TO`], reporting `facts`, that runs eleven jobs
/// of `exec`: `big`, 200 s old and reporting 22 GiB, and `exec-00` to `exec-09`, 10 s old and
/// reporting 5 GiB each; read at 73 GiB in use (the jobs' 72 GiB and 1 GiB beside them). `exec`
/// was taught 24 runs of 320 s: four holding 22 GiB throughout and 20 holding 1.5 GiB, so its
/// runs' 90th percentile is 22 GiB and their mean under 5 GiB; `tiny`, 24 runs holding
/// 200 MiB. The charge of `a`'s jobs at each slot as a walk at [`NOW_MS`] that places nothing
/// finds it, and the jobs a walk then places of one queued job of `tiny`.
fn farm_class(facts: &[(&str, &str)]) -> (Vec<u64>, Vec<String>) {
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
    hello(&mut engine, "a", facts);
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
/// of its class's runs with the margin: `exec`'s ten young jobs reporting 5 GiB and `big`
/// reporting 22 GiB are charged 72 GiB together at slot 0 and at no slot more, though `big`, in
/// its tail at 22 GiB, is the class's live floor for the young jobs' tails, and the class's 90th
/// percentile is 22 GiB. So a queued job of `tiny` (200 MiB by its mean row) is placed, as the
/// reading (73 GiB of 80) and the mean allow. On a host that reports neither fact, today's charge
/// raises the young jobs to the class's curve and floor, charging more than 72 GiB from slot 0,
/// and refuses it. Catches the class floor or the curve's 90th percentile setting a reported
/// job's charge on a host that takes the mean charge.
#[test]
fn on_a_host_with_swap_a_reported_job_is_charged_its_report_not_the_class_floor_or_curve() {
    let (jobs, placed) = farm_class(&swapped());
    assert_eq!(jobs[0], 72 * GIB);
    assert_eq!(jobs.iter().max(), Some(&(72 * GIB)), "{jobs:?}");
    assert_eq!(placed, ["t-1@a"]);
    let (jobs, placed) = farm_class(&[]);
    assert!(jobs[0] > 72 * GIB, "{jobs:?}");
    assert!(placed.is_empty(), "{placed:?}");
}
