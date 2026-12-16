//! The memory a pass books slot by slot by each running job's charge, through whole passes over
//! the job tables on the in-memory fake (`docs/design/memory-over-time.md`, section 7, "The
//! store's capacity"): the capacity a placement is committed under, how the walk's own
//! placements and what happens in the store beside the pass bear on it. The store's clock and the
//! placer's are the test's, both at [`NOW_MS`] when a pass runs.
//!
//! The class `fall` holds 2000 MiB for its first 20 s and 500 MiB until its 60th second, and is
//! taught 24 runs, so it is charged by its curve (as it would be from its first run): a queued job
//! is tested by its mean row from age 0, a job on a host (running, or placed) is charged its
//! remaining row (what its runs still running at each age ahead held there). Its runs all last
//! 60 s and hold no more at a slot's second age than at its first, so the two rows are the same
//! figures here. A running
//! job of it is booked `FLAT` (2000 MiB with the margin of the flat memory booking: 2528 MiB), a
//! queued one `QUEUED` (that rounded up to 256 MiB: 2560 MiB); neither figure is what the memory
//! charge counts. A job is charged slot by slot what its runs held from its age on, with no
//! margin: a new one `TOP` (2000 MiB) for its first ten slots, `TAIL` (500 MiB) for the twenty
//! after and nothing from 60 s on, when every run had ended; one 30 s old `TAIL` for the 15 slots
//! its runs still ran and nothing after. Host `a`, whose agent reports a cap on its jobs and a swap
//! with zswap on, runs two jobs of it, each 30 s old (`S(k)` = 2 x `TAIL` = 1000 MiB for the first
//! 15 slots and 0 after), and its reading shows 2000 MiB in use, so `R` = 1000 MiB, carried to
//! every slot, and `H(k)` = 2000 MiB for the first 15 slots and 1000 MiB after.

use std::cell::{Cell, RefCell};
use std::collections::BTreeMap;
use std::collections::BTreeSet;
use std::time::Duration;

use js_jobs::{
    AllocationRecord, Booked, Capacity, EndReason, JobEnd, JobId, JobState, NewJob, Output,
};
use js_registry::Placer;
use js_sizing::MEMORY_SLOTS;
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, ManualClock, Resources, Shape, Timestamp};

use crate::curves::{CurveSettings, MemoryCurveHosts};
use crate::engine::jobs::{JobHosts, JobStarts, NoStarts, OpenHost, PassMetrics};
use crate::engine::rig::{Tables, at, capped_shape, host, unswapped_shape};
use crate::place::SchedPlacer;
use crate::sizes::curve_rig::{
    booking, capture_debug_targets, queued_of, spec_of_class, teach_memory,
};
use crate::sizes::{Curves, JobSizes};

/// The farm time of the passes, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// What a running job of `fall` books flat: its 2000 MiB with the margin of the flat memory
/// booking.
const FLAT: u64 = 2_528 * MIB;

/// What a queued job of `fall` books: its sized booking of 2528 MiB, rounded up to 256 MiB.
const QUEUED: u64 = 2_560 * MIB;

/// What a new job of `fall` is charged for its first ten slots: what its runs held, 2000 MiB.
const TOP: u64 = 2_000 * MIB;

/// What a job of `fall` 20 s old or more is charged while its runs still ran: what they held,
/// 500 MiB.
const TAIL: u64 = 500 * MIB;

/// A charge of `parts` in order, each `(slots, bytes)`, to the [`MEMORY_SLOTS`] slots ahead (the
/// rest 0).
fn row(parts: &[(usize, u64)]) -> Vec<u64> {
    let mut row: Vec<u64> = parts
        .iter()
        .flat_map(|&(slots, bytes)| std::iter::repeat_n(bytes, slots))
        .collect();
    row.resize(MEMORY_SLOTS, 0);
    row
}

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
/// memory runs, so its memory curve is charged (counted among the memory curve classes), and its
/// mean charge is [`TOP`] for 10 slots, [`TAIL`] for 20 and 0 after for a new job, and [`TAIL`]
/// for 15 slots and 0 after for one 30 s old; a job 30 s old that reports holding 1000 MiB is
/// charged that for the 15 slots its runs still ran, above their [`TAIL`], and nothing after; a
/// job 70 s old, older than every run, has no mean row. Its remaining charge (what a job on a
/// host is charged) is the same row in each case, its runs holding least last, and `None` at 70 s.
/// Catches a class built here that books flat, or figures these tests derive their capacities
/// from that the mean charge does not give.
#[test]
fn the_class_of_these_tests_is_charged_by_its_runs_slot_by_slot() {
    let tables = Tables::new();
    let (placer, _) = placer_in(named(&["a"]));
    teach_fall(&placer, &tables);
    let record = queued_of(&tables, "probe", "fall");
    let key = JobSizes::key_of(&record);
    let curve = placer
        .engine()
        .sizes()
        .memory_charge_of(&key, FLAT, at(NOW_MS))
        .unwrap();
    assert_eq!(
        curve.mean_charge(0, None),
        Some(row(&[(10, TOP), (20, TAIL)]))
    );
    assert_eq!(curve.mean_charge(30_000, None), Some(row(&[(15, TAIL)])));
    let held = Some(1_000 * MIB);
    assert_eq!(
        curve.mean_charge(30_000, held),
        Some(row(&[(15, 1_000 * MIB)]))
    );
    assert_eq!(curve.mean_charge(70_000, None), None);
    assert_eq!(
        curve.remaining_charge(0, None),
        Some(row(&[(10, TOP), (20, TAIL)]))
    );
    assert_eq!(
        curve.remaining_charge(30_000, None),
        Some(row(&[(15, TAIL)]))
    );
    assert_eq!(
        curve.remaining_charge(30_000, held),
        Some(row(&[(15, 1_000 * MIB)]))
    );
    assert_eq!(curve.remaining_charge(70_000, None), None);
    let view = placer.curve_view().unwrap();
    assert_eq!(view.memory_curve_classes, 1);
    assert_eq!(view.memory_flat_classes, 0);
}

