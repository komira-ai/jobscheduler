# js_jobs_suite

The job store suite, in Mojo (`docs/design/mojo-jobscheduler.md`, step J11): the port of `js_jobs::suite` from the Rust
crate `js-jobs`. Every behaviour of `JobStore` is a check, a function generic over a `js_state_conformance` `Backend`,
the factory that opens a fresh store on a `ManualClock`, crashes and reopens it. A check builds its own `Rig`: the job
store over a store that `Interfere` can fail or race at its next commit, with a clock the check advances (`Rig.tick`),
so no check reads a clock of its own or sleeps. A check raises an error whose text starts with the check's name and
says what went wrong. `run_job_store_suite` runs them all, and `check_names` lists them.

The package's tests run every check on the in-memory back end and on the SQLite back end, run the whole suite on the
Postgres back end (`PostgresBackend`, on a server the test starts, src/js_state_testdb), run each check that Rust runs
on a flawed fake against that fake (so each is shown able to fail), and run the tests of `js_jobs` that need a `Rig`.

The examples below are built and run as tests with the package.

## Running one check

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite import a_failed_commit_changes_nothing, check_names

a_failed_commit_changes_nothing(FakeBackend(Flaw.NONE))
var names = check_names()
var listed = False
for i in range(len(names)):
    if names[i] == "a_failed_commit_changes_nothing":
        listed = True
assert_true(listed)
```

## A check on a flawed fake fails

A fake that applies a transaction's operations one by one until a precondition fails leaves a job placed with no
allocation of its own, and the check that states the placement is one commit says so.

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_state import Flaw
from js_state_conformance import FakeBackend
from js_jobs_suite import placement_and_allocation_commit_together

var refused = String()
try:
    placement_and_allocation_commit_together(FakeBackend(Flaw.PARTIAL_TXN))
except e:
    refused = String(e)
assert_true(
    "placement_and_allocation_commit_together: the job was placed without its allocation"
    in refused
)
```
