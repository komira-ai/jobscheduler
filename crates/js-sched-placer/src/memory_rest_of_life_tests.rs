//! A host's jobs charged over the rest of their lives, under `--placement-curves on`
//! (`memory_room`, `docs/design/memory-host-charge.md`, section 1): each job on a host is charged
//! at each slot ahead the mean, over its class's kept runs that reached its age and were still
//! running at the age it will be there, of what each held at that age, so the growth a compile has
//! still to make is charged at the slots it makes it in, and a queued job is placed only when that
//! charge and its own mean row fit the host together at every slot.
//!
//! The rig is the farm's: Mojo compiles of one class, `so`, on a host that books 219,119 MiB
//! and whose reading shows 16,445 MiB beyond what its jobs hold, as the job service's refusal
//! lines read. The class's 64 kept runs are compiles that grow from 2 GiB for as long as they run,
//! a point every 32 s:
//! - 32 full compiles of 3,008 s (94 points) that grow to 20,480 MiB at their end;
//! - 32 short ones of 1,216 s (38 points) that grow to 12,288 MiB at theirs.
//!
//! Thirteen compiles of the class run on the host, placed two minutes apart (2 to 26 minutes old),
//! and each is a full one: each reports what a full compile holds at its age, 93,211 MiB
//! together, so the reading shows 109,656 MiB. As full compiles they go on to hold 225,599 MiB
//! with the residual at their fullest, past the 219,119 MiB the host books, and 236,565 MiB with a
//! fourteenth placed now. The mean row charged each of them what the runs held at each age ahead,
//! the short runs that had ended counting 0, so the growth still to come after a slot was not
//! charged there: it found room for the fourteenth at every slot and placed it, and the compiles
//! grew past the limit into swap.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobRecord};

