# js_sched

The scheduler core of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust
crate `js-sched`, in several steps. This package holds its leases and fencing so far, one module for each Rust file:
`fence` (`src/fence.rs`), `state` (`src/scheduler/state.rs`), `requeue` (`src/requeue.rs`) and `cordon`
(`src/cordon.rs`). Admission and profiles, load and scoring, and backfill and whole-host placement come in later
steps, and the scheduler that uses these modules with them.

It is pure: it reads no clock, sleeps nowhere and opens no socket. Every time is a `FarmTime` the caller passes in,
and every duration is `UInt64` nanoseconds, as in `js_types.sched`. A Rust `Option` is an `Optional`. The public
API takes and returns owned values only; no pointers.

The examples below are built and run as tests with the package.

## The self-fence

A worker keeps running a self-fenced lease only while the newest heartbeat the scheduler acknowledged was sent less
than T (`SELF_FENCE_NS`) ago. A worker never acknowledged runs none, and a late, older acknowledgement never moves the
deadline back. `fence` also re-exports the lease timing of `js_types.sched.fence`, so the scheduler and the agent
read one definition.

<!-- mojo-hidden from std.testing import assert_true, assert_false -->
```mojo
from js_sched import SelfFence
from js_types.sched import FarmTime

var fence = SelfFence.new()
assert_false(fence.allows(FarmTime.from_millis(0)))
fence.acknowledged(FarmTime.from_millis(10_000))
fence.acknowledged(FarmTime.from_millis(5_000))
assert_true(fence.deadline().value() == FarmTime.from_millis(50_000))
assert_true(fence.allows(FarmTime.from_millis(49_999)))
assert_false(fence.allows(FarmTime.from_millis(50_000)))
```

## Where an operation is, and the requeues of its leases

`OpState` is `Queued -> Leased -> Running -> Completed | Failed`, or `Refused` when no worker could run it. A leased
(proposed or committed) or running operation holds its lease on one worker (`holding`). A lease given up sends its
operation back to the queue, and the scheduler reports it as a `Requeue` with its `RequeueReason`, whose words are
the log's; `is_loss` says whether it counts toward the cap on lost leases.

<!-- mojo-hidden from std.testing import assert_equal, assert_true, assert_false -->
```mojo
from js_sched import OpState, Requeue, RequeueReason
from js_types.sched import LeaseId, OperationId, WorkerId

var state = OpState.Leased(LeaseId.new(1, 7), WorkerId.new("a"), committed=True)
assert_true(state.holding().value().lease == LeaseId.new(1, 7))
assert_false(state.is_done())

var requeue = Requeue(
    operation=OperationId(1),
    lease=LeaseId.new(1, 7),
    worker=WorkerId.new("a"),
    reason=RequeueReason.OutOfMemory(booked=3 << 29, raised=4 << 30),
)
assert_false(requeue.reason.is_loss())
assert_equal(
    String(requeue.reason),
    "the action passed its memory limit with 1.50 GiB booked; it runs again with 4 GiB booked",
)
assert_true(RequeueReason.Silent.is_loss())
```

## Cordon and drain

A cordoned worker is skipped by placement; its leases run on. A drain waits, until its deadline, for them to end:
drained once the worker holds none, paused if the deadline passes first, and a paused drain waits for an operator.
`progress` takes the workers that hold a lease now.

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_sched import Cordon, Cordons
from js_types.sched import FarmTime, WorkerId

var cordons = Cordons()
cordons.drain(WorkerId.new("a"), FarmTime.from_millis(10_000))
var holding = List[WorkerId]()
holding.append(WorkerId.new("a"))
cordons.progress(FarmTime.from_millis(10_000), holding)
assert_true(cordons.get(WorkerId.new("a")).value() == Cordon.Paused(FarmTime.from_millis(10_000)))
assert_true(cordons.skips(WorkerId.new("a")))
```
