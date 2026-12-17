//! What the walk does with a host's memory charge slot by slot under `--placement-curves on` on the
//! hosts that book memory by curve (every curve host, or those `--memory-curve-hosts` names) and
//! whose agent reports a swap behind its jobs: the charge each running job is booked at each
//! slot ahead over the rest of its life (`docs/design/memory-host-charge.md`), what it lets a queued job do beside it, and
//! which hosts it judges. Every walk is a whole walk over open hosts at a farm time the test sets,
//! as the memory shadow's tests make it. The helpers here (`world`, `walk`, `running`, `hear`,
//! `charge`, ...) are the rig of the other memory tests.
//!
//! Four classes are taught 24 runs each (16 scored), as one second a point of memory in MiB:
//! - `compile` holds 10 GiB for 20 s, then 1 GiB to its 60th second (its peak is early);
//! - `link` holds 1 GiB for 40 s, then 10 GiB to its 60th second (its peak is late);
//! - `spike` holds 1 GiB for 20 s, 10 GiB for the next 10 s, then 1 GiB to its 100th second;
//! - `short` holds 2 GiB for 20 s, so its curve is flat: its mean row is 2 GiB for its first 10
//!   slots.
//!
//! Every class is charged from its first kept run, whatever the six memory checks measure. A job of
//! `compile`, `link` or `spike` books 12.25 GiB flat. All 24 runs of a class are alike, so at each
//! slot ahead a running job is charged what its class held at the ages it will be at there (the
//! larger of the two a slot covers), with no margin, and nothing once every run had ended: a
//! running job of `compile` 30 s old is charged 1 GiB for its next 15 slots and nothing after, a
//! new one 10 GiB for 10 slots, 1 GiB for 20 and nothing after, and a running job of `link` 10 s
//! old 1 GiB for its next 15 slots and 10 GiB for the 10 after. A queued job is tested by the row it
//! is charged once placed (its remaining row from age 0), and a reading is netted by what its
//! class held at its age (its mean row). The tests give a
//! charge as its slots by `row`.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord, Needs};
use js_sched::RefusalKind;
use js_sizing::MEMORY_SLOTS;
use js_types::sched::usage::NodeLoad;
use js_types::sched::{LeaseId as SchedLeaseId, LeaseKind, Resources as SchedResources, WorkKey};
use js_types::{HostId, Resources, Shape};

use super::super::curve_room::LiveJob;
use super::super::{Placed, recovered_as};
use super::HostCharge;
use crate::curves::{CurveHosts, CurveSettings, MemoryCurveHosts};
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{queued_of, teach_memory};
use crate::sizes::{Curves, JobSizes, class_name};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the room holds host `a` to.
const ROOM: u64 = 20 * GIB;

/// The memory the scheduler's hosts have unless a test says less.
const BIG: u64 = 256 * GIB;

/// A charge given as runs of slots, `(slots, bytes)` each, in order, with 0 from there to the last
/// of the [`MEMORY_SLOTS`] slots.
fn row(parts: &[(usize, u64)]) -> Vec<u64> {
    let mut slots: Vec<u64> = parts
        .iter()
        .flat_map(|&(count, bytes)| std::iter::repeat_n(bytes, count))
        .collect();
    assert!(slots.len() <= MEMORY_SLOTS);
    slots.resize(MEMORY_SLOTS, 0);
    slots
}

/// A host of 88 cores and `memory_bytes`, whose agent reports it as the cap of its jobs.
fn shape(memory_bytes: u64) -> Shape {
    capped_shape(88_000, memory_bytes)
}

/// The settings that name `hosts` for memory and leave the rest as they are by default.
pub(super) fn naming(hosts: &[&str]) -> CurveSettings {
    let named: BTreeSet<HostId> = hosts.iter().map(|name| host(name)).collect();
    CurveSettings {
        memory_hosts: MemoryCurveHosts::new(named),
        ..CurveSettings::default()
    }
}

/// Teaches the engine's history the four classes, 24 runs each.
fn teach(engine: &mut Engine, tables: &Tables) {
    let compile = [vec![10_240; 20], vec![1_024; 40]].concat();
    let link = [vec![1_024; 40], vec![10_240; 20]].concat();
    let spike = [vec![1_024; 20], vec![10_240; 10], vec![1_024; 70]].concat();
    teach_memory(engine.sizes(), tables, ("compile", 24), &compile);
    teach_memory(engine.sizes(), tables, ("link", 24), &link);
    teach_memory(engine.sizes(), tables, ("spike", 24), &spike);
    teach_memory(engine.sizes(), tables, ("short", 24), &[2_048; 20]);
}

/// An engine in mode `curves` with `curve`, over the hosts `names` of `memory_bytes` each, taught
/// the four classes.
pub(super) fn world(
    (curves, curve): (Curves, CurveSettings),
    names: &[&str],
    memory_bytes: u64,
) -> (Engine, Tables) {
    let settings = Settings {
        curves,
        ..Settings::default()
    };
    let mut engine = Engine::build(settings, at(0)).with_curve_settings(curve);
    for name in names {
        engine.host_up(&host(name), &shape(memory_bytes), at(0));
    }
    let tables = Tables::new();
    teach(&mut engine, &tables);
    (engine, tables)
}

/// What a job of `class` books flat on a host of `memory_bytes`: the memory the walk gives a
/// queued job of the class when no memory curve is judged.
pub(super) fn flat_of(class: &str, memory_bytes: u64) -> u64 {
    let (mut engine, tables) = world(
        (Curves::Off, CurveSettings::default()),
        &["a"],
        memory_bytes,
    );
    let probe = queued_of(&tables, "probe", class);
    let open = open_of(&[("a", None)]);
    let decided = walk(&mut engine, &[probe], &open, &[], NOW_MS);
    memory_of(decided[0].2)
}

/// The memory `booked` books.
pub(super) fn memory_of(booked: Booked) -> u64 {
    match booked {
        Booked::Shape { memory_bytes, .. } => memory_bytes,
        Booked::WholeHost => 0,
    }
}

