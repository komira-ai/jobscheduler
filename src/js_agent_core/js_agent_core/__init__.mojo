"""`js_agent_core`: the host agent's lifecycle and its worker, in Mojo (docs/design/mojo-jobscheduler.md, step J14).

The port of the lifecycle of the Rust crate `js-agent` (crates/js-agent/src/lifecycle and crates/js-agent/src/worker.rs)
over a container runtime it is given. It holds:

- `js_agent_core.runtime`: the `Runtime` seam (create, poll, stop, remove, list), the labels a run's container carries,
  and what a poll finds.
- `js_agent_core.checks`: the `CheckHook` seam of the post-job checks, and `CheckFinding`.
- `js_agent_core.config`: what the lifecycle is told at its start (`Config`, `Capacity`, `MountRoots`, `ScratchRoot`).
- `js_agent_core.state_root`: the files kept across a restart (the taint marker, the owed checks, the held results,
  the retired fences).
- `js_agent_core.lifecycle`: `Lifecycle`, the per-job state machine, and `js_agent_core.restart`: `adopt`, the
  lifecycle of an agent's start over what an earlier process left.
- `js_agent_core.worker`: `Worker`, the lifecycle's own thread behind a bounded order queue of `QUEUE` orders.
- `js_agent_core.fake` and `js_agent_core.suite`: the fake runtime and the agent-suite harness the tests drive.

The other modules (`admit`, `adopt`, `contact`, `event`, `exclusive`, `job`, `listing`, `retired`, `slots`, `taint`,
`codes`) are the lifecycle's parts. The public API takes and returns owned values only and has no unsafe pointers (the shared
state behind `Contact` and `Worker` is a private `ArcPointer`).
"""

from .checks import CheckFinding, CheckHook, NoChecks
from .config import Capacity, Config, MountRoots, ScratchRoot
from .contact import Contact, DEFAULT_SILENCE_STOP_MS
from .event import Event, EventKind
from .exclusive import Quiet
from .lifecycle import Lifecycle
from .restart import adopt
from .runtime import Runtime, RuntimeError
from .state_root import StateRoot
from .worker import Handoff, QUEUE, Snapshot, Worker
