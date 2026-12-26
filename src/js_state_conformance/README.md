# js_state_conformance

The conformance suite of the state store, in Mojo (`docs/design/mojo-jobscheduler.md`, steps J9 and J10): the port of
`js_state::conformance` from the Rust crate `js-state`. Each clause, C1 to C8 with C5's prefix edges and trim, the
batched read and the stamped transaction, is a function generic over a `Backend`, the factory that opens a fresh store
on a `ManualClock`, crashes and reopens it, and commits two transactions out of their revision order where the back
end can. A clause raises an error whose text starts with the clause and the defect it found. `run_all` runs them all.

The package's tests run the suite on the in-memory back end, run each flawed fake against the clause it breaks (so
every clause is shown able to fail), and run every clause on the SQLite back end and on the Postgres back end (on a
test server of their own, `src/js_state_testdb`).

The example below is built and run as a test with the package.

## Running the suite

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_state import Flaw
from js_state_conformance import FakeBackend, c2_atomic_txn, run_all

run_all(FakeBackend(Flaw.NONE))
var refused = String()
try:
    c2_atomic_txn(FakeBackend(Flaw.PARTIAL_TXN))
except e:
    refused = String(e)
assert_true(refused.startswith("C2 aborted"))
```
