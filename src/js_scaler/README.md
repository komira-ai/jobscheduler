# js_scaler

The scaler of jobscheduler's elastic pools, in Mojo (`docs/design/mojo-jobscheduler.md`, step J12): the port of the
Rust crate `js-scaler`, in several steps.

The examples below are built and run as tests with the package.

## Milliseconds

An instant is `Millis`, milliseconds since the Unix epoch, saturating at the largest count a signed 64-bit integer
holds. A duration is a `UInt64` of nanoseconds.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_scaler import Millis, MINUTE_NS

var start = Millis.new(1000)
assert_equal(start.plus(MINUTE_NS).as_millis(), 61000)
assert_equal(start.plus(MINUTE_NS).since(start), MINUTE_NS)
```

## One step

`step(state, input, now)` is pure: it reads the state, what the shell saw (`Input`) and the time, and returns the new
state with the actions the shell is to run, in order. The first waiting request of a live pool is answered with its
records saved and then a launch. `launchable` asks the same question without staging anything.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_scaler import State, launchable, step
from js_scaler.fixtures import at, demand, draw, input, pool, request, settings

var seen = input(pool(settings("gpu")))
seen.waiting.append(request("r1"))
seen.entropy.append(draw(1))
assert_true(launchable(State(), seen, at(0), demand()))
var done = step(State(), seen, at(0))
assert_equal(len(done.actions), 2)
assert_equal(done.actions[0].kind(), "Save")
assert_equal(done.actions[1].kind(), "Acquire")
```

## A rig for tests

`Rig` (in `js_scaler.testing`) holds a state and an input and runs `step` on a time it names, filling the input's
random draws and clearing the answers the step has read, as the shell does between steps.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_scaler import Phase
from js_scaler.fixtures import at, request, settings
from js_scaler.testing import Rig, kind_text

var rig = Rig(settings("gpu"))
rig.input.waiting.append(request("r1"))
assert_equal(kind_text(rig.tick(at(0))), "Save,Acquire")
assert_equal(rig.phase(0), Phase.Launching)
```

## The failure brake

`backoff` is how long a pool waits after a number of failed launches in a row: the pool's `boot_fail_cooldown`, doubled
for each failure after the first and held at `boot_fail_cooldown_max`.

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_scaler import backoff
from js_scaler.fixtures import settings

var limits = settings("gpu")
assert_true(backoff(limits, 2) >= backoff(limits, 1))
assert_true(backoff(limits, 40) >= backoff(limits, 1))
```

## A scaler against the fake cloud

`Sim` (in `js_scaler.testing_cloud`) runs the step against the elastic fake (`js_elastic_fake`) on a manual clock: each
tick reads the cloud's list, builds the input (a machine the cloud says is active has said hello), runs the step and
runs its actions in order against the cloud, then moves the clock a minute. `tick_crash` stops a tick at a chosen point
and `restart` rebuilds the scaler from the records the last `Save` wrote. Nothing reads a real clock or waits. A pool
with one request waiting launches a machine, and a few ticks later the record is `Registered`.

<!-- mojo-hidden from std.testing import assert_equal -->
```mojo
from js_elastic_fake import Billing
from js_scaler import Phase
from js_scaler.fixtures import settings
from js_scaler.testing_cloud import Sim, phase_text

var sim = Sim(settings("gpu"), Billing.Lambda)
sim.waiting = 1
sim.run(6)
assert_equal(sim.phase_text(), phase_text(Phase.Registered))
assert_equal(sim.fake.launched(), 1)
assert_equal(sim.acquires(), 1)
```

## Modules

`ordered`, `millis`, `settings`, `record`, `records`, `records_json` (the records and their file, byte for byte as the
Rust crate writes them), `caps`, `budget`, `budget_check`, `block`, `verify`, `hello`, `input`, `state`, and the step:
`step`, `passes`, `hosts`, `reconcile`, `launch`, `pick`, `cover`, `go`, `finish`, `brake`. The helper modules of the
tests, which a test file cannot export from itself, are `fixtures`, `testing`, `testing_failover`, `testing_lifetime`,
`testing_providers`, `testing_cloud` (the `Sim` above), `testing_brake` and `testing_spend`. The package depends on
`js_elastic_fake` for `testing_cloud` alone; nothing of the step reads it.
