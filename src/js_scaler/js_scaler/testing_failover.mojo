# =============================================================================
# testing_failover.mojo: the helpers the failover tests share.
#
# The port of the helpers of crates/js-scaler/tests/failover.rs (`refusal`,
# `capacity`, `zoned`, `step`, `label`, `labels`, `only`, `calm`, `kept`,
# `capacity_of`, `rig_with`). A test file cannot export a function, so they
# live in a public module of the package; nothing of the library reads it.
#
# Differences from Rust: `step` is `step_with`, since `step` is the scaler's.
#
# The public API takes and returns owned values only; no pointers.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_elastic import Acquired, Offer, Reason, Refusal, RefusalCode
from js_sched.failover import Refused
from js_types import RequestId

from .fixtures import offer, request
from .millis import Millis
from .record import Phase
from .settings import Settings, unnamed_provider
from .state import AcquirePlan
from .testing import Rig, acquires, answered
from .input import AcquireResult, Waiting


def refusal(code: RefusalCode) -> Acquired:
    """A refusal with `code`."""
    return Acquired.Refused(Refusal(code=code, reason=Reason.DryRun()))


def capacity(plan: AcquirePlan) -> AcquireResult:
    """The provider's answer to `plan`: no room."""
    return answered(plan, refusal(RefusalCode.Capacity))


def zoned(id: String, zone: String, price: UInt64) raises -> Offer:
    """The offer `id` in `zone` at `price` cents an hour."""
    var made = offer(id, price)
    made.zone = Optional[String](zone)
    return made^


def step_with(
    mut rig: Rig, now: Millis, var answers: List[AcquireResult]
) -> List[AcquirePlan]:
    """One step at `now` that reads `answers` first. Returns the acquires it
    makes."""
    rig.input.acquired = answers^
    return acquires(rig.tick(now))


def label(plan: AcquirePlan) -> String:
    """The offer and zone `plan` asks for, as `id/zone`."""
    var zone = String("-")
    if plan.offer.zone:
        zone = plan.offer.zone.value()
    return plan.offer.id + "/" + zone


def labels(plans: List[AcquirePlan]) -> List[String]:
    """The labels of `plans`, in order."""
    var out = List[String]()
    for plan in plans:
        out.append(label(plan))
    return out^


def show(texts: List[String]) -> String:
    """`texts` as one line, for a failure message."""
    return "[" + String(", ").join(texts) + "]"


def only(plans: List[AcquirePlan]) raises -> AcquirePlan:
    """The one acquire among `plans`."""
    assert_equal(len(plans), 1, show(labels(plans)))
    return plans[0].copy()


def calm(rig: Rig) raises:
    """Asserts that the pool shows no block, holds no cooldown and has counted
    no failure."""
    assert_equal(len(rig.state.blocked), 0)
    assert_equal(len(rig.state.records.cooldowns), 0)
    assert_equal(len(rig.state.records.brake), 0)


def kept(rig: Rig, id: String) -> List[Phase]:
    """The phases of the records launched for the offer `id`."""
    var out = List[Phase]()
    for record in rig.state.records.instances:
        if record.offer.id == id:
            out.append(record.phase)
    return out^


def capacity_of(id: String, zone: String) raises -> Refused:
    """The refusal for capacity that `id` in `zone` is logged as."""
    return Refused(
        unnamed_provider(),
        id,
        Optional[String](zone),
        RefusalCode.Capacity,
        None,
        Optional[RequestId](RequestId.new("r1")),
    )


def rig_with(var limits: Settings, var offers: List[Offer]) raises -> Rig:
    """A rig whose pool lists `offers`, with the request `r1` waiting."""
    var rig = Rig(limits^)
    rig.input.pools[0].offers = offers^
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    return rig^


def answers(var one: AcquireResult) -> List[AcquireResult]:
    """`one` as a list of answers."""
    var out = List[AcquireResult]()
    out.append(one^)
    return out^


def no_answers() -> List[AcquireResult]:
    """No answer."""
    return List[AcquireResult]()


def offers(var a: Offer, var b: Offer) -> List[Offer]:
    """Two offers as a list."""
    var out = List[Offer]()
    out.append(a^)
    out.append(b^)
    return out^


def one_offer(var a: Offer) -> List[Offer]:
    """One offer as a list."""
    var out = List[Offer]()
    out.append(a^)
    return out^
