# js_sched

The scheduler core of jobscheduler, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of the Rust
crate `js-sched`, in several steps. So far it holds, one module for each Rust file (`src/load.rs` is three):

- its leases and fencing: `fence` (`src/fence.rs`), `state` (`src/scheduler/state.rs`), `requeue` (`src/requeue.rs`)
  and `cordon` (`src/cordon.rs`);
- its admission by load with time profiles: the package `admission` (`src/admission.rs` and `src/admission/`, its
  `__init__` lists the modules), with `refusal` (`src/refusal.rs`) and `input` (`src/input.rs`: `Request`, `Event`, `Input` and `DaemonInstance`);
- its load and scoring (`src/load.rs`): `load` (the slot constants, `Charge`, the previous ranking `Load` and
  `least_loaded`, and `Choice`), `score` (the facts the score reads through `PredictedLoad`, `ScoreConfig`,
  `ScoreKey`, the pack limit and the tie-break hash) and `scorer` (`Scorer`, and `SlotLoad`, the model placement
  hands it);
- its backfill and whole-host state: `backfill` (`src/backfill.rs`: `Backfill`, `Ask`, `kept`), `queue`
  (`src/queue.rs`: the walk of a queue in order, with backfill) and the package `whole` (`bar`, `tie` and `drain`,
  from `src/scheduler/whole/bar.rs`, `tie.rs` and the types of `src/scheduler/whole.rs`), with `ordered`, the map
  and sets they keep their state in for Rust's `BTreeMap` and `BTreeSet`;
- pass 2 of the placement walk, on `js_elastic`: `acquire` (`src/acquire.rs`: `needs_acquire`, `pick`, the views and
  the decision) and `failover` (`src/failover.rs`: `AcquireMemory`, what the walk asks next after a refusal). Like the
  Rust crate's root they are not re-exported at the package root: import `js_sched.acquire` and `js_sched.failover`.

- the small modules the scheduler reads: `headroom` (`src/headroom.rs`: `MemoryPercent`), `provider_rank` (the struct
  `ProviderRank` of `src/provider_rank.rs`), `devices` (`src/devices.rs`: `free_device`) and `curve_book` (`CurveBook`,
  which holds the curves where Rust's scheduler holds a shared `CurveSource`; it has no Rust file).

- the package `scheduler`, the whole Scheduler (step J29): `Scheduler` and its structs in `core`, one module of free
  functions for each Rust file, and `harness.feed`. It also holds the part of `src/scheduler/memory.rs` that reads no scheduler: `memory_ladder`
  (`MemoryLadder`, `LadderError` and the constants of the memory kills) and `memory_state` (`MemoryState`, its floors
  and each operation's memory runs). Import `js_sched.scheduler`; it is not re-exported at the package root.

The scheduler itself is ported in `scheduler` (`src/scheduler.rs` and `src/scheduler/`, with its own methods of
whole-host placement: the drain order, the round and its caps, the hold, the restore), and so are the modules only it
uses: `servable` (servable work), `probe`, `reservation` (reservation records) and `queue_status`.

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

## The load score

Of the workers the predicate admitted, the score takes the one the lease fits most tightly, slot by slot over the
horizon, as long as its bookings with the lease stay within the pack limit (half its capacity by default). Overshoot
of a worker's capacity (key 1) and no room for a memory miss (key 2) come first; distrust (key 3), a key's share of a
worker (key 4), then the fit (key 5), then the tie-breaks, the last of which is the worker. Here the lease fits the
busier worker more tightly, and the scorer says the fit decided.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_sched import Charge, DecidedBy, HostFacts, LeaseFacts, SLOTS, Scorer
from js_sched.scorer import SlotHost, SlotLoad
from js_types.sched import LeaseId, Resources, WorkerId

# The CPU the predicate charges each worker at every slot, and the lease's charge.
var idle = List[Charge]()
var busy = List[Charge]()
var lease = List[Charge]()
for _ in range(SLOTS):
    idle.append(Charge(cpu_millis=0, memory_bytes=0))
    busy.append(Charge(cpu_millis=40_000, memory_bytes=0))
    lease.append(Charge(cpu_millis=10_000, memory_bytes=0))
var facts = HostFacts(
    cpu_capacity_millis=0,
    memory_capacity_bytes=0,
    fit_minutes=1,
    fallback=False,
    measured_above_predicted=False,
    same_key_millis=0,
    new_key_millis=0,
    uncovered_leases=0,
    booked_with_lease=Charge.default(),
)
var capacity = Resources.new(100_000, 1 << 40)
var model = SlotLoad(LeaseFacts(lease=LeaseId.new(1, 2), cold=False, retry=False))
model.insert(WorkerId.new("idle"), SlotHost.of(capacity, idle, lease, 10_000, facts))
model.insert(WorkerId.new("busy"), SlotHost.of(capacity, busy, lease, 10_000, facts))
var candidates = List[WorkerId]()
candidates.append(WorkerId.new("idle"))
candidates.append(WorkerId.new("busy"))
var scorer = Scorer.default()
var explained = scorer.choose_explained(model, candidates).value().copy()
assert_true(explained.worker == WorkerId.new("busy"))
assert_true(explained.by == DecidedBy.key(5))
assert_equal(scorer.evaluations(), 128)
```

## Backfill on a held worker

A worker held for a large request takes later work only if that work ends, with the margin kept spare (a minute by
default), by the time the request is expected to start there. Work counts only with an enforced bound no longer
than the ceiling: the P90 of its key's wall minutes cut to its max wall time, else that bound.

<!-- mojo-hidden from std.testing import assert_true, assert_false -->
```mojo
from js_sched import Backfill

comptime SEC: UInt64 = 1_000_000_000
var on = Backfill.enforced(3_600 * SEC)
# Ten minutes of wall time, a P90 of three minutes: the work counts three minutes.
var ask = on.ask(Optional[UInt64](600 * SEC), Optional[UInt32](3))
assert_true(ask.duration.value() == 180_000)
# A start four minutes off fits it with the minute's margin; one a millisecond sooner does not.
assert_true(ask.fits(0, Optional[UInt64](240_000)))
assert_false(ask.fits(0, Optional[UInt64](239_999)))
# With backfill off, nothing counts, so nothing fits.
assert_false(Backfill.default().ask(Optional[UInt64](600 * SEC), Optional[UInt32](3)).fits(0, Optional[UInt64](1_000_000_000)))
```
