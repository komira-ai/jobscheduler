//! What the memory sum charges for what a host holds outside its jobs (`N`, the agent's
//! `nonjob_memory_bytes`, `docs/design/memory-host-charge.md`), and which hosts it judges by curve
//! for it, under `--placement-curves on`: a Linux host whose agent reports the figure (with what
//! its jobs hold) is judged by curve whenever a swap backs it, with no cap on its jobs, and its sum
//! holds `N` at every offset beside the jobs, `L` and the host term; a host whose agent does not
//! report it keeps the rule before it (by curve with a cap on its jobs at or below its memory, else
//! flat).
//!
//! The rig is `memory_room_tests`'s classes: a queued job of `compile` is charged by its curve
//! exactly 10 GiB for its first 20 s and 1 GiB to its 60th second, and books 12.25 GiB flat. Host
//! `a` has 88 cores and is offered at the memory each test names, its shape's memory the same; it
//! is heard 1 s before the walk. A reading with no job running shows what its jobs hold as 0, so
//! its host term is 0 and an idle host's sum is `N` alone.

use std::collections::BTreeMap;

use js_jobs::JobRecord;
use js_types::sched::usage::NodeLoad;
use js_types::{Resources, Shape};

use super::tests::{charge, flat_of, memory_refusal, naming, open_of, running, teach, walk, world};
use crate::curves::CurveSettings;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::sizes::Curves;
use crate::sizes::curve_rig::queued_of;

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// What a new job of `compile` is charged for its first 20 s, its most.
const PEAK: u64 = 10 * GIB;

/// The 66 GB a build host was seen to hold outside its jobs (its system slice and storage
/// service).
const SEEN: u64 = 66_000_000_000;

/// A Linux host of 88 cores and `memory` whose agent reports no cap on its jobs and, when
/// `swapped`, a swap of 64 GiB with zswap on.
fn uncapped(memory: u64, swapped: bool) -> Shape {
    let mut caps = BTreeMap::from([("arch".to_owned(), "x86_64".to_owned())]);
    if swapped {
        caps.insert(js_caps::SWAP_BYTES.to_owned(), (64 * GIB).to_string());
        caps.insert(js_caps::ZSWAP.to_owned(), js_caps::FLAG_SET.to_owned());
    }
    Shape::new(Resources::new(88_000, memory, 0, None).unwrap(), caps)
}

/// An engine under `on` that books hosts `a` and `nobody` for memory, told of each of `hosts` as
/// its shape, taught `memory_room_tests`'s classes.
fn engine_over(hosts: &[(&str, Shape)]) -> (Engine, Tables) {
    let settings = Settings {
        curves: Curves::On,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(naming(&["a", "nobody"]));
    for (name, shape) in hosts {
        engine.host_up(&host(name), shape, at(0));
    }
    let tables = Tables::new();
    teach(&mut engine, &tables);
    (engine, tables)
}

/// A reading numbered `seq` showing `working` of non-file memory, what the jobs hold (`jobs`) and
/// what the host holds outside them (`nonjob`), each `None` when the agent does not send it.
fn load(seq: u64, working: u64, (jobs, nonjob): (Option<u64>, Option<u64>)) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: working,
        jobs_memory_bytes: jobs,
        nonjob_memory_bytes: nonjob,
        ..NodeLoad::default()
    }
}

/// Host `on` heard 1 s before the walk with an idle reading: its jobs hold nothing and it holds
/// `nonjob` outside them (`None`: not sent).
fn hear_idle(engine: &mut Engine, on: &str, nonjob: Option<u64>) {
    let reading = load(1, nonjob.unwrap_or(0), (Some(0), nonjob));
    engine.heard(&host(on), Some(&reading), at(NOW_MS - 1_000));
}

/// `count` queued jobs of `compile`, `job-01` on.
fn queue(tables: &Tables, count: usize) -> Vec<JobRecord> {
    let ids = 1..=count;
    ids.map(|at| queued_of(tables, &format!("job-{at:02}"), "compile"))
        .collect()
}