/// The hosts of `offers`, each held to the memory it names (`None`: to no capacity at all).
pub(super) fn open_of(offers: &[(&str, Option<u64>)]) -> BTreeMap<HostId, OpenHost> {
    let offer = |memory: &Option<u64>| OpenHost {
        capacity: memory.map(|memory_bytes| Capacity {
            cpu_millis: 88_000,
            memory_bytes,
            disk_bytes: 0,
            accelerators: 0,
            open_files: None,
        }),
        ..OpenHost::default()
    };
    let hosts = offers
        .iter()
        .map(|(name, memory)| (host(name), offer(memory)));
    hosts.collect()
}

/// A reading numbered `seq` that shows `used` bytes of memory in use.
fn reading(seq: u64, used: u64) -> NodeLoad {
    NodeLoad {
        seq,
        mono_usec: seq * 5_000_000,
        memory_working_set_bytes: used,
        ..NodeLoad::default()
    }
}

/// Host `on` is heard at `at_ms` with reading `seq` showing `used`.
pub(super) fn hear(engine: &mut Engine, on: &str, (seq, used): (u64, u64), at_ms: u64) {
    engine.heard(&host(on), Some(&reading(seq, used)), at(at_ms));
}

/// The job `name` booking `flat` of memory, live on `on` as the pass holds it: of `class` (`None`:
/// it named its memory) and `age_ms` old at [`NOW_MS`] (`None`: not started). What it books.
pub(super) fn running(
    engine: &mut Engine,
    (on, name): (&str, &str),
    (class, flat): (Option<&JobRecord>, u64),
    age_ms: Option<u64>,
) -> Booked {
    let (job, on) = (JobId::parse(name).unwrap(), host(on));
    let booked = Booked::Shape {
        cpu_millis: 1_000,
        memory_bytes: flat,
        disk_bytes: 0,
        accelerators: 0,
        open_files: 0,
    };
    engine.take_job(&job, &on, booked, Vec::new(), false);
    let mut bits = [0u8; 16];
    bits[..name.len()].copy_from_slice(name.as_bytes());
    let held = LiveJob {
        allocation: AllocationId::from_bits(bits),
        host: on,
        flat_millis: 1_000,
        memory_bytes: flat,
        key: None,
        kind: None,
        memory_key: class.map(JobSizes::key_of),
        memory_class: class.map(class_name),
        mean_keys: class.map(JobSizes::mean_keys_of),
        started_ms: age_ms.map(|age| NOW_MS - age),
    };
    engine.book.live.insert(job, held);
    booked
}

/// A lease that is no job on `on`, `memory` of flat memory, as the scheduler holds an action
/// lease it was handed.
fn take_action(engine: &mut Engine, on: &str, (name, memory): (&str, u64)) {
    let placed = Placed {
        lease: SchedLeaseId::new(0, engine.taken),
        operation: engine.sched.next_operation(),
    };
    engine.taken = engine.taken.saturating_add(1);
    let booked = (SchedResources::new(1_000, memory), false);
    let key = (WorkKey::new("action", name), LeaseKind::Action);
    let recovered = recovered_as(placed, &host(on), key, booked);
    assert!(engine.sched.take_in(recovered));
}

/// Walks `queued` over `open` at `now_ms`, its room holding `booked` (host and booking of each):
/// where each job was placed and what it books.
pub(super) fn walk(
    engine: &mut Engine,
    queued: &[JobRecord],
    open: &BTreeMap<HostId, OpenHost>,
    booked: &[(&str, Booked)],
    now_ms: u64,
) -> Vec<(JobId, HostId, Booked)> {
    let mut room = Room::of(open, &[]);
    booked
        .iter()
        .for_each(|(on, booked)| room.add(&host(on), *booked));
    engine.set_room(room);
    let (decided, _) = engine.walk_jobs(queued, open, at(now_ms));
    let placed = decided.into_iter();
    placed
        .map(|(job, on, booked, _)| (job, on, booked))
        .collect()
}

/// Each placement as `job@host`, in the order the walk made them.
pub(super) fn placed_on(decided: &[(JobId, HostId, Booked)]) -> Vec<String> {
    let line = |(job, on, _): &(JobId, HostId, Booked)| format!("{job}@{on}");
    decided.iter().map(line).collect()
}

/// The charge of host `on` as the last walk found it.
pub(super) fn charge(engine: &Engine, on: &str) -> Option<HostCharge> {
    engine.remaining.charges.get(&host(on)).cloned()
}

/// A refusal as the job refused, what the host counted, what the job added and the limit.
pub(super) type Figures = (String, u64, u64, u64);

/// The `memory-curve` refusal the walks since the last call booked for `on`: the job, what the
/// host counted, what the job added and the limit.
pub(super) fn memory_refusal(engine: &mut Engine, on: &str) -> Option<Figures> {
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host(on), RefusalKind::MemoryCurve)?;
    Some((job.to_string(), figures.counted, figures.new, figures.limit))
}

/// A host `a` held to [`ROOM`], whose scheduler has [`BIG`], named for memory, running one job of
/// a class `age_ms` old that books its class's flat memory, and heard 1 s before the walk to show
/// `used` in use.
struct Scene {
    engine: Engine,
    tables: Tables,
    flat: u64,
    open: BTreeMap<HostId, OpenHost>,
    booked: Vec<(&'static str, Booked)>,
}

impl Scene {
    /// The scene of the job of `class` `age_ms` old, under `curves`, with a reading of `used`.
    fn new(curves: Curves, (class, age_ms): (&str, u64), used: u64) -> Self {
        let (mut engine, tables) = world((curves, naming(&["a"])), &["a"], BIG);
        let flat = flat_of(class, BIG);
        let model = queued_of(&tables, "model", class);
        let held = (Some(&model), flat);
        let booked = running(&mut engine, ("a", "run-1"), held, Some(age_ms));
        hear(&mut engine, "a", (1, used), NOW_MS - 1_000);
        Self {
            engine,
            tables,
            flat,
            open: open_of(&[("a", Some(ROOM))]),
            booked: vec![("a", booked)],
        }
    }

    /// The queued job `id` of `class`.
    fn queue(&self, id: &str, class: &str) -> JobRecord {
        queued_of(&self.tables, id, class)
    }

