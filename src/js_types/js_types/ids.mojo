# =============================================================================
# ids.mojo: the ids of the scheduler's named things, and the lease id.
#
# The port of `js_types::ids` (crates/js-types/src/ids.rs). `ClassId`,
# `HostId`, `ProviderId` and `CordonHolder` are ids of 1 to 63 bytes of
# `[a-z0-9._-]`, each its own type so that one kind never stands for another;
# `RequestId` is the same text rule with an error that keeps no input;
# `LeaseId` is the grant of resources to one attempt, a (term, sequence) pair.
#
# What differs from the Rust crate:
#   - `ProviderId.known` is a `const fn` in Rust that fails the build for text
#     that is not an id. Mojo has no such check here, so it raises `IdError`
#     (the error `ProviderId.new` raises) for such text, at run time.
#   - `ClassId.from_trusted` is `pub(crate)` in Rust; it is public here because
#     `class.mojo` builds the two ids of its constants with it. It checks
#     nothing: pass it only text that is known to be an id.
#   - `is_id_char` is private to the crate in Rust; it is a public module-level
#     function here because `labels.mojo` checks a label value against the same
#     alphabet. The root package does not re-export it.
# =============================================================================

from ._debug import debug_quoted

# Longest id, in bytes.
comptime _MAX_ID_LEN: Int = 63


struct IdError(Copyable, Equatable, Movable, Writable):
    """An id was empty, too long, or held a character outside `[a-z0-9._-]`.
    It names the kind of id and quotes the text refused."""

    var _kind: String
    var _value: String

    def __init__(out self, kind: String, value: String):
        self._kind = kind
        self._value = value

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind and self._value == other._value

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            self._kind,
            " id ",
            debug_quoted(self._value),
            " must be 1 to 63 characters of [a-z0-9._-]",
        )


def is_id_char(c: Codepoint) -> Bool:
    """Whether `c` is in the id alphabet `[a-z0-9._-]`."""
    var v = c.to_u32()
    return (
        (v >= 0x61 and v <= 0x7A)
        or (v >= 0x30 and v <= 0x39)
        or v == 0x2E
        or v == 0x5F
        or v == 0x2D
    )


def _check(kind: String, value: String) raises IdError -> String:
    """`value` when it is 1 to 63 bytes of `[a-z0-9._-]`, else the `IdError`
    of `kind`."""
    var n = value.byte_length()
    if n < 1 or n > _MAX_ID_LEN:
        raise IdError(kind, value)
    for c in value.codepoints():
        if not is_id_char(c):
            raise IdError(kind, value)
    return value


struct ClassId(Copyable, Comparable, Equatable, Movable, Writable):
    """The id of a resource class, such as `gpu-host`."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def new(value: String) raises IdError -> Self:
        """Builds the id, refusing an empty, long or out-of-alphabet value."""
        return Self(_checked=_check("class", value))

    def as_str(self) -> String:
        """The id as text."""
        return self._v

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
        writer.write(self._v)

    @staticmethod
    def from_trusted(value: String) -> Self:
        """An id from a constant already known to be valid; nothing is
        checked."""
        return Self(_checked=value)


struct HostId(Copyable, Comparable, Equatable, Movable, Writable):
    """The id of one host of a pool."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def new(value: String) raises IdError -> Self:
        """Builds the id, refusing an empty, long or out-of-alphabet value."""
        return Self(_checked=_check("host", value))

    def as_str(self) -> String:
        """The id as text."""
        return self._v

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
        writer.write(self._v)


struct ProviderId(Copyable, Comparable, Equatable, Movable, Writable):
    """The id of a provider. The scheduler never branches on its text."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def new(value: String) raises IdError -> Self:
        """Builds the id, refusing an empty, long or out-of-alphabet value."""
        return Self(_checked=_check("provider", value))

    def as_str(self) -> String:
        """The id as text."""
        return self._v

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
        writer.write(self._v)

    @staticmethod
    def known(text: String) raises IdError -> Self:
        """The id `text`, a name written in a provider's code, such as its
        kind. Text that is not an id is refused as `new` refuses it (the Rust
        `const fn` fails the build instead)."""
        return Self(_checked=_check("provider", text))


struct CordonHolder(Copyable, Comparable, Equatable, Movable, Writable):
    """Who holds a host's cordon: a name the requester chooses and sends with each
    request of its cordon, so that the server renews and lifts the cordon only
    for the holder that placed it (`js_types.cordon`)."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def new(value: String) raises IdError -> Self:
        """Builds the id, refusing an empty, long or out-of-alphabet value."""
        return Self(_checked=_check("cordon holder", value))

    def as_str(self) -> String:
        """The id as text."""
        return self._v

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
        writer.write(self._v)


struct RequestIdError(Copyable, Equatable, Movable, Writable):
    """A request id was empty, too long, or held a character outside
    `[a-z0-9._-]`. The text that was refused is not kept, so the error can be
    logged or sent back as it is."""

    def __init__(out self):
        pass

    def __eq__(self, other: Self) -> Bool:
        return True

    def __ne__(self, other: Self) -> Bool:
        return False

    def write_to(self, mut writer: Some[Writer]):
        writer.write("a request id must be 1 to 63 characters of [a-z0-9._-]")


struct RequestId(Copyable, Comparable, Equatable, Movable, Writable):
    """The id a consumer gives a request and presents again on every poll, so
    the registry can tell a repeat of a request from a new one. The scheduler
    never branches on its text."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def new(value: String) raises RequestIdError -> Self:
        """Builds the id, refusing an empty, long or out-of-alphabet value
        without keeping it."""
        try:
            return Self(_checked=_check("request", value))
        except e:
            raise RequestIdError()

    def as_str(self) -> String:
        """The id as text."""
        return self._v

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
        writer.write(self._v)


@fieldwise_init
struct LeaseId(ImplicitlyCopyable, Copyable, Comparable, Equatable, Movable, Writable):
    """The scheduler's grant of resources to one attempt, identified by (term,
    sequence) as in the design's terms (section 3). Two grants never share a
    pair. Ordered by term, then sequence."""

    var _term: UInt64
    var _sequence: UInt64

    @staticmethod
    def new(term: UInt64, sequence: UInt64) -> Self:
        """The lease with this term and sequence."""
        return Self(term, sequence)

    def term(self) -> UInt64:
        """The scheduler term that granted the lease."""
        return self._term

    def sequence(self) -> UInt64:
        """The sequence number within the term."""
        return self._sequence

    def __eq__(self, other: Self) -> Bool:
        return self._term == other._term and self._sequence == other._sequence

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self._term != other._term:
            return self._term < other._term
        return self._sequence < other._sequence

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other

    def write_to(self, mut writer: Some[Writer]):
        """Writes `term-sequence`."""
        writer.write(self._term, "-", self._sequence)
