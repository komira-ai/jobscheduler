# =============================================================================
# gpu.mojo: the translation of Compute Engine's accelerator type names into the
# accelerator vocabulary of js_types, and the accelerators an N1 machine type
# may have attached.
#
# The port of `gpu.rs` of the Rust crate js-provider-gce. A table in code maps
# this cloud's accelerator type name (which carries the memory where one GPU
# has several sizes: `nvidia-tesla-a100` and `nvidia-a100-80gb`) to a spelling
# that the alias table of js_types defines, which resolves to the canonical
# model and, for a variant spelling, its variant facts. A name the table does
# not know passes through as its own spelling (lower case, words joined by
# `-`), so a request that names exactly that spelling still matches it.
# =============================================================================

from js_types import Accelerator, Model, NVIDIA_A100, NVIDIA_B200, accelerator_of

from .model import AcceleratorTypeName, MachineTypeName

# Bytes in a GiB.
comptime _GIB: UInt64 = 1 << 30

# The machine types that take attached accelerators: the N1 general-purpose
# types. The shared-core `f1-micro` and `g1-small` take none and do not start
# with it.
comptime _ATTACHING: StaticString = "n1-"


@fieldwise_init
struct AcceleratorRow(Copyable, Movable):
    """One row of the translation table: the accelerator type name, the
    spelling of the alias table it is, and the memory of one GPU in GiB as
    Compute Engine's GPU machine types page states it."""

    # The accelerator type name the API returns.
    var source: String
    # The spelling the alias table of js_types defines.
    var spelling: String
    # The memory of one GPU, in GiB.
    var memory_gib: UInt64


def accelerator_rows() -> List[AcceleratorRow]:
    """The translation table, in its order: A2 Standard and A2 Ultra (the A100
    family with 40 and 80 GiB), A3 High and A3 Mega (the H100 SXM variant of 80
    GiB), and A4 (the B200 family of 180 GiB)."""
    var rows = List[AcceleratorRow]()
    rows.append(AcceleratorRow(String("nvidia-tesla-a100"), String(NVIDIA_A100), 40))
    rows.append(AcceleratorRow(String("nvidia-a100-80gb"), String(NVIDIA_A100), 80))
    rows.append(AcceleratorRow(String("nvidia-h100-80gb"), String("nvidia-h100-80gb-hbm3"), 80))
    rows.append(AcceleratorRow(String("nvidia-h100-mega-80gb"), String("nvidia-h100-80gb-hbm3"), 80))
    rows.append(AcceleratorRow(String(NVIDIA_B200), String(NVIDIA_B200), 180))
    return rows^


@fieldwise_init
struct AttachRow(Copyable, Movable):
    """One row of the attachment table: an accelerator type name, a number of
    them, and the most vCPUs and memory (GB, which for N1 types is GiB) an N1
    machine type may have with that number."""

    # The accelerator type name.
    var name: String
    # How many are attached.
    var count: UInt32
    # The most vCPUs the machine type may have.
    var max_vcpus: UInt32
    # The most memory the machine type may have, in GB.
    var max_memory_gb: UInt64


def _attach(mut rows: List[AttachRow], name: String, count: UInt32, vcpus: UInt32, memory_gb: UInt64):
    rows.append(AttachRow(name, count, vcpus, memory_gb))


def attach_rows() -> List[AttachRow]:
    """The accelerators an N1 machine type may have attached, as the N1 table
    of the GPU machine types page states them: T4, P4 and V100. The virtual
    workstation forms are not attached by the catalog."""
    var rows = List[AttachRow]()
    _attach(rows, "nvidia-tesla-t4", 1, 48, 312)
    _attach(rows, "nvidia-tesla-t4", 2, 48, 312)
    _attach(rows, "nvidia-tesla-t4", 4, 96, 624)
    _attach(rows, "nvidia-tesla-p4", 1, 24, 156)
    _attach(rows, "nvidia-tesla-p4", 2, 48, 312)
    _attach(rows, "nvidia-tesla-p4", 4, 96, 624)
    _attach(rows, "nvidia-tesla-v100", 1, 12, 78)
    _attach(rows, "nvidia-tesla-v100", 2, 24, 156)
    _attach(rows, "nvidia-tesla-v100", 4, 48, 312)
    _attach(rows, "nvidia-tesla-v100", 8, 96, 624)
    return rows^


