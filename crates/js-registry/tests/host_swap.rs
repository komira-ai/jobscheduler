//! The host's swap as the registry lists it: the size its hello gave, kept for the session until
//! a heartbeat reports another, and the swap in use of its latest reading, kept beside the
//! scheduler's load with that reading.
//!
//! The swap facts a heartbeat reports after the hello (`Heartbeat::swap_bytes`,
//! `Heartbeat::zswap`): a beat that changes them gives the host a new claim, the listing shows
//! it, and the placer is told the host's new shape (`Placer::host_reshaped`) before it hears the
//! beat; a beat that changes nothing, and a late beat, tell it nothing.

mod support;

use std::sync::{Arc, Mutex};

use js_agent_wire::{Heartbeat, Hello, NodeLoad as Wire};
use js_registry::{HostView, Placer};
use js_types::sched::usage::NodeLoad;
use js_types::{HostId, Shape};
use support::*;

fn wire(seq: u64, swapped: Option<u64>) -> Wire {
    Wire {
        seq,
        mono_usec: 1_000_000 + seq,
        cpu_usage_usec: 0,
        host_cpu_usec: None,
        host_cpu_pressure_some_usec: None,
        actions_oom_events: None,
        working_set_bytes: 1 << 20,
        active_file_bytes: 0,
        host_nonfile_bytes: None,
        host_swap_used_bytes: swapped,
        jobs_memory_bytes: None,
        nonjob_memory_bytes: None,
        agent_rss_bytes: None,
        actions_cpu_limited: false,
        covered: Vec::new(),
        clocks: Vec::new(),
        minutes: Vec::new(),
        second_cpu_millis: Vec::new(),
        second_cpu_pressure_some_permille: Vec::new(),
        dropped: Default::default(),
    }
}

fn beat_with(fx: &Fixture, epoch: u64, load: Option<Wire>) {
    let beat = Heartbeat {
        load,
        ..fx.heartbeat("a", epoch)
    };
    fx.registry.heartbeat(&beat, &cred("t")).unwrap();
}

fn view(fx: &Fixture) -> HostView {
    fx.registry.hosts().remove(0)
}

/// Asserts the swap size a host lists: the one its hello gave (0, a host with no swap,
/// included), none for a hello that gave none, the one of the newest hello after another, and
/// the same while the host is lost, since it is a fact of the machine, not a reading. Catches a
/// size dropped between the hello and the listing, one kept from an earlier hello, and a size
/// invented for an agent that sent none.
#[test]
fn the_swap_size_is_the_last_hellos() {
    let fx = fixture(1);
    let said = |swap: Option<u64>| Hello {
        swap_bytes: swap,
        ..hello("a")
    };
    fx.hello(&said(Some(32 << 30)), &cred("t")).unwrap();
    assert_eq!(view(&fx).swap_bytes, Some(32 << 30));
    fx.pass_grace();
    assert_eq!(view(&fx).swap_bytes, Some(32 << 30), "a lost host");
    fx.hello(&said(Some(0)), &cred("t")).unwrap();
    assert_eq!(view(&fx).swap_bytes, Some(0));
    fx.pass_grace();
    fx.hello(&said(None), &cred("t")).unwrap();
    assert_eq!(view(&fx).swap_bytes, None);
}

/// Asserts that the swap in use is listed with the reading it came in: none before a load,
/// replaced by a newer reading's (including one with none), kept by an older or repeated
/// reading, 0 listed as 0, and cleared by a beat without a load and by a load that fails vetting.
/// Catches a figure that outlives its reading and one of an older reading beside a newer load.
#[test]
fn the_swap_in_use_follows_the_latest_reading() {
    let fx = fixture(1);
    let a = fx.join("a", "t");
    assert_eq!(view(&fx).host_swap_used_bytes, None);
    beat_with(&fx, a, Some(wire(5, Some(3 << 30))));
    assert_eq!(view(&fx).host_swap_used_bytes, Some(3 << 30));
    beat_with(&fx, a, Some(wire(4, Some(9))));
    assert_eq!(view(&fx).host_swap_used_bytes, Some(3 << 30));
    beat_with(&fx, a, Some(wire(6, Some(0))));
    assert_eq!(view(&fx).host_swap_used_bytes, Some(0));
    beat_with(&fx, a, Some(wire(7, None)));
    assert_eq!(view(&fx).load.unwrap().seq, 7);
    assert_eq!(view(&fx).host_swap_used_bytes, None);
    beat_with(&fx, a, Some(wire(8, Some(4))));
    beat_with(&fx, a, None);
    assert_eq!(view(&fx).load, None);
    assert_eq!(view(&fx).host_swap_used_bytes, None);
    beat_with(&fx, a, Some(wire(9, Some(5))));
    assert_eq!(view(&fx).host_swap_used_bytes, Some(5));
    let over = js_agent_wire::limits::MAX_MEMORY_BYTES + 1;
    beat_with(&fx, a, Some(wire(10, Some(over))));
    assert_eq!(view(&fx).load, None);
    assert_eq!(view(&fx).host_swap_used_bytes, None);
}

/// Asserts that a lost host lists no swap in use, as it lists no load, and that it is listed
/// again with the old reading when a beat that repeats its `seq` revives the host. Catches the
/// swap of a dead session shown as current.
#[test]
fn a_lost_host_lists_no_swap_in_use() {
    let fx = fixture(1);
    let a = fx.join("a", "t");
    beat_with(&fx, a, Some(wire(3, Some(2))));
    fx.pass_grace();
    assert_eq!(view(&fx).host_swap_used_bytes, None);
    beat_with(&fx, a, Some(wire(3, Some(2))));
    assert_eq!(view(&fx).host_swap_used_bytes, Some(2));
}

