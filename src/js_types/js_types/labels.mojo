# =============================================================================
# labels.mojo: the validated label set of a run, its reserved keys and the
# refusal of a label.
#
# The port of `js_types::labels` (crates/js-types/src/labels.rs). `Labels`
# holds a `TextMap` (Rust: a `BTreeMap<String, String>`), and
# `Labels.from_caller` takes one.
#
# What differs from the Rust crate: `Labels.iter()` has no counterpart; read
# the labels with `keys()` (every key, in key order) and `get(key)`.
# `MAX_VALUE_LEN` is `pub(crate)` in Rust; it is public here because
# `size_class.mojo` shares it.
# =============================================================================

from ._debug import debug_quoted
from .ids import is_id_char
from .text_map import TextMap

# The prefix only the scheduler may write (design section 12.5).
comptime RESERVED_PREFIX = "jobscheduler.dev/"

# Longest label value, in bytes.
comptime MAX_VALUE_LEN: Int = 63


@fieldwise_init
struct ReservedKey(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """The reserved label keys the scheduler writes itself. Ordered as they are
    declared; it writes its variant name."""

    var _v: UInt8

    # The party the run is billed against.
    comptime Tenant = ReservedKey(0)
    # The run id.
    comptime Run = ReservedKey(1)
    # The validation run id, stamped on every billable resource a run creates.
    comptime ValidationRun = ReservedKey(2)
    # The definition the run belongs to.
    comptime Definition = ReservedKey(3)
    # The instance, the key leak sweeps use.
    comptime Instance = ReservedKey(4)

    def key(self) -> String:
        """The full label key, prefix included."""
        if self._v == 0:
            return "jobscheduler.dev/tenant"
        if self._v == 1:
            return "jobscheduler.dev/run"
        if self._v == 2:
            return "jobscheduler.dev/validation-run"
        if self._v == 3:
            return "jobscheduler.dev/definition"
        return "jobscheduler.dev/instance"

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
        """Writes the variant name."""
        if self._v == 0:
            writer.write("Tenant")
        elif self._v == 1:
            writer.write("Run")
        elif self._v == 2:
            writer.write("ValidationRun")
        elif self._v == 3:
            writer.write("Definition")
        else:
            writer.write("Instance")


# The tags of a `LabelError`.
comptime _RESERVED: UInt8 = 0
comptime _EMPTY_KEY: UInt8 = 1
comptime _BAD_VALUE: UInt8 = 2


struct LabelError(Copyable, Equatable, Movable, Writable):
    """A label was refused: `Reserved(value)`, `EmptyKey()` or `BadValue(key)`.

    `value` is meaningful only for `Reserved` and `key` only for `BadValue`;
    the other variants hold an empty text in both."""

    var _tag: UInt8
    # `Reserved`: the key a caller used under the reserved prefix.
    var value: String
    # `BadValue`: the key whose value was refused.
    var key: String

    def __init__(out self, *, _tag: UInt8, value: String, key: String):
        self._tag = _tag
        self.value = value
        self.key = key

    @staticmethod
    def Reserved(value: String) -> Self:
        """A caller used the key `value` under the reserved prefix."""
        return Self(_tag=_RESERVED, value=value, key=String(""))

    @staticmethod
    def EmptyKey() -> Self:
        """A key was empty."""
        return Self(_tag=_EMPTY_KEY, value=String(""), key=String(""))

    @staticmethod
    def BadValue(key: String) -> Self:
        """A value was longer than 63 characters or held a character outside
        `[a-z0-9._-]`; `key` is the key whose value was refused."""
        return Self(_tag=_BAD_VALUE, value=String(""), key=key)

    def is_reserved(self) -> Bool:
        """Whether this is `Reserved`."""
        return self._tag == _RESERVED

    def is_empty_key(self) -> Bool:
        """Whether this is `EmptyKey`."""
        return self._tag == _EMPTY_KEY

    def is_bad_value(self) -> Bool:
        """Whether this is `BadValue`."""
        return self._tag == _BAD_VALUE

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _RESERVED:
            return self.value == other.value
        if self._tag == _BAD_VALUE:
            return self.key == other.key
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust message of the refusal."""
        if self._tag == _RESERVED:
            writer.write(
                "label key ",
                debug_quoted(self.value),
                " is under the reserved prefix jobscheduler.dev/",
            )
        elif self._tag == _EMPTY_KEY:
            writer.write("label keys must not be empty")
        else:
            writer.write(
                "label ",
                debug_quoted(self.key),
                " has a value that is not 1 to 63 characters of [a-z0-9._-]",
            )


struct Labels(Copyable, Equatable, Movable):
    """A validated label set, ready to be written onto every billable resource
    of a run."""

    var _map: TextMap

    def __init__(out self):
        """The empty label set (Rust `Labels::default()`)."""
        self._map = TextMap()

    @staticmethod
    def default() -> Self:
        """The empty label set."""
        return Self()

    @staticmethod
    def from_caller(supplied: TextMap) raises LabelError -> Self:
        """Validates labels a caller supplied: no key under the reserved
        prefix, no empty key, every value well formed. The keys are checked in
        key order, and the first refusal is raised."""
        var keys = supplied.keys()
        var values = supplied.values()
        for i in range(len(keys)):
            if keys[i].byte_length() == 0:
                raise LabelError.EmptyKey()
            if keys[i].startswith(RESERVED_PREFIX):
                raise LabelError.Reserved(keys[i])
            _check_value(keys[i], values[i])
        var out = Self()
        out._map = supplied.copy()
        return out^

    def with_reserved(var self, key: ReservedKey, value: String) raises LabelError -> Self:
        """These labels with a reserved key set by the scheduler; its value is
        checked like any other."""
        _check_value(key.key(), value)
        _ = self._map.insert(key.key(), value)
        return self^

    def get(self, key: String) -> Optional[String]:
        """The value under `key`, if set."""
        return self._map.get(key)

    def keys(self) -> List[String]:
        """Every key, in key order; read each value with `get`. (Rust
        `iter()`.)"""
        return self._map.keys()

    def __eq__(self, other: Self) -> Bool:
        return self._map == other._map

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def _check_value(key: String, value: String) raises LabelError:
    """Refuses `value`, the value of `key`, unless it is 1 to 63 bytes of
    `[a-z0-9._-]`."""
    var n = value.byte_length()
    if n < 1 or n > MAX_VALUE_LEN:
        raise LabelError.BadValue(key)
    for c in value.codepoints():
        if not is_id_char(c):
            raise LabelError.BadValue(key)