/// Walks `count` queued jobs of `compile` over host `a` offered `memory`: how many it took.
fn take(engine: &mut Engine, tables: &Tables, count: usize, memory: u64) -> usize {
    let open = open_of(&[("a", Some(memory))]);
    walk(engine, &queue(tables, count), &open, &[], NOW_MS).len()
}

/// The memory a host offers in the tests of which rule judges it: 50 GiB, five jobs' curves at
/// their most and four of their flat bookings.
const ROOM: u64 = 50 * GIB;

/// Asserts that a swap-backed Linux host whose agent reports no cap on its jobs and reports what
/// it holds outside them is judged by curve: of six queued jobs on a host of 50 GiB it takes five
/// (their curves at their most, 50 GiB; four fit by their flat bookings), the walk judges its
/// memory, and the sixth is refused as `memory-curve` with the sum at 50 GiB, its 10 GiB and the
/// limit of 50 GiB. The same host with no swap is not judged by curve: it keeps the flat test
/// (four jobs) and is refused nothing for want of swap. Catches a host with no cap kept on the
/// flat test however its agent reports what is outside its jobs, which left every Linux host
/// without the slice's cap on the flat test, and a host judged by curve with no swap behind it,
/// or refused every job once its agent reports the figure.
#[test]
fn a_swap_backed_host_with_no_cap_that_reports_its_nonjob_memory_is_judged_by_curve() {
    let flat = flat_of("compile", ROOM);
    assert_eq!(ROOM / flat, 4);
    let (mut engine, tables) = engine_over(&[("a", uncapped(ROOM, true))]);
    hear_idle(&mut engine, "a", Some(0));
    assert!(engine.books_memory_by_curve(&host("a")));
    assert_eq!(take(&mut engine, &tables, 6, ROOM), 5);
    assert!(engine.judges_memory(&host("a")));
    let refused = ("job-06".to_owned(), ROOM, PEAK, ROOM);
    assert_eq!(memory_refusal(&mut engine, "a"), Some(refused));

    let (mut engine, tables) = engine_over(&[("a", uncapped(ROOM, false))]);
    hear_idle(&mut engine, "a", Some(0));
    assert!(!engine.books_memory_by_curve(&host("a")));
    assert_eq!(take(&mut engine, &tables, 6, ROOM), 4);
    assert!(!engine.refuses_unswapped(&host("a")));
    assert!(!engine.judges_memory(&host("a")));
    assert_eq!(engine.take_refused().no_swap(&host("a")), None);
}

