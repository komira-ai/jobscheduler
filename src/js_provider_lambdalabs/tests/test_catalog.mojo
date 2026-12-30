# =============================================================================
# test_catalog.mojo: the GPU facts of Lambda's instance types, in code.
#
# The port of the five tests of crates/js-provider-lambdalabs/src/
# catalog_tests.rs, plus two tests of the shape the binary search relies on
# (sixteen rows, sorted by name). The Rust table is a `const` slice; here
# `TYPES()` builds the rows as a list. An `Entry` has the fields
# `instance_type`, `family`, `count: UInt32`, `memory_gib: UInt64`,
# `form_factor: Optional[FormFactor]` and `nvlink_domain: Optional[UInt32]`,
# and the methods `spelling()` and `accelerator() -> Optional[Accelerator]`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    FormFactor,
    Interconnect,
    Model,
    NVIDIA_A10,
    NVIDIA_A100,
    Vendor,
    families,
)

from js_provider_lambdalabs.catalog import TYPES, entry

comptime _GIB: UInt64 = 1 << 30


def _form_eq(a: Optional[FormFactor], b: Optional[FormFactor]) -> Bool:
    if a and b:
        return a.value() == b.value()
    return (not a) and (not b)


def test_the_table_has_sixteen_rows() raises:
    """The table holds the sixteen instance types of the Rust table, from
    `gpu_1x_a10` to `gpu_8x_h100_sxm5`."""
    var rows = TYPES()
    assert_equal(len(rows), 16)
    assert_equal(rows[0].instance_type, "gpu_1x_a10")
    assert_equal(rows[15].instance_type, "gpu_8x_h100_sxm5")


def test_every_emitted_canonical_name_is_in_the_alias_table() raises:
    """Every row's accelerator names a canonical model the alias table
    defines (`Model.canonical` knows it as a family) with the row's count and
    family, from the vendor NVIDIA. A row with a family the alias table does
    not define would offer a model no request and no agent hello resolves
    to."""
    for row in TYPES():
        var made = row.accelerator()
        assert_true(Bool(made), row.instance_type)
        var accelerator = made.value().copy()
        var resolved = accelerator.model.canonical()
        assert_true(resolved.known, row.instance_type + ": " + String(accelerator.model))
        assert_true(resolved.model == accelerator.model, row.instance_type)
        assert_equal(accelerator.model.as_str(), row.family, row.instance_type)
        var in_table = False
        for family in families():
            if family.name == row.family:
                in_table = True
        assert_true(in_table, row.instance_type)
        assert_equal(accelerator.count, row.count, row.instance_type)
        assert_equal(accelerator.vendor.as_str(), String(Vendor.NVIDIA))


def test_the_table_is_sorted_by_name() raises:
    """The names are in strictly increasing order, none twice: the binary
    search of `entry` relies on it."""
    var rows = TYPES()
    for i in range(1, len(rows)):
        assert_true(rows[i - 1].instance_type < rows[i].instance_type, rows[i].instance_type)


def test_every_row_is_found_by_its_name_and_no_other_name_is() raises:
    """Every row is found by its name; a name the table does not hold, a
    prefix of one it holds, a longer name and the empty name find nothing."""
    for row in TYPES():
        var found = entry(row.instance_type)
        assert_true(Bool(found), row.instance_type)
        assert_equal(found.value().instance_type, row.instance_type)
        assert_equal(found.value().count, row.count)
    var missing: List[String] = ["gpu_1x_rtx6000", "gpu_1x_a1", "gpu_8x_h100_sxm5x", ""]
    for name in missing:
        assert_false(Bool(entry(name)), name)


