//! Whether the oldest queued job's CPU has room on the curve hosts ([`OldestRoom`]):
//! the rigs of the parent module, hosts of 88 cores with three running jobs of 20 000 m with no class
//! and a job of `early` a second old (a quarter core, bursting to 22 000 m from its 20th second).
//! The oldest job is tested against each host's table as the walk built it, before the walk
//! placed anything, as a placement is tested.

use std::collections::BTreeSet;

use js_jobs::{JobId, Needs};
use js_types::HostId;

use super::{CurveSettings, Curves, NOW_MS, bursts, mode, shape, walk};
use crate::engine::Engine;
use crate::engine::curve_oldest::OldestRoom;
use crate::engine::rig::{Tables, at, host};
use crate::sizes::curve_rig::queued_of;

/// The room found for the job of the walk that tested `queued` over `names` at [`NOW_MS`], with
/// `id` watched, and the jobs the walk placed.
fn found(
    engine: &mut Engine,
    queued: &js_jobs::JobRecord,
    (watched, names): (Option<&str>, &[&str]),
) -> (Option<OldestRoom>, usize) {
    engine.watch_oldest(watched.map(|id| JobId::parse(id).unwrap()));
    let (placed, _) = walk(engine, std::slice::from_ref(queued), (names, NOW_MS));
    (engine.take_oldest_room(), placed.len())
}

/// The hosts `names` as a set.
fn hosts(names: &[&str]) -> BTreeSet<HostId> {
    names.iter().map(|name| host(name)).collect()
}

/// Asserts the room is the job's curve fitting a host's table, not the host's flat bookings: on a
/// host booked 62 000 m flat of 88 000 m, a job of `early` that is flat 1000 m has room by the flat
/// numbers, but its burst of 22 000 m at 20 s meets the running job's and the host's sum (82 000
/// m) does not fit it, so the walk finds none and places nothing; a job of `late`, whose burst comes
/// at 60 s, fits. The room is taken once, and a walk of a job that is not the one watched finds
/// none. Catches a room read from the flat bookings on a curve host, a job tested against the wrong
/// host's table, and a room kept from an earlier walk.
#[test]
fn the_oldest_job_has_room_when_its_curve_fits_the_hosts_sum_and_not_by_the_flat_bookings() {
    let tables = Tables::new();
    let mut engine = bursts(mode(Curves::On), CurveSettings::default(), &["a"], &tables);
    let early = queued_of(&tables, "new-early", "early");
    let (room, placed) = found(&mut engine, &early, (Some("new-early"), &["a"]));
    let expected = OldestRoom {
        fits: false,
        hosts: hosts(&["a"]),
    };
    assert_eq!((room, placed), (Some(expected), 0));
    assert_eq!(engine.take_oldest_room(), None, "taken once");

    let late = queued_of(&tables, "new-late", "late");
    let (room, placed) = found(&mut engine, &late, (Some("new-late"), &["a"]));
    let expected = OldestRoom {
        fits: true,
        hosts: hosts(&["a"]),
    };
    assert_eq!((room, placed), (Some(expected), 1));
}

/// Asserts the job fits when any curve host's table has room: with a second host that has no
/// jobs, the job of `early` that the first host's sum refuses fits the second's, and both are the
/// hosts judged by their tables. Catches a room that needs every host, and one that stops at the
/// first.
#[test]
fn the_oldest_job_has_room_when_any_curve_hosts_table_fits_it() {
    let tables = Tables::new();
    let mut engine = bursts(mode(Curves::On), CurveSettings::default(), &["a"], &tables);
    engine.host_up(&host("b"), &shape(), at(0));
    let early = queued_of(&tables, "new-early", "early");
    let (room, _) = found(&mut engine, &early, (Some("new-early"), &["a", "b"]));
    let expected = OldestRoom {
        fits: true,
        hosts: hosts(&["a", "b"]),
    };
    assert_eq!(room, Some(expected));
}

/// Asserts nothing is found of a job the walk does not test: a watch of no job, of a job that is
/// not among those queued, and of a job of the whole host (which the walk queues apart) find no
/// room; nor does a walk under `shadow`, which books nothing by curve, or `off`; and a room found
/// is forgotten by watching again. Catches a room found for a job that was not the oldest, one
/// found where no host is judged by its table, and a room that outlives its pass.
#[test]
fn nothing_is_found_of_a_job_that_is_not_watched_queued_a_job_of_shares_or_under_on() {
    let tables = Tables::new();
    let mut engine = bursts(mode(Curves::On), CurveSettings::default(), &["a"], &tables);
    let late = queued_of(&tables, "new-late", "late");
    assert_eq!(found(&mut engine, &late, (None, &["a"])).0, None);
    assert_eq!(found(&mut engine, &late, (Some("other"), &["a"])).0, None);
    let whole = tables.submit_with("whole", Needs::WholeHost, 600);
    assert_eq!(found(&mut engine, &whole, (Some("whole"), &["a"])).0, None);
    let (room, _) = found(&mut engine, &late, (Some("new-late"), &["a"]));
    assert!(room.is_some());
    engine.watch_oldest(Some(JobId::parse("new-late").unwrap()));
    assert_eq!(engine.take_oldest_room(), None, "watching again forgets it");
    for curves in [Curves::Shadow, Curves::Off] {
        let tables = Tables::new();
        let mut engine = bursts(mode(curves), CurveSettings::default(), &["a"], &tables);
        let late = queued_of(&tables, "new-late", "late");
        assert_eq!(
            found(&mut engine, &late, (Some("new-late"), &["a"])).0,
            None
        );
    }
}
