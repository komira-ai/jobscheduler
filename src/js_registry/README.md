# js_registry

The registry of hosts that register themselves, in Mojo (`docs/design/mojo-jobscheduler.md`, section 2.3): the port of
the Rust crate `js-registry`, in several steps. So far it holds, one module for each Rust file or part of one:

- sessions and credentials: `session` (`SessionSource`, `OsSessions`, `SequentialSessions`, `SessionDigest`) and
  `credential` (`Credential`, `Binding`), with `refusal` (`Refusal`, `ShapeFault`: what a hello or heartbeat is refused
  with, each with its wire code and fixed text);
- the pool settings: `config` (`PoolConfig`, `ConfigError`) and `config_shape` (what a host is placed by of its claim);
- a host's load: `load` (`node_load`, `LoadSeconds`, `LoadKept`) and the whole-host prepare table `whole`;
- the placer the registry tells of its hosts (`placer`: `Placer`, `NullPlacer`), the per-host `record` and the listing
  `host_view` (`HostView`);
- the registry itself, `registry` (`Registry`, whose methods `hello`, `judge_hello`, `take_hello`, `heartbeat`,
  `check_heartbeat`, `hosts` and `bindings` take the locks and tell the placer), with the logic of an admission in
  `admit` (`Admission`, `Taken`, and the free functions `judge` and `apply_hello` over the tables), the logic of a
  heartbeat in `beat` (`HeartbeatCheck`, `Beaten`, and the free functions that parse, admit and apply a beat), the
  tables in `state`, and the listing of `hosts` in `view`;