/// Asserts that a host whose agent does not report what it holds outside its jobs keeps the rule
/// before it, and that `N` is charged only where it is reported with what the jobs hold and the
/// host's memory is not its jobs' slice: with no cap, a reading without the figure, one with it but
/// without what the jobs hold (a reading of the whole host, which holds it already), and a reading
/// with it followed by a newer one without it each leave the host on the flat test (four of six
/// jobs, no `memory-curve` refusal); a host whose agent caps its jobs at its memory is judged by
/// curve (five) with or without the figure, and a figure of 20 GiB is charged nothing there; a
/// host named for memory that the engine has no shape of is not judged however it is read; and a
/// host forgotten and told again is not judged by the figure it reported before it went, until it
/// reports it again. Catches the old agents' hosts
/// moved off their rule, a figure counted on top of a whole-host reading, a figure that outlives
/// the agent that sent it or the host's own going, and memory outside a capped slice charged
/// against the slice.
#[test]
fn a_host_whose_agent_does_not_report_its_nonjob_memory_keeps_the_rule_before_it() {
    let flat_cases = [
        vec![load(1, GIB, (Some(0), None))],
        vec![load(1, GIB, (None, Some(0)))],
        vec![
            load(1, GIB, (Some(0), Some(0))),
            load(2, GIB, (Some(0), None)),
        ],
    ];
    for (case, readings) in flat_cases.iter().enumerate() {
        let (mut engine, tables) = engine_over(&[("a", uncapped(ROOM, true))]);
        for (at_ms, reading) in [NOW_MS - 2_000, NOW_MS - 1_000].iter().zip(readings) {
            engine.heard(&host("a"), Some(reading), at(*at_ms));
        }
        assert!(!engine.books_memory_by_curve(&host("a")), "case {case}");
        assert_eq!(take(&mut engine, &tables, 6, ROOM), 4, "case {case}");
        assert!(!engine.judges_memory(&host("a")), "case {case}");
        assert_eq!(memory_refusal(&mut engine, "a"), None, "case {case}");
    }
    for nonjob in [None, Some(20 * GIB)] {
        let (mut engine, tables) = engine_over(&[("a", capped_shape(88_000, ROOM))]);
        hear_idle(&mut engine, "a", nonjob);
        assert_eq!(take(&mut engine, &tables, 6, ROOM), 5, "{nonjob:?}");
        assert_eq!(charge(&engine, "a").unwrap().nonjob(), 0, "{nonjob:?}");
    }
    let (mut engine, _) = engine_over(&[]);
    hear_idle(&mut engine, "nobody", Some(0));
    assert!(!engine.books_memory_by_curve(&host("nobody")));

    let (mut engine, _) = engine_over(&[("a", uncapped(ROOM, true))]);
    hear_idle(&mut engine, "a", Some(0));
    assert!(engine.books_memory_by_curve(&host("a")));
    engine.host_gone(&host("a"));
    engine.host_up(&host("a"), &uncapped(ROOM, true), at(0));
    assert!(!engine.books_memory_by_curve(&host("a")));
    hear_idle(&mut engine, "a", Some(0));
    assert!(engine.books_memory_by_curve(&host("a")));
}

/// Asserts that a reading of 66 GB outside the jobs refuses a job that fits beside the jobs and the
/// host term alone: on a host of 66 GB and 35 GiB, idle, ten queued jobs are taken nine at a time
/// when it holds nothing outside its jobs (90 GiB of curves within 96.5 GiB), and three when it
/// holds 66 GB (30 GiB beside the 66 GB); the fourth is refused as `memory-curve` with the sum at
/// 66 GB and 30 GiB, its 10 GiB and the host's memory, and the sum holds the 66 GB at every offset,
/// past the jobs and past the fade. Catches a sum that leaves the memory outside the jobs out,
/// which booked a host's whole memory to its jobs while its storage service and system held 66 GB
/// of it, and a figure faded like the host term.
#[test]
fn a_66_gb_nonjob_reading_refuses_a_job_that_fits_beside_the_jobs_alone() {
    let memory = SEEN + 35 * GIB;
    let (mut engine, tables) = engine_over(&[("a", uncapped(memory, true))]);
    hear_idle(&mut engine, "a", Some(0));
    assert_eq!(take(&mut engine, &tables, 10, memory), 9);

    let (mut engine, tables) = engine_over(&[("a", uncapped(memory, true))]);
    hear_idle(&mut engine, "a", Some(SEEN));
    assert_eq!(take(&mut engine, &tables, 10, memory), 3);
    let refused = ("job-04".to_owned(), SEEN + 3 * PEAK, PEAK, memory);
    assert_eq!(memory_refusal(&mut engine, "a"), Some(refused));
    let charge = charge(&engine, "a").unwrap();
    assert_eq!(charge.nonjob(), SEEN);
    assert_eq!(charge.total_at(0), SEEN + 3 * PEAK);
    assert_eq!(charge.total_at(20_000), SEEN + 3 * GIB);
    assert_eq!(charge.total_at(3_600_000), SEEN);
}

