//! A job behind the one a host is held for, on that host (`jobs_backfill`): the held job's CPU curve
//! is in the host's sum from the start it holds, and a job behind it takes the host when it fits
//! that sum, whatever the walk can tell of its end, the held start told or 0; and a walk resumed
//! from where the last one ended (`jobs_resume`) holds the host again from the start its own sums
//! tell.
//!
//! Host `a`, of 88 cores, runs jobs of `fill` (4000 m each) that end 10 s from now (10.5 s in the
//! resumed walk's test); the job at the front of the queue, of `huge`, uses 60 cores for 60 s, so
//! it fits `a` only once they have ended, and holds it from then. Beside the classes the backfill
//! tests teach, these are taught 24 runs each:
//! - `huge` uses 60 cores for 60 s, with no memory run;
//! - `brief` uses a core for 6 s, with no memory run, so the walk cannot tell its end;
//! - `spike` uses a core for 8 s and 50 cores for the 2 s after, and 64 MiB for its 10 s, so the
//!   walk can tell its end (10 s).

use std::collections::BTreeMap;

use js_jobs::JobId;
use js_sched::RefusalKind;
use js_types::HostId;

use super::super::tests::{NOW_MS, declaring, forwarding, live, mode, port_held};
use super::{CORES, FILL_MILLIS, Scene, Walked};
use crate::engine::Engine;
use crate::engine::jobs::OpenHost;
use crate::engine::rig::{at, host};
use crate::sizes::Curves;
use crate::sizes::curve_rig::{
    busy_until, queued_of, queued_spec, spec_of_class, teach, teach_shaped,
};

const GIB: u64 = 1 << 30;

/// Host `a` with ten jobs of `fill` (40 000 m) 30 s old, so they end 10 s from now, and `huge`,
/// `brief` and `spike` taught.
fn scene() -> Scene {
    let mut scene = Scene::new(mode(Curves::On), &[("a", 10, 30)]);
    let (sizes, tables) = (scene.engine.sizes(), &scene.tables);
    teach(sizes, tables, ("huge", 24), &busy_until(60, 960, 60));
    teach(sizes, tables, ("brief", 24), &busy_until(6, 16, 6));
    teach_shaped(sizes, tables, ("spike", 24), (&[16, 16, 16, 16, 800], 64));
    scene
}

fn id(text: &str) -> JobId {
    JobId::parse(text).unwrap()
}

/// The job and the figures of the latest `cpu-curve` refusal of `on` since the last call: what the
/// host counted, what the job added, the limit, and the offset the host's sum is largest at.
fn cpu_refusal(engine: &mut Engine, on: &str) -> Option<(String, u64, u64, u64, u64)> {
    let refused = engine.take_refused();
    let (job, figures) = refused.latest(&host(on), RefusalKind::CpuCurve)?;
    let offset = figures.terms.as_ref()?.offset_ms;
    let found = (job.to_string(), figures.counted, figures.new, figures.limit);
    Some((found.0, found.1, found.2, found.3, offset))
}

/// The placements and the waiting jobs of `walked`, as `job@host` and job ids.
fn decided(walked: &Walked) -> (Vec<String>, Vec<String>) {
    let placed = walked.0.iter().map(|(job, on)| format!("{job}@{on}"));
    let waiting = walked.1.iter().map(|(job, _)| job.to_string());
    (placed.collect(), waiting.collect())
}

/// Asserts a job behind the held one whose end the walk cannot tell takes the held host when it
/// fits beside the held job: `huge` (60 000 m) fits `a` only once its 40 000 m of `fill` end, so it
/// holds `a` from 10 s; a job of a class never taught is its cold 22 000 m for 62 s, which `a`
/// holds beside the fills now (62 000 m) and beside `huge` from 10 s (82 000 m), so it is placed on
/// `a`, and so is a job that named 4000 m, for its life, beside both (86 000 m from 10 s). Before,
/// neither had an end the walk could tell, and a held host took only what ended by its start.
/// Catches a held host closed to a job that fits the sum with the held job in it.
#[test]
fn a_job_whose_end_the_walk_cannot_tell_takes_the_held_host_when_it_fits_beside_the_held_job() {
    let mut scene = scene();
    let mut queue = scene.queue(("huge", 1), "huge");
    queue.push(queued_of(&scene.tables, "fresh-00", "fresh"));
    let named = spec_of_class("named", 4_000, GIB);
    queue.push(queued_spec(&scene.tables, "named-00", named));
    let walked = scene.pass(&mut queue, NOW_MS, None);
    let placed = ["fresh-00@a", "named-00@a"].map(str::to_owned).to_vec();
    assert_eq!(decided(&walked), (placed, vec!["huge-00".to_owned()]));
}

