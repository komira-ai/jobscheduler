# =============================================================================
# test_caps.mojo: what a provider could ever offer (`ProviderCaps`) and how
# many machines it holds and could add (`Capacity`).
#
# The port of the tests of crates/js-elastic/src/caps.rs, with the tests that
# run every function and branch of `ProviderCaps` and `Capacity`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Capacity, Offer, PriceUnit, ProviderCaps
from js_types import Accelerator, ExecMode, Model, accelerator_of


def _offer(os: String, arch: String, class_name: Optional[String]) raises -> Offer:
    var accelerator = Optional[Accelerator]()
    if class_name:
        accelerator = Optional[Accelerator](
            accelerator_of(
                Model.parse(class_name.value()),
                UInt32(1),
                Optional[UInt64](),
            )
        )
    return Offer(
        id="type",
        zone=None,
        cpu_millis=UInt64(1),
        memory_bytes=UInt64(1),
        disk_bytes=UInt64(1),
        accelerator=accelerator^,
        os=os,
        arch=arch,
        isa_level=None,
        exec=ExecMode.Container,
        price_cents_per_hour=None,
        price_unit=PriceUnit.UsCents,
        available=True,
        purchase=None,
        quota=None,
        block=None,
    )


def _gpu(os: String, arch: String, class_name: String) raises -> Offer:
    return _offer(os, arch, Optional[String](class_name))


def _cpu(os: String, arch: String) raises -> Offer:
    return _offer(os, arch, Optional[String]())


def _caps() raises -> ProviderCaps:
    var os: List[String] = ["linux"]
    var arch: List[String] = ["x86_64"]
    var accelerators = List[Model]()
    accelerators.append(Model.parse("nvidia-a100"))
    return ProviderCaps.new(os, arch, accelerators, True, True)


def test_an_offer_is_covered_only_when_each_of_its_strings_is_in_the_sets() raises:
    """An offer is covered when its platform and model are in the sets, a variant by its family, a CPU offer needing no model, and each of the three outside the sets uncovers it alone. Catches a check that skips one of the three."""
    var caps = _caps()
    assert_true(caps.covers(_gpu("linux", "x86_64", "nvidia-a100")))
    assert_true(caps.covers(_gpu("linux", "x86_64", "nvidia-a100-sxm4-80gb")))
    assert_true(caps.covers(_cpu("linux", "x86_64")))
    assert_false(caps.covers(_cpu("macos", "x86_64")))
    assert_false(caps.covers(_cpu("linux", "arm64")))
    assert_false(caps.covers(_gpu("linux", "x86_64", "nvidia-h100")))
    assert_false(ProviderCaps().covers(_cpu("linux", "x86_64")))


def test_a_capacity_compares_by_value() raises:
    """Capacity answers compare by value, an unknown bound included. Catches a comparison that ignores the bound."""
    var known = Capacity(UInt32(2), Optional[UInt32](UInt32(0)))
    assert_equal(known, Capacity(UInt32(2), Optional[UInt32](UInt32(0))))
    assert_true(known != Capacity(UInt32(2), Optional[UInt32]()))
    assert_true(known != Capacity(UInt32(3), Optional[UInt32](UInt32(0))))
    assert_true(known != Capacity(UInt32(2), Optional[UInt32](UInt32(1))))
    assert_true(
        Capacity(UInt32(2), Optional[UInt32]())
        == Capacity(UInt32(2), Optional[UInt32]())
    )


def test_a_capacity_writes_its_supply_and_bound() raises:
    """A capacity writes `supplied` and `can_add`, `Some(n)` for a bound and `None` for none. Catches a text that drops the bound."""
    assert_equal(
        String(Capacity(UInt32(0), Optional[UInt32](UInt32(2)))),
        "Capacity { supplied: 0, can_add: Some(2) }",
    )
    assert_equal(
        String(Capacity(UInt32(7), Optional[UInt32]())),
        "Capacity { supplied: 7, can_add: None }",
    )


def test_new_keeps_each_value_once_and_sorted() raises:
    """`new` sorts each list and keeps each value once, and keeps the two flags. Catches a set that keeps duplicates or insertion order."""
    var os: List[String] = ["macos", "linux", "macos", "linux"]
    var arch: List[String] = ["x86_64", "arm64", "x86_64"]
    var models = List[Model]()
    models.append(Model.parse("nvidia-h100"))
    models.append(Model.parse("nvidia-a100"))
    models.append(Model.parse("nvidia-h100"))
    var caps = ProviderCaps.new(os, arch, models, True, False)
    var want_os: List[String] = ["linux", "macos"]
    var want_arch: List[String] = ["arm64", "x86_64"]
    assert_true(caps.os() == want_os)
    assert_true(caps.arch() == want_arch)
    var got = caps.accelerators()
    assert_equal(len(got), 2)
    assert_equal(got[0].as_str(), "nvidia-a100")
    assert_equal(got[1].as_str(), "nvidia-h100")
    assert_true(caps.whole_host)
    assert_false(caps.host_ports)
    var flipped = ProviderCaps.new(os, arch, models, False, True)
    assert_false(flipped.whole_host)
    assert_true(flipped.host_ports)


