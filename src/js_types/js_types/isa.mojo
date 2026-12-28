# =============================================================================
# isa.mojo: the CPU vocabulary a request, an offer and a hello share: the
# architecture (`Arch`, with `normalise_arch` for text that may name one this
# package does not know) and the instruction-set level (`IsaLevel`): the
# x86-64 psABI microarchitecture levels and the Armv8 architecture versions,
# each computed from a feature set in kernel names.
#
# The port of `js_types::isa` (crates/js-types/src/isa.rs).
#
# `arm64` is the one spelling of 64-bit Arm. `aarch64`, the name Rust and Linux
# give it, is accepted wherever an architecture is parsed and becomes `arm64`.
#
# Levels are ordered within a family and cumulative: a node at `x86-64-v4` also
# supports v1 to v3. The two families are never compared with each other.
#
# What the port does differently from Rust:
#
#   - The serde forms of `Arch` are its text form: `Arch.name` writes the wire
#     name and `Arch.parse` reads it, the alias `aarch64` included.
#   - A feature set is a `List[String]` that is only asked `contains`.
#   - `IsaLevel` is a struct with a tag and one field per family (`x86` for
#     `X86_64`, `arm` for `Arm64`), each meaningful only for its variant.
#   - `IsaLevel.highest_listed` ignores the white space `String.strip` strips
#     around a name (Rust's `trim` strips the Unicode white space).
# =============================================================================

from ._debug import debug_quoted

# The canonical name of 64-bit Arm.
comptime _ARM64: StaticString = "arm64"
# The name of 64-bit Arm that Rust (`std::env::consts::ARCH`) and Linux use,
# accepted as an alias of `_ARM64`.
comptime _AARCH64: StaticString = "aarch64"


def normalise_arch(arch: String) -> String:
    """`arch` in the one spelling: `aarch64` becomes `arm64`, and every other
    text, a name this package does not know and the empty text included, is
    returned as it is, so a host that reports an architecture no release knows
    is not turned into another one."""
    if arch == String(_AARCH64):
        return String(_ARM64)
    return arch.copy()


@fieldwise_init
struct UnknownArch(Copyable, Movable, Equatable, Writable):
    """A string that names no architecture this package knows; `value` is the
    text as it was sent."""

    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes `unknown architecture "<text>"`."""
        writer.write("unknown architecture ", debug_quoted(self.value))


struct Arch(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """A CPU architecture. On the wire it is its `name`, and `aarch64` reads
    as `Arch.Arm64` (`Arch.parse`); any other text is refused."""

    var _v: UInt8

    # 64-bit x86: `x86_64`.
    comptime X86_64 = Arch(0)
    # 64-bit Arm: `arm64` (`aarch64` is read as it).
    comptime Arm64 = Arch(1)

    def __init__(out self, v: UInt8):
        self._v = v

    def name(self) -> String:
        """The canonical name: `x86_64` or `arm64`."""
        if self._v == 0:
            return String("x86_64")
        return String(_ARM64)

    @staticmethod
    def parse(text: String) raises UnknownArch -> Self:
        """`x86_64`, `arm64`, or the alias `aarch64` (read as `arm64`)."""
        var canonical = normalise_arch(text)
        if canonical == "x86_64":
            return Self.X86_64
        if canonical == String(_ARM64):
            return Self.Arm64
        raise UnknownArch(text.copy())

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the canonical name."""
        writer.write(self.name())


