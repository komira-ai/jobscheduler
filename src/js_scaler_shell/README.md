# js_scaler_shell

The shell around the scaler's pure step, in Mojo (`docs/design/mojo-jobscheduler.md`, step J30): the port of the scaler half
of the Rust crate `js-lease-server` (`src/scaler`, `checks.rs`, `pool.rs`, `kinds.rs`, `platform.rs`, `alerts.rs`,
`catalogs.rs`). It holds the tick over the effects of a world: the records saved before the first call, the calls a step
decided, the answers read back at the next tick. It builds on `js_scaler` (the step), `js_elastic` (the providers),
`js_network` (the network modes), `js_registry`, `js_jobs`, `js_state` and the three provider packages.

- **Files and pure pieces**: `Journal` (the log lines of the shell, kept for a test to read), `replace` (a file replaced
  whole, mode 0600), `unremoved` (the hosts the registry refused to remove, byte for byte the Rust file; the text of the two refusals for a missing or non-list `hosts` is the port's own, where Rust returns serde's), `RecordsFile`
  and `ScalerKeeper` (the two files, or two keys of the state store, that keep the records and the unremoved hosts),
  `alerts` (the alert texts), `offer_of` and `host_facts` (a host as the scaler's facts), the queued jobs as demand and
  reservations (`jobs`), `InFlight`, `Gate`.
- **The effects** `Effects`: the trait the tick calls, with the defaults the Rust trait has; `FakeEffects` and `Rig`
  (`testing`) are its double.
- **The scaler** `Scaler[E, S, C]`: `tick`, `state`, the duties of each tick (save the records, write the unremoved
  hosts, mark the ending hosts, flush the alerts), `poll_notices` for a provider's reclaim notices, and the pass-two
  answers.
- **The catalogs** `Catalogs[P]`: each provider's cached catalog and the offer cool-downs; `refresh_due` is called once a
  tick, `view` and `offers_for_pass2` read the cache and never call a provider.
- **The providers** `Providers[P]`: a pool's providers read as one list; which provider holds which machine is kept, so a
  release or a read by id goes to it.
- **The launcher** `Launcher[P, N, R]`: one launch. The network mode makes its secret, the boot plan is rendered by a
  `PayloadRenderer` with that secret, and the payload goes to the provider the plan names; a launch that cannot be
  rendered is a shape refusal, a secret that cannot be made is a deferral of 30 s, an architecture with no pinned agent is
  refused, and each answer is handed to the catalogs.
- **The checks** `Checker[P, N, C]`, `Health`, `Schedule`: a pass asks the provider for its live catalog and its own
  checks and asks the network mode whether it can issue a launch's secret; a healthy pool is checked every 60 s, a failing
  one after 10 s and twice as long each time up to 5 min. `catalog_notes` says what is wrong with a catalog.
- **The pool** `Pool[P, N, R]`: what the status routes show of an elastic pool: `choose` (the cheapest offer with
  capacity that serves a demand, or the dimension that fails) and the masked plan of the next launch.
- **The kinds** `Kinds[C]`: the provider kinds a pool may name (`ec2`, `gce`, `lambdalabs`) and the platform kinds, each
  built from the provider table; `AnyProvider` is the one provider type that stands for the three.
- **The alert sink** `alert_sink`: the webhook sink the file names, with the bearer token read from its owner-only file.

What differs from the Rust crate: there is no `dyn`, so a pool holds one provider type (`AnyProvider` in the server, a
stand-in in a test) and `Kinds` builds the three standard kinds by name; the log is a `Journal` with the lines a test
asserts; the boot payload and the masked plan are rendered through the seams `PayloadRenderer` and `PlanRenderer`, which
the bootstrap step implements; no thread is started (alert delivery and a provider's notices are driven by the caller:
`flush_alerts`, `poll_notices`); the tick is synchronous and the two halves of a check pass run one after the other.

Not ported: the effects over the registry and the job tables (`scaler/live.rs`: the agent service, steps J27 to J29), the
placer's `note_outcomes` (J29), `Pool::new`, `build_mode` and the file's elastic section (the step that gives `js_config`
that section), `DefaultPlatform` (J29), the tick loop and the metrics meter (J32), the rendering of the boot payload
(J31) and the hello rate limiter (J27).

The examples below are built and run as tests with the package.

## A pool that keeps failing its checks

A pool is still being checked until a pass is recorded. A pass whose catalog is empty makes it unavailable, with the
reason; the next pass is due 10 s later, then 20 s, and a pass that holds starts the schedule over:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_scaler_shell.checks import (
    HEALTHY_EVERY_NS,
    RETRY_FIRST_NS,
    AgentPins,
    Health,
    Pass,
    Provided,
    Schedule,
    State,
    catalog_notes,
)
from js_scaler_shell.kinds import Floor
from js_elastic import CheckResult, Offer
from js_types import Model, Timestamp

var health = Health()
assert_true(health.state() == State.Checking)
var none = Floor(gpus=0, gpu_class=Optional[Model]())
var provided = Provided(
    credentials=Optional[String](),
    notes=catalog_notes(List[Offer](), none, Optional[AgentPins]()),
    offers=List[Offer](),
    checks=List[CheckResult](),
)
health.record(Pass(provider=provided^, network=Optional[String]()), Timestamp.from_millis(1_000))
assert_true(health.state() == State.Unavailable)
assert_equal(health.reasons()[0], "catalog: no offers")

var schedule = Schedule.first(Timestamp.from_millis(1_000))
schedule.after(Timestamp.from_millis(1_000), False)
assert_equal(schedule.due.millis(), 1_000 + RETRY_FIRST_NS // 1_000_000)
schedule.after(Timestamp.from_millis(1_000), True)
assert_equal(schedule.due.millis(), 1_000 + HEALTHY_EVERY_NS // 1_000_000)
```

## The cheapest offer that serves a demand

Of the offers with capacity that serve the demand the cheapest is chosen; when none does, the answer is the dimension
that fails:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from js_elastic import Offer
from js_scaler.fixtures import demand, offer
from js_scaler_shell.pool import choose

var offers = List[Offer]()
offers.append(offer("dear", 300))
offers.append(offer("cheap", 100))
var chosen = choose(offers, demand())
assert_equal(chosen.offer.value().id, "cheap")

var arm = offer("arm", 10)
arm.arch = "arm64"
var other = List[Offer]()
other.append(arm^)
assert_equal(choose(other, demand()).missing, "arch")
assert_equal(choose(List[Offer](), demand()).missing, "catalog")
```

## The kinds a pool may name

The standard registry holds the three provider kinds in order and the `default` platform; a kind it does not hold is
refused on the field `kind`:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from clock import ManualClock

from js_scaler_shell.kinds import Kinds

var kinds = Kinds[ManualClock].standard()
var names = kinds.names()
assert_equal(len(names), 3)
assert_equal(names[0], "ec2")
assert_equal(names[1], "gce")
assert_equal(names[2], "lambdalabs")
assert_true(kinds.has("gce"))
assert_true(kinds.platform("default").value().has_hosts())
```

## A tick that launches a machine for a queued job

A `Scaler` is made over its effects, a clock, a source of session names, the scheduler's id, the exec mode, the
settings and the records it starts from. With one queued job and no host, one tick asks the provider for one machine; the
next ticks, with the launch still on its way, ask for nothing more, and the records hold the machine as booting:

<!-- mojo-hidden from std.testing import assert_equal, assert_true -->
```mojo
from std.memory import ArcPointer

from clock import ManualClock
from js_elastic import SchedulerId
from js_registry import SequentialSessions
from js_scaler import Phase, Records
from js_scaler_shell.journal import Journal
from js_scaler_shell.memory import Reader
from js_scaler_shell.scaler import Scaler
from js_scaler_shell.testing import START, FakeEffects, World, job, live, secs
from js_types import ExecMode

var world = ArcPointer[World](World())
var clock = ManualClock(START * 1_000_000)
var scaler = Scaler[FakeEffects, SequentialSessions, ManualClock](
    FakeEffects(world),
    clock.copy(),
    SequentialSessions(),
    SchedulerId.new("sched"),
    ExecMode.Container,
    live(),
    Records(),
    Journal.recording(),
)
world[].reader = Optional[Reader](scaler.reader())
world[].queued = [job("j1")]
scaler.tick()
var launches = 0
for ref entry in world[].log:
    if entry.startswith("acquire:"):
        launches += 1
assert_equal(launches, 1)

for _ in range(3):
    clock.advance_ns(secs(5))
    scaler.tick()
var again = 0
for ref entry in world[].log:
    if entry.startswith("acquire:"):
        again += 1
assert_equal(again, 1)
var state = scaler.state()
assert_equal(len(state.records.instances), 1)
assert_true(state.records.instances[0].phase == Phase.Booting)
```
