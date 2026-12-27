"""`js_sched`: the scheduler core of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-sched` (crates/js-sched), in several steps. So far it holds its leases and fencing,
its admission by load with time profiles, and its load score.
Pure: it reads no clock, sleeps nowhere, opens no socket. Every time is a `FarmTime` the caller passes in.

- `js_sched.fence`: `SelfFence`, the worker's self-fence clock, and the lease timing of `js_types.sched.fence`,
  re-exported as the Rust module does.
- `js_sched.state`: `OpState`, where an operation is, and `Holding`, the lease it holds and its worker.
- `js_sched.requeue`: `Requeue`, a lease given up, `RequeueReason`, why, and `Gib`, a size written in GiB.
- `js_sched.cordon`: `Cordon`, where a cordoned worker is, and `Cordons`, every cordoned worker.
- `js_sched.refusal`: `Refusal`, why the load predicate refused a host a request, with its figures, and the bounded
  log of them (`RefusalLog`, `Refusals`).
- `js_sched.input`: `Request`, one execution request as the front submits it.
- `js_sched.load`: `Charge`, the slot constants of the load score, the previous ranking (`Load`, `least_loaded`) and
  `Choice`, how the score came to its worker.
- `js_sched.score`: the load score's facts (`LeaseFacts`, `HostFacts`, the seam `PredictedLoad`), settings
  (`ScoreConfig`, `FitShape`) and key (`ScoreKey`, `Pack`, `DecidedBy`).
- `js_sched.scorer`: `Scorer`, which ranks the workers the predicate passed, and `SlotLoad`, the model placement
  hands it.
- `js_sched.admission`: admission by measured and predicted load (its `__init__` lists its modules).

The root re-exports what the Rust crate's root does of these modules (`SelfFence`, `Cordon`, `OpState`, `Requeue`,
`RequeueReason`, `Gib`, the refusals, `Request`; of the load and the score the constants, `Charge`, `Choice`,
`DecidedBy`, `EVALUATIONS_PER_WORKER`, `FitShape`, `HostFacts`, `LeaseFacts`, `Load`, `least_loaded`, `Pack`,
`PredictedLoad`, `ScoreConfig`, `ScoreKey` and `Scorer`; and of admission `FlagError`, `HORIZON_MINUTES`,
`LoadConfig`, `LoadCounters`, `LoadView`, `MAX_CPU_SLACK_PERMILLE`, `PlacementLoad` and `Prediction`), with `Cordons`
and `Holding`, which the Rust crate keeps to itself, and `LoadedWorker` and `Explained`, which stand for the Rust
pairs. The public API takes and returns owned values only; no pointers.
"""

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
from .scorer import Explained, Scorer
