# =============================================================================
# gpu.mojo: the translation of EC2's GPU names into the accelerator vocabulary
# of js_types. A table in code maps this cloud's source spelling (`GpuInfo`
# `Manufacturer` and `Name`, with the memory per GPU to pick the variant where
# one family has several) to a variant spelling that the alias table of
# js_types defines, which resolves to the canonical model and its variant
# facts. This package defines no canonical name. A spelling the table does not
# know passes through as its own spelling (`manufacturer-name`, lower case,
# words joined by `-`), so a request that names exactly that spelling still
# matches it.
#
# The port of `gpu.rs` of the Rust crate js-provider-ec2.
# =============================================================================

from js_types import Accelerator, Model, accelerator_of

from .model import GpuInfo

comptime _MIB: UInt64 = 1 << 20
comptime _MAX: UInt64 = ~UInt64(0)


@fieldwise_init
struct GpuRow(Copyable, Movable):
    """One row of the table: a GPU as the cloud names it, and the spelling of
    the variant it is."""

    # `GpuInfo` `Manufacturer`, compared without regard to case.
    var manufacturer: String
    # `GpuInfo` `Name`, compared without regard to case.
    var name: String
    # `GpuInfo` `MemoryInfo/SizeInMiB` per GPU.
    var memory_mib: UInt64
    # The variant spelling the alias table of js_types defines.
    var spelling: String


def gpu_rows() -> List[GpuRow]:
    """The table. p4d.24xlarge has "8 x NVIDIA A100 GPU" of 40 GiB each (SXM4
    modules), p4de.24xlarge the same GPU with 80 GiB, p5.48xlarge and
    p5.4xlarge "NVIDIA H100 GPU" of 80 GiB each (SXM5 modules with HBM3); the
    cloud answers the memory in MiB."""
    var rows = List[GpuRow]()
    rows.append(GpuRow("NVIDIA", "A100", 40 * 1024, "nvidia-a100-sxm4-40gb"))
    rows.append(GpuRow("NVIDIA", "A100", 80 * 1024, "nvidia-a100-sxm4-80gb"))
    rows.append(GpuRow("NVIDIA", "H100", 80 * 1024, "nvidia-h100-80gb-hbm3"))
    return rows^


struct Gpus(Copyable, Movable, Equatable, Writable):
    """What an instance type's GPUs translate to: `NoGpu` (it has none),
    `Known` (a row of the table matched), `Unknown` (the spelling passed
    through) or `Unnamed` (the maker and the name have no word to spell
    with)."""

    # 0 none, 1 known, 2 unknown, 3 unnamed.
    var _v: Int
    # The accelerator, for `Known` and `Unknown`.
    var accelerator: Optional[Accelerator]

    def __init__(out self, v: Int, var accelerator: Optional[Accelerator]):
        self._v = v
        self.accelerator = accelerator^

    @staticmethod
    def NoGpu() -> Self:
        """The type has no GPU."""
        return Self(0, Optional[Accelerator]())

    @staticmethod
    def Known(var accelerator: Accelerator) -> Self:
        """A row of the table matched."""
        return Self(1, Optional[Accelerator](accelerator^))

    @staticmethod
    def Unknown(var accelerator: Accelerator) -> Self:
        """No row matched; the GPU passes through as its own spelling."""
        return Self(2, Optional[Accelerator](accelerator^))

    @staticmethod
    def Unnamed() -> Self:
        """The GPU's maker and name have no word to spell a model with."""
        return Self(3, Optional[Accelerator]())

    def __eq__(self, other: Self) -> Bool:
        if self._v != other._v:
            return False
        if self._v == 1 or self._v == 2:
            return self.accelerator.value() == other.accelerator.value()
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name."""
        var names: List[String] = ["NoGpu", "Known", "Unknown", "Unnamed"]
        writer.write(names[self._v])


def _words(text: String) -> List[String]:
    """The runs of ASCII letters and digits of `text`, in lower case."""
    var out = List[String]()
    var run = List[UInt8]()
    for b in text.as_bytes():
        var upper = b >= 0x41 and b <= 0x5A
        if upper or (b >= 0x61 and b <= 0x7A) or (b >= 0x30 and b <= 0x39):
            run.append(b + 0x20 if upper else b)
        elif len(run) > 0:
            out.append(String(unsafe_from_utf8=Span(run)))
            run = List[UInt8]()
    if len(run) > 0:
        out.append(String(unsafe_from_utf8=Span(run)))
    return out^


def pass_through(manufacturer: String, name: String) -> String:
    """The spelling of a GPU no row knows: the words of the manufacturer and
    the name (split at anything that is not a letter or digit, lower case),
    the manufacturer first unless the name already begins with its words,
    joined by single `-`."""
    var vendor = _words(manufacturer)
    var named = _words(name)
    var starts = len(vendor) <= len(named)
    if starts:
        for i in range(len(vendor)):
            if vendor[i] != named[i]:
                starts = False
                break
    var spelled = List[String]()
    if not starts:
        spelled.extend(vendor^)
    spelled.extend(named^)
    var out = String("")
    for i in range(len(spelled)):
        if i > 0:
            out += "-"
        out += spelled[i]
    return out^


def _same_text(a: String, b: String) -> Bool:
    """Whether `a` and `b` are the same without regard to ASCII case."""
    return _lower(a) == _lower(b)


def _lower(text: String) -> String:
    var out = List[UInt8]()
    for b in text.as_bytes():
        out.append(b + 0x20 if b >= 0x41 and b <= 0x5A else b)
    return String(unsafe_from_utf8=Span(out))


def _row_for(gpu: GpuInfo) -> Optional[String]:
    """The variant spelling of the row `gpu` matches on all three keys."""
    for row in gpu_rows():
        if (
            _same_text(gpu.manufacturer, row.manufacturer)
            and _same_text(gpu.name, row.name)
            and gpu.memory_mib == row.memory_mib
        ):
            return Optional[String](row.spelling)
    return Optional[String]()


def translate(gpus: List[GpuInfo]) -> Gpus:
    """What the GPUs of an instance type are: the first entry of the list is
    the one read. A row of the table gives `Known`; any other GPU passes
    through as its own spelling (`Unknown`), and one whose spelling is empty
    is `Unnamed`."""
    if len(gpus) == 0:
        return Gpus.NoGpu()
    var gpu = gpus[0].copy()
    var measured = Optional[UInt64](_MAX if gpu.memory_mib > _MAX // _MIB else gpu.memory_mib * _MIB)
    var spelling = _row_for(gpu)
    if spelling:
        try:
            return Gpus.Known(accelerator_of(Model.parse(spelling.value()), gpu.count, measured))
        except:
            # Every row is a spelling `Model.parse` takes (the table test pins
            # it), so this is not reached; the GPU is then read as unknown.
            pass
    try:
        return Gpus.Unknown(accelerator_of(Model.parse(pass_through(gpu.manufacturer, gpu.name)), gpu.count, measured))
    except:
        return Gpus.Unnamed()

