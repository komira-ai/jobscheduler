# =============================================================================
# c8.mojo: clause C8, the bounded range scan: a range scan under a prefix is
# bounded by its limit, ordered as C5's scan or its reverse, lies within its
# lower and upper bounds clipped to the prefix, and pages with a resume token
# that continues exactly past the last key, across concurrent commits; each
# page is read from one snapshot, which a second store checks against a racing
# writer.
#
# The port of `c8_bounded_range_scan` (crates/js-state/src/conformance.rs). Its
# keys and paging helpers are in `_support.mojo`; its checks are in
# `c8_range.mojo` and `c8_snapshot.mojo`.
#
# Differences from the Rust code: durations are `UInt64` nanoseconds.
# =============================================================================

from clock import ManualClock

from js_state import Cond, Txn

from ._support import c8_keys, c8_outside, commit_of
from .backend import Backend
from .c8_range import (
    c8_concurrent,
    c8_empty_prefix,
    c8_forward,
    c8_reverse,
    c8_upper,
)
from .c8_snapshot import c8_page_snapshot

comptime _SECOND_NS: UInt64 = 1_000_000_000


def c8_bounded_range_scan[B: Backend](backend: B) raises:
    """C8: a range scan under a prefix is bounded by its limit, ordered as
    C5's scan or its reverse, lies within its lower and upper bounds clipped to
    the prefix, and pages with a resume token that continues exactly past the
    last key, across concurrent commits; each page is read from one snapshot,
    which a second store checks against a racing writer."""
    var clock = ManualClock()
    var store = backend.open(clock)
    var keys = c8_keys()
    var outside = c8_outside()
    var seed = Txn()
    for i in range(len(keys)):
        var key = keys[len(keys) - 1 - i]
        seed = seed^.put(key, key, Cond.any())
    for i in range(len(outside)):
        seed = seed^.put(outside[i], outside[i], Cond.any())
    # A key between live ones that expires: it must neither appear nor shorten
    # a page.
    seed = seed^.put_ttl("c8/bb", "gone", _SECOND_NS, Cond.any())
    _ = commit_of(store, seed^, "seed the C8 keys")
    clock.advance_ns(2 * _SECOND_NS)

    # Reverse runs before upper: the forward-only upper-bound flaws must reach
    # C8 upper, and the reverse resume flaw must reach C8 reverse before C8
    # range sees it.
    c8_forward(store)
    c8_reverse(store)
    c8_upper(store)
    c8_concurrent(store)
    c8_empty_prefix(store)
    c8_page_snapshot(backend)
