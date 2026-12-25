# =============================================================================
# shape.mojo: what one host offers (`Shape`), the capability facts a host
# reports or a request needs (`Capabilities`), and the test of a host against a
# request (`Shape.satisfies`).
#
# The port of `js_types::shape` (crates/js-types/src/shape.rs).
#
# The Rust `shape` imports four capability keys from `job`, and `job` would
# import this module back through `Requirements`; the keys `shape` reads
# (`ARCH_KEY`, `ISA_LEVEL_KEY`, `OS_VERSION_KEY`, `DISK_GIB_KEY`) are defined
# here, so that `job` imports them from this module, which comes first.
#
# `Shape.satisfies` and `Shape.accelerator` read the accelerator vocabulary of
# `accel`. The six `accelerator.*` keys are named here one by one, from
# `accel`'s own constants, where Rust tests `ACCEL_KEYS.contains(key)`; the
# set is the same.
#
# Text that must be a whole number is read as Rust's `str::parse` of an
# unsigned integer reads it: an optional leading `+`, then one or more ASCII
# digits, nothing else, and a value that fits the type.
# =============================================================================

from .accel import (
    ACCEL_COUNT_KEY,
    ACCEL_FORM_FACTOR_KEY,
    ACCEL_INTERCONNECT_KEY,
    ACCEL_MEMORY_GIB_KEY,
    ACCEL_MODEL_KEY,
    ACCEL_VENDOR_KEY,
    Accelerator,
    AcceleratorNeed,
    accelerator_of,
)
from .accel_vocab import Model
from .isa import IsaLevel, normalise_arch
from .memory import MemoryPercent
from .resources import Resources
from .text_map import TextMap

# The capability key a request names its CPU architecture by.
comptime ARCH_KEY: StaticString = "arch"
# The capability key a request names its least ISA level by (`x86-64-v3`,
# `armv8.2-a`).
comptime ISA_LEVEL_KEY: StaticString = "isa_level"
# The capability key a request names the least major version of the host's
# operating system by (`26`: macOS 26 or newer). A host reports its own major
# version under it.
comptime OS_VERSION_KEY: StaticString = "os_version"
# The capability key a request names its least free disk by, in whole GiB. A
# host reports the free space of its work volume under it.
comptime DISK_GIB_KEY: StaticString = "disk-gib"

# Typed key/value facts a host reports, or a request needs.
comptime Capabilities = TextMap

comptime _U64_MAX: UInt64 = 18446744073709551615
comptime _U32_MAX: UInt64 = 4294967295