struct X86Level(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """An x86-64 microarchitecture level, as defined by the x86-64 psABI.
    Written as its variant name (`V3`); `name` is the psABI name."""

    var _v: UInt8

    # `x86-64-v1`: the baseline (CMOV, CX8, SSE2, ...).
    comptime V1 = X86Level(0)
    # `x86-64-v2`: adds SSE3 to SSE4.2, POPCNT and CX16.
    comptime V2 = X86Level(1)
    # `x86-64-v3`: adds AVX, AVX2, BMI1, BMI2, FMA and MOVBE.
    comptime V3 = X86Level(2)
    # `x86-64-v4`: adds AVX-512 F, BW, CD, DQ and VL.
    comptime V4 = X86Level(3)

    def __init__(out self, v: UInt8):
        self._v = v

    @staticmethod
    def all() -> List[X86Level]:
        """Every level, lowest first."""
        var out = List[X86Level]()
        out.append(Self.V1)
        out.append(Self.V2)
        out.append(Self.V3)
        out.append(Self.V4)
        return out^

    def adds(self) -> List[String]:
        """The features this level adds to the one below it, in
        `/proc/cpuinfo` flag names.

        The psABI names map to kernel flags as follows: SSE3 is `pni`,
        LAHF-SAHF is `lahf_lm`, LZCNT is `abm`, SCE is `syscall`, and OSFXSR is
        covered by `fxsr`. The kernel hides OSXSAVE; `xsave` stands in for it,
        and the kernel already clears `avx` and the AVX-512 flags when the OS
        has not enabled their registers."""
        if self._v == 0:
            return _names("cmov|cx8|fpu|fxsr|mmx|syscall|sse|sse2")
        if self._v == 1:
            return _names("cx16|lahf_lm|popcnt|pni|sse4_1|sse4_2|ssse3")
        if self._v == 2:
            return _names("avx|avx2|bmi1|bmi2|f16c|fma|abm|movbe|xsave")
        return _names("avx512f|avx512bw|avx512cd|avx512dq|avx512vl")

    @staticmethod
    def highest(features: List[String]) -> Optional[Self]:
        """The highest level whose features, and those of every level below
        it, are all present. None if even v1 is incomplete."""
        var ladder = Self.all()
        var adds = List[List[String]]()
        for level in ladder:
            adds.append(level.adds())
        var top = _highest_complete(adds, features)
        if top < 0:
            return None
        return Optional[Self](ladder[top])

    def name(self) -> String:
        """The psABI name, e.g. `x86-64-v3`."""
        if self._v == 0:
            return String("x86-64-v1")
        if self._v == 1:
            return String("x86-64-v2")
        if self._v == 2:
            return String("x86-64-v3")
        return String("x86-64-v4")

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name (`V1` to `V4`), as Rust's `Debug` does."""
        writer.write("V", Int(self._v) + 1)


struct ArmVersion(ImplicitlyCopyable, Copyable, Movable, Equatable, Comparable, Writable):
    """An Armv8 architecture version, from `armv8.0-a` to `armv8.4-a`.
    Written as its variant name (`V8_4`); `name` is the compiler-style name.

    Arm defines no level ladder for user space, so a version here means "every
    feature the Arm ARM makes mandatory at that version and that the kernel
    reports as a hwcap is present". The ladder stops at `armv8.4-a`; later
    features are still reported by name in the feature set."""

    var _v: UInt8

    # `armv8.0-a`.
    comptime V8_0 = ArmVersion(0)
    # `armv8.1-a`.
    comptime V8_1 = ArmVersion(1)
    # `armv8.2-a`.
    comptime V8_2 = ArmVersion(2)
    # `armv8.3-a`.
    comptime V8_3 = ArmVersion(3)
    # `armv8.4-a`.
    comptime V8_4 = ArmVersion(4)

    def __init__(out self, v: UInt8):
        self._v = v

    @staticmethod
    def all() -> List[ArmVersion]:
        """Every version, lowest first."""
        var out = List[ArmVersion]()
        out.append(Self.V8_0)
        out.append(Self.V8_1)
        out.append(Self.V8_2)
        out.append(Self.V8_3)
        out.append(Self.V8_4)
        return out^

    def adds(self) -> List[String]:
        """The hwcaps (kernel names) this version makes mandatory beyond the
        one below.

        8.1: LSE (`atomics`), RDM (`asimdrdm`), CRC32. 8.2: DPB (`dcpop`).
        8.3: PAuth (`paca`, `pacg`), JSCVT, FCMA, LRCPC. 8.4: DIT, LSE2
        (`uscat`), LRCPC2 (`ilrcpc`), FlagM."""
        if self._v == 0:
            return _names("fp|asimd")
        if self._v == 1:
            return _names("atomics|asimdrdm|crc32")
        if self._v == 2:
            return _names("dcpop")
        if self._v == 3:
            return _names("paca|pacg|jscvt|fcma|lrcpc")
        return _names("dit|uscat|ilrcpc|flagm")

    @staticmethod
    def highest(features: List[String]) -> Optional[Self]:
        """The highest version whose mandatory hwcaps, and those of every
        version below it, are all present. None if even `armv8.0-a` is
        incomplete."""
        var ladder = Self.all()
        var adds = List[List[String]]()
        for version in ladder:
            adds.append(version.adds())
        var top = _highest_complete(adds, features)
        if top < 0:
            return None
        return Optional[Self](ladder[top])

    def name(self) -> String:
        """The compiler-style name, e.g. `armv8.2-a`."""
        return String("armv8.") + String(Int(self._v)) + "-a"

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def __le__(self, other: Self) -> Bool:
        return self._v <= other._v

    def __gt__(self, other: Self) -> Bool:
        return self._v > other._v

    def __ge__(self, other: Self) -> Bool:
        return self._v >= other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant name (`V8_0` to `V8_4`), as Rust's `Debug`
        does."""
        writer.write("V8_", Int(self._v))


def _names(flat: StaticString) -> List[String]:
    """The words of `flat`, which are joined by `|`."""
    var out = List[String]()
    for piece in flat.split("|"):
        out.append(String(piece))
    return out^


def _highest_complete(adds: List[List[String]], features: List[String]) -> Int:
    """The index of the last rung of a ladder whose features, and those of
    every rung below it, are all in `features`; -1 when even the first rung is
    incomplete. `adds` lists the features each rung adds, lowest first."""
    var top = -1
    for i in range(len(adds)):
        var complete = True
        for feature in adds[i]:
            if feature not in features:
                complete = False
                break
        if not complete:
            break
        top = i
    return top


@fieldwise_init
struct UnknownIsaLevel(Copyable, Movable, Equatable, Writable):
    """A string that names no level this package knows; `value` is the text
    as it was sent."""

    var value: String

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes `unknown ISA level "<text>"`."""
        writer.write("unknown ISA level ", debug_quoted(self.value))


struct IsaLevel(Copyable, Movable, Equatable, Writable):
    """An instruction-set level in either family.

    Deliberately not ordered: an x86-64 level and an Arm version are not
    comparable. Use `satisfies`. Built by `IsaLevel.X86_64(level)` and
    `IsaLevel.Arm64(version)`; `x86` is meaningful only for `X86_64` and `arm`
    only for `Arm64` (the other holds its lowest value). Written as its
    `name`."""

    var _tag: UInt8
    var x86: X86Level
    var arm: ArmVersion

    def __init__(out self, tag: UInt8, x86: X86Level, arm: ArmVersion):
        self._tag = tag
        self.x86 = x86
        self.arm = arm

    @staticmethod
    def X86_64(level: X86Level) -> Self:
        """An x86-64 psABI level."""
        return Self(0, level, ArmVersion.V8_0)

    @staticmethod
    def Arm64(version: ArmVersion) -> Self:
        """An Armv8 version."""
        return Self(1, X86Level.V1, version)

    def is_x86_64(self) -> Bool:
        """Whether this is an x86-64 level."""
        return self._tag == 0

    def is_arm64(self) -> Bool:
        """Whether this is an Armv8 version."""
        return self._tag == 1

    def satisfies(self, required: Self) -> Bool:
        """Whether a node at this level serves a request for `required`: the
        same family, and this level at least as high."""
        if self._tag == 0 and required._tag == 0:
            return self.x86 >= required.x86
        if self._tag == 1 and required._tag == 1:
            return self.arm >= required.arm
        return False

    def with_lower(self) -> List[Self]:
        """This level and every level below it in its family, lowest first.
        This is the `isa_level` list of a node report."""
        var out = List[Self]()
        if self._tag == 0:
            for level in X86Level.all():
                if level <= self.x86:
                    out.append(Self.X86_64(level))
        else:
            for version in ArmVersion.all():
                if version <= self.arm:
                    out.append(Self.Arm64(version))
        return out^

    @staticmethod
    def highest_listed(text: String) -> Optional[Self]:
        """The highest level a capability value states: one level name, or
        several joined by `,` (`x86-64-v1,x86-64-v2,x86-64-v3`, the
        `with_lower` list), with spaces around a name ignored. None when the
        text is empty, holds a name that is not a level, or names levels of
        both families: such a value states no level."""
        var top = Optional[Self]()
        for piece in text.split(","):
            var parsed = _level_or_none(String(piece.strip()))
            if not parsed:
                return None
            var level = parsed.value().copy()
            if not top:
                top = Optional[Self](level^)
            elif top.value().satisfies(level):
                pass
            elif level.satisfies(top.value()):
                top = Optional[Self](level^)
            else:
                return None
        return top^

    @staticmethod
    def parse(text: String) raises UnknownIsaLevel -> Self:
        """The level named `text` (`x86-64-v3`, `armv8.2-a`), exactly as
        `name` writes it."""
        for level in X86Level.all():
            if level.name() == text:
                return Self.X86_64(level)
        for version in ArmVersion.all():
            if version.name() == text:
                return Self.Arm64(version)
        raise UnknownIsaLevel(text.copy())

    def name(self) -> String:
        """The name used in reports and requests."""
        if self._tag == 0:
            return self.x86.name()
        return self.arm.name()

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 0:
            return self.x86 == other.x86
        return self.arm == other.arm

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the level's name."""
        writer.write(self.name())


def _level_or_none(text: String) -> Optional[IsaLevel]:
    """The level named `text`, or None when it names none."""
    try:
        return Optional[IsaLevel](IsaLevel.parse(text))
    except:
        return None
