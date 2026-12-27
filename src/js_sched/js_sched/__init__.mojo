"""`js_sched`: the scheduler core of jobscheduler, in Mojo (docs/design/mojo-jobscheduler.md, section 2.3).

The port of the Rust crate `js-sched` (crates/js-sched), in several steps. This step holds its leases and fencing.
Pure: it reads no clock, sleeps nowhere, opens no socket. Every time is a `FarmTime` the caller passes in.

- `js_sched.fence`: `SelfFence`, the worker's self-fence clock, and the lease timing of `js_types.sched.fence`,
  re-exported as the Rust module does.
- `js_sched.state`: `OpState`, where an operation is, and `Holding`, the lease it holds and its worker.
- `js_sched.requeue`: `Requeue`, a lease given up, `RequeueReason`, why, and `Gib`, a size written in GiB.
- `js_sched.cordon`: `Cordon`, where a cordoned worker is, and `Cordons`, every cordoned worker.

The root re-exports what the Rust crate's root does of these modules (`SelfFence`, `Cordon`, `OpState`, `Requeue`,
`RequeueReason`, `Gib`), with `Cordons` and `Holding`, which the Rust crate keeps to itself. The public API takes
and returns owned values only; no pointers.
"""

from .cordon import Cordon, Cordons
from .fence import SelfFence
from .requeue import Gib, Requeue, RequeueReason
from .state import Holding, OpState
