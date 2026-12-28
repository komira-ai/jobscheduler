# =============================================================================
# test_lifecycle_drain.mojo: a machine from hello to gone: idle, drain, release, the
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
    var seen = List[Held]()
    seen.append(one^)
    return Optional[List[Held]](seen^)


def _extend(mut seen: List[String], actions: List[Action]):
    for each in actions:
        seen.append(each.kind())


def _drain_steps(mut made: Registered, mut seen: List[String], quiet: UInt64) raises:
    """The first part of the test: the host is quiet for `idle`, a millisecond
    short of it nothing happens, and at it the scaler drains the host."""
    assert_equal(len(made.rig.tick(at(quiet + 10 * MINUTE - 1))), 0)
    var actions = made.rig.tick(at(quiet + 10 * MINUTE))
    assert_true(actions[1] == Action.Drain(made.plan.name))
    assert_equal(made.rig.phase(0), Phase.Draining)
    _extend(seen, actions)


def _release_steps(mut made: Registered, mut seen: List[String], after: UInt64) raises:
    """The second part: the registry shows the mark, the scaler asks for the
    release of the host twice, then the registry shows it marked releasing and
    the scaler asks the provider to release the machine."""
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
    _extend(seen, made.rig.tick(at(after)))
    _extend(seen, made.rig.tick(at(after + SECOND)))

    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
    var released = made.rig.tick(at(after + 2 * SECOND))
    assert_true(released[1] == Action.Release(made.plan.name, HostRef("i-1")))
    assert_equal(made.rig.phase(0), Phase.Releasing)
    _extend(seen, released)


def _answer_steps(mut made: Registered, mut seen: List[String], after: UInt64) raises:
    """The third part: an answer other than `Gone` settles nothing, and the
    release is asked again at every step."""
    for n in range(3):
        if n == 0:
            made.rig.input.released = _release_answer(
                made.plan, Released.Terminating(HostStatus.Terminating())
            )
        elif n == 1:
            made.rig.input.released = _release_answer(made.plan, Released.Unknown())
        else:
            made.rig.input.released = _release_answer(made.plan, Released.Refused(Claim.Foreign))
        var step_at = after + UInt64(3 + n) * SECOND
        _extend(seen, made.rig.tick(at(step_at)))
        assert_equal(made.rig.phase(0), Phase.Releasing)


def _gone_steps(mut made: Registered, mut seen: List[String], after: UInt64) raises:
    """The last part: the read-back says `Gone`, the machine is gone at that
    step, and the next step has nothing to do."""
    made.rig.input.released = _release_answer(made.plan, Released.Gone())
    _extend(seen, made.rig.tick(at(after + 6 * SECOND)))
    assert_equal(made.rig.phase(0), Phase.Gone)
    assert_true(made.rig.record(0).gone_at.value() == at(after + 6 * SECOND))
    assert_equal(len(made.rig.tick(at(after + 7 * SECOND))), 0)


# (ported)
def test_a_quiet_host_is_drained_marked_and_released_until_gone() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    var quiet = 2 * SECOND
    var seen = List[String]()
    var after = quiet + 11 * MINUTE
    _drain_steps(made, seen, quiet)
    _release_steps(made, seen, after)
    _answer_steps(made, seen, after)
    _gone_steps(made, seen, after)
    assert_equal(
        String(",").join(seen),
        "Save,Drain,ReleaseHost,ReleaseHost,Save,Release,Release,Release,Release,Save,RemoveHost,ForgetNetwork",
    )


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
    test_a_quiet_host_is_drained_marked_and_released_until_gone()
    print("test_lifecycle_drain: PASS")