    /// Walks `queued` at `now_ms`.
    fn walk(&mut self, queued: &[JobRecord], now_ms: u64) -> Vec<(JobId, HostId, Booked)> {
        walk(&mut self.engine, queued, &self.open, &self.booked, now_ms)
    }
}

/// Asserts the rig of these tests: the three shaped classes and `short`, whose memory has no
/// shape, are charged from their first kept run by their mean row, and a class with no profile
/// has none. A job of `compile` new is charged 10 GiB for 10 slots and 1 GiB for 20; 30 s old,
/// 1 GiB for 15 slots; 58 s old, 1 GiB at slot 0 alone; a job of `link` 50 s old, 10 GiB for 5
/// slots; a job of `spike` 20 s old, 10 GiB for 5 slots then 1 GiB for 35; a job of `short` 10 s
/// old, 2 GiB for 5 slots. Each row is nothing from the slot every kept run had ended, with no
/// margin and no flat booking anywhere, and a job of `compile` 60 s old, which has outlived every
/// kept run, has no mean row (`None`). Catches a test class that books a flat line where a curve
/// is read, a class held to a gate on its checks, a margin left in the charge, and a class with
/// no profile charged a curve.
#[test]
fn every_class_with_a_kept_run_is_charged_its_mean_row_from_its_first_kept_run() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let flat = flat_of("compile", BIG);
    let now = at(NOW_MS);
    let mut curve_at = |class: &str, flat: u64| {
        let key = JobSizes::key_of(&queued_of(&tables, &format!("probe-{class}"), class));
        engine.sizes().memory_charge_of(&key, flat, now)
    };
    let compile = curve_at("compile", flat).unwrap();
    let new = row(&[(10, 10 * GIB), (20, GIB)]);
    assert_eq!(compile.mean_charge(0, None), Some(new));
    assert_eq!(compile.mean_charge(30_000, None), Some(row(&[(15, GIB)])));
    assert_eq!(compile.mean_charge(58_000, None), Some(row(&[(1, GIB)])));
    assert_eq!(compile.mean_charge(60_000, None), None);
    let link = curve_at("link", flat).unwrap();
    let late = link.mean_charge(50_000, None);
    assert_eq!(late, Some(row(&[(5, 10 * GIB)])));
    let spike = curve_at("spike", flat).unwrap();
    let rising = row(&[(5, 10 * GIB), (35, GIB)]);
    assert_eq!(spike.mean_charge(20_000, None), Some(rising));
    let short_flat = flat_of("short", BIG);
    let short = curve_at("short", short_flat).unwrap();
    assert_eq!(short.mean_charge(10_000, None), Some(row(&[(5, 2 * GIB)])));
    assert_eq!(curve_at("untaught", flat), None);
}

/// Asserts a job past its peak: a job of `compile` 30 s old (its peak ended at 20 s), read at
/// the 1 GiB it holds, is charged 1 GiB for its next 15 slots, not its 12.25 GiB flat booking, so
/// a queued job of `compile` fits beside it on a host held to 20 GiB and is placed on `a`, booked
/// flat, where the flat booking (12.25 GiB and 12.25 GiB) queues it under `shadow`. The host's
/// charge is then, slot by slot, the running job's 1 GiB for 15 slots plus the placed job's
/// remaining row from age 0 (10 GiB for 10 slots, 1 GiB for 20, as its peak is first): 11 GiB for 10 slots, 2 GiB for 5 and 1 GiB
/// for 15. A second queued job is refused as `memory-curve` at slot 0, the first slot over (11 GiB
/// counted, 10 GiB new, 20 GiB the limit), while `shadow` refuses the first by the flat bookings
/// (12.25 GiB counted), and the job behind it, the same size, is not offered the host. Catches a
/// running job held at its flat booking to its end, a placement booked by its row, and a walk
/// whose placements are not counted in the room.
#[test]
fn a_job_past_its_peak_is_charged_less_than_flat_and_a_queued_job_fits_beside_it() {
    let mut on = Scene::new(Curves::On, ("compile", 30_000), GIB);
    let flat = on.flat;
    let queued = [on.queue("c-1", "compile"), on.queue("c-2", "compile")];
    let placed = on.walk(&queued, NOW_MS);
    assert_eq!(placed_on(&placed), ["c-1@a"]);
    assert_eq!(memory_of(placed[0].2), flat);
    let held = HostCharge {
        jobs: row(&[(10, 11 * GIB), (5, 2 * GIB), (15, GIB)]),
        leases: 0,
        residual: 0,
        limit: ROOM,
    };
    assert_eq!(charge(&on.engine, "a"), Some(held));
    assert_eq!(
        memory_refusal(&mut on.engine, "a"),
        Some(("c-2".to_owned(), 11 * GIB, 10 * GIB, ROOM))
    );

    let mut shadow = Scene::new(Curves::Shadow, ("compile", 30_000), GIB);
    let queued = [
        shadow.queue("c-1", "compile"),
        shadow.queue("c-2", "compile"),
    ];
    assert!(shadow.walk(&queued, NOW_MS).is_empty());
    let refused = shadow.engine.take_refused();
    assert_eq!(refused.count(&host("a"), RefusalKind::BookedMemory), 1);
    assert_eq!(refused.count(&host("a"), RefusalKind::MemoryCurve), 0);
    let (job, figures) = refused
        .latest(&host("a"), RefusalKind::BookedMemory)
        .unwrap();
    assert_eq!(job.to_string(), "c-1");
    assert_eq!(
        (figures.counted, figures.new, figures.limit),
        (flat, flat, ROOM)
    );
}

/// Asserts a job before its peak: a job of `compile` 4 s old, read at the 10 GiB it holds, is
/// charged 10 GiB for its next 8 slots and 1 GiB for 20 more (the most it holds from each slot to
/// its end), so a queued job of `compile`, whose row holds 10 GiB from its first slot, fits
/// beside it exactly (20 GiB at slots 0 to 7, the limit) and is placed on `a`, and the host's
/// charge is the two rows added slot by slot (20 GiB for 8 slots, 11 GiB for 2, 2 GiB for 18, 1 GiB
/// for 2). A second queued job is refused as `memory-curve` at slot 0 with 20 GiB counted, its
/// 10 GiB new and 20 GiB the limit. Catches a charge read at the job's age alone, which would
/// charge the 1 GiB it holds later and place the second job, and a job that fills the host exactly
/// refused.
#[test]
fn a_job_before_its_peak_is_charged_its_peak_and_one_that_fills_the_host_exactly_fits() {
    let mut on = Scene::new(Curves::On, ("compile", 4_000), 10 * GIB);
    let queued = [on.queue("c-1", "compile"), on.queue("c-2", "compile")];
    let placed = on.walk(&queued, NOW_MS);
    assert_eq!(placed_on(&placed), ["c-1@a"]);
    let held = HostCharge {
        jobs: row(&[(8, 20 * GIB), (2, 11 * GIB), (18, 2 * GIB), (2, GIB)]),
        leases: 0,
        residual: 0,
        limit: ROOM,
    };
    assert_eq!(charge(&on.engine, "a"), Some(held));
    assert_eq!(
        memory_refusal(&mut on.engine, "a"),
        Some(("c-2".to_owned(), 20 * GIB, 10 * GIB, ROOM))
    );
}

