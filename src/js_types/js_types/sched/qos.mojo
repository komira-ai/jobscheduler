# =============================================================================
# qos.mojo: QoS levels: how urgent the user says a piece of work is.
#
# The port of `js_types::sched::qos` (crates/js-types/src/sched/qos.rs).
#
# `Qos` is a struct with a tag, a `_name` and an `_urgency`. The built-in
# levels carry their own name and urgency in those fields, so every level
# answers `name` and `urgency` the same way and compares by the same fields;
# only `Custom` levels are built from outside, through `Qos.custom`. The Rust
# `Ord` is the six comparison operators, `FromStr` is `Qos.parse` and
# `CustomQos` is not a separate type. `QosError` is the error of both.
# =============================================================================

from .._debug import debug_quoted

comptime _INTERACTIVE: UInt8 = 0
comptime _CI: UInt8 = 1
comptime _BATCH: UInt8 = 2
comptime _CUSTOM: UInt8 = 3


struct QosError(Copyable, Movable, Equatable, Writable):
    """Why a QoS level could not be built or parsed. Each message is the Rust
    error's text."""

    var _tag: UInt8
    # The name of `InvalidName`, `BuiltinName` and `Unknown`; empty in the
    # other variant.
    var value: String
    # The urgency of `BuiltinUrgency`; 0 in the other variants.
    var urgency: UInt16

    def __init__(out self, tag: UInt8, var value: String, urgency: UInt16):
        self._tag = tag
        self.value = value^
        self.urgency = urgency

    @staticmethod
    def InvalidName(var name: String) -> Self:
        """A custom name is empty or has a character outside `a-z`, `0-9`,
        `-`, `_`."""
        return Self(0, name^, 0)

    @staticmethod
    def BuiltinName(var name: String) -> Self:
        """A custom level reuses a built-in name."""
        return Self(1, name^, 0)

    @staticmethod
    def BuiltinUrgency(urgency: UInt16) -> Self:
        """A custom level reuses a built-in level's urgency, which would make
        its order against that level depend on the name."""
        return Self(2, String(""), urgency)

    @staticmethod
    def Unknown(var name: String) -> Self:
        """The name is not a built-in level."""
        return Self(3, name^, 0)

    def is_invalid_name(self) -> Bool:
        """Whether this is `InvalidName`."""
        return self._tag == 0

    def is_builtin_name(self) -> Bool:
        """Whether this is `BuiltinName`."""
        return self._tag == 1

    def is_builtin_urgency(self) -> Bool:
        """Whether this is `BuiltinUrgency`."""
        return self._tag == 2

    def is_unknown(self) -> Bool:
        """Whether this is `Unknown`."""
        return self._tag == 3

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == 2:
            return self.urgency == other.urgency
        return self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        if self._tag == 0:
            writer.write(
                "QoS name ",
                debug_quoted(self.value),
                " must be non-empty and use only a-z, 0-9, '-' and '_'",
            )
        elif self._tag == 1:
            writer.write(
                "QoS name ", debug_quoted(self.value), " is a built-in level"
            )
        elif self._tag == 2:
            writer.write(
                "QoS urgency ", self.urgency, " belongs to a built-in level"
            )
        else:
            writer.write("unknown QoS level ", debug_quoted(self.value))


def _is_name_byte(b: UInt8) -> Bool:
    """Whether `b` is `a-z`, `0-9`, `-` or `_`."""
    return (
        (b >= UInt8(ord("a")) and b <= UInt8(ord("z")))
        or (b >= UInt8(ord("0")) and b <= UInt8(ord("9")))
        or b == UInt8(ord("-"))
        or b == UInt8(ord("_"))
    )