def test_a_known_variant_carries_its_spelling_and_the_nvlink_domain() raises:
    """The 8x A100 80 GB SXM4 type carries the `nvidia-smi` spelling of that
    variant, the table's memory and form factor, and an NVLink domain of 8: a
    row whose memory or form factor disagreed with the alias table would miss
    the variant."""
    var accelerator = entry("gpu_8x_a100_80gb_sxm4").value().accelerator().value().copy()
    assert_equal(accelerator.model.as_str(), String(NVIDIA_A100))
    assert_true(Bool(accelerator.variant))
    assert_equal(accelerator.variant.value().as_str(), "nvidia-a100-sxm4-80gb")
    assert_equal(accelerator.count, 8)
    assert_equal(accelerator.memory_per_device.value(), 80 * _GIB)
    assert_true(accelerator.form_factor.value() == FormFactor.Sxm)
    assert_true(accelerator.interconnect.value() == Interconnect.parse("nvlink-domain>=8"))


def test_a_family_only_type_carries_the_rows_memory_and_form() raises:
    """The 1x A10 type is the family, one device, the row's 24 GiB and PCIe,
    with no interconnect; the 2x A100 type, whose form no name states, keeps
    its 40 GiB and has no variant and no form factor."""
    var accelerator = entry("gpu_1x_a10").value().accelerator().value().copy()
    assert_equal(accelerator.model.as_str(), String(NVIDIA_A10))
    assert_false(Bool(accelerator.variant))
    assert_equal(accelerator.count, 1)
    assert_equal(accelerator.memory_per_device.value(), 24 * _GIB)
    assert_true(accelerator.form_factor.value() == FormFactor.Pcie)
    assert_false(Bool(accelerator.interconnect))
    var unknown_form = entry("gpu_2x_a100").value().accelerator().value().copy()
    assert_false(Bool(unknown_form.variant))
    assert_false(Bool(unknown_form.form_factor))
    assert_equal(unknown_form.memory_per_device.value(), 40 * _GIB)


def test_each_variant_row_resolves_to_its_own_variant() raises:
    """Each row the alias table knows a variant for keeps the table's memory
    and form factor, and its spelling is the variant of its own family: the
    PCIe and SXM forms of the 40 GB A100 and of the H100 are told apart, and a
    row with no variant spells its family. Every row's accelerator carries the
    row's memory, form factor and NVLink domain."""
    assert_equal(entry("gpu_1x_a100").value().spelling(), "nvidia-a100-pcie-40gb")
    assert_equal(entry("gpu_1x_a100_sxm4").value().spelling(), "nvidia-a100-sxm4-40gb")
    assert_equal(entry("gpu_8x_a100").value().spelling(), "nvidia-a100-sxm4-40gb")
    assert_equal(entry("gpu_1x_h100_pcie").value().spelling(), "nvidia-h100-pcie")
    assert_equal(entry("gpu_8x_h100_sxm5").value().spelling(), "nvidia-h100-80gb-hbm3")
    assert_equal(entry("gpu_4x_a100").value().spelling(), String(NVIDIA_A100))
    for row in TYPES():
        var accelerator = row.accelerator().value().copy()
        var variant = Model.parse(row.spelling()).canonical().variant.copy()
        if variant:
            assert_equal(variant.value().memory_per_device, row.memory_gib * _GIB, row.instance_type)
            assert_true(_form_eq(Optional[FormFactor](variant.value().form_factor), row.form_factor), row.instance_type)
        assert_equal(accelerator.memory_per_device.value(), row.memory_gib * _GIB, row.instance_type)
        assert_true(_form_eq(accelerator.form_factor, row.form_factor), row.instance_type)
        if row.nvlink_domain:
            assert_equal(accelerator.interconnect.value().size(), row.nvlink_domain.value(), row.instance_type)
        else:
            assert_false(Bool(accelerator.interconnect), row.instance_type)


def main() raises:
    test_the_table_has_sixteen_rows()
    test_every_emitted_canonical_name_is_in_the_alias_table()
    test_the_table_is_sorted_by_name()
    test_every_row_is_found_by_its_name_and_no_other_name_is()
    test_a_known_variant_carries_its_spelling_and_the_nvlink_domain()
    test_a_family_only_type_carries_the_rows_memory_and_form()
    test_each_variant_row_resolves_to_its_own_variant()
    print("test_catalog: PASS")
