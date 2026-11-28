//! Leaving the memory tests of an operation on some workers to the caller
//! (`Scheduler::set_memory_judged`): the scheduler makes neither the load predicate's memory
//! inequality nor the flat memory guard there, while CPU and every other check stay.
//! Logical time only.

#[path = "profile_rig/mod.rs"]
mod profile_rig;

use std::collections::BTreeSet;

use js_sched::{HostRefusal, LoadConfig, RefusalKind, Refusals};
use js_types::sched::{Resources, WorkerId};

use profile_rig::flat_ws;
use profile_rig::load_rig::{GIB, Rig, w, warm};
use profile_rig::{cluster_on, place};

/// The workers `names` names, as the hook takes them.
fn named(names: &[&str]) -> BTreeSet<WorkerId> {
    names.iter().map(|name| w(name)).collect()
}

/// The one refusal in `refusals`, nothing dropped.
fn only(refusals: Refusals) -> HostRefusal {
    assert_eq!(refusals.dropped, 0);
    assert_eq!(refusals.kept.len(), 1, "{:?}", refusals.kept);
    refusals.kept.into_iter().next().expect("one")
}

/// A host `a` of 8 GiB holding one action predicted at 8 GiB, and the operation of a second,
/// predicted at 4 GiB, queued: the flat path of the predicate refuses it for predicted memory.
fn full_of_memory() -> (Rig, js_types::sched::OperationId) {
    let mut r = Rig::on();
    r.up("a", Resources::new(100_000, 8 * GIB));
    r.action(1_000, GIB, Some(warm(1_000, 8 * GIB)));
    assert_eq!(r.tick().len(), 1);
    let op = r.action(1_000, GIB, Some(warm(1_000, 4 * GIB)));
    (r, op)
}

/// A host `a` of 32 GiB with a memory slack of 50% holding one action predicted at 20 GiB,
/// and the operation of a second predicted at 16 GiB: the predicate passes it and the flat
/// memory guard refuses it.
fn full_of_booked_memory() -> (Rig, js_types::sched::OperationId) {
    let mut r = Rig::new(LoadConfig {
        s_mem_permille: 500,
        ..LoadConfig::default()
    });
    r.up("a", Resources::new(100_000, 32 * GIB));
    r.action(1_000, GIB, Some(warm(1_000, 20 * GIB)));
    assert_eq!(r.tick().len(), 1);
    let op = r.action(1_000, GIB, Some(warm(1_000, 16 * GIB)));
    (r, op)
}

/// Behaviour: on the flat path, a worker whose predicted memory is full refuses an action
/// lease for predicted memory (8 GiB counted, 4 GiB new, limit 8 GiB); once the hook names
/// the worker the same operation is placed there on the next round and no refusal is kept.
///
/// Catches: a hook that is not read by the load predicate's flat memory inequality.
#[test]
fn a_judged_worker_takes_what_its_predicted_memory_would_refuse() {
    let (mut r, op) = full_of_memory();
    assert!(r.tick().is_empty());
    let refused = only(r.s.take_refusals()).refusal;
    assert_eq!(refused.kind, RefusalKind::PredictedMemory);
    assert_eq!(
        (refused.counted, refused.new, refused.limit),
        (8 * GIB, 4 * GIB, 8 * GIB)
    );
    r.s.set_memory_judged(op, named(&["a"]));
    let started = r.tick();
    assert_eq!(started.len(), 1);
    assert_eq!(started[0].worker, w("a"));
    assert_eq!(r.s.take_refusals(), Refusals::default());
}

/// Behaviour: over the horizon, a worker holding a lease charged by curve at 6 GiB refuses
/// a second of the same curve for predicted memory on a host of 8 GiB; once the hook names
/// the worker, the second is placed and no refusal is kept (neither the predicted-memory
/// inequality at minute 0 nor the flat guard, which 8 GiB held and 8 GiB new would refuse).
///
/// Catches: a hook read on the flat path only, so the horizon path still refuses.
#[test]
fn a_judged_worker_takes_what_its_memory_over_the_horizon_would_refuse() {
    let (mut r, curves) = cluster_on(LoadConfig::default(), Resources::new(100_000, 8 * GIB));
    let curve = flat_ws(&[10_000; 14], 6 * GIB);
    curves.set("first", &curve, 5);
    curves.set("same", &curve, 5);
    let first = place(&mut r, "first", warm(20_000, GIB));
    r.window_clocked("a", 5_000, GIB, &[first.lease], &[(first.lease, 0)], &[]);
    let op = r.keyed("same", 1_000, 8 * GIB, warm(20_000, GIB));
    assert!(r.tick().is_empty());
    assert_eq!(
        only(r.s.take_refusals()).refusal.kind,
        RefusalKind::PredictedMemory
    );
    r.s.set_memory_judged(op, named(&["a"]));
    assert_eq!(r.tick().len(), 1);
    assert_eq!(r.s.take_refusals(), Refusals::default());
}

