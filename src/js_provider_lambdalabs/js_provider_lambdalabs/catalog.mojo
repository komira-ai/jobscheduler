# =============================================================================
# catalog.mojo: the GPU facts of Lambda's instance types, in code: which
# accelerator each type brings, keyed by the instance-type name Lambda's API
# gives (`gpu_1x_a10`, `gpu_8x_h100_sxm5`).
#
# The port of `catalog.rs` of the Rust crate js-provider-lambdalabs. The table
# translates Lambda's spellings, the GPU part of each instance-type name and the
# GPU its description names, to the accelerator vocabulary of `js_types`: the
# canonical family (a constant of the alias table, never a name spelt here), the
# number of devices, the memory of one device, the form factor where Lambda's
# name or description states one, and the NVLink domain of an eight-GPU SXM
# board. Where the alias table knows the variant (the family, memory and form
# factor of an `nvidia-smi` spelling), the accelerator carries that spelling and
# the table's facts. Lambda's free-text `gpu_description` is never parsed.
#
# Configuration only selects among these types (the `[[option]]` allow list and
# the `lambdalabs` kind's `types`); it states no GPU. A type the table does not
# know is never offered; it is added here, in a release. The API's GPU count is
# checked against the table's on every read of the catalog, and a type on which
# they disagree is not offered (the table is stale for it).
#
# Sources: Lambda's published instance-type list (names, GPU, count and memory
# per GPU) and NVIDIA's data sheets (memory and form factor). Lambda's
# `gpu_1x_rtx6000` (a Quadro RTX 6000) and `gpu_1x_gh200` (a Grace Hopper
# superchip, whose `nvidia-smi` spelling and form are not in the alias table)
# are not rows yet.
#
# What differs from the Rust crate: the rows are a list built by `TYPES()` where
# Rust has a constant slice.
# =============================================================================

from js_types import (
    Accelerator,
    FormFactor,
    Interconnect,
    Model,
    NVIDIA_A10,
    NVIDIA_A100,
    NVIDIA_B200,
    NVIDIA_H100,
    NVIDIA_RTX_A6000,
    accelerator_of,
    aliases,
)

# Bytes in a GiB.
comptime _GIB: UInt64 = 1 << 30

# The interconnect kind of devices that share one NVLink switch fabric.
comptime _NVLINK_DOMAIN: StaticString = "nvlink-domain"


def _same_form(a: Optional[FormFactor], b: FormFactor) -> Bool:
    """Whether `a` is the form factor `b`."""
    return Bool(a) and a.value() == b


@fieldwise_init
struct Entry(Copyable, Movable, Equatable):
    """The GPU facts of one Lambda instance type."""

    # Lambda's name for the type.
    var instance_type: String
    # The canonical family, a constant of the alias table.
    var family: String
    # How many devices.
    var count: UInt32
    # The memory of one device, in whole GiB, as Lambda and the data sheet state
    # it.
    var memory_gib: UInt64
    # How the devices are built in; none where Lambda's name and description do
    # not say.
    var form_factor: Optional[FormFactor]
    # The number of devices on one NVLink switch fabric; none where the type has
    # none that Lambda documents.
    var nvlink_domain: Optional[UInt32]

    def __eq__(self, other: Self) -> Bool:
        if (
            self.instance_type != other.instance_type
            or self.family != other.family
            or self.count != other.count
            or self.memory_gib != other.memory_gib
            or Bool(self.form_factor) != Bool(other.form_factor)
            or Bool(self.nvlink_domain) != Bool(other.nvlink_domain)
        ):
            return False
        if self.form_factor and self.form_factor.value() != other.form_factor.value():
            return False
        return not self.nvlink_domain or self.nvlink_domain.value() == other.nvlink_domain.value()

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def spelling(self) -> String:
        """The spelling the accelerator is built from: the alias table's
        spelling of the variant with this family, memory and form factor when it
        has one, else the family."""
        for alias in aliases():
            if (
                alias.family == self.family
                and alias.memory_gib == self.memory_gib
                and _same_form(self.form_factor, alias.form_factor)
            ):
                return alias.spelling.copy()
        return self.family.copy()

    def accelerator(self) -> Optional[Accelerator]:
        """The accelerator of the type: resolved through the alias table from
        `spelling`, with this row's memory, form factor and interconnect where
        the table knows no variant. None only if a row's spelling were not a
        model name, which the package's tests rule out for every row."""
        try:
            var model = Model.parse(self.spelling())
            var accelerator = accelerator_of(model, self.count, Optional[UInt64](self.memory_gib * _GIB))
            if not accelerator.form_factor:
                accelerator.form_factor = self.form_factor
            accelerator.interconnect = None
            if self.nvlink_domain:
                accelerator.interconnect = Optional[Interconnect](
                    Interconnect.new(String(_NVLINK_DOMAIN), self.nvlink_domain.value())
                )
            return Optional[Accelerator](accelerator^)
        except:
            return None