/// Asserts a job behind the held one whose curve meets the held job's over the host's cores is
/// refused there, with the held job counted where it starts: beside `huge`, held on `a` from 10 s, a
/// job that named 30 000 m fits the fills now (70 000 m) and not `huge` (90 000 m), so it is refused
/// as `cpu-curve` with 60 000 m counted at 10 s, 30 000 m new and the 88 000 m of the cores; a job
/// that named 4000 m behind it is placed on `a` (64 000 m from 10 s). Catches a held host judged
/// without the held job's curve, and one where the held job counts from now.
#[test]
fn a_job_whose_curve_meets_the_held_jobs_over_the_cores_is_refused_on_the_held_host() {
    let mut scene = scene();
    let mut queue = scene.queue(("huge", 1), "huge");
    for (name, millis) in [("named-00", 30_000), ("small-00", 4_000)] {
        let spec = spec_of_class(name, millis, GIB);
        queue.push(queued_spec(&scene.tables, name, spec));
    }
    let _ = scene.engine.take_refused();
    let walked = scene.pass(&mut queue, NOW_MS, None);
    let waiting = ["huge-00", "named-00"].map(str::to_owned).to_vec();
    assert_eq!(decided(&walked), (vec!["small-00@a".to_owned()], waiting));
    let refused = cpu_refusal(&mut scene.engine, "a");
    let named = ("named-00".to_owned(), 60_000, 30_000, CORES, 10_000);
    assert_eq!(refused, Some(named));
}

/// Asserts a job behind the held one that ends before the held start takes the held host, its end
/// told or not: a job of `brief` (a core for 6 s, no memory run, so no end the walk can tell) and a
/// job of `pin` (a core for 6 s, its end told) are both placed on `a`, held for `huge` from 10 s.
/// Catches a fit with the held job in it that refuses what overlaps nothing of it.
#[test]
fn a_job_that_ends_before_the_held_start_takes_the_held_host_its_end_told_or_not() {
    let mut scene = scene();
    let mut queue = scene.queue(("huge", 1), "huge");
    queue.extend(scene.queue(("brief", 1), "brief"));
    queue.extend(scene.queue(("pin", 1), "pin"));
    let walked = scene.pass(&mut queue, NOW_MS, None);
    let placed = ["brief-00@a", "pin-00@a"].map(str::to_owned).to_vec();
    assert_eq!(decided(&walked), (placed, vec!["huge-00".to_owned()]));
}

/// The host port the job at the front of the queue declares in the test of a hold at start 0.
const PORT: u16 = 9_000;

/// Asserts a job held at start 0 on a curve host takes behind it every job that fits the host's sum
/// with the held job's curve in it from 0, and refuses the rest as `cpu-curve`: `a` runs five jobs
/// of `fill` (20 000 m, ending 10 s from now) and a job that holds host port 9000, which the job of
/// `huge` at the front of the queue, `port-huge-00`, declares, so it (60 000 m for 60 s), whose CPU
/// fits `a` now (80 000 m), has no start the walk can tell there, and holds `a`, the one curve host
/// it could run on, at start 0. A job that named 10 000 m behind it, which fits the fills alone
/// (30 000 m) and fits `huge` from any start of 10 s or later (70 000 m), is refused as `cpu-curve`
/// with 80 000 m counted at offset 0, 10 000 m new and the 88 000 m of the cores; a job that named
/// 4000 m, whose end the walk cannot tell, is placed on `a` (84 000 m). Catches a hold at start 0
/// that closes the host to every job behind it, one that leaves the held job's curve out of the
/// sum, and one that counts it from a later start.
#[test]
fn a_job_held_at_start_0_takes_behind_it_what_fits_the_sum_with_its_term_from_0() {
    let mut scene = Scene::new(mode(Curves::On), &[("a", 5, 30)]);
    let (sizes, tables) = (scene.engine.sizes(), &scene.tables);
    teach(sizes, tables, ("huge", 24), &busy_until(60, 960, 60));
    port_held(&mut scene.engine, "a", PORT);
    let huge = declaring(queued_of(&scene.tables, "huge-model", "huge").spec, PORT);
    let mut queue = vec![queued_spec(&scene.tables, "port-huge-00", huge)];
    for (name, millis) in [("named-00", 10_000), ("small-00", 4_000)] {
        let spec = spec_of_class(name, millis, GIB);
        queue.push(queued_spec(&scene.tables, name, spec));
    }
    let open = BTreeMap::from([(host("a"), forwarding(PORT, None))]);
    let _ = scene.engine.take_refused();
    let walked = scene.pass(&mut queue, NOW_MS, Some(&open));
    let waiting = ["port-huge-00", "named-00"].map(str::to_owned).to_vec();
    assert_eq!(decided(&walked), (vec!["small-00@a".to_owned()], waiting));
    let refused = cpu_refusal(&mut scene.engine, "a");
    let named = ("named-00".to_owned(), 80_000, 10_000, CORES, 0);
    assert_eq!(refused, Some(named));
}

