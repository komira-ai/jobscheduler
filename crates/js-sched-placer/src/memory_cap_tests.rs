//! Which hosts the walk judges by memory curve under `--placement-curves on`: a host whose agent
//! reports a memory cap on its jobs' slice (`memory-cap-bytes`) at or below the memory the host
//! offers (`docs/design/memory-over-time.md`, section 1, "Only a capped host is judged by curve"),
//! and a Mac whose agent reports macOS's compressor (`compressor`, `true` or `false`). Every other
//! host keeps the flat memory test of the room and the scheduler's flat memory guard, whatever the
//! curve mode. A judged host is charged by curve when a swap backs it (swap and zswap on a Linux
//! host, the compressor on a Mac) and refuses every queued job as `memory-no-swap` when not.
//! Such a host tests a queued job by the job's mean charge and charges each job it holds, a
//! placement of the walk included, its remaining charge (the most it still holds from each slot to
//! its end).
//! Every walk is a whole walk over open hosts at a farm time the test sets, as in the tests of the
//! memory charge.
//!
//! The class `compile` is taught 64 runs of 60 s, one build target's compiles: 60 hold 8400 MiB
//! throughout, and 4 (the 20th, 30th, 40th and 50th) hold 8400 MiB for 30 s and 40 000 MiB for the
//! 30 s after, so the last 32 runs hold two of them. Its flat booking is sized from the last 32
//! runs' peaks: 40 000 MiB with the margin, 48 128 MiB (47 GiB). Its mean charge is, at each slot,
//! the mean of what its 64 kept runs held there, by weight: a new job is charged 8400 MiB at each
//! of its first 15 slots (every run held it), then 8400 MiB and the 4 large runs' share of the
//! 31 600 MiB more they held (about 6.3% of it by their weights: a little under 10 400 MiB), at
//! each of the next 15, and nothing after. Its remaining charge, once the walk has placed it, is
//! that same figure (8400 MiB and the 4 large runs' share of the 31 600 MiB more) at each of its
//! first 30 slots, as every run that holds more later holds it from the first, and nothing after.
//! Every host has 88 cores and 243 GiB, the room holds it to all of it, and it is heard 1 s before
//! the walk to hold 1 GiB.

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

/// What a new job of `compile` is charged at each of its first 15 slots: 8400 MiB.
const FIRST: u64 = 8_400 * MIB;

/// The most a new job of `compile` is charged at any slot: a little above the 10 384 MiB or so its
/// class's four large runs weigh in at (a bound the figure stays under, not the figure).
const CURVE: u64 = 10_600 * MIB;

/// The cap of a host whose jobs' slice is capped at its whole memory.
fn capped() -> Option<String> {
    Some(HOST.to_string())
}

/// A host of 88 cores and `memory` whose agent reports `cap` as its memory cap (`None`: no cap),
/// and a swap with zswap on, which backs what its jobs hold beyond their charge.
fn shape(memory: u64, cap: Option<&str>) -> Shape {
    let mut caps: BTreeMap<String, String> = [
        ("arch".to_owned(), "x86_64".to_owned()),
        (js_caps::SWAP_BYTES.to_owned(), (64 * GIB).to_string()),
        (js_caps::ZSWAP.to_owned(), js_caps::FLAG_SET.to_owned()),
    ]
    .into();
    caps.extend(cap.map(|cap| (CAP_KEY.to_owned(), cap.to_owned())));
    Shape::new(Resources::new(88_000, memory, 0, None).unwrap(), caps)
}

/// A Mac of 88 cores and [`HOST`] (an `arm64` host, as a shape must name its `arch`) whose agent
/// reports no memory cap and, as `compressor`, whether macOS's compressor and swap are active
/// (`None`: it reports nothing of them).
fn mac_shape(compressor: Option<&str>) -> Shape {
    let mut caps: BTreeMap<String, String> = [
        ("os".to_owned(), "macos".to_owned()),
        ("arch".to_owned(), "arm64".to_owned()),
    ]
    .into();
    caps.extend(compressor.map(|value| (js_caps::COMPRESSOR.to_owned(), value.to_owned())));
    Shape::new(Resources::new(88_000, HOST, 0, None).unwrap(), caps)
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
    let shapes: Vec<(&str, Shape)> = hosts
        .iter()
        .map(|(name, cap)| (*name, shape(memory, cap.as_deref())))
        .collect();
    taught(settings, &shapes)
}

