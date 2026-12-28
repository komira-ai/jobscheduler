//! The memory a pass books by the sum of each running job's curve, through whole passes over
//! the job tables on the in-memory fake (`docs/design/memory-over-time.md`, section 7, "The
//! store's capacity"): the capacity a placement is committed under, how the walk's own
//! placements and what happens in the store beside the pass bear on it. The store's clock and the
//! placer's are the test's, both at [`NOW_MS`] when a pass runs.
//!
//! The class `fall` holds 2000 MiB for its first 20 s and 500 MiB until its 60th second, and is
//! taught 24 runs, so it is summed by its curve (as it would be from its first run): a queued job
//! is tested by its curve from age 0, a job on a host (running, or placed) is its curve from its
//! age. Its runs all last 60 s, so the curves of a new job and of one placed are the same figures.
//! A running job of it is booked `FLAT` (2000 MiB with the margin of the flat memory booking:
//! 2528 MiB), a queued one `QUEUED` (that rounded up to 256 MiB: 2560 MiB); neither figure is what
//! the memory sum counts. A job is `TOP` (2000 MiB) for its first 20 s, `TAIL` (500 MiB) for the
//! 40 s after and nothing from 60 s on, when every run had ended; one 30 s old `TAIL` for the 30 s
//! its runs still ran and nothing after. Host `a`, whose agent reports a cap on its jobs and a swap
//! with zswap on, runs two jobs of it, each 30 s old (their terms add to 2 x `TAIL` = 1000 MiB for
//! 30 s and 0 after), and its reading shows 2000 MiB in use, so the host term is 1000 MiB, fading
//! over 62 s, and the sum is 2000 MiB now.

use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::collections::BTreeSet;
use std::time::Duration;

use js_jobs::{
    AllocationRecord, Booked, Capacity, EndReason, JobEnd, JobId, JobState, NewJob, Output,
};
use js_registry::Placer;
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, ManualClock, Resources, Shape, Timestamp};

use crate::curves::{CurveSettings, MemoryCurveHosts};
use crate::engine::jobs::{JobHosts, JobStarts, NoStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, at, capped_shape, host, unswapped_shape};
use crate::place::SchedPlacer;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{
    booking, capture, capture_debug_targets, queued_of, spec_of_class, teach_memory,
};

/// The farm time of the passes, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// What a running job of `fall` books flat: its 2000 MiB with the margin of the flat memory
/// booking.
const FLAT: u64 = 2_528 * MIB;

/// What a queued job of `fall` books: its sized booking of 2528 MiB, rounded up to 256 MiB.
const QUEUED: u64 = 2_560 * MIB;

/// What a new job of `fall` is summed at for its first 20 s: what its runs held, 2000 MiB.
const TOP: u64 = 2_000 * MIB;

/// What a job of `fall` 20 s old or more is summed at while its runs still ran: what they held,
/// 500 MiB.
const TAIL: u64 = 500 * MIB;

/// What a pass told the metrics: each host's refusals by kind, and how many writes failed.
#[derive(Default)]
struct Told {
    refused: RefCell<Vec<(HostId, &'static str)>>,
    failed: Cell<u64>,
}

impl PassMetrics for Told {
    fn job_placed(&self, _: Duration) {}
    fn store_write_failed(&self) {
        self.failed.set(self.failed.get() + 1);
    }
    fn refused(&self, host: &HostId, reason: &'static str) {
        self.refused.borrow_mut().push((host.clone(), reason));
    }
}

impl Told {
    /// The refusals told, in order.
    fn refusals(&self) -> Vec<(HostId, &'static str)> {
        self.refused.borrow().clone()
    }
}

/// A start sink that runs `act` once, after the first placement the pass committed: what happens
/// in the store beside the pass, between two of its commits.
struct Between<'a> {
    act: &'a dyn Fn(),
    done: Cell<bool>,
}

impl JobStarts for Between<'_> {
    fn placed(&self, _: &JobId, _: &HostId) {
        if !self.done.replace(true) {
            (self.act)();
        }
    }
    fn tainted(&self, _: &HostId, _: &JobId) {}
}

