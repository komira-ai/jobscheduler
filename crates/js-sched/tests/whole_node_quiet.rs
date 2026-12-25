//! The caps on a whole-machine request that takes a quiet worker at once
//! ([`Scheduler::with_whole_node`]): the take adds one whole worker and no draining one,
//! so the ceiling and `keep_for_ordinary` apply to it and `max_draining` does not. A
//! request the caps stop stays queued and [`Scheduler::whole_wait`] says why. Also how workers of every
//! platform count toward one pool. Every time is farm time fed to the scheduler.

#[macro_use]
#[path = "booked/mod.rs"]
mod booked;
#[allow(dead_code, reason = "each test binary uses some of the stand-in")]
#[path = "digest/mod.rs"]
mod digest;
#[allow(dead_code, reason = "each test binary uses some of the rig")]
#[path = "whole_rig/mod.rs"]
mod whole_rig;

use js_caps::NodeCaps;
use js_sched::{DaemonInstance, Event, Request, Scheduler, WholeWait};
use js_types::sched::{LeaseKind, NodePhase, OperationId, WorkerId};
use js_whole::WholeNodeConfig;
use js_whole::caps::Blocked;

use crate::whole_rig::{CAPACITY, Farm, request, secs, w};

fn cfg(edit: impl FnOnce(&mut WholeNodeConfig)) -> WholeNodeConfig {
    let mut c = WholeNodeConfig {
        max_draining: 9,
        drain_deadline_ms: Some(3_600_000),
        ..WholeNodeConfig::dedicated(Some(9))
    };
    edit(&mut c);
    c
}

/// A farm of quiet workers `names` (no lease on any).
fn quiet(config: WholeNodeConfig, names: &[&str]) -> Farm {
    let mut f = Farm::new(
        Scheduler::new(1)
            .with_load_config(booked::current())
            .with_whole_node(config),
    );
    for name in names {
        f.worker(name);
    }
    f
}

/// Submits a whole-machine request and runs a round: the worker it is granted, if any.
fn ask(f: &mut Farm) -> Option<WorkerId> {
    let op = f.submit_whole(Some(secs(600)));
    let grants = f.grants();
    let grant = grants.into_iter().find(|g| g.operation == op)?;
    f.start(&grant);
    Some(grant.worker)
}

/// The operation of the last request `ask` made.
fn last(f: &Farm) -> OperationId {
    OperationId(f.s.next_operation().0 - 1)
}

both_rules! {
/// Catches: a quiet worker taken past `max_whole_node`: with one as the cap, the first
/// request is granted `a`, and the second, though `b` is quiet, is not granted and says
/// the ceiling stopped it.
fn a_quiet_worker_is_not_taken_at_max_whole_node() {
    let mut f = quiet(cfg(|c| c.max_whole_node = Some(1)), &["a", "b"]);
    assert!(ask(&mut f).is_some());
    assert_eq!(ask(&mut f), None);
    let second = last(&f);
    assert_eq!(
        f.s.whole_wait(second),
        Some(WholeWait::Cap(Blocked::Ceiling))
    );
    assert_eq!(f.held_for(second), None);
    assert_eq!(f.s.whole_mark(second), None);
}
}

both_rules! {
/// Catches: the cap one too low for a quiet take: with two as the cap both requests are
/// granted a worker, and the third is not.
fn one_below_max_whole_node_a_quiet_worker_is_taken() {
    let mut f = quiet(cfg(|c| c.max_whole_node = Some(2)), &["a", "b", "c"]);
    let a = ask(&mut f).unwrap();
    let b = ask(&mut f).unwrap();
    assert_ne!(a, b);
    assert_eq!(ask(&mut f), None);
}
}

