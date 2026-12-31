# =============================================================================
# test_hosts.mojo: what the scaler does with a host by what the registry shows
# of it: one it does not hear from, one it no longer shows, one marked
# releasing, one still marked draining after the scaler took it back, one whose
# hello did not match its offer, and the boot clock.
#
# The port of crates/js-scaler/tests/hosts.rs: all twenty-two tests. The Rust
# tables of closures (a change to a rig, a kind of work) are numbered changes
# here, applied by a helper.
#
# Catches: a boot timed from the answer, a silent host released by the boot
# timeout, a short hello left registered, a forgotten machine never released, a
# host marked releasing kept, a silent age that is lost, a provider's
# not-found answer believed for a live host, an undrain that is not repeated, an
# incomplete view that releases, a count of missing steps that is not reset, a
# silent host released with its leases held, a static host released, a lost
# welcome that is not a failed boot, and a host that did heartbeat that is
# treated as one.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Held, HostStatus, Released
from js_scaler import (
    CooldownReason,
    Phase,
    Record,
    ReleaseResult,
    decode_records,
    encode_records,
)
from js_scaler.fixtures import DAY, HOUR, MINUTE, SECOND, at, host, record, request, reserved, settings
from js_scaler.input import HostFacts, Waiting
from js_scaler.testing import (
    Registered,
    Rig,
    accepted,
    acquires,
    boot_one,
    booting,
    count,
    kind_text,
    listed,
    only_saves,
    registered,
    shape,
    with_shape,
)
from js_types import HostMark, HostState


def _one(var each: HostFacts) -> List[HostFacts]:
    var out = List[HostFacts]()
    out.append(each^)
    return out^


def _waiting(*ids: String) raises -> List[Waiting]:
    var out = List[Waiting]()
    for id in ids:
        out.append(request(id))
    return out^


# (ported)
def test_a_boot_is_timed_from_the_launch_and_not_from_the_answer() raises:
    var rig = Rig(settings("gpu"))
    rig.input.waiting = _waiting("r1")
    var plan = acquires(rig.tick(at(0)))[0].copy()
    rig.input.waiting = List[Waiting]()
    rig.input.acquired.append(accepted(plan, "i-1"))
    var held = List[Held]()
    held.append(listed(plan, "i-1", HostStatus.Booting()))
    rig.input.pools[0].held = Optional[List[Held]](held^)
    _ = rig.tick(at(10 * MINUTE))
    assert_equal(rig.phase(0), Phase.Booting)
    assert_equal(len(rig.tick(at(15 * MINUTE - 1))), 0)
    var actions = rig.tick(at(15 * MINUTE))
    assert_equal(count(actions, "Release"), 1)
    assert_equal(rig.phase(0), Phase.Releasing)


# (ported)
def test_a_silent_busy_host_is_not_released_by_the_boot_timeout() raises:
    var made = booting(settings("gpu"), "i-1")
    var silent = host(made.plan.name, "gpu")
    silent.state = HostState.Lost
    silent.busy = True
    made.rig.input.hosts = _one(silent^)
    var actions = made.rig.tick(at(made.last + 15 * MINUTE))
    assert_equal(count(actions, "Release"), 0, kind_text(actions))
    assert_equal(made.rig.phase(0), Phase.Registered)
    assert_true(made.rig.state.silent.contains(made.plan.name))


# (ported)
def test_a_short_hello_releases_the_machine_at_once_quiet_or_busy() raises:
    for which in range(2):
        var busy = which == 1
        var made = booting(settings("gpu"), "i-1")
        var announced = host(made.plan.name, "gpu")
        var small = shape(announced)
        small.cpu_millis = 4000
        with_shape(announced, small^)
        announced.busy = busy
        made.rig.input.hosts = _one(announced^)
        var actions = made.rig.tick(at(2 * SECOND))
        assert_equal(kind_text(actions), "Save,Release", String("busy ", busy))
        assert_equal(made.rig.phase(0), Phase.Releasing)


# (ported)
def test_a_machine_the_registry_forgot_is_released() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts = List[HostFacts]()
    _ = made.rig.tick(at(3 * SECOND))
    var actions = made.rig.tick(at(3 * SECOND + 30 * MINUTE))
    assert_equal(count(actions, "Release"), 1)
    assert_equal(made.rig.phase(0), Phase.Releasing)

    var draining = Rig(settings("gpu"))
    var held = record(Phase.Draining, 60, 0)
    held.registered = True
    draining.state.records.instances = List[Record]()
    draining.state.records.instances.append(held^)
    _ = draining.tick(at(MINUTE))
    var again = draining.tick(at(31 * MINUTE))
    assert_equal(count(again, "Release"), 1)
    assert_equal(draining.phase(0), Phase.Releasing)
    assert_true(draining.record(0).counts())