/// Curve settings that name the hosts `named` for memory (every host books CPU by curve).
fn named(named: &[&str]) -> CurveSettings {
    let memory_hosts = named.iter().map(|name| host(name)).collect();
    CurveSettings {
        memory_hosts: MemoryCurveHosts::new(memory_hosts),
        ..CurveSettings::default()
    }
}

/// A placer under `--placement-curves on` with `curve`, over the host `a` of 88 cores whose agent
/// reports its 256 GiB as the cap of its jobs and a swap with zswap on, and its clock, at
/// [`NOW_MS`].
fn placer_in(curve: CurveSettings) -> (SchedPlacer, ManualClock) {
    let clock = ManualClock::new(Timestamp::from_millis(NOW_MS));
    let settings = crate::engine::Settings {
        curves: Curves::On,
        ..crate::engine::Settings::default()
    };
    let placer = SchedPlacer::new(settings, clock.clone()).with_curve_settings(curve);
    placer
        .engine()
        .host_up(&host("a"), &capped_shape(88_000, 256 * GIB), at(NOW_MS));
    (placer, clock)
}

/// Host `a`, of 88 cores and 256 GiB, as its agent's hello reports it with no cap on its jobs and
/// no swap: a host that keeps the flat test.
fn uncapped_a() -> Shape {
    let caps = BTreeMap::from([("arch".to_owned(), "x86_64".to_owned())]);
    Shape::new(Resources::new(88_000, 256 * GIB, 0, None).unwrap(), caps)
}

/// Teaches `placer` 24 runs of `fall`.
fn teach_fall(placer: &SchedPlacer, tables: &Tables) {
    let mut points = vec![2_000; 60];
    points[20..].fill(500);
    teach_memory(placer.engine().sizes(), tables, ("fall", 24), &points);
}

/// Records the job `id` of `fall`, which leaves its CPU and memory to its class's history,
/// placed on `a` booked 1000 m and [`FLAT`].
fn placed_on_a(tables: &Tables, id: &JobId) {
    let new = NewJob {
        id: Some(id.clone()),
        spec: spec_of_class("fall", 0, 0),
        priority: 0,
        client: None,
    };
    tables.jobs.insert_queued(new).unwrap();
    tables
        .jobs
        .place(id, host("a"), booking(1_000, FLAT))
        .unwrap();
}

/// Places the jobs `ids` of `fall` on `a` and starts them 30 s before [`NOW_MS`].
fn running(tables: &Tables, ids: &[&str]) {
    tables.set_ms(NOW_MS - 30_000);
    for id in ids {
        let id = JobId::parse(id).unwrap();
        placed_on_a(tables, &id);
        let starting = (JobState::Placed, JobState::Starting);
        tables.jobs.transition(&id, starting.0, starting.1).unwrap();
        let running = (JobState::Starting, JobState::Running);
        tables.jobs.transition(&id, running.0, running.1).unwrap();
    }
    tables.set_ms(NOW_MS);
}

/// A placer over `curve`, taught `fall`, with host `a` running `run-1` and `run-2` (each 30 s
/// old) and `queued` jobs of `fall` queued as `next-1`, `next-2` and so on: its clock and the
/// tables.
fn crowded(curve: CurveSettings, queued: usize) -> (SchedPlacer, ManualClock, Tables) {
    let tables = Tables::new();
    let (placer, clock) = placer_in(curve);
    teach_fall(&placer, &tables);
    running(&tables, &["run-1", "run-2"]);
    for at in 1..=queued {
        queued_of(&tables, &format!("next-{at}"), "fall");
    }
    (placer, clock, tables)
}

/// What the store offers a host of `memory_mib` of bookable memory and 88 cores.
fn bookable(memory_mib: u64) -> Capacity {
    Capacity {
        cpu_millis: 88_000,
        memory_bytes: memory_mib * MIB,
        disk_bytes: 0,
        accelerators: 0,
        open_files: None,
    }
}

/// Host `a` as a pass is offered it: held to `memory_mib` of memory.
fn offering(memory_mib: u64) -> OpenHost {
    OpenHost {
        capacity: Some(bookable(memory_mib)),
        ..OpenHost::default()
    }
}

