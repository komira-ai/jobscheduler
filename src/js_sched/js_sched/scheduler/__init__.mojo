"""`js_sched.scheduler`: the scheduler of crates/js-sched/src/scheduler.rs and src/scheduler/, one module for each Rust
file or part of one. Mojo cannot add methods to a struct from another module, so `Scheduler` is declared in `core` and
every other `impl Scheduler` block is a module of free functions that take the `Scheduler` first (`mut` where Rust has
`&mut self`); import them from their modules.

- `core`: `Scheduler`, `Operation`, `Held`, `QueueKey`, `UnservableWait`, `KeyApplied`, `StartSent`, `FinishedAt`, the
  constants `PLACEMENT_ROUND`, `UNSERVABLE_WAIT_NS` and `FINISHED_RETENTION_NS`, and the builders (`with_*`,
  `recording_requeues`, `take_requeues`, `operations`).
- `worker`: `Worker`, a registered worker as the scheduler holds it, and `of_first_provider`.
- `reservation_log`: `Placement`, `Hold`, `Log` and `Open`; `reservation_ops`: `recording_reservations`,
  `take_reservations`, `reservation_ended`, `record_release`.
- `gate`: `Gate`, `Holds`, `RoundStart` and `tail_of`; `gate_ops`: the settings that hold workers and operations
  (`with_backfill`, `reserve_outside`, `release_outside`, `place_only_on`, `set_cpu_judged`, `set_memory_judged`,
  `backfill_ask`, `overdue_margin_ms`, `wall_ceiling_ms`) and `noted`.
- `servable`: which live workers can run a request, for one round (its `__init__` lists its modules).
- `memory_ladder`: `MemoryLadder` and `LadderError`, the rungs an action climbs after it passes its own memory limit,
  and the constants `GIB`, `FARM_RERUNS` and `NOT_STARTED_RERUNS`.
- `memory_state`: `MemoryState`, the floors (`Floors`, `Floor`, `KeyFloor`, `FloorChange`), each held operation's
  memory runs (`OpKills`) and each node's busy-node kills, with `MEMORY_FLOORS`.
- `queueing`: `retire`, `submit`, `release`, `requeue`, `charging` and `floored`.
- `view`: the reads of a scheduler, `set_cost`, `lease_cpu_used`, `set_provider_rank`, `host_end`, `max_wall`.
- `place`, `note`: one placement round and a verdict on a queued operation.
- `commit`, `fault`, `give_up`, `phase`, `machine` (`apply`), `memory`, `recover`, `handoff`, `cancel`, `ids`; `hold`, `outage`, `matches`, `loss`: the rest of the scheduler's methods.
- `snapshot`: `Snapshot`, `LeaseView`, `QueueView` and the types they hold.
- `whole_order`, `whole_round`, `whole_api`, `whole_restore`, `whole_room`, `whole_view`: the whole-node state that
  reads the scheduler.

The public API takes and returns owned values only; no pointers.
"""

from .cancel import Cancelled
from .core import (
    FINISHED_RETENTION_NS,
    FinishedAt,
    Held,
    KeyApplied,
    Operation,
    PLACEMENT_ROUND,
    QueueKey,
    Scheduler,
    StartSent,
    UNSERVABLE_WAIT_NS,
    UnservableWait,
)
from .memory_ladder import (
    FARM_RERUNS,
    GIB,
    LadderError,
    MemoryLadder,
    NOT_STARTED_RERUNS,
)
from .memory_state import (
    Floor,
    FloorChange,
    FloorRow,
    Floors,
    KeyFloor,
    MEMORY_FLOORS,
    MemoryState,
    OpKills,
    Stamped,
)
from .recover import Fate, Recovered, RecoveredLease
from .snapshot import (
    Avoided,
    LeasePhase,
    LeaseView,
    MAX_AVOIDED,
    QueueGroup,
    QueueView,
    Snapshot,
    WaitingGroup,
)
from .whole_restore import RestoredMark, RestoredWhole, WholeError
from .whole_room import Room
from .whole_view import WholeReason, WholeState, WholeSummary
from .worker import Worker
