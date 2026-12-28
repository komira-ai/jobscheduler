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

The dispatch long poll runs beside the session. The session publishes each welcome in a `Cell`; `serve` polls the
route it gives, through a `Poller` that hands each answer's messages to the worker (a `WorkerHandle`) and sends their
acknowledgements in the next poll, until the cell is closed. A `Dial` says how `serve` makes its transport: as the
session's was made, from the same flags.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from clock import ManualClock
from js_agent_core.dispatch import Cell, Route
from js_agent_core.fake import FakeChecks, FakeRuntime, FakeWorker, FixedJitter, ScriptedTransport, boot, fresh_config
from js_agent_core.poller import Dial, Poller, serve
from js_wire import DispatchPoll

var fake = FakeRuntime()
var clock = ManualClock(start_ns=UInt64(1) << 50)
var worker = FakeWorker.start(boot(fresh_config(), fake, FakeChecks(), clock), clock, UInt64.MAX)
var transport = ScriptedTransport()
transport.answer(
    200,
    '{"messages":[{"kind":"stop","job_id":"j1","allocation_id":"11111111111111111111111111111111"}]}',
)
transport.answer(200, '{"messages":[]}')
var poller = Poller[FixedJitter, ManualClock](worker.handle(), FixedJitter(0), clock)
var route = Route(String("mac-01"), 9, String("session-0001"))
assert_true(poller.poll(transport, route).is_again())
assert_true(poller.poll(transport, route).is_again())
var acked = DispatchPoll.decode(transport.posted()[1].body)
assert_equal(acked.acks[0].allocation_id, "11111111111111111111111111111111")

# `serve` waits for a route and ends once the cell is closed.
var cell = Cell()
cell.close()
serve(cell, Dial(String("https://localhost:1"), String("host.pem"), String("host.key"), None), worker.handle(), FixedJitter(0), clock)
assert_false(Bool(cell.try_route()))
worker.shutdown()
```

A wait that another thread ends (`WorkerHandle.wait_room`, `Cell.pause`) reads its clock once for its deadline and
again just before it sleeps. The tests give it a `SeamClock`: a `ManualClock` that marks one of its readings, so the
other thread acts only once that reading was taken, and that can hold the reading until the test calls `resume`.

<!-- mojo-hidden from std.testing import assert_equal, assert_false, assert_true -->
```mojo
from clock import ManualClock
from js_agent_core.fake import SeamClock

var time = ManualClock(start_ns=1_000)
var clock = SeamClock(time, 2, hold=False)
assert_equal(clock.now_ns(), 1_000)
assert_false(clock.reached())
time.advance_ns(5)
assert_equal(clock.now_ns(), 1_005, "the seam reads the manual clock's time")
assert_true(clock.reached(), "the second reading was marked")
assert_true(clock.wait_reached())
```

## Health, version and the readiness hook (step J21)

`Health` (`crates/js-agent/src/health.rs`) holds what the session knows about the host and gives one verdict: placeable,
or not placeable for the first reason that holds (no session, the lease server's taint, the agent's own taint). A copy
is another handle on the same state, so the session's thread feeds it and the route's reads it; each change of the
verdict is one line for the journal. `HealthRoute` is the listener on a loopback address (`GET /healthz`, `GET
/version`; any other address is refused when it is bound), and `Running` is the version and start it says.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_agent_core.health import Health
from js_agent_core.running import Running

var health = Health()
health.admitted(True)
health.own_taint(True, Optional[String](String("pid 7 is running")))
assert_equal(String(health.verdict()), "not placeable: the agent holds a taint on this host: pid 7 is running")
var lines = health.take_lines()
assert_equal(len(lines), 3)
assert_equal(lines[0], "health: not placeable: no session with the lease server")
assert_equal(lines[1], "health: placeable")
assert_equal(Running(String("1.2.3"), Optional[UInt64](UInt64(5))).body(), "version 1.2.3\nstarted 5\n")
```

The readiness hook (`crates/js-agent/src/readiness.rs`) is a program the operator allowed, run for a whole-node lease
after the agent's own checks passed. `ReadinessHook.run` starts it through a `HookRunner` (`SystemCommands` is the
machine's) and says what it found: exit 0 is ready, 75 to 78 are the typed refusals with the first line it printed as
the detail.

```mojo module
from std.testing import assert_equal, assert_true
from std.tempfile import mkdtemp
from libc.file_calls import fchmod
from libc.posix_io import RawWriteFd
from js_agent_core.commands import Ran
from js_agent_core.readiness import HookRunner, HookVerdict, ReadinessHook
from js_wire import RefusalReason


struct Noisy(HookRunner, Movable):
    def __init__(out self):
        pass

    def execute(mut self, program: String, args: List[String], env: List[String]) -> Ran:
        return Ran.exited(Optional[Int](75), "exit status: 75", "timer noise 9 us\nsecond line\n")


def main() raises:
    var path = mkdtemp() + "/hook"
    var file = RawWriteFd.open_truncate(path)
    file.write_bytes(String("#!/bin/sh\nexit 0\n").as_bytes())
    fchmod(file.raw(), 0o755)
    file.close()
    var hook = ReadinessHook.new(path, List[String]())
    var runner = Noisy()
    var verdict = hook.run(runner)
    assert_true(verdict == HookVerdict.refused(RefusalReason.NoiseOverBound, "timer noise 9 us"))
```