use super::super::Engine;
use super::tests::{
    Figures, charge, hear, memory_refusal, naming, open_of, placed_on, running, walk, world,
};
use crate::engine::rig::{Tables, at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{memory_run_at, queued_of, run_booking};

/// The farm time of the walks, in milliseconds (the memory charge's own tests' time).
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the scheduler's hosts have: enough for every flat booking of the tests.
const BIG: u64 = 256 * GIB;

/// What host `a` books: its schedulable memory, as the farm's hosts booked it.
const ROOM: u64 = 219_119 * MIB;

/// What `a`'s reading shows beyond what its jobs hold, as the farm's refusal line read it.
const RESIDUAL_MIB: u64 = 16_445;

/// The seconds of a point of the class's memory series.
const EVERY: u32 = 32;

/// What each job of the class on `a` books flat.
const FLAT: u64 = 20 * GIB;

/// The series of a compile of `points` points a point every [`EVERY`] seconds, in MiB: 2,048 MiB
/// at its first, growing evenly to `peak` at its last.
fn compile(points: u32, peak: u32) -> Vec<u32> {
    let last = points - 1;
    (0..points)
        .map(|n| 2_048 + (peak - 2_048) * n / last)
        .collect()
}

/// A full compile: 3,008 s, growing to 20,480 MiB.
fn full() -> Vec<u32> {
    compile(94, 20_480)
}

/// A short compile: 1,216 s, growing to 12,288 MiB.
fn short() -> Vec<u32> {
    compile(38, 12_288)
}

/// What a full compile holds `age_s` seconds old, in MiB; 0 once it has ended.
fn full_at(age_s: u64) -> u64 {
    let point = usize::try_from(age_s / u64::from(EVERY)).unwrap();
    full().get(point).map_or(0, |mib| u64::from(*mib))
}

/// Teaches the engine's history `so`: 64 runs, a full compile and a short one by turns.
fn teach(engine: &mut Engine, tables: &Tables) {
    for n in 0..64 {
        let points = if n % 2 == 0 { full() } else { short() };
        let id = format!("so-{n:02}");
        let job = memory_run_at(tables, (&id, "so"), (EVERY, &points));
        assert!(engine.sizes().observe(&job, run_booking()), "{}", job.id);
    }
}

/// The ages of `count` compiles on `a` at [`NOW_MS`], in seconds: placed two minutes apart, the
/// youngest two minutes old.
fn ages(count: u64) -> Vec<u64> {
    (1..=count).map(|n| 120 * n).collect()
}

/// Host `a`, whose memory the walk judges by its charge, with full compiles of `so` of `ages`
/// running on it, each reporting what a full compile holds at its age, and the reading of `a`
/// showing [`RESIDUAL_MIB`] beside them, both heard 1 s before [`NOW_MS`]; and one compile of the
/// class queued.
struct Host {
    engine: Engine,
    booked: Vec<(&'static str, Booked)>,
    queued: JobRecord,
}

impl Host {
    fn new(ages: &[u64]) -> Self {
        let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
        teach(&mut engine, &tables);
        let model = queued_of(&tables, "model", "so");
        let mut booked = Vec::new();
        let mut reports = BTreeMap::new();
        for (n, age_s) in ages.iter().enumerate() {
            let name = format!("so-on-a-{n:02}");
            let held = (Some(&model), FLAT);
            let age_ms = Some(age_s * 1_000);
            booked.push(("a", running(&mut engine, ("a", &name), held, age_ms)));
            reports.insert(name, full_at(*age_s) * MIB);
        }
        let used = reports.values().sum::<u64>() + RESIDUAL_MIB * MIB;
        hear(&mut engine, "a", (1, used), NOW_MS - 1_000);
        engine.jobs_memory_heard(&host("a"), &reports, at(NOW_MS - 1_000));
        let queued = queued_of(&tables, "so-next", "so");
        Self {
            engine,
            booked,
            queued,
        }
    }

    /// Walks the queued compile over `a` at [`NOW_MS`]: where it was placed, and the
    /// `memory-curve` refusal of `a`.
    fn walk(&mut self) -> (Vec<String>, Option<Figures>) {
        let open = open_of(&[("a", Some(ROOM))]);
        let queued = [self.queued.clone()];
        let decided = walk(&mut self.engine, &queued, &open, &self.booked, NOW_MS);
        (placed_on(&decided), memory_refusal(&mut self.engine, "a"))
    }
}

/// The most full compiles of `ages` (in seconds) hold together, in MiB, from now to the last
/// one's end, with the host's residual beside them.
fn fullest(ages: &[u64]) -> u64 {
    let ahead = 0..u64::from(EVERY) * 94;
    let at = |t: u64| ages.iter().map(|age| full_at(age + t)).sum::<u64>();
    ahead.map(at).max().unwrap() + RESIDUAL_MIB
}

/// Asserts the rig: thirteen full compiles 2 to 26 minutes old hold 93,211 MiB now and go on to
/// hold 225,599 MiB with the residual at their fullest, past the 219,119 MiB `a` books; with a
/// fourteenth placed now, 236,565 MiB. Catches a rig whose numbers are not the ones the tests here
/// reason from.
#[test]
fn thirteen_full_compiles_go_on_to_hold_more_than_the_host_books() {
    let thirteen = ages(13);
    let now: u64 = thirteen.iter().map(|age| full_at(*age)).sum();
    assert_eq!(now, 93_211);
    let fullest_now = fullest(&thirteen);
    assert_eq!(fullest_now, 225_599);
    assert!(fullest_now * MIB > ROOM);
    assert_eq!(fullest(&[thirteen, vec![0]].concat()), 236_565);
}

/// Asserts a compile is refused on a host whose compiles, each over the rest of its life, will fill
/// it: at each slot ahead the thirteen are charged what their class's runs still running at the
/// age each will be there held at that age (the mean of the full and the short runs while both
/// ran, the full runs' alone once the short ones had ended), so at slot 89 (928 to 960 s ahead)
/// `a` counts 228,637,278,208 bytes (218,045.5 MiB) with the residual, and the fourteenth, charged
/// its mean row's 8,934 MiB there, is refused at that slot. The mean row, which counts the short
/// runs as 0 once they ended, placed it; each run's most from an age to its end charged at every
/// slot before refused it at slot 0, counting 241,725 MiB. Catches a running job charged what its
/// class held at each age with the runs that ended counted as 0 beside the runs still running.
#[test]
fn a_compile_is_refused_where_the_compiles_on_the_host_will_grow_past_its_room() {
    let mut a = Host::new(&ages(13));
    let (placed, refused) = a.walk();
    assert!(placed.is_empty(), "{placed:?}");
    let counted = 228_637_278_208;
    let figures = ("so-next".to_owned(), counted, 8_934 * MIB, ROOM);
    assert_eq!(refused, Some(figures));
    let held = charge(&a.engine, "a").unwrap();
    assert_eq!(held.held_at(89), counted);
}

/// Asserts the boundary: a host with six of the compiles (2 to 12 minutes old), whose growth to
/// come and the new compile's mean row fit its room, places the queued compile, and refuses
/// nothing. Catches a charge that refuses every compile beside growing ones.
#[test]
fn a_compile_is_placed_where_the_growth_to_come_fits() {
    let mut a = Host::new(&ages(6));
    let (placed, refused) = a.walk();
    assert_eq!(placed, ["so-next@a"]);
    assert_eq!(refused, None);
}