def _parse_unsigned(bytes: List[UInt8], stop: Int, max_value: UInt64) -> Optional[UInt64]:
    """The whole number the first `stop` bytes spell, as Rust's `str::parse`
    of an unsigned integer reads it (an optional `+`, then ASCII digits only),
    or None when they spell none or the number is above `max_value`."""
    var i = 0
    if stop > 0 and bytes[0] == UInt8(ord("+")):
        i = 1
    if i >= stop:
        return Optional[UInt64]()
    var acc = UInt64(0)
    while i < stop:
        var c = bytes[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return Optional[UInt64]()
        var digit = UInt64(c - UInt8(ord("0")))
        if acc > (max_value - digit) // 10:
            return Optional[UInt64]()
        acc = acc * 10 + digit
        i += 1
    return Optional[UInt64](acc)


def _parse_u64(text: String) -> Optional[UInt64]:
    """`text` as a `u64`, or None when it is not one."""
    var bytes = List[UInt8]()
    bytes.extend(Span(text.as_bytes()))
    return _parse_unsigned(bytes, len(bytes), _U64_MAX)


def os_major(text: String) -> Optional[UInt32]:
    """The major version of an operating-system version text: `26` and `26.1`
    are 26. None when the text before the first dot is not a whole number.
    `Shape.satisfies` reads both a host's `os_version` and a required one with
    it, and the scheduler's matching does the same, so admission and placement
    read a host's reported version alike."""
    var bytes = List[UInt8]()
    bytes.extend(Span(text.as_bytes()))
    var stop = len(bytes)
    for i in range(len(bytes)):
        if bytes[i] == UInt8(ord(".")):
            stop = i
            break
    var major = _parse_unsigned(bytes, stop, _U32_MAX)
    if not major:
        return Optional[UInt32]()
    return Optional[UInt32](UInt32(major.value()))


def _is_accel_key(key: String) -> Bool:
    """Whether `key` is one of the six `accelerator.*` capability keys."""
    return (
        key == String(ACCEL_VENDOR_KEY)
        or key == String(ACCEL_MODEL_KEY)
        or key == String(ACCEL_COUNT_KEY)
        or key == String(ACCEL_MEMORY_GIB_KEY)
        or key == String(ACCEL_INTERCONNECT_KEY)
        or key == String(ACCEL_FORM_FACTOR_KEY)
    )


def _has(have: Optional[String], value: String) -> Bool:
    """Whether `have` holds exactly `value`."""
    return Bool(have) and have.value() == value


def _counts_fit(wanted: Resources, offered: Resources) -> Bool:
    """Whether `offered` has at least the CPU, memory, GPUs and disk of
    `wanted`, whatever the GPU class."""
    var cpu = wanted.cpu_millis() <= offered.cpu_millis()
    var memory = wanted.memory_bytes() <= offered.memory_bytes()
    var gpus = wanted.gpus() <= offered.gpus()
    var disk = wanted.disk_bytes() <= offered.disk_bytes()
    return cpu and memory and gpus and disk


def _need_met(need: AcceleratorNeed, have: Optional[Accelerator]) -> Bool:
    """Whether `have` serves `need` (`AcceleratorNeed.met_by`)."""
    try:
        need.met_by(have)
        return True
    except:
        return False


def _model_of(text: String) -> Optional[Model]:
    """`text` as a model name, or None when it is not one."""
    try:
        return Optional[Model](Model.parse(text))
    except:
        return Optional[Model]()


def _disk_met(have: Optional[String], value: String) -> Bool:
    """`disk-gib` is a minimum: the host's free GiB must be at least the
    amount required, and a host that reports no number (or a required amount
    that is not one) does not satisfy it."""
    if not have:
        return False
    var have_gib = _parse_u64(have.value())
    var want_gib = _parse_u64(value)
    if not have_gib or not want_gib:
        return False
    return want_gib.value() <= have_gib.value()


def _isa_met(have: Optional[String], value: String) -> Bool:
    """`isa_level` is at least, within the family, when both texts state a
    level; otherwise the two texts must be equal."""
    var listed = Optional[IsaLevel]()
    if have:
        listed = IsaLevel.highest_listed(have.value())
    var wanted = IsaLevel.highest_listed(value)
    if Bool(listed) and Bool(wanted):
        return listed.value().satisfies(wanted.value())
    return _has(have, value)


def _os_version_met(have: Optional[String], value: String) -> Bool:
    """`os_version` is at least, by major version; a host that reports none,
    or text that is not a version, does not satisfy it."""
    if not have:
        return False
    var have_major = os_major(have.value())
    var want_major = os_major(value)
    if not have_major or not want_major:
        return False
    return want_major.value() <= have_major.value()


def _capability_met(have: Optional[String], key: String, value: String) -> Bool:
    """Whether the host's `have` (what it reports under `key`) meets the
    required `value`, by the comparison the key has."""
    if key == String(DISK_GIB_KEY):
        return _disk_met(have, value)
    elif key == String(ARCH_KEY):
        return Bool(have) and normalise_arch(have.value()) == normalise_arch(value)
    elif key == String(ISA_LEVEL_KEY):
        return _isa_met(have, value)
    elif key == String(OS_VERSION_KEY):
        return _os_version_met(have, value)
    return _has(have, value)


struct Shape(Copyable, Equatable, Movable):
    """What one host offers: its resources and its capabilities."""

    var _resources: Resources
    var _capabilities: Capabilities

    def __init__(out self, var resources: Resources, var capabilities: Capabilities):
        self._resources = resources^
        self._capabilities = capabilities^

    @staticmethod
    def new(var resources: Resources, var capabilities: Capabilities) -> Self:
        """A shape offering these resources and capabilities."""
        return Self(resources^, capabilities^)

    def resources(self) -> Resources:
        """The resources the host offers."""
        return self._resources.copy()

    def with_memory_percent(self, percent: MemoryPercent) -> Shape:
        """The same shape with its memory cut to `percent` of itself, rounded
        down."""
        return Shape(
            self._resources.with_memory_percent(percent),
            self._capabilities.copy(),
        )

    def capabilities(self) -> Capabilities:
        """The capability facts the host reports."""
        return self._capabilities.copy()

    def satisfies(self, wanted: Resources, required: Capabilities) -> Bool:
        """Whether the host offers at least `wanted` and reports every key in
        `required` with the same value. Four keys have their own comparison:

        - `disk-gib` is a minimum: the host's free GiB must be at least the
          amount required, and a host that reports no number (or a required
          amount that is not one) does not satisfy it.
        - `arch` is equal in the one spelling (`normalise_arch`), so a host
          that reports `aarch64` serves `arch=arm64` and the reverse.
        - `isa_level` is at least, within the family (`IsaLevel.satisfies`),
          when both values state a level (`IsaLevel.highest_listed`: one
          level, or the list of it and those below, as a pool's shape may name
          it); otherwise the two texts must be equal, as before levels were
          compared, so every pairing that satisfied before still does. A host
          that states no level satisfies no level.
        - `os_version` is at least, by major version: the host's reported
          version (`26` or `26.1`, read as its major) must be at least the
          major required, and a host that reports none, or text that is not a
          version, does not satisfy it.
        - The `accelerator.*` keys are one need (`AcceleratorNeed`), resolved
          through the alias table and compared with `AcceleratorNeed.met_by`
          against the host's accelerator (`Shape.accelerator`), over the need
          the booked GPUs state when they are of a class that is a model name
          (`AcceleratorNeed.requested`): the class is the model, so a full
          spelling fits only its variant and a family every variant, and a key
          the request names narrows that need without dropping it. Either way
          the request is held to the host's GPU count, not to its GPU class.
          A request that books GPUs of a class that is not a model name is
          held to the class exactly, as before.
        """
        var resources_ok = False
        try:
            var need = AcceleratorNeed.requested(required, wanted)
            if not need:
                resources_ok = wanted.fits_in(self._resources)
            else:
                resources_ok = _need_met(need.value(), self.accelerator()) and _counts_fit(
                    wanted, self._resources
                )
        except:
            resources_ok = False
        var keys = required.keys()
        var values = required.values()
        var caps_ok = True
        for i in range(len(keys)):
            if _is_accel_key(keys[i]):
                continue
            if not _capability_met(self._capabilities.get(keys[i]), keys[i], values[i]):
                caps_ok = False
                break
        return Bool(resources_ok) and Bool(caps_ok)

    def accelerator(self) -> Optional[Accelerator]:
        """The host's accelerators: what its `accelerator.*` capabilities
        state when it reports them, else its GPU count of its GPU class
        resolved through the alias table (`accelerator_of`; no memory is
        measured). None when it has no GPU, or a class that is not a model
        name, or reports keys that are not valid."""
        try:
            var reported = Accelerator.from_capabilities(self._capabilities)
            if reported:
                return reported^
        except:
            return Optional[Accelerator]()
        var gpu_class = self._resources.gpu_class()
        if not gpu_class:
            return Optional[Accelerator]()
        var model = _model_of(gpu_class.value())
        if not model:
            return Optional[Accelerator]()
        var gpus = self._resources.gpus()
        var count = UInt32(_U32_MAX)
        if gpus <= _U32_MAX:
            count = UInt32(gpus)
        return Optional[Accelerator](accelerator_of(model.value(), count, Optional[UInt64]()))

    def __eq__(self, other: Self) -> Bool:
        """Whether both shapes offer the same resources and capabilities."""
        return self._resources == other._resources and self._capabilities == other._capabilities

    def __ne__(self, other: Self) -> Bool:
        return not self == other
