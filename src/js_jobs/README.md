# js_jobs

The job tables of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, step J11): the port of the Rust crate
`js-jobs`. A job is what a client submitted and where it is now; an allocation is the scheduler's record that
resources on one host are booked for one placement of one job. `JobStore` reads and writes them, with the marks,
taints, cordons, nodes, attempts, callbacks and the dispatch queue, through a `js_state` store, and the row codec is
byte for byte the Rust codec: a reader keeps every tag it does not know and the next write of the row carries it
forward. The suite that holds `JobStore` to the behaviour of the Rust store is the test package `js_jobs_suite`, which
runs it on the in-memory and the SQLite back ends.

The examples below are built and run as tests with the package.

## A queued job

`JobStore.new` reads the schema row of the state store (writing this build's when there is none) and opens the
indexes. `insert_queued` records a job as queued, and `get_job` reads it back; the same id again is the same job, not
a second one:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.memory import ArcPointer
from clock import ManualClock
from js_state import Fake, Flaw
from js_jobs import JobId, JobState, JobStore, NewJob, RandomIds
from js_jobs.codec.fixtures import full_spec

var jobs = JobStore[Fake, RandomIds].new(
    ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE)), RandomIds()
)
var id = JobId.parse("build-1")
var inserted = jobs.insert_queued(
    NewJob(id=Optional[JobId](id.copy()), spec=full_spec(), priority=0, client=None)
)
assert_true(inserted.created)
assert_true(inserted.record.state == JobState.Queued)

var read = jobs.get_job(id).value().copy()
assert_equal(read.id.as_str(), "build-1")
assert_true(read.state == JobState.Queued)

var again = jobs.insert_queued(
    NewJob(id=Optional[JobId](id.copy()), spec=full_spec(), priority=0, client=None)
)
assert_true(not again.created)
assert_equal(len(jobs.queued()), 1)
```

## Placing and freeing

`place` books a share of a host for a queued job and moves it to placed, in one transaction; `free` releases the
booking. The allocation row is kept, freed, until its retention passes:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.memory import ArcPointer
from clock import ManualClock
from js_state import Fake, Flaw
from js_types import HostId
from js_jobs import (
    AllocationStep,
    Booked,
    EndReason,
    JobId,
    JobState,
    JobStore,
    NewJob,
    RandomIds,
)
from js_jobs.codec.fixtures import full_spec

var jobs = JobStore[Fake, RandomIds].new(
    ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE)), RandomIds()
)
var id = JobId.parse("build-2")
_ = jobs.insert_queued(
    NewJob(id=Optional[JobId](id.copy()), spec=full_spec(), priority=0, client=None)
)

var share = Booked.shape(2000, UInt64(1) << 30, UInt64(1) << 32, 1, 0)
var host = HostId.new("host-a")
var placed = jobs.place(id, host.copy(), share)
assert_true(placed[0].state == JobState.Placed)
assert_true(placed[1].step == AllocationStep.Booked)
assert_equal(jobs.booked_on(host).allocations, UInt64(1))

var freed = jobs.free(id, EndReason.Exited)
assert_true(freed.step == AllocationStep.Freed)
assert_equal(jobs.booked_on(host).allocations, UInt64(0))
assert_true(jobs.get_allocation(id).value().step == AllocationStep.Freed)
```

## A field this build does not know

A row written by a later build may hold a tag this build has never used. `decode_job_row` keeps it in the record's
carried fields and `encode_job_row` writes it back, so a rolling upgrade loses none of the newer build's data:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_jobs import rows
from js_jobs.codec.fixtures import bare_job, field_of, set_field

var row = rows.encode_job_row(bare_job())
var unknown = List[UInt8]()
unknown.append(7)
unknown.append(8)
unknown.append(9)
var later = set_field(row, 900, unknown).value().copy()

var read = rows.decode_job_row(later)
assert_equal(len(read.carried), 1)

var again = rows.encode_job_row(read)
assert_true(field_of(again, 900).value() == unknown)
```
