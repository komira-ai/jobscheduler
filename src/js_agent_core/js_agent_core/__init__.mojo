"""`js_agent_core`: the host agent's lifecycle and its worker, and its session with the server, in Mojo
(docs/design/mojo-jobscheduler.md, steps J14, J15 and J21).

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
- `js_agent_core.transport`: the `Transport` seam and `HttpTransport`, the server over komira's http_client with the
  host's certificate (crates/js-agent/src/transport.rs).
- `js_agent_core.session`: `Session`, hello, heartbeat and hello again (crates/js-agent/src/session), and
  `js_agent_core.verdict`: how an answer reads, and the lines the session logs.
- `js_agent_core.backoff`: `Backoff`, the wait after a failed exchange, with `Retry-After` as its floor.
- `js_agent_core.dispatch` and `js_agent_core.poller`: the dispatch long poll (crates/js-agent/src/dispatch): the
  `Cell` the session publishes its route in, the `Poller` and `serve`.
- `js_agent_core.drive`: `drive`, the loop around a session, and its drain at a stop request.
- `js_agent_core.commands`: `SystemCommands`, the machine's own programs run under a limit and an output cap (the
  program runner of crates/js-agent/src/facts.rs), as komira's `CommandRunner` and the readiness hook's `HookRunner`,
  and `Ran`, how a program ended.
- `js_agent_core.running`: `Running`, the version and start the agent says of itself, and the start line
  (crates/js-agent/src/running.rs).
- `js_agent_core.health`: `Health`, whether the host can take a job, and `HealthRoute`, the loopback route that
  answers `GET /healthz` and `GET /version` (crates/js-agent/src/health.rs).
- `js_agent_core.readiness`: `ReadinessHook`, the operator's readiness hook and the refusal it makes
  (crates/js-agent/src/readiness.rs).
- `js_agent_core.fake` and `js_agent_core.suite`: the fake runtime and the agent-suite harness the tests drive;
  `js_agent_core.standin`: a stand-in server on loopback for the session's tests.

The other modules (`admit`, `adopt`, `contact`, `event`, `exclusive`, `job`, `listing`, `retired`, `slots`, `taint`,
`codes`) are the lifecycle's parts. The public API takes and returns owned values only and has no unsafe pointers (the shared
state behind `Contact`, `Worker`, `WorkerHandle` and `Cell` is a private `ArcPointer`).
"""

from .backoff import Backoff, Jitter, SystemJitter
from .checks import CheckFinding, CheckHook, NoChecks
from .commands import HookRunner, PROBE_LIMIT_MS, PROBE_OUTPUT_CAP, Ran, SystemCommands, limit_text
from .config import Capacity, Config, MountRoots, ScratchRoot
from .contact import Contact, DEFAULT_SILENCE_STOP_MS
from .dispatch import Cell, Route
from .drive import Exit, Sleeper, Wake, drive
from .event import Event, EventKind
from .exclusive import Quiet
from .health import Health, HealthError, HealthRoute, HealthVerdict, StopFlag
from .lifecycle import Lifecycle
from .poller import Dial, Poller, serve
from .readiness import HookVerdict, HookWatch, HookWindow, ReadinessError, ReadinessHook, WorkerHook, hook_runner
from .restart import adopt
from .running import Previous, Running, SystemUnixClock, UnixClock, start_line
from .runtime import Runtime, RuntimeError
from .session import Drain, Session, Step
from .state_root import StateRoot
from .transport import Answer, HttpTransport, Transport
from .verdict import Fatal, Note, Reason, Verdict
from .worker import Handoff, QUEUE, Snapshot, Worker, WorkerHandle