/// Asserts that jobs whose peaks come at different ages share a host, which one remaining-peak
/// number could not tell: a job of `compile` 4 s old holds 10 GiB for 8 more slots and 1 GiB for
/// 20, and a queued job of `link` holds 1 GiB for its first 20 slots and 10 GiB for the next 10,
/// so on a host held to 20 GiB the two never hold their peaks together (11 GiB at slots 0 to 7,
/// 2 GiB at 8 to 19, 11 GiB at 20 to 27, 10 GiB at 28 and 29), which is what the `link` job's
/// row is tested against. The `link` job is placed on `a`, booked flat (12.25 GiB and
/// 12.25 GiB, which the flat booking would refuse), and the host's charge then counts it by its
/// remaining row from age 0, which is its mean row (1 GiB at its first 20 slots and its 10 GiB
/// peak at the 10 after, where it reaches it): the same 11, 2, 11 and 10 GiB the `link` job was
/// tested against. Catches a running job charged one remaining peak at every slot, which would
/// count the two peaks together and refuse the `link` job, and the `link` job charged its late
/// peak from its first slot once placed (20 GiB at slots 0 to 7).
#[test]
fn jobs_whose_peaks_come_at_different_ages_share_a_host() {
    let mut on = Scene::new(Curves::On, ("compile", 4_000), 10 * GIB);
    let queued = [on.queue("l-1", "link")];
    let placed = on.walk(&queued, NOW_MS);
    assert_eq!(placed_on(&placed), ["l-1@a"]);
    assert_eq!(memory_of(placed[0].2), on.flat);
    let held = HostCharge {
        jobs: row(&[(8, 11 * GIB), (12, 2 * GIB), (8, 11 * GIB), (2, 10 * GIB)]),
        leases: 0,
        residual: 0,
        limit: ROOM,
    };
    assert_eq!(charge(&on.engine, "a"), Some(held));
    assert_eq!(memory_refusal(&mut on.engine, "a"), None);
}

/// The walk of a queued job of `spike` over host `a`, held to 20 GiB, which runs a job of `spike`
/// 45 s old (its class peaks at 20 to 30 s, but the job runs at half its speed, so its own peak
/// is coming at 40 to 60 s) and whose last reading shows `used`:
/// the placements, the host's charge and the refusal of the queued job.
fn slow(used: u64) -> (Vec<String>, Option<HostCharge>, Option<Figures>) {
    let mut scene = Scene::new(Curves::On, ("spike", 45_000), used);
    let queued = [scene.queue("s-1", "spike")];
    let placed = scene.walk(&queued, NOW_MS);
    let charged = charge(&scene.engine, "a");
    (
        placed_on(&placed),
        charged,
        memory_refusal(&mut scene.engine, "a"),
    )
}

/// Asserts a slow job: a job of `spike` that runs at half its class's speed has its peak still
/// coming at 45 s, but its age puts it past the class's peak, so it is charged 1 GiB for its next
/// 28 slots (below the 10 GiB it will hold; the class's runs last 100 s and hold 1 GiB at each of
/// the ages those slots cover, and the 29th slot starts at 101 s, when every run had ended), and
/// while a reading shows it at 1 GiB a queued job of
/// `spike` is placed. Once a reading shows 11 GiB in use the 10 GiB beyond the job's 1 GiB are the
/// residual at every slot, and the next walk refuses the queued job as `memory-curve` at slot 10,
/// where its own class peaks (11 GiB counted, 10 GiB new, 20 GiB the limit; at slot 0 it still
/// fits at 12 GiB), and places nothing. Catches a reading's excess left out of the charge, which
/// would book the host below its memory until the job ends.
#[test]
fn a_slow_job_is_charged_below_its_coming_peak_and_the_next_walk_refuses_once_its_memory_rises() {
    let (placed, _, refused) = slow(GIB);
    assert_eq!(placed, ["s-1@a"]);
    assert_eq!(refused, None);

    let (placed, charged, refused) = slow(11 * GIB);
    assert!(placed.is_empty());
    let held = HostCharge {
        jobs: row(&[(28, GIB)]),
        leases: 0,
        residual: 10 * GIB,
        limit: ROOM,
    };
    assert_eq!(charged, Some(held));
    assert_eq!(refused, Some(("s-1".to_owned(), 11 * GIB, 10 * GIB, ROOM)));
}