both_rules! {
/// Catches: settings with no `max_whole_node` (a pool with no machine count) that let more
/// workers be whole than serve the pool, or none (an unset count read as zero), or a waiting
/// request not served when room returns: with three quiet workers each of three requests is
/// granted its own worker, the fourth holds nothing (the summary's ceiling is the three
/// workers, all whole); once one lease ends it is granted, and a fifth request waits until a
/// fourth worker joins.
fn with_no_max_whole_node_the_workers_that_joined_bound_the_whole_ones() {
    let mut f = quiet(cfg(|c| c.max_whole_node = None), &["a", "b", "c"]);
    let mut granted = Vec::new();
    for _ in 0..3 {
        let op = f.submit_whole(Some(secs(600)));
        let grant = f.grants().into_iter().find(|g| g.operation == op).unwrap();
        f.start(&grant);
        granted.push(grant);
    }
    let workers: std::collections::BTreeSet<_> = granted.iter().map(|g| &g.worker).collect();
    assert_eq!(workers.len(), 3);
    assert_eq!(ask(&mut f), None);
    let fourth = last(&f);
    assert_eq!(f.held_for(fourth), None);
    assert_eq!(f.s.whole_mark(fourth), None);
    let summary = f.s.whole_summary().unwrap();
    assert_eq!(
        (summary.max_whole_node, summary.whole, summary.ceiling),
        (None, 3, 3)
    );
    f.finish(&granted[0]);
    let at = f.now + 1_000;
    let grants = f.advance(at);
    assert_eq!(grants.len(), 1);
    assert_eq!(grants[0].operation, fourth);
    assert_eq!(grants[0].worker, granted[0].worker);
    f.start(&grants[0]);
    assert_eq!(ask(&mut f), None);
    let fifth = last(&f);
    f.worker("d");
    let at = f.now + 1_000;
    let grants = f.advance(at);
    assert_eq!(grants.len(), 1);
    assert_eq!((grants[0].operation, &grants[0].worker), (fifth, &w("d")));
}
}

both_rules! {
/// Catches: a set `max_whole_node` dropped when the pool has more workers than it: with two
/// as the cap and four quiet workers, two requests are granted and the third waits for the
/// ceiling though two workers are quiet.
fn max_whole_node_caps_a_pool_with_more_workers() {
    let mut f = quiet(cfg(|c| c.max_whole_node = Some(2)), &["a", "b", "c", "d"]);
    assert!(ask(&mut f).is_some());
    assert!(ask(&mut f).is_some());
    assert_eq!(ask(&mut f), None);
    assert_eq!(
        f.s.whole_wait(last(&f)),
        Some(WholeWait::Cap(Blocked::Ceiling))
    );
}
}

both_rules! {
/// Catches: whole requests placed in one round not counted against each other: with one
/// as the cap and two quiet workers, two requests queued before the same round yield one
/// grant, and the other waits with the ceiling as its reason.
fn two_requests_in_one_round_are_one_grant_at_cap_one() {
    let mut f = quiet(cfg(|c| c.max_whole_node = Some(1)), &["a", "b"]);
    let first = f.submit_whole(Some(secs(600)));
    let second = f.submit_whole(Some(secs(600)));
    let grants = f.grants();
    assert_eq!(grants.len(), 1);
    assert_eq!(grants[0].operation, first);
    assert_eq!(
        f.s.whole_wait(second),
        Some(WholeWait::Cap(Blocked::Ceiling))
    );
}
}

both_rules! {
/// Catches: a request refused for the ceiling forgotten when room returns: it stays
/// queued, and once the first lease is released it is granted the worker.
fn a_refused_quiet_take_is_granted_when_a_whole_lease_ends() {
    let mut f = quiet(cfg(|c| c.max_whole_node = Some(1)), &["a", "b"]);
    let first = f.submit_whole(Some(secs(600)));
    let grant = f.grants().pop().unwrap();
    assert_eq!(grant.operation, first);
    f.start(&grant);
    assert_eq!(ask(&mut f), None);
    f.finish(&grant);
    let at = f.now + 1_000;
    let grants = f.advance(at);
    assert_eq!(grants.len(), 1);
}
}

both_rules! {
/// Catches: a request that holds a mark refused the quiet worker for the ceiling its own
/// mark fills: with one as the cap, the request holds `a` (busy), `b` comes up quiet, and
/// it takes `b` (its mark becomes a lease, still one whole worker).
fn a_marked_request_takes_a_quiet_worker_at_the_ceiling() {
    let mut f = Farm::new(
        Scheduler::new(1)
            .with_load_config(booked::current())
            .with_whole_node(cfg(|c| c.max_whole_node = Some(1))),
    );
    f.worker("a");
    f.lease(secs(600));
    let op = f.submit_whole(Some(secs(600)));
    assert!(f.grants().is_empty());
    assert!(f.s.whole_mark(op).is_some());
    f.worker("b");
    let grants = f.grants();
    assert_eq!(grants.len(), 1);
    assert_eq!(grants[0].worker, w("b"));
}
}

