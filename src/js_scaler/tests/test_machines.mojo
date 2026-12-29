# =============================================================================
# test_machines.mojo: the machines and ids the scaler keeps: demand across
# pools, acquire ids, orphans, the extras of an accepted launch, what a step
# saves, and the instant type.
#
# The port of crates/js-scaler/tests/machines.rs: all nine tests.
#
# Catches: a request a later pool covers that gets a machine from an earlier
# one, a `no_offer` shown for a covered request, an acquire id that is not the
# pool and the draw, a repeated draw that launches twice, an orphan settled by
# one clean list, a machine listed after it was gone that is not counted again,
# extras of an accepted launch that are dropped, a save that is not first and
# whole, a release sent for an empty id, and an instant that wraps.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Acquired, Extra, Held, HostRef, HostStatus, Offer, Reason, Refusal, RefusalCode, Released
from js_scaler import Action, Blocked, Millis, Phase, Record, Settings, State, step
from js_scaler.fixtures import (
    HOUR,
    MINUTE,
    SECOND,
    at,
    draw,
    draw_text,
    host,
    offer,
    pool,
    record,
    request,
    settings,
)
from js_scaler.input import HostFacts, Waiting
from js_scaler.testing import (
    Booted,
    Rig,
    accepted,
    acquires,
    answered,
    count,
    kind_text,
    listed,
)


def _launched(var limits: Settings) raises -> Booted:
    var rig = Rig(limits^)
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    var plan = acquires(rig.tick(at(0)))[0].copy()
    return Booted(rig^, plan^, 0)


def _stray(id: String) -> Held:
    return Held(
        id=HostRef(id),
        acquire="stray-1",
        name=Optional[String](),
        offer="a10",
        zone=Optional[String]("z1"),
        status=HostStatus.Active(),
        ends_unix_seconds=Optional[UInt64](),
    )


def _held_of(var one: Held) -> Optional[List[Held]]:
    var all = List[Held]()
    all.append(one^)
    return Optional[List[Held]](all^)


# (ported)
def test_a_request_covered_by_any_pool_launches_nothing() raises:
    var coming = Rig(settings("first"))
    coming.input.pools.append(pool(settings("second")))
    var on_its_way = record(Phase.Booting, 60, 0)
    on_its_way.pool = String("second")
    coming.state.records.instances = List[Record]()
    coming.state.records.instances.append(on_its_way^)
    coming.input.waiting = List[Waiting]()
    coming.input.waiting.append(request("r1"))
    assert_equal(len(acquires(coming.tick(at(SECOND)))), 0)
    assert_equal(len(coming.state.blocked), 0)

    var free = Rig(settings("first"))
    free.input.pools.append(pool(settings("second")))
    free.input.hosts = List[HostFacts]()
    free.input.hosts.append(host("h1", "second"))
    free.input.waiting = List[Waiting]()
    free.input.waiting.append(request("r1"))
    assert_equal(len(acquires(free.tick(at(SECOND)))), 0)

    var other = Rig(settings("first"))
    other.input.pools.append(pool(settings("second")))
    other.input.waiting = List[Waiting]()
    other.input.waiting.append(request("r1"))
    assert_equal(acquires(other.tick(at(SECOND)))[0].pool, "first")


# (ported)
def test_a_covered_request_is_not_shown_as_having_no_offer() raises:
    var rig = Rig(settings("gpu"))
    var mac = offer("m", 60)
    mac.os = String("macos")
    rig.input.pools[0].offers = List[Offer]()
    rig.input.pools[0].offers.append(mac^)
    rig.input.hosts = List[HostFacts]()
    rig.input.hosts.append(host("h1", "gpu"))
    rig.input.waiting = List[Waiting]()
    rig.input.waiting.append(request("r1"))
    _ = rig.tick(at(0))
    assert_equal(len(rig.state.no_offer), 0)


def _three_requests() raises -> List[Waiting]:
    var out = List[Waiting]()
    out.append(request("r1"))
    out.append(request("r2"))
    out.append(request("r3"))
    return out^


# (ported)
def test_an_acquire_id_is_the_pool_and_the_random_bits_given() raises:
    var limits = settings("gpu")
    limits.max_step = 3
    var rig = Rig(limits^)
    rig.input.waiting = _three_requests()
    rig.input.entropy = List[List[UInt8]]()
    rig.input.entropy.append(draw(1))
    rig.input.entropy.append(draw(2))
    rig.input.entropy.append(draw(3))
    var plans = acquires(rig.tick(at(0)))
    assert_equal(len(plans), 3)
    for n in range(3):
        assert_equal(plans[n].acquire.as_str(), String("gpu-", draw_text(UInt64(n + 1))))

    var again = settings("gpu")
    again.max_step = 3
    var repeated = Rig(again^)
    repeated.input.waiting = _three_requests()
    repeated.input.entropy = List[List[UInt8]]()
    repeated.input.entropy.append(draw(7))
    repeated.input.entropy.append(draw(7))
    repeated.input.entropy.append(draw(8))
    var stepped = step(State(), repeated.input, at(0))
    assert_equal(len(acquires(stepped.actions)), 1)
    assert_equal(stepped.state.blocked.get("gpu").value(), Blocked.Entropy)

    repeated.input.entropy = List[List[UInt8]]()
    var none = step(State(), repeated.input, at(0))
    assert_equal(len(none.actions), 0)
    assert_equal(none.state.blocked.get("gpu").value(), Blocked.Entropy)


