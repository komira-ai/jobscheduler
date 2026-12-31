# js_server

The server's start, lanes, drain and job port, and the shape of a host certificate, in Mojo
(`docs/design/mojo-jobscheduler.md`, section 3.2 and steps J26, J27 and J28). The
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
| `js_server.drain` | `Drain` and `Running`: the running requests, which a drain waits for and cuts |
| `js_server.host_cert` | `host_of` and `CertFault`: the host a host certificate names, or the rule it breaks |
| `js_server.testing` | `HostCa` and `HostLeaf`: for tests, a CA and the host certificates of each shape it issues in memory (`shapes`), so none is kept in the repository |
| `js_server.poller` | `Poller`, `Placing`, `PollerLoop`, `run`, `run_put_off`, `poked_pass`, `poll`, `PassWork`, `place_on_lane`: the placement poller (`crates/js-lease-server/src/poller.rs`) and the part of its pass that runs on the Pass lane |
| `js_server.testing_poller` | `FakePlacing`: for tests, agents that queue jobs, place them in a pass and keep taints, on a clock the test moves |
| `js_server.port` | `JobPort`: the job port, komira's HTTP/1.1 server with the bearer check and the JSON gateway behind it; `connection_limits`, `Counted` |

The start line names the size of each lane, as the lanes report it: `js-lease-server: starting <version>: workers
<n>, store <n>, listen <n>, pass <n>`.

The drain ports the wait and the cut of the Rust listener's (`accept_all` in `crates/js-lease-server/src/listener.rs`): from the moment it
begins it refuses new requests; it waits for the running ones until they finish or the drain timeout
(`--drain-timeout`, 10 s) passes on the clock it is given; then it cuts the requests still running (`Drain.cut`, which
a connection on a thread of its own reads, and the runtime's stop, which cancels the tasks), and waits again, with no
deadline, until every request place is let go, as the Rust loop waits for all its connection permits so that the cut
tasks are dropped before `serve` returns. It answers how many requests it cut. A connection's place is let go once it
reads the cut; a request task's when the task is dropped, which is when nothing holds its handle: the accept loop that
comes with the listener spawns a request and drops the handle, and a test joins the task from another thread. A
timeout too long to count in nanoseconds waits without a limit.

A host certificate (`crates/js-lease-server/src/host_cert.rs`) is an end entity's (not a CA's), with the extended key
usage `clientAuth` and nothing else, and exactly one DNS name, which is a valid host id: `host_of` answers that host,
or the first of those rules the certificate breaks, in that order, with the Rust server's text. URI names and the
subject's CN are not read. Whether the certificate chains to the client CA is the TLS handshake's check.

## The job port

`JobPort` (`js_server.port`) is the job service's listener (`serve_both` in `crates/js-lease-server/src/listener.rs`, with
the layers `job_api::gateway_over` puts on it): komira's `HttpServer` on the job listener's address (the tests bind
127.0.0.1 port 0), stepped by the caller one poll at a time with `serve_one_iteration_dispatch_chained`, the
`MiddlewareChain` of the Rust layer stack (none of komira's built-in layers: no CORS, tracing or logging, which the Rust
job port does not have), `js_job_service.bearer.Bearer` in the user slot (a request with no client's token is
answered 401 with an empty body before the gateway sees it) and `js_gateway.Gateway` as the dispatcher.

**The port serves HTTP/1.1 and not gRPC.** `h2_prior_knowledge` is off, and this is decided: gRPC is not served until
komira's gRPC seam carries the request's metadata (the `authorization` header the bearer check reads) and the status
details, and never without the bearer check. An HTTP/2 request would only reach komira's canned answer of its router,
past the bearer check and the gateway. The gRPC binding of the job service waits for that seam; the service's
`dispatch(caller, path, body)` is what it will call.

The limits of the server (`js_config.config.Limits`) map onto komira's `ConnectionLimits` (`connection_limits`):

