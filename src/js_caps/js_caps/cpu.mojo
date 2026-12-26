# =============================================================================
# cpu.mojo: a node's CPU capabilities: architecture, feature set and ISA
# level, parsed from the text the operating system already publishes.
#
# The port of `js_caps::cpu` (crates/js-caps/src/cpu.rs); `ParseError` is in
# parse_error.mojo.
#
# `CpuCaps` holds a node's architecture (`Arch`: `x86_64` or `arm64`, with
# `aarch64` read as `arm64`), every feature it reports (kernel names) and its
# highest ISA level: an x86-64 psABI level (`X86Level`) or an Armv8 version
# (`ArmVersion`). These types are `js_types`', used here unchanged.
#
# What the port does differently from Rust:
#
#   - The feature set is a `TextSet` (the Rust `BTreeSet<String>`).
#   - `str::trim` and `split_whitespace` use Mojo's `strip` and `split`, which
#     read the white space Mojo reads; the cpuinfo text of an operating system
#     holds ASCII white space only.
# =============================================================================

from js_types import Arch, ArmVersion, IsaLevel, X86Level

from ._text import lines, split_once
from .macos import features as _macos_features
from .parse_error import ParseError
from .text_set import TextSet


struct CpuCaps(Copyable, Movable, Equatable):
    """What a node's CPU can do: its architecture, every feature it reports,
    and the highest ISA level those features reach."""

    var _arch: Arch
    var _features: TextSet
    var _level: Optional[IsaLevel]

    def __init__(out self, arch: Arch, var features: TextSet):
        """Capabilities from an architecture and a feature set in kernel
        names. The ISA level is computed from the features."""
        self._arch = arch
        var names = features.to_list()
        var level = Optional[IsaLevel]()
        if arch == Arch.X86_64:
            var top = X86Level.highest(names)
            if top:
                level = Optional[IsaLevel](IsaLevel.X86_64(top.value()))
        else:
            var top = ArmVersion.highest(names)
            if top:
                level = Optional[IsaLevel](IsaLevel.Arm64(top.value()))
        self._features = features^
        self._level = level^

    @staticmethod
    def from_linux_cpuinfo(text: String) raises ParseError -> Self:
        """Parses Linux `/proc/cpuinfo`: x86-64 `flags` lines or arm64
        `Features` lines.

        The kernel's flags already omit features the OS has not enabled, so no
        separate check is needed. Every flag is kept. With more than one
        processor block, the result is the features every processor reports,
        so a heterogeneous machine never claims a feature some of its cores
        lack. Raises `ParseError.NoFeatureLine` when there is no such line and
        `ParseError.MixedArch` when there are both kinds."""
        var arch = Optional[Arch]()
        var common = Optional[TextSet]()
        var all = lines(text)
        for i in range(len(all)):
            var halves = split_once(all[i], ":")
            if not halves:
                continue
            var name = String(halves.value().head.strip())
            var this = Arch.X86_64
            if name == "flags":
                this = Arch.X86_64
            elif name == "Features":
                this = Arch.Arm64
            else:
                continue
            if arch and arch.value() != this:
                raise ParseError.MixedArch()
            arch = Optional[Arch](this)
            var cpu = TextSet()
            var tail = halves.value().tail.copy()
            for piece in tail.split():
                _ = cpu.insert(String(piece))
            if not common:
                common = Optional[TextSet](cpu^)
            else:
                var kept = TextSet()
                var seen = common.value().to_list()
                for j in range(len(seen)):
                    if cpu.contains(seen[j]):
                        _ = kept.insert(seen[j])
                common = Optional[TextSet](kept^)
        if not arch or not common:
            raise ParseError.NoFeatureLine()
        return Self(arch.value(), common.take())

    @staticmethod
    def from_macos_sysctl(text: String) raises ParseError -> Self:
        """Parses `sysctl hw.optional` output from an Apple silicon Mac.

        Every key whose value is 1 is reported: under its own name with the
        `hw.optional.` and `arm.` prefixes removed (`FEAT_AES`,
        `armv8_crc32`), and, where Linux has a hwcap for it, under the kernel
        name too (`aes`), so a request for `cpu.feature=aes` matches a Mac and
        a Linux arm64 node alike. Keys with other values (such as the
        `watchpoint` count) are not features. Raises the `ParseError` of a
        line that is not an entry, of a key given twice and of a text that is
        not from an Apple silicon Mac."""
        return Self(Arch.Arm64, _macos_features(text))

    def arch(self) -> Arch:
        """The node's architecture."""
        return self._arch

    def features(self) -> TextSet:
        """Every feature, sorted."""
        return self._features.copy()

    def has(self, feature: String) -> Bool:
        """Whether the feature is present."""
        return self._features.contains(feature)

    def level(self) -> Optional[IsaLevel]:
        """The highest ISA level, or None if the features do not reach the
        lowest."""
        return self._level.copy()

    def levels(self) -> List[IsaLevel]:
        """Every ISA level the node supports, lowest first: the report's
        `isa_level` list."""
        if self._level:
            return self._level.value().with_lower()
        return List[IsaLevel]()

    def __eq__(self, other: Self) -> Bool:
        if self._arch != other._arch or self._features != other._features:
            return False
        if not self._level and not other._level:
            return True
        if not self._level or not other._level:
            return False
        return self._level.value() == other._level.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)
