//! What a `memory-curve` refusal of a walk says filled the host's memory charge at the slot it
//! names ([`super::super::memory_terms`]), read from the walk's own charge: the running jobs and
//! the walk's placements, by job and by class, and the terms of `H(k) = S(k) + L + R`, which sum
//! to what the host counted. The scene is the memory charge's own (`memory_room_tests`): host `a`
//! held to 20 GiB, running a job of `compile` 30 s old, past its peak, on a host the mean charge
//! charges.

use std::time::Duration;

use js_sched::RefusalKind;

use super::tests::{flat_of, hear, naming, open_of, placed_on, running, walk, world};
use crate::engine::jobs::PassMetrics;
use crate::engine::rig::host;
use crate::sizes::Curves;
use crate::sizes::curve_rig::{capture_debug_targets, queued_of};

/// The farm time of the walks, in milliseconds.
const NOW_MS: u64 = 5_000_000;

const MIB: u64 = 1 << 20;
const GIB: u64 = 1 << 30;

/// The memory the room holds host `a` to.
const ROOM: u64 = 20 * GIB;

/// The memory the scheduler's hosts have.
const BIG: u64 = 256 * GIB;

/// Metrics that keep nothing.
struct Quiet;

impl PassMetrics for Quiet {
    fn job_placed(&self, _: Duration) {}

    fn store_write_failed(&self) {}
}

/// Asserts the line a pass logs for a host refused as `memory-curve` beside a job the same walk
/// placed there. Host `a` runs `run-1` of `compile` 30 s old (charged 1 GiB by its remaining row,
/// what the runs held at each age ahead, no margin; it reports nothing) and its reading
/// shows that much in use; of two queued jobs of `compile`, `c-1` is placed (charged 10 GiB at
/// slot 0, its remaining row from age 0) and `c-2` refused at slot 0 (11 GiB counted + 10 GiB
/// new, its remaining row from age 0, > 20 GiB). The pass's line reads, after the figures it always
/// had, `slot=0 ahead=0s`, the jobs' charge there (both jobs), no leases, no residual, the
/// reading, no job reporting, and `c-1` first (`age=-`: placed by this walk, not started) then
/// `run-1` (`age=30s`), both `by=curve`, and one class `compile` of two jobs. `jobs + leases +
/// residual` is the `counted` of the figures. Catches a refusal that does not say what filled
/// the charge, a placement of the same walk left out of the terms (so they no longer sum to
/// `counted`), and figures whose old text changed.
#[test]
fn a_memory_curve_refusal_names_the_jobs_and_classes_that_fill_the_charge() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let flat = flat_of("compile", BIG);
    let model = queued_of(&tables, "model", "compile");
    let booked = running(
        &mut engine,
        ("a", "run-1"),
        (Some(&model), flat),
        Some(30_000),
    );
    hear(&mut engine, "a", (1, GIB), NOW_MS - 1_000);
    let queued = [
        queued_of(&tables, "c-1", "compile"),
        queued_of(&tables, "c-2", "compile"),
    ];
    let open = open_of(&[("a", Some(ROOM))]);
    let placed = walk(&mut engine, &queued, &open, &[("a", booked)], NOW_MS);
    assert_eq!(placed_on(&placed), ["c-1@a"]);

    let refused = engine.take_refused();
    let (job, latest) = refused
        .latest(&host("a"), RefusalKind::MemoryCurve)
        .unwrap();
    assert_eq!(job.to_string(), "c-2");
    assert_eq!((latest.counted, latest.new), (11 * GIB, 10 * GIB));
    let terms = refused.memory_terms(&host("a")).unwrap();
    assert_eq!(terms.slot, 0);
    assert_eq!(terms.jobs + terms.leases + terms.residual, latest.counted);

    let (lines, guard) = capture_debug_targets();
    refused.announce(&Quiet);
    drop(guard);
    let logged = lines.taken();
    let said: Vec<&String> = logged
        .iter()
        .filter(|line| line.contains("a host refused queued jobs in this pass"))
        .collect();
    assert_eq!(said.len(), 1, "{logged:?}");
    let (counted, new, low, peak) = (11 * GIB / MIB, 10 * GIB / MIB, GIB / MIB, 10 * GIB / MIB);
    let expected = format!(
        "memory-curve x1 (latest job c-2: counted {counted}MiB + new {new}MiB > limit 20480MiB \
         slot=0 ahead=0s jobs={counted}MiB leases=0MiB residual=0MiB reading={low}MiB \
         reported=0/2 held=0MiB above_held=0MiB top=[c-1 compile age=- charge={peak}MiB \
         held=- by=curve; run-1 compile age=30s charge={low}MiB held=- by=curve] \
         classes=[compile n=2 charge={counted}MiB held=0MiB] undercharged=[])"
    );
    assert!(said[0].contains(&expected), "{}\n{expected}", said[0]);
}

/// Asserts a walk that places a job on a host it keeps no charge of (never heard, so its memory
/// is judged flat) keeps no part of it and books no `memory-curve` refusal there, so no terms.
/// Catches a placement kept for a host whose charge the walk does not hold.
#[test]
fn a_host_without_a_fresh_reading_keeps_no_memory_terms() {
    let (mut engine, tables) = world((Curves::On, naming(&["a"])), &["a"], BIG);
    let queued = [queued_of(&tables, "c-1", "compile")];
    let open = open_of(&[("a", Some(ROOM))]);
    let placed = walk(&mut engine, &queued, &open, &[], NOW_MS);
    assert_eq!(placed_on(&placed), ["c-1@a"]);
    let refused = engine.take_refused();
    assert_eq!(refused.memory_terms(&host("a")), None);
}
