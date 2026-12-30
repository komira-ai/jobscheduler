//! A job placed behind a held job on a host whose memory the walk judges by its sum, when the job
//! behind runs past every kept run of its own class (`jobs_backfill`, "Behind a held job, past its
//! class's runs"). The rig is `memory_room_tests`'s: host `a` books 12 GiB, a job of `compile`
//! holds 10 GiB for 20 s and 1 GiB to its 60th second, a job of `short` 2 GiB for 20 s, and a job
//! that has outlived every run of its class is charged its class's flat figure (2 GiB for
//! `short`) for as long as it runs.
//!
//! A compile runs on `a` from now. A second compile waits: it fits only once the first has dropped
//! to 1 GiB, 20 s on, so the walk holds `a` for it from 20 s. A job of `short` behind it fits beside
//! both, as its class's runs end by 20 s: it is placed on `a`. When that job runs on past 20 s, the
//! held compile does not fit at its start: the backfilled job is charged its flat 2 GiB, and the
//! two compiles' 1 GiB and 10 GiB with it are 13 GiB of 12. The compile waits until the first
//! compile ends or the backfilled job does.

use std::collections::BTreeMap;

use js_jobs::{Booked, JobId};
use js_types::HostId;

use super::tests::{charge, memory_refusal, naming, open_of, placed_on, running, walk, world};
use crate::engine::Engine;
use crate::engine::jobs::OpenHost;
use crate::engine::last_walk::{Backfilled, Hold, LastWalk};
use crate::engine::rig::{Tables, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::queued_of;

/// The farm time of the walks, in milliseconds (`memory_room_tests`'s).
const NOW_MS: u64 = 5_000_000;

const GIB: u64 = 1 << 30;

/// What host `a` books.
const ROOM: u64 = 12 * GIB;

/// A walk's world: the engine, the job tables, the hosts open, and what each running job books on
/// its host.
type Scene = (
    Engine,
    Tables,
    BTreeMap<HostId, OpenHost>,
    Vec<(&'static str, Booked)>,
);

/// An engine over `a`, taught the rig's classes, its room holding it to [`ROOM`], with a job of
/// `compile` running there `compile_age_ms` old and, when `short_age_ms` says, the job of `short`
/// placed behind the held compile, that old.
fn scene(compile_age_ms: u64, short_age_ms: Option<u64>) -> Scene {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], 256 * GIB);
    let open = open_of(&[("a", Some(ROOM))]);
    let mut live = vec![("compile_running", "compile", 10 * GIB, compile_age_ms)];
    live.extend(short_age_ms.map(|age| ("short_behind", "short", 2 * GIB, age)));
    let booked = live
        .into_iter()
        .map(|(name, class, flat, age)| {
            let record = queued_of(&tables, name, class);
            let running = running(&mut engine, ("a", name), (Some(&record), flat), Some(age));
            ("a", running)
        })
        .collect();
    (engine, tables, open, booked)
}

/// The job `name`.
fn job(name: &str) -> JobId {
    JobId::parse(name).unwrap()
}

/// Asserts the walk holds `a` for the compile that waits, from 20 s, and places the job of `short`
/// behind it there, as its class's runs end by then: the walk's notes name the hold and the job
/// placed behind it.
#[test]
fn a_short_job_is_placed_behind_a_compile_held_on_its_host_from_20_s() {
    let (mut engine, tables, open, booked) = scene(0, None);
    let held = queued_of(&tables, "compile_held", "compile");
    let behind = queued_of(&tables, "short_behind", "short");
    let decided = walk(&mut engine, &[held, behind], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&decided), ["short_behind@a"]);
    let hold = Hold {
        job: job("compile_held"),
        start_ms: 20_000,
    };
    let expected = LastWalk {
        held: BTreeMap::from([(host("a"), hold)]),
        backfilled: vec![Backfilled {
            job: job("short_behind"),
            host: host("a"),
            held_for: job("compile_held"),
        }],
    };
    assert_eq!(*engine.last_walk(), expected);
    let charged = charge(&engine, "a").unwrap();
    let short = job("short_behind");
    let ends: Vec<u64> = [0, 19_999, 20_000]
        .iter()
        .map(|at| charged.job_at(&short, *at).unwrap())
        .collect();
    assert_eq!(ends, [2 * GIB, 2 * GIB, 0]);
}

/// Asserts the held compile does not start at 20 s while the job placed behind it runs on, 25 s
/// old, past every run of `short`: it is refused as `memory-curve` (3 GiB of the first compile and
/// the job behind, its own 10 GiB, of 12) and held again from 35 s, when the first compile ends and
/// the job behind's flat 2 GiB and its 10 GiB fit. This is the delay a job backfilled behind a held
/// job gives it when it over-runs its class's runs, which the walk accepts (`jobs_backfill`'s module
/// doc gives the replay's figures); a change that kept the held compile's start would fail here.
#[test]
fn a_held_compile_waits_past_its_start_while_the_job_behind_it_outlives_its_classs_runs() {
    let (mut engine, tables, open, booked) = scene(25_000, Some(25_000));
    let held = queued_of(&tables, "compile_held", "compile");
    let decided = walk(&mut engine, &[held], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&decided), Vec::<String>::new());
    let refused = memory_refusal(&mut engine, "a");
    let figures = ("compile_held".to_owned(), 3 * GIB, 10 * GIB, ROOM);
    assert_eq!(refused, Some(figures));
    let hold = Hold {
        job: job("compile_held"),
        start_ms: 35_000,
    };
    assert_eq!(engine.last_walk().held, BTreeMap::from([(host("a"), hold)]));
    assert_eq!(engine.last_walk().backfilled, []);
}

/// Asserts the held compile is placed once the job behind it has ended, 40 s on, beside the first
/// compile's 1 GiB.
#[test]
fn a_held_compile_is_placed_once_the_job_behind_it_ends() {
    let (mut engine, tables, open, booked) = scene(40_000, None);
    let held = queued_of(&tables, "compile_held", "compile");
    let decided = walk(&mut engine, &[held], &open, &booked, NOW_MS);
    assert_eq!(placed_on(&decided), ["compile_held@a"]);
    assert_eq!(*engine.last_walk(), LastWalk::default());
}