both_rules! {
/// Catches: `keep_for_ordinary` at or above the capable workers (ceiling zero) leaving a
/// whole request placed or marked: with two workers and two kept, a request is not
/// granted a quiet worker and holds nothing; on busy workers it holds nothing either, and
/// both say the floor stopped it.
fn nothing_is_placed_or_marked_when_the_floor_leaves_no_ceiling() {
    for kept in [2, 3] {
        let mut f = quiet(cfg(|c| c.keep_for_ordinary = kept), &["a", "b"]);
        assert_eq!(ask(&mut f), None);
        let op = last(&f);
        assert_eq!(
            f.s.whole_wait(op),
            Some(WholeWait::Cap(Blocked::KeepForOrdinary))
        );
        assert_eq!((f.held_for(op), f.s.whole_mark(op)), (None, None));
    }
    let mut f = Farm::new(
        Scheduler::new(1)
            .with_load_config(booked::current())
            .with_whole_node(cfg(|c| c.keep_for_ordinary = 2)),
    );
    for name in ["a", "b"] {
        f.worker(name);
        f.lease_on(name, secs(600));
    }
    let op = f.submit_whole(Some(secs(600)));
    assert!(f.grants().is_empty());
    assert_eq!(
        f.s.whole_wait(op),
        Some(WholeWait::Cap(Blocked::KeepForOrdinary))
    );
    assert_eq!((f.held_for(op), f.s.whole_mark(op)), (None, None));
}
}

both_rules! {
/// Catches: the ceiling taken from the capable workers when `max_whole_node` is lower:
/// with five workers and two as the cap, the first two requests hold a worker each; two
/// of the three workers they do not hold are quarantined (capable falls to three, the
/// ceiling stays two because the cap binds), both marks stay, and a third request is
/// stopped by the ceiling, not by the floor.
fn a_falling_capable_count_does_not_lower_a_ceiling_the_cap_binds() {
    let mut f = Farm::new(
        Scheduler::new(1)
            .with_load_config(booked::current())
            .with_whole_node(cfg(|c| c.max_whole_node = Some(2))),
    );
    for name in ["a", "b", "c", "d", "e"] {
        f.worker(name);
        f.lease_on(name, secs(600));
    }
    let first = f.submit_whole(Some(secs(600)));
    f.advance(10_000);
    let second = f.submit_whole(Some(secs(600)));
    f.advance(20_000);
    let held = [
        f.held_for(first).unwrap().clone(),
        f.held_for(second).unwrap().clone(),
    ];
    let spare = ["a", "b", "c", "d", "e"]
        .map(w)
        .into_iter()
        .filter(|name| !held.contains(name));
    for name in spare.take(2) {
        {
            f.feed(Event::Phase {
                worker: name,
                phase: NodePhase::Quarantined("scan dirty".to_owned()),
            });
        }
    }
    let third = f.submit_whole(Some(secs(600)));
    f.advance(30_000);
    assert!(f.s.whole_mark(first).is_some());
    assert!(f.s.whole_mark(second).is_some());
    assert_eq!(
        f.s.whole_wait(third),
        Some(WholeWait::Cap(Blocked::Ceiling))
    );
}
}

/// A mac worker, which serves whole machines like the linux ones.
fn mac(f: &mut Farm, name: &str) {
    f.feed(Event::WorkerUp {
        worker: w(name),
        instance: DaemonInstance::new(name),
        predecessor_stopped: false,
        capacity: CAPACITY,
        caps: NodeCaps::from_report([("arch", "arm64"), ("os", "macos")])
            .unwrap()
            .with_drivers(["container", "native-whole-machine"]),
    });
    f.workers.push(w(name));
}

both_rules! {
/// Catches: the ceiling kept per platform: a pool of one linux and one mac worker, both
/// quiet, with one as the cap: the first request is granted one worker and the second
/// (which only the other platform's worker could run) is stopped by the ceiling.
fn workers_of_every_platform_count_toward_one_ceiling() {
    let mut f = quiet(cfg(|c| c.max_whole_node = Some(1)), &["linux"]);
    mac(&mut f, "mac");
    assert_eq!(ask(&mut f), Some(w("linux")));
    f.next_n += 1;
    let on_mac = f.s.next_operation();
    f.submit(Request {
        needs: js_caps::Request::from_platform([("OSFamily", "macos")]).unwrap(),
        ..request(f.next_n, LeaseKind::WholeMachine)
    });
    assert!(f.grants().is_empty());
    assert_eq!(
        f.s.whole_wait(on_mac),
        Some(WholeWait::Cap(Blocked::Ceiling))
    );
}
}

