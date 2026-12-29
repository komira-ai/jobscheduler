# js_server

The server's start, lanes and drain, in Mojo (`docs/design/mojo-jobscheduler.md`, section 3.2 and step J26). The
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

The start line names the size of each lane, as the lanes report it: `js-lease-server: starting <version>: workers
<n>, store <n>, listen <n>, pass <n>`.

The drain ports the wait and the cut of the Rust listener's (`accept_all` in `crates/js-lease-server/src/listener.rs`): from the moment it
begins it refuses new requests; it waits for the running ones until they finish or the drain timeout
(`--drain-timeout`, 10 s) passes on the clock it is given; then it stops the runtime, which cuts the requests still
running, and answers how many it cut. A timeout too long to count in nanoseconds waits without a limit.

Not ported here: the routes, the listeners, the tick loop, the poller and the rest of the Rust stop (the hold, the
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
