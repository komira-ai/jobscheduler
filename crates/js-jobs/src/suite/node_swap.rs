//! The swap facts in a host's presence row after its hello: a beat that reports new ones writes
//! them over the row's claim and swap size ([`crate::JobStore::beat_node_with`]), which every
//! server reads, and a beat that decides nothing of them keeps them.

use std::collections::BTreeMap;

use js_agent_wire::Phase;
use js_state::conformance::Backend;
use js_types::{Resources, Shape};

use super::nodes::applied_row;
use super::{host, rig};
use crate::{NodeBeat, NodeHello, SessionDigest};

/// A claim of 8 cores and 32 GiB with the swap size `swap`.
fn claim(swap: &str) -> Shape {
    let resources = Resources::new(8000, 32 << 30, 0, None).expect("resources");
    let caps = BTreeMap::from([
        ("os".to_owned(), "linux".to_owned()),
        ("swap-bytes".to_owned(), swap.to_owned()),
    ]);
    Shape::new(resources, caps)
}

/// A hello that claims 8 GiB of swap.
fn hello() -> NodeHello {
    NodeHello {
        session: Some(SessionDigest::new([7; 32])),
        pool: "pool-a".to_owned(),
        claim: Some(claim("8589934592")),
        shape: None,
        labels: BTreeMap::new(),
        phase: Phase::Serving,
        agent_process: None,
        agent_version: None,
        swap_bytes: Some(8 << 30),
        agent_start_secs: None,
        silence_limit_ms: None,
    }
}

/// A beat through one server that writes a new claim and swap size (64 GiB) is what that beat's
/// row holds and what another server reads, with the state the same beat decided; a later beat
/// through the other server that decides only the state keeps them; and the host's next hello
/// writes its own. Catches a beat whose claim is not written (another server, or one that adopts
/// the host, would place it by the swap of its hello) and a plain beat that drops a claim a beat
/// wrote.
pub fn a_beat_writes_the_claim_and_swap_size_it_decides<B: Backend>(backend: &B) {
    let name = "a_beat_writes_the_claim_and_swap_size_it_decides";
    let rig = rig(backend);
    let other = rig.other();
    let node = host("host-a");
    other.hello_node(&node, &hello()).expect("a hello");
    let big = claim("68719476736");
    let beat = rig
        .jobs
        .beat_node_with(&node, 1, Some(1), |record| NodeBeat {
            state: record.state.clone(),
            claim: Some(big.clone()),
            swap_bytes: Some(64 << 30),
        });
    let row = applied_row(beat.expect("answers"));
    let wanted = (Some(big.clone()), Some(64 << 30), Some(1));
    let kept = |row: &crate::NodeRow| {
        let seq = row.record.last_beat.as_ref().and_then(|beat| beat.seq);
        (row.record.claim.clone(), row.record.swap_bytes, seq)
    };
    assert_eq!(kept(&row), wanted, "{name}: the beat's row");
    let read = other.read_node(&node).expect("reads").expect("a row");
    assert_eq!(
        read, row,
        "{name}: another server does not read the beat's row"
    );
    let plain = other.beat_node(&node, 1, Some(2), |record| record.state.clone());
    let plain = applied_row(plain.expect("answers"));
    let wanted = (Some(big), Some(64 << 30), Some(2));
    assert_eq!(kept(&plain), wanted, "{name}: a plain beat dropped them");
    let again = rig.jobs.hello_node(&node, &hello()).expect("a hello");
    let hello_kept = (again.record.claim, again.record.swap_bytes);
    assert_eq!(
        hello_kept,
        (Some(claim("8589934592")), Some(8 << 30)),
        "{name}: a hello"
    );
}