struct Qos(Copyable, Movable, Equatable, Comparable, Writable):
    """A QoS level, chosen by the user (never a platform property: it must not
    enter the work key, which decides whether two requests are the same work).

    Three levels are built in, from most to least urgent: `interactive` (a
    human is waiting), `ci`, and `batch` (jobs; the only level that is
    preempted). A deployment may define further named levels with
    `Qos.custom`, each with an urgency that places it among the built-in ones.

    Levels order by urgency: `a > b` means `a` is more urgent and starts
    first. Two distinct levels never compare equal, because no two levels share
    an urgency and name together (see `Qos.custom`)."""

    var _tag: UInt8
    var _name: String
    var _urgency: UInt16

    # Urgency of `interactive`.
    comptime INTERACTIVE_URGENCY: UInt16 = 300
    # Urgency of `ci`.
    comptime CI_URGENCY: UInt16 = 200
    # Urgency of `batch`.
    comptime BATCH_URGENCY: UInt16 = 100

    def __init__(out self, tag: UInt8, var name: String, urgency: UInt16):
        self._tag = tag
        self._name = name^
        self._urgency = urgency

    @staticmethod
    def Interactive() -> Self:
        """A human is waiting. Never preempted."""
        return Self(_INTERACTIVE, String("interactive"), Self.INTERACTIVE_URGENCY)

    @staticmethod
    def Ci() -> Self:
        """Continuous integration and automated clients. Never preempted."""
        return Self(_CI, String("ci"), Self.CI_URGENCY)

    @staticmethod
    def Batch() -> Self:
        """Jobs and background work. Preempted when more urgent work has no
        room."""
        return Self(_BATCH, String("batch"), Self.BATCH_URGENCY)

    def is_interactive(self) -> Bool:
        """Whether this is `Interactive`."""
        return self._tag == _INTERACTIVE

    def is_ci(self) -> Bool:
        """Whether this is `Ci`."""
        return self._tag == _CI

    def is_batch(self) -> Bool:
        """Whether this is `Batch`."""
        return self._tag == _BATCH

    def is_custom(self) -> Bool:
        """Whether this is a level defined by the deployment; built only
        through `Qos.custom`."""
        return self._tag == _CUSTOM

    @staticmethod
    def custom(name: String, urgency: UInt16) raises QosError -> Self:
        """Defines a custom level. `urgency` places it: for example 150 sits
        between `batch` and `ci`, and 50 below `batch`. Refuses a name that is
        empty or has a character outside `a-z`, `0-9`, `-`, `_`
        (`InvalidName`), a built-in name (`BuiltinName`) and a built-in
        urgency (`BuiltinUrgency`), checked in that order."""
        var valid = name.byte_length() > 0
        for b in name.as_bytes():
            if not _is_name_byte(b):
                valid = False
        if not valid:
            raise QosError.InvalidName(name.copy())
        if _builtin(name):
            raise QosError.BuiltinName(name.copy())
        if (
            urgency == Self.INTERACTIVE_URGENCY
            or urgency == Self.CI_URGENCY
            or urgency == Self.BATCH_URGENCY
        ):
            raise QosError.BuiltinUrgency(urgency)
        return Self(_CUSTOM, name.copy(), urgency)

    @staticmethod
    def parse(text: String) raises QosError -> Self:
        """Parses a built-in level by name. Custom levels come from
        configuration through `Qos.custom`, since a name alone does not carry
        an urgency."""
        var level = _builtin(text)
        if level:
            return level.value().copy()
        raise QosError.Unknown(text.copy())

    def name(self) -> String:
        """The level's name, as a client sends it."""
        return self._name.copy()

    def urgency(self) -> UInt16:
        """The level's urgency: higher starts first."""
        return self._urgency

    def is_preemptible(self) -> Bool:
        """Whether work at this level may be preempted: `batch` and every
        level below it."""
        return self._urgency <= Self.BATCH_URGENCY

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and self._name == other._name
            and self._urgency == other._urgency
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def __lt__(self, other: Self) -> Bool:
        # The name breaks ties between custom levels of equal urgency, keeping
        # the order total and consistent with equality.
        if self._urgency != other._urgency:
            return self._urgency < other._urgency
        return self._name < other._name

    def __le__(self, other: Self) -> Bool:
        return not (other < self)

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not (self < other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the level's name."""
        writer.write(self._name)


def _builtin(name: String) -> Optional[Qos]:
    """The built-in level called `name`, if any."""
    if name == "interactive":
        return Optional[Qos](Qos.Interactive())
    elif name == "ci":
        return Optional[Qos](Qos.Ci())
    elif name == "batch":
        return Optional[Qos](Qos.Batch())
    return Optional[Qos]()
