# =============================================================================
# testing_brake.mojo: the helpers of the brake tests that run on the elastic
# fake (`Sim`).
#
# The port of the helper functions of crates/js-scaler/tests/brake.rs (`pool`,
# `refused`, `learn`, `acquire_times`, `brake`, `remaining`). A test file cannot
# export a function, so they live here, in a public module of the package;
# nothing of the library reads it.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================

from js_elastic import RefusalCode
from js_elastic_fake import Billing, Call, Step

from .fixtures import settings
from .millis import Millis
from .records import Brake
from .settings import Settings
from .testing_cloud import Sim, minutes, pool_name


def brake_pool(trip: UInt32, ceiling: UInt64) -> Settings:
    """A pool that trips after `trip` failures in a row and whose cooldown
    stops growing at `ceiling` nanoseconds."""
    var made = settings(pool_name())
    made.idle = minutes(5)
    made.boot_fail_trip_after = trip
    made.boot_fail_cooldown_max = ceiling
    return made^


def refused(var pool: Settings, code: RefusalCode) raises -> Sim:
    """A sim whose cloud refuses every acquire with `code`, with one request
    waiting."""
    var sim = Sim(pool^, Billing.Lambda)
    sim.fake.script_forever(Call.Acquire, Step.Refuse(code))
    sim.waiting = 1
    return sim^


def learn(mut sim: Sim, n: Int) raises:
    """Ticks until the cloud has been sent `n` acquires, then once more so the
    step that reads the answer has run."""
    for _ in range(2000):
        if sim.acquires() >= n:
            break
        _ = sim.tick()
    if sim.acquires() != n:
        raise Error("the cloud was sent " + String(sim.acquires()) + " acquires, not " + String(n))
    _ = sim.tick()


def acquire_times(mut sim: Sim, ticks: Int) raises -> List[UInt64]:
    """The instants, in milliseconds, at which acquires were sent during the
    next `ticks` ticks."""
    var times = List[UInt64]()
    var seen = sim.acquires()
    for _ in range(ticks):
        var now = sim.now().as_millis()
        _ = sim.tick()
        if sim.acquires() > seen:
            times.append(now)
            seen = sim.acquires()
    return times^


def brake_of(sim: Sim) -> Optional[Brake]:
    """The pool's brake record."""
    return sim.rig.state.records.brake.get(pool_name())


def failures_of(sim: Sim) -> UInt32:
    """The failures the pool's brake counts; the pool must have a brake."""
    return brake_of(sim).value().failures


def remaining(sim: Sim) -> UInt64:
    """How long the cooldown still has to run, in milliseconds."""
    var until = sim.rig.state.records.cooldowns.get(pool_name()).value().until
    var now = sim.now().as_millis()
    var end = until.as_millis()
    return end - now if end > now else UInt64(0)


def reset_now(mut sim: Sim) raises:
    """Ticks once with the operator's reset of the pool in the input."""
    sim.rig.input.brake_resets = List[String]()
    sim.rig.input.brake_resets.append(pool_name())
    _ = sim.tick()
    sim.rig.input.brake_resets.clear()