/// A reading of `a` that shows `mib` MiB of memory in use.
fn reading(mib: u64) -> NodeLoad {
    NodeLoad {
        seq: 1,
        mono_usec: 5_000_000,
        memory_working_set_bytes: mib * MIB,
        ..NodeLoad::default()
    }
}

/// One pass of `placer` over `tables` with `a` open as `offer` says, after `a` was heard with a
/// reading of `used_mib` MiB (when it is given): the jobs it placed.
fn pass(
    (placer, tables): (&SchedPlacer, &Tables),
    (offer, used_mib): (OpenHost, Option<u64>),
    sinks: (&dyn JobStarts, &dyn PassMetrics),
) -> Vec<JobId> {
    let load = used_mib.map(reading);
    placer.heard(&host("a"), load.as_ref());
    let open = BTreeMap::from([(host("a"), offer)]);
    let none = BTreeSet::new();
    let hosts = JobHosts {
        open: &open,
        hello: &none,
        tainted: &none,
        whole: None,
    };
    placer.place_jobs_with(&tables.jobs, &hosts, sinks).unwrap()
}

/// The capacity a commit on `a` is held to after the last pass, the store offering `offered_mib`
/// MiB of memory.
fn handed(placer: &SchedPlacer, offered_mib: u64) -> Capacity {
    let offered = bookable(offered_mib);
    placer
        .engine()
        .commit_capacity(&host("a"), Some(&offered))
        .unwrap()
}

/// The ids `ids` as job ids.
fn jobs(ids: &[&str]) -> Vec<JobId> {
    ids.iter().map(|id| JobId::parse(id).unwrap()).collect()
}

/// The state of the job `id`.
fn state(tables: &Tables, id: &str) -> JobState {
    let id = JobId::parse(id).unwrap();
    tables.jobs.get_job(&id).unwrap().unwrap().state
}

/// The allocation of the job `id`, if it has one.
fn allocation(tables: &Tables, id: &str) -> Option<AllocationRecord> {
    let id = JobId::parse(id).unwrap();
    tables.jobs.get_allocation(&id).unwrap()
}

/// The memory a share books.
fn memory_of(booked: Booked) -> u64 {
    match booked {
        Booked::Shape { memory_bytes, .. } => memory_bytes,
        Booked::WholeHost => panic!("a whole host books no memory"),
    }
}

/// Asserts the figures the other tests of this module rest on: after 24 runs `fall` has kept
/// memory runs, so its memory curve is summed (counted among the memory curve classes), and a new
/// job's curve is [`TOP`] for 20 s, [`TAIL`] for the 40 s after and nothing from 60 s on, which
/// is where every run ended; the two jobs running on `a` hold [`TAIL`] each now, the host term
/// being what the reading shows beyond them, 1000 MiB.
/// Catches a class built here that books flat, or figures these tests derive their capacities
/// from that the memory sum does not give.
#[test]
fn the_class_of_these_tests_is_summed_by_its_curve() {
    let (placer, _, tables) = crowded(named(&["a"]), 0);
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
    assert!(pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks).is_empty());
    let probe = queued_of(&tables, "probe", "fall");
    let curve = placer.engine().queued_memory(&probe, FLAT, at(NOW_MS));
    assert_eq!(curve.value_at(0), TOP);
    assert_eq!(curve.value_at(19_999), TOP);
    assert_eq!(curve.value_at(20_000), TAIL);
    assert_eq!(curve.value_at(59_999), TAIL);
    assert_eq!(curve.value_at(60_000), 0);
    assert_eq!(curve.end_ms(), 60_000);
    let view = placer.curve_view().unwrap();
    assert_eq!(view.memory_curve_classes, 1);
    assert_eq!(view.memory_flat_classes, 0);
}

