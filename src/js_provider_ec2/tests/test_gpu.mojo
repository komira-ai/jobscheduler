# =============================================================================
# test_gpu.mojo: the translation of EC2's GPU names into the accelerator
# vocabulary of js_types.
#
# The port of the four unit tests of crates/js-provider-ec2/src/gpu.rs. The last
# part of gpu_names_translate_to_canonical_models, which builds an instance type
# and checks the offer `translate::machine` makes of it, is part of the tests of
# the translation (test_translate.mojo), not of this file.
#
# The API these tests assume (js_provider_ec2/gpu.mojo, model.mojo):
#   gpu_rows() -> List[GpuRow]; GpuRow(manufacturer, name, memory_mib: UInt64,
#     spelling): the three rows of the Rust GPU_ROWS table, in its order.
#   pass_through(manufacturer: String, name: String) -> String
#   translate(gpus: List[GpuInfo]) -> Gpus; Gpus static constructors NoGpu(),
#     Known(accelerator), Unknown(accelerator), Unnamed(); Equatable and Writable.
#   GpuInfo(name, manufacturer, count: UInt32, memory_mib: UInt64) in model.mojo.
# The accelerator of a spelling is built the way the translation builds it:
# js_types.accelerator_of(Model.parse(spelling), count, memory_mib * 2^20).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import Accelerator, FormFactor, Model, accelerator_of, families

from js_provider_ec2.gpu import Gpus, gpu_rows, pass_through, translate
from js_provider_ec2.model import GpuInfo


comptime _MIB: UInt64 = 1 << 20


def _gpu(manufacturer: String, name: String, count: UInt32, memory_mib: UInt64) -> GpuInfo:
    return GpuInfo(name=name, manufacturer=manufacturer, count=count, memory_mib=memory_mib)


def _one(source: GpuInfo) -> List[GpuInfo]:
    var out = List[GpuInfo]()
    out.append(source.copy())
    return out^


def _known(spelling: String, count: UInt32, memory_mib: UInt64) raises -> Accelerator:
    """The accelerators of `count` GPUs of the table spelling `spelling`, as
    the translation builds them."""
    return accelerator_of(Model.parse(spelling), count, Optional[UInt64](memory_mib * _MIB))


def _is_family(name: String) -> Bool:
    for family in families():
        if family.name == name:
            return True
    return False


def test_every_emitted_canonical_name_is_in_the_alias_table() raises:
    """Every row of the table emits a canonical name js_types defines: its
    spelling resolves, through `Model.canonical`, to a variant the alias table
    knows (not an unknown name passed through) of a family listed in
    `families()`. It catches a name typed differently from js_types, or a row
    added for a model js_types does not define."""
    var rows = gpu_rows()
    assert_equal(len(rows), 3)
    for row in rows:
        var resolved = Model.parse(row.spelling).canonical()
        assert_true(resolved.known, row.spelling + " is not in the alias table")
        assert_true(Bool(resolved.variant), row.spelling + " names no variant")
        assert_true(_is_family(resolved.model.as_str()), row.spelling)


def test_gpu_names_translate_to_canonical_models() raises:
    """For every row of the table, the row's own source spelling translates to
    the canonical family js_types gives its spelling, with that variant's facts
    (memory per device and form factor), the vendor `nvidia` and the count; the
    two A100 rows give one family and two variants, 40 and 80 GiB. It catches a
    row that maps to another model, a lost count or memory, or a lost
    variant."""
    for row in gpu_rows():
        var resolved = Model.parse(row.spelling).canonical()
        var variant = resolved.variant.value().copy()
        assert_equal(variant.memory_per_device, row.memory_mib * _MIB, row.spelling)
        var source = _gpu(row.manufacturer, row.name, 4, row.memory_mib)
        var accelerator = _known(row.spelling, 4, row.memory_mib)
        assert_true(translate(_one(source)) == Gpus.Known(accelerator.copy()), row.spelling)
        assert_true(accelerator.model == resolved.model)
        assert_equal(accelerator.variant.value().as_str(), row.spelling)
        assert_equal(accelerator.vendor.as_str(), "nvidia")
        assert_equal(accelerator.count, UInt32(4))
        assert_equal(accelerator.memory_per_device.value(), row.memory_mib * _MIB)
        assert_true(accelerator.form_factor.value() == variant.form_factor)
    var small_source = _gpu("nvidia", "a100", 8, 40960)
    var large_source = _gpu("nvidia", "a100", 8, 81920)
    var small = _known("nvidia-a100-sxm4-40gb", 8, 40960)
    var large = _known("nvidia-a100-sxm4-80gb", 8, 81920)
    assert_true(translate(_one(small_source)) == Gpus.Known(small.copy()))
    assert_true(translate(_one(large_source)) == Gpus.Known(large.copy()))
    assert_equal(small.model.as_str(), "nvidia-a100")
    assert_true(large.model == small.model)
    assert_equal(small.memory_per_device.value(), UInt64(40) << 30)
    assert_equal(large.memory_per_device.value(), UInt64(80) << 30)
    assert_true(small.variant.value() != large.variant.value())
    assert_true(small.form_factor.value() == FormFactor.Sxm)