# (ported)
def test_a_registered_host_marked_releasing_is_released() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
    var actions = made.rig.tick(at(3 * SECOND))
    assert_equal(count(actions, "Release"), 1)
    assert_equal(made.rig.phase(0), Phase.Releasing)


# (ported)
def test_a_silent_host_is_held_and_its_age_is_shown() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    assert_true(made.rig.state.silent.get(made.plan.name).value() == at(3 * SECOND))
    assert_true(only_saves(made.rig.tick(at(HOUR))))
    assert_true(made.rig.state.silent.get(made.plan.name).value() == at(3 * SECOND))

    made.rig.input.hosts[0].state = HostState.Awaiting
    assert_true(only_saves(made.rig.tick(at(2 * HOUR))))
    assert_true(made.rig.state.silent.get(made.plan.name).value() == at(3 * SECOND))
    assert_equal(made.rig.phase(0), Phase.Registered)

    made.rig.input.hosts[0].state = HostState.Live
    _ = made.rig.tick(at(3 * HOUR))
    assert_equal(len(made.rig.state.silent), 0)


# (ported)
def test_a_silent_host_the_provider_cannot_find_is_settled() raises:
    for change in range(3):
        var made = registered(settings("gpu"), "i-1", 2 * SECOND)
        if change == 0:
            made.rig.input.hosts[0].state = HostState.Lost
        elif change == 1:
            made.rig.input.hosts[0].state = HostState.Awaiting
        else:
            made.rig.input.hosts = List[HostFacts]()
        made.rig.input.not_found.append(made.plan.name.copy())
        var actions = made.rig.tick(at(3 * SECOND))
        assert_equal(count(actions, "RemoveHost"), 1)
        assert_equal(count(actions, "ForgetNetwork"), 1)
        assert_equal(count(actions, "Release"), 0)
        assert_equal(made.rig.phase(0), Phase.Gone)
        assert_true(made.rig.record(0).gone_at.value() == at(3 * SECOND))
    var live = registered(settings("gpu"), "i-1", 2 * SECOND)
    live.rig.input.not_found.append(live.plan.name.copy())
    var quiet = live.rig.tick(at(3 * SECOND))
    assert_equal(len(quiet), 0)
    assert_equal(live.rig.phase(0), Phase.Registered)


# (ported)
def test_a_taken_back_host_whose_undrain_was_lost_is_not_stuck() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    var now = 2 * SECOND + 10 * MINUTE
    _ = made.rig.tick(at(now))
    assert_equal(made.rig.phase(0), Phase.Draining)
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
    made.rig.input.waiting = _waiting("r2")
    var undrain = made.rig.tick(at(now + SECOND))
    assert_equal(count(undrain, "Undrain"), 1)
    assert_equal(made.rig.phase(0), Phase.Registered)

    made.rig.input.waiting = List[Waiting]()
    var again = made.rig.tick(at(now + 2 * SECOND))
    assert_equal(count(again, "Undrain"), 1)
    assert_equal(made.rig.phase(0), Phase.Registered)

    made.rig.input.hosts[0].mark = Optional[HostMark]()
    assert_equal(len(made.rig.tick(at(now + 3 * SECOND))), 0)


# (ported)
def test_a_request_takes_back_a_registered_host_still_shown_draining() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Draining)
    made.rig.input.waiting = _waiting("r2")
    var actions = made.rig.tick(at(3 * SECOND))
    assert_equal(kind_text(actions), "Undrain")
    assert_equal(made.rig.phase(0), Phase.Registered)


def _forgotten() raises -> Registered:
    """A rig as `registered` leaves it, whose registry then stops showing the
    host."""
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts = List[HostFacts]()
    return made^


