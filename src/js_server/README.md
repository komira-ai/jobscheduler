# js_server

The server's start, lanes, drain and job port, and the shape of a host certificate, in Mojo
(`docs/design/mojo-jobscheduler.md`, section 3.2 and steps J26, J27 and J28), the delivery of jobs' completion
callbacks and the webhook sink of the alerts (step J31). The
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
| `js_server.server` | `Server`: the start, which makes the lanes (`Server.over_shared` makes one over a store the job tables share); `sizes` and `start_line`, read from the lanes; `drain` |
| `js_server.lanes` | `LaneSizes`, `start_line`, the lane names and `SERVICE_TASKS` |
| `js_server.drain` | `Drain` and `Running`: the running requests, which a drain waits for and cuts |
| `js_server.callbacks` | the delivery of completion callbacks: `pass_with`, `Delivery`, `Deliverers`, `store_addresses`, `start_callbacks`, `CallbackSend` and its production form `SenderSend` |
| `js_server.alerts` | `alert_sink`: the webhook sink the configuration file names for the scaler's alerts |
| `js_server.host_cert` | `host_of` and `CertFault`: the host a host certificate names, or the rule it breaks |
| `js_server.testing` | `HostCa` and `HostLeaf`: for tests, a CA and the host certificates of each shape it issues in memory (`shapes`), so none is kept in the repository |
| `js_server.poller` | `Poller`, `Placing`, `PollerLoop`, `run`, `run_put_off`, `poked_pass`, `poll`, `PassWork`, `place_on_lane`: the placement poller (`crates/js-lease-server/src/poller.rs`) and the part of its pass that runs on the Pass lane |
| `js_server.testing_poller` | `FakePlacing`: for tests, agents that queue jobs, place them in a pass and keep taints, on a clock the test moves |
| `js_server.port` | `JobPort`: the job port, komira's server with the bearer check and the JSON gateway behind it on HTTP/1.1 and the gRPC binding on HTTP/2 with prior knowledge; `connection_limits`, `Counted`, `CountedGrpc` |
| `js_server.metrics_snapshot` | `Snapshot`, `JobsSeen`, `HostSeen`, `PlacerViews`, `read_jobs`, `placer_views`, `combine`: what a scrape reads of the job tables, the registry's hosts and the placer |
| `js_server.metrics_render` | `render`: the text of a scrape, the families in Rust order (the recorder's are written by js_server_metrics) |
| `js_server.metrics_placement` | `write_placement`: the placement families of the telemetry and the hosts' reports |
| `js_server.metrics_curves` | `write_curves` and `write_memory_shadow`: the curve-mode and memory-shadow families |
| `js_server.metrics_route` | `answer`, `serves`, `peer_may_read`, `not_found`, `ScrapeAnswer`: `GET /metrics` for a private peer, 503 when the job tables cannot be read |
| `js_server.metrics_help` | the HELP text of each family the snapshot writes |
| `js_server.metrics_testing` | `known_telemetry`, `seen_host`, `section`: the figures the tests of the scrape share |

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

**One port serves HTTP/1.1 and gRPC.** `h2_prior_knowledge` is on, as in the Rust `serve_both`: a plaintext connection
that starts with the HTTP/2 preface is served as h2, and any other as HTTP/1.1. The gRPC half is a `GrpcDispatch` the
port is given (`G`; the server's is `js_job_service.grpc.JobGrpc`). komira's h2 serve loop runs no middleware chain, so
`G` makes the bearer check itself, on the `authorization` metadata the seam now passes, and answers a call with no
client's token (or a wrong one) UNAUTHENTICATED with an empty message; a refused call's status details reach the
client in `grpc-status-details-bin`. A gRPC call holds a place of the server's `Drain` while `G` answers it
(`CountedGrpc`), as a request does. What is not ported: an h2 request of a JSON content type reaches `G` (komira's seam
hands it the h2 JSON types), which answers 401 without a token and 415 with one, where the Rust port serves the JSON
gateway on h2 too.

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

Each request holds a place of the server's `Drain` while its handler runs (`Counted`, and `CountedGrpc` for a gRPC call), so `Drain.running()` reads the
requests in flight. What a drain waits for is the connection: komira's drain has no request counter, a request is
answered inside the step that reads it, and a drain that begins between steps never finds one half done. `JobPort.drain`
begins the drain of the server and of komira's (no new connection, an idle connection closed, a busy one answers once
with `Connection: close`), steps until no connection is left, and answers how many connections were open when the drain
timeout passed on the clock it is given (komira cuts them on that step), so it returns once the cut connections are
dropped.

## The completion callbacks

The callbacks (`crates/js-lease-server/src/callbacks.rs`) are tried by `THREADS` (8) threads named `js-callbacks`, which are
not lane threads: a delivery makes blocking HTTP and store calls. A try (`pass_with`) claims one due callback at the
store's clock, checks its URL (a URL this build refuses is never sent: the try fails), sends it through a `CallbackSend`
with the claim's instant in seconds as the `webhook-timestamp`, and records the answer at the store's clock, counting it
in a `CallbackCounts`; an answer whose claim lapsed, or whose store failed, records and counts nothing. A thread tries
again at once after a try that claimed and otherwise waits `IDLE_NS` (1 s) on the clock it was given, or until a wake or
the stop; a stop ends each thread after its try in flight. `start_callbacks` makes the server's own addresses (where it
listens, and its store hosts', as written or resolved) the cluster's own, which no callback may reach, and starts the
threads only when it is given the job tables. The send a server uses is `system_sender(rule)`: js_callback's `Sender`
with `SEND_LIMIT_NS` (10 s, on the request and its TLS handshake; the lookup is bounded by the system resolver), the system resolver, the bundled roots and the kernel's TCP dial.

Not ported here, of the job port and the callbacks: the agent routes and listener (`js_agent_service`), the TLS acceptor
of the job port, the peer address of a connection and of each host's heartbeat, the client listener, the log lines and
metrics of the callbacks (a `CallbackCounts` stands in for the meter), the alerts of the store's health and of the
scaler (the loader still refuses `server.alert_webhook_url`, because nothing sends them yet), the tick loop, the implementation of
`Placing` over the agents' pass (`js_server_passes`) and the rest of the Rust stop (the hold, the final tick), which come with the steps that serve them; this release adds
no configuration key or flag.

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
from async_rt.work_stealing.step_io import StepIo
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

    def step(mut self, mut io: StepIo) -> TaskStep[Int]:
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

## A start over a store the job tables share

`Server.over_shared` starts the lanes over a store the job tables hold too: the store lane's calls and theirs go to
the one store, and the lane has the sessions it was given. The task, store-call and lane-work types do nothing, as
above.

```mojo module
from std.memory import ArcPointer
from std.testing import assert_equal
from async_rt.runtime.io_lane import IoWork
from async_rt.work_stealing.step_io import StepIo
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

    def step(mut self, mut io: StepIo) -> TaskStep[Int]:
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
    var shared = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    var server = Server[Request, Fake, Call, Work].over_shared(Limits.default(), shared, 8, Optional[Int](2))
    assert_equal(server.sizes().store, 8)
    assert_equal(server.start_line("1.2.3"), "js-lease-server: starting 1.2.3: workers 2, store 8, listen 1, pass 1")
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

## A scrape of `/metrics`

`serves` says whether a request is for the page (`GET /metrics` from a private peer); `answer` reads the job tables and
answers 200 with the text, or 503 when they cannot be read, and `answer_without_jobs` is the same for a server without the job
service. A request the page does not serve gets `not_found()`, which the listener writes as its answer to an unknown route.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_config.address import SocketAddr
from js_registry import HostView
from js_server.metrics_route import TEXT_FORMAT, answer_without_jobs, serves
from js_server.metrics_snapshot import PlacerViews
from js_server_metrics import Build, HeadHolds, Process, Recorder, StoreTally, Work

var private = Optional[SocketAddr](SocketAddr.parse("10.0.0.9:4000"))
var public = Optional[SocketAddr](SocketAddr.parse("192.0.2.1:4000"))
assert_true(serves(private, "/metrics"))
assert_false(serves(public, "/metrics"))

var recorder = Recorder()
recorder.job_lost()
var work = Work(7, 5, Optional[StoreTally](), List[HeadHolds]())
var build = Build("1.2.3", "0123abc")
var got = answer_without_jobs(
    private, "/metrics", List[HostView](), PlacerViews(), recorder, Process.of_this_process(), work, build
)
assert_equal(got.status, 200)
assert_equal(got.content_type, String(TEXT_FORMAT))
assert_true("\njs_jobs_lost_total 1\n" in got.body)
assert_true(got.body.endswith('js_build_info{version="1.2.3",commit="0123abc"} 1\n'))

var refused = answer_without_jobs(
    public, "/metrics", List[HostView](), PlacerViews(), recorder, Process.of_this_process(), work, build
)
assert_equal(refused.status, 404)
assert_equal(refused.body, "")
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

## The store's hosts are the cluster's own addresses

An address given as written is taken as it is and never sent to the resolver; a name is resolved
(IPv4 only, as the system resolver answers here), and one that does not resolve adds nothing.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_callback import IpAddr
from js_server.callbacks import SystemLookup, store_addresses

var hosts = List[String]()
hosts.append("10.0.0.7")
hosts.append("fd00::8")
var resolver = SystemLookup()
var found = store_addresses(hosts, resolver)
assert_equal(len(found), 2)
assert_true(found[0] == IpAddr.v4(10, 0, 0, 7))
```

## A start denies the server's own addresses

A start makes the addresses it listens on the cluster's own: the rule denies them to every callback. With no job tables
it starts no delivery threads.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.memory import ArcPointer
from clock import ManualClock
from js_callback import AddressRule, IpAddr
from js_jobs.ids import RandomIds
from js_jobs.store.job_store import JobStore
from js_server.callbacks import SystemLookup, start_callbacks, system_sender
from js_state import Fake

var rule = AddressRule(List[IpAddr]())
var listening = List[IpAddr]()
listening.append(IpAddr.v4(10, 1, 2, 3))
var resolver = SystemLookup()
var started = start_callbacks(
    rule,
    listening,
    Optional[List[String]](),
    resolver,
    Optional[ArcPointer[JobStore[Fake, RandomIds]]](),
    system_sender(rule.copy()),
    "server-a",
    ManualClock(),
)
assert_false(Bool(started))
assert_false(rule.admits(IpAddr.v4(10, 1, 2, 3)))
assert_true(rule.admits(IpAddr.v4(10, 1, 2, 4)))
```

## The alert webhook is checked at its keys

The token file is read first, and a refusal names the key at fault without repeating the token or the address.

```mojo module
from std.testing import assert_equal, assert_true
from js_config.refusal import BadValue
from js_config.secret import SecretFiles
from js_config.server_table import AlertKeys
from js_server.alerts import alert_sink


struct Files(SecretFiles, Movable):
    def __init__(out self):
        pass

    def read_private(self, path: String) raises BadValue -> List[UInt8]:
        raise BadValue(path + ": No such file or directory (os error 2)")

    def read_plain(self, path: String) raises BadValue -> String:
        raise BadValue(String("No such file or directory (os error 2)"))


def main() raises:
    var url = AlertKeys(
        webhook_url="https://hooks.example.org/x",
        token_file=Optional[String](),
        repeat_after=UInt64(3600000),
    )
    assert_true(Bool(alert_sink(Optional[AlertKeys](url.copy()), Files())))
    assert_true(not Bool(alert_sink(Optional[AlertKeys](), Files())))
    var with_token = AlertKeys(
        webhook_url="https://hooks.example.org/x",
        token_file=Optional[String]("/etc/js/hook-token"),
        repeat_after=UInt64(3600000),
    )
    var said = String()
    try:
        _ = alert_sink(Optional[AlertKeys](with_token^), Files())
    except e:
        said = String(e)
    assert_true(said.startswith("server.alert_webhook_token_file: "))

```
