# =============================================================================
# test_verify_step.mojo: verify on hello through the scaler's step (design
# 5.6.1, step 6): what the first hello of a booting machine does to its record,
# its offer and its pool's brake, on a match, a mismatch, a record with no
# offer, a host whose shape is not known, and a host the scaler did not launch.
#
# The port of crates/js-scaler/tests/verify_step.rs: all six tests. Every step is
# given its time; nothing reads a clock.
#
# Catches: a match treated as a mismatch, a matching host that is not registered,
# a missing effect of a mismatch, a key without the zone, a host left bookable, a
# mismatch counted at every step that sees it, a cool-down kept only in memory,
# an end that is off by one, a missing record read as "offers nothing", a check
# that judges every host of the pool, a second cool-down that shortens the first,
# and entries duplicated per machine.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Instant, Offer, OfferKey
from js_scaler import (
    Action,
    Brake,
    CooldownReason,
    HelloDimension,
    OfferCooldown,
    Millis,
    Phase,
    Record,
    SECOND_NS,
    Settings,
    State,
    StoredOffer,
    decode_records,
    encode_records,
)
from js_scaler.fixtures import MINUTE, SECOND, accel, at, host, offer, record, request, settings
from js_scaler.input import HostFacts, Waiting
from js_scaler.testing import Rig, count, kind_text, with_shape
from js_types import Accelerator, ProviderId

# The provider the pool launches with in these tests.
comptime _PROVIDER: String = "cloud"


def _verifying() raises -> Settings:
    """Live settings of the pool `gpu` whose machines come from the provider,
    with offers cooled down for two hours after a mismatch."""
    var made = settings("gpu")
    made.provider = ProviderId.new(_PROVIDER)
    made.offer_cooldown = 2 * 3600 * SECOND_NS
    return made^


def _h100_offer() raises -> Offer:
    """An offer of eight accelerators spelt by the alias
    `nvidia-h100-80gb-hbm3`, in zone z1."""
    var made = offer("gpu_8x_h100", 60)
    made.accelerator = accel("nvidia-h100-80gb-hbm3", 8)
    return made^


struct _Booting(Movable):
    """A rig and the name of its one machine."""

    var rig: Rig
    var name: String

    def __init__(out self, var rig: Rig, var name: String):
        self.rig = rig^
        self.name = name^


def _booting_for(var stored: StoredOffer) raises -> _Booting:
    """A rig of the pool `gpu` holding one machine, booting, acquired for `offer`
    (as stored), whose provider id is known."""
    var rig = Rig(_verifying())
    var machine = record(Phase.Booting, 60, 0)
    machine.offer = stored^
    var name = machine.name.copy()
    rig.state.records.instances = List[Record]()
    rig.state.records.instances.append(machine^)
    return _Booting(rig^, name^)


def _hello(name: String, var shape: Offer) raises -> HostFacts:
    """The hello of `name`, live, announcing `shape`."""
    shape.price_cents_per_hour = Optional[UInt64]()
    var made = host(name, "gpu")
    made.shape = Optional[Offer](shape^)
    return made^


def _hosts(var one: HostFacts) -> List[HostFacts]:
    var out = List[HostFacts]()
    out.append(one^)
    return out^


def _key(id: String, zone: String) raises -> OfferKey:
    """The key of the offer `id` of the provider in `zone`."""
    return OfferKey(
        provider=ProviderId.new(_PROVIDER),
        offer=id.copy(),
        zone=Optional[String](zone.copy()),
    )


def _instant(millis: UInt64) -> Instant:
    return Instant.from_millis(at(millis).as_millis())


def _failures(rig: Rig) -> UInt32:
    """How many failures in a row the brake of `gpu` holds."""
    var brake = rig.state.records.brake.get("gpu")
    if brake:
        return brake.value().failures
    return 0


# (ported)
def test_a_matching_hello_registers_the_host() raises:
    var made = _h100_offer()
    var booting = _booting_for(StoredOffer.from_offer(made))
    booting.rig.state.records.brake.insert(
        String("gpu"), Brake(failures=1, tripped_at=Optional[Millis]())
    )
    var reported = _hello(booting.name, made.copy())
    assert_equal(reported.shape.value().accelerator.value().model.as_str(), "nvidia-h100")
    booting.rig.input.hosts = _hosts(reported^)
    var actions = booting.rig.tick(at(SECOND))
    assert_equal(kind_text(actions), "Save")
    assert_equal(booting.rig.phase(0), Phase.Registered)
    assert_true(booting.rig.record(0).registered)
    assert_false(booting.rig.record(0).condemned)
    assert_equal(len(booting.rig.state.records.cooled_offers), 0)
    assert_equal(len(booting.rig.state.records.cooldowns), 0)
    assert_equal(_failures(booting.rig), 1)
    assert_equal(len(booting.rig.state.mismatched), 0)
    assert_equal(len(booting.rig.state.unverified), 0)