/// Asserts that an idle host holding 66 GB outside its jobs takes a job whose curve fits within its
/// memory less the 66 GB and refuses one that does not: offered 66 GB and 10 GiB it takes one of
/// two queued jobs (its sum then exactly its memory) and refuses the second with the sum at its
/// memory; offered a byte less it takes none and refuses the first with the sum at the 66 GB alone,
/// its 10 GiB and that limit. Catches the boundary taken the wrong way and an idle host's own
/// memory left out of its sum.
#[test]
fn an_idle_host_holding_66_gb_outside_its_jobs_takes_a_job_within_its_memory_less_that() {
    let memory = SEEN + PEAK;
    let (mut engine, tables) = engine_over(&[("a", uncapped(memory, true))]);
    hear_idle(&mut engine, "a", Some(SEEN));
    assert_eq!(take(&mut engine, &tables, 2, memory), 1);
    assert_eq!(charge(&engine, "a").unwrap().total_at(0), memory);
    let refused = ("job-02".to_owned(), memory, PEAK, memory);
    assert_eq!(memory_refusal(&mut engine, "a"), Some(refused));

    let (mut engine, tables) = engine_over(&[("a", uncapped(memory - 1, true))]);
    hear_idle(&mut engine, "a", Some(SEEN));
    assert_eq!(take(&mut engine, &tables, 2, memory - 1), 0);
    let refused = ("job-01".to_owned(), SEEN, PEAK, memory - 1);
    assert_eq!(memory_refusal(&mut engine, "a"), Some(refused));
}

/// Asserts that `N` is counted once, beside the host term and not in it: a host running one job of
/// `compile` 30 s old (1 GiB for its next 30 s), read 1 s before the walk to have held 4 GiB in its
/// jobs and 20 GiB outside them, has the sum 24 GiB now (the job's 1 GiB, the host term's 3 GiB,
/// the 20 GiB), a correction of 3 GiB (the host term alone), 20 GiB from 62 s on (the job ended,
/// the fade gone, the 20 GiB held), no `L`, and holds the 4 GiB of the jobs' reading where the
/// recorder and the stored prediction read it. The same host read by the whole host's non-file
/// memory (30 GiB, 2 GiB in swap, no figure of its jobs) with the 20 GiB beside it is charged no
/// `N`: its sum now is the 32 GiB its reading holds. Catches `N` taken into the host term (faded,
/// or netted from the reading), counted twice beside a whole-host reading, and left in what the
/// jobs' readings are compared with.
#[test]
fn the_nonjob_figure_is_counted_once_beside_the_host_term() {
    let readings = [
        (load(1, 24 * GIB, (Some(4 * GIB), Some(20 * GIB))), 20 * GIB),
        (
            NodeLoad {
                host_swap_used_bytes: 2 * GIB,
                ..load(1, 30 * GIB, (None, Some(20 * GIB)))
            },
            0,
        ),
    ];
    for (reading, nonjob) in readings {
        let (mut engine, tables) = engine_over(&[("a", uncapped(100 * GIB, true))]);
        let model = queued_of(&tables, "model", "compile");
        let flat = flat_of("compile", 100 * GIB);
        running(
            &mut engine,
            ("a", "run-1"),
            (Some(&model), flat),
            Some(30_000),
        );
        engine.heard(&host("a"), Some(&reading), at(NOW_MS - 1_000));
        let open = open_of(&[("a", Some(100 * GIB))]);
        walk(&mut engine, &[], &open, &[], NOW_MS);
        let charge = charge(&engine, "a").unwrap();
        assert_eq!(charge.nonjob(), nonjob);
        assert_eq!(charge.leases(), 0);
        if nonjob == 0 {
            assert_eq!(charge.total_at(0), 32 * GIB);
            continue;
        }
        assert_eq!(charge.total_at(0), 24 * GIB);
        assert_eq!(charge.correction_at(0), i64::try_from(3 * GIB).unwrap());
        assert_eq!(charge.total_at(62_000), 20 * GIB);
        assert_eq!((charge.held_at(0), charge.held_at(62_000)), (4 * GIB, 0));
        assert_eq!(charge.projected()[0], 4 * GIB);
    }
}

/// A farm node's `MemTotal` in bytes (`/proc/meminfo` reads 263974932 kB, 251.7 GiB).
const FARM_MEMTOTAL: u64 = 263_974_932 * 1024;