struct Translated(Copyable, Movable, Equatable, Writable):
    """What an accelerator type name comes to: `Known` (a name of the table,
    the canonical model of js_types), `Unknown` (a name no row knows, passed
    through as its own spelling) or `Unnamed` (a name with no letter or digit
    to spell a model with)."""

    comptime _KNOWN: Int = 0
    comptime _UNKNOWN: Int = 1
    comptime _UNNAMED: Int = 2

    var _kind: Int
    var _accelerator: Optional[Accelerator]

    def __init__(out self, kind: Int, var accelerator: Optional[Accelerator]):
        self._kind = kind
        self._accelerator = accelerator^

    @staticmethod
    def Known(var accelerator: Accelerator) -> Self:
        """A name of the table, resolved to `accelerator`."""
        return Self(Self._KNOWN, Optional[Accelerator](accelerator^))

    @staticmethod
    def Unknown(var accelerator: Accelerator) -> Self:
        """A name no row knows, passed through as `accelerator`."""
        return Self(Self._UNKNOWN, Optional[Accelerator](accelerator^))

    @staticmethod
    def Unnamed() -> Self:
        """A name with no word to spell a model with."""
        return Self(Self._UNNAMED, Optional[Accelerator]())

    def is_known(self) -> Bool:
        """Whether this is `Known`."""
        return self._kind == Self._KNOWN

    def is_unknown(self) -> Bool:
        """Whether this is `Unknown`."""
        return self._kind == Self._UNKNOWN

    def is_unnamed(self) -> Bool:
        """Whether this is `Unnamed`."""
        return self._kind == Self._UNNAMED

    def accelerator(self) -> Accelerator:
        """The accelerator of a `Known` or `Unknown` value. Calling it on an
        `Unnamed` value answers a zero-count accelerator of no model's family:
        check `is_unnamed()` first."""
        if self._accelerator:
            return self._accelerator.value().copy()
        return accelerator_of(Model(_unchecked="unnamed"), 0, None)

    def __eq__(self, other: Self) -> Bool:
        if self._kind != other._kind:
            return False
        if Bool(self._accelerator) and Bool(other._accelerator):
            return self._accelerator.value() == other._accelerator.value()
        return (not self._accelerator) and (not other._accelerator)

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the kind and, for a name that has one, the model."""
        if self._kind == Self._UNNAMED:
            writer.write("Unnamed")
            return
        if self._kind == Self._KNOWN:
            writer.write("Known(")
        else:
            writer.write("Unknown(")
        writer.write(self.accelerator().model, ")")


def _ascii_alnum(b: UInt8) -> Bool:
    return (b >= 0x30 and b <= 0x39) or (b >= 0x41 and b <= 0x5A) or (b >= 0x61 and b <= 0x7A)


def pass_through(name: AcceleratorTypeName) -> String:
    """The pass-through spelling of an accelerator type name: its words, split
    at every character that is not an ASCII letter or digit, in lower case,
    joined by `-`."""
    var out = List[UInt8]()
    var in_word = False
    for b in name.as_str().as_bytes():
        if _ascii_alnum(b):
            if not in_word and len(out) > 0:
                out.append(0x2D)
            in_word = True
            if b >= 0x41 and b <= 0x5A:
                out.append(b + 32)
            else:
                out.append(b)
        else:
            in_word = False
    return String(unsafe_from_utf8=out)


def translate(name: AcceleratorTypeName, count: UInt32) -> Translated:
    """`count` accelerators of the type `name`, resolved through the alias
    table of js_types: a row's spelling with the row's memory per GPU, or the
    pass-through spelling with no memory (the API states none)."""
    for row in accelerator_rows():
        if row.source == name.as_str():
            try:
                var model = Model.parse(row.spelling)
                return Translated.Known(accelerator_of(model, count, Optional[UInt64](row.memory_gib * _GIB)))
            except:
                # Every row is a spelling `Model.parse` takes; the table's test pins it. A row that
                # is not falls through to the pass-through spelling.
                break
    try:
        var model = Model.parse(pass_through(name))
        return Translated.Unknown(accelerator_of(model, count, None))
    except:
        return Translated.Unnamed()


def attachable_counts(
    machine: MachineTypeName,
    accelerator: AcceleratorTypeName,
    max_per_instance: UInt32,
    vcpus: UInt32,
    memory_mib: UInt64,
) -> List[UInt32]:
    """The numbers of `accelerator` that a machine type `machine` of `vcpus`
    vCPUs and `memory_mib` MiB may have attached, at most `max_per_instance`
    (the zone's `maximumCardsPerInstance`), in rising order: none for a type
    that takes no attached accelerator, or for an accelerator the attachment
    table does not list."""
    var out = List[UInt32]()
    if not machine.as_str().startswith(String(_ATTACHING)):
        return out^
    for row in attach_rows():
        if (
            row.name == accelerator.as_str()
            and row.count <= max_per_instance
            and vcpus <= row.max_vcpus
            and memory_mib <= row.max_memory_gb * 1024
        ):
            out.append(row.count)
    return out^