/// Asserts the commit capacity of a named host that has a fresh reading: with 6000 MiB bookable,
/// two running jobs that book 5056 MiB flat and a sum of 2000 MiB now, a queued job booking 2560
/// MiB is placed although the flat bookings (7616 MiB) are above 6000 MiB (it fits at every
/// offset: 2000 + 2000 = 4000 MiB at the first, the fullest); its
/// allocation books [`QUEUED`], and it is committed under a capacity with its memory and its CPU
/// both lifted (the walk judged the memory), and no write failed and no host refused.
/// Catches a commit held to the store's own memory (which would refuse the job), and a host
/// judged by its flat bookings.
#[test]
fn a_judged_host_commits_with_its_memory_left_to_the_walk() {
    let (placer, _, tables) = crowded(named(&["a"]), 1);
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
    let done = pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks);
    assert_eq!(done, jobs(&["next-1"]));
    assert_eq!(state(&tables, "next-1"), JobState::Placed);
    let booked = allocation(&tables, "next-1").unwrap().booked;
    assert_eq!(memory_of(booked), QUEUED);
    let capacity = handed(&placer, 6_000);
    assert_eq!(capacity.memory_bytes, u64::MAX);
    assert_eq!(capacity.cpu_millis, u64::MAX);
    assert_eq!(told.failed.get(), 0);
    assert_eq!(told.refusals(), Vec::new());
}

/// Asserts the line that logs a placement on a judged host says what the placement did to the
/// host's memory sum: `next-1`, whose curve is [`TOP`] from age 0, placed beside the two running
/// jobs and the reading (2000 MiB now, the sum's largest), took the sum's largest to 4000 MiB of
/// the 6000 MiB the host books, the walk judging the host's memory. Catches a placement line that
/// carries no memory figures, from which a host booked past its memory by its own sum could not be
/// told from one whose jobs outgrew what they were charged.
#[test]
fn the_placement_line_says_what_the_placement_did_to_the_hosts_memory_sum() {
    let (placer, _, tables) = crowded(named(&["a"]), 1);
    let (lines, _guard) = capture();
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
    let done = pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks);
    assert_eq!(done, jobs(&["next-1"]));
    let logged: Vec<String> = lines
        .taken()
        .into_iter()
        .filter(|line| line.contains("a job the history sized was placed"))
        .collect();
    let expected = format!(
        " INFO a job the history sized was placed job=next-1 host=a class=fall \
         sized_from=\"class\" memory_peak_bytes={TOP} memory_peak_offset_ms=0 \
         booked_max_before_bytes={} booked_max_after_bytes={} memory_capacity_bytes={} \
         memory_judged=true",
        2_000 * MIB,
        4_000 * MIB,
        6_000 * MIB,
    );
    assert_eq!(logged, [expected]);
}

/// Asserts that a second placement of one pass on a judged host is tested at the first's curve
/// at every offset: with the two running jobs and the reading's host term summing to 2000 MiB now
/// (1000 MiB fading over 62 s), and two jobs queued, each tested at 2000 MiB for 20 s, 500 MiB for
/// 40 and nothing after (the first placement, once placed, is added to the sum by the same
/// curve from age 0), the sum at offset 0 is, with the first placement, 2000 + 2000 = 4000 MiB and
/// the second needs 4000 + 2000 = 6000 MiB there (its fullest offset). A host of 6000
/// MiB takes both and one of 5999 MiB takes the first only. The second stays queued with no
/// allocation, the host is refused as `memory-curve` with the figures `counted 4000MiB + new
/// 2000MiB > limit 5999MiB s=0.000s correction=+1000MiB` (the host's sum with the first placement,
/// the second's term at that offset, the host's own memory, the offset and the host term there),
/// and no write failed: the engine never chose it, so the store never refused it.
/// Catches a second placement tested without the first's curve, tested by the flat sum alone
/// (its 7616 MiB would refuse both), or chosen and then refused by the store.
#[test]
fn a_second_placement_in_a_pass_is_tested_at_the_first_ones_curve() {
    for (memory_mib, placed) in [(6_000, 2), (5_999, 1)] {
        let (placer, _, tables) = crowded(named(&["a"]), 2);
        let (lines, _guard) = capture_debug_targets();
        let told = Told::default();
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
        let offer = (offering(memory_mib), Some(2_000));
        let done = pass((&placer, &tables), offer, sinks);
        let wanted = ["next-1", "next-2"];
        assert_eq!(done, jobs(&wanted[..placed]), "{memory_mib}");
        assert_eq!(told.failed.get(), 0, "{memory_mib}");
        assert_eq!(state(&tables, "next-1"), JobState::Placed);
        if placed == 2 {
            assert_eq!(state(&tables, "next-2"), JobState::Placed);
            assert_eq!(told.refusals(), Vec::new());
            continue;
        }
        assert_eq!(state(&tables, "next-2"), JobState::Queued);
        assert!(allocation(&tables, "next-2").is_none());
        assert_eq!(told.refusals(), vec![(host("a"), "memory-curve")]);
        let said = lines.taken().join("\n");
        let figures = "counted 4000MiB + new 2000MiB > limit 5999MiB s=0.000s correction=+1000MiB";
        assert!(said.contains(figures), "{said}");
    }
}

