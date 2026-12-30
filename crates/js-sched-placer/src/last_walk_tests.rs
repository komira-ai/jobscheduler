//! What a placer tells of its last walk before it has walked, and of a host whose memory no walk
//! summed ([`super`]). What the walks note is asserted where they note it: the hold and the job
//! placed behind it in `memory_backfill_tests`, the sums' terms in `memory_aging_tests`.

use super::LastWalk;
use crate::engine::rig::host;
use crate::place::SchedPlacer;

/// Asserts a placer that has run no pass held no host, placed no job behind one, and has no
/// memory sum of any host.
#[test]
fn a_placer_that_has_not_walked_held_nothing_and_summed_no_host() {
    let placer = SchedPlacer::default();
    assert_eq!(placer.last_walk(), LastWalk::default());
    assert_eq!(placer.memory_terms(&host("a")), None);
}
