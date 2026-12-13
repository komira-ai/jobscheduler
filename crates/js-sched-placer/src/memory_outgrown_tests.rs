//! A class whose live jobs outgrow everything its ended runs taught it, under
//! `--placement-curves on` (`memory_room`): the charge of each job of the class, queued, placed or
//! running, takes what the class's live jobs report holding, past the flat booking, and a host's
//! reading is netted of what its jobs hold, not of their charges.
//!
//! The rig is a farm's: one class of Mojo compiles, `sdk_exec`, whose 538 ended runs held at most
//! 10.8 GiB (a quarter of them about 50 s at 2 GiB, the rest about 700 s peaking at 8.3 to
//! 10.8 GiB after their 128th second), and which then began a group of compiles that grow to 19
//! to 22 GiB and had not ended 20 minutes in. The class charged a new compile about 786 MiB at
//! age 0, about 5.9 GiB through its first two minutes and 11,532 MiB from its 128th second
//! (9,504 MiB with the margin), and booked 12,800 MiB flat; one host that books 219,119 MiB took
//! ten of the large compiles in two minutes beside a reading of 145,781 MiB, and its jobs' slice
//! then sat at its cap. Here the class is taught 64 runs of that shape:
//! - 16 short runs of 50 s, a point a second: 512 MiB for 10 s, then 2,048 MiB;
//! - 48 long runs of 704 s, 8 s a point: 512 MiB for 8 s, 4,864 MiB to their 128th second, then
//!   9,504 MiB to their end, or 10,560 MiB for four of them, taught among the last 32 runs (the
//!   runs the flat booking's 95th percentile reads).
//!
//! So a new job of the class is charged 4,864 MiB with the margin from its 8th second to its
//! 126th and 9,504 MiB with the margin (11,532.8 MiB) from its 128th second on (four runs in 48
//! past 128 s are the large ones, fewer than one in ten), and it books 12,800 MiB flat (the large
//! runs' 10,560 MiB, the 95th percentile of the peaks, with the margin). Three jobs of the large
//! group run on host `b`, 364 to 390 s old, and report holding 16 GiB each: less than the 19 to
//! 22 GiB that group held twelve minutes in, more than anything the class's runs taught it. Host
//! `a` books 219,119 MiB and its reading shows 145,781 MiB in use.
//!
//! Host `a` reports no swap here, as the farm's nodes did then, so it keeps today's charge, and
//! the tests up to the last assert today's figures. The last asserts the mean charge's figures
//! for the same burst on an `a` whose agent reports a 64 GiB swap file and zswap on
//! (`docs/design/memory-host-charge.md`, sections 5 and 6, step C): no class floor and no
//! margin, so the burst is charged its class's mean row and swap, not the charge, carries what
//! the jobs then grow past it.

use std::collections::BTreeMap;

use js_caps::{FLAG_SET, SWAP_BYTES, ZSWAP};
use js_jobs::{Booked, JobRecord};
use js_sizing::{MEMORY_SLOTS, TAIL_SLOT};
use js_types::{Resources, Shape};

use super::super::Engine;
use super::tests::{
    Figures, charge, hear, memory_of, memory_refusal, naming, open_of, placed_on, running, walk,
    world,
};
use super::{ClassHeld, HostCharge};
use crate::engine::rig::{Tables, at, capped_shape, host};
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};
use crate::sizes::{Curves, JobSizes};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// What host `a` books: its schedulable memory, as the farm's host booked it.
const ROOM: u64 = 219_119 * MIB;

/// What `a`'s reading shows in use before the burst.
const USED: u64 = 145_781 * MIB;

/// What each large job of the class on `b` reports holding.
const LARGE: u64 = 16 * GIB;

/// The ages of the large jobs on `b` at [`NOW_MS`], in milliseconds.
const LARGE_AGES: [u64; 3] = [390_000, 372_000, 364_000];

/// How many jobs of the class the burst queues.
const BURST: usize = 10;

/// `mib` with the margin of the flat memory booking, in bytes: `mib + ceil(mib / 5) + 128 MiB`.
fn margined(mib: u64) -> u64 {
    let bytes = mib * MIB;
    bytes + bytes.div_ceil(5) + 128 * MIB
}