/// The `memory.max` the js-agent package's `MemoryMax=85%` gave such a node's jobs' slice
/// (229763780608 bytes, 214.0 GiB), which its agent offered as the host's memory and reported as
/// its cap. The package sets no such limit any longer.
const FARM_SLICE_CAP: u64 = 229_763_780_608;

/// What a farm node was measured to hold outside its jobs at a host-wide OOM: tierstore 8.4 GiB,
/// SeaweedFS 8.1 GiB and kbf 7.5 GiB of resident memory, the other services about 1 GiB and the
/// kernel's unreclaimable slab 2 GiB.
const FARM_NONJOB: u64 = 27 * GIB;

/// Asserts how much more job memory a farm node admits once its jobs' slice has no limit, against
/// the same node with the slice capped at 85% of its memory, at the default
/// `memory_schedulable_percent` of 100. By curve: capped, the node offers the cap and is charged
/// no `N`, so its jobs may hold the cap, 229763780608 bytes (21 jobs of `compile`, refused at the
/// 22nd with the sum at 210 GiB); uncapped and swap-backed, it offers its `MemTotal` and is charged
/// the 27 GiB it holds outside its jobs, so its jobs may hold 241319301120 bytes (22 jobs, refused
/// at the 23rd with the sum at 27 GiB and 220 GiB): 11555520512 bytes (10.76 GiB) more, which is
/// `MemTotal` less the cap less `N`, and less, not more, where `N` is above the 15% the cap left
/// (66 GB outside the jobs: 19 jobs). By the flat test (curves off): the node offered its
/// `MemTotal` books 20 jobs of 12.25 GiB flat, 245 GiB, where offered the cap it booked 17, 208.25
/// GiB. Catches a change of the jobs' room on this change's hosts that the pull request does not
/// state, and `N` charged on a capped host or left out of an uncapped one.
#[test]
fn a_farm_node_without_the_slices_cap_admits_its_memory_less_what_it_holds_outside_its_jobs() {
    let (mut engine, tables) = engine_over(&[("a", capped_shape(88_000, FARM_SLICE_CAP))]);
    hear_idle(&mut engine, "a", Some(FARM_NONJOB));
    assert_eq!(take(&mut engine, &tables, 30, FARM_SLICE_CAP), 21);
    assert_eq!(charge(&engine, "a").unwrap().nonjob(), 0);
    let refused = ("job-22".to_owned(), 21 * PEAK, PEAK, FARM_SLICE_CAP);
    assert_eq!(memory_refusal(&mut engine, "a"), Some(refused));

    let (mut engine, tables) = engine_over(&[("a", uncapped(FARM_MEMTOTAL, true))]);
    hear_idle(&mut engine, "a", Some(FARM_NONJOB));
    assert_eq!(take(&mut engine, &tables, 30, FARM_MEMTOTAL), 22);
    assert_eq!(charge(&engine, "a").unwrap().nonjob(), FARM_NONJOB);
    let refused = (
        "job-23".to_owned(),
        FARM_NONJOB + 22 * PEAK,
        PEAK,
        FARM_MEMTOTAL,
    );
    assert_eq!(memory_refusal(&mut engine, "a"), Some(refused));
    assert_eq!(FARM_MEMTOTAL - FARM_NONJOB, 241_319_301_120);
    assert_eq!(
        (FARM_MEMTOTAL - FARM_NONJOB) - FARM_SLICE_CAP,
        11_555_520_512
    );

    let (mut engine, tables) = engine_over(&[("a", uncapped(FARM_MEMTOTAL, true))]);
    hear_idle(&mut engine, "a", Some(SEEN));
    assert_eq!(take(&mut engine, &tables, 30, FARM_MEMTOTAL), 19);

    let flat = flat_of("compile", FARM_MEMTOTAL);
    assert_eq!(flat, 12 * GIB + GIB / 4);
    for (memory, booked) in [(FARM_MEMTOTAL, 20), (FARM_SLICE_CAP, 17)] {
        let (mut engine, tables) = world((Curves::Off, CurveSettings::default()), &["a"], memory);
        assert_eq!(take(&mut engine, &tables, 30, memory), booked, "{memory}");
    }
}
