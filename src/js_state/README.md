# js_state

The state store of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, step J9): the port of the Rust crate
`js-state` without its Postgres back end. The scheduler writes every change through the `Store` trait: compare-and-set
per key with a version (C1), atomic transactions over several keys (C2), counters that never go back (C3), keys a
time to live expires by the store's own clock (C4), ordered prefix scans and a change feed a poller resumes without
skipping a row (C5), acknowledgements that survive a restart (C6), group commit (C7) and bounded range scans that page
with a resume token (C8). The suite that holds a back end to those clauses is `js_state_conformance`.

Two back ends implement it: `Fake`, in memory, the executable spec (built with a `Flaw`, it breaks one clause on
purpose, so the suite can show it fails), and `js_state.sqlite.SqliteStore`, one SQLite file in WAL mode with one
writer, which reads and writes the files the Rust store does. A store's calls take it immutably, so threads share one
store. Time is the store's clock: komira's `ManualClock` in tests, `SystemClock` in a server.

The examples below are built and run as tests with the package.

## A compare-and-set

A key created only when absent, then updated only at the version read:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_state import Cond, Fake, Flaw, Txn

var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
assert_true(store.txn(Txn().put("jobs/1", "queued", Cond.absent())).is_ok())
assert_true(store.txn(Txn().put("jobs/1", "again", Cond.absent())).is_err())
var row = store.get("jobs/1").value().copy()
assert_true(store.txn(Txn().put("jobs/1", "running", Cond.version(row.version))).is_ok())
assert_equal(len(store.scan_prefix("jobs/")), 1)
```

## The change feed

Every put and delete is one row of the feed, in revision order, and a poller resumes from the cursor it was given:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_state import Cond, Fake, Flaw, Revision, Txn

var store = Fake.with_flaw(ManualClock(), Flaw.NONE)
_ = store.txn(Txn().put("a", "1", Cond.any()).put("b", "2", Cond.any()))
_ = store.txn(Txn().delete("a", Cond.any()))
var page = store.changes(Revision.ZERO, 2)
assert_equal(len(page.rows), 2)
var rest = store.changes(page.cursor, 10)
assert_equal(len(rest.rows), 1)
assert_true(rest.rows[0].event.is_delete())
```
