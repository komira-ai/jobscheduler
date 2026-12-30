# =============================================================================
# test_verify.mojo: the rule that judges a launched machine's hello against the
# offer it was acquired for.
#
# The port of the Rust tests of crates/js-scaler/tests/verify_hello.rs
# (fewer_accelerators_is_a_mismatch_and_more_is_a_match,
# a_size_within_tolerance_matches,
# the_accelerator_model_is_compared_by_canonical_name,
# an_offer_with_no_accelerator_accepts_any_accelerator,
# a_dimension_the_hello_does_not_state_is_not_judged) and of the two unit tests
# of crates/js-scaler/src/verify.rs
# (a_host_of_another_variant_does_not_match_a_variant_offer,
# each_dimension_has_its_one_spelling).
#
# Catches: a count compared for equality or with a tolerance, an off-by-one at
# the tolerance edge, an overflow near the largest size, raw model strings
# compared, an architecture compared before it is normalised, a hello that
# states no disk judged on it, and a verdict naming only the first failure.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Offer
from js_scaler import HelloDimension, StoredOffer, Verdict, verify_hello
from js_scaler.fixtures import accel, offer
from js_types import Accelerator, Model, accelerator_of

comptime _GIB: UInt64 = 1073741824


def _sized(class_: String, count: UInt32) raises -> Offer:
    """An offer of `count` accelerators spelt `class_`, of 10 cores, 100 GiB of
    memory and 1000 GiB of disk: sizes whose 90 percent is a whole number."""
    var made = offer("gpu_8x", 60)
    made.cpu_millis = 10000
    made.memory_bytes = 100 * _GIB
    made.disk_bytes = 1000 * _GIB
    made.accelerator = accel(class_, count)
    return made^


def _hello_of(of: Offer) -> Offer:
    """The hello of a host of exactly the shape of `of`."""
    var hello = of.copy()
    hello.price_cents_per_hour = Optional[UInt64]()
    return hello^


def _judge(of: Offer, hello: Offer, tolerance: UInt8) -> Verdict:
    return verify_hello(StoredOffer.from_offer(of), hello, tolerance)


def _mismatch(*failed: HelloDimension) -> Verdict:
    var list = List[HelloDimension]()
    for f in failed:
        list.append(f)
    return Verdict.Mismatch(list^)


def test_fewer_accelerators_is_a_mismatch_and_more_is_a_match() raises:
    """(ported) Fewer accelerators mismatch in the count alone, more match, and
    the count takes no tolerance."""
    var of = _sized("nvidia-h100", 8)
    var seven = _hello_of(of)
    seven.accelerator = accel("nvidia-h100", 7)
    var nine = _hello_of(of)
    nine.accelerator = accel("nvidia-h100", 9)
    var eight = _hello_of(of)
    eight.accelerator = accel("nvidia-h100", 8)
    assert_true(_judge(of, seven, 10) == _mismatch(HelloDimension.AcceleratorCount))
    assert_true(_judge(of, seven, 50) == _mismatch(HelloDimension.AcceleratorCount))
    assert_true(_judge(of, eight, 10) == Verdict.Match())
    assert_true(_judge(of, nine, 0) == Verdict.Match())


