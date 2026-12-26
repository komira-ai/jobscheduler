# =============================================================================
# key.mojo: the key a summary is learned under, and the day type time enters
# through.
#
# The port of `crates/js-sizing/src/key.rs`, and of `impl Key` of `stored.rs`
# (`Key.encode` and `Key.decode`, the stored form of a key).
#
# What the port does differently from Rust:
#
#   - The tuple structs `Shape`, `Cfg` and `Day` hold their number in `value`
#     (Rust's `.0`).
#   - The enums `Basis` and `Level` are structs with one byte, with their
#     variants as constants (`Basis.Cgroup`).
#   - `Key.write` and `Key.read` are public, as Mojo has no crate-private
#     visibility; `Key.read` answers None when the reader is not `ok`.
# =============================================================================

from .record import RecordReader, RecordWriter, same_bytes

# The version byte of a stored `Key`.
comptime KEY_VERSION: UInt8 = 1


struct Instance(Comparable, Copyable, Equatable, Movable):
    """The REAPI namespace a run belongs to."""

    var _name: String

    def __init__(out self, name: String):
        """An instance named `name`."""
        self._name = name.copy()

    def as_str(self) -> String:
        """The instance's name."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def __lt__(self, other: Self) -> Bool:
        return self._name < other._name

    def __le__(self, other: Self) -> Bool:
        return self._name <= other._name

    def __gt__(self, other: Self) -> Bool:
        return self._name > other._name

    def __ge__(self, other: Self) -> Bool:
        return self._name >= other._name


struct PlatformClass(Comparable, Copyable, Equatable, Movable):
    """The OS and CPU class of the platform an action ran on (a test on arm64
    and on x86_64 are sized apart)."""

    var _name: String

    def __init__(out self, name: String):
        """A platform class named `name`."""
        self._name = name.copy()

    def as_str(self) -> String:
        """The class's name."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        return self._name != other._name

    def __lt__(self, other: Self) -> Bool:
        return self._name < other._name

    def __le__(self, other: Self) -> Bool:
        return self._name <= other._name

    def __gt__(self, other: Self) -> Bool:
        return self._name > other._name

    def __ge__(self, other: Self) -> Bool:
        return self._name >= other._name


