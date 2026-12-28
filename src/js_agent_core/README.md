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