def test_a_size_within_tolerance_matches() raises:
    """(ported) The tolerance at its edge: 90 percent matches, one unit below
    mismatches in that dimension alone, 0 percent mismatches in all three, and
    the largest sizes neither overflow nor mismatch."""
    var of = _sized("nvidia-h100", 8)
    var edge = _hello_of(of)
    edge.cpu_millis = 9000
    edge.memory_bytes = 90 * _GIB
    edge.disk_bytes = 900 * _GIB
    assert_true(_judge(of, edge, 10) == Verdict.Match())

    var cpu = edge.copy()
    cpu.cpu_millis -= 1
    assert_true(_judge(of, cpu, 10) == _mismatch(HelloDimension.Cpu))
    var memory = edge.copy()
    memory.memory_bytes -= 1
    assert_true(_judge(of, memory, 10) == _mismatch(HelloDimension.Memory))
    var disk = edge.copy()
    disk.disk_bytes -= 1
    assert_true(_judge(of, disk, 10) == _mismatch(HelloDimension.Disk))
    assert_true(
        _judge(of, edge, 0)
        == _mismatch(HelloDimension.Cpu, HelloDimension.Memory, HelloDimension.Disk)
    )
    assert_true(_judge(of, _hello_of(of), 0) == Verdict.Match())

    var most = of.copy()
    most.cpu_millis = UInt64.MAX
    most.memory_bytes = UInt64.MAX
    most.disk_bytes = UInt64.MAX
    assert_true(_judge(most, _hello_of(most), 0) == Verdict.Match())
    assert_true(_judge(most, _hello_of(most), 10) == Verdict.Match())
    var under = _hello_of(most)
    under.cpu_millis = UInt64.MAX - 1
    assert_true(_judge(most, under, 10) == Verdict.Match())
    assert_true(_judge(most, under, 0) == _mismatch(HelloDimension.Cpu))


def test_the_accelerator_model_is_compared_by_canonical_name() raises:
    """(ported) The model is compared by canonical name after alias resolution,
    and the architecture in its one spelling."""
    var alias = String("nvidia-h100-80gb-hbm3")
    var of = _sized(alias, 8)
    var hello = _hello_of(of)
    assert_equal(String(hello.accelerator.value().model.as_str()), "nvidia-h100")
    assert_true(StoredOffer.from_offer(of).gpu_class.value() != "nvidia-h100")
    assert_true(_judge(of, hello, 10) == Verdict.Match())

    var family = _sized("nvidia-h100", 8)
    assert_true(_judge(family, hello, 10) == Verdict.Match())

    var other = hello.copy()
    other.accelerator = accel("nvidia-a100-sxm4-80gb", 8)
    assert_true(_judge(of, other, 10) == _mismatch(HelloDimension.AcceleratorModel))
    assert_true(_judge(family, other, 10) == _mismatch(HelloDimension.AcceleratorModel))

    var arm64 = _sized(alias, 8)
    arm64.arch = String("arm64")
    var aarch64 = _sized(alias, 8)
    aarch64.arch = String("aarch64")
    var x86 = _sized(alias, 8)
    x86.arch = String("x86_64")
    assert_true(_judge(arm64, aarch64, 10) == Verdict.Match())
    assert_true(_judge(aarch64, arm64, 10) == Verdict.Match())
    assert_true(_judge(arm64, x86, 10) == _mismatch(HelloDimension.Architecture))


def test_an_offer_with_no_accelerator_accepts_any_accelerator() raises:
    """(ported) An offer with no accelerator accepts a hello with none, with any
    count and any model; an offer with accelerators is not met by a hello with
    none."""
    var bare = _sized("nvidia-h100", 8)
    bare.accelerator = Optional[Accelerator]()
    var hellos = List[Optional[Accelerator]]()
    hellos.append(Optional[Accelerator]())
    hellos.append(accel("nvidia-h100", 8))
    hellos.append(accel("nvidia-a10", 1))
    for accelerator in hellos:
        var hello = _hello_of(bare)
        hello.accelerator = accelerator.copy()
        assert_true(_judge(bare, hello, 10) == Verdict.Match())
    var of = _sized("nvidia-h100", 8)
    var none = _hello_of(of)
    none.accelerator = Optional[Accelerator]()
    assert_true(
        _judge(of, none, 10)
        == _mismatch(HelloDimension.AcceleratorModel, HelloDimension.AcceleratorCount)
    )


def test_a_dimension_the_hello_does_not_state_is_not_judged() raises:
    """(ported) A hello that states no architecture and no disk is not judged on
    either; one short in every dimension names all six, in their order."""
    var of = _sized("nvidia-h100", 8)
    var silent = _hello_of(of)
    silent.arch = String("")
    silent.disk_bytes = 0
    assert_true(_judge(of, silent, 10) == Verdict.Match())
    var worst = _hello_of(of)
    worst.accelerator = accel("nvidia-a10", 1)
    worst.arch = String("arm64")
    worst.cpu_millis = 1
    worst.memory_bytes = 1
    worst.disk_bytes = 1
    assert_true(
        _judge(of, worst, 10)
        == _mismatch(
            HelloDimension.AcceleratorModel,
            HelloDimension.AcceleratorCount,
            HelloDimension.Architecture,
            HelloDimension.Cpu,
            HelloDimension.Memory,
            HelloDimension.Disk,
        )
    )