/// Behaviour: a worker the flat memory guard refuses (20 GiB held, 16 GiB new, limit 32 GiB)
/// takes the lease once the hook names it.
///
/// Catches: a hook that skips the predicate's memory inequality and not the flat guard.
#[test]
fn a_judged_worker_takes_what_the_flat_memory_guard_would_refuse() {
    let (mut r, op) = full_of_booked_memory();
    assert!(r.tick().is_empty());
    let refused = only(r.s.take_refusals()).refusal;
    assert_eq!(refused.kind, RefusalKind::BookedMemory);
    assert_eq!(
        (refused.counted, refused.new, refused.limit),
        (20 * GIB, 16 * GIB, 32 * GIB)
    );
    r.s.set_memory_judged(op, named(&["a"]));
    assert_eq!(r.tick().len(), 1);
    assert_eq!(r.s.take_refusals(), Refusals::default());
}

/// Behaviour: a worker the hook does not name is refused by memory as ever, for the
/// predicate and for the guard, and another operation's set does not reach it: the refused
/// operation is judged on `b` alone and `a` still refuses it with its exact figures.
///
/// Catches: a set read as covering every worker, or every operation, not the one named.
#[test]
fn an_unjudged_worker_or_operation_is_still_refused_by_memory() {
    let (mut r, op) = full_of_memory();
    r.s.set_memory_judged(op, named(&["b"]));
    assert!(r.tick().is_empty());
    assert_eq!(
        only(r.s.take_refusals()).refusal.kind,
        RefusalKind::PredictedMemory
    );

    let (mut r, op) = full_of_booked_memory();
    r.s.set_memory_judged(op, named(&["b"]));
    assert!(r.tick().is_empty());
    assert_eq!(
        only(r.s.take_refusals()).refusal.kind,
        RefusalKind::BookedMemory
    );

    // Another operation's set: the second operation here stays refused.
    let (mut r, first) = full_of_memory();
    let other = r.action(1_000, GIB, Some(warm(1_000, 4 * GIB)));
    assert_ne!(first, other);
    r.s.set_memory_judged(first, named(&["a"]));
    let started = r.tick();
    assert_eq!(started.len(), 1, "only the operation named is placed");
}

/// Behaviour: a later call replaces the set, and an empty set restores the scheduler's
/// memory tests: after the call that named `a`, an empty one makes the full worker refuse
/// again, a set naming another worker too, and naming `a` places the lease.
///
/// Catches: a second call that adds to the first, or an empty set read as every worker.
#[test]
fn an_empty_set_restores_the_memory_tests() {
    let (mut r, op) = full_of_memory();
    r.s.set_memory_judged(op, named(&["a"]));
    r.s.set_memory_judged(op, BTreeSet::new());
    assert!(r.tick().is_empty());
    assert_eq!(
        only(r.s.take_refusals()).refusal.kind,
        RefusalKind::PredictedMemory
    );
    r.s.set_memory_judged(op, named(&["b"]));
    assert!(r.tick().is_empty(), "a set that names another worker");
    r.s.set_memory_judged(op, named(&["a"]));
    assert_eq!(r.tick().len(), 1);
}

/// Behaviour: the hook skips the memory tests and no other: a judged worker full of CPU
/// (four leases of two cores, limit 8 800 m) still refuses a lease by CPU.
///
/// Catches: a hook that skips the whole predicate, CPU included.
#[test]
fn a_judged_worker_is_still_refused_by_cpu() {
    let mut r = Rig::on();
    r.up("a", Resources::new(8_000, 32 * GIB));
    for _ in 0..4 {
        r.action(2_000, GIB, Some(warm(2_000, 0)));
    }
    assert_eq!(r.tick().len(), 4);
    let op = r.action(2_000, GIB, Some(warm(2_000, 0)));
    r.s.set_memory_judged(op, named(&["a"]));
    assert!(r.tick().is_empty());
    assert_eq!(only(r.s.take_refusals()).refusal.kind, RefusalKind::Cpu);
}

/// Behaviour: the kind the caller reports is named `memory-curve` and is the last of `ALL`.
///
/// Catches: a kind left out of `ALL`, or spelled otherwise in logs and metrics.
#[test]
fn the_memory_curve_kind_has_its_name() {
    assert_eq!(RefusalKind::MemoryCurve.as_str(), "memory-curve");
    assert_eq!(RefusalKind::ALL.last(), Some(&RefusalKind::MemoryCurve));
    assert_eq!(
        RefusalKind::ALL
            .iter()
            .filter(|k| **k == RefusalKind::MemoryCurve)
            .count(),
        1
    );
}
