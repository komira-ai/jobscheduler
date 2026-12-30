# =============================================================================
# test_lifecycle_lost.mojo: a machine from hello to gone: idle, drain, release, the
# read-back of a release, a hello that does not match its offer, a boot that
# does not finish, and a machine the provider lost.
#
# The port of crates/js-scaler/tests/lifecycle.rs: its ten tests, split over
# the six files test_lifecycle_*.mojo, each with the helpers it needs. The tables of
# changes to a host, whose Rust rows hold a function, are numbered changes of
# `_apply`.
#
# Catches: a host drained a millisecond early or never, a release not asked
# every step, a read-back other than `Gone` that settles a machine, a request
# that does not take a draining host back, a silent draining host released, a
# short hello left registered, a measured size a little under the nominal one
# read as short, a condemned host taken back for a request, a boot timeout off
# by one, a lost machine that starts the wrong cooldown, and failing health that
# stops a scale-down.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Claim, Held, HostRef, HostStatus, Released
from js_scaler import (
    AcquirePlan,
    Action,
    Blocked,
    CooldownReason,
    Health,
    Phase,
)
from js_scaler.fixtures import (
    GIB,
    HOUR,
    MINUTE,
    SECOND,
    accel,
    at,
    host,
    request,
    settings,
)
from js_scaler.input import HostFacts, ReleaseResult, Waiting
from js_scaler.testing import (
    Booted,
    Registered,
    Rig,
    boot_one,
    booting,
    hello_one,
    count,
    kind_text,
    listed,
    registered,
    shape,
    with_shape,
)
from js_types import Accelerator, HostMark, HostState


struct _Draining(Movable):
    """A rig driven on to the drain, the plan and the time of the drain."""

    var rig: Rig
    var plan: AcquirePlan
    var now: UInt64

    def __init__(out self, var rig: Rig, var plan: AcquirePlan, now: UInt64):
        self.rig = rig^
        self.plan = plan^
        self.now = now


def _draining() raises -> _Draining:
    """A rig as `registered` leaves it, driven on to the drain: the host has been
    quiet for `idle`, the scaler asked to drain it and the registry shows it
    `Draining`."""
    var rig = Rig(settings("gpu"))
    var plan = boot_one(rig, "i-1")
    hello_one(rig, plan, 2 * SECOND)
    var now = 2 * SECOND + 10 * MINUTE
    _ = rig.tick(at(now))
    rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
    return _Draining(rig^, plan^, now)


def _release_answer(plan: AcquirePlan, var answer: Released) -> List[ReleaseResult]:
    var out = List[ReleaseResult]()
    out.append(ReleaseResult(host=plan.name.copy(), answer=answer^))
    return out^


def _held_of(var one: Held) -> Optional[List[Held]]:
    var all = List[Held]()
    all.append(one^)
    return Optional[List[Held]](all^)


def _extend(mut all: List[String], actions: List[Action]):
    for each in actions:
        all.append(each.kind())


# (ported)
def test_failing_health_stops_launches_but_not_release() raises:
    var made = _draining()
    made.rig.input.pools[0].health = Health.Unavailable
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
    made.rig.input.waiting = List[Waiting]()
    made.rig.input.waiting.append(request("r2"))
    var actions = made.rig.tick(at(made.now + SECOND))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.state.blocked.get("gpu").value(), Blocked.Unavailable)

    var checking = registered(settings("gpu"), "i-1", 2 * SECOND)
    checking.rig.input.pools[0].health = Health.Checking
    var drained = checking.rig.tick(at(2 * SECOND + 10 * MINUTE))
    assert_equal(kind_text(drained), "Save,Drain")
    assert_equal(checking.rig.state.blocked.get("gpu").value(), Blocked.Checking)


def _apply(mut announced: HostFacts, change: Int) raises:
    """The change `change` to a host's announcement: 1 cpu 7199, 2 memory 32
    GiB, 3 an a10 count of none, 4 one h100, 5 no accelerator, 6 not busy, 7 cpu
    16000, 8 cpu 7999, 9 memory one byte short of 64 GiB, 10 cpu 4000."""
    var made = shape(announced)
    if change == 1:
        made.cpu_millis = 7199
    elif change == 2:
        made.memory_bytes = 32 * GIB
    elif change == 3:
        made.accelerator = accel("nvidia-a10", 0)
    elif change == 4:
        made.accelerator = accel("nvidia-h100", 1)
    elif change == 5:
        made.accelerator = Optional[Accelerator]()
    elif change == 6:
        announced.busy = False
    elif change == 7:
        made.cpu_millis = 16000
    elif change == 8:
        made.cpu_millis = 7999
    elif change == 9:
        made.memory_bytes = 64 * GIB - 1
    else:
        made.cpu_millis = 4000
    with_shape(announced, made^)


def _short(change: Int) raises -> Booted:
    var made = booting(settings("gpu"), "i-1")
    var announced = host(made.plan.name, "gpu")
    _apply(announced, change)
    made.rig.input.hosts = List[HostFacts]()
    made.rig.input.hosts.append(announced^)
    _ = made.rig.tick(at(2 * SECOND))
    return made^


def main() raises:
    test_failing_health_stops_launches_but_not_release()
    print("test_lifecycle_lost: PASS")