both_rules! {
/// Catches: `max_draining` kept per platform: with one draining slot, a request for the
/// busy linux worker holds it, and a request for the busy mac worker is stopped by
/// `max_draining`.
fn workers_of_every_platform_count_toward_max_draining() {
    let mut f = Farm::new(
        Scheduler::new(1)
            .with_load_config(booked::current())
            .with_whole_node(cfg(|c| c.max_draining = 1)),
    );
    f.worker("linux");
    f.lease(secs(600));
    mac(&mut f, "mac");
    f.next_n += 1;
    f.submit(Request {
        needs: js_caps::Request::from_platform([("OSFamily", "macos")]).unwrap(),
        ..request(f.next_n, LeaseKind::Action)
    });
    let grants = f.grants();
    assert_eq!(grants.len(), 1, "the action is placed on the mac");
    f.start(&grants[0]);
    let on_linux = f.submit_whole(Some(secs(600)));
    f.advance(10_000);
    assert_eq!(f.held_for(on_linux), Some(&w("linux")));
    f.next_n += 1;
    let on_mac = f.s.next_operation();
    f.submit(Request {
        needs: js_caps::Request::from_platform([("OSFamily", "macos")]).unwrap(),
        ..request(f.next_n, LeaseKind::WholeMachine)
    });
    f.advance(20_000);
    assert_eq!(
        f.s.whole_wait(on_mac),
        Some(WholeWait::Cap(Blocked::MaxDraining))
    );
}
}

both_rules! {
/// Catches: `max_draining` applied to a quiet take, which drains nothing: with the one
/// draining slot taken by a linux request that holds the busy linux worker, a mac request
/// is still granted the quiet mac worker.
fn max_draining_does_not_stop_a_quiet_take() {
    let mut f = Farm::new(
        Scheduler::new(1)
            .with_load_config(booked::current())
            .with_whole_node(cfg(|c| c.max_draining = 1)),
    );
    f.worker("linux");
    f.lease(secs(600));
    let draining = f.submit_whole(Some(secs(600)));
    f.advance(10_000);
    assert_eq!(f.held_for(draining), Some(&w("linux")));
    mac(&mut f, "mac");
    f.next_n += 1;
    f.submit(Request {
        needs: js_caps::Request::from_platform([("OSFamily", "macos")]).unwrap(),
        ..request(f.next_n, LeaseKind::WholeMachine)
    });
    let grants = f.grants();
    assert_eq!(grants.len(), 1);
    assert_eq!(grants[0].worker, w("mac"));
}
}

/// `request` `n` of `kind`, a probe pinned to `host`.
fn probe(n: u8, kind: LeaseKind, host: &str) -> Request {
    Request {
        pin: Some(w(host)),
        ..request(n, kind)
    }
}

both_rules! {
/// Catches: a whole-machine probe that skips `max_whole_node`: with one as the cap and `a`
/// already held whole, a probe pinned to the cordoned, quiet `b` is not granted and stays
/// queued; once `a`'s lease ends it is granted `b`.
fn a_whole_machine_probe_is_held_to_max_whole_node() {
    let mut f = quiet(cfg(|c| c.max_whole_node = Some(1)), &["a", "b"]);
    f.submit_whole(Some(secs(600)));
    let held = f.grants().pop().expect("a is taken whole");
    assert_eq!(held.worker, w("a"));
    f.start(&held);
    f.feed(Event::Cordon { worker: w("b") });
    let op = f.s.next_operation();
    f.submit(probe(90, LeaseKind::WholeMachine, "b"));
    assert!(f.grants().is_empty());
    assert_eq!(f.s.state(op), Some(&js_sched::OpState::Queued));
    f.finish(&held);
    let grants = f.grants();
    assert_eq!(grants.len(), 1);
    assert_eq!((grants[0].operation, &grants[0].worker), (op, &w("b")));
}
}

both_rules! {
/// Catches: a whole-machine probe placed in a round not counted against the requests
/// after it: with one as the cap, a probe pinned to the cordoned `a` and an ordinary
/// whole-machine request queued behind it in one round yield one grant, the probe's, and
/// the other waits with the ceiling as its reason.
fn a_whole_machine_probe_counts_against_the_cap_in_its_round() {
    let mut f = quiet(cfg(|c| c.max_whole_node = Some(1)), &["a", "b"]);
    f.feed(Event::Cordon { worker: w("a") });
    let probing = f.s.next_operation();
    f.submit(probe(90, LeaseKind::WholeMachine, "a"));
    let other = f.submit_whole(Some(secs(600)));
    let grants = f.grants();
    assert_eq!(grants.len(), 1);
    assert_eq!((grants[0].operation, &grants[0].worker), (probing, &w("a")));
    assert_eq!(f.s.whole_wait(other), Some(WholeWait::Cap(Blocked::Ceiling)));
}
}