# (ported)
def test_an_incomplete_registry_view_releases_nothing() raises:
    var made = _forgotten()
    made.rig.input.registry_complete = False
    var laters: List[UInt64] = [3 * SECOND, HOUR, 2 * HOUR]
    for later in laters:
        var actions = made.rig.tick(at(later))
        assert_equal(count(actions, "Release"), 0)
        assert_equal(made.rig.phase(0), Phase.Registered)
        assert_true(made.rig.record(0).counts())

    var kept = _forgotten()
    _ = kept.rig.tick(at(3 * SECOND))
    kept.rig.input.registry_complete = False
    _ = kept.rig.tick(at(10 * MINUTE))
    kept.rig.input.registry_complete = True
    assert_equal(count(kept.rig.tick(at(3 * SECOND + 30 * MINUTE - 1)), "Release"), 0)
    var actions = kept.rig.tick(at(3 * SECOND + 30 * MINUTE))
    assert_equal(count(actions, "Release"), 1)
    assert_equal(kept.rig.phase(0), Phase.Releasing)


# (ported)
def test_a_host_missing_on_two_complete_steps_is_released() raises:
    var made = _forgotten()
    assert_equal(count(made.rig.tick(at(3 * SECOND)), "Release"), 0)
    assert_equal(made.rig.phase(0), Phase.Registered)
    assert_equal(count(made.rig.tick(at(3 * SECOND + 30 * MINUTE - 1)), "Release"), 0)
    var actions = made.rig.tick(at(3 * SECOND + 30 * MINUTE))
    assert_equal(count(actions, "Release"), 1)
    assert_equal(made.rig.phase(0), Phase.Releasing)


# (ported)
def test_a_host_that_reappears_resets_the_count() raises:
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts = List[HostFacts]()
    _ = made.rig.tick(at(3 * SECOND))
    made.rig.input.hosts = _one(host(made.plan.name, "gpu"))
    _ = made.rig.tick(at(10 * MINUTE))
    made.rig.input.hosts = List[HostFacts]()
    assert_equal(count(made.rig.tick(at(3 * SECOND + 30 * MINUTE)), "Release"), 0)
    assert_equal(made.rig.phase(0), Phase.Registered)
    var actions = made.rig.tick(at(3 * SECOND + 60 * MINUTE))
    assert_equal(count(actions, "Release"), 1)


def _silent_for_a_while(leases_given_up: Bool) raises -> Registered:
    """A rig as `registered` leaves it, whose host the registry then hears
    nothing from."""
    var made = registered(settings("gpu"), "i-1", 2 * SECOND)
    made.rig.input.hosts[0].state = HostState.Lost
    made.rig.input.hosts[0].lease_given_up = leases_given_up
    return made^


# (ported)
def test_a_silent_host_with_leases_still_held_is_not_released() raises:
    var made = _silent_for_a_while(False)
    var laters: List[UInt64] = [3 * SECOND, 30 * MINUTE, 2 * HOUR, 2 * DAY]
    for later in laters:
        var actions = made.rig.tick(at(later))
        assert_equal(count(actions, "Release"), 0)
        assert_equal(made.rig.phase(0), Phase.Registered)
    assert_equal(len(made.rig.state.silent_released), 0)


# (ported)
def test_a_silent_host_with_its_leases_given_up_is_drained_then_released_after_the_hold() raises:
    var made = _silent_for_a_while(True)
    var name = made.plan.name.copy()
    assert_equal(kind_text(made.rig.tick(at(3 * SECOND))), "Save")
    assert_true(only_saves(made.rig.tick(at(3 * SECOND + 30 * MINUTE - 1))))
    var actions = made.rig.tick(at(3 * SECOND + 30 * MINUTE))
    assert_equal(kind_text(actions), "Save,Drain,ReleaseHost")
    assert_equal(made.rig.phase(0), Phase.Draining)

    actions = made.rig.tick(at(3 * SECOND + 31 * MINUTE))
    assert_equal(kind_text(actions), "Drain,ReleaseHost")
    assert_equal(made.rig.phase(0), Phase.Draining)
    assert_equal(len(made.rig.state.silent_released), 0)

    made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Releasing)
    actions = made.rig.tick(at(3 * SECOND + 32 * MINUTE))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_equal(len(made.rig.state.silent_released), 1)
    assert_equal(made.rig.state.silent_released[0], name)
    assert_equal(made.rig.state.refused, 0)

    made.rig.input.released.append(ReleaseResult(host=name.copy(), answer=Released.Gone()))
    actions = made.rig.tick(at(3 * SECOND + 33 * MINUTE))
    assert_equal(count(actions, "RemoveHost"), 1)
    assert_equal(made.rig.phase(0), Phase.Gone)
    assert_equal(len(made.rig.state.silent_released), 0)


