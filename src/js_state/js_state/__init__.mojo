"""`js_state`: the state store of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-state` (crates/js-state): the `Store` trait the scheduler writes every change
through (compare-and-set per key, atomic transactions, counters, time-to-live keys, ordered scans, a change feed,
group commit), the values it speaks, the store's clock, `share` (the generation row of a store several
frontends share), the in-memory back end `Fake` with its deliberately flawed variants (`Flaw`), the writer lock
`WriterLock`, and, as the subpackage `js_state.sqlite`, the SQLite back end.

The modules: `clock` (`StoreTime`, `SystemClock`), `types` (revisions, versions, rows, transactions, the change
feed), `scan` (the C8 range scan values), `store` (the traits and `Claim`), `shared`, `fake`, `recording` (`RecordingStore`, which records what it was asked for, for tests) and
`writer_lock`. The root re-exports their public names; the SQLite names are imported from `js_state.sqlite`. Time is an input:
a back end owns a komira `clock.Clock`, and tests inject `clock.ManualClock`. Durations are `UInt64`
nanoseconds.

The public API takes and returns owned values only (`String`, `List`, `Optional`, the integers, the structs);
no pointers.
"""

from .clock import StoreTime, SystemClock
from .fake import (
    C1_RACERS,
    C8_SNAPSHOT_PREFIX,
    FAKE_SYNC_COST_NS,
    Deferred,
    Fake,
    Flaw,
    RACE_KEY,
)
from .recording import Read, RecordingStore, Write, WriteKind
from .scan import Bound, Direction, ResumeToken, ScanPage, ScanRange
from .shared import GENERATION, SHARED_WRITERS_TEXT, share, shared_writers
from .store import Claim, ClaimDecider, Store, TxnBuilder, TxnRead
from .types import (
    Change,
    Changes,
    Commit,
    CommitStats,
    Cond,
    Conflict,
    Entry,
    Event,
    GROUP_COMMIT_WINDOW_NS,
    Notice,
    Op,
    Outcome,
    Revision,
    StoreError,
    TARGET_WRITES_PER_SECOND,
    Txn,
    Version,
    Versioned,
)
from .writer_lock import LockRefused, WriterLock