- the rest of the registry: adoption of a session another server wrote (`adopt`: `NodeSession`, `Adopted`), the
  cordons (`cordon`: `OwnHost`, `Cordoned`, `Uncordoned`, `NotHeld`), the marks that drain or release a host (`marks`:
  `Busy`), the taints (`taint`), the node rows (`rows`: the times, the cap and the shape of a pool) and the `static`
  provider (`capacity`: `StaticCapacity`, a `js_elastic.CapacityProvider` over the registry's host table).

A registry here is generic over its placer, its session source and
its clock (komira's `clock.Clock`, read as nanoseconds taken for the time in milliseconds since the epoch); there is no
`dyn`. `js_registry.testing` is test support: a fixture on a `ManualClock` with a placer that records its calls.

Not in this package: the shipped placer (`js_sched_placer`) is step J13, so the Rust tests that ask it where a request
is placed (`placed_on`, `js_sched_placer::map`) are ported there. `tests/test_architecture.mojo` scans the package's own
sources for the first-free picker and the deadline give-up the registry no longer holds.

A Rust `Duration` is `UInt64` nanoseconds, a Rust `Option` is an `Optional`, and a `BTreeMap` is `OrderedMap`. The
public API takes and returns owned values only; no pointers. `Registry` is a handle: a copy of it is the same registry.

The examples below are built and run as tests with the package.

## A host says hello, then beats

An admitted hello answers a welcome with the host's epoch and the secret its heartbeats carry; a heartbeat with the
wrong epoch is refused and changes nothing.

<!-- mojo-hidden from std.testing import assert_true, assert_false, assert_equal -->
```mojo
from js_registry import Refusal
from js_registry.testing import cred, fixture, heartbeat, hello
from js_types import HostState

var fx = fixture(2)
var welcome = fx.hello(hello("host-1"), cred("token"))
assert_equal(welcome.epoch, UInt64(1))
assert_equal(welcome.pool, "builders")

var reply = fx.registry.heartbeat(fx.heartbeat("host-1", welcome.epoch), cred("token"))
assert_false(reply.taint_ack)
assert_true(fx.registry.hosts()[0].state == HostState.Live)

var stale = fx.refused_beat(heartbeat("host-1", 7), cred("token"))
assert_true(stale == Refusal.StaleEpoch())
```

## A host that is silent past its grace is lost, and may say hello again

Silence for the grace period and a millisecond more loses the host; its next hello gets the next epoch.

<!-- mojo-hidden from std.testing import assert_true, assert_equal -->
```mojo
from js_registry.testing import fixture
from js_types import HostState

var fx = fixture(1)
var first = fx.join("host-1", "token")
fx.pass_grace()
assert_true(fx.registry.hosts()[0].state == HostState.Lost)
assert_equal(fx.join("host-1", "token"), first + 1)
assert_true(fx.registry.hosts()[0].state == HostState.Live)
```

## A cordon keeps new jobs off a host, and lapses by itself

`cordon` places or extends a cordon for a time and says whether it placed one; `own_host` reads the registry's own row
of the host; `uncordon` lifts it; a host the registry does not hold is `NotHeld`.

<!-- mojo-hidden from std.testing import assert_true, assert_false, assert_equal -->
```mojo
from js_registry import NotHeld
from js_registry.testing import fixture, host
from js_types import CordonHolder
from js_types.cordon import Asker

var fx = fixture(2)
_ = fx.join("host-1", "token")
var placed = fx.registry.cordon(host("host-1"), UInt64(60) * 1_000_000_000, Asker.Unnamed())
assert_true(placed.placed)
assert_true(Bool(fx.registry.own_host(host("host-1")).value().cordon_until))
assert_true(fx.registry.uncordon(host("host-1"), Optional[CordonHolder]()).lifted)
assert_false(Bool(fx.registry.own_host(host("host-1")).value().cordon_until))
var refused = False
try:
    _ = fx.registry.cordon(host("nobody"), UInt64(1_000_000_000), Asker.Unnamed())
except e:
    refused = e == NotHeld()
assert_true(refused)
```

## A quiet host is drained, released and removed

Each step is a call that answers `Busy` when the host's state does not fit: a host with a run listed is not drained,
and one not marked releasing is not removed.

<!-- mojo-hidden from std.testing import assert_true, assert_false, assert_equal -->
```mojo
from js_registry import Busy
from js_registry.testing import busy_is, fixture, host, try_drain, try_release, try_remove

var fx = fixture(2)
_ = fx.join("host-1", "token")
assert_true(busy_is(try_remove(fx, "host-1"), Busy.NotReleasing))
assert_false(Bool(try_drain(fx, "host-1")))
assert_false(Bool(try_release(fx, "host-1")))
assert_false(Bool(try_remove(fx, "host-1")))
assert_equal(len(fx.registry.hosts()), 0)
```

## A taint is set once, and a stored one is taken over it

`taint_host` sets the first taint of a host and keeps it against later ones; `take_stored_taint` takes the one another
server stored; `clear_taint` ends it.

<!-- mojo-hidden from std.testing import assert_true, assert_false, assert_equal -->
```mojo
from js_registry.testing import fixture, host, taint_of
from js_wire import Taint

var fx = fixture(2)
_ = fx.join("host-1", "token")
assert_true(fx.registry.taint_host(host("host-1"), taint_of("residue")))
assert_false(fx.registry.taint_host(host("host-1"), taint_of("other")))
assert_true(fx.registry.take_stored_taint(host("host-1"), Optional[Taint]()))
assert_false(Bool(fx.registry.clear_taint(host("host-1"))))
assert_true(fx.registry.taint_after_prepare(host("host-1")))
assert_equal(fx.registry.clear_taint(host("host-1")).value().reason, "host-unsafe")
```

## The static provider reads the host table

`StaticCapacity` never launches: it supplies the hosts that registered themselves and lists them as machines.

<!-- mojo-hidden from std.testing import assert_true, assert_false, assert_equal -->
```mojo
from js_elastic import HostRef, Observed
from js_registry.testing import fixture
from js_registry.testing_capacity import provider

var fx = fixture(2)
_ = fx.join("host-1", "token")
var static_hosts = provider(fx)
assert_false(static_hosts.can_launch())
assert_equal(static_hosts.capacity().supplied, UInt32(1))
assert_equal(len(static_hosts.list()), 1)
assert_true(static_hosts.observe(HostRef("nobody")) == Observed.Absent())
```

## A session another server wrote is adopted, and a pool is read for its times

`adopt` installs a session from a node row; `pool_cap` and `pool_grace` read a pool's settings, and `forget_host`
forgets a lost host now.

<!-- mojo-hidden from std.testing import assert_true, assert_false, assert_equal -->
```mojo
from js_registry import Adopted, Binding, NodeSession, session_digest
from js_registry.testing import fixture, host, map
from js_types import Shape
from js_wire import Phase

var fx = fixture(2)
var session = NodeSession(
    epoch=3,
    session=Optional[List[UInt8]](session_digest("secret")),
    pool="builders",
    claim=Optional[Shape](),
    labels=map(List[Tuple[String, String]]()),
    phase=Phase.Serving,
    agent_process=Optional[String](),
    agent_version=Optional[String](),
    swap_bytes=Optional[UInt64](),
    agent_start_secs=Optional[UInt64](),
    silent_for=0,
    binding=Optional[Binding](),
)
assert_true(fx.registry.adopt(host("host-1"), session^) == Adopted.Installed)
assert_equal(fx.registry.pool_cap("builders").value(), 2)
assert_false(Bool(fx.registry.pool_cap("elsewhere")))
assert_false(fx.registry.forget_host(host("host-1")))
fx.pass_grace()
assert_true(fx.registry.forget_host(host("host-1")))
```