# (ported)
def test_a_static_host_is_never_released() raises:
    var rig = Rig(settings("gpu"))
    var fixed = host("static-1", "gpu")
    fixed.state = HostState.Lost
    fixed.lease_given_up = True
    rig.input.hosts = _one(fixed^)
    var laters: List[UInt64] = [SECOND, HOUR, 2 * DAY]
    for later in laters:
        assert_equal(len(rig.tick(at(later))), 0)
    assert_equal(len(rig.state.records.instances), 0)


def _welcome_lost() raises -> Registered:
    """A rig whose machine was launched at the start and whose host said hello
    at two seconds and never heartbeated: the registry shows it silent and
    `heard_since_hello` is false."""
    var rig = Rig(settings("gpu"))
    var plan = boot_one(rig, "i-1")
    var hello = host(plan.name, "gpu")
    hello.heard_since_hello = False
    rig.input.hosts = _one(hello^)
    _ = rig.tick(at(2 * SECOND))
    assert_equal(rig.phase(0), Phase.Registered)
    rig.input.hosts[0].state = HostState.Lost
    return Registered(rig^, plan^)


# (ported)
def test_a_lost_welcome_is_released_at_boot_timeout_and_starts_the_cooldown() raises:
    var made = _welcome_lost()
    assert_equal(kind_text(made.rig.tick(at(15 * MINUTE - 1))), "Save")
    assert_equal(made.rig.phase(0), Phase.Registered)
    assert_equal(len(made.rig.state.records.cooldowns), 0)

    var actions = made.rig.tick(at(15 * MINUTE))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.phase(0), Phase.Releasing)
    var cooldown = made.rig.state.records.cooldowns.get("gpu").value()
    assert_true(cooldown.reason == CooldownReason.BootFailed)
    assert_true(cooldown.until == at(25 * MINUTE))
    assert_equal(made.rig.state.refused, 0)


# (ported)
def test_a_host_that_heartbeated_once_is_not_released_at_boot_timeout() raises:
    var made = _welcome_lost()
    made.rig.input.hosts[0].heard_since_hello = True
    var laters: List[UInt64] = [15 * MINUTE - 1, 15 * MINUTE, 3 * SECOND + 30 * MINUTE]
    for later in laters:
        var actions = made.rig.tick(at(later))
        assert_equal(count(actions, "Release"), 0)
        assert_equal(made.rig.phase(0), Phase.Registered)
    assert_equal(len(made.rig.state.records.cooldowns), 0)


# (ported)
def test_a_host_heard_before_a_re_hello_is_not_released_at_boot_timeout() raises:
    var made = booting(settings("gpu"), "i-1")
    made.rig.input.hosts = _one(host(made.plan.name, "gpu"))
    _ = made.rig.tick(at(2 * SECOND))
    _ = made.rig.tick(at(3 * SECOND))
    assert_equal(made.rig.phase(0), Phase.Registered)

    made.rig.input.hosts[0].heard_since_hello = False
    _ = made.rig.tick(at(4 * MINUTE))
    made.rig.input.hosts[0].state = HostState.Lost
    var laters: List[UInt64] = [20 * MINUTE, 20 * MINUTE + 1, 3 * HOUR]
    for later in laters:
        var actions = made.rig.tick(at(later))
        assert_equal(count(actions, "Release"), 0)
        assert_equal(made.rig.phase(0), Phase.Registered)
    assert_equal(len(made.rig.state.records.cooldowns), 0)
    assert_equal(made.rig.state.refused, 0)


def _without_seen_live(text: String) -> String:
    """`text` with every `seen_live` member left out, as a file written before
    the member existed has none."""
    var out = text.replace(",\n      \"seen_live\": false", "")
    return out.replace(",\n      \"seen_live\": true", "")


# (ported)
def test_a_host_recorded_before_the_upgrade_is_not_released_at_boot_timeout() raises:
    var made = _welcome_lost()
    assert_false(made.rig.record(0).seen_live)
    var old = _without_seen_live(encode_records(made.rig.state.records))
    assert_false(old.find("seen_live").or_else(-1) >= 0)
    made.rig.state.records = decode_records(old)
    assert_true(made.rig.record(0).seen_live)
    var laters: List[UInt64] = [15 * MINUTE - 1, 15 * MINUTE, 3 * HOUR]
    for later in laters:
        var actions = made.rig.tick(at(later))
        assert_equal(count(actions, "Release"), 0)
        assert_equal(made.rig.phase(0), Phase.Registered)
    assert_equal(len(made.rig.state.records.cooldowns), 0)
    assert_equal(made.rig.state.refused, 0)