/// Asserts the host's charge is `H = S + L + R` slot by slot: with a job of `compile` 30 s old, one
/// of `link` 10 s old and one of `spike` 45 s old on host `a`, `S` is the three remaining rows
/// added (the `compile` job's 1 GiB for 15 slots, the `link` job's 1 GiB for 15 and its 10 GiB
/// peak for the 10 after, where it reaches it, and the `spike` job's 1 GiB for 28: 3 GiB for 15
/// slots, then 11 GiB for 10, 1 GiB for 3 and nothing after), `L` is 0, and `R` is the
/// excess a reading shows beyond the jobs' own figures at their ages now (3 GiB, 1 GiB each):
/// 0 for a reading of 3 GiB and 2 GiB for one of 5 GiB. So `H(k)` is the sum plus the excess at
/// every slot and its fullest slot is 11 GiB plus the excess, where the sum of the jobs' peaks
/// would be 30 GiB. Catches a charge that counts every job's peak at every slot, or a job's later
/// peak from its first slot (12 GiB at the first 15), and a residual measured against the wrong
/// sum.
#[test]
fn the_charge_is_the_jobs_rows_plus_the_leases_and_the_excess_at_every_slot() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let flat = flat_of("compile", BIG);
    let mut booked = Vec::new();
    for (name, class, age_ms) in [
        ("run-1", "compile", 30_000),
        ("run-2", "link", 10_000),
        ("run-3", "spike", 45_000),
    ] {
        let model = queued_of(&tables, &format!("model-{name}"), class);
        let held = running(&mut engine, ("a", name), (Some(&model), flat), Some(age_ms));
        booked.push(("a", held));
    }
    let open = open_of(&[("a", Some(2 * ROOM))]);
    for (seq, excess) in [(1, 0), (2, 2 * GIB)] {
        hear(
            &mut engine,
            "a",
            (seq, 3 * GIB + excess),
            NOW_MS - 1_000 + seq,
        );
        assert!(walk(&mut engine, &[], &open, &booked, NOW_MS).is_empty());
        let held = charge(&engine, "a").unwrap();
        let sum = row(&[(15, 3 * GIB), (10, 11 * GIB), (3, GIB)]);
        let expected = HostCharge {
            jobs: sum.clone(),
            leases: 0,
            residual: excess,
            limit: 2 * ROOM,
        };
        assert_eq!(held, expected);
        for (slot, charged) in sum.iter().enumerate() {
            assert_eq!(held.held_at(slot), charged + excess, "slot {slot}");
        }
        assert_eq!(held.peak(), 11 * GIB + excess);
    }
}

/// Asserts a running job above its charge: a job of `compile` 30 s old is charged 1 GiB; a
/// reading that shows 11 GiB in use makes the residual 10 GiB, and the next queued job of
/// `compile` is refused as `memory-curve` at slot 0 (11 GiB counted, its 10 GiB new, 20 GiB the
/// limit) and placed nowhere, while the running job stays live in the engine and the scheduler
/// holds its lease. A later reading of 1 GiB, heard with the job 33 s old, takes the residual
/// back to 0 and the same job is placed. Catches a job stopped or dropped for exceeding its
/// charge, a residual that does not reach the next walk, and an excess kept after the reading
/// falls.
#[test]
fn a_job_above_its_profile_raises_the_charge_and_stays_live() {
    let mut scene = Scene::new(Curves::On, ("compile", 30_000), 11 * GIB);
    let queued = [scene.queue("c-1", "compile")];
    assert!(scene.walk(&queued, NOW_MS).is_empty());
    let held = HostCharge {
        jobs: row(&[(15, GIB)]),
        leases: 0,
        residual: 10 * GIB,
        limit: ROOM,
    };
    assert_eq!(charge(&scene.engine, "a"), Some(held));
    assert_eq!(
        memory_refusal(&mut scene.engine, "a"),
        Some(("c-1".to_owned(), 11 * GIB, 10 * GIB, ROOM))
    );
    let running = JobId::parse("run-1").unwrap();
    assert!(scene.engine.book.live.contains_key(&running));
    assert_eq!(scene.engine.sched().leases_held(), 1);

    hear(&mut scene.engine, "a", (2, GIB), NOW_MS + 2_000);
    let placed = scene.walk(&queued, NOW_MS + 3_000);
    assert_eq!(placed_on(&placed), ["c-1@a"]);
    assert_eq!(
        charge(&scene.engine, "a").map(|held| held.residual),
        Some(0)
    );
}

/// Asserts that a lease that is no job counts at its flat memory: an action lease of 10 GiB on
/// host `a`, beside a job of `compile` 30 s old, makes the host's charge `L = 10 GiB`, the job's
/// 1 GiB for 15 slots and no residual when the reading shows both; the next job of `compile` is
/// then refused as `memory-curve` at slot 0 (11 GiB counted, its 10 GiB new, 20 GiB the limit).
/// When the reading does not show the lease yet (it shows the job alone) the charge is the same,
/// `L` still counted and no residual below zero. A VM is not given to the scheduler here: the rig
/// takes action leases only, and the VM's booked memory reaches `L` by the same sum. Catches a
/// lease that is no job left out of the charge and one counted again in the residual.
#[test]
fn an_action_lease_counts_at_its_flat_memory() {
    for used in [GIB + 10 * GIB, GIB] {
        let mut scene = Scene::new(Curves::On, ("compile", 30_000), used);
        take_action(&mut scene.engine, "a", ("tool", 10 * GIB));
        let queued = [scene.queue("c-1", "compile")];
        assert!(scene.walk(&queued, NOW_MS).is_empty());
        let held = HostCharge {
            jobs: row(&[(15, GIB)]),
            leases: 10 * GIB,
            residual: 0,
            limit: ROOM,
        };
        assert_eq!(charge(&scene.engine, "a"), Some(held));
        assert_eq!(
            memory_refusal(&mut scene.engine, "a"),
            Some(("c-1".to_owned(), 11 * GIB, 10 * GIB, ROOM))
        );
    }
}

/// Asserts the stop level: a reading of host `a` at its schedulable memory (20 GiB) makes its
/// charge 20 GiB (the running job's 1 GiB and the rest as the residual), and every queued job is
/// refused as `memory-curve` at slot 0 with that counted, what it is charged there new and 20 GiB
/// the limit: a job of `compile` (10 GiB), a job of `short` (2 GiB) and a job that names its 1 GiB.
/// A reading above the memory (24 GiB) refuses the same, counting the reading. Catches a job a
/// full host still takes because it books little, and a limit that goes below zero.
#[test]
fn a_reading_at_the_memory_of_the_host_refuses_every_job() {
    let mut scene = Scene::new(Curves::On, ("compile", 30_000), ROOM);
    let named = scene.tables.share("n-1");
    let queued = [
        (scene.queue("c-1", "compile"), 10 * GIB),
        (named, GIB),
        (scene.queue("s-1", "short"), 2 * GIB),
    ];
    let full = HostCharge {
        jobs: row(&[(15, GIB)]),
        leases: 0,
        residual: ROOM - GIB,
        limit: ROOM,
    };
    for (job, new) in queued {
        let id = job.id.to_string();
        assert!(scene.walk(&[job], NOW_MS).is_empty());
        assert_eq!(charge(&scene.engine, "a"), Some(full.clone()));
        assert_eq!(
            memory_refusal(&mut scene.engine, "a"),
            Some((id, ROOM, new, ROOM))
        );
    }
    hear(&mut scene.engine, "a", (2, ROOM + 4 * GIB), NOW_MS - 500);
    let queued = [scene.queue("c-2", "compile")];
    assert!(scene.walk(&queued, NOW_MS).is_empty());
    assert_eq!(
        memory_refusal(&mut scene.engine, "a"),
        Some(("c-2".to_owned(), ROOM + 4 * GIB, 10 * GIB, ROOM))
    );
}

