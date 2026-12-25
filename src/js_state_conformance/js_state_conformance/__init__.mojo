"""js_state_conformance: the conformance suite of `js_state`.

The port of the conformance suite of the Rust crate js-state
(`js_state::conformance`, crates/js-state/src/conformance.rs and its
submodules). Clauses C1 to C8, with C5's prefix edges and trim clause, the
batched read and the stamped transaction, are generic over a `Backend` factory
so the in-memory fake, SQLite and any later back end run the same clauses.
`run_all(backend)` runs them all; a clause raises an `Error` whose text is the
Rust assertion message, which starts with its clause and the defect it catches.
No clause reads the wall clock: time is the `ManualClock` the backend is opened
with, and waits are joins.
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