/// Asserts that a job another instance committed after the pass read the store makes the
/// store refuse what the engine chose: on a host of 6000 MiB the engine places both queued
/// jobs, but a third job booking 2528 MiB lands on the host between the two commits, so the
/// second is refused by the store (its host holds an allocation the pass did not see, which every
/// placement of a judged host carries as it does on a CPU curve host, the store's memory test
/// being lifted): the pass places the first, counts one failed write, tells no refusal (the
/// engine chose the second), and leaves it queued with no allocation, while the other job's
/// allocation stands.
/// Catches a placement committed over an allocation it did not see, and a refused commit that is
/// not left queued for the next pass.
#[test]
fn a_job_committed_by_another_instance_after_the_read_makes_the_store_refuse_the_second() {
    let (placer, _, tables) = crowded(named(&["a"]), 2);
    let other = || placed_on_a(&tables, &JobId::parse("other").unwrap());
    let between = Between {
        act: &other,
        done: Cell::new(false),
    };
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&between, &told);
    let done = pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks);
    assert_eq!(done, jobs(&["next-1"]));
    assert_eq!(state(&tables, "next-1"), JobState::Placed);
    assert_eq!(state(&tables, "next-2"), JobState::Queued);
    assert!(allocation(&tables, "next-2").is_none());
    assert_eq!(
        memory_of(allocation(&tables, "other").unwrap().booked),
        FLAT
    );
    assert_eq!(told.failed.get(), 1);
    assert_eq!(told.refusals(), Vec::new());
}

/// Asserts that a job that ended after the pass read the store does not make the store refuse
/// what the engine chose: on a host of 6000 MiB, with `run-1` ended and freed between the two
/// commits, both queued jobs are committed (a gone allocation is not another one the pass did not
/// see) and no write failed.
/// Catches a placement refused for the booking of a job that is gone.
#[test]
fn a_job_that_ended_after_the_read_leaves_the_store_looser() {
    let (placer, _, tables) = crowded(named(&["a"]), 2);
    let end = || {
        let ended = JobEnd::Exited {
            exit_code: 0,
            output: Output::default(),
        };
        let id = JobId::parse("run-1").unwrap();
        tables
            .jobs
            .end_and_free(&id, ended, EndReason::Exited)
            .unwrap();
    };
    let between = Between {
        act: &end,
        done: Cell::new(false),
    };
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&between, &told);
    let done = pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks);
    assert_eq!(done, jobs(&["next-1", "next-2"]));
    assert_eq!(state(&tables, "next-1"), JobState::Placed);
    assert_eq!(state(&tables, "next-2"), JobState::Placed);
    assert_eq!(told.failed.get(), 0);
    assert_eq!(told.refusals(), Vec::new());
}

