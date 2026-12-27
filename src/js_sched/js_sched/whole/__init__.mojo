"""`js_sched.whole`: whole-host placement, the part of crates/js-sched/src/scheduler/whole.rs and
src/scheduler/whole/ that reads no scheduler state. The scheduler's own methods of those files (the drain order,
the round and its caps, the hold, the restore and the reads by worker) come with the scheduler, in a later step.
One module for each Rust file, with `drain` for the types of whole.rs:

- `bar`: `Bar`, what keeps a whole-machine request off a worker, and `set_bar`, which keeps the stronger bar
  (src/scheduler/whole/bar.rs); `WorkerBars`, the bars of one request by worker.
- `tie`: `kept_first`, the tie rule of a mark picked again by the least tail (src/scheduler/whole/tie.rs).
- `drain`: `WholeMark`, `WholeWait`, and `Drain`, the marks, bars, waits and whole holders of the whole-node
  requests, with `Turn` and `KeptOff` (src/scheduler/whole.rs).

Pure: no clock, no sleep, no socket. The public API takes and returns owned values only; no pointers.
"""

from .bar import Bar, WorkerBars, set_bar
from .drain import Drain, KeptOff, Turn, WholeMark, WholeWait
from .tie import kept_first
