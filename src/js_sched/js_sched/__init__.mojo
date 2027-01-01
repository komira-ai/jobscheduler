"""`js_sched`: the scheduler core of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-sched` (crates/js-sched), in several steps. So far it holds its leases and fencing,
its admission by load with time profiles, its load score, backfill, the walk of a queue in order, the
whole-host state that needs no scheduler, and pass 2 of the placement walk: which machine provider is asked for
which offer (`acquire`), and what happens after a provider refuses (`failover`), and the Scheduler itself
(`js_sched.scheduler`).
Pure: it reads no clock, sleeps nowhere, opens no socket. Every time is a `FarmTime` the caller passes in.

- `js_sched.fence`: `SelfFence`, the worker's self-fence clock, and the lease timing of `js_types.sched.fence`,
  re-exported as the Rust module does.
- `js_sched.state`: `OpState`, where an operation is, and `Holding`, the lease it holds and its worker.
- `js_sched.requeue`: `Requeue`, a lease given up, `RequeueReason`, why, and `Gib`, a size written in GiB.
- `js_sched.cordon`: `Cordon`, where a cordoned worker is, and `Cordons`, every cordoned worker.
- `js_sched.refusal`: `Refusal`, why the load predicate refused a host a request, with its figures, and the bounded
  log of them (`RefusalLog`, `Refusals`).
- `js_sched.input`: `Request`, one execution request as the front submits it, and what the scheduler is fed (`Input`, `Event`,
  `DaemonInstance`, `serves`).
- `js_sched.headroom`: `MemoryPercent`, the share of a worker's memory admission books, and `PercentError`.
- `js_sched.provider_rank`: `ProviderRank`. `js_sched.devices`: `free_device`. `js_sched.curve_book`: `CurveBook`, the curves a
  scheduler admits by. Not re-exported at the root.
- `js_sched.load`: `Charge`, the slot constants of the load score, the previous ranking (`Load`, `least_loaded`) and
  `Choice`, how the score came to its worker.
- `js_sched.score`: the load score's facts (`LeaseFacts`, `HostFacts`, the seam `PredictedLoad`), settings
  (`ScoreConfig`, `FitShape`) and key (`ScoreKey`, `Pack`, `DecidedBy`).
- `js_sched.scorer`: `Scorer`, which ranks the workers the predicate passed, and `SlotLoad`, the model placement
  hands it.
- `js_sched.admission`: admission by measured and predicted load (its `__init__` lists its modules).
- `js_sched.backfill`: `Backfill`, whether and how long later work may run on a held worker, `Ask` and `kept`.
- `js_sched.queue`: the walk of a queue in order, with backfill (`walk_in_order`, `walk_on`, `Walked`), over what
  its caller says of the entries and hosts (`QueueBackfill`, `HostStart`).
- `js_sched.whole`: whole-host placement that needs no scheduler (its `__init__` lists its modules).
- `js_sched.acquire`: pass 2 of the placement walk, which machine provider is asked for which offer (`needs_acquire`,
  `pick`, `AcquireInput`, `ProviderView`, `AcquireDecision`, `Waiting`, `Skip`, `SkipReason`).
- `js_sched.failover`: `AcquireMemory`, what pass 2 does when a provider refuses an acquire and when it asks again.
  Neither is re-exported at the root, as in the Rust crate: import them from their modules.
- `js_sched.scheduler`: the `Scheduler`, its state machine and its whole-host placement, with the memory kills
  (`MemoryLadder` and `MemoryState`) (its `__init__` lists its modules). Not re-exported at the root.
- `js_sched.probe`: `admit_probe`, the rule for a request pinned to a cordoned worker, `ProbeHost` and `ProbeRefusal`.
  `js_sched.unservable`: `Unservable`, why no live worker can run a request, and `HeldWorker`. `js_sched.reservation`:
  `ReservationEvent`, `ReservationRecord`, `ReservationEnd` and `LeaseRelease`, how a large request's reservation went.
  `js_sched.ceiling`: `ceiling_of`, `within_ceiling` and `BeyondCeiling`, a host's advertised network against a job's.
  None of these is re-exported at the root.
- `js_sched.ordered`: `OrderedMap` and the sorted-list sets these modules keep their state in, for Rust's
  `BTreeMap` and `BTreeSet`.

The root re-exports what the Rust crate's root does of these modules (`SelfFence`, `Cordon`, `OpState`, `Requeue`,
`RequeueReason`, `Gib`, the refusals, `Request`; of the load and the score the constants, `Charge`, `Choice`,
`DecidedBy`, `EVALUATIONS_PER_WORKER`, `FitShape`, `HostFacts`, `LeaseFacts`, `Load`, `least_loaded`, `Pack`,
`PredictedLoad`, `ScoreConfig`, `ScoreKey` and `Scorer`; and of admission `FlagError`, `HORIZON_MINUTES`,
`LoadConfig`, `LoadCounters`, `LoadView`, `MAX_CPU_SLACK_PERMILLE`, `PlacementLoad` and `Prediction`; `Backfill`;
`QueueBackfill`, `Walked`, `walk_in_order` and `walk_on`; and of whole-host placement `Bar`, `WholeMark` and
`WholeWait`), with `Cordons` and `Holding`, which the Rust crate keeps to itself, and `LoadedWorker` and
`Explained`, which stand for the Rust pairs. The public API takes and returns owned values only; no pointers.
"""

from .backfill import Backfill
from .cordon import Cordon, Cordons
from .fence import SelfFence
from .requeue import Gib, Requeue, RequeueReason
from .state import Holding, OpState
from .admission import (
    FlagError,
    HORIZON_MINUTES,
    LoadConfig,
    LoadCounters,
    LoadView,
    MAX_CPU_SLACK_PERMILLE,
    PlacementLoad,
    Prediction,
)
from .input import Request
from .load import (
    Charge,
    Choice,
    DEFAULT_PACK_LIMIT_PERMILLE,
    H_PLUS,
    HORIZON,
    Load,
    LoadedWorker,
    MAX_BALANCE,
    MAX_PACK_LIMIT_PERMILLE,
    SLOTS,
    least_loaded,
)
from .refusal import (
    CurveTerms,
    HostRefusal,
    MAX_KEPT_REFUSALS,
    Refusal,
    RefusalKind,
    Refusals,
)
from .score import (
    DecidedBy,
    EVALUATIONS_PER_WORKER,
    FitShape,
    HostFacts,
    LeaseFacts,
    Pack,
    PredictedLoad,
    ScoreConfig,
    ScoreKey,
)
from .queue import QueueBackfill, Walked, walk_in_order, walk_on
from .scorer import Explained, Scorer
from .whole import Bar, WholeMark, WholeWait
