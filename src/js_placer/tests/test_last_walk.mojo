# =============================================================================
# test_last_walk.mojo: what a placer tells of its last walk before it has walked, and of a host whose memory no walk summed.
#
# Covers js_placer/placer_passes.mojo (`last_walk`, `memory_terms`); the port of crates/js-sched-placer/src/last_walk_tests.rs.
#
# Differences from Rust:
#
#   - `last_walk` and `memory_terms` are free functions over the placer.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_placer.placer import default_placer
from js_placer.placer_passes import last_walk, memory_terms
from js_placer.testing import host
from js_placer.walk_notes import LastWalk


def test_a_placer_that_has_not_walked_held_nothing_and_summed_no_host() raises:
    var placer = default_placer()
    var walked = last_walk(placer)
    assert_equal(len(walked.held), 0)
    assert_equal(len(walked.backfilled), 0)
    assert_false(Bool(memory_terms(placer, host("a"))))


def main() raises:
    test_a_placer_that_has_not_walked_held_nothing_and_summed_no_host()
