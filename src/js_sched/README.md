# js_sched

The scheduler core of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust
crate `js-sched`, in several steps. So far it holds, one module for each Rust file:

- its leases and fencing: `fence` (`src/fence.rs`), `state` (`src/scheduler/state.rs`), `requeue` (`src/requeue.rs`)
  and `cordon` (`src/cordon.rs`);
- its admission by load with time profiles: the package `admission` (`src/admission.rs` and `src/admission/`, its
  `__init__` lists the modules), with `refusal` (`src/refusal.rs`), the struct `Request` of `input` (`src/input.rs`)
  and the constants and `Charge` of `load` (`src/load.rs`) that admission reads.

Load and scoring, and backfill and whole-host placement come in later steps, and the scheduler that uses these
modules with them.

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

## Admission by load

An action is admitted to a worker when what the worker is charged, plus the new lease, stays within its CPU times
one plus the CPU slack (1.1x by default, `--placement-cpu-slack`) and within its memory. The placement flags are set
by name, and a value out of range is refused rather than clamped. A worker that never sent an accepted reading charges
each lease at least one core.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_sched import LoadConfig
from js_sched.admission import WorkerLoad
from js_types.sched import FarmTime, LeaseId, Resources
from js_types.sched.usage import LeaseCost

var cfg = LoadConfig()
var capacity = Resources.new(8_000, 16 << 30)
assert_equal(cfg.cpu_limit(capacity), 8_800)
cfg.apply_flag("--placement-cpu-slack", "0")
assert_equal(cfg.cpu_limit(capacity), 8_000)
try:
    cfg.apply_flag("--placement-cpu-slack", "1001")
except e:
    assert_equal(String(e), '--placement-cpu-slack: invalid value "1001"')

var load = WorkerLoad()
var cost = LeaseCost(
    cpu_millis=250, memory_bytes=1 << 30, limit_bytes=4 << 30, cold=False, retry=False, key_hash=0
)
load.insert(LeaseId.new(1, 1), cost, False, None)
var left = load.left(FarmTime.from_millis(0), capacity, cfg)
assert_true(left.fallback)
assert_equal(left.cpu, 1_000)
assert_equal(left.mem, 1 << 30)
```
