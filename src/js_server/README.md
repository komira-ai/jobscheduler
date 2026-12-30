# js_server

The server's start, lanes and drain, and the shape of a host certificate, in Mojo (`docs/design/mojo-jobscheduler.md`,
section 3.2 and steps J26 and J27). The
Rust server starts one tokio runtime with its defaults (`crates/js-lease-server/src/program.rs`): as many workers as
CPUs, and a blocking pool that may grow to 512 threads. This one starts fixed lanes, and none of them grows:

| Lane | Size | Runs |
|---|---|---|
| Workers of komira's work-stealing runtime | the CPUs the process may use (`host_probe.service_worker_count`) | the tasks: at most one per connection (`max_connections`) and `SERVICE_TASKS` more |
| Store (`js_store`) | the store's session count (default 8), one thread per session | every store call; a call waits for a free session |
| Listen (`js-listen`) | 1 | the store's `LISTEN` connection |
| Pass (`js-pass`) | 1 | the placement pass, one at a time |

| Module | What it holds |
|---|---|
| `js_server.server` | `Server`: the start, which makes the lanes; `sizes` and `start_line`, read from the lanes; `drain` |
| `js_server.lanes` | `LaneSizes`, `start_line`, the lane names and `SERVICE_TASKS` |
| `js_server.drain` | `Drain` and `Running`: the running requests (a task's place from `admit`, a connection's from `admit_own`), which a drain waits for and cuts |
| `js_server.host_cert` | `host_of` and `CertFault`: the host a host certificate names, or the rule it breaks |

The start line names the size of each lane, as the lanes report it: `js-lease-server: starting <version>: workers
<n>, store <n>, listen <n>, pass <n>`.

The drain ports the wait and the cut of the Rust listener's (`accept_all` in `crates/js-lease-server/src/listener.rs`): from the moment it
begins it refuses new requests; it waits for the running ones until they finish or the drain timeout
(`--drain-timeout`, 10 s) passes on the clock it is given; then it cuts the requests still running (`Drain.cut`, which
a connection on a thread of its own reads, and the runtime's stop, which cancels the tasks), waits without a limit until
every cut connection, whose place `Drain.admit_own` gave, gave its place back (the second wait of `accept_all`,
`Drain.finish_cut`), and answers how many it cut. A cancelled task keeps its place until its last handle goes, so that
wait does not count it. A timeout too long to count in nanoseconds waits without a limit.

A host certificate (`crates/js-lease-server/src/host_cert.rs`) is an end entity's (not a CA's), with the extended key
usage `clientAuth` and nothing else, and exactly one DNS name, which is a valid host id: `host_of` answers that host,
or the first of those rules the certificate breaks, in that order, with the Rust server's text. URI names and the
subject's CN are not read. Whether the certificate chains to the client CA is the TLS handshake's check.

Not ported here: the routes and the agent listener (`js_agent_service`), the client listener, the tick loop, the poller and the rest of the Rust stop (the hold, the
final tick), which come with the steps that serve them; this release adds no configuration key or flag.

The examples below are built and run as tests with the package.

## The start line

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_server.lanes import LaneSizes, start_line

assert_equal(
    start_line("1.2.3", LaneSizes(workers=4, store=8, listen=1, placement=1)),
    "js-lease-server: starting 1.2.3: workers 4, store 8, listen 1, pass 1",
)
```

## A start, its lanes and its drain

A start with 2 workers and 3 store sessions: its lanes have those sizes, its start line names them, and a drain with
nothing running cuts nothing. The task, store-call and lane-work types are the ones later steps give it; here each does
nothing.

```mojo module
from std.testing import assert_equal
from async_rt.runtime.io_lane import IoWork
from async_rt.work_stealing.task_cell import StealableTask, TaskStep
from clock import ManualClock
from js_config.config import Limits
from js_server.server import Server
from js_state import Fake, Flaw, Store
from js_store.lane import StoreCall


struct Request(StealableTask):
    comptime Output = Int

    def __init__(out self):
        pass

    def step(mut self) -> TaskStep[Int]:
        return TaskStep[Int].done(0)

    def __deinit__(deinit self):
        pass


struct Call(StoreCall):
    def __init__(out self):
        pass

    def call[S: Store](mut self, store: S) raises:
        pass


struct Work(IoWork):
    def __init__(out self):
        pass

    def run(mut self) raises:
        pass


def main() raises:
    var server = Server[Request, Fake, Call, Work](
        Limits.default(), Fake.with_flaw(ManualClock(), Flaw.NONE), 3, Optional[Int](2)
    )
    assert_equal(server.sizes().store, 3)
    assert_equal(server.start_line("1.2.3"), "js-lease-server: starting 1.2.3: workers 2, store 3, listen 1, pass 1")
    assert_equal(server.drain(ManualClock()), 0)
```

## A drain refuses new requests and waits for the running ones

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from clock import ManualClock
from js_server.drain import Drain

var drain = Drain()
var running = drain.admit()
assert_true(Bool(running))
drain.begin()
assert_false(Bool(drain.admit()))
assert_equal(drain.finish(ManualClock(), UInt64(0)), 1)
_ = running^  # the request ends: its place is let go
assert_equal(drain.finish(ManualClock(), UInt64(0)), 0)
drain.cut()
assert_true(drain.is_cut())
```

## The host a host certificate names

<!-- mojo-hidden from std.testing import assert_true -->
```mojo
from js_server.host_cert import CertFault, host_of

var nothing = List[UInt8]()
try:
    _ = host_of(Span(nothing))
except fault:
    assert_true(fault == CertFault.Unreadable)
```
