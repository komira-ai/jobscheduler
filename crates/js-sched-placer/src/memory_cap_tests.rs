//! Which hosts the walk judges by memory curve under `--placement-curves on`: only a host whose
//! agent reports a memory cap on its jobs' slice (`memory-cap-bytes`) at or below the memory the
//! host offers (`docs/design/memory-over-time.md`, section 1, "Only a capped host is judged by
//! curve"). Every other host keeps the flat memory test of the room and the scheduler's flat
//! memory guard, whatever the curve mode. Every walk is a whole walk over open hosts at a farm
//! time the test sets, as in the tests of the memory charge.
//!
//! The class `compile` is taught 64 runs of 60 s, one build target's compiles: 60 hold 8400 MiB
//! throughout, and 4 (the 20th, 30th, 40th and 50th) hold 8400 MiB for 30 s and 40 000 MiB for the
//! 30 s after, so the last 32 runs hold two of them. Its flat booking is sized from the last 32
//! runs' peaks: 40 000 MiB with the margin, 48 128 MiB (47 GiB). Its memory curve is, at each slot,
//! what 90% of its runs by weight held there, which the 4 large runs (about 6%) do not reach: a new
//! job is charged 8400 MiB with the margin, 10 208 MiB (just under 10 GiB), at each of its first 30
//! slots and nothing after. Every host has 88 cores and 243 GiB, the room holds it to all of it,
//! and it is heard 1 s before the walk to hold 1 GiB.

use std::collections::BTreeMap;

use js_jobs::{Booked, Capacity, JobRecord};
use js_sched::MemoryPercent;
use js_sizing::MEMORY_SLOTS;
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Resources, Shape};

use crate::curves::CurveSettings;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{memory_run, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes};

/// The capability key an agent reports its jobs' memory cap under, in bytes.
const CAP_KEY: &str = "memory-cap-bytes";

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory of every host: 243 GiB.
const HOST: u64 = 243 * GIB;

/// What a queued job of `compile` books flat: 40 000 MiB with the margin, 47 GiB.
const FLAT: u64 = 47 * GIB;

/// What a new job of `compile` is charged at each of its first 30 slots: 8400 MiB with the margin.
const CURVE: u64 = 10_208 * MIB;

/// The cap of a host whose jobs' slice is capped at its whole memory.
fn capped() -> Option<String> {
    Some(HOST.to_string())
}

/// A host of 88 cores and `memory` whose agent reports `cap` as its memory cap (`None`: no cap).
fn shape(memory: u64, cap: Option<&str>) -> Shape {
    let mut caps: BTreeMap<String, String> = [("arch".to_owned(), "x86_64".to_owned())].into();
    caps.extend(cap.map(|cap| (CAP_KEY.to_owned(), cap.to_owned())));
    Shape::new(Resources::new(88_000, memory, 0, None).unwrap(), caps)
}

/// An engine in mode `curves` (every curve host books memory by curve unless a cap says
/// otherwise) over `hosts` of [`HOST`], each with the cap it reports, taught `compile`.
fn world(curves: Curves, hosts: &[(&str, Option<String>)]) -> (Engine, Tables) {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    world_of(settings, HOST, hosts)
}

/// An engine built with `settings` over `hosts`, each told as a host of `memory` with the cap it
/// reports, taught `compile`.
fn world_of(settings: Settings, memory: u64, hosts: &[(&str, Option<String>)]) -> (Engine, Tables) {
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    for (name, cap) in hosts {
        engine.host_up(&host(name), &shape(memory, cap.as_deref()), at(0));
    }
    let tables = Tables::new();
    let small = vec![8_400; 60];
    let mut large = small.clone();
    large[30..].fill(40_000);
    for at in 0..64 {
        let points = if at % 10 == 9 && (10..50).contains(&at) {
            &large
        } else {
            &small
        };
        let job = memory_run(&tables, (&format!("compile-{at:02}"), "compile"), points);
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
    (engine, tables)
}

/// Host `on` is heard at `at_ms`, reading `seq`, to hold 1 GiB.
fn hear(engine: &mut Engine, on: &str, seq: u64, at_ms: u64) {
    let reading = NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: GIB,
        ..NodeLoad::default()
    };
    engine.heard(&host(on), Some(&reading), at(at_ms));
}

/// `count` queued jobs of `compile`, `job-<first>` on.
fn queue(tables: &Tables, first: usize, count: usize) -> Vec<JobRecord> {
    let ids = first..first + count;
    ids.map(|at| queued_of(tables, &format!("job-{at:02}"), "compile"))
        .collect()
}

