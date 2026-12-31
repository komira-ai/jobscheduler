//! What the walk does with a host's memory sum under `--placement-curves on` on the hosts that book
//! memory by curve (every curve host, or those `--memory-curve-hosts` names) and whose agent
//! reports a swap behind its jobs: the sum of the jobs' memory curves at their own ages, the
//! leases and the host's reading (`docs/design/memory-host-charge.md`), what it lets a queued job
//! do beside them, and which hosts it judges. Every walk is a whole walk over open hosts at a farm
//! time the test sets, as the memory shadow's tests make it. The helpers here (`world`, `walk`,
//! `running`, `hear`, `charge`, ...) are the rig of the other memory tests.
//!
//! Four classes are taught 24 runs each (16 scored), as one second a point of memory in MiB:
//! - `compile` holds 10 GiB for 20 s, then 1 GiB to its 60th second (its peak is early);
//! - `link` holds 1 GiB for 40 s, then 10 GiB to its 60th second (its peak is late);
//! - `spike` holds 1 GiB for 20 s, 10 GiB for the next 10 s, then 1 GiB to its 100th second;
//! - `short` holds 2 GiB for 20 s.
//!
//! A job of `compile`, `link` or `spike` books 12.25 GiB flat. All 24 runs of a class are alike,
//! so a running job is charged what its class held from the age it is at on, with no margin, and
//! nothing from the moment every run had ended: a running job of `compile` 30 s old is 1 GiB for
//! its next 30 s, a new one 10 GiB for 20 s and 1 GiB for 40, a job of `link` 10 s old 1 GiB for 30
//! s and 10 GiB for the 20 after. A job as old as its class's longest run or older, with no other
//! class's curve to read, is charged its flat figure for as long as it runs. A queued job is tested
//! by the curve it is charged once placed (from age 0). The tests give a sum by its total at
//! offsets in milliseconds.

use std::collections::{BTreeMap, BTreeSet};

use js_jobs::{AllocationId, Booked, Capacity, JobId, JobRecord};
use js_sched::RefusalKind;
use js_sizing::faded;
use js_types::sched::usage::NodeLoad;
use js_types::sched::{LeaseId as SchedLeaseId, LeaseKind, Resources as SchedResources, WorkKey};
use js_types::{HostId, Shape};

use super::super::curve_room::LiveJob;
use super::super::{Placed, recovered_as};
use super::HostCharge;
use crate::curves::{CurveHosts, CurveSettings, MemoryCurveHosts};
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::engine::{Engine, Settings};
use crate::room::Room;
use crate::sizes::curve_rig::{queued_of, teach_memory};
use crate::sizes::{Curves, JobSizes};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the room holds host `a` to.
const ROOM: u64 = 20 * GIB;

/// The memory the scheduler's hosts have unless a test says less.
const BIG: u64 = 256 * GIB;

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
pub(super) fn teach(engine: &mut Engine, tables: &Tables) {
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
        memory_key: class.map(JobSizes::key_of),
        mean_keys: class.map(JobSizes::mean_keys_of),
        started_ms: age_ms.map(|age| NOW_MS - age),
        ended: None,
        cpu_keys: None,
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

/// A refusal's [`Figures`] with the offset in milliseconds it was found at and the readings'
/// correction there.
pub(super) type Refused = Option<(Figures, (u64, i128))>;

/// The `memory-curve` refusal the walks since the last call booked for `on`: the job, what the
/// host counted, what the job added and the limit.
pub(super) fn memory_refusal(engine: &mut Engine, on: &str) -> Option<Figures> {
    memory_refusal_at(engine, on).map(|(figures, _)| figures)
}

/// [`memory_refusal`], with the offset in milliseconds the refusal was found at and the readings'
/// correction in the sum there.
pub(super) fn memory_refusal_at(engine: &mut Engine, on: &str) -> Refused {
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host(on), RefusalKind::MemoryCurve)?;
    let terms = figures.terms.as_ref()?;
    let found = (job.to_string(), figures.counted, figures.new, figures.limit);
    Some((found, (terms.offset_ms, terms.correction)))
}

