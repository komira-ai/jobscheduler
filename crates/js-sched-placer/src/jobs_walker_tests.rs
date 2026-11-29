//! The host a waiting head holds ([`soonest`]).

use std::collections::{BTreeMap, BTreeSet};

use js_types::HostId;

use super::soonest;

fn host(name: &str) -> HostId {
    HostId::new(name).expect("a host id")
}

fn hosts(names: &[&str]) -> BTreeSet<HostId> {
    names.iter().map(|name| host(name)).collect()
}

/// Asserts that the head holds the least booked of the hosts it could use, the first by name
/// on a tie, a host with no share only when it is all there is, and none when it could use
/// none. Catches the most booked host held (the head would wait longest), a host outside the
/// usable set held, and a host the bookings do not cover held before a known one.
#[test]
fn the_head_holds_the_least_booked_usable_host() {
    let shares = BTreeMap::from([(host("a"), 700), (host("b"), 200), (host("c"), 200)]);
    assert_eq!(soonest(&shares, &hosts(&["a", "b", "c"])), Some(host("b")));
    assert_eq!(soonest(&shares, &hosts(&["a", "c"])), Some(host("c")));
    assert_eq!(soonest(&shares, &hosts(&["a", "z"])), Some(host("a")));
    assert_eq!(soonest(&shares, &hosts(&["z"])), Some(host("z")));
    assert_eq!(soonest(&shares, &BTreeSet::new()), None);
}