/// Asserts what a job's fresh report does to its charge and to the residual: a job of `compile` 30 s
/// old read at 3 GiB in use is charged 1 GiB at each of its 15 slots by its class and the other
/// 2 GiB are the residual; once its agent's beat on `a` reports it holding 3 GiB, 1 s old, it is
/// charged its 3 GiB for those 15 slots (the report carried only as far as its class's runs ran)
/// and the residual is 0. A report 15 000 ms old is still fresh and one 15 001 ms old is not, and a
/// report heard from another host is not its own: each leaves the charge as without a report.
/// Catches a report not read, one kept past its freshness, one taken from the wrong host, and one
/// carried beyond the job's class's runs.
#[test]
fn a_fresh_report_from_the_jobs_own_host_raises_its_charge_and_nothing_else_does() {
    let mut scene = Scene::new(Curves::On, ("compile", 30_000), 3 * GIB);
    let unreported = HostCharge {
        jobs: row(&[(15, GIB)]),
        leases: 0,
        residual: 2 * GIB,
        limit: ROOM,
    };
    let reported = HostCharge {
        jobs: row(&[(15, 3 * GIB)]),
        leases: 0,
        residual: 0,
        limit: ROOM,
    };
    let mut charged_after = |on: &str, heard_ms: u64| {
        let memory = BTreeMap::from([("run-1".to_owned(), 3 * GIB)]);
        scene
            .engine
            .jobs_memory_heard(&host(on), &memory, at(heard_ms));
        assert!(scene.walk(&[], NOW_MS).is_empty());
        charge(&scene.engine, "a")
    };
    assert_eq!(charged_after("b", NOW_MS - 1_000), Some(unreported.clone()));
    assert_eq!(charged_after("a", NOW_MS - 1_000), Some(reported.clone()));
    assert_eq!(charged_after("a", NOW_MS - 15_000), Some(reported));
    assert_eq!(charged_after("a", NOW_MS - 15_001), Some(unreported));
}

/// Asserts which jobs a reading is netted of: a reading of 2 GiB heard 1 s before the walk shows
/// no memory of a job of `compile` that started 500 ms before the walk (after the reading), so the
/// residual is the whole 2 GiB; one that started 2 s before the walk (before the reading) is
/// netted of its mean row now (10 GiB, its class's peak, which is above the reading), so the
/// residual is 0 and never below it. Catches a job started after the reading netted from it, which
/// would hide the memory the reading shows, and a residual below zero.
#[test]
fn a_job_started_after_the_reading_is_not_netted_from_it() {
    for (age_ms, residual) in [(500, 2 * GIB), (2_000, 0)] {
        let mut scene = Scene::new(Curves::On, ("compile", age_ms), 2 * GIB);
        assert!(scene.walk(&[], NOW_MS).is_empty());
        let found = charge(&scene.engine, "a").map(|held| held.residual);
        assert_eq!(found, Some(residual), "{age_ms}");
    }
}

/// The walk of two queued jobs of `compile` over hosts `a` and `b`, each held to 20 GiB, each
/// running a job of `compile` 30 s old and heard to show 1 GiB, under `curves`
/// and `curve`, with the reading of `a` heard at `heard_ms` and `a` held to `capacity_a`: where
/// each job was placed, and whether `a` and `b` have a charge.
fn canary(
    (curves, curve): (Curves, CurveSettings),
    (heard_ms, capacity_a): (u64, Option<u64>),
) -> (Vec<String>, (bool, bool)) {
    let (mut engine, tables) = world((curves, curve), &["a", "b"], BIG);
    let flat = flat_of("compile", BIG);
    let model = queued_of(&tables, "model", "compile");
    let mut booked = Vec::new();
    for name in ["a", "b"] {
        let job = format!("run-{name}");
        let held = running(
            &mut engine,
            (name, &job),
            (Some(&model), flat),
            Some(30_000),
        );
        booked.push((name, held));
    }
    hear(&mut engine, "a", (1, GIB), heard_ms);
    hear(&mut engine, "b", (1, GIB), NOW_MS - 1_000);
    let open = open_of(&[("a", capacity_a), ("b", Some(ROOM))]);
    let queued = [
        queued_of(&tables, "c-1", "compile"),
        queued_of(&tables, "c-2", "compile"),
    ];
    let placed = walk(&mut engine, &queued, &open, &booked, NOW_MS);
    let charges = (
        charge(&engine, "a").is_some(),
        charge(&engine, "b").is_some(),
    );
    (placed_on(&placed), charges)
}

/// Asserts which hosts are judged: with host `a` named for memory under `on` and a reading of it
/// 1 s old, a queued job of `compile` is placed on `a` beside the running job (the charge fits it)
/// and the second is refused there; naming `b` instead places the first job on `b` and none on
/// `a`; and every host with a reading and a capacity has a charge whether it is named or not. With
/// no host named, both hosts are judged, so the second job is placed on the host the first did not
/// fill, and the two hosts hold one job each. Catches a judgement that reaches a host not named,
/// one that reaches none, and an absent list that judges no host.
#[test]
fn only_the_named_host_is_judged_by_its_charge() {
    let fresh = (NOW_MS - 1_000, Some(ROOM));
    let both = (true, true);
    let (placed, charges) = canary((Curves::On, naming(&["a"])), fresh);
    assert_eq!((placed, charges), (vec!["c-1@a".to_owned()], both));
    let (placed, charges) = canary((Curves::On, naming(&["b"])), fresh);
    assert_eq!((placed, charges), (vec!["c-1@b".to_owned()], both));

    let (placed, charges) = canary((Curves::On, CurveSettings::default()), fresh);
    assert_eq!(charges, both);
    assert_eq!(placed.len(), 2);
    let hosts: BTreeSet<&str> = placed
        .iter()
        .map(|line| line.split('@').nth(1).unwrap())
        .collect();
    assert_eq!(hosts, BTreeSet::from(["a", "b"]));
}

