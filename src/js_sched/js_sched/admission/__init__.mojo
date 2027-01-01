"""`js_sched.admission`: admission by measured and predicted load, the port of the `admission` module of
crates/js-sched (src/admission.rs and src/admission/).

An action is admitted to a worker when the worker's load, plus the predicted cost of what the measurement does not
yet cover, plus the predicted cost of the new lease, stays within the worker's capacity, for CPU and for memory
separately; a key with a learned curve is charged per minute of the next 30 and the predicate is checked at each.
One module for each Rust file, with two splits that keep the imports one way:

- `config`: `LoadConfig`, its flags (`FlagError`) and `PlacementLoad`.
- `counters`: `LoadCounters`, `Prediction`, `Blocked` and `charge`, the one place a flat charge is computed (from
  src/admission.rs).
- `guard`: the shape guard (`ShapeGuard`), which charges a key flat for a while when its curve keeps being wrong.
- `plausible`: the plausibility check of a worker's CPU signal (`Check`, `Mark`).
- `profile`: how a lease is charged over time (`Profile`, `Choice`, `Lane`).
- `totals`: one lease on a worker's ledger (`Entry`), the sums the predicate reads (`Totals`, `Lanes`) and its left
  side (`Left`) (from src/admission/ledger.rs and profile.rs).
- `horizon`: the predicate over the horizon and the flat-memory guard.
- `ledger`: one worker's load (`WorkerLoad`) and `clamped`.
- `head`: when a blocked head of the queue could start on a worker (`start_time`, `binding`, `Ratio`).
- `state`: the scheduler's admission state (`Admission`) and the operator's view of a worker (`LoadView`) (from
  src/admission.rs).

Pure: no clock, no sleep, no socket. The public API takes and returns owned values only; no pointers.
"""

from .config import (
    FlagError,
    LoadConfig,
    MAX_CPU_SLACK_PERMILLE,
    PlacementLoad,
    scale,
    scale_up,
)
from .counters import Blocked, LoadCounters, Prediction, charge, fit_minutes_of
from .`guard` import DEMOTED_RUNS, MAX_KEYS, Resource, RunsLeft, ShapeGuard
from .head import LeaseEnd, Ratio, binding, start_time
from .horizon import cpu_left, flat_memory_refusal, mem_left, new_charge, refusal
from .ledger import LeaseCharge, WorkerLoad, clamped
from .plausible import IDLE_HIGH_WINDOWS, SPAN_CPU_USEC, SPAN_MAX_USEC, Check, Mark
from .profile import (
    HORIZON_MINUTES,
    MIN_RUNS,
    PROFILE_H_PLUS,
    PROFILE_HORIZON,
    PROFILE_SLOTS,
    Choice,
    Lane,
    Profile,
    shift_cell,
    slot_minute,
)
from .state import Admission, LoadView
from .totals import UNMEASURED_CPU_FLOOR_MILLIS, Ended, Entry, Lanes, Left, Totals
