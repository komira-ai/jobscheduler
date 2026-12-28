# =============================================================================
# suite.mojo: the whole conformance suite in one call.
#
# The port of `run_all` (crates/js-state/src/conformance.rs).
#
# Differences from the Rust code: a failed clause raises an `Error` with the
# clause's assertion message where Rust panics with it.
# =============================================================================

from .backend import Backend
from .c1_c2 import c1_linearizable_cas, c2_atomic_txn
from .c3_c4 import c3_monotonic_counter, c4_store_clock_expiry
from .c5 import c5_ordered_feed
from .c5_prefix import c5_prefix_edges
from .c5_trim import c5_feed_trim
from .c6_c7 import c6_durable_ack, c7_group_commit
from .c8 import c8_bounded_range_scan
from .get_many import get_many_reads_each_live_key_once_in_key_order
from .stamped import (
    a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built,
)


def run_all[B: Backend](backend: B) raises:
    """Runs C1 to C8 (C5 with its prefix edges and trim clause), the batched
    read and the stamped transaction against `backend`, in the order of the
    Rust suite; raises the first failed clause's message."""
    c1_linearizable_cas(backend)
    c2_atomic_txn(backend)
    c3_monotonic_counter(backend)
    c4_store_clock_expiry(backend)
    c5_ordered_feed(backend)
    c5_prefix_edges(backend)
    c5_feed_trim(backend)
    c6_durable_ack(backend)
    c7_group_commit(backend)
    c8_bounded_range_scan(backend)
    get_many_reads_each_live_key_once_in_key_order(backend)
    a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built(backend)