def _row(
    instance_type: String,
    family: StaticString,
    count: UInt32,
    memory_gib: UInt64,
    form_factor: Optional[FormFactor],
    nvlink_domain: Optional[UInt32] = None,
) -> Entry:
    return Entry(instance_type, String(family), count, memory_gib, form_factor, nvlink_domain)


def TYPES() -> List[Entry]:
    """Every Lambda instance type the provider can offer, sorted by name."""
    var pcie = Optional[FormFactor](FormFactor.Pcie)
    var sxm = Optional[FormFactor](FormFactor.Sxm)
    var rows = List[Entry]()
    # "1x A10 (24 GB PCIe)".
    rows.append(_row("gpu_1x_a10", NVIDIA_A10, 1, 24, pcie))
    # "1x A100 (40 GB PCIe)".
    rows.append(_row("gpu_1x_a100", NVIDIA_A100, 1, 40, pcie))
    # "1x A100 (40 GB SXM4)".
    rows.append(_row("gpu_1x_a100_sxm4", NVIDIA_A100, 1, 40, sxm))
    # "1x A6000 (48 GB)": the RTX A6000, a PCIe card.
    rows.append(_row("gpu_1x_a6000", NVIDIA_RTX_A6000, 1, 48, pcie))
    # "1x B200 (180 GB SXM6)".
    rows.append(_row("gpu_1x_b200_sxm6", NVIDIA_B200, 1, 180, sxm))
    # "1x H100 (80 GB PCIe)".
    rows.append(_row("gpu_1x_h100_pcie", NVIDIA_H100, 1, 80, pcie))
    # "1x H100 (80 GB SXM5)".
    rows.append(_row("gpu_1x_h100_sxm5", NVIDIA_H100, 1, 80, sxm))
    # "2x A100 (40 GB)": the form is not one Lambda's name states, so it is left
    # unknown.
    rows.append(_row("gpu_2x_a100", NVIDIA_A100, 2, 40, None))
    # "2x B200 (180 GB SXM6)".
    rows.append(_row("gpu_2x_b200_sxm6", NVIDIA_B200, 2, 180, sxm))
    # "2x H100 (80 GB SXM5)".
    rows.append(_row("gpu_2x_h100_sxm5", NVIDIA_H100, 2, 80, sxm))
    # "4x A100 (40 GB)": as the two-GPU type, the form is left unknown.
    rows.append(_row("gpu_4x_a100", NVIDIA_A100, 4, 40, None))
    # "4x H100 (80 GB SXM5)".
    rows.append(_row("gpu_4x_h100_sxm5", NVIDIA_H100, 4, 80, sxm))
    # "8x A100 (40 GB SXM4)": a whole HGX board, eight GPUs on one NVSwitch
    # fabric.
    rows.append(_row("gpu_8x_a100", NVIDIA_A100, 8, 40, sxm, Optional[UInt32](8)))
    # "8x A100 (80 GB SXM4)".
    rows.append(_row("gpu_8x_a100_80gb_sxm4", NVIDIA_A100, 8, 80, sxm, Optional[UInt32](8)))
    # "8x B200 (180 GB SXM6)".
    rows.append(_row("gpu_8x_b200_sxm6", NVIDIA_B200, 8, 180, sxm, Optional[UInt32](8)))
    # "8x H100 (80 GB SXM5)".
    rows.append(_row("gpu_8x_h100_sxm5", NVIDIA_H100, 8, 80, sxm, Optional[UInt32](8)))
    return rows^


def entry(name: String) -> Optional[Entry]:
    """The row of the instance type `name`, if the table has one."""
    var rows = TYPES()
    var low = 0
    var high = len(rows)
    while low < high:
        var mid = (low + high) // 2
        if rows[mid].instance_type == name:
            return Optional[Entry](rows[mid].copy())
        if rows[mid].instance_type < name:
            low = mid + 1
        else:
            high = mid
    return None
