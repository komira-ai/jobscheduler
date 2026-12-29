# =============================================================================
# test_acquire_gate.mojo: the gate before pass 2 (`needs_acquire`), and the
# words of pass 2 (`Waiting`, `SkipReason`, `Skip`, `AcquireDecision`): their
# equality and their written text.
#
# The port of crates/js-sched/tests/acquire_gate.rs
# (`pass_two_runs_only_when_nothing_free_or_on_its_way_can_serve`), with tests
# of what Rust derives and the constructors the Mojo types add.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Demand, Offer, PriceUnit
from js_sched.acquire import (
    AcquireDecision,
    AcquireInput,
    ProviderView,
    Skip,
    SkipReason,
    Waiting,
    needs_acquire,
)
from js_types import ExecMode, JobNetwork, ProviderId, Resources


def _check(free: UInt, booting: UInt, runs: Bool) raises:
    assert_equal(needs_acquire(free, booting), runs)


def test_pass_two_runs_only_when_nothing_free_or_on_its_way_can_serve() raises:
    """(ported) Nothing free and nothing on its way runs pass 2; one free capable host, of whichever provider, or one fitting machine on its way, holds it back, and so do several of either and both at once. It also holds at the largest counts, where a sum that wrapped would read as none. Catches a gate that counts only one of the two, one that needs both before it holds back, and one that runs pass 2 beside a host."""
    _check(0, 0, True)
    _check(1, 0, False)
    _check(0, 1, False)
    _check(1, 1, False)
    _check(3, 0, False)
    _check(0, 2, False)
    _check(UInt.MAX, UInt.MAX, False)
    _check(UInt.MAX, 0, False)
    _check(0, UInt.MAX, False)


def _demand() raises -> Demand:
    return Demand(
        resources=Resources.new(UInt64(1), UInt64(1), UInt64(0), None),
        disk_bytes=None,
        os=None,
        arch=None,
        isa_level=None,
        os_version=None,
        exec=None,
        accelerator=None,
        network=JobNetwork.None_,
        host_ports=List[UInt16](),
        layered_rootfs=False,
        vm_mounts=False,
        mount_providers=List[String](),
    )


def _offer() -> Offer:
    return Offer(
        id="x",
        zone=None,
        cpu_millis=UInt64(1),
        memory_bytes=UInt64(1),
        disk_bytes=UInt64(1),
        accelerator=None,
        os="linux",
        arch="x86_64",
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=Optional[UInt64](UInt64(5)),
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def test_the_words_of_pass_two_compare_and_write_their_names() raises:
    """Each `Waiting` and `SkipReason` is equal to itself only and writes its variant name; a `Skip` writes its provider and reason and is equal only to the same provider with the same reason. Catches two variants that compare equal, and a name written for the wrong variant."""
    var waits = List[Waiting]()
    waits.append(Waiting.NoOffer)
    waits.append(Waiting.PoolFull)
    waits.append(Waiting.Unpriced)
    var wait_names = List[String]()
    wait_names.append("NoOffer")
    wait_names.append("PoolFull")
    wait_names.append("Unpriced")
    for i in range(3):
        assert_equal(String(waits[i]), wait_names[i])
        for j in range(3):
            assert_equal(waits[i] == waits[j], i == j)
            assert_equal(waits[i] != waits[j], i != j)

    var whys = List[SkipReason]()
    whys.append(SkipReason.Disabled)
    whys.append(SkipReason.CoolingDown)
    whys.append(SkipReason.Braked)
    whys.append(SkipReason.OverShare)
    whys.append(SkipReason.NoUsableOffer)
    var why_names = List[String]()
    why_names.append("Disabled")
    why_names.append("CoolingDown")
    why_names.append("Braked")
    why_names.append("OverShare")
    why_names.append("NoUsableOffer")
    for i in range(5):
        assert_equal(String(whys[i]), why_names[i])
        for j in range(5):
            assert_equal(whys[i] == whys[j], i == j)
            assert_equal(whys[i] != whys[j], i != j)

    var skip = Skip(ProviderId.new("cloud"), SkipReason.Braked)
    assert_equal(String(skip), "Skip { provider: cloud, why: Braked }")
    assert_true(skip == Skip(ProviderId.new("cloud"), SkipReason.Braked))
    assert_true(skip != Skip(ProviderId.new("other"), SkipReason.Braked))
    assert_true(skip != Skip(ProviderId.new("cloud"), SkipReason.Disabled))


def test_a_decision_is_an_acquire_or_a_wait() raises:
    """An `Acquire` decision holds its provider and offer, a `Wait` its reason; the two are never equal, two acquires are equal when the provider and offer are, two waits when the reason is; each writes its variant. Catches a decision that compares only its tag."""
    var cloud = ProviderId.new("cloud")
    var acquire = AcquireDecision.Acquire(cloud.copy(), _offer())
    assert_true(acquire.is_acquire())
    assert_false(acquire.is_wait())
    var wait = AcquireDecision.Wait(Waiting.PoolFull)
    assert_true(wait.is_wait())
    assert_false(wait.is_acquire())
    assert_true(acquire != wait)
    assert_true(acquire == AcquireDecision.Acquire(cloud.copy(), _offer()))
    assert_true(
        acquire != AcquireDecision.Acquire(ProviderId.new("b"), _offer())
    )
    var other = _offer()
    other.id = "y"
    assert_true(acquire != AcquireDecision.Acquire(cloud.copy(), other^))
    assert_true(wait == AcquireDecision.Wait(Waiting.PoolFull))
    assert_true(wait != AcquireDecision.Wait(Waiting.NoOffer))
    assert_equal(String(wait), "Wait(PoolFull)")
    assert_true(String(acquire).startswith("Acquire { provider: cloud, offer: Offer { id: \"x\""))


def test_a_view_and_an_input_default_to_no_limit() raises:
    """A provider view built with only its id and offers is enabled, not cooling down, not braked, holds no machine and has no share and no purchase order; an input built with only a demand and providers has no allowed types, no price limit, no pool limit and no machine held. Catches a default that bars a provider or limits a pool."""
    var view = ProviderView(ProviderId.new("cloud"), List[Offer]())
    assert_true(view.enabled)
    assert_false(view.cooling_down)
    assert_false(view.braked)
    assert_false(Bool(view.max_machines))
    assert_equal(view.machines, 0)
    assert_equal(len(view.purchase), 0)
    var input = AcquireInput(_demand(), List[ProviderView]())
    assert_false(Bool(input.allowed_instance_types))
    assert_false(Bool(input.max_price_cents_per_hour))
    assert_false(Bool(input.max_machines))
    assert_equal(input.machines, 0)
    assert_equal(len(input.providers), 0)


def main() raises:
    test_pass_two_runs_only_when_nothing_free_or_on_its_way_can_serve()
    test_the_words_of_pass_two_compare_and_write_their_names()
    test_a_decision_is_an_acquire_or_a_wait()
    test_a_view_and_an_input_default_to_no_limit()
    print("test_acquire_gate: PASS")
