"""js_state_conformance: the conformance suite of `js_state`.

The port of the conformance suite of the Rust crate js-state
(`js_state::conformance`, crates/js-state/src/conformance.rs and its
submodules). Clauses C1 to C8, with C5's prefix edges and trim clause, the
batched read and the stamped transaction, are generic over a `Backend` factory
so the in-memory fake, SQLite and any later back end run the same clauses.
`run_all(backend)` runs them all; a clause raises an `Error` whose text is the
Rust assertion message, which starts with its clause and the defect it catches.
No clause reads a clock of its own: time is the `ManualClock` the backend is
opened with, which only the clause advances (and the fake, by the cost of each
sync). The clauses that race threads (C1, C3, C8's page snapshot) wait by
joining them. The one wait on a real clock is the fake's, not a clause's: its C1
gate (the racers wait until all have arrived) and the per-row wait of
`Flaw.SCAN_READS_PER_ROW` poll komira's `MonotonicClock` in 1 ms slices and end
after 5 s at the latest. C7's latency bound is read from the store's clock, so
it can fail only on a backend that advances that clock (the fake does; the
SQLite backend does not, and there C7's sync count is what shows an ungrouped
burst).
"""

from js_state import C1_RACERS, C8_SNAPSHOT_PREFIX, RACE_KEY

from .backend import Backend, Between, FakeBackend
from .c1_c2 import c1_linearizable_cas, c2_atomic_txn
from .c3_c4 import c3_monotonic_counter, c4_store_clock_expiry
from .c5 import c5_ordered_feed
from .c5_prefix import (
    PrefixEdge,
    c5_prefix_edge_table,
    c5_prefix_edges,
    c5_prefix_keys,
)
from .c5_trim import c5_feed_trim
from .c6_c7 import c6_durable_ack, c7_group_commit
from .c8 import c8_bounded_range_scan
from .get_many import get_many_reads_each_live_key_once_in_key_order
from .stamped import (
    a_stamped_txn_is_built_from_the_store_clock_and_applied_as_built,
)
from .suite import run_all
