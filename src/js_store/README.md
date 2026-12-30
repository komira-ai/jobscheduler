# js_store

The server's store lane, in Mojo (`docs/design/mojo-jobscheduler.md`, section 3.2 and step J26). The Rust server
runs every store call through `blocking()` (`crates/js-lease-server/src/util.rs`) on tokio's blocking pool, which
may grow to 512 threads, and the call then waits inside the store for one of its 8 sessions. Here the lane has one
thread per session, made at start and never more, and a call waits in the lane's queue for a free one, in the order
the calls were made.

| Module | What it holds |
|---|---|
| `js_store.lane` | `StoreLane`, the store and its lane of session threads; `StoreCall`, a call to the store; `StoreWait`, a caller's claim on a call; `DEFAULT_SESSIONS` (8, the Rust store's) |
| `js_store.names` | `StoreNames`: whether a refusal names `--store` or `server.store` |
| `js_store.server_store` | `ServerStore`, the store the server's state is kept in, open; `open_sqlite` (writer lock tried once, file made owner-only, store opened under the lock) and `open_postgres`; `owner_only` |
| `js_store.job_open` | `open_kept` (the job tables in the state store) and `open_beside` (the SQLite file `<state file>.jobs`); `JobStoreSetup`, `Opened`, `SUFFIX` |
| `js_store.feed_trim` | `FeedTrim` and `trim`: the job store's change feed kept to its newest changes |

A call waits for its session without a deadline: a call the caller had given up on would still run later, so the
lane has no "late" answer. Its queue holds the calls that may wait at once (the server makes room for a call of each
of its tasks and of its Listen and Pass lanes), rounded up to a power of two and to at least 2; a call past it is
refused by name, and no thread is added for it.

The open of the store and of the job store port the Rust server's (`crates/js-lease-server/src/store.rs`,
`job_store.rs`, `job_store/feed_trim.rs`). A SQLite store takes the writer lock beside its file once and never waits:
another process holding it refuses the start with one line naming `--store` (or `server.store`); the file is made
owner-only (0600, an existing file too) and opened under that lock. A Postgres store takes no lock; either store that
cannot be opened refuses the start with `the store could not be opened: <why>`, which never holds the connection URL.
The job store is opened in the state store when there is one, else in the SQLite file `<state file>.jobs`; either way
the open then raises the deadlines for the boot (`JobStore.raise_at_boot`), sets the retention windows, and says one
line, `the job store is open home=... raised=<n>`; any error of the open refuses the start naming `--job-listen`.

Not ported here:

* The import of the old kept files (`store/import.rs`: the first start over a store copies the files `.agents`,
  `.scaler` and `.scaler.unremoved` into it, once, under a marker). It writes the agent registry's and the scaler's
  rows, whose readers come with J27 and J30; until they do there is nothing for it to write.
* `open_waiting` (the open that tries the SQLite lock again at each tick of a retry ticker under `--ready-listen`),
  `tally` (the counts of a Postgres store) and `listener` (the reader of the other servers' notices): the readiness
  listener, the ticker and the Listen lane's reader come with the steps that serve them. `ServerStore.shared` keeps the
  database a listener would read.
* The login check Rust makes before opening a Postgres store (`reach`): js_state has none, so a refused login is told
  by the open's own error.
* `history_trim` (the usage history's trim), which comes with J29.
* The Rust tests of the job store's open that make another server write the tables while it runs: they check
  `raise_at_boot` and `JobStore.new`, which `src/js_jobs_suite` runs against the Mojo job store.

The examples below are built and run as tests with the package.

## A call waits for a free session

```mojo module
from std.testing import assert_equal, assert_true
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

## The job store opens in the state store, and its feed is trimmed

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.memory import ArcPointer
from clock import ManualClock
from js_jobs import RandomIds, Retention
from js_jobs._log import LogSink
from js_state import Fake, Flaw
from js_store.job_open import JobStoreSetup, open_kept

var setup = JobStoreSetup(
    String("--job-listen"),
    Retention.new(UInt64(60_000_000_000)),
    UInt64(1),
    Retention.new(UInt64(120_000_000_000)),
)
var sink = LogSink.capturing()
var store = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
var opened = open_kept(store, RandomIds(), setup, sink)
assert_equal(sink.text(), String('INFO the job store is open home="the state store" raised=0') + "\n")
var head = store[].head().value().n
assert_true(head > 1)
# The feed is kept to its newest change.
assert_equal(opened.feed.pass_once(), head - 1)
```
