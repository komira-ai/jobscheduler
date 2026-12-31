# js_server_usage

The server's side of usage, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.2 and step J29): the usage files of
`crates/js-lease-server`. The hub, the recorder, the node series, the profile store and the history are `js_usage`'s;
this package is what the server adds on top of them: a heartbeat's wire load read as the plain values the usage seam
takes, the hook the heartbeat calls and the log lines of what a flush found, the sink over a state store with the
`usage-prune` duty of the job store, the settings and the usage side they build, and the two read routes of the usage
data as a handler a server's router can call. `crates/js-lease-server/src/usage.rs` only names `js_usage`'s seam for
the server; this package uses the names of `js_usage` as they are.

| Module | Ports | What it holds |
|---|---|---|
| `js_server_usage.map` | `usage_map.rs` | `load_in` (a wire load as plain values, the records whose lease id does not parse counted), `lease_of`, `limits_of`, `host_of`, `Mapped` |
| `js_server_usage.hub` | `usage_hub.rs` | `Usage` (the hub behind the heartbeat hook, `tick`, `finish`, the reads), `beat_load`, `NoLeases`, `wall_minute` |
| `js_server_usage.report` | `report` and `log_minute` of `usage_hub.rs` | `Line`, `LineLevel`, `report` and `prune_line`: what a flush or a prune found, as log lines |
| `js_server_usage.node_usage` | `usage_js.rs` | `NodeUsage`, the sink over a state store with its two-halved prune, the constants |
| `js_server_usage.open` | `StoreSetup`, `open`, `sink_over`, `no_names` of `usage_js.rs` | `StoreSetup`, `sink_over`, `open_file`, `recorded_line`, `NoNames` |
| `js_server_usage.setup` | `usage_setup.rs` | `UsageSetup` and its three builds, `UsageKeys`, `InstanceCounter`, `usage_db`, `usage_setup` |
| `js_server_usage.query` | the reading half of `usage_api.rs` and the error body of `wire.rs` | `host_id`, `key_id`, `number`, `parse_query`, `window`, `page`, `key_body`, the JSON bodies, `ApiError` |
| `js_server_usage.routes` | the handlers of `usage_api.rs` | `UsageRoutes.serve`, `UsageReply` |
| `js_server_usage.testing` | the helpers of the Rust tests | the loads, readings and rigs the tests share |

What is not ported, and why:

- The placement poller, the ticker and the server's tasks (`poller.rs`, `ticker.rs`, `server_tasks.rs`): they are
  `js_server`'s and come in a step of their own.
- A panic in the sink caught around a heartbeat's hook, and the Rust test of it
  (`a_panic_in_the_sink_is_a_fault_and_the_hook_returns`): Mojo has no panic and `UsageSink.observe` does not raise.
- The client listener the routes sit on in the Rust server (`/v1/usage/*` is on `api::router`, behind the client token):
  no Mojo client listener is served yet (`src/js_server/README.md` lists it under "Not ported"), so `UsageRoutes` is a
  handler that a router calls and nothing in this repository mounts it. It checks no token.

What the port does differently from Rust, in every module:

- No trait objects: `Usage[S]`, `NodeUsage[S, I]` and `UsageRoutes[S]` are generic over the sink and the store, where
  Rust holds an `Arc<dyn UsageSink>` and an `Arc<dyn Store>`. `UsageSetup.build` is three functions (`build_kept`,
  `build_file`, `build_supplied`), one for each place the sink can be, each answering a `Built` with the flag of whether
  the sink keeps its rows in the state store; `open` is `sink_over` for a store the caller holds and `open_file` for the
  usage file.
- Nothing reads a clock: the wall minute (or `now_ms`) is an argument, `wall_minute` turns a clock reading in
  nanoseconds into one. Rust's `Usage::new` read the server's clock for it.
- `tick`, `finish` and the reads are plain blocking calls on the calling thread, where Rust runs them on the pool for
  blocking calls. The caller picks the lane. `tick`, `finish` and `UsageRoutes.serve` return the lines they would log
  (`Line`) and a caller writes them where the server's log goes.
- The map of work keys to profile names (`NameMap`) is `js_usage`'s `KeyMap` applied by `MappedCurves`; `NodeUsage.over`
  takes none, and `StoreSetup` has no `names` and no prune duty (the duty is an argument of `sink_over`, since its job
  store is over the store that was opened).
- Rust's static counter of the usage sides built in the process is an `InstanceCounter` the server makes once and builds
  every usage side with, and the process id is read by `process_id`.
- The reads of a request and the bodies of the answers are written by hand, in the order and the compact form
  serde_json gives them.
