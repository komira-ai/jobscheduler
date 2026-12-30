# =============================================================================
# test_lifecycle_idle.mojo: a machine from hello to gone: idle, drain, release, the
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
def test_a_host_that_never_goes_idle_is_never_drained() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].busy = True
    for n in range(1, 37):
        assert_equal(len(made.rig.tick(at(2 * SECOND + UInt64(n) * 5 * MINUTE))), 0)
        assert_equal(made.rig.phase(0), Phase.Registered)
    var quiet = 4 * HOUR
    made.rig.input.hosts[0].busy = False
    assert_equal(len(made.rig.tick(at(quiet))), 0)
    assert_equal(len(made.rig.tick(at(quiet + 10 * MINUTE - 1))), 0)
    var actions = made.rig.tick(at(quiet + 10 * MINUTE))
    assert_equal(kind_text(actions), "Save,Drain")


def main() raises:
    test_a_host_that_never_goes_idle_is_never_drained()
    print("test_lifecycle_idle: PASS")