/// Asserts a reading that fills the host at its first offset: with 6000 MiB bookable, a reading of
/// 4000 MiB makes the sum 4000 MiB at offset 0 (the host term is 4000 - 1000 = 3000 MiB), where
/// the queued job's 2000 MiB just fit (6000 MiB, exactly) and it is placed; at 4001 MiB, or 20 000
/// MiB (far above what the host can book), it does not fit: it stays queued with no allocation,
/// the host is refused as `memory-curve` with the sum at that offset as the counted figure, 2000
/// MiB as the new term, 6000 MiB as the limit, offset 0 and the host term, and no write failed.
/// The memory capacity handed to the store is lifted in all three, the walk having judged it.
/// Catches a host that takes a job though its sum fills it, a boundary read off by one, and a
/// refusal that does not name the offset it found full.
#[test]
fn a_host_whose_reading_fills_its_first_offset_takes_nothing() {
    for (used, placed) in [(4_000, true), (4_001, false), (20_000, false)] {
        let (placer, _, tables) = crowded(named(&["a"]), 1);
        let (lines, _guard) = capture_debug_targets();
        let told = Told::default();
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
        let offer = (offering(6_000), Some(used));
        let done = pass((&placer, &tables), offer, sinks);
        assert_eq!(told.failed.get(), 0, "{used}");
        assert_eq!(handed(&placer, 6_000).memory_bytes, u64::MAX, "{used}");
        if placed {
            assert_eq!(done, jobs(&["next-1"]));
            assert_eq!(state(&tables, "next-1"), JobState::Placed);
            assert_eq!(told.refusals(), Vec::new());
            continue;
        }
        assert_eq!(done, Vec::new(), "{used}");
        assert_eq!(state(&tables, "next-1"), JobState::Queued);
        assert!(allocation(&tables, "next-1").is_none());
        assert_eq!(told.refusals(), vec![(host("a"), "memory-curve")]);
        let said = lines.taken().join("\n");
        let host_term = used - 1_000;
        let figures = format!(
            "counted {used}MiB + new 2000MiB > limit 6000MiB s=0.000s correction=+{host_term}MiB"
        );
        assert!(said.contains(&figures), "{said}");
    }
}

/// Asserts that the memory cap and the swap are read at each pass from what the host's last
/// hello reported, with no restart of the placer: host `a`, its agent reporting no cap, keeps the
/// flat test (with 6000 MiB bookable the flat sum, 7616 MiB, refuses the job as `booked-memory`
/// and the capacity handed is the store's 6000 MiB); once its agent says hello again with a cap of
/// its 256 GiB and a swap with zswap on (an agent update), the next pass judges it by curve and
/// places the first job (the sum of 2000 MiB plus its 2000 MiB fits 5999 MiB) with the memory of the
/// capacity lifted, and not the second (4000 + 2000 = 6000 MiB > 5999 MiB under the first placement's curve,
/// which takes both at 6000 MiB); and once a hello reports no cap again, the pass after keeps
/// the flat test, and the second queued job stays queued.
/// Catches a cap read once when the placer starts, and one kept after the agent stopped
/// reporting it.
#[test]
fn a_host_whose_agent_reports_a_cap_after_an_update_is_judged_at_the_next_pass() {
    let (placer, _, tables) = crowded(named(&["a"]), 2);
    placer.host_up(&host("a"), &uncapped_a());
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
    let done = pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks);
    assert_eq!(done, Vec::new());
    assert_eq!(told.refusals(), vec![(host("a"), "booked-memory")]);
    assert_eq!(handed(&placer, 6_000).memory_bytes, 6_000 * MIB);
    placer.host_up(&host("a"), &capped_shape(88_000, 256 * GIB));
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
    let done = pass((&placer, &tables), (offering(5_999), Some(2_000)), sinks);
    assert_eq!(done, jobs(&["next-1"]));
    assert_eq!(handed(&placer, 6_000).memory_bytes, u64::MAX);
    placer.host_up(&host("a"), &uncapped_a());
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
    let done = pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks);
    assert_eq!(done, Vec::new());
    assert_eq!(state(&tables, "next-2"), JobState::Queued);
    assert_eq!(handed(&placer, 6_000).memory_bytes, 6_000 * MIB);
}

