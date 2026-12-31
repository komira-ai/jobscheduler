# =============================================================================
# test_gpu.mojo: the translation of Compute Engine's accelerator type names
# into the accelerator vocabulary of js_types, and the accelerators an N1
# machine type may have attached.
#
# The port of the four unit tests of crates/js-provider-gce/src/gpu.rs.
#
# The API these tests assume (js_provider_gce/gpu.mojo):
#   accelerator_rows() -> List[AcceleratorRow]; AcceleratorRow(source: String,
#     spelling: String, memory_gib: UInt64): the five rows of the Rust
#     ACCELERATOR_ROWS table, in its order.
#   attach_rows() -> List[AttachRow]; AttachRow(name: String, count: UInt32,
#     max_vcpus: UInt32, max_memory_gb: UInt64): the ten rows of ATTACH_ROWS.
#   Translated: static constructors Known(accelerator), Unknown(accelerator),
#     Unnamed(); is_known(), is_unknown(), is_unnamed(); accelerator() (the
#     accelerator of a Known or Unknown value); Equatable and Writable.
#   pass_through(name: AcceleratorTypeName) -> String
#   translate(name: AcceleratorTypeName, count: UInt32) -> Translated
#   attachable_counts(machine: MachineTypeName, accelerator: AcceleratorTypeName,
#     max_per_instance: UInt32, vcpus: UInt32, memory_mib: UInt64) -> List[UInt32]
# The translated accelerator is built the way the translation builds it:
# js_types.accelerator_of(Model.parse(spelling), count, memory_gib * 2^30).
# `translate.machine(info, Optional[AttachedAccelerator]) raises Dropped ->
# Machine` is the API of test_translate.mojo (Machine(offer, unknown_accelerator)).
#
# Catches: a table name typed differently from js_types, a row that maps to
# another model, a lost count, memory or variant, a pass-through spelling that
# keeps case or separators, a name with no word that panics instead of being
# unnamed, a vCPU or memory bound read the wrong way, and attachments offered to
# a type that takes none.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Model, accelerator_of, families

from js_provider_gce.gpu import Translated, accelerator_rows, attachable_counts, attach_rows, pass_through, translate
from js_provider_gce.model import (
    AcceleratorTypeName,
    ArchName,
    AttachedAccelerator,
    MachineTypeInfo,
    MachineTypeName,
    Zone,
)
from js_provider_gce.translate import machine


comptime _GIB: UInt64 = 1 << 30


def _name(text: String) -> AcceleratorTypeName:
    return AcceleratorTypeName(text)


def _is_family(name: String) -> Bool:
    for family in families():
        if family.name == name:
            return True
    return False


def test_every_emitted_canonical_name_is_in_the_alias_table() raises:
    """Every row of the table emits a spelling that js_types resolves, through
    `Model.canonical`, to a name its alias table knows (not an unknown name
    passed through) of a family listed in `families()`; the table has five
    rows."""
    var rows = accelerator_rows()
    assert_equal(len(rows), 5)
    for row in rows:
        var resolved = Model.parse(row.spelling).canonical()
        assert_true(resolved.known, row.source + ": " + row.spelling + " is not in the alias table")
        assert_true(_is_family(resolved.model.as_str()), row.source + ": " + row.spelling)


def test_accelerator_names_translate_to_canonical_models() raises:
    """For every row, driven from the table, the row's source name translates
    to the canonical family js_types gives the row's spelling with the variant's
    facts where the spelling is a variant (memory per device and form factor)
    and the row's memory otherwise, the vendor `nvidia` and the count, and a
    machine type built with that accelerator has an offer stating the same
    accelerator and no pass-through name; the two A100 rows give one family of
    40 and 80 GiB and the two H100 rows one variant, and a name the table does
    not list is not known."""
    for row in accelerator_rows():
        var model = Model.parse(row.spelling)
        var resolved = model.canonical()
        var expected = accelerator_of(model, UInt32(4), Optional[UInt64](row.memory_gib * _GIB))
        var got = translate(_name(row.source), UInt32(4))
        assert_true(got.is_known(), row.source)
        assert_true(got == Translated.Known(expected.copy()), row.source)
        assert_true(expected.model == resolved.model, row.source)
        assert_equal(expected.vendor.as_str(), "nvidia", row.source)
        assert_equal(expected.count, UInt32(4), row.source)
        assert_equal(expected.memory_per_device.value(), row.memory_gib * _GIB, row.source)
        if resolved.variant:
            assert_equal(resolved.variant.value().memory_per_device, row.memory_gib * _GIB, row.source)
            assert_true(expected.form_factor.value() == resolved.variant.value().form_factor, row.source)
        else:
            assert_false(Bool(expected.form_factor), row.source)
        var info = MachineTypeInfo(
            name=MachineTypeName("q9-sample-4g"),
            zone=Zone.new("zone-one-a"),
            vcpus=UInt32(48),
            memory_mib=UInt64(1) << 20,
            accelerators=List[AttachedAccelerator](),
            arch=Optional[ArchName](ArchName("X86_64")),
        )
        var attached = AttachedAccelerator(type_name=_name(row.source), count=UInt32(4))
        var made = machine(info, Optional[AttachedAccelerator](attached^))
        assert_true(Bool(made.offer.accelerator), row.source)
        assert_true(made.offer.accelerator.value() == expected, row.source)
        assert_false(Bool(made.unknown_accelerator), row.source)
    var small = translate(_name("nvidia-tesla-a100"), UInt32(8))
    var large = translate(_name("nvidia-a100-80gb"), UInt32(8))
    assert_true(small.is_known())
    assert_true(large.is_known())
    assert_equal(small.accelerator().model.as_str(), "nvidia-a100")
    assert_true(large.accelerator().model == small.accelerator().model)
    assert_equal(small.accelerator().memory_per_device.value(), UInt64(40) * _GIB)
    assert_equal(large.accelerator().memory_per_device.value(), UInt64(80) * _GIB)
    var high = translate(_name("nvidia-h100-80gb"), UInt32(8))
    var mega = translate(_name("nvidia-h100-mega-80gb"), UInt32(8))
    assert_true(high == mega)
    assert_equal(high.accelerator().model.as_str(), "nvidia-h100")
    assert_equal(high.accelerator().variant.value().as_str(), "nvidia-h100-80gb-hbm3")
    var other = translate(_name("nvidia-l4"), UInt32(8))
    assert_false(other.is_known())
    assert_true(other.is_unknown())


