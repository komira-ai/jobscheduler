# js_server

The server's start, lanes and drain, in Mojo (`docs/design/mojo-jobscheduler.md`, section 3.2 and step J26), the delivery of
jobs' completion callbacks and the webhook sink of the alerts (step J31). The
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
| `js_server.drain` | `Drain` and `Running`: the running requests, which a drain waits for |
| `js_server.callbacks` | the delivery of completion callbacks: `pass_with`, `Delivery`, `Deliverers`, `store_addresses`, `start_callbacks`, `CallbackSend` and its production form `SenderSend` |
| `js_server.alerts` | `alert_sink`: the webhook sink the configuration file names for the scaler's alerts |

The start line names the size of each lane, as the lanes report it: `js-lease-server: starting <version>: workers
<n>, store <n>, listen <n>, pass <n>`.

The drain ports the wait and the cut of the Rust listener's (`accept_all` in `crates/js-lease-server/src/listener.rs`): from the moment it
begins it refuses new requests; it waits for the running ones until they finish or the drain timeout
(`--drain-timeout`, 10 s) passes on the clock it is given; then it stops the runtime, which cuts the requests still
running, and answers how many it cut. A timeout too long to count in nanoseconds waits without a limit.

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

Not ported here: the log lines and metrics of the callbacks (a `CallbackCounts` stands in for the meter), the peer address
of each host's heartbeat (the agent service's step), the alerts of the store's health and of the scaler (the loader still
refuses `server.alert_webhook_url`, because nothing sends them yet), the routes, the listeners, the tick loop, the poller and the rest of the Rust stop (the hold, the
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
```

## The store's hosts are the cluster's own addresses

An address given as written is taken as it is and never sent to the resolver; a name is resolved
(IPv4 only, as the system resolver answers here), and one that does not resolve adds nothing.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_callback import Address
from js_server.callbacks import SystemLookup, store_addresses

var hosts = List[String]()
hosts.append("10.0.0.7")
hosts.append("fd00::8")
var resolver = SystemLookup()
var found = store_addresses(hosts, resolver)
assert_equal(len(found), 2)
assert_true(found[0] == Address.v4(10, 0, 0, 7))
```

## A start denies the server's own addresses

A start makes the addresses it listens on the cluster's own: the rule denies them to every callback. With no job tables
it starts no delivery threads.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.memory import ArcPointer
from clock import ManualClock
from js_callback import Address, AddressRule
from js_jobs.ids import RandomIds
from js_jobs.store.job_store import JobStore
from js_server.callbacks import SystemLookup, start_callbacks, system_sender
from js_state import Fake

var rule = AddressRule(List[Address]())
var listening = List[Address]()
listening.append(Address.v4(10, 1, 2, 3))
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
assert_false(rule.admits(Address.v4(10, 1, 2, 3)))
assert_true(rule.admits(Address.v4(10, 1, 2, 4)))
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
