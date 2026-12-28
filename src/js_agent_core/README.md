# js_agent_core

The host agent's lifecycle and its worker, in Mojo: the port of `crates/js-agent/src/lifecycle` and
`crates/js-agent/src/worker.rs` (step J14 of `docs/design/mojo-jobscheduler.md`). The examples below are built and
run as tests with the package.

A `Lifecycle` runs jobs over a container runtime (`Runtime`), a post-job check hook (`CheckHook`) and a clock it
is given. It reads only that clock and never sleeps: a heartbeat reply goes in with `apply`, and `step` polls and
cleans every job. A job's slot is freed only after its container and its scratch are gone and the checks passed.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_agent_core.fake import FakeChecks, FakeRuntime, boot, fresh_config, job_start, reply_of
from js_wire import HeldState, Outcome

var fake = FakeRuntime()
var clock = ManualClock(start_ns=UInt64(1) << 50)
var life = boot(fresh_config(), fake, FakeChecks(), clock)
_ = life.apply(reply_of(job_start("r1", "a")))
assert_true(life.held_jobs()[0].state == HeldState.Running)
_ = fake.exit("r1", 0)
_ = life.step()
var held = life.held_jobs()
assert_equal(len(held), 1)
assert_true(held[0].result.value().outcome == Outcome.Succeeded)
assert_equal(fake.alive(), 0)
```

The `Worker` owns a lifecycle on its own thread (`js-lifecycle`) behind a queue of `QUEUE` orders. A delivery
never waits: a full queue refuses it with `Handoff.Full`, and the caller sends again with its next heartbeat.
The lifecycle publishes a `Snapshot` after each step, which the caller reads without waiting for the thread.

A `Session` (step J15: `crates/js-agent/src/session`, `transport.rs` and `dispatch`) says hello to the server,
heartbeats, and says hello again when the server lost the session. Each `tick` sends one message over its
`Transport` and returns the wait before the next: the welcome's interval, 0 for a held reply, or a backoff whose
floor is the server's `Retry-After`. `HttpTransport` is the server over komira's http_client, presenting the
host's certificate; a test gives a scripted transport. `drive` runs the ticks and drains at a stop request, and
`serve` runs the dispatch long poll for the route the session's welcome publishes in a `Cell`.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock
from js_agent_core.fake import FixedJitter, ScriptedTransport
from js_agent_core.session import Session
from js_wire import Hello

var hello = Hello.decode(
    '{"protocol":{"min":1,"max":1},"host_id":"mac-01","pool":"builders","agent_version":"0.1.0",'
    + '"shape":{"cpu_millis":8000,"memory_bytes":17179869184,"gpus":0},"capabilities":{},"gpu_devices":[],'
    + '"labels":{},"phase":"serving","held":[]}'
)
var transport = ScriptedTransport()
transport.answer(
    200,
    '{"type":"welcome","protocol":1,"epoch":9,"heartbeat_interval_ms":5000,"grace_ms":15000,'
    + '"pool":"builders","session":"session-0001"}',
)
transport.answer(503, '{"error":"overloaded"}', UInt64(30_000))
var session = Session(hello^, transport.copy(), FixedJitter(0), ManualClock(start_ns=UInt64(1) << 50))
assert_equal(session.tick().after_ms, 5000)
var shed = session.tick()
assert_equal(shed.after_ms, 30_000)
assert_equal(String(shed.note.value()), "heartbeat failed: status 503 (overloaded)")
assert_equal(len(transport.posted()), 2)
```