def _class_offer(class_: String) raises -> Offer:
    """An offer of eight devices spelt `class_`, with ample CPU and memory."""
    var made = offer("gpu_8x", 1)
    made.zone = Optional[String]()
    made.cpu_millis = 8000
    made.memory_bytes = 64 * _GIB
    made.disk_bytes = 0
    made.accelerator = Optional[Accelerator](
        accelerator_of(Model.parse(class_), 8, Optional[UInt64]())
    )
    return made^


def _matches(stored: StoredOffer, hello: Offer) -> Bool:
    return verify_hello(stored, hello, 10) == Verdict.Match()


def test_a_host_of_another_variant_does_not_match_a_variant_offer() raises:
    """(ported) A host of another variant of the offer's family does not match a
    variant offer, and does when it reports that variant; a host of any variant
    matches a family offer; a host of another family matches neither."""
    var a80 = String("nvidia-a100-sxm4-80gb")
    var a40 = String("nvidia-a100-sxm4-40gb")
    assert_false(_matches(StoredOffer.from_offer(_class_offer(a80)), _class_offer(a40)))
    assert_false(_matches(StoredOffer.from_offer(_class_offer(a40)), _class_offer(a80)))
    assert_true(_matches(StoredOffer.from_offer(_class_offer(a80)), _class_offer(a80)))
    var family = StoredOffer.from_offer(_class_offer("nvidia-a100"))
    assert_true(_matches(family, _class_offer(a40)))
    assert_true(_matches(family, _class_offer(a80)))
    assert_true(
        verify_hello(family, _class_offer("nvidia-h100"), 10)
        == _mismatch(HelloDimension.AcceleratorModel)
    )


def test_each_dimension_has_its_one_spelling() raises:
    """(ported) Each dimension's name as the records file and the status view
    spell it, that `write_to` writes the same, and that the name parses back."""
    var names = List[String]()
    names.append("accelerator_model")
    names.append("accelerator_count")
    names.append("architecture")
    names.append("cpu")
    names.append("memory")
    names.append("disk")
    var all = HelloDimension.all()
    assert_equal(len(all), len(names))
    for i in range(len(all)):
        assert_equal(all[i].name(), names[i])
        assert_equal(String(all[i]), names[i])
        assert_true(HelloDimension.parse(names[i]).value() == all[i])
    assert_false(Bool(HelloDimension.parse("Cpu")))
    assert_equal(all[0].debug_name(), "AcceleratorModel")


def test_a_verdict_writes_as_rust_debug_does() raises:
    """A verdict writes `Match` or `Mismatch([Cpu, Disk])`."""
    assert_equal(String(Verdict.Match()), "Match")
    assert_equal(
        String(_mismatch(HelloDimension.Cpu, HelloDimension.Disk)),
        "Mismatch([Cpu, Disk])",
    )
    assert_true(Verdict.Match().is_match())
    assert_false(_mismatch(HelloDimension.Cpu).is_match())
    assert_true(Verdict.Match() != _mismatch(HelloDimension.Cpu))
    assert_true(_mismatch(HelloDimension.Cpu) != _mismatch(HelloDimension.Disk))


def main() raises:
    test_fewer_accelerators_is_a_mismatch_and_more_is_a_match()
    test_a_size_within_tolerance_matches()
    test_the_accelerator_model_is_compared_by_canonical_name()
    test_an_offer_with_no_accelerator_accepts_any_accelerator()
    test_a_dimension_the_hello_does_not_state_is_not_judged()
    test_a_host_of_another_variant_does_not_match_a_variant_offer()
    test_each_dimension_has_its_one_spelling()
    test_a_verdict_writes_as_rust_debug_does()
    print("test_verify: PASS")