struct Basis(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which instrument produced the numbers. Footprint and cgroup
    `memory.peak` differ in kind, so a sample of one never feeds the other."""

    var _v: UInt8

    # Linux cgroup v2 counters.
    comptime Cgroup = Basis(0)
    # macOS peak physical footprint.
    comptime MacFootprint = Basis(1)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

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
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("Cgroup")
        else:
            writer.write("MacFootprint")


struct Shape(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What stays the same across builds of one target's action (the 8-byte
    shape key)."""

    var value: UInt64
    """The number."""

    def __init__(out self, value: UInt64):
        """The value `value`."""
        self.value = value

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def __lt__(self, other: Self) -> Bool:
        return self.value < other.value

    def __le__(self, other: Self) -> Bool:
        return self.value <= other.value

    def __gt__(self, other: Self) -> Bool:
        return self.value > other.value

    def __ge__(self, other: Self) -> Bool:
        return self.value >= other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the number."""
        writer.write(self.value)


struct Cfg(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The configuration hash."""

    var value: UInt64
    """The number."""

    def __init__(out self, value: UInt64):
        """The value `value`."""
        self.value = value

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def __lt__(self, other: Self) -> Bool:
        return self.value < other.value

    def __le__(self, other: Self) -> Bool:
        return self.value <= other.value

    def __gt__(self, other: Self) -> Bool:
        return self.value > other.value

    def __ge__(self, other: Self) -> Bool:
        return self.value >= other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the number."""
        writer.write(self.value)


struct Day(Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A day count (days since an epoch the caller chooses; only differences
    matter). The package never reads a clock: the caller passes the day in."""

    var value: UInt32
    """The number."""

    def __init__(out self):
        """Day 0."""
        self.value = 0

    def __init__(out self, value: UInt32):
        """The value `value`."""
        self.value = value

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def __lt__(self, other: Self) -> Bool:
        return self.value < other.value

    def __le__(self, other: Self) -> Bool:
        return self.value <= other.value

    def __gt__(self, other: Self) -> Bool:
        return self.value > other.value

    def __ge__(self, other: Self) -> Bool:
        return self.value >= other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the number."""
        writer.write(self.value)


struct Level(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The level of the key hierarchy a summary lives at."""

    var _v: UInt8

    # `(instance, platform, basis, shape, cfg)`.
    comptime L1 = Level(0)
    # `(instance, platform, basis, shape)`: the configuration changed or is
    # unknown.
    comptime L2 = Level(1)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        """Writes the variant's name."""
        if self._v == 0:
            writer.write("L1")
        else:
            writer.write("L2")


struct Key(Comparable, Copyable, Equatable, Movable):
    """The key of an action's summary. `cfg` is None for an action with no
    configuration (such a key has only the L2 level)."""

    var _instance: Instance
    var _platform: PlatformClass
    var _basis: Basis
    var _shape: Shape
    var _cfg: Optional[Cfg]

    def __init__(
        out self,
        var instance: Instance,
        var platform: PlatformClass,
        basis: Basis,
        shape: Shape,
        cfg: Optional[Cfg],
    ):
        """A key."""
        self._instance = instance^
        self._platform = platform^
        self._basis = basis
        self._shape = shape
        self._cfg = cfg.copy()

    def instance(self) -> Instance:
        """The instance the key belongs to."""
        return self._instance.copy()

    def platform(self) -> PlatformClass:
        """The platform class the key belongs to."""
        return self._platform.copy()

    def basis(self) -> Basis:
        """The instrument this key's samples come from."""
        return self._basis

    def shape(self) -> Shape:
        """The action shape."""
        return self._shape

    def cfg(self) -> Optional[Cfg]:
        """The configuration, None for a key with only the L2 level."""
        return self._cfg.copy()

    def l2(self) -> Self:
        """The same key with the configuration dropped (level L2)."""
        return Self(
            self._instance.copy(),
            self._platform.copy(),
            self._basis,
            self._shape,
            None,
        )

    def heap_bytes(self) -> Int:
        """The bytes the key holds outside itself: its instance's and its
        platform class's names."""
        return self._instance._name.byte_length() + self._platform._name.byte_length()

    def has_cfg(self) -> Bool:
        """Whether the key has a configuration (levels L1 and L2)."""
        return Bool(self._cfg)

    def write(self, mut into: RecordWriter):
        """Writes the key's fields (`Key.encode`)."""
        into.text(self._instance.as_str())
        into.text(self._platform.as_str())
        into.flag(self._basis == Basis.MacFootprint)
        into.varint(self._shape.value)
        into.flag(Bool(self._cfg))
        if self._cfg:
            into.varint(self._cfg.value().value)
        else:
            into.varint(0)

    @staticmethod
    def read(mut input: RecordReader) -> Optional[Self]:
        """Reads the fields `Key.write` wrote; None when the reader could not
        read them all."""
        var instance = Instance(input.text())
        var platform = PlatformClass(input.text())
        var basis = Basis.Cgroup
        if input.flag():
            basis = Basis.MacFootprint
        var shape = Shape(input.varint())
        var has_cfg = input.flag()
        var cfg = Cfg(input.varint())
        if not input.ok():
            return None
        var kept = Optional[Cfg]()
        if has_cfg:
            kept = cfg
        return Self(instance^, platform^, basis, shape, kept)

    def encode(self) -> List[UInt8]:
        """The stored form: a version byte, the instance and the platform as
        texts, whether the basis is the Mac footprint, the shape, whether
        there is a configuration and its hash (0 when there is none)."""
        var record = RecordWriter(KEY_VERSION)
        self.write(record)
        return record.bytes.copy()

    @staticmethod
    def decode(bytes: List[UInt8]) -> Optional[Self]:
        """The key `bytes` hold; None for anything that is not exactly such a
        record (`js_sizing.record`)."""
        if len(bytes) == 0:
            return None
        var input = RecordReader(bytes, 1)
        var key = Self.read(input)
        if not key:
            return None
        if not same_bytes(key.value().encode(), bytes):
            return None
        return key^

    def __eq__(self, other: Self) -> Bool:
        return self._cmp(other) == 0

    def __ne__(self, other: Self) -> Bool:
        return self._cmp(other) != 0

    def __lt__(self, other: Self) -> Bool:
        return self._cmp(other) < 0

    def __le__(self, other: Self) -> Bool:
        return self._cmp(other) <= 0

    def __gt__(self, other: Self) -> Bool:
        return self._cmp(other) > 0

    def __ge__(self, other: Self) -> Bool:
        return self._cmp(other) >= 0

    def _cmp(self, other: Self) -> Int:
        """-1, 0 or 1 as the key is before, equal to or after `other`: by
        instance, platform, basis, shape and then configuration (none before
        any)."""
        if self._instance != other._instance:
            return -1 if self._instance < other._instance else 1
        if self._platform != other._platform:
            return -1 if self._platform < other._platform else 1
        if self._basis != other._basis:
            return -1 if self._basis < other._basis else 1
        if self._shape != other._shape:
            return -1 if self._shape < other._shape else 1
        if not self._cfg and not other._cfg:
            return 0
        if not self._cfg:
            return -1
        if not other._cfg:
            return 1
        var mine = self._cfg.value()
        var theirs = other._cfg.value()
        if mine == theirs:
            return 0
        return -1 if mine < theirs else 1
