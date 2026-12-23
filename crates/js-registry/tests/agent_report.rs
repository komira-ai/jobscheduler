//! What the host's agent says of itself as the registry lists it: the start time its hello gave,
//! kept for the session, and its own resident memory in the latest reading, kept beside the
//! scheduler's load with that reading.

mod support;

use js_agent_wire::{Heartbeat, Hello, NodeLoad as Wire};
use js_registry::HostView;
use support::*;

fn wire(seq: u64, resident: Option<u64>) -> Wire {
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
        host_swap_used_bytes: None,
        jobs_memory_bytes: None,
        nonjob_memory_bytes: None,
        agent_rss_bytes: resident,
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

/// Asserts the agent start time a host lists: the one its hello gave (0 included), none for a
/// hello that gave none, the one of the newest hello after another, and the same while the host
/// is lost, since it is a fact of the session, not a reading. Catches a time dropped between the
/// hello and the listing, one kept from an earlier hello, and a time invented for an agent that
/// sent none.
#[test]
fn the_agent_start_time_is_the_last_hellos() {
    let fx = fixture(1);
    let said = |start: Option<u64>| Hello {
        agent_start_secs: start,
        ..hello("a")
    };
    fx.hello(&said(Some(1_700_000_000)), &cred("t")).unwrap();
    assert_eq!(view(&fx).agent_start_secs, Some(1_700_000_000));
    fx.pass_grace();
    assert_eq!(
        view(&fx).agent_start_secs,
        Some(1_700_000_000),
        "a lost host"
    );
    fx.hello(&said(Some(0)), &cred("t")).unwrap();
    assert_eq!(view(&fx).agent_start_secs, Some(0));
    fx.pass_grace();
    fx.hello(&said(None), &cred("t")).unwrap();
    assert_eq!(view(&fx).agent_start_secs, None);
}

/// Asserts that the agent's resident memory is listed with the reading it came in: none before a
/// load, replaced by a newer reading's (including one with none), kept by an older or repeated
/// reading, 0 listed as 0, and cleared by a beat without a load and by a load that fails vetting.
/// Catches a figure that outlives its reading and one of an older reading beside a newer load.
#[test]
fn the_agent_memory_follows_the_latest_reading() {
    let fx = fixture(1);
    let a = fx.join("a", "t");
    assert_eq!(view(&fx).agent_rss_bytes, None);
    beat_with(&fx, a, Some(wire(5, Some(50 << 20))));
    assert_eq!(view(&fx).agent_rss_bytes, Some(50 << 20));
    beat_with(&fx, a, Some(wire(4, Some(9))));
    assert_eq!(view(&fx).agent_rss_bytes, Some(50 << 20));
    beat_with(&fx, a, Some(wire(6, Some(0))));
    assert_eq!(view(&fx).agent_rss_bytes, Some(0));
    beat_with(&fx, a, Some(wire(7, None)));
    assert_eq!(view(&fx).load.unwrap().seq, 7);
    assert_eq!(view(&fx).agent_rss_bytes, None);
    beat_with(&fx, a, Some(wire(8, Some(4))));
    beat_with(&fx, a, None);
    assert_eq!(view(&fx).load, None);
    assert_eq!(view(&fx).agent_rss_bytes, None);
    beat_with(&fx, a, Some(wire(9, Some(5))));
    assert_eq!(view(&fx).agent_rss_bytes, Some(5));
    let over = js_agent_wire::limits::MAX_MEMORY_BYTES + 1;
    beat_with(&fx, a, Some(wire(10, Some(over))));
    assert_eq!(view(&fx).load, None);
    assert_eq!(view(&fx).agent_rss_bytes, None);
}

/// Asserts that a lost host lists no agent memory, as it lists no load, and that it is listed
/// again with the old reading when a beat that repeats its `seq` revives the host. Catches the
/// memory of a dead session shown as current.
#[test]
fn a_lost_host_lists_no_agent_memory() {
    let fx = fixture(1);
    let a = fx.join("a", "t");
    beat_with(&fx, a, Some(wire(3, Some(2))));
    fx.pass_grace();
    assert_eq!(view(&fx).agent_rss_bytes, None);
    beat_with(&fx, a, Some(wire(3, Some(2))));
    assert_eq!(view(&fx).agent_rss_bytes, Some(2));
}