def test_the_pass_through_spelling_is_the_lower_case_dash_form() raises:
    """The pass-through spelling is the name's words, split at anything that is
    not an ASCII letter or digit, in lower case and joined by single dashes; a
    name with no word is unnamed (not an error), and a name with words but no
    table row is unknown with its spelling as the model and no memory."""
    assert_equal(pass_through(_name("nvidia-tesla-t4")), "nvidia-tesla-t4")
    assert_equal(pass_through(_name("NVIDIA_L4  vws")), "nvidia-l4-vws")
    assert_equal(pass_through(_name("-nvidia--gb300-")), "nvidia-gb300")
    assert_equal(pass_through(_name("--")), "")
    assert_true(translate(_name("--"), UInt32(1)) == Translated.Unnamed())
    assert_true(translate(_name(""), UInt32(1)) == Translated.Unnamed())
    assert_true(translate(_name("--"), UInt32(1)).is_unnamed())
    var unknown = translate(_name("NVIDIA_L4  vws"), UInt32(2))
    assert_true(unknown.is_unknown())
    assert_equal(unknown.accelerator().model.as_str(), "nvidia-l4-vws")
    assert_equal(unknown.accelerator().count, UInt32(2))
    assert_false(Bool(unknown.accelerator().memory_per_device))


def _counts(
    machine_type: String, accelerator: String, max_per_instance: UInt32, vcpus: UInt32, memory_mib: UInt64
) -> List[UInt32]:
    return attachable_counts(MachineTypeName(machine_type), _name(accelerator), max_per_instance, vcpus, memory_mib)


def _is(got: List[UInt32], *want: Int) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(want)):
        if Int(got[i]) != want[i]:
            return False
    return True


def test_n1_types_take_the_documented_numbers_of_each_accelerator() raises:
    """The numbers of an accelerator an N1 machine type may have attached are
    the table's numbers for that accelerator, cut by the zone's maximum per
    instance, the machine's vCPUs and its memory, in rising order; none for a
    type that is not N1, for an accelerator the table does not list, or where
    the zone allows none."""
    assert_equal(len(attach_rows()), 10)
    var t4 = "nvidia-tesla-t4"
    var v100 = "nvidia-tesla-v100"
    assert_true(_is(_counts("n1-standard-8", t4, 4, 8, 30 * 1024), 1, 2, 4))
    assert_true(_is(_counts("n1-standard-8", t4, 2, 8, 30 * 1024), 1, 2))
    assert_true(_is(_counts("n1-standard-64", t4, 4, 64, 240 * 1024), 4))
    assert_true(_is(_counts("n1-highmem-32", t4, 4, 32, 400 * 1024), 4))
    assert_true(_is(_counts("n1-standard-16", v100, 8, 16, 60 * 1024), 2, 4, 8))
    assert_true(_is(_counts("n1-standard-96", v100, 8, 96, 360 * 1024), 8))
    assert_true(_is(_counts("n1-standard-4", "nvidia-tesla-p4", 4, 4, 15 * 1024), 1, 2, 4))
    assert_equal(len(_counts("n2-standard-8", t4, 4, 8, 32 * 1024)), 0)
    assert_equal(len(_counts("n1-standard-8", "nvidia-l4", 8, 8, 30 * 1024)), 0)
    assert_equal(len(_counts("n1-standard-8", t4, 0, 8, 30 * 1024)), 0)
    # The shared-core types take none.
    assert_equal(len(_counts("f1-micro", t4, 4, 1, 600)), 0)
    assert_equal(len(_counts("g1-small", t4, 4, 1, 1700)), 0)
    # The edges of one row: 48 vCPUs and 312 GB are the most a T4 takes with 1.
    assert_true(_is(_counts("n1-standard-8", t4, 1, 48, 312 * 1024), 1))
    assert_equal(len(_counts("n1-standard-8", t4, 1, 49, 312 * 1024)), 0)
    assert_equal(len(_counts("n1-standard-8", t4, 1, 48, 312 * 1024 + 1)), 0)


def main() raises:
    test_every_emitted_canonical_name_is_in_the_alias_table()
    test_accelerator_names_translate_to_canonical_models()
    test_the_pass_through_spelling_is_the_lower_case_dash_form()
    test_n1_types_take_the_documented_numbers_of_each_accelerator()
    print("test_gpu: PASS")