def test_the_same_sets_in_any_order_are_equal_caps() raises:
    """Caps built from the same values in another order, with repeats, are equal, and one value more or a flag changed makes them differ. Catches an equality that depends on insertion order."""
    var a_os: List[String] = ["linux", "macos"]
    var b_os: List[String] = ["macos", "linux", "linux"]
    var arch: List[String] = ["x86_64"]
    var none = List[Model]()
    var a = ProviderCaps.new(a_os, arch, none, True, True)
    var b = ProviderCaps.new(b_os, arch, none, True, True)
    assert_true(a == b)
    assert_true(a != ProviderCaps.new(a_os, arch, none, False, True))
    assert_true(a != ProviderCaps.new(a_os, arch, none, True, False))
    var one_os: List[String] = ["linux"]
    assert_true(a != ProviderCaps.new(one_os, arch, none, True, True))
    var other_arch: List[String] = ["arm64"]
    assert_true(a != ProviderCaps.new(a_os, other_arch, none, True, True))
    var models = List[Model]()
    models.append(Model.parse("nvidia-a100"))
    assert_true(a != ProviderCaps.new(a_os, arch, models, True, True))


def test_the_default_caps_are_empty_with_both_flags_false() raises:
    """The default caps hold no os, arch or accelerator and both flags are false. Catches a default that offers something."""
    var caps = ProviderCaps()
    assert_equal(len(caps.os()), 0)
    assert_equal(len(caps.arch()), 0)
    assert_equal(len(caps.accelerators()), 0)
    assert_false(caps.whole_host)
    assert_false(caps.host_ports)
    var empty = ProviderCaps.new(
        List[String](), List[String](), List[Model](), False, False
    )
    assert_true(caps == empty)


def test_caps_write_their_sets_and_flags() raises:
    """Caps write their os, arch, accelerators and flags. Catches a text that hides a set."""
    var text = String(_caps())
    assert_true(text.startswith("ProviderCaps {"))
    assert_true('"linux"' in text)
    assert_true('"x86_64"' in text)
    assert_true("nvidia-a100" in text)
    assert_true("whole_host: true" in text)
    assert_true("host_ports: true" in text)


def test_caps_of_the_same_size_differ_in_one_accelerator_and_write_each() raises:
    """Caps with as many accelerators differ when one differs, are equal when all are, and write every accelerator and every os and arch value, comma separated. Catches an equality that checks the count only or a text that drops a value."""
    var os: List[String] = ["linux", "macos"]
    var arch: List[String] = ["arm64", "x86_64"]
    var a100 = List[Model]()
    a100.append(Model.parse("nvidia-a100"))
    var h100 = List[Model]()
    h100.append(Model.parse("nvidia-h100"))
    var a = ProviderCaps.new(os, arch, a100, True, True)
    assert_true(a != ProviderCaps.new(os, arch, h100, True, True))
    assert_true(a == ProviderCaps.new(os, arch, a100, True, True))
    var both = List[Model]()
    both.append(Model.parse("nvidia-a100"))
    both.append(Model.parse("nvidia-h100"))
    var text = String(ProviderCaps.new(os, arch, both, True, True))
    assert_equal(
        text,
        'ProviderCaps { os: {"linux", "macos"}, arch: {"arm64", "x86_64"},'
        ' accelerators: {"nvidia-a100", "nvidia-h100"}, whole_host: true,'
        " host_ports: true }",
    )


def main() raises:
    test_an_offer_is_covered_only_when_each_of_its_strings_is_in_the_sets()
    test_a_capacity_compares_by_value()
    test_a_capacity_writes_its_supply_and_bound()
    test_new_keeps_each_value_once_and_sorted()
    test_the_same_sets_in_any_order_are_equal_caps()
    test_the_default_caps_are_empty_with_both_flags_false()
    test_caps_write_their_sets_and_flags()
    test_caps_of_the_same_size_differ_in_one_accelerator_and_write_each()
    print("test_caps: PASS")
