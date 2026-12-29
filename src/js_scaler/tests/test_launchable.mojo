# =============================================================================
# test_launchable.mojo: the answer the scaler gives the registry for a request
# that finds no host: could a machine be launched for it.
#
# The port of crates/js-scaler/tests/launchable.rs: all three tests. The Rust
# table of changes to a host is numbered changes here.
#
# Catches: a plan, unavailable or unpriced pool answered yes, a cooling pool
# answered no, a full pool answered yes for a busy, held, silent or releasing
# host, an idle host that frees no slot, and a day cap that frees.
# =============================================================================

from std.testing import assert_false, assert_true

from js_elastic import Offer
from js_scaler import (
    Cooldown,
    CooldownReason,
    Health,
    LaunchMode,
    Phase,
    Record,
    Settings,
    launchable,
)
from js_scaler.fixtures import HOUR, at, demand, host, offer, pool, record, settings
from js_scaler.input import HostFacts
from js_scaler.testing import Rig
from js_types import HostMark, HostState


def _can(rig: Rig) raises -> Bool:
    return launchable(rig.state, rig.input, at(0), demand())


# (ported)
def test_a_request_is_launchable_when_a_live_available_pool_has_a_fitting_offer() raises:
    assert_true(_can(Rig(settings("gpu"))))

    var plan_only = settings("gpu")
    plan_only.launch = LaunchMode.Plan
    assert_false(_can(Rig(plan_only^)))

    for which in range(2):
        var rig = Rig(settings("gpu"))
        rig.input.pools[0].health = Health.Checking if which == 0 else Health.Unavailable
        assert_false(_can(rig))

    var other_os = Rig(settings("gpu"))
    var macos = offer("m", 60)
    macos.os = String("macos")
    other_os.input.pools[0].offers = List[Offer]()
    other_os.input.pools[0].offers.append(macos^)
    assert_false(_can(other_os))

    var unpriced = Rig(settings("gpu"))
    var free = offer("free", 0)
    free.price_cents_per_hour = Optional[UInt64]()
    unpriced.input.pools[0].offers = List[Offer]()
    unpriced.input.pools[0].offers.append(free^)
    assert_false(_can(unpriced))

    var cooling = Rig(settings("gpu"))
    cooling.state.records.cooldowns.insert(
        String("gpu"), Cooldown(until=at(HOUR), reason=CooldownReason.BootFailed)
    )
    assert_true(_can(cooling))


# (ported)
def test_any_pool_may_answer_yes() raises:
    var first = settings("first")
    first.launch = LaunchMode.Plan
    var rig = Rig(first^)
    rig.input.pools.append(pool(settings("second")))
    assert_true(_can(rig))


def _make(var full: Settings, change: Int, phase: Phase, name: String) raises -> Rig:
    """A rig whose one machine of `phase` is registered and whose host the
    registry shows changed by `change`: 0 none, 1 marked draining, 2 busy, 3
    marked held, 4 lost, 5 marked releasing."""
    var rig = Rig(full^)
    var machine = record(phase, 60, 0)
    machine.registered = True
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(machine^)
    var facts = host(name, "gpu")
    if change == 1:
        facts.mark = Optional[HostMark](HostMark.Draining)
    elif change == 2:
        facts.busy = True
    elif change == 3:
        facts.mark = Optional[HostMark](HostMark.Held)
    elif change == 4:
        facts.state = HostState.Lost
    elif change == 5:
        facts.mark = Optional[HostMark](HostMark.Releasing)
    rig.input.hosts = List[HostFacts]()
    rig.input.hosts.append(facts^)
    return rig^


# (ported)
def test_a_full_pool_is_launchable_only_if_an_idle_host_would_free_a_slot() raises:
    var full = settings("gpu")
    full.max_instances = 1
    var held = record(Phase.Registered, 60, 0)
    var named = held.name.copy()

    assert_true(_can(_make(full.copy(), 0, Phase.Registered, named)))
    assert_true(_can(_make(full.copy(), 1, Phase.Draining, named)))
    assert_false(_can(_make(full.copy(), 2, Phase.Registered, named)))
    assert_false(_can(_make(full.copy(), 3, Phase.Registered, named)))
    assert_false(_can(_make(full.copy(), 4, Phase.Registered, named)))
    assert_false(_can(_make(full.copy(), 5, Phase.Releasing, named)))

    var no_host = Rig(full^)
    no_host.state.records.instances = List[Record]()
    no_host.state.records.instances.append(held^)
    assert_false(_can(no_host))

    var capped = settings("gpu")
    capped.max_spend_per_hour = 120
    var hourly = Rig(capped^)
    var costly = record(Phase.Registered, 100, 0)
    costly.registered = True
    hourly.input.hosts = List[HostFacts]()
    hourly.input.hosts.append(host(costly.name, "gpu"))
    hourly.state.records.instances = List[Record]()
    hourly.state.records.instances.append(costly^)
    assert_true(_can(hourly))
    hourly.input.hosts[0].busy = True
    assert_false(_can(hourly))

    var per_day = settings("gpu")
    per_day.max_spend_per_day = 14
    var day = Rig(per_day^)
    assert_false(_can(day))


def main() raises:
    test_a_request_is_launchable_when_a_live_available_pool_has_a_fitting_offer()
    test_any_pool_may_answer_yes()
    test_a_full_pool_is_launchable_only_if_an_idle_host_would_free_a_slot()
    print("test_launchable: PASS")