# (ported)
def test_an_orphan_is_gone_only_after_two_clean_lists() raises:
    var rig = Rig(settings("gpu"))
    rig.input.pools[0].held = _held_of(_stray("i-stray"))
    _ = rig.tick(at(0))
    assert_equal(rig.phase(0), Phase.Orphan)

    rig.input.pools[0].held = Optional[List[Held]](List[Held]())
    _ = rig.tick(at(MINUTE))
    assert_equal(rig.phase(0), Phase.Orphan)
    assert_equal(rig.record(0).clean_lists, 1)
    assert_true(rig.record(0).counts())

    rig.input.pools[0].held = _held_of(_stray("i-stray"))
    _ = rig.tick(at(2 * MINUTE))
    assert_equal(len(rig.state.records.instances), 1)
    assert_equal(rig.record(0).clean_lists, 0)
    assert_false(Bool(rig.record(0).last_clean))

    rig.input.pools[0].held = Optional[List[Held]](List[Held]())
    _ = rig.tick(at(3 * MINUTE))
    assert_equal(rig.record(0).clean_lists, 1)
    _ = rig.tick(at(33 * MINUTE - 1))
    assert_equal(rig.phase(0), Phase.Orphan)
    _ = rig.tick(at(33 * MINUTE))
    assert_equal(rig.phase(0), Phase.Gone)
    assert_true(rig.record(0).gone_at.value() == at(33 * MINUTE))


# (ported)
def test_a_machine_listed_running_after_it_was_gone_is_counted_again() raises:
    var rig = Rig(settings("gpu"))
    var old = record(Phase.Gone, 60, 0)
    old.gone_at = Optional[Millis](at(MINUTE))
    var running = _stray(old.cloud_id.value())
    running.acquire = String()
    rig.input.pools[0].held = _held_of(running^)
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(old.copy())
    _ = rig.tick(at(HOUR))
    assert_equal(len(rig.state.records.instances), 2)
    assert_true(rig.record(0) == old)
    assert_equal(rig.phase(1), Phase.Orphan)
    assert_true(rig.record(1).counts())


# (ported)
def test_the_extras_of_an_accepted_launch_are_recorded() raises:
    var made = _launched(settings("gpu"))
    made.rig.input.waiting = List[Waiting]()
    var answer = accepted(made.plan, "i-1")
    answer.answer.extras = List[Extra]()
    answer.answer.extras.append(Extra(HostRef("i-x1"), Released.Gone()))
    answer.answer.extras.append(
        Extra(HostRef("i-x2"), Released.Terminating(HostStatus.Terminating()))
    )
    made.rig.input.acquired.append(answer^)
    var held = List[Held]()
    held.append(listed(made.plan, "i-1", HostStatus.Booting()))
    made.rig.input.pools[0].held = Optional[List[Held]](held^)
    _ = made.rig.tick(at(SECOND))
    assert_equal(len(made.rig.state.records.instances), 3)
    var gone = made.rig.record(1)
    assert_equal(gone.phase, Phase.Gone)
    assert_equal(gone.cloud_id.value(), "i-x1")
    assert_true(gone.gone_at.value() == at(SECOND))
    assert_false(gone.counts())
    var unsure = made.rig.record(2)
    assert_equal(unsure.phase, Phase.Orphan)
    assert_equal(unsure.cloud_id.value(), "i-x2")
    assert_true(unsure.counts())


# (ported)
def test_the_whole_records_are_written_first() raises:
    var made = _launched(settings("gpu"))
    made.rig.input.acquired.append(
        answered(
            made.plan,
            Acquired.Refused(Refusal(RefusalCode.Denied, Reason.DryRun())),
        )
    )
    var actions = made.rig.tick(at(5 * SECOND))
    assert_equal(len(made.rig.state.records.cooldowns), 1)
    assert_true(actions[0] == Action.Save(made.rig.state.records.copy()))
    assert_equal(len(made.rig.tick(at(6 * SECOND))), 0)


# (ported)
def test_a_release_with_no_provider_id_is_refused_and_counted() raises:
    var rig = Rig(settings("gpu"))
    var stuck = record(Phase.Releasing, 60, 0)
    stuck.cloud_id = Optional[String]()
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(stuck^)
    var actions = rig.tick(at(MINUTE))
    assert_equal(count(actions, "Release"), 0)
    assert_equal(rig.state.refused, 1)


# (ported)
def test_a_time_past_the_largest_instant_saturates() raises:
    var largest = UInt64(9223372036854775807)
    assert_equal(Millis.new(UInt64.MAX).as_millis(), largest)
    assert_equal(Millis.new(largest).plus(1000000000).as_millis(), largest)


def main() raises:
    test_a_request_covered_by_any_pool_launches_nothing()
    test_a_covered_request_is_not_shown_as_having_no_offer()
    test_an_acquire_id_is_the_pool_and_the_random_bits_given()
    test_an_orphan_is_gone_only_after_two_clean_lists()
    test_a_machine_listed_running_after_it_was_gone_is_counted_again()
    test_the_extras_of_an_accepted_launch_are_recorded()
    test_the_whole_records_are_written_first()
    test_a_release_with_no_provider_id_is_refused_and_counted()
    test_a_time_past_the_largest_instant_saturates()
    print("test_machines: PASS")
