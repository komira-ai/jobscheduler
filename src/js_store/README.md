# js_store

The server's store lane, in Mojo (`docs/design/mojo-jobscheduler.md`, section 3.2 and step J26). The Rust server
runs every store call through `blocking()` (`crates/js-lease-server/src/util.rs`) on tokio's blocking pool, which
may grow to 512 threads, and the call then waits inside the store for one of its 8 sessions. Here the lane has one
thread per session, made at start and never more, and a call waits in the lane's queue for a free one, in the order
the calls were made.

| Module | What it holds |
|---|---|
| `js_store.lane` | `StoreLane`, the store and its lane of session threads; `StoreCall`, a call to the store; `StoreWait`, a caller's claim on a call; `DEFAULT_SESSIONS` (8, the Rust store's) |

A call waits for its session without a deadline: a call the caller had given up on would still run later, so the
lane has no "late" answer. Its queue holds the calls that may wait at once (the server makes room for a call of each
of its tasks and of its Listen and Pass lanes), rounded up to a power of two and to at least 2; a call past it is
refused by name, and no thread is added for it.

Not ported here: the rest of the Rust server's `store.rs` and `job_store.rs` (the open that waits for the SQLite
writer lock, the import of the old kept files, the trim of the change feed), which the steps that serve the routes
bring with them.

The example below is built and run as a test with the package.

## A call waits for a free session

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_state import Cond, Fake, Flaw, Store, Txn
from js_store.lane import StoreCall, StoreLane


struct Put(StoreCall):
    var key: String
    var keys: Int

    def __init__(out self, key: String):
        self.key = key
        self.keys = 0

    def call[S: Store](mut self, store: S) raises:
        _ = store.txn(Txn().put(self.key, "queued", Cond.any()))
        self.keys = len(store.scan_prefix("jobs/"))


def main() raises:
    var lane = StoreLane[Fake, Put](Fake.with_flaw(ManualClock(), Flaw.NONE), sessions=2, waiting=8)
    var first = lane.submit(Put("jobs/1"))
    var second = lane.submit(Put("jobs/2"))
    _ = first.wait()
    _ = second.wait()
    var third = lane.submit(Put("jobs/3"))
    assert_equal(third.wait().keys, 3)
    assert_true(third.answered())
    assert_equal(lane.sessions(), 2)
```
