# js_server_passes

The passes of the job tables that the job-service conformance suite needs, in Mojo
(`docs/design/mojo-jobscheduler.md`, section 2.2 and step J28). They are written against `js_jobs`'s `JobStore`, which is
generic over the `js_state` store, as the Rust passes are written against the same trait; each takes the job store and
does what the Rust function of the same name does.

| Module | Ports | What it holds |
|---|---|---|
| `js_server_passes.retry` | `crates/js-lease-server/src/job_retry.rs` | `attempt_end` (how an attempt ended, for the retry decision), `host_refused`, `next` (what follows), `retry` (the commit of a retry), `end_or_retry` and its answer `Settled`, with the retry for memory and for host memory |
| `js_server_passes.alloc` | `crates/js-lease-server/src/job_alloc.rs` | `Freed`, `free_allocation` (the one way an allocation is freed, with the usage history row written beside it), `answer_retired`, `cancel_and_free`, `lose_on_absent`, `reason_of` |
| `js_server_passes.alloc_history` | the history half of `crates/js-lease-server/src/job_alloc.rs` | `history` (the usage rows of a freed allocation), `HistoryBeside` (what a free writes in its commit), `ended_reason`, `booked_of`, `attempt_times` |
| `js_server_passes.history_trim` | `crates/js-lease-server/src/job_store/history_trim.rs` | `HistoryTrim`: the pass that deletes usage history past its retention |
| `js_server_passes.loss` | the first way of `crates/js-lease-server/src/job_loss.rs` | `lose_absent`, the `HostObserver` it asks what the provider reads of a host, `AbsentPass`, `brakes` |
| `js_server_passes.loss_more` | the other ways of `crates/js-lease-server/src/job_loss.rs` | `lose_unlisted` (a returning host's listing omits a job), `lose_silent` (a host silent past its limit), `settle_absent` (an operator's settlement) and its answer `Settlement` |
| `js_server_passes.expiry` | `deadline`, `due` and `expire` of `crates/js-lease-server/src/job_expiry.rs` | the queue-wait and start-timeout rules: `deadline`, `due`, `expire`, `Deadline`, `Expired` |
| `js_server_passes.metrics` | the calls of the `MetricsSink` trait of `crates/js-lease-server/src/metrics.rs` that the passes make | `PassMetrics`, the sink every pass counts into and a test reads back; `RetryOutcome`, `StreakChange` and the records of what was told |
| `js_server_passes.limits` | `JobLimits` of `crates/js-lease-server/src/job_expiry.rs` | `JobLimits`, `DEFAULT_SILENCE_LIMIT_NS`: the time rules of the job pass, in nanoseconds |
| `js_server_passes.caps` | the `reports_*` and `reported_*` functions and `state_of` of `crates/js-lease-server/src/admit.rs` | what a host's hello says its agent can do (`reports_host_jobs`, `reports_held_beat`, ..., `reported_os`, `reported_mount_providers`, `reported_xcodes`, `reported_vm_images`) and the precedence of a host's state (`state_of`) |
| `js_server_passes.admission` | `crates/js-lease-server/src/admit.rs` (the admission half) | `JobAdmission` (a `js_job_service` `Admission`: whether anything could ever serve a job, over the registry's hosts, the `node/` rows and the launching providers), `PoolAdmit`, `Launching`, `provider_view`, `registered`, `row_host` |
| `js_server_passes.node_rows` | `crates/js-lease-server/src/node_rows.rs` | `Seen` (a host known by its row) and `read` (the rows of the pools the registry serves, with their marks and taints) |
| `js_server_passes.job_pass` | `crates/js-lease-server/src/job_pass.rs` | `run` (one pass: unprepared, expired, deleted, lost, silent), `Passed`, `RowsObserver`, `SilenceFloor` and `PassServer` (the registry, the tables and the limits a tick passes over: `job_pass`, `forget_silent_rows`, the history and feed trims) |
| `js_server_passes.store_health` | `crates/js-lease-server/src/store_health.rs` | `Pass` (a pass that ran or failed) and `FailureKind` (how a store failed) |
| `js_server_passes.beat` | the hello and heartbeat routes of `crates/js-lease-server/src/agent_api/` the job passes depend on | `serve_hello`, `record_hello`, `room_in_pool`, `heartbeat`, `serve_host_jobs`, `beat_row`, `Refused` |
| `js_server_passes.rows` | `crates/js-lease-server/src/sched/jobs_rows.rs` | `Offerer.offered` (the hosts a pass over the queued jobs offers, read from the rows and the registry), `Offered`, `RowsRead`, `HostSeen` (what the engine is told), `capacity_of`, `booked_capacity`, `open_to_jobs` |
| `js_server_passes.catalogs` | the part of `crates/js-lease-server/src/catalogs.rs` that admission reads | `Catalogs` (`with_provider`, `view`, `fetches`, `refresh_due`) and `Cached` (the catalogs with the clock) |
| `js_server_passes.host_starts` | `crates/js-lease-server/src/host_starts.rs` | `StartSign`, `Admit`, `after` (the streak after a listing's signs), `admit` (whether a pass may offer the host), `wait`, `tell` (what is counted of a change) |
| `js_server_passes.orphans` | `crates/js-lease-server/src/orphans.rs` | `held` (the orphans a host's row keeps), `judge` (the stops a listing decides and the guard), `Judged`, `Listing`, `HeldOrphans` |
| `js_server_passes.rank` | `crates/js-lease-server/src/sched/rank.rs` | `static_provider`, `static_then`, `order_of` (over a `RankConfig`, the part of a resolved configuration it reads), `rank` |
| `js_server_passes.sizes` | `crates/js-lease-server/src/job_sizes.rs` | `begin` (a start's loading or teaching of the job sizes, reading the kept sizes again `LOAD_TRIES` times while the store is busy, after a `Pause` of `FIRST_PAUSE` doubling), `Sizes.teach`, `Sizes.stop`, `Stopper`, `Taught` |
| `js_server_passes.assembly` | `assemble_placed` of `crates/js-lease-server/src/agents.rs` and `placer`, `settings_of` and `split` of `crates/js-lease-server/src/config/placement.rs` | `assemble` (the registry of the configured pools, the placer and the `PlaceServer` over the job tables, as the program and the engine's rig build them), `pool_config_of`, `settings_of`, `split` |
| `js_server_passes.place` | `crates/js-lease-server/src/sched/jobs_pass.rs` | `PlaceServer` (a `PassServer` with the placer, the offerer and the drain flag), `place_jobs`, `place_jobs_if_changed`, `pass_over_queue`, `note_inserted`, `whole_rules`, `Tainted`, `PassJobs` |
| `js_server_passes.binding_value` | the `Entry`, `Stored` and `Skew` of `crates/js-lease-server/src/agent_state.rs` and the encode and decode of `crates/js-lease-server/src/host_keys.rs` | `BindingEntry`, `Stored`, `decode`, `stored_value` (a host binding as the store holds it, the fields this build does not know kept), `Skew` (the store's clock less the server's), `BindingError` |
| `js_server_passes.binding_file` | `load`, `parse`, `render` and `replace` of `crates/js-lease-server/src/agent_state.rs` | the bindings kept in the `.agents` file: one TOML document written whole through a temporary file and read back |
| `js_server_passes.binding_store` | `BindingStore`, `Held` of `crates/js-lease-server/src/agent_state.rs` and `crates/js-lease-server/src/agent_state_scan.rs` | `BindingStore` (`in_store`, `save`, `restore`, `stored`, `change`, `commit_taint`, `applied`, `scan_stored`): the bindings written when they differ, each row at the version read, and the scan of the bindings the store holds |
| `js_server_passes.taints` | `crates/js-lease-server/src/agents_taints.rs` and `Agents::save_bindings` | `keep_taints`, `save_bindings`, `clear_taint`, `restore_job_taints`, `restore_at_start`, `put_back`, `take_in`: the taint of a host job on the host's binding |
| `js_server_passes.taint_skips` | `crates/js-lease-server/src/sched/taint_skips.rs` | `TaintSkips`: the line said once for a tainted host a pass skips |
| `js_server_passes.cordons` | `crates/js-lease-server/src/agents_cordon.rs` and `refresh` of `crates/js-lease-server/src/agent_api/rows.rs` | `CordonDesk`, `CordonFault`, `cordon`, `uncordon`, `cordon_now`, `refresh`, `mirror_cordons`, `restore_cordons`: a cordon decided by the job store's rows and kept there (no binding store: see the module header) |
| `js_server_passes.testing` | the helpers of `crates/js-lease-server/src/agent_api_job_rig.rs` that need no server | `tables`, `spec`, `placed`, `run`, `reread`, `exited`, `policy`, `booked`, `outcomes`: what the tests of the passes share |
| `js_server_passes.testing_engine` | `crates/js-lease-server/src/sched/engine_rig.rs` | `rig(pool, hosts, extra)`, `rig_of`, `Rig` (`hello`, `beat`, `advance`, `place`), the pool text, the readings and the config assembly the engine takes |
| `js_server_passes.testing_place` | the helpers of `crates/js-lease-server/src/sched/jobs_tests.rs` | `placer_on`, `open`, `queue`, `pass_of`, `finish`, `served` and the `NoMetrics` sink the tests of the placed jobs share |
| `js_server_passes.testing_pair` | `Server`, `server` and `say_hello` of `crates/js-lease-server/src/sched/jobs_rows_two_tests.rs` | `first_server`, `server_beside`, `say_hello`, `placement_of`: two servers over one store, each with a registry and a placer of its own |
| `js_server_passes.testing_rows` | the peer rig and `join` of `crates/js-lease-server/src/agent_api_peer_rig.rs` | a registry of the pool `burst` over the job tables, `join`, `write_row`, `peer_of` and the `StandIn` provider: what the tests of admission and of the node rows share |
| `js_server_passes.testing_rig` | the server rig of `crates/js-lease-server/src/agent_api_job_rig.rs` | `PassRig`: a server, its clocks and the job tables, with `register`, `join`, `beat`, `place`, `queue`, `tick` (the job pass and the registry's advance; no placement) |
| `js_server_passes.testing_agent` | `FakeAgent` of the same file | `FakeAgent`, `starts`, `stops` |
| `js_server_passes.testing_pass` | the helpers of `crates/js-lease-server/src/job_pass_tests.rs` | `Provider`, `pass_over`, `started`, `delete_row`, the job service's reads and the feed's |

What is not ported, and why:

- The `tracing` lines: the server's log comes with the passes' tick (a later step). The hosts the brake held are returned in
  `AbsentPass.braked`. The metrics a pass tells go through `PassMetrics` to a `js_server_metrics.Recorder`, which `/metrics`
  writes (src/js_server); a default `PassMetrics()` also keeps the events for the tests to read back, and
  `PassMetrics.serving(recorder)` keeps none.

## The farm requeues a job it lost

A job with no retry policy of its own is queued again, at once, when its host is lost: `end_or_retry` answers `Settled`
with the job as queued (`is_retried`), its lost attempt in its history.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from std.memory import ArcPointer
from clock import ManualClock
from js_jobs import Booked, JobEnd, JobState, JobStore, NewJob, RandomIds
from js_jobs.codec.fixtures import full_spec
from js_state import Fake, Flaw
from js_types import HostId, JobId
from js_server_passes import PassMetrics, RetryOutcome, end_or_retry

var jobs = JobStore[Fake, RandomIds].new(
    ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE)), RandomIds()
)
var spec = full_spec()
spec.retry = None
var id = JobId.parse("job-a")
_ = jobs.insert_queued(
    NewJob(id=Optional[JobId](id.copy()), spec=spec^, priority=0, client=None)
)
_ = jobs.place(id, HostId.new("host-a"), Booked.shape(1500, UInt64(1) << 30, 0, 0, 0))
_ = jobs.transition(id, JobState.Placed, JobState.Starting)
var job = jobs.transition(id, JobState.Starting, JobState.Running)

var metrics = PassMetrics()
var settled = end_or_retry(jobs, job, JobEnd.lost(), metrics)
assert_true(settled.is_retried())
assert_equal(settled.record.state, JobState.Queued)
assert_equal(len(settled.record.attempt.history()), 1)
assert_equal(metrics.retried_count(RetryOutcome.HostLost), 1)
assert_equal(metrics.exhausted(), 0)
```

## How an attempt ended, and what follows it

A refusal is classed by the agent's code, the part of its detail before the first colon; a refusal of the job's own
fault never retries, one of the host's does.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_jobs import JobEnd, StartFailure
from js_types import AttemptEnd, JobId
from js_server_passes import attempt_end, host_refused

var end = JobEnd.refused(StartFailure.AgentRefused, String("host-held: h1, h2"))
assert_equal(attempt_end(end), AttemptEnd.AgentRefused("host-held"))
var id = JobId.parse("job-1")
assert_false(host_refused(end, id))
assert_true(host_refused(JobEnd.refused(StartFailure.AgentRefused, String("vm-unavailable")), id))
```

## The brake on mass absence

One absent host is settled whatever the farm; two or more are held when they are more than half of the hosts that hold
an allocation.

<!-- mojo-hidden from std.testing import assert_false, assert_true -->
```mojo
from js_server_passes import brakes

assert_false(brakes(1, 10))
assert_false(brakes(5, 10))
assert_true(brakes(6, 10))
assert_true(brakes(2, 2))
```

## What a pass counts

Every pass takes a `PassMetrics`, tells it of each event, and a test reads what was told, oldest first. A copy of the sink
is a handle on the same record; the brake keeps the count of the passes it held and the hosts it held at the last one.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_server_passes import PassMetrics, RetryOutcome

var metrics = PassMetrics()
var same = metrics.copy()
same.job_lost()
metrics.job_retried(RetryOutcome.Memory)
metrics.absent_brake(3)
metrics.absent_brake(0)
assert_equal(metrics.lost(), 1)
assert_equal(metrics.retried_count(RetryOutcome.Memory), 1)
assert_equal(metrics.brake_passes(), 1)
assert_equal(metrics.brake_hosts(), 0)
assert_equal(RetryOutcome.HostLost.label(), "host-lost")
```

## A sink that serves `/metrics`

`PassMetrics.serving` counts into a `js_server_metrics.Recorder`, the one a scrape writes, and keeps no list of the events (a
default `PassMetrics()` keeps them for a test to read back).

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_server_metrics import Recorder
from js_server_passes import PassMetrics, RetryOutcome

var recorder = Recorder()
var metrics = PassMetrics.serving(recorder)
metrics.job_retried(RetryOutcome.Memory)
assert_equal(metrics.retried_count(RetryOutcome.Memory), 0)
var text = String()
recorder.write(text)
assert_true('\njs_job_retries_total{outcome="memory"} 1\n' in text)
```

## How long a job may wait

`JobLimits` holds the time rules of the job pass in nanoseconds: a queued job waits an hour, a placed job has fifteen
minutes to start, and a server that sets no silence limit uses thirty minutes.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_server_passes import DEFAULT_SILENCE_LIMIT_NS, JobLimits

var limits = JobLimits.default()
assert_equal(limits.max_queue_wait_ns, UInt64(3_600_000_000_000))
assert_equal(limits.start_timeout_ns, UInt64(900_000_000_000))
assert_equal(limits.silence_limit_ns, DEFAULT_SILENCE_LIMIT_NS)
assert_equal(limits.with_silence_limit(UInt64(1)).silence_limit_ns, UInt64(1))
```

## What a host's hello says its agent can do

A host reports each capability of its agent as a word: `host-jobs` is reported by the value `true` and by nothing else, and
the operating system by `linux` or `macos`.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from js_server_passes import reported_os, reports_host_jobs
from js_types import Os, TextMap

var caps = TextMap()
_ = caps.insert("host-jobs", "true")
_ = caps.insert("os", "macos")
assert_true(reports_host_jobs(caps))
assert_equal(reported_os(caps).value(), Os.Macos)
_ = caps.insert("host-jobs", "True")
assert_false(reports_host_jobs(caps))
```

## A host whose starts all fail is held back

Three starts in a row refused for a cause of the host hold it back; its first probe is thirty seconds later.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_jobs import StartStreak
from js_server_passes import Admit, StartSign, admit, after
from js_state import StoreTime

var signs = List[StartSign]()
signs.append(StartSign.Refused)
signs.append(StartSign.Refused)
signs.append(StartSign.Refused)
var now = StoreTime(UInt64(100_000_000_000))
var streak = after(StartStreak.default(), signs, now)
assert_equal(admit(streak, now), Admit.HeldBack)
assert_equal(admit(streak, StoreTime(UInt64(130_000_000_000))), Admit.Probe)
```