const GIB: u64 = 1 << 30;

/// A placer that writes down what it is told: each reshape with the swap facts of the shape,
/// and each beat heard.
#[derive(Default)]
struct Told(Mutex<Vec<String>>);

impl Told {
    fn said(&self) -> Vec<String> {
        std::mem::take(&mut *self.0.lock().unwrap())
    }
}

impl Placer for Told {
    fn host_reshaped(&self, host: &HostId, shape: &Shape) {
        let caps = shape.capabilities();
        let fact = |key: &str| caps.get(key).map_or("-", String::as_str).to_owned();
        let facts = format!("{} {}", fact("swap-bytes"), fact("zswap"));
        let memory = shape.resources().memory_bytes() / GIB;
        let line = format!("reshaped {} {facts} {memory}GiB", host.as_str());
        self.0.lock().unwrap().push(line);
    }

    fn heard(&self, host: &HostId, _: Option<&NodeLoad>) {
        self.0
            .lock()
            .unwrap()
            .push(format!("heard {}", host.as_str()));
    }
}

/// A pool with the placer `told`, host `a` admitted by a hello that says 8 GiB of swap and
/// zswap off: the fixture and the session's epoch.
fn joined(told: &Arc<Told>) -> (Fixture, u64) {
    let fx = with_placer(config(4), told.clone());
    let said = Hello {
        swap_bytes: Some(8 * GIB),
        zswap: Some(false),
        ..hello("a")
    };
    let epoch = fx.hello(&said, &cred("t")).unwrap().epoch;
    told.said();
    (fx, epoch)
}

/// A beat of `a` with the sequence `seq` reporting `swap_bytes` and `zswap`.
fn beat(fx: &Fixture, epoch: u64, seq: u64, facts: (Option<u64>, Option<bool>)) {
    let beat = Heartbeat {
        seq: Some(seq),
        swap_bytes: facts.0,
        zswap: facts.1,
        ..fx.heartbeat("a", epoch)
    };
    fx.registry.heartbeat(&beat, &cred("t")).unwrap();
}

/// The swap facts of the claim `a` is listed by, and its swap size.
fn listed(fx: &Fixture) -> (Option<String>, Option<String>, Option<u64>) {
    let view = fx.registry.hosts().remove(0);
    let caps = view.placement_shape().capabilities().clone();
    let fact = |key: &str| caps.get(key).cloned();
    (fact("swap-bytes"), fact("zswap"), view.swap_bytes)
}

/// Asserts a beat that reports 64 GiB and zswap on gives `a` a claim with both and lists its
/// swap size as 64 GiB, and tells the placer once, before the beat is heard, the shape with both
/// facts and the host's whole memory (16 GiB, as at its hello); a beat that repeats the facts,
/// and one that reports none, tell it nothing but the beat. Catches beat facts kept by the
/// registry and not told to the placer (the host would stay refused), a reshape told on every
/// beat, and a listing that keeps the hello's facts.
#[test]
fn a_beat_that_changes_the_swap_facts_reshapes_the_host_once() {
    let told = Arc::new(Told::default());
    let (fx, epoch) = joined(&told);
    assert_eq!(
        listed(&fx),
        (Some("8589934592".into()), None, Some(8 * GIB))
    );
    beat(&fx, epoch, 1, (Some(64 * GIB), Some(true)));
    let reshaped = "reshaped a 68719476736 true 16GiB";
    assert_eq!(told.said(), vec![reshaped.to_owned(), "heard a".to_owned()]);
    let big = (
        Some("68719476736".into()),
        Some("true".into()),
        Some(64 * GIB),
    );
    assert_eq!(listed(&fx), big);
    beat(&fx, epoch, 2, (Some(64 * GIB), Some(true)));
    beat(&fx, epoch, 3, (None, None));
    assert_eq!(
        told.said(),
        vec!["heard a".to_owned(), "heard a".to_owned()]
    );
    assert_eq!(listed(&fx), big);
}

/// Asserts a beat that reports zswap alone changes zswap and keeps the swap size, and that a
/// late beat (a sequence no newer than the newest taken) that reports other facts changes
/// nothing: the claim and the size stay those of the newest beat taken, and the placer is told
/// no reshape. Catches a late beat that takes a host back to the facts of an older reading, and
/// a beat with one fact that drops the other.
#[test]
fn a_late_beat_changes_no_swap_fact_and_one_fact_keeps_the_other() {
    let told = Arc::new(Told::default());
    let (fx, epoch) = joined(&told);
    beat(&fx, epoch, 4, (None, Some(true)));
    let on = (
        Some("8589934592".into()),
        Some("true".into()),
        Some(8 * GIB),
    );
    assert_eq!(listed(&fx), on);
    told.said();
    beat(&fx, epoch, 3, (Some(0), Some(false)));
    assert_eq!(told.said(), vec!["heard a".to_owned()]);
    assert_eq!(listed(&fx), on);
}

/// Asserts a beat that changes the swap facts is taken by a placer that keeps the trait's
/// default for a reshape (it is told nothing of it): the listing shows the new facts all the
/// same. Catches a default that refuses or loses the beat.
#[test]
fn a_placer_with_no_reshape_of_its_own_takes_the_beat() {
    let fx = with_placer(config(4), Arc::new(Holding::default()));
    let epoch = fx.join("a", "t");
    beat(&fx, epoch, 1, (Some(64 * GIB), Some(true)));
    let big = (
        Some("68719476736".into()),
        Some("true".into()),
        Some(64 * GIB),
    );
    assert_eq!(listed(&fx), big);
}