/// What the class charges a job from its 128th second on: 9,504 MiB with the margin.
fn tail() -> u64 {
    margined(9_504)
}

/// What the class charges a job from its 8th second to its 126th: 4,864 MiB with the margin.
fn middle() -> u64 {
    margined(4_864)
}

/// The series of a long run, 8 s a point over 704 s: 512 MiB, then 4,864 MiB to 128 s, then
/// `peak` MiB.
fn long_run(peak: u32) -> Vec<u32> {
    [vec![512], vec![4_864; 15], vec![peak; 72]].concat()
}

/// Teaches the engine's history `sdk_exec`: 44 long runs, the four large long runs, then the 16
/// short ones.
fn teach(engine: &mut Engine, tables: &Tables) {
    let short = [vec![512; 10], vec![2_048; 40]].concat();
    let runs = (0..64).map(|n| match n {
        0..44 => (8, long_run(9_504)),
        44..48 => (8, long_run(10_560)),
        _ => (1, short.clone()),
    });
    for (n, (every, points)) in runs.enumerate() {
        let id = format!("sdk-{n:02}");
        let job = memory_run_at(tables, (&id, "sdk_exec"), (every, &points));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
}

/// The id of the job numbered `n` of `group`.
fn job_id(group: &str, n: usize) -> String {
    format!("{group}-{n}")
}

/// Hosts `a` (whose memory the walk judges by its charge) and `b`, the class taught, and the
/// large jobs of the class running on `b`, reporting [`LARGE`] each 1 s before [`NOW_MS`] when
/// `reported`.
struct Farm {
    engine: Engine,
    tables: Tables,
    model: JobRecord,
    /// What a job of the class books flat ([`flat`]).
    flat: u64,
}

impl Farm {
    fn new(reported: bool) -> Self {
        Self::with_swap(reported, false)
    }

    /// [`Farm::new`], with `a`'s agent reporting a 64 GiB swap file and zswap on when `swap`.
    fn with_swap(reported: bool, swap: bool) -> Self {
        let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a", "b"], BIG);
        if swap {
            let mut caps = capped_shape(88_000, BIG).capabilities().clone();
            caps.insert(SWAP_BYTES.to_owned(), (64 * GIB).to_string());
            caps.insert(ZSWAP.to_owned(), FLAG_SET.to_owned());
            let resources = Resources::new(88_000, BIG, 0, None).unwrap();
            engine.host_up(&host("a"), &Shape::new(resources, caps), at(0));
        }
        teach(&mut engine, &tables);
        let model = queued_of(&tables, "model", "sdk_exec");
        let flat = flat();
        for (n, age_ms) in LARGE_AGES.into_iter().enumerate() {
            let name = job_id("large", n);
            let held = (Some(&model), flat);
            running(&mut engine, ("b", &name), held, Some(age_ms));
        }
        let mut farm = Self {
            engine,
            tables,
            model,
            flat,
        };
        if reported {
            let large: Vec<String> = (0..LARGE_AGES.len()).map(|n| job_id("large", n)).collect();
            farm.report("b", &large, LARGE, NOW_MS - 1_000);
        }
        farm
    }

    /// The jobs `names` report holding `bytes` each, in a beat of `on` heard at `at_ms`.
    fn report(&mut self, on: &str, names: &[String], bytes: u64, at_ms: u64) {
        let memory: BTreeMap<String, u64> = names.iter().map(|n| (n.clone(), bytes)).collect();
        self.engine.jobs_memory_heard(&host(on), &memory, at(at_ms));
    }

    /// The queued jobs `new-<from>` to `new-<to - 1>` of the class.
    fn queue(&self, from: usize, to: usize) -> Vec<JobRecord> {
        let id = |n| job_id("new", n);
        (from..to)
            .map(|n| queued_of(&self.tables, &id(n), "sdk_exec"))
            .collect()
    }

    /// The class's key.
    fn key(&self) -> js_sizing::Key {
        JobSizes::key_of(&self.model)
    }

    /// Walks `queued` over `a`, its room holding `booked`, at [`NOW_MS`]: the placements and
    /// the `memory-curve` refusal of `a`.
    fn walk(
        &mut self,
        queued: &[JobRecord],
        booked: &[(&str, Booked)],
    ) -> (Vec<String>, Option<Figures>) {
        let open = open_of(&[("a", Some(ROOM))]);
        let decided = walk(&mut self.engine, queued, &open, booked, NOW_MS);
        (placed_on(&decided), memory_refusal(&mut self.engine, "a"))
    }

    /// `a`'s charge as a walk at [`NOW_MS`] that places nothing finds it, its room holding
    /// `booked`.
    fn charge_now(&mut self, booked: &[(&str, Booked)]) -> HostCharge {
        let (placed, _) = self.walk(&[], booked);
        assert!(placed.is_empty());
        charge(&self.engine, "a").unwrap()
    }
}

/// What a job of the class books flat: the memory a walk in mode `off` gives it.
fn flat() -> u64 {
    let (mut off, tables) = world((Curves::Off, naming(&["a"])), &["a"], BIG);
    teach(&mut off, &tables);
    let probe = queued_of(&tables, "probe", "sdk_exec");
    let open = open_of(&[("a", None)]);
    let decided = walk(&mut off, &[probe], &open, &[], NOW_MS);
    memory_of(decided[0].2)
}

/// Asserts the rig: the class books 12,800 MiB flat, as the farm's did, and charges a new job
/// 512 MiB with the margin at age 0, 4,864 MiB with the margin at its 64th second and 9,504 MiB
/// with the margin (11,532.8 MiB, the farm's figure) at its tail slot; with no job reporting,
/// that is its charge at age 0, the flat booking capping none of it. Catches a rig whose numbers
/// are not the ones the tests here reason from.
#[test]
fn the_class_is_charged_and_booked_as_on_the_farm() {
    let mut farm = Farm::new(false);
    let flat = farm.flat;
    assert_eq!(flat, 12_800 * MIB);
    let key = farm.key();
    let fresh = farm.engine.age0_charge(Some(&key), flat, at(NOW_MS));
    assert_eq!(fresh.len(), MEMORY_SLOTS);
    assert_eq!(fresh[0], margined(512));
    assert_eq!(fresh[32], middle());
    assert_eq!(fresh[TAIL_SLOT], tail());
    assert!(tail() < flat && flat < LARGE);
}

/// What a burst of [`BURST`] queued jobs of the class does to `a` in two walks 10 s apart, the
/// first at [`NOW_MS`] beside the reading of [`USED`], the second, with the jobs the first placed
/// started 9 s before it and reporting 512 MiB each (what a compile of the class holds in its
/// first seconds) and `a`'s reading risen by as much: the jobs each walk placed, and the
/// refusal of each.
type Burst = (
    (Vec<String>, Option<Figures>),
    (Vec<String>, Option<Figures>),
);

/// [`Burst`] for a farm whose large jobs on `b` report holding [`LARGE`] when `reported`.
fn burst(reported: bool) -> Burst {
    let mut farm = Farm::new(reported);
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    let first = farm.walk(&farm.queue(0, BURST), &[]);

    let mut farm = Farm::new(reported);
    let started = first.0.len();
    let (model, flat) = (farm.model.clone(), farm.flat);
    let names: Vec<String> = (0..started).map(|n| job_id("new", n)).collect();
    let booked: Vec<(&str, Booked)> = names
        .iter()
        .map(|name| {
            let held = (Some(&model), flat);
            (
                "a",
                running(&mut farm.engine, ("a", name), held, Some(9_000)),
            )
        })
        .collect();
    farm.report("a", &names, 512 * MIB, NOW_MS - 500);
    let risen = USED + u64::try_from(started).unwrap() * 512 * MIB;
    hear(&mut farm.engine, "a", (2, risen), NOW_MS - 500);
    let second = farm.walk(&farm.queue(started, BURST), &booked);
    (first, second)
}

/// Asserts the farm's case, the over-admission this change is for: with the large jobs of the
/// class on `b` reporting 16 GiB in their tail, the burst on `a` is charged 16 GiB each at its
/// tail, from the queue through its start: the first walk places four (145,781 MiB and four times
/// 16,384 is 211,317 MiB; a fifth is over the 219,119 MiB `a` books) and refuses the fifth at
/// its tail slot, and the second walk places none, as the four, now running, are still charged
/// 16 GiB at the slots where they will be in their tail and `a`'s reading is netted of the
/// 512 MiB each holds. So `a` holds what its large jobs show the class reaches. Before, the
/// first walk charged each 12,800 MiB at its tail (the report held to the flat booking) and
/// placed five, and the second placed three more: the five running jobs were charged the class's
/// 11,532.8 MiB at their tail, and the reading was netted of their 5,964.8 MiB charges now rather
/// than of the 512 MiB each held, which gave out 27,264 MiB at every slot ahead. Eight compiles
/// that grow as the large ones did hold 128 GiB beside the 142 GiB `a` already held. Catches a
/// class's floor held to its flat booking, a job's charge that falls from its floor when it is
/// placed, and a reading netted of charges its jobs do not hold.
#[test]
fn a_burst_beside_jobs_that_outgrew_their_class_is_held_to_what_they_hold() {
    let ((first, first_refused), (second, second_refused)) = burst(true);
    let placed: Vec<String> = (0..4).map(|n| format!("{}@a", job_id("new", n))).collect();
    assert_eq!(first, placed);
    let counted = USED + 4 * LARGE;
    let figures = (job_id("new", 4), counted, LARGE, ROOM);
    assert_eq!(first_refused, Some(figures));
    assert!(second.is_empty(), "{second:?}");
    let figures = (job_id("new", 4), counted, LARGE, ROOM);
    assert_eq!(second_refused, Some(figures));
    assert!(counted + LARGE > ROOM && counted <= ROOM);
}

/// Asserts the burst with no report from `b` is placed by the class's curve alone: each is
/// charged 11,532.8 MiB at its tail, the first walk places six (145,781 MiB and six times
/// 11,532.8 is 214,977.8 MiB) and refuses the seventh at its tail slot, and the second places
/// none: the six, 9 s old, are charged their curve's tail from the 59th slot ahead (the 60th, and
/// the 59th as they pass into it within that slot), and the reading is netted of the 512 MiB each
/// holds, so the seventh, charged 4,864 MiB with the margin there, is over at the 59th slot.
/// Catches a floor taken from no report, and a reading netted of charges the jobs do not hold,
/// which gave the second walk room for three more.
#[test]
fn a_burst_with_no_report_is_charged_its_class_s_curve() {
    let ((first, first_refused), (second, second_refused)) = burst(false);
    assert_eq!(first.len(), 6, "{first:?}");
    let counted = USED + 6 * tail();
    let figures = (job_id("new", 6), counted, tail(), ROOM);
    assert_eq!(first_refused, Some(figures));
    assert!(second.is_empty(), "{second:?}");
    let figures = (job_id("new", 6), counted, middle(), ROOM);
    assert_eq!(second_refused, Some(figures));
}

/// `a`'s charge with one job of the class `age_ms` old on it (`None`: placed and not started),
/// reporting nothing, beside the large jobs on `b`: its charge at each slot ahead.
fn charged_at(age_ms: Option<u64>) -> Vec<u64> {
    let mut farm = Farm::new(true);
    let (model, flat) = (farm.model.clone(), farm.flat);
    let booked = running(&mut farm.engine, ("a", "one"), (Some(&model), flat), age_ms);
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    farm.charge_now(&[("a", booked)]).jobs
}

/// Asserts where a live job is charged its class's floor: at every slot at which it will be in
/// its tail, from the queue on. A job placed and not started is charged 16 GiB from its tail slot
/// on (from 128 s ahead), as it was queued; one 10 s old (its own slot the 5th) from the 59th
/// slot ahead on, and its curve's 4,864 MiB with the margin at the 58th; one 200 s old (in its
/// tail) 16 GiB at every slot. Catches a placed job charged its curve's tail where it was queued at its class's floor,
/// a floor charged at slots where the job is not yet in its tail, and a running job in its tail
/// left at its curve while the live jobs of its class that are as old hold more.
#[test]
fn a_live_job_is_charged_its_class_s_floor_where_it_will_be_in_its_tail() {
    let placed = charged_at(None);
    assert_eq!(placed[TAIL_SLOT], LARGE);
    assert!(placed[..TAIL_SLOT].iter().all(|slot| *slot < LARGE));
    let young = charged_at(Some(10_000));
    assert_eq!(young[58], middle());
    assert!(young[59..].iter().all(|slot| *slot == LARGE), "{young:?}");
    let old = charged_at(Some(200_000));
    assert_eq!(old, vec![LARGE; MEMORY_SLOTS]);
}

/// Asserts a running job is raised only by the live jobs of its class at least as old: a job
/// 390 s old (as old as the oldest large job) is charged their 16 GiB at every slot, and one 391 s
/// old, which has outlived every one of them, its curve's 11,532.8 MiB at each slot ahead that
/// reaches an age the class's long runs held (the 70 slots to the one from 711 s of age, past
/// their 704 s) and nothing after. Catches a job of a class charged what younger jobs of its
/// class hold, which says nothing of a run that reached its age.
#[test]
fn a_running_job_is_raised_only_by_jobs_of_its_class_at_least_as_old() {
    assert_eq!(charged_at(Some(390_000)), vec![LARGE; MEMORY_SLOTS]);
    let curve = [vec![tail(); 70], vec![0; MEMORY_SLOTS - 70]].concat();
    assert_eq!(charged_at(Some(391_000)), curve);
}

/// Asserts the record of a class's live jobs in their tail answers, for an age, the most that one
/// at least that old holds: of jobs 130 s, 200 s and 400 s old holding 5, 9 and 7 GiB, 9 GiB for
/// any age up to 200 s, 7 GiB past it up to 400 s, nothing past 400 s, and nothing from a class
/// with no such job. Catches an age bound off by one, a record that keeps the most of every job
/// whatever its age, and one that keeps the last job's figure alone.
#[test]
fn a_class_s_live_floor_is_the_most_held_by_a_job_at_least_as_old() {
    let held = ClassHeld::of(vec![
        (400_000, 7 * GIB),
        (130_000, 5 * GIB),
        (200_000, 9 * GIB),
    ]);
    assert_eq!(held.at_least_as_old(0), Some(9 * GIB));
    assert_eq!(held.at_least_as_old(200_000), Some(9 * GIB));
    assert_eq!(held.at_least_as_old(200_001), Some(7 * GIB));
    assert_eq!(held.at_least_as_old(400_000), Some(7 * GIB));
    assert_eq!(held.at_least_as_old(400_001), None);
    assert_eq!(ClassHeld::of(Vec::new()).at_least_as_old(0), None);
}

/// Asserts the mean charge's figures for the burst, on an `a` whose agent reports a 64 GiB swap
/// file and zswap on, beside the large jobs on `b` reporting 16 GiB: each new job is charged its
/// class's mean row from age 0, the weighted mean by run with the runs that had ended counting 0
/// and no margin: 512 MiB at slot 0; (48 x 4,864) / 64 = 3,648 MiB at slot 32 (64 s, past the
/// short runs' end); (44 x 9,504 + 4 x 10,560) / 64 = 7,194 MiB at its tail slot. No class floor
/// raises it to the 16 GiB its class-mates hold. So the walk places all ten (145,781 MiB and ten
/// times 7,194 is 217,721 MiB, within 219,119 MiB), refuses none, and leaves `a` charged that
/// much at its tail slot. Today's charge, which `a` keeps when it reports no swap, places four
/// ([`a_burst_beside_jobs_that_outgrew_their_class_is_held_to_what_they_hold`]). The change is
/// the owner's decision the design states: such a burst is placed by its class's mean and the
/// node's swap, not a margin, carries what it grows past it. Catches the class floor or the
/// margin kept on a host that takes the mean charge, and a placement counted by today's row.
#[test]
fn on_a_host_with_swap_the_burst_is_charged_its_class_s_mean_row() {
    let mut farm = Farm::with_swap(true, true);
    hear(&mut farm.engine, "a", (1, USED), NOW_MS - 1_000);
    let (placed, refused) = farm.walk(&farm.queue(0, BURST), &[]);
    let all: Vec<String> = (0..BURST)
        .map(|n| format!("{}@a", job_id("new", n)))
        .collect();
    assert_eq!(placed, all);
    assert_eq!(refused, None);
    let held = charge(&farm.engine, "a").unwrap();
    let ten = |mib: u64| USED + 10 * mib * MIB;
    assert_eq!(held.held_at(0), ten(512));
    assert_eq!(held.held_at(32), ten(3_648));
    assert_eq!(held.held_at(TAIL_SLOT), ten(7_194));
    assert!(ten(7_194) <= ROOM);
}