/// Asserts what leaves a host on its flat booking: a host not named (another host named, or a
/// name that no host answers to), a named host that books no CPU by curve
/// (the curve hosts name `b` alone), and a named host under `shadow` and under `off` each place
/// nothing, as the flat bookings (12.25 GiB and 12.25 GiB on 20 GiB) leave no room. A named host
/// under `on` is judged by its last reading whether it is 15 s old (15 000 ms) or older (15 001
/// ms): the reading stands until a newer one comes, and the job is placed on it by its charge.
/// The host has a charge wherever it has a fresh reading and a capacity, under `shadow` as under
/// `on`, and under no mode `off`; under `shadow`, which judges no host, a reading 15 001 ms old
/// gives it none. Catches the judgement of a host the settings leave out, of a mode that only
/// watches, a judged host put back on the flat booking by a late reading, and a late reading taken
/// into the shadow's charge of a host the walk does not judge.
#[test]
fn a_host_not_named_or_not_booking_by_curve_is_booked_flat_and_a_late_reading_stands() {
    let fresh = (NOW_MS - 1_000, Some(ROOM));
    let flat_hosts = CurveSettings {
        hosts: CurveHosts::new(BTreeSet::from([host("b")])),
        ..naming(&["a"])
    };
    let none = (Vec::<String>::new(), (true, true));
    for (label, curves, curve) in [
        ("another host", Curves::On, naming(&["z"])),
        ("not a curve host", Curves::On, flat_hosts),
        ("shadow", Curves::Shadow, naming(&["a"])),
    ] {
        assert_eq!(canary((curves, curve), fresh), none, "{label}");
    }
    let off = canary((Curves::Off, naming(&["a"])), fresh);
    assert_eq!(off, (Vec::new(), (false, false)));
    let shadow = || (Curves::Shadow, naming(&["a"]));
    let edge = canary(shadow(), (NOW_MS - 15_000, Some(ROOM)));
    assert_eq!(edge, none);
    let late = canary(shadow(), (NOW_MS - 15_001, Some(ROOM)));
    assert_eq!(late, (Vec::new(), (false, true)));

    let on = || (Curves::On, naming(&["a"]));
    for heard_ms in [NOW_MS - 15_000, NOW_MS - 15_001] {
        let judged = canary(on(), (heard_ms, Some(ROOM)));
        assert_eq!(
            judged,
            (vec!["c-1@a".to_owned()], (true, true)),
            "{heard_ms}"
        );
    }
}

/// Asserts a host the room does not hold to a memory capacity: with no capacity offered for `a`,
/// it has no charge and no memory judgement, so both queued jobs are placed on it when only `a` is
/// named (the room does not limit it, and the flat bookings of `b` leave it no room). With no host
/// named, `b` is judged too and has its charge while `a` has none, and both jobs are placed.
/// Catches a charge made for a host with no capacity to hold it to.
#[test]
fn a_named_host_with_no_capacity_has_no_charge() {
    let unheld = (NOW_MS - 1_000, None);
    let (placed, charges) = canary((Curves::On, naming(&["a"])), unheld);
    assert_eq!(placed, ["c-1@a", "c-2@a"]);
    assert_eq!(charges, (false, true));
    let (placed, charges) = canary((Curves::On, CurveSettings::default()), unheld);
    assert_eq!(placed.len(), 2);
    assert_eq!(charges, (false, true));
}

/// The walk of a queue of five jobs of four classes over hosts `a` and `b`, each held to 40 GiB
/// and running a job (of `compile` and of `link`) and heard to show 1 GiB, under
/// `on` with `curve`:
/// each placement as job, host and flat memory.
fn queue_under(curve: CurveSettings) -> Vec<(String, String, u64)> {
    let (mut engine, tables) = world((Curves::On, curve), &["a", "b"], BIG);
    let flat = flat_of("compile", BIG);
    let mut booked = Vec::new();
    for (name, job, class, age_ms) in [
        ("a", "run-a", "compile", 30_000),
        ("b", "run-b", "link", 10_000),
    ] {
        let model = queued_of(&tables, &format!("model-{name}"), class);
        let held = running(&mut engine, (name, job), (Some(&model), flat), Some(age_ms));
        booked.push((name, held));
        hear(&mut engine, name, (1, GIB), NOW_MS - 1_000);
    }
    let open = open_of(&[("a", Some(2 * ROOM)), ("b", Some(2 * ROOM))]);
    let queued = [
        queued_of(&tables, "c-1", "compile"),
        queued_of(&tables, "l-1", "link"),
        queued_of(&tables, "p-1", "spike"),
        queued_of(&tables, "h-1", "short"),
        queued_of(&tables, "c-2", "compile"),
    ];
    let placed = walk(&mut engine, &queued, &open, &booked, NOW_MS);
    let line = |(job, on, booked): (JobId, HostId, Booked)| {
        (job.to_string(), on.to_string(), memory_of(booked))
    };
    placed.into_iter().map(line).collect()
}

/// Asserts that an absent memory host list is every host: with `memory_hosts` absent, with the
/// curve hosts named and no memory host, and with both hosts named for memory, the queue of five
/// jobs is placed job for job as with the default settings, each on the same host with the same
/// flat booking, and the queue is not empty. Catches an absent list that judges fewer hosts than
/// naming every one.
#[test]
fn with_no_memory_host_every_curve_host_is_judged_as_when_all_are_named() {
    let base = queue_under(CurveSettings::default());
    assert!(!base.is_empty());
    let named = CurveHosts::new(BTreeSet::from([host("a"), host("b")]));
    let curve_hosts = CurveSettings {
        hosts: named,
        ..CurveSettings::default()
    };
    assert_eq!(queue_under(curve_hosts), base);
    assert_eq!(queue_under(naming(&["a", "b"])), base);
}