def _unknown(source: GpuInfo, spelling: String) raises -> Accelerator:
    var accelerator = accelerator_of(
        Model.parse(spelling), source.count, Optional[UInt64](source.memory_mib * _MIB)
    )
    assert_true(translate(_one(source)) == Gpus.Unknown(accelerator.copy()), spelling)
    return accelerator^


def test_a_gpu_that_misses_a_row_on_any_key_passes_through() raises:
    """A GPU a row does not match on any one of its three keys passes through
    as its own spelling with the memory the cloud states: another
    manufacturer, another name, and an A100 of a memory no row has (which
    spells the family name itself, and so resolves to the family with no
    variant)."""
    var other_maker = _unknown(_gpu("Habana", "A100", 1, 40960), "habana-a100")
    assert_equal(other_maker.vendor.as_str(), "habana")
    var other_name = _unknown(_gpu("NVIDIA", "L40S", 4, 45776), "nvidia-l40s")
    assert_equal(other_name.memory_per_device.value(), UInt64(45776) * _MIB)
    var other_size = _unknown(_gpu("NVIDIA", "A100", 8, 40536), "nvidia-a100")
    assert_equal(other_size.model.as_str(), "nvidia-a100")
    assert_false(Bool(other_size.variant))
    assert_equal(other_size.memory_per_device.value(), UInt64(40536) * _MIB)


def test_the_pass_through_spelling_is_the_lower_case_dash_form() raises:
    """The pass-through spelling is made of words split at anything that is
    not a letter or digit, lower case, joined by single `-`, the manufacturer
    first unless the name already begins with it, and no manufacturer when it
    has no word; a type with no GPU has none, a GPU whose name and maker have
    no word is unnamed (not a failure), and the first entry of the list is the
    one read."""
    assert_equal(pass_through("NVIDIA", "GB300"), "nvidia-gb300")
    assert_equal(pass_through("NVIDIA", "NVIDIA GB300"), "nvidia-gb300")
    assert_equal(pass_through("AMD", "Radeon Pro V520"), "amd-radeon-pro-v520")
    assert_equal(pass_through("Habana", "Gaudi HL-205"), "habana-gaudi-hl-205")
    assert_equal(pass_through("", "T4g"), "t4g")
    assert_equal(pass_through("NVIDIA", "RTX  PRO--6000"), "nvidia-rtx-pro-6000")
    assert_true(translate(List[GpuInfo]()) == Gpus.NoGpu())
    assert_true(translate(_one(_gpu("—", "", 1, 1))) == Gpus.Unnamed())
    var two = List[GpuInfo]()
    two.append(_gpu("NVIDIA", "T4", 1, 16384))
    two.append(_gpu("NVIDIA", "M60", 2, 8192))
    var t4 = accelerator_of(Model.parse("nvidia-t4"), 1, Optional[UInt64](UInt64(16384) * _MIB))
    assert_true(translate(two) == Gpus.Unknown(t4.copy()))


def main() raises:
    test_every_emitted_canonical_name_is_in_the_alias_table()
    test_gpu_names_translate_to_canonical_models()
    test_a_gpu_that_misses_a_row_on_any_key_passes_through()
    test_the_pass_through_spelling_is_the_lower_case_dash_form()
    print("test_gpu: PASS")