| Rust limit | komira limit | What it holds |
|---|---|---|
| `max_connections` | `max_connections` | connections open at once; at the cap the port stops accepting and the kernel queues the rest |
| `header_timeout` | `header_timeout_ns` | the request head, and an idle keep-alive connection |
| `handshake_timeout` | `handshake_timeout_ns` | a TLS handshake (the port is plain until TLS is ported) |
| `read_timeout` | `read_timeout_ns` | a connection waiting to read, with no progress |
| `write_timeout` | `write_timeout_ns` | an answer the client does not read |
| `max_requests` | `max_requests` | the answer to the Nth request says `Connection: close` |
| `drain_timeout` | `drain_timeout_ns` | how long a drain waits before it cuts what is still open |

komira's limits are off at 0 where a Rust limit of 0 is a timeout already out, so a limit of 0 ms is 1 ns, and a limit
too long to count in nanoseconds is `UInt64.MAX`.

Each request holds a place of the server's `Drain` while its handler runs (`Counted`), so `Drain.running()` reads the
requests in flight. What a drain waits for is the connection: komira's drain has no request counter, a request is
answered inside the step that reads it, and a drain that begins between steps never finds one half done. `JobPort.drain`
begins the drain of the server and of komira's (no new connection, an idle connection closed, a busy one answers once
with `Connection: close`), steps until no connection is left, and answers how many connections were open when the drain
timeout passed on the clock it is given (komira cuts them on that step), so it returns once the cut connections are
dropped.

Not ported here: the agent routes and listener (`js_agent_service`), the TLS acceptor of the job port, the peer
address of a connection, the client listener, the tick loop, the ticker, the implementation of `Placing` over the agents' pass (`js_server_passes`), and the rest of the Rust stop (the hold, the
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

## The placement poller

A submit pokes the poller (`poke`) and its pass runs at once; a heartbeat's poke (`poke_after_beat`) brings a pass at
least 250 ms after the last one a heartbeat brought began, and `run` answers how many milliseconds a poke that comes
sooner must wait. Pokes are one permit. `PollerLoop.turn` is the select of the Rust poller one step at a time: stop is
heeded between passes, then a poke, then the put-off pass once its wait is over. The pass itself is the server's
`Placing` (`place_jobs_if_changed`, then `keep_taints`); `PassWork` and `place_on_lane` run it on the Pass lane, whose
one thread makes the passes run one at a time. Where Rust's poller waits on a tokio `Notify` and a tokio sleep, `poll`
parks on a `Condvar`, and the put-off wait is read on the server's clock.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_server.poller import Poller, PollerLoop, Turn
from js_server.testing_poller import FakePlacing

var agents = FakePlacing()
agents.host_came()
agents.queue("job-a")
var poller = Poller()
var loop = PollerLoop()
poller.poke_after_beat()
assert_equal(loop.turn(poller, agents), Turn.RAN)
assert_equal(agents.state_of("job-a"), "placed")
# A second heartbeat's poke at once is put off by the gap, then run.
agents.queue("job-b")
poller.poke_after_beat()
assert_equal(loop.turn(poller, agents), Turn.RAN)
assert_equal(agents.state_of("job-b"), "queued")
agents.advance_ms(250)
assert_equal(loop.turn(poller, agents), Turn.RAN_PUT_OFF)
assert_equal(agents.state_of("job-b"), "placed")
```

## The limits of the job port

The server's limits, as komira's connection limits: times in nanoseconds, a limit of 0 ms as 1 ns.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_config.config import Limits
from js_server.port import connection_limits

var limits = Limits.default()
limits.drain_timeout_ms = 0
var mapped = connection_limits(limits)
assert_equal(mapped.max_connections, 256)
assert_equal(mapped.max_requests, 100)
assert_equal(mapped.header_timeout_ns, UInt64(10_000_000_000))
assert_equal(mapped.read_timeout_ns, UInt64(30_000_000_000))
assert_equal(mapped.drain_timeout_ns, UInt64(1))
```