/// The walk of two queued jobs of `compile` over hosts `a` and `b`, each of 16 GiB at the
/// scheduler and held to 40 GiB by the room, each running a job of `compile` 30 s old (12.25 GiB
/// booked) and heard to show 1 GiB, under `on` with `curve`: the placements, and
/// what the scheduler refused of `a` and of `b` for memory (its booked-memory guard and its
/// predicted-memory test).
fn squeeze(curve: CurveSettings) -> (Vec<String>, (u64, u64)) {
    let (mut engine, tables) = world((Curves::On, curve), &["a", "b"], 16 * GIB);
    let flat = flat_of("compile", 16 * GIB);
    let mut booked = Vec::new();
    for name in ["a", "b"] {
        let job = format!("run-{name}");
        let model = queued_of(&tables, &format!("model-{name}"), "compile");
        let held = running(
            &mut engine,
            (name, &job),
            (Some(&model), flat),
            Some(30_000),
        );
        booked.push((name, held));
        hear(&mut engine, name, (1, GIB), NOW_MS - 1_000);
    }
    let open = open_of(&[("a", Some(40 * GIB)), ("b", Some(40 * GIB))]);
    let queued = [
        queued_of(&tables, "c-1", "compile"),
        queued_of(&tables, "c-2", "compile"),
    ];
    let placed = walk(&mut engine, &queued, &open, &booked, NOW_MS);
    let refused = engine.take_refused();
    let by_scheduler = |name: &str| {
        let kinds = [RefusalKind::BookedMemory, RefusalKind::PredictedMemory];
        kinds
            .iter()
            .map(|kind| refused.count(&host(name), *kind))
            .sum::<u64>()
    };
    (placed_on(&placed), (by_scheduler("a"), by_scheduler("b")))
}

/// Asserts that the scheduler is told to leave a host's memory to the walk only for the hosts the
/// walk judges: on two hosts of 16 GiB at the scheduler, each running a job that books 12.25 GiB,
/// with the room holding each to 40 GiB, a queued job of `compile` that the scheduler's flat
/// memory guard would refuse on either host (24.5 GiB on 16 GiB) is placed on `a` when `a` is
/// named, both jobs of the walk with it, while `b`, not named, still refuses each for memory at
/// the scheduler. With no host named both hosts are judged: both jobs are placed and the
/// scheduler refuses neither host for memory. Catches a scheduler told to skip a host the walk
/// does not judge, and one never told.
#[test]
fn the_scheduler_leaves_memory_to_the_walk_only_on_the_hosts_the_walk_judges() {
    let (placed, (on_a, on_b)) = squeeze(naming(&["a"]));
    assert_eq!(placed, ["c-1@a", "c-2@a"]);
    assert_eq!((on_a, on_b > 0), (0, true));
    let (placed, refused) = squeeze(CurveSettings::default());
    assert_eq!(placed.len(), 2);
    assert_eq!(refused, (0, 0));
}

/// Asserts the jobs the charge counts as the pass holds them: on a host `a` named for memory, a
/// job of `compile` 30 s old (1 GiB), a job of `short` 10 s old (charged and seen at 2 GiB, below
/// its flat booking), a job that names its memory (1 GiB, 5 s old, charged and seen at 1 GiB) and
/// a job of `compile` placed and not started (10 GiB, and nothing seen of it in the reading) make
/// `S`, and a reading 512 MiB above what the started jobs show (4 GiB) makes the residual 512 MiB.
/// The charge by slot is the four jobs' charges added: the `compile` job's 1 GiB for 15 slots, the
/// `short` job's 2 GiB for 5, the named job's 1 GiB at every slot and the unstarted job's remaining row
/// from age 0 (10 GiB for 10 slots, 1 GiB for 20): 14 GiB for 5 slots, 12 GiB for 5, 3 GiB for 5,
/// 2 GiB for 15 and 1 GiB after. Catches a job with no class or no start dropped from the charge,
/// a flat-shaped class charged its flat booking while it holds less, and an unstarted job counted
/// in what the reading has seen.
#[test]
fn a_job_with_no_class_or_no_start_or_a_flat_shaped_class_is_charged_as_the_pass_holds_it() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let flat = flat_of("compile", BIG);
    let short_flat = flat_of("short", BIG);
    let compile = queued_of(&tables, "model-c", "compile");
    let short = queued_of(&tables, "model-s", "short");
    let jobs = [
        ("run-1", (Some(&compile), flat), Some(30_000)),
        ("run-2", (Some(&short), short_flat), Some(10_000)),
        ("run-3", (None, GIB), Some(5_000)),
        ("run-4", (Some(&compile), flat), None),
    ];
    let mut booked = Vec::new();
    for (name, held, age_ms) in jobs {
        booked.push(("a", running(&mut engine, ("a", name), held, age_ms)));
    }
    assert!(2 * GIB < short_flat);
    let seen = GIB + 2 * GIB + GIB;
    hear(&mut engine, "a", (1, seen + 512 * MIB), NOW_MS - 1_000);
    let open = open_of(&[("a", Some(2 * ROOM))]);
    assert!(walk(&mut engine, &[], &open, &booked, NOW_MS).is_empty());
    let held = HostCharge {
        jobs: row(&[
            (5, 14 * GIB),
            (5, 12 * GIB),
            (5, 3 * GIB),
            (15, 2 * GIB),
            (MEMORY_SLOTS - 30, GIB),
        ]),
        leases: 0,
        residual: 512 * MIB,
        limit: 2 * ROOM,
    };
    assert_eq!(charge(&engine, "a"), Some(held));
}

/// Asserts a job that names its memory on a judged host: a queued job that names 2 GiB beside a
/// job of `compile` 30 s old is placed on `a`, booked its 2 GiB, and adds those 2 GiB to the host's
/// charge at every slot (it has no class to charge it by, so its charge from age 0 is its booking,
/// flat), beside the running job's 1 GiB for 15 slots. Catches a named memory
/// charged by the class its job belongs to.
#[test]
fn a_job_that_names_its_memory_is_charged_what_it_names() {
    let mut scene = Scene::new(Curves::On, ("compile", 30_000), GIB);
    let needs = Needs::Shape(Resources::new(1_000, 2 * GIB, 0, None).unwrap());
    let named = scene.tables.submit_with("n-1", needs, 600);
    let placed = scene.walk(&[named], NOW_MS);
    assert_eq!(placed_on(&placed), ["n-1@a"]);
    assert_eq!(memory_of(placed[0].2), 2 * GIB);
    let held = HostCharge {
        jobs: row(&[(15, 3 * GIB), (MEMORY_SLOTS - 15, 2 * GIB)]),
        leases: 0,
        residual: 0,
        limit: ROOM,
    };
    assert_eq!(charge(&scene.engine, "a"), Some(held));
}