/// Asserts the commit capacity of a named host that has a fresh reading: with 6000 MiB bookable,
/// two running jobs that book 5056 MiB flat and a charge `H` of 2000 MiB for their first 15
/// slots, a queued job booking 2560 MiB is placed although the flat bookings (7616 MiB) are above
/// 6000 MiB (it fits at every slot: 2000 + 2000 = 4000 MiB at the first, the fullest); its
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

/// Asserts that a second placement of one pass on a judged host is tested at the first's charge
/// at every slot: with `H` of 2000 MiB for 15 slots, and two jobs queued, each tested at 2000 MiB
/// for 10 slots, 500 MiB for 20 and nothing after (its mean row; the first placement, once placed,
/// is added to `H` by its remaining row from age 0, the same figures), the host's charge at the
/// first slot is, with the first placement, 2000 + 2000 = 4000 MiB and the second needs
/// 4000 + 2000 = 6000 MiB there
/// (the fullest slot: 2500 + 500 = 3000 MiB at the 11th, 2000 MiB at the 16th). A host of 6000
/// MiB takes both and one of 5999 MiB takes the first only. The second stays queued with no
/// allocation, the host is refused as `memory-curve` with the figures `counted 4000MiB + new
/// 2000MiB > limit 5999MiB` (the host's charge with the first placement, the second's charge at
/// that slot and the host's own memory), and no write failed: the engine never chose it, so the
/// store never refused it.
/// Catches a second placement tested without the first's charge, tested by the flat sum alone
/// (its 7616 MiB would refuse both), or chosen and then refused by the store.
#[test]
fn a_second_placement_in_a_pass_is_tested_at_the_first_ones_remaining_charge() {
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
        let figures = "counted 4000MiB + new 2000MiB > limit 5999MiB";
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

/// Asserts a reading that fills the host at its first slot: with 6000 MiB bookable, a reading of
/// 4000 MiB makes `H` 4000 MiB at the first slot (`R` = 4000 - 1000 = 3000 MiB), where the queued
/// job's 2000 MiB just fit (6000 MiB, exactly) and it is placed; at 4001 MiB, or 20 000 MiB (far
/// above what the host can book), it does not fit: it stays queued with no allocation, the host
/// is refused as `memory-curve` with `H` at that slot as the counted figure, 2000 MiB as the new
/// charge and 6000 MiB as the limit, and no write failed. The memory capacity handed to the store
/// is lifted in all three, the walk having judged it.
/// Catches a host that takes a job though its charge fills it, a boundary read off by one, and a
/// refusal that does not name the slot it found full.
#[test]
fn a_host_whose_reading_fills_its_first_slot_takes_nothing() {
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
        let figures = format!("counted {used}MiB + new 2000MiB > limit 6000MiB");
        assert!(said.contains(&figures), "{said}");
    }
}

/// Asserts that the memory cap and the swap are read at each pass from what the host's last
/// hello reported, with no restart of the placer: host `a`, its agent reporting no cap, keeps the
/// flat test (with 6000 MiB bookable the flat sum, 7616 MiB, refuses the job as `booked-memory`
/// and the capacity handed is the store's 6000 MiB); once its agent says hello again with a cap of
/// its 256 GiB and a swap with zswap on (an agent update), the next pass judges it by curve and
/// places the first job (`H` of 2000 MiB plus its 2000 MiB fit 5999 MiB) with the memory of the
/// capacity lifted, and not the second (4000 + 2000 = 6000 MiB > 5999 MiB under the charge of the
/// first placement, which takes both at 6000 MiB); and once a hello reports no cap again, the pass after keeps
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
/// the compressor `true` is charged by the mean charge and takes the queued job with 6000 MiB
/// bookable (`H` of 2000 MiB plus 2000 MiB), its memory lifted from the capacity handed; reporting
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
/// curve host books memory by curve), 6000 MiB bookable and `H` of 2000 MiB, the job is placed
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

/// Asserts that a named host whose reading is too old keeps the flat test: heard with a reading
/// and walked 15 000 ms later, the reading is fresh and the host is judged (the job is placed on
/// 6000 MiB, the capacity handed has its memory lifted); walked 15 001 ms later it is not (the flat sum
/// refuses the job as `booked-memory`, the job stays queued and the capacity handed is the
/// store's 6000 MiB).
/// Catches a stale reading taken into a charge, and a fresh one left out at its limit.
#[test]
fn a_named_host_with_a_reading_past_the_fresh_limit_keeps_the_flat_test() {
    for (later_ms, fresh) in [(15_000, true), (15_001, false)] {
        let (placer, clock, tables) = crowded(named(&["a"]), 1);
        placer.heard(&host("a"), Some(&reading(2_000)));
        clock.set(Timestamp::from_millis(NOW_MS + later_ms));
        let told = Told::default();
        let sinks: (&dyn JobStarts, &dyn PassMetrics) = (&NoStarts, &told);
        let done = pass((&placer, &tables), (offering(6_000), None), sinks);
        assert_eq!(done, if fresh { jobs(&["next-1"]) } else { Vec::new() });
        let refused = if fresh {
            Vec::new()
        } else {
            vec![(host("a"), "booked-memory")]
        };
        assert_eq!(told.refusals(), refused, "{later_ms}");
        let capacity = handed(&placer, 6_000);
        assert_eq!(
            capacity.memory_bytes,
            if fresh { u64::MAX } else { 6_000 * MIB }
        );
    }
}