/// An engine built with `settings` over `hosts`, each told as the shape it is given, taught
/// `compile`.
fn taught(settings: Settings, hosts: &[(&str, Shape)]) -> (Engine, Tables) {
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(CurveSettings::default());
    for (name, shape) in hosts {
        engine.host_up(&host(name), shape, at(0));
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
/// charged by the mean charge 8400 MiB at each of its first 15 slots, one figure above that and at
/// most [`CURVE`] at each of the 15 after, and nothing from the 30th on, with no margin and not held
/// to its flat booking, so a host of 243 GiB holds 5 of them by their flat bookings (235 GiB; 6
/// would be 282 GiB) and more than 10 by their charges.
/// Catches a class built here whose flat booking or mean charge is not the one the counts below
/// assume.
#[test]
fn the_class_books_47_gib_flat_and_is_charged_about_10_gib_by_its_mean_charge() {
    let (mut engine, tables) = world(Curves::On, &[("a", capped())]);
    let probe = queued_of(&tables, "probe", "compile");
    let keys = JobSizes::mean_keys_of(&probe);
    let row = engine.mean_row_of(&keys, (0, None), FLAT, at(NOW_MS));
    assert_eq!(row.len(), MEMORY_SLOTS);
    assert!(row[..15].iter().all(|&charge| charge == FIRST));
    let peak = row[15];
    assert!(peak > FIRST && peak <= CURVE, "{peak}");
    assert!(row[15..30].iter().all(|&charge| charge == peak));
    assert!(row[30..].iter().all(|&charge| charge == 0));
    let (_, booked) = walk(&mut engine, &["a"], (&[probe], 1));
    assert_eq!(booked.iter().map(memory_of).collect::<Vec<_>>(), [FLAT]);
    assert_eq!(HOST / FLAT, 5);
    const { assert!(10 * CURVE + GIB <= HOST) };
}

/// Asserts the case of a pool of two hosts under curves `on`, one whose agent reports a memory
/// cap and one whose agent reports none: of ten queued jobs that each book 47 GiB flat and are
/// charged about 10 GiB at most by their class's mean charge, on hosts of 243 GiB, the host with
/// no cap takes at most 5 (its flat bookings within its memory: the room's flat test and the scheduler's flat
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
/// cap. Of ten queued jobs that each book 47 GiB flat and are charged about 10 GiB at most by their
/// class's mean charge it takes all ten by its curve, though its share holds 4 by their flat
/// bookings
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

/// An engine under `--placement-curves on` over host `a`, a Mac that reports `compressor` (`None`:
/// none), taught `compile`.
fn mac(compressor: Option<&str>) -> (Engine, Tables) {
    let settings = Settings {
        curves: Curves::On,
        ..Settings::default()
    };
    taught(settings, &[("a", mac_shape(compressor))])
}

/// Asserts that a Mac whose agent reports an active compressor (`compressor` = `true`) and no
/// memory cap is judged by curve and charges the jobs it took their remaining charge: of ten
/// queued jobs that each book 47 GiB flat on a host of 243 GiB it takes all ten (the flat test
/// would take 5), each booking 47 GiB; the walk judges its memory and does not refuse it for want
/// of swap; its charge exists and at each of its first 30 slots (slots 0, 14 and 29 asserted)
/// holds the ten jobs' remaining charge, the figure of the class's slot 15 mean charge (the 8400
/// MiB and the large runs' share of the growth they still make), and the 1 GiB the host read, and
/// from the 30th slot on the reading alone, so the first 15 slots are charged the growth to come
/// and not the 8400 MiB the runs held there. Catches a host with no `memory-cap-bytes` kept on the
/// flat test whatever its agent reports, which left every Mac to book 47 GiB per job against 243
/// GiB.
#[test]
fn a_mac_reporting_an_active_compressor_is_judged_and_charges_its_jobs_their_remaining_charge() {
    let (mut engine, tables) = mac(Some("true"));
    let a = host("a");
    let probe = queued_of(&tables, "probe", "compile");
    let keys = JobSizes::mean_keys_of(&probe);
    let row = engine.mean_row_of(&keys, (0, None), FLAT, at(NOW_MS));
    let peak = row[15];
    assert!(peak > FIRST && peak <= CURVE, "{peak}");
    assert!(engine.reports_compressor(&a));
    assert!(engine.books_memory_by_curve(&a));
    let queued = queue(&tables, 1, 10);
    let (taken, booked) = walk(&mut engine, &["a"], (&queued, 1));
    assert_eq!(taken["a"], 10);
    assert_eq!(booked.iter().map(memory_of).collect::<Vec<_>>(), [FLAT; 10]);
    assert!(engine.judges_memory(&a));
    assert!(!engine.refuses_unswapped(&a));
    let charge = &engine.remaining.charges[&a];
    assert_eq!(charge.held_at(0), 10 * peak + GIB);
    assert_eq!(charge.held_at(14), 10 * peak + GIB);
    assert_eq!(charge.held_at(29), 10 * peak + GIB);
    assert_eq!(charge.held_at(MEMORY_SLOTS - 1), GIB);
    assert_eq!(engine.take_refused().no_swap(&a), None);
}

/// Asserts that a Mac whose agent reports an inactive compressor (`compressor` = `false`) is
/// judged and refused every queued job for want of swap: of two queued jobs of one size it takes
/// none, the walk refuses its memory (it judges no charge of it, and it has none), and the refusal
/// is counted as `memory-no-swap` once (the second job waits behind the first, of its size, and is
/// not offered the host; the latest job is `job-01`) with the facts `swap-bytes=none zswap=none
/// compressor=false`, and not as `memory-curve`. Catches a Mac that reports an
/// inactive compressor taken for one with a swap behind it, which was charged the mean charge with
/// nothing to take what its jobs hold beyond it.
#[test]
fn a_mac_reporting_an_inactive_compressor_is_refused_every_job_for_want_of_swap() {
    let (mut engine, tables) = mac(Some("false"));
    let a = host("a");
    assert!(engine.books_memory_by_curve(&a));
    let queued = queue(&tables, 1, 2);
    let (taken, _) = walk(&mut engine, &["a"], (&queued, 1));
    assert_eq!(taken["a"], 0);
    assert!(engine.refuses_unswapped(&a));
    assert!(!engine.judges_memory(&a));
    assert!(!engine.remaining.charges.contains_key(&a));
    let facts = "swap-bytes=none zswap=none compressor=false".to_owned();
    let latest = queued[0].id.clone();
    let refused = engine.take_refused();
    assert_eq!(refused.no_swap(&a), Some(&(1, latest, facts)));
    assert_eq!(refused.count(&a, js_sched::RefusalKind::MemoryCurve), 0);
}

/// Asserts that a Mac whose agent reports no compressor keeps the flat memory test: of ten queued
/// jobs that each book 47 GiB flat it takes 5, the walk does not judge its memory and does not
/// refuse it for want of swap, and no refusal is counted for it; a host the engine was never told
/// of reports no compressor and is not judged either. Catches a host judged because it is a Mac,
/// which refused or over-booked every Mac whose agent never reported a compressor.
#[test]
fn a_mac_reporting_no_compressor_keeps_the_flat_test() {
    let (mut engine, tables) = mac(None);
    let a = host("a");
    assert!(!engine.reports_compressor(&a));
    assert!(!engine.books_memory_by_curve(&a));
    let queued = queue(&tables, 1, 10);
    let (taken, booked) = walk(&mut engine, &["a"], (&queued, 1));
    assert_eq!(taken["a"], 5);
    assert_eq!(booked.iter().map(memory_of).collect::<Vec<_>>(), [FLAT; 5]);
    assert!(!engine.judges_memory(&a));
    assert!(!engine.refuses_unswapped(&a));
    let refused = engine.take_refused();
    assert_eq!(refused.no_swap(&a), None);
    assert_eq!(refused.count(&a, js_sched::RefusalKind::MemoryCurve), 0);
    let unknown = host("nobody");
    assert!(!engine.reports_compressor(&unknown));
    assert!(!engine.books_memory_by_curve(&unknown));
}