/// Asserts that a judged host whose agent reports a cap on its jobs and no swap takes no job: with
/// 6000 MiB bookable and two jobs queued, whether the host has a fresh reading or none, both stay
/// queued with no allocation, and the host is refused as `memory-no-swap` (the second job, of the
/// same size as the first, waits behind it and is not offered the host, so the refusal is
/// booked once and told to the metrics once). The pass line says `memory-no-swap x1`, the
/// job and the facts its hello stated (`none` for each: no swap, no zswap, no compressor), and
/// the memory of the capacity handed is lifted (the walk judged it, refusing it) with no write
/// failed.
/// Catches a host with no swap charged and filled as a swap-backed one, a refusal that waits for
/// a reading, and a refusal told to the metrics under another name.
#[test]
fn a_judged_host_that_reports_no_swap_refuses_every_queued_job_with_or_without_a_reading() {
    for used in [Some(2_000), None] {
        let (placer, _, tables) = crowded(named(&["a"]), 2);
        placer.host_up(&host("a"), &unswapped_shape(88_000, 256 * GIB));
        let (lines, _guard) = capture_debug_targets();
        let told = Told::default();
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
        let done = pass((&placer, &tables), (offering(6_000), used), sinks);
        assert_eq!(done, Vec::new(), "{used:?}");
        for id in ["next-1", "next-2"] {
            assert_eq!(state(&tables, id), JobState::Queued);
            assert!(allocation(&tables, id).is_none());
        }
        let refused = vec![(host("a"), "memory-no-swap")];
        assert_eq!(told.refusals(), refused, "{used:?}");
        let said = lines.taken().join("\n");
        let line = "memory-no-swap x1 (latest job next-1: not schedulable for memory: its agent \
            reported no swap to take what its jobs hold beyond their charge \
            (swap-bytes=none zswap=none compressor=none))";
        assert!(said.contains(line), "{said}");
        assert_eq!(handed(&placer, 6_000).memory_bytes, u64::MAX);
        assert_eq!(told.failed.get(), 0);
    }
}

/// Asserts a Mac is judged by its compressor, not by a memory cap: host `a` reporting no cap and
/// the compressor `true` is summed by its curves and takes the queued job with 6000 MiB
/// bookable (the sum of 2000 MiB plus 2000 MiB), its memory lifted from the capacity handed; reporting
/// the compressor `false`, it is refused the job as `memory-no-swap` with `compressor=false` in the
/// facts; reporting no compressor and no cap, it keeps the flat test and refuses it as
/// `booked-memory`.
/// Catches a Mac left on the flat test for want of a cap, a Mac whose compressor is off charged,
/// and a host that reports no compressor taken for one.
#[test]
fn a_mac_is_judged_by_its_compressor_and_charged_only_while_it_is_on() {
    let mac = |compressor: Option<&str>| {
        let mut caps = BTreeMap::from([("arch".to_owned(), "x86_64".to_owned())]);
        caps.extend(compressor.map(|on| (js_caps::COMPRESSOR.to_owned(), on.to_owned())));
        Shape::new(Resources::new(88_000, 256 * GIB, 0, None).unwrap(), caps)
    };
    let cases = [
        (Some("true"), "placed"),
        (Some("false"), "memory-no-swap"),
        (None, "booked-memory"),
    ];
    for (compressor, outcome) in cases {
        let (placer, _, tables) = crowded(named(&["a"]), 1);
        placer.host_up(&host("a"), &mac(compressor));
        let (lines, _guard) = capture_debug_targets();
        let told = Told::default();
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
        let done = pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks);
        let said = lines.taken().join("\n");
        if outcome == "placed" {
            assert_eq!(done, jobs(&["next-1"]));
            assert_eq!(told.refusals(), Vec::new());
            assert_eq!(handed(&placer, 6_000).memory_bytes, u64::MAX);
            continue;
        }
        assert_eq!(done, Vec::new(), "{outcome}");
        assert_eq!(state(&tables, "next-1"), JobState::Queued);
        assert_eq!(told.refusals(), vec![(host("a"), outcome)], "{outcome}");
        if outcome == "memory-no-swap" {
            let facts = "(swap-bytes=none zswap=none compressor=false)";
            assert!(said.contains(facts), "{said}");
            assert_eq!(handed(&placer, 6_000).memory_bytes, u64::MAX);
        } else {
            assert_eq!(handed(&placer, 6_000).memory_bytes, 6_000 * MIB);
        }
    }
}

