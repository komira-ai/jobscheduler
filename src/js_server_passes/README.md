# js_server_passes

The passes of the job tables that the job-service conformance suite needs, in Mojo
(`docs/design/mojo-jobscheduler.md`, section 2.2 and step J28). They are written against `js_jobs`'s `JobStore`, which is
generic over the `js_state` store, as the Rust passes are written against the same trait; each takes the job store and
does what the Rust function of the same name does.

| Module | Ports | What it holds |
|---|---|---|
| `js_server_passes.retry` | `crates/js-lease-server/src/job_retry.rs` | `attempt_end` (how an attempt ended, for the retry decision), `host_refused`, `next` (what follows), `retry` (the commit of a retry), `end_or_retry` and its answer `Settled`, with the retry for memory and for host memory |
| `js_server_passes.alloc` | `crates/js-lease-server/src/job_alloc.rs` | `Freed`, `free_allocation` (the one way an allocation is freed), `lose_on_absent`, `reason_of` |
| `js_server_passes.loss` | the first way of `crates/js-lease-server/src/job_loss.rs` | `lose_absent`, the `HostObserver` it asks what the provider reads of a host, `AbsentPass`, `brakes` |

What is not ported, and why:

- The metrics parameter of every function (`MetricsSink`) and the `tracing` lines: the metrics come with step J32, the
  server's log with the passes' tick (J29). The hosts the brake held are returned in `AbsentPass.braked`.
- The usage history row that Rust writes in the commit that frees an allocation (`history`, `js_usage::ended_writes`):
  a free here writes no row beside it, and `answer_retired`, which serves a host's retirement, is not ported.
- `lose_unlisted`, `lose_silent` and `settle_absent`, the other ways a job becomes lost and an operator's settlement:
  their callers come with step J29.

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
from js_server_passes import end_or_retry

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

var settled = end_or_retry(jobs, job, JobEnd.lost())
assert_true(settled.is_retried())
assert_equal(settled.record.state, JobState.Queued)
assert_equal(len(settled.record.attempt.history()), 1)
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