/// Walks `queued` at [`NOW_MS`] over `hosts`, each open and held to [`HOST`] of memory, each heard
/// with reading `seq` 1 s before: how many jobs each host took, and what each placement books.
fn walk(
    engine: &mut Engine,
    hosts: &[&str],
    queued: (&[JobRecord], u64),
) -> (BTreeMap<String, usize>, Vec<Booked>) {
    walk_within(engine, hosts, queued, HOST)
}

/// [`walk`] with each host held to `memory` of memory.
fn walk_within(
    engine: &mut Engine,
    hosts: &[&str],
    (queued, seq): (&[JobRecord], u64),
    memory: u64,
) -> (BTreeMap<String, usize>, Vec<Booked>) {
    let offer = OpenHost {
        capacity: Some(Capacity {
            cpu_millis: 88_000,
            memory_bytes: memory,
            disk_bytes: 0,
            accelerators: 0,
            open_files: None,
        }),
        ..OpenHost::default()
    };
    let open: BTreeMap<HostId, OpenHost> = hosts
        .iter()
        .map(|name| (host(name), offer.clone()))
        .collect();
    for name in hosts {
        hear(engine, name, seq, NOW_MS - 1_000);
    }
    engine.set_room(Room::of(&open, &[]));
    let (decided, _) = engine.walk_jobs(queued, &open, at(NOW_MS));
    let mut taken: BTreeMap<String, usize> =
        hosts.iter().map(|name| (name.to_string(), 0)).collect();
    for (_, on, _, _) in &decided {
        *taken.entry(on.to_string()).or_default() += 1;
    }
    let booked = decided.iter().map(|(_, _, booked, _)| *booked).collect();
    (taken, booked)
}

/// The memory `booked` books.
fn memory_of(booked: &Booked) -> u64 {
    match booked {
        Booked::Shape { memory_bytes, .. } => *memory_bytes,
        Booked::WholeHost => 0,
    }
}

/// Asserts the figures these tests rest on: a job of `compile` books [`FLAT`] (47 GiB) and is
/// charged [`CURVE`] (just under 10 GiB) at each of its first 30 slots and nothing after, so a host
/// of 243 GiB holds 5 of them by their flat bookings (235 GiB; 6 would be 282 GiB) and more than 10
/// by their charges.
/// Catches a class built here whose flat booking or curve is not the one the counts below assume.
#[test]
fn the_class_books_47_gib_flat_and_is_charged_under_10_gib_by_its_curve() {
    let (mut engine, tables) = world(Curves::On, &[("a", capped())]);
    let probe = queued_of(&tables, "probe", "compile");
    let key = JobSizes::key_of(&probe);
    let mut row = vec![CURVE; 30];
    row.resize(MEMORY_SLOTS, 0);
    assert_eq!(engine.age0_charge(Some(&key), FLAT, at(NOW_MS)), row);
    let (_, booked) = walk(&mut engine, &["a"], (&[probe], 1));
    assert_eq!(booked.iter().map(memory_of).collect::<Vec<_>>(), [FLAT]);
    assert_eq!(HOST / FLAT, 5);
    const { assert!(10 * CURVE + GIB <= HOST) };
}

/// Asserts the case of a pool of two hosts under curves `on`, one whose agent reports a memory
/// cap and one whose agent reports none: of ten queued jobs that each book 47 GiB flat and are
/// charged under 10 GiB by their class's curve, on hosts of 243 GiB, the host with no cap takes at
/// most 5 (its flat bookings within its memory: the room's flat test and the scheduler's flat
/// guard hold it) and the capped host takes the rest, all ten placed, each booking 47 GiB.
/// Asserted with each host first in the walk's order, so whichever host the walk would fill first;
/// with the capped host closed, so the host with no cap is offered all ten and takes exactly 5;
/// and with the host with no cap closed, so the capped host takes all ten by its curve (twice
/// what flat bookings allow there).
/// Catches the flat memory guard lifted on a host that has no kernel cap on its jobs, which let a
/// host book three times its memory in flat bookings and stall when they all ran.
#[test]
fn a_host_with_no_memory_cap_takes_at_most_its_flat_number_and_a_capped_host_its_curve_number() {
    for names in [["a", "b"], ["b", "a"]] {
        // The first name has no cap, the second reports one.
        let (plain, capped_host) = (names[0], names[1]);
        let hosts = [(plain, None), (capped_host, capped())];
        let (mut engine, tables) = world(Curves::On, &hosts);
        let queued = queue(&tables, 1, 10);
        let (taken, booked) = walk(&mut engine, &["a", "b"], (&queued, 1));
        assert!(taken[plain] <= 5, "{names:?}: {taken:?}");
        assert_eq!(
            taken[capped_host],
            10 - taken[plain],
            "{names:?}: {taken:?}"
        );
        assert_eq!(booked.iter().map(memory_of).collect::<Vec<_>>(), [FLAT; 10]);
        for (open, expected) in [(plain, 5), (capped_host, 10)] {
            let (mut engine, tables) = world(Curves::On, &hosts);
            let queued = queue(&tables, 1, 10);
            let (taken, _) = walk(&mut engine, &[open], (&queued, 1));
            assert_eq!(taken[open], expected, "{names:?}: only {open} open");
        }
    }
}