/// What `charge`'s sum holds at each of `offsets_ms` ahead, readings included.
pub(super) fn totals(charge: &HostCharge, offsets_ms: &[u64]) -> Vec<u64> {
    offsets_ms.iter().map(|ms| charge.total_at(*ms)).collect()
}

/// What `charge`'s jobs and leases alone hold `ms` ahead: its total less the readings' correction.
pub(super) fn without_readings(charge: &HostCharge, ms: u64) -> u64 {
    let total = i128::from(charge.total_at(ms)) - i128::from(charge.correction_at(ms));
    u64::try_from(total).unwrap()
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

/// Asserts the rig of these tests: each class with a kept run is charged its curve from the age
/// of its job on, a class with none its flat figure for as long as the job runs. A job of
/// `compile` 30 s old holds 1 GiB for its next 30 s; 58 s old, 1 GiB for 2 s; 60 s old (as old as
/// its longest run) and 61 s old (outlived every run), its flat figure, 10 GiB (the mean of its
/// peaks), for as long as it runs (the 80 s asserted), as no curve of its class has a point at its
/// age. A job of `link` 50 s old holds 10 GiB for 10 s; of `spike` 20 s old, 10 GiB for 10 s and
/// then 1 GiB for 70; of `short` 10 s old, 2 GiB for 10 s; and a job of a class never taught, with
/// no fallback, falls back to the client's history, whose last 32 peaks are 8 spike runs at 10 GiB
/// and 24 short runs at 2 GiB (mean 4 GiB, the cold figure): it holds their nearest-rank 90th
/// percentile (the 29th smallest of 32, 10 GiB) for as long as it runs, not the 4 GiB mean. A class
/// with a run of its own has no margin, no 90th percentile and no floor in its terms.
/// Catches a class charged a flat line where its curve is read, a margin left in a term, a class
/// with no profile charged a curve, a class with no run of its own charged the history's mean
/// (4 GiB) and not its 90th percentile (10 GiB), and a job whose memory
/// is not known charged nothing from the 62nd second or from the end of its class's longest run.
#[test]
fn every_class_with_a_kept_run_is_charged_its_curve_from_its_age() {
    let held = |class: &str, age_ms: u64| {
        let mut scene = Scene::new(Curves::On, (class, age_ms), GIB);
        assert!(scene.walk(&[], NOW_MS).is_empty());
        let charged = charge(&scene.engine, "a").unwrap();
        let run = JobId::parse("run-1").unwrap();
        let at = |ms: u64| charged.job_at(&run, ms).unwrap();
        [
            0, 1_999, 2_000, 9_999, 10_000, 29_999, 30_000, 61_999, 62_000, 79_999, 80_000,
        ]
        .map(at)
        .to_vec()
    };
    let (g, none) = (GIB, 0);
    // offsets 0, 1_999, 2_000, 9_999, 10_000, 29_999, 30_000, 61_999, 62_000, 79_999, 80_000
    let compile_30 = [g, g, g, g, g, g, none, none, none, none, none];
    assert_eq!(held("compile", 30_000), compile_30);
    let compile_58 = [g, g, none, none, none, none, none, none, none, none, none];
    assert_eq!(held("compile", 58_000), compile_58);
    let ten = 10 * g;
    assert_eq!(held("compile", 60_000), [ten; 11]);
    assert_eq!(held("compile", 61_000), [ten; 11]);
    let link_50 = [ten, ten, ten, ten, none, none, none, none, none, none, none];
    assert_eq!(held("link", 50_000), link_50);
    let (a, b) = (ten, g);
    let spike_20 = [a, a, a, a, b, b, b, b, b, b, none];
    assert_eq!(held("spike", 20_000), spike_20);
    let two = 2 * g;
    let short_10 = [two, two, two, two, none, none, none, none, none, none, none];
    assert_eq!(held("short", 10_000), short_10);
    assert_eq!(held("untaught", 5_000), [ten; 11]);
}

/// Asserts a job past its peak: a job of `compile` 30 s old (its peak ended at 20 s), read at the
/// 1 GiB it holds, is charged 1 GiB for its next 30 s, not its 12.25 GiB flat booking, so a queued
/// job of `compile` fits beside it on a host held to 20 GiB and is placed on `a`, booked flat,
/// where the flat booking (12.25 GiB and 12.25 GiB) queues it under `shadow`. The host's sum is
/// then the running job's 1 GiB for 30 s plus the placed job's curve from age 0 (10 GiB for 20 s,
/// 1 GiB for 40): 11 GiB for 20 s, 2 GiB for 10, 1 GiB for 30 and nothing after, with no
/// correction. A second queued job is refused as `memory-curve` at offset 0, the first point over
/// (11 GiB counted, 10 GiB new, 20 GiB the limit, no correction), while `shadow` refuses the first
/// by the flat bookings (12.25 GiB counted), and the job behind it, the same size, is not offered
/// the host. Catches a running job held at its flat booking to its end, a placement booked by its
/// curve, and a walk whose placements are not counted in the room.
#[test]
fn a_job_past_its_peak_is_charged_less_than_flat_and_a_queued_job_fits_beside_it() {
    let mut on = Scene::new(Curves::On, ("compile", 30_000), GIB);
    let flat = on.flat;
    let queued = [on.queue("c-1", "compile"), on.queue("c-2", "compile")];
    let placed = on.walk(&queued, NOW_MS);
    assert_eq!(placed_on(&placed), ["c-1@a"]);
    assert_eq!(memory_of(placed[0].2), flat);
    let held = charge(&on.engine, "a").unwrap();
    let at = [0, 19_999, 20_000, 29_999, 30_000, 59_999, 60_000];
    let expected = [11 * GIB, 11 * GIB, 2 * GIB, 2 * GIB, GIB, GIB, 0];
    assert_eq!(totals(&held, &at), expected);
    assert_eq!(held.correction_at(0), 0);
    let refused = memory_refusal_at(&mut on.engine, "a");
    let figures = ("c-2".to_owned(), 11 * GIB, 10 * GIB, ROOM);
    assert_eq!(refused, Some((figures, (0, 0))));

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
/// charged 10 GiB for its next 16 s and 1 GiB for 40 more (what its class's runs still hold from
/// its age), so a queued job of `compile`, whose curve holds 10 GiB from its first point, fits
/// beside it exactly (20 GiB for 16 s, the limit) and is placed on `a`, and the host's sum is the
/// two curves added: 20 GiB for 16 s, 11 GiB for 4, 2 GiB for 36, 1 GiB for 4 and nothing after. A
/// second queued job is refused as `memory-curve` at offset 0 with 20 GiB counted, its 10 GiB new
/// and 20 GiB the limit. Catches a charge read at the job's age alone, which would charge the 1 GiB
/// it holds later and place the second job, and a job that fills the host exactly refused.
#[test]
fn a_job_before_its_peak_is_charged_its_peak_and_one_that_fills_the_host_exactly_fits() {
    let mut on = Scene::new(Curves::On, ("compile", 4_000), 10 * GIB);
    let queued = [on.queue("c-1", "compile"), on.queue("c-2", "compile")];
    let placed = on.walk(&queued, NOW_MS);
    assert_eq!(placed_on(&placed), ["c-1@a"]);
    let held = charge(&on.engine, "a").unwrap();
    let at = [
        0, 15_999, 16_000, 19_999, 20_000, 55_999, 56_000, 59_999, 60_000,
    ];
    let (full, two) = (20 * GIB, 2 * GIB);
    let expected = [full, full, 11 * GIB, 11 * GIB, two, two, GIB, GIB, 0];
    assert_eq!(totals(&held, &at), expected);
    let refused = memory_refusal(&mut on.engine, "a");
    assert_eq!(refused, Some(("c-2".to_owned(), full, 10 * GIB, ROOM)));
}

/// Asserts that jobs whose peaks come at different ages share a host, which one remaining-peak
/// number could not tell: a job of `compile` 4 s old holds 10 GiB for 16 s and 1 GiB for 40, and a
/// queued job of `link` holds 1 GiB for 40 s and 10 GiB for the next 20, so on a host held to
/// 20 GiB the two never hold their peaks together (11 GiB for 16 s, 2 GiB to 40 s, 11 GiB to
/// 56 s, 10 GiB to 60 s). The `link` job is placed on `a`, booked flat (12.25 GiB and 12.25 GiB,
/// which the flat booking would refuse), and the host's sum then counts it by its curve from age
/// 0: the same totals. Catches a running job charged one remaining peak at every offset, which
/// would count the two peaks together and refuse the `link` job, and the `link` job charged its
/// late peak from its first point once placed (20 GiB for 16 s).
#[test]
fn jobs_whose_peaks_come_at_different_ages_share_a_host() {
    let mut on = Scene::new(Curves::On, ("compile", 4_000), 10 * GIB);
    let queued = [on.queue("l-1", "link")];
    let placed = on.walk(&queued, NOW_MS);
    assert_eq!(placed_on(&placed), ["l-1@a"]);
    assert_eq!(memory_of(placed[0].2), on.flat);
    let held = charge(&on.engine, "a").unwrap();
    let at = [
        0, 15_999, 16_000, 39_999, 40_000, 55_999, 56_000, 59_999, 60_000,
    ];
    let (hi, lo) = (11 * GIB, 2 * GIB);
    let expected = [hi, hi, lo, lo, hi, hi, 10 * GIB, 10 * GIB, 0];
    assert_eq!(totals(&held, &at), expected);
    assert_eq!(memory_refusal(&mut on.engine, "a"), None);
}

/// The walk of a queued job of `class` over host `a`, held to 20 GiB, which runs a job of `spike`
/// 45 s old (its class peaks at 20 to 30 s, but the job runs at half its speed, so its own peak is
/// coming at 40 to 60 s) and whose last reading shows `used`: the placements, the host's sum and
/// the refusal of the queued job, with its offset and the readings' correction there.
fn slow(class: &str, used: u64) -> (Vec<String>, HostCharge, Refused) {
    let mut scene = Scene::new(Curves::On, ("spike", 45_000), used);
    let queued = [scene.queue("q-1", class)];
    let placed = scene.walk(&queued, NOW_MS);
    let charged = charge(&scene.engine, "a").unwrap();
    let refused = memory_refusal_at(&mut scene.engine, "a");
    (placed_on(&placed), charged, refused)
}

/// Asserts a slow job: a job of `spike` that runs at half its class's speed has its peak still
/// coming at 45 s, but its age puts it past the class's peak, so it is charged 1 GiB for its next
/// 55 s (below the 10 GiB it will hold), and while a reading shows it at 1 GiB a queued job of
/// `compile` is placed. Once a reading shows 11 GiB in use, the 10 GiB beyond the job's 1 GiB are
/// the host term, which fades over 62 s (10 GiB at offset 0, 1.5 GiB at 20 s, nothing from 62 s),
/// and the next walk refuses the queued job of `compile` at offset 0 (11 GiB counted, 10 GiB new,
/// 20 GiB the limit, the readings' correction in it +10 GiB) while a queued job of `link`, whose
/// 10 GiB peak comes after the excess has faded, is placed. Catches a reading's excess left out of
/// the sum, which would book the host below its memory until the job ends, and one carried at
/// every offset, which would refuse the `link` job for memory the host no longer shows then.
#[test]
fn a_slow_job_is_charged_below_its_coming_peak_and_the_next_walk_refuses_once_its_memory_rises() {
    let (placed, charged, refused) = slow("compile", GIB);
    assert_eq!(placed, ["q-1@a"]);
    assert_eq!(refused, None);
    assert_eq!(charged.correction_at(0), 0);

    let (placed, charged, refused) = slow("compile", 11 * GIB);
    assert!(placed.is_empty());
    let at = [0, 20_000, 54_000, 56_000, 62_000];
    assert_eq!(charged.correction_at(0), i64::try_from(10 * GIB).unwrap());
    assert_eq!(charged.correction_at(62_000), 0);
    let jobs = at.map(|ms| without_readings(&charged, ms));
    assert_eq!(jobs, [GIB, GIB, GIB, 0, 0]);
    assert_eq!(charged.total_at(0), 11 * GIB);
    let figures = ("q-1".to_owned(), 11 * GIB, 10 * GIB, ROOM);
    assert_eq!(refused, Some((figures, (0, i128::from(10 * GIB)))));

    let (placed, _, refused) = slow("link", 11 * GIB);
    assert_eq!(placed, ["q-1@a"]);
    assert_eq!(refused, None);
}

/// Asserts the host's sum is the jobs' terms plus the leases plus the readings' correction at
/// every offset: with a job of `compile` 30 s old, one of `link` 10 s old and one of `spike` 45 s
/// old on host `a`, the three terms added are 3 GiB for 30 s (1 GiB each), 11 GiB for the 20 s
/// after (the `link` job's 10 GiB peak comes at 40 s of its age) and 1 GiB for 5 s, nothing
/// after; the leases are 0; and the correction is what a reading shows beyond the jobs' figures at
/// their ages now (3 GiB): 0 for a reading of 3 GiB, and for one of 5 GiB the 2 GiB beyond them
/// at offset 0, faded to 0.3 GiB at 20 s, 0.2 GiB at 30 s and nothing from 62 s. The jobs' part is
/// the same in both. Catches a sum that counts every job's peak at every offset, or a job's later
/// peak from its first point (12 GiB at 0), and a correction measured against the wrong sum.
#[test]
fn the_sum_is_the_jobs_terms_plus_the_leases_and_the_readings_correction_at_every_offset() {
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
    let at = [0, 29_999, 30_000, 49_999, 50_000, 54_999, 55_000, 62_000];
    let (low, high) = (3 * GIB, 11 * GIB);
    let jobs = [low, low, high, high, GIB, GIB, 0, 0];
    for (seq, excess) in [(1, 0), (2, 2 * GIB)] {
        let used = 3 * GIB + excess;
        hear(&mut engine, "a", (seq, used), NOW_MS - 1_000 + seq);
        assert!(walk(&mut engine, &[], &open, &booked, NOW_MS).is_empty());
        let held = charge(&engine, "a").unwrap();
        assert_eq!(held.leases(), 0);
        assert_eq!(held.limit(), 2 * ROOM);
        assert_eq!(at.map(|ms| without_readings(&held, ms)), jobs);
        let fade = |ms: u64| u64::try_from(held.correction_at(ms)).unwrap();
        assert_eq!(fade(0), excess);
        assert_eq!(fade(20_000), (excess * 150).div_ceil(1_000));
        assert_eq!(fade(30_000), (excess * 100).div_ceil(1_000));
        assert_eq!(fade(62_000), 0);
        assert_eq!(held.total_at(0), low + excess);
        assert_eq!(held.peak().total, high + (excess * 100).div_ceil(1_000));
    }
}

/// Asserts a job above its curve raises the sum and stays live: a job of `compile` 30 s old reads
/// 1 GiB in its class's runs but a reading shows 11 GiB in use, so the 10 GiB beyond it are the
/// host term, and the next queued job of `compile` is refused as `memory-curve` at offset 0 (11 GiB
/// counted, its 10 GiB new, 20 GiB the limit, +10 GiB of correction) and placed nowhere, while the
/// running job stays live in the engine and the scheduler holds its lease. A later reading of
/// 1 GiB, heard with the job 33 s old, takes the term back to 0 and the same job is placed.
/// Catches a job stopped or dropped for exceeding its curve, an excess that does not reach the
/// next walk, and one kept after the reading falls.
#[test]
fn a_job_above_its_profile_raises_the_sum_and_stays_live() {
    let mut scene = Scene::new(Curves::On, ("compile", 30_000), 11 * GIB);
    let queued = [scene.queue("c-1", "compile")];
    assert!(scene.walk(&queued, NOW_MS).is_empty());
    let held = charge(&scene.engine, "a").unwrap();
    assert_eq!(held.correction_at(0), i64::try_from(10 * GIB).unwrap());
    assert_eq!(held.total_at(0), 11 * GIB);
    let figures = ("c-1".to_owned(), 11 * GIB, 10 * GIB, ROOM);
    let refused = memory_refusal_at(&mut scene.engine, "a");
    assert_eq!(refused, Some((figures, (0, i128::from(10 * GIB)))));
    let running = JobId::parse("run-1").unwrap();
    assert!(scene.engine.book.live.contains_key(&running));
    assert_eq!(scene.engine.sched().leases_held(), 1);

    hear(&mut scene.engine, "a", (2, GIB), NOW_MS + 2_000);
    let placed = scene.walk(&queued, NOW_MS + 3_000);
    assert_eq!(placed_on(&placed), ["c-1@a"]);
    let after = charge(&scene.engine, "a").unwrap();
    assert_eq!(after.correction_at(0), 0);
}

/// Asserts that a lease that is no job counts at its flat memory, and that a reading which does
/// not show it lowers the sum: an action lease of 10 GiB on host `a`, beside a job of `compile`
/// 30 s old, makes the host's `L` 10 GiB. When the reading shows both (11 GiB) the host term is 0,
/// the sum is 11 GiB for the job's 30 s and the next job of `compile` is refused as `memory-curve`
/// at offset 0 (11 GiB counted, its 10 GiB new, 20 GiB the limit). When the reading shows the job
/// alone (1 GiB) the host term is -10 GiB, so the sum starts at 1 GiB, 10 GiB below `L` plus the
/// job, and the job is placed. A VM is not given to the scheduler here: the rig takes action
/// leases only, and the VM's booked memory reaches `L` by the same sum. Catches a lease that is no
/// job left out of the sum, one counted again in the host term, and a term that cannot go below 0.
#[test]
fn an_action_lease_counts_at_its_flat_memory_and_a_reading_that_misses_it_lowers_the_sum() {
    let walked = |used: u64| {
        let mut scene = Scene::new(Curves::On, ("compile", 30_000), used);
        take_action(&mut scene.engine, "a", ("tool", 10 * GIB));
        let queued = [scene.queue("c-1", "compile")];
        let placed = scene.walk(&queued, NOW_MS);
        let held = charge(&scene.engine, "a").unwrap();
        let refused = memory_refusal_at(&mut scene.engine, "a");
        (placed_on(&placed), held, refused)
    };
    let (placed, held, refused) = walked(GIB + 10 * GIB);
    assert!(placed.is_empty());
    assert_eq!(held.leases(), 10 * GIB);
    assert_eq!(held.correction_at(0), 0);
    assert_eq!(held.total_at(0), 11 * GIB);
    let figures = ("c-1".to_owned(), 11 * GIB, 10 * GIB, ROOM);
    assert_eq!(refused, Some((figures, (0, 0))));

    let (placed, held, refused) = walked(GIB);
    assert_eq!(placed, ["c-1@a"]);
    assert_eq!(refused, None);
    assert_eq!(held.leases(), 10 * GIB);
    assert_eq!(held.correction_at(0), -i64::try_from(10 * GIB).unwrap());
    assert_eq!(held.correction_at(62_000), 0);
    assert_eq!(without_readings(&held, 0), 21 * GIB);
    assert_eq!(held.total_at(0), 11 * GIB);
}

/// Asserts the stop level: a reading of host `a` at its schedulable memory (20 GiB) makes its sum
/// 20 GiB at offset 0 (the running job's 1 GiB and the rest the host term), and every queued job is
/// refused as `memory-curve` at offset 0 with that counted, what it is charged there new and
/// 20 GiB the limit: a job of `compile` (10 GiB), a job of `short` (2 GiB) and a job that names its
/// 1 GiB. A reading above the memory (24 GiB) refuses the same, counting the reading. Catches a
/// job a full host still takes because it books little, and a limit that goes below zero.
#[test]
fn a_reading_at_the_memory_of_the_host_refuses_every_job() {
    let mut scene = Scene::new(Curves::On, ("compile", 30_000), ROOM);
    let named = scene.tables.share("n-1");
    let queued = [
        (scene.queue("c-1", "compile"), 10 * GIB),
        (named, GIB),
        (scene.queue("s-1", "short"), 2 * GIB),
    ];
    for (job, new) in queued {
        let id = job.id.to_string();
        assert!(scene.walk(&[job], NOW_MS).is_empty());
        let full = charge(&scene.engine, "a").unwrap();
        assert_eq!(full.total_at(0), ROOM);
        assert_eq!(full.correction_at(0), i64::try_from(ROOM - GIB).unwrap());
        let refused = memory_refusal_at(&mut scene.engine, "a");
        let figures = (id, ROOM, new, ROOM);
        assert_eq!(refused, Some((figures, (0, i128::from(ROOM - GIB)))));
    }
    hear(&mut scene.engine, "a", (2, ROOM + 4 * GIB), NOW_MS - 500);
    let queued = [scene.queue("c-2", "compile")];
    assert!(scene.walk(&queued, NOW_MS).is_empty());
    assert_eq!(
        memory_refusal(&mut scene.engine, "a"),
        Some(("c-2".to_owned(), ROOM + 4 * GIB, 10 * GIB, ROOM))
    );
}

/// Asserts what a job's fresh report does to its term and to the sum: a job of `compile` 30 s old
/// read at 3 GiB in use is 1 GiB for its next 30 s by its class and the other 2 GiB are the host
/// term. Once its agent's beat on `a` reports it holding 3 GiB, 1 s old, its term is 3 GiB at every
/// offset before its class's runs end (up to 29 999 ms) and 0 from 30 s, not 1 GiB plus a
/// correction fading over 62 s; the host term is 0, so the sum is 3 GiB up to 29 999 ms and 0 from
/// 30 s. A report 15 000 ms old is still fresh and one 15 001 ms old is not, and a report heard from
/// another host is not its own: each leaves the term as without a report. A report below the curve
/// (0.5 GiB beside a reading of 3 GiB) leaves the term at the curve, 1 GiB for 30 s, and the host
/// term takes the 2.5 GiB beyond the report: the sum is the one without a report plus the
/// 0.5 GiB faded. Catches a report not read, one kept past its freshness, one taken from the wrong
/// host, a report faded away after 62 s or held past the curve's end, one that lowers the term, and
/// one added to the curve or to the host term.
#[test]
fn a_fresh_report_from_the_jobs_own_host_holds_its_term_at_the_report_to_the_curves_end() {
    let run = JobId::parse("run-1").unwrap();
    let mut scene = Scene::new(Curves::On, ("compile", 30_000), 3 * GIB);
    let mut after = |on: &str, heard_ms: u64, bytes: u64| {
        let memory = BTreeMap::from([("run-1".to_owned(), bytes)]);
        scene
            .engine
            .jobs_memory_heard(&host(on), &memory, at(heard_ms));
        assert!(scene.walk(&[], NOW_MS).is_empty());
        let held = charge(&scene.engine, "a").unwrap();
        let at = [0, 2_000, 20_000, 29_999, 30_000, 62_000];
        (
            at.map(|ms| held.job_at(&run, ms).unwrap()),
            totals(&held, &at),
        )
    };
    let unreported = after("b", NOW_MS - 1_000, 3 * GIB);
    let total = unreported.1.clone();
    assert_eq!(unreported.0[0], GIB);
    assert_eq!(total[0], 3 * GIB);
    assert_eq!(total[5], 0);
    let own = after("a", NOW_MS - 1_000, 3 * GIB);
    let held = [3 * GIB, 3 * GIB, 3 * GIB, 3 * GIB, 0, 0];
    assert_eq!(own.0, held);
    assert_eq!(own.1, held);
    assert_ne!(own.1, total);
    assert_eq!(after("a", NOW_MS - 15_000, 3 * GIB), own);
    assert_eq!(after("a", NOW_MS - 15_001, 3 * GIB), unreported);

    let lower = after("a", NOW_MS - 1_000, GIB / 2);
    assert_eq!(lower.0, [GIB, GIB, GIB, GIB, 0, 0]);
    assert_eq!(lower.1[0], 3 * GIB + GIB / 2);
    // `faded` rounds up for either sign, so the two sums differ by at most a byte where they fade.
    let shortfall = i64::try_from(GIB / 2).unwrap();
    let offsets = [0, 2_000, 20_000, 29_999, 30_000];
    for ((low, plain), ms) in lower.1.iter().zip(total.iter().copied()).zip(offsets) {
        let kept = u64::try_from(faded(shortfall, ms)).unwrap();
        assert!(low.abs_diff(plain + kept) <= 1, "{ms}: {low} {plain}");
    }
    assert_eq!(lower.1[5], 0);
}

/// Asserts which jobs a reading is netted of: a reading of 2 GiB heard 1 s before the walk shows no
/// memory of a job of `compile` that started 500 ms before the walk (after the reading), so the
/// host term is the whole 2 GiB and the sum starts at 12 GiB (the job's 10 GiB beside it); one that
/// started 2 s before the walk (before the reading) is netted of its figure now (10 GiB, above the
/// reading), so the host term is -8 GiB and the sum starts at the reading, 2 GiB. Catches a job
/// started after the reading netted from it, which would hide the memory the reading shows, and a
/// job the reading saw not netted. `a` also runs a job of nothing, started before the reading, so
/// the reading saw a job and counts in full.
#[test]
fn a_job_started_after_the_reading_is_not_netted_from_it() {
    for (age_ms, correction, total) in [
        (500, 2 * i64::try_from(GIB).unwrap(), 12 * GIB),
        (2_000, -8 * i64::try_from(GIB).unwrap(), 2 * GIB),
    ] {
        let mut scene = Scene::new(Curves::On, ("compile", age_ms), 2 * GIB);
        running(&mut scene.engine, ("a", "keeper"), (None, 0), Some(10_000));
        assert!(scene.walk(&[], NOW_MS).is_empty());
        let held = charge(&scene.engine, "a").unwrap();
        assert_eq!(held.correction_at(0), correction, "{age_ms}");
        assert_eq!(held.total_at(0), total, "{age_ms}");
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

/// Asserts the jobs the sum counts as the pass holds them: on a host `a` named for memory, a job
/// of `compile` 30 s old (1 GiB for 30 s), a job of `short` 10 s old (2 GiB for 10 s, below its
/// flat booking), a job that names its memory (1 GiB for its life, 5 s old) and a job of `compile`
/// placed and not started (10 GiB for 20 s and 1 GiB for 40, and nothing seen of it in the
/// reading) make the jobs' part, and a reading 512 MiB above what the started jobs show (4 GiB)
/// makes the host term 512 MiB. The jobs' part is the four terms added: 14 GiB for 10 s, 12 GiB
/// for 10, 3 GiB for 10, 2 GiB for 30 s, and the named job's 1 GiB after, for good. Catches a job
/// with no class or no start dropped from the sum, a flat-shaped class charged its flat booking
/// while it holds less, a named job that ends with a curve, and an unstarted job counted in what
/// the reading has seen.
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
    let held = charge(&engine, "a").unwrap();
    assert_eq!(held.leases(), 0);
    assert_eq!(held.correction_at(0), i64::try_from(512 * MIB).unwrap());
    let at = [
        0, 9_999, 10_000, 19_999, 20_000, 29_999, 30_000, 59_999, 60_000, 10_000_000,
    ];
    let jobs = at.map(|ms| without_readings(&held, ms));
    let (a, b, c, d) = (14 * GIB, 12 * GIB, 3 * GIB, 2 * GIB);
    assert_eq!(jobs, [a, a, b, b, c, c, d, d, GIB, GIB]);
}