# (ported)
def test_a_mismatch_releases_cools_down_and_counts_toward_the_brake() raises:
    var made = _h100_offer()
    var booting = _booting_for(StoredOffer.from_offer(made))
    var wrong = made.copy()
    wrong.accelerator = accel("nvidia-a100-sxm4-80gb", 8)
    booting.rig.input.hosts = _hosts(_hello(booting.name, wrong^))
    var actions = booting.rig.tick(at(SECOND))
    assert_equal(kind_text(actions), "Save,Release")
    assert_true(actions[0].is_kind(Action.SAVE))
    var saved = actions[0].records().value().copy()
    assert_equal(saved.instances[0].phase, Phase.Releasing)
    assert_equal(booting.rig.phase(0), Phase.Releasing)
    assert_true(booting.rig.record(0).condemned)
    assert_true(booting.rig.record(0).registered)

    var until = at(SECOND).plus(2 * 3600 * SECOND_NS)
    var failed = List[HelloDimension]()
    failed.append(HelloDimension.AcceleratorModel)
    var cooled = OfferCooldown(
        provider=_PROVIDER,
        offer="gpu_8x_h100",
        zone=Optional[String]("z1"),
        until=until,
        pool="gpu",
        host=booting.name.copy(),
        failed=failed^,
    )
    assert_equal(len(booting.rig.state.records.cooled_offers), 1)
    assert_true(booting.rig.state.records.cooled_offers[0] == cooled)
    assert_equal(len(saved.cooled_offers), 1)
    assert_true(saved.cooled_offers[0] == cooled)
    assert_equal(len(booting.rig.state.mismatched), 1)
    assert_true(booting.rig.state.mismatched[0] == cooled)
    var store = booting.rig.state.records.offer_cooldowns()
    assert_true(store.is_cooled_down(_key("gpu_8x_h100", "z1"), _instant(SECOND)))
    assert_false(store.is_cooled_down(_key("gpu_8x_h100", "z2"), _instant(SECOND)))

    assert_equal(_failures(booting.rig), 1)
    var pool = booting.rig.state.records.cooldowns.get("gpu").value()
    assert_equal(pool.reason, CooldownReason.BootFailed)
    assert_true(pool.until == at(SECOND + 10 * MINUTE))

    booting.rig.input.waiting = List[Waiting]()
    booting.rig.input.waiting.append(request("r1"))
    var next = booting.rig.tick(at(2 * SECOND))
    assert_equal(count(next, "Undrain"), 0)
    assert_equal(count(next, "Acquire"), 0)
    assert_equal(booting.rig.phase(0), Phase.Releasing)
    assert_equal(_failures(booting.rig), 1)


# (ported)
def test_the_cooldown_survives_a_restart_and_expires_on_the_clock() raises:
    var made = _h100_offer()
    var booting = _booting_for(StoredOffer.from_offer(made))
    var short = made.copy()
    short.memory_bytes = 1 << 30
    booting.rig.input.hosts = _hosts(_hello(booting.name, short^))
    _ = booting.rig.tick(at(0))
    var text = encode_records(booting.rig.state.records)
    assert_true(text.find("\"cooled_offers\"").or_else(-1) >= 0, text)
    var read = decode_records(text)
    assert_true(read == booting.rig.state.records)
    assert_equal(len(read.cooled_offers[0].failed), 1)
    assert_true(read.cooled_offers[0].failed[0] == HelloDimension.Memory)

    var end = 2 * 3600 * SECOND
    var store = read.offer_cooldowns()
    var cooled = _key("gpu_8x_h100", "z1")
    assert_true(store.is_cooled_down(cooled, _instant(end - 1)))
    assert_false(store.is_cooled_down(cooled, _instant(end)))

    var restarted = Rig(_verifying())
    restarted.state = State.new(read^)
    restarted.input.hosts = List[HostFacts]()
    _ = restarted.tick(at(end - 1))
    assert_equal(len(restarted.state.records.cooled_offers), 1)
    var held = restarted.state.records.offer_cooldowns()
    assert_true(held.is_cooled_down(cooled, _instant(end - 1)))
    var actions = restarted.tick(at(end))
    assert_equal(len(restarted.state.records.cooled_offers), 0)
    assert_true(len(actions) > 0, kind_text(actions))
    assert_true(actions[0].is_kind(Action.SAVE), kind_text(actions))
    assert_equal(len(actions[0].records().value().cooled_offers), 0)