/// Asserts the bound of the cap: a host is judged by curve (takes all ten jobs) when its agent
/// reports a cap at its memory (243 GiB) or below it (93% of it); it keeps the flat test
/// (takes 5) when the cap is 1 byte above its memory, when the agent reports `max` (no cap), an
/// empty value, a value that is no number, a negative number or one past `u64`, and when it reports
/// none; and under `shadow` a capped host keeps the flat test too.
/// Catches a cap compared the wrong way at its bound, a cap above the host's memory (which bounds
/// nothing the host could hold) counted as a cap, and an unreadable value read as one.
#[test]
fn only_a_readable_cap_at_or_below_the_hosts_memory_lets_curves_judge_it() {
    let judged = [HOST.to_string(), (HOST / 100 * 93).to_string()];
    let flat = [
        (HOST + 1).to_string(),
        "max".to_owned(),
        String::new(),
        "lots".to_owned(),
        "-1".to_owned(),
        "18446744073709551616".to_owned(),
    ];
    let cases = judged.iter().map(|cap| (Curves::On, Some(cap.clone()), 10));
    let cases = cases.chain(flat.iter().map(|cap| (Curves::On, Some(cap.clone()), 5)));
    let cases = cases.chain([(Curves::On, None, 5), (Curves::Shadow, capped(), 5)]);
    for (curves, cap, expected) in cases {
        let (mut engine, tables) = world(curves, &[("a", cap.clone())]);
        let queued = queue(&tables, 1, 10);
        let (taken, _) = walk(&mut engine, &["a"], (&queued, 1));
        assert_eq!(taken["a"], expected, "{curves:?} {cap:?}");
    }
}

/// The memory of a production Linux host as its agent reports it, and the shape the server tells
/// the engine of it: 251 388 604 416 bytes, whole.
const WHOLE: u64 = 251_388_604_416;

/// What the pool's 90% books of [`WHOLE`], which the room holds the host to: 226 249 743 974.4,
/// rounded down. Taken back up by the percent it is 251 388 604 415, a byte short of [`WHOLE`].
const CUT: u64 = 226_249_743_974;

/// Asserts the case of a host as the server tells the engine of one in production: a pool that
/// books 90% of each host (the engine's setting), a host told at its whole memory [`WHOLE`] and
/// held by the room to its 90% share [`CUT`], whose agent reports its whole memory as its jobs'
/// cap. Of ten queued jobs that each book 47 GiB flat and are charged under 10 GiB by their
/// class's curve it takes all ten by its curve, though its share holds 4 by their flat bookings
/// (188 GiB; 5 would be 235 GiB). It keeps the flat test (takes 4) when its cap is a byte above
/// its whole memory, when it reports none and when it reports a value that is no number; a cap
/// of exactly its whole memory, which a memory rebuilt from the cut share by the percent would
/// put one byte above it, is judged by curve.
/// Catches a cap compared with the 90% share the engine books in place of the whole memory the
/// share is cut from, under which every production Linux host, whose agent caps its jobs at its
/// whole memory, was judged by the flat memory test.
#[test]
fn a_host_capped_at_its_whole_memory_under_a_90_percent_share_is_judged_by_curve() {
    assert_eq!(MemoryPercent::new(90).unwrap().of_bytes(WHOLE), CUT);
    assert_eq!(CUT * 100 / 90, WHOLE - 1);
    assert_eq!(CUT / FLAT, 4);
    const { assert!(10 * CURVE + GIB <= CUT) };
    let settings = |curves| Settings {
        curves,
        memory: MemoryPercent::new(90).unwrap(),
        ..Settings::default()
    };
    let cases = [
        (Curves::On, Some(WHOLE.to_string()), 10),
        (Curves::On, Some((WHOLE + 1).to_string()), 4),
        (Curves::On, Some("lots".to_owned()), 4),
        (Curves::On, None, 4),
        (Curves::Shadow, Some(WHOLE.to_string()), 4),
    ];
    for (curves, cap, expected) in cases {
        let (mut engine, tables) = world_of(settings(curves), WHOLE, &[("a", cap.clone())]);
        let queued = queue(&tables, 1, 10);
        let (taken, booked) = walk_within(&mut engine, &["a"], (&queued, 1), CUT);
        assert_eq!(taken["a"], expected, "{curves:?} {cap:?}");
        assert_eq!(
            booked.iter().map(memory_of).collect::<Vec<_>>(),
            vec![FLAT; expected]
        );
    }
}