/// Asserts that a host is judged when the settings name no memory host: with the list empty (every
/// curve host books memory by curve), 6000 MiB bookable and a sum of 2000 MiB, the job is placed
/// though the flat sum (7616 MiB) is above 6000 MiB, the capacity handed has its memory and CPU
/// lifted, and no write failed and no host refused.
/// Catches an absent list that names no host and leaves the flat test on every one.
#[test]
fn a_host_is_judged_when_no_memory_host_is_named() {
    let (placer, _, tables) = crowded(named(&[]), 1);
    let told = Told::default();
    let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
    let done = pass((&placer, &tables), (offering(6_000), Some(2_000)), sinks);
    assert_eq!(done, jobs(&["next-1"]));
    assert_eq!(state(&tables, "next-1"), JobState::Placed);
    let capacity = handed(&placer, 6_000);
    assert_eq!(capacity.memory_bytes, u64::MAX);
    assert_eq!(capacity.cpu_millis, u64::MAX);
    assert_eq!(told.failed.get(), 0);
    assert_eq!(told.refusals(), Vec::new());
}

/// Asserts that a host the settings do not name commits with its own capacity, its CPU lifted as
/// on any curve host, though it has a fresh reading: with `a` unnamed (`z` named), 8000 MiB
/// bookable, the job is placed by the flat sum (5056 + 2560 = 7616 MiB) and the capacity handed is
/// 8000 MiB; with 6000 MiB the flat sum refuses it as `booked-memory` and the job stays queued.
/// Catches a charge judged on a host not named, and a lift of the CPU lost with it.
#[test]
fn a_host_not_named_commits_with_its_own_capacity_and_its_cpu_lifted() {
    for (memory_mib, placed) in [(8_000, true), (6_000, false)] {
        let (placer, _, tables) = crowded(named(&["z"]), 1);
        let told = Told::default();
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
        let offer = (offering(memory_mib), Some(2_000));
        let done = pass((&placer, &tables), offer, sinks);
        assert_eq!(
            done,
            if placed {
                jobs(&["next-1"])
            } else {
                Vec::new()
            }
        );
        let expected = if placed {
            JobState::Placed
        } else {
            JobState::Queued
        };
        assert_eq!(state(&tables, "next-1"), expected, "{memory_mib}");
        let refused = if placed {
            Vec::new()
        } else {
            vec![(host("a"), "booked-memory")]
        };
        assert_eq!(told.refusals(), refused, "{memory_mib}");
        let capacity = handed(&placer, memory_mib);
        assert_eq!(capacity.memory_bytes, memory_mib * MIB);
        assert_eq!(capacity.cpu_millis, u64::MAX);
        assert_eq!(told.failed.get(), 0);
    }
}

/// Asserts that a named host whose reading is late is still judged by it through the pass: heard
/// with a reading and walked 15 000 ms later, or 15 001 ms later (past the 15 s a reading is fresh
/// for), the host is judged by the reading (the job is placed on 6000 MiB, no `booked-memory`
/// refusal, and the capacity handed has its memory lifted). Catches a late reading that puts a
/// judged host back on the flat sum of its bookings.
#[test]
fn a_named_host_whose_reading_is_past_the_fresh_limit_is_judged_by_it() {
    for later_ms in [15_000, 15_001] {
        let (placer, clock, tables) = crowded(named(&["a"]), 1);
        placer.heard(&host("a"), Some(&reading(2_000)));
        clock.set(Timestamp::from_millis(NOW_MS + later_ms));
        let told = Told::default();
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
        let done = pass((&placer, &tables), (offering(6_000), None), sinks);
        assert_eq!(done, jobs(&["next-1"]), "{later_ms}");
        assert_eq!(told.refusals(), Vec::new(), "{later_ms}");
        let capacity = handed(&placer, 6_000);
        assert_eq!(capacity.memory_bytes, u64::MAX, "{later_ms}");
    }
}