- axum's answers for the methods are kept: another method than GET and HEAD on a usage path is a 405 with
  `Allow: GET,HEAD`, a HEAD is a GET without its body, and a usage path with nothing after it is no route.

## A wire load becomes plain values

A lease id on the wire is `<term>-<seq>` in canonical decimal; a record whose id does not parse is left out and counted,
never an error. The host's CPU and memory are the host's when the agent sends them.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_types import LeaseId
from js_wire import NodeLoad
from js_server_usage import limits_of, load_in

var load = NodeLoad(7, 6_000_000, 5_000_000, UInt64(1) << 30)
load.covered.append("3-4")
load.covered.append("03-4")
load.host_cpu_usec = Optional[UInt64](42_000_000)
var mapped = load_in(load)
assert_equal(mapped.unparsable, UInt64(1))
assert_equal(len(mapped.load.covered), 1)
assert_true(mapped.load.covered[0] == LeaseId.new(3, 4))
assert_equal(mapped.load.cpu_usage_usec, UInt64(42_000_000))
assert_equal(limits_of(8001, 7).threads, UInt32(9))
```

## The usage side counts what a heartbeat brings and says what a flush found

`Usage.on_beat` takes the heartbeat's host id, epoch and load; a host id that is no id is counted as a record dropped,
and a load with a scalar out of range is counted as rejected. A tick or a final flush returns the lines to log.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.memory import ArcPointer
from js_usage import Limits, NoUsage
from js_wire import NodeLoad
from js_server_usage import Usage

var usage = Usage[NoUsage](
    ArcPointer[NoUsage](NoUsage()), Limits(threads=8, memory_bytes=UInt64(1) << 34), 16
)
usage.on_beat("UPPER", 3, Optional[NodeLoad](), 16)
var bad = NodeLoad(1, 10, 10, UInt64.MAX)
usage.on_beat("h1", 3, Optional[NodeLoad](bad^), 16)
var counts = usage.counters()
assert_equal(counts.records_dropped, UInt64(1))
assert_equal(counts.loads_rejected, UInt64(1))
assert_equal(len(usage.tick(16)), 0)
assert_equal(len(usage.finish(17)), 0)
```

## The usage routes answer from the sink

`UsageRoutes.serve` answers a request line: the rows of a node, a key's profile, or an error that says what kind of
fault the request was and nothing of the request. A path that is no usage route answers nothing, so the caller's 404
stands.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.memory import ArcPointer
from js_usage import Limits, NoUsage
from js_server_usage import Usage, UsageRoutes

var usage = Usage[NoUsage](
    ArcPointer[NoUsage](NoUsage()), Limits(threads=8, memory_bytes=UInt64(1) << 34), 16
)
var routes = UsageRoutes[NoUsage](ArcPointer[Usage[NoUsage]](usage^))
var quiet = routes.serve("GET", "/v1/usage/nodes/h1", 100).value().copy()
assert_equal(quiet.status, 200)
assert_equal(quiet.body, '{"host":"h1","from":41,"to":100,"rows":[],"next":null}')
var bad = routes.serve("GET", "/v1/usage/nodes/H1", 100).value().copy()
assert_equal(bad.status, 400)
assert_equal(bad.body, '{"error":"bad-request","reason":"not a valid host id"}')
var unknown = routes.serve("GET", "/v1/usage/keys/act.build", 100).value().copy()
assert_equal(unknown.status, 404)
assert_equal(unknown.body, '{"error":"unknown-key"}')
assert_false(Bool(routes.serve("GET", "/v1/usage/other", 100)))
```

## The settings name the usage file and build the usage side

With no `--usage-db` the usage file is `usage.db` beside the state file; `--usage-off` leaves none, and a usage side
built with it is empty. A sink the caller supplies is never in the state store.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.memory import ArcPointer
from js_usage import Limits, NoUsage
from js_server_usage import UsageKeys, usage_setup

var keys = UsageKeys(Optional[String](), False, 4096, 7)
var setup = usage_setup(keys, "/var/lib/js/state.db")
assert_equal(setup.db.value(), "/var/lib/js/usage.db")
var limits = Limits(threads=8, memory_bytes=UInt64(1) << 34)
var built = setup.build_supplied[NoUsage](1_000_000, limits, ArcPointer[NoUsage](NoUsage()))
assert_true(Bool(built.usage))
assert_false(built.in_store)
var off = usage_setup(UsageKeys(Optional[String](), True, 4096, 7), "/var/lib/js/state.db")
assert_false(Bool(off.db))
```

The public API takes and returns owned values and `ArcPointer` handles; it has no raw pointer types.