# (ported)
def test_a_lost_welcome_host_shown_live_before_it_lapsed_is_still_released_at_boot_timeout() raises:
    var made = _welcome_lost()
    made.rig.input.hosts[0].state = HostState.Live
    _ = made.rig.tick(at(5 * MINUTE))
    assert_false(made.rig.record(0).seen_live)
    made.rig.input.hosts[0].state = HostState.Lost
    assert_equal(kind_text(made.rig.tick(at(15 * MINUTE - 1))), "Save")
    var actions = made.rig.tick(at(15 * MINUTE))
    assert_equal(kind_text(actions), "Save,Release")
    assert_equal(made.rig.phase(0), Phase.Releasing)
    assert_true(
        made.rig.state.records.cooldowns.get("gpu").value().reason
        == CooldownReason.BootFailed
    )
    assert_equal(made.rig.record(0).name, made.plan.name)


# (ported)
def test_a_draining_machine_with_a_lost_welcome_waits_for_the_unknown_hold() raises:
    var made = _welcome_lost()
    made.rig.state.records.instances[0].phase = Phase.Draining
    made.rig.input.hosts[0].lease_given_up = True
    assert_equal(kind_text(made.rig.tick(at(15 * MINUTE))), "Save")
    assert_true(only_saves(made.rig.tick(at(45 * MINUTE - 1))))
    assert_equal(made.rig.phase(0), Phase.Draining)
    var actions = made.rig.tick(at(45 * MINUTE))
    assert_equal(kind_text(actions), "Drain,ReleaseHost")
    assert_equal(made.rig.phase(0), Phase.Draining)
    assert_equal(len(made.rig.state.records.cooldowns), 0)


# (ported)
def test_a_host_that_never_heartbeated_but_books_work_is_not_released_at_boot_timeout() raises:
    for work in range(4):
        var made = _welcome_lost()
        if work == 0:
            made.rig.input.hosts[0].busy = True
        elif work == 1:
            made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Held)
        elif work == 2:
            made.rig.input.hosts[0].mark = Optional[HostMark](HostMark.Reserved)
        else:
            made.rig.input.waiting = List[Waiting]()
            made.rig.input.waiting.append(reserved("r2", made.plan.name))
        var actions = made.rig.tick(at(15 * MINUTE))
        assert_equal(count(actions, "Release"), 0)
        assert_equal(made.rig.phase(0), Phase.Registered)
        assert_equal(len(made.rig.state.records.cooldowns), 0)


def main() raises:
    test_a_boot_is_timed_from_the_launch_and_not_from_the_answer()
    test_a_silent_busy_host_is_not_released_by_the_boot_timeout()
    test_a_short_hello_releases_the_machine_at_once_quiet_or_busy()
    test_a_machine_the_registry_forgot_is_released()
    test_a_registered_host_marked_releasing_is_released()
    test_a_silent_host_is_held_and_its_age_is_shown()
    test_a_silent_host_the_provider_cannot_find_is_settled()
    test_a_taken_back_host_whose_undrain_was_lost_is_not_stuck()
    test_a_request_takes_back_a_registered_host_still_shown_draining()
    test_an_incomplete_registry_view_releases_nothing()
    test_a_host_missing_on_two_complete_steps_is_released()
    test_a_host_that_reappears_resets_the_count()
    test_a_silent_host_with_leases_still_held_is_not_released()
    test_a_silent_host_with_its_leases_given_up_is_drained_then_released_after_the_hold()
    test_a_static_host_is_never_released()
    test_a_lost_welcome_is_released_at_boot_timeout_and_starts_the_cooldown()
    test_a_host_that_heartbeated_once_is_not_released_at_boot_timeout()
    test_a_host_heard_before_a_re_hello_is_not_released_at_boot_timeout()
    test_a_host_recorded_before_the_upgrade_is_not_released_at_boot_timeout()
    test_a_lost_welcome_host_shown_live_before_it_lapsed_is_still_released_at_boot_timeout()
    test_a_draining_machine_with_a_lost_welcome_waits_for_the_unknown_hold()
    test_a_host_that_never_heartbeated_but_books_work_is_not_released_at_boot_timeout()
    print("test_hosts: PASS")
