//! The mount providers a host's agent reports down (`Heartbeat::providers_down`), as the
//! registry holds them for the placer: a beat's list replaces the one held, a beat without one
//! keeps it, a late beat changes nothing, and a hello ends it. The registry is driven directly,
//! on a manual clock, with hand-built heartbeats.

mod support;

use std::collections::{BTreeMap, BTreeSet};

use js_agent_wire::Heartbeat;
use js_types::HostId;
use support::*;

/// A beat of host `a` as a test sends it: its sequence number, the list it carries (none: the
/// field left out), and the list the registry holds after it.
type Beat = (
    u64,
    Option<&'static [&'static str]>,
    &'static [&'static str],
);

/// A beat of host `a` in `epoch` with the sequence number `seq` and the list `down`.
fn saying(fx: &Fixture, epoch: u64, seq: u64, down: Option<&[&str]>) -> Heartbeat {
    Heartbeat {
        seq: Some(seq),
        providers_down: down.map(|names| names.iter().map(|name| (*name).to_owned()).collect()),
        ..fx.heartbeat("a", epoch)
    }
}

/// What the registry holds down, for host `a` alone (the fixture joins no other).
fn held(names: &[&str]) -> BTreeMap<HostId, BTreeSet<String>> {
    let down: BTreeSet<String> = names.iter().map(|name| (*name).to_owned()).collect();
    match down.is_empty() {
        true => BTreeMap::new(),
        false => BTreeMap::from([(host("a"), down)]),
    }
}

/// Asserts the life of a host's report: none at the join; a beat that lists `tierstore` holds
/// it; a beat without the field keeps it; a late beat (an older sequence number) that lists
/// another provider changes nothing; a beat that lists two holds both; an empty list ends the
/// report; a list again, then a hello, which ends it too. It catches a list merged into the
/// held one instead of replacing it, a beat without the field read as "none down" (an older
/// agent's beats would end a report, and an unchanged beat would undo one), a late beat that
/// brings an older list back, and a report that outlives the session it was made in.
#[test]
fn a_beat_s_list_replaces_the_held_one_until_a_hello() {
    let fx = fixture(2);
    let epoch = fx.join("a", "t");
    assert_eq!(fx.registry.providers_down(), held(&[]));
    let beats: [Beat; 6] = [
        (1, Some(&["tierstore"]), &["tierstore"]),
        (2, None, &["tierstore"]),
        (1, Some(&["cache"]), &["tierstore"]),
        (3, Some(&["cache", "tierstore"]), &["cache", "tierstore"]),
        (4, Some(&[]), &[]),
        (5, Some(&["tierstore"]), &["tierstore"]),
    ];
    for (seq, down, expected) in beats {
        let beat = saying(&fx, epoch, seq, down);
        fx.registry.heartbeat(&beat, &cred("t")).unwrap();
        assert_eq!(
            fx.registry.providers_down(),
            held(expected),
            "{seq} {down:?}"
        );
    }
    fx.pass_grace();
    fx.join("a", "t");
    assert_eq!(fx.registry.providers_down(), held(&[]));
}

/// Asserts that a beat the registry refuses (a stale epoch) leaves the report as it was. It
/// catches a list taken before the beat is admitted.
#[test]
fn a_refused_beat_changes_no_report() {
    let fx = fixture(2);
    let first = fx.join("a", "t");
    let beat = saying(&fx, first, 1, Some(&["tierstore"]));
    fx.registry.heartbeat(&beat, &cred("t")).unwrap();
    fx.pass_grace();
    let second = fx.join("a", "t");
    let late = saying(&fx, first, 2, Some(&["tierstore"]));
    assert!(fx.registry.heartbeat(&late, &cred("t")).is_err());
    assert_eq!(fx.registry.providers_down(), held(&[]));
    let beat = saying(&fx, second, 1, Some(&["cache"]));
    fx.registry.heartbeat(&beat, &cred("t")).unwrap();
    assert_eq!(fx.registry.providers_down(), held(&["cache"]));
}