/// Host `a` with eight jobs of `fill` (32 000 m) 29.5 s old, so they end 10.5 s after [`NOW_MS`].
fn half_second_scene() -> Scene {
    let mut scene = Scene::new(mode(Curves::On), &[("a", 0, 0)]);
    let (sizes, tables) = (scene.engine.sizes(), &scene.tables);
    teach(sizes, tables, ("huge", 24), &busy_until(60, 960, 60));
    teach_shaped(sizes, tables, ("spike", 24), (&[16, 16, 16, 16, 800], 64));
    let model = queued_of(&scene.tables, "fill-model-a", "fill");
    for at in 0..8 {
        let name = format!("fill-a-{at:02}");
        let age = (Some(&model), Some(29_500));
        live(&mut scene.engine, "a", (&name, FILL_MILLIS), age);
    }
    scene
}

/// Asserts a walk resumed 1 s after the last one holds the host again from the start its own sums
/// tell, and judges the job behind beside the held job there: at [`NOW_MS`] `huge` holds `a` from
/// 10.5 s, where the fills (32 000 m) end; 1 s later they end 9.5 s ahead, and `huge` starts there.
/// A job of `spike` queued since, whose 50 000 m of its 9th and 10th seconds fit beside the fills
/// (82 000 m) and beside `huge` from 10.5 s, does not fit beside `huge` from 9.5 s (110 000 m): the
/// resumed walk refuses it as `cpu-curve`, 60 000 m counted at 9.5 s, as a walk of the whole queue
/// at that time does, and places nothing. Before, the resumed walk kept the start of 10.5 s, counted
/// from the later walk, and placed it on `a`, its end (10 s) being by then. Catches a held start
/// kept from an earlier walk's sums while the sums it is judged against are built again.
#[test]
fn a_resumed_walk_holds_the_host_again_from_the_start_its_own_sums_tell() {
    let later = NOW_MS + 1_000;
    let open: std::collections::BTreeMap<HostId, OpenHost> =
        [(host("a"), OpenHost::default())].into();
    let mut whole = half_second_scene();
    let mut queue = whole.queue(("huge", 1), "huge");
    queue.extend(whole.queue(("spike", 1), "spike"));
    let _ = whole.engine.take_refused();
    let walked = whole.walk(&mut queue, later, Some(&open));
    let waiting = ["huge-00", "spike-00"].map(str::to_owned).to_vec();
    assert_eq!(decided(&walked), (Vec::new(), waiting));
    let refused = cpu_refusal(&mut whole.engine, "a");
    let spike = ("spike-00".to_owned(), 60_000, 50_000, CORES, 9_500);
    assert_eq!(refused, Some(spike.clone()));

    let mut resumed = half_second_scene();
    let mut queue = resumed.queue(("huge", 1), "huge");
    let engine = &mut resumed.engine;
    engine.heard(&host("a"), None, at(NOW_MS));
    let (placed, _, end) = engine.walk_from((&queue, 0, None), &open, at(NOW_MS), true);
    assert!(placed.is_empty());
    queue.extend(resumed.queue(("spike", 1), "spike"));
    let engine = &mut resumed.engine;
    engine.heard(&host("a"), None, at(later));
    let _ = engine.take_refused();
    let (placed, waiting, _) = engine.walk_from((&queue, 1, Some(end)), &open, at(later), true);
    assert!(placed.is_empty());
    assert_eq!(waiting, vec![(id("spike-00"), true)]);
    assert_eq!(cpu_refusal(&mut resumed.engine, "a"), Some(spike));
}