# (ported)
def test_a_hello_with_no_offer_record_is_checked_against_the_shape_floor_only() raises:
    var lost = StoredOffer.nothing("gpu_8x_h100", Optional[String]("z1"))
    assert_false(lost.is_recorded())
    assert_true(StoredOffer.from_offer(_h100_offer()).is_recorded())
    var booting = _booting_for(lost^)
    var floor_only = _h100_offer()
    floor_only.cpu_millis = 1000
    floor_only.memory_bytes = 1 << 30
    floor_only.accelerator = accel("nvidia-a10", 1)
    booting.rig.input.hosts = _hosts(_hello(booting.name, floor_only^))
    var actions = booting.rig.tick(at(SECOND))
    assert_equal(kind_text(actions), "Save")
    assert_equal(booting.rig.phase(0), Phase.Registered)
    assert_false(booting.rig.record(0).condemned)
    assert_equal(len(booting.rig.state.records.cooled_offers), 0)
    assert_equal(len(booting.rig.state.records.cooldowns), 0)
    assert_equal(_failures(booting.rig), 0)
    assert_equal(len(booting.rig.state.unverified), 1)
    assert_equal(booting.rig.state.unverified[0], booting.name)

    var unknown = _booting_for(StoredOffer.from_offer(_h100_offer()))
    var silent = _hello(unknown.name, _h100_offer())
    silent.shape = Optional[Offer]()
    unknown.rig.input.hosts = _hosts(silent^)
    _ = unknown.rig.tick(at(SECOND))
    assert_equal(unknown.rig.phase(0), Phase.Registered)
    assert_false(unknown.rig.record(0).condemned)
    assert_equal(len(unknown.rig.state.records.cooled_offers), 0)
    assert_equal(len(unknown.rig.state.unverified), 0)
    assert_equal(_failures(unknown.rig), 0)


# (ported)
def test_a_hello_of_a_host_the_scaler_did_not_launch_is_untouched() raises:
    var rig = Rig(_verifying())
    var stranger = _h100_offer()
    stranger.cpu_millis = 1
    stranger.accelerator = Optional[Accelerator]()
    rig.input.hosts = _hosts(_hello("static-1", stranger^))
    var actions = rig.tick(at(SECOND))
    var kinds = List[String]()
    kinds.append("Drain")
    kinds.append("ReleaseHost")
    kinds.append("Release")
    kinds.append("Retire")
    for kind in kinds:
        assert_equal(count(actions, kind), 0, kind)
    assert_equal(len(rig.state.records.instances), 0)
    assert_equal(len(rig.state.records.cooled_offers), 0)
    assert_equal(_failures(rig), 0)


# (ported)
def test_a_second_mismatch_of_a_cooled_offer_extends_its_one_entry() raises:
    var made = _h100_offer()
    var booting = _booting_for(StoredOffer.from_offer(made))
    var first = booting.name.copy()
    var again = record(Phase.Booting, 60, MINUTE)
    again.offer = StoredOffer.from_offer(made)
    var second = again.name.copy()
    var other = record(Phase.Booting, 60, 2 * MINUTE)
    var elsewhere = made.copy()
    elsewhere.zone = Optional[String]("z2")
    other.offer = StoredOffer.from_offer(elsewhere^)
    var third = other.name.copy()
    booting.rig.state.records.instances.append(again^)
    booting.rig.state.records.instances.append(other^)
    var wrong = made.copy()
    wrong.cpu_millis = 1
    booting.rig.input.hosts = _hosts(_hello(first, wrong.copy()))
    _ = booting.rig.tick(at(0))
    var fewer = made.copy()
    fewer.accelerator = accel("nvidia-h100-80gb-hbm3", 4)
    booting.rig.input.hosts = List[HostFacts]()
    booting.rig.input.hosts.append(_hello(first, wrong.copy()))
    booting.rig.input.hosts.append(_hello(second, fewer^))
    _ = booting.rig.tick(at(MINUTE))
    ref cooled = booting.rig.state.records.cooled_offers
    assert_equal(len(cooled), 1)
    assert_true(cooled[0].until == at(MINUTE).plus(2 * 3600 * SECOND_NS))
    assert_equal(cooled[0].host, second)
    assert_equal(len(cooled[0].failed), 1)
    assert_true(cooled[0].failed[0] == HelloDimension.AcceleratorCount)

    booting.rig.input.hosts = _hosts(_hello(third, wrong^))
    _ = booting.rig.tick(at(2 * MINUTE))
    var zones = booting.rig.state.records.cooled_offers.copy()
    assert_equal(len(zones), 2)
    assert_equal(zones[0].zone.value(), "z1")
    assert_equal(zones[1].zone.value(), "z2")


def main() raises:
    test_a_matching_hello_registers_the_host()
    test_a_mismatch_releases_cools_down_and_counts_toward_the_brake()
    test_the_cooldown_survives_a_restart_and_expires_on_the_clock()
    test_a_hello_with_no_offer_record_is_checked_against_the_shape_floor_only()
    test_a_hello_of_a_host_the_scaler_did_not_launch_is_untouched()
    test_a_second_mismatch_of_a_cooled_offer_extends_its_one_entry()
    print("test_verify_step: PASS")
