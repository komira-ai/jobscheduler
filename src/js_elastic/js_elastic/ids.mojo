# =============================================================================
# ids.mojo: the ids and names a scheduler and a provider agree on.
#
# The port of `js_elastic::ids` (crates/js-elastic/src/ids.rs). `SchedulerId`
# and `AcquireId` are ids of 1 to 64 and 1 to 128 letters, digits, `.`, `_` or
# `-`; `HostName` is the name of a host, derived from both ids with SHA-256;
# `HostRef` is the provider's own id for a machine; `Hello` and
# `SignedIdentity` are what a machine's first hello says.
#
# What differs from the Rust crate: the text of a `SchedulerId`, `AcquireId`,
# `HostName` or `HostRef` is its bare text (Rust's `Debug` wraps it, as
# `HostRef("text")`), and the text of an `InvalidId` is its message (Rust's
# `Debug` is `InvalidId { max: 64 }`). The ids are not `Hashable`: nothing
# keys a map by them.
# =============================================================================

from crypto import sha256
from js_types._debug import debug_quoted

# The longest acquire id.
comptime _MAX_ACQUIRE: Int = 128

# The longest scheduler id.
comptime _MAX_SCHEDULER: Int = 64

# Characters of a hash kept in a name.
comptime _HASH_CHARS: Int = 12


def _bool_text(value: Bool) -> String:
    """Rust's text of a bool: `true` or `false`."""
    return String("true") if value else String("false")


def _write_opt_str(opt: Optional[String], mut writer: Some[Writer]):
    """Writes `opt` as Rust's `Debug` writes an `Option<String>`."""
    if opt:
        writer.write("Some(", debug_quoted(opt.value()), ")")
    else:
        writer.write("None")


def _opt_str_eq(a: Optional[String], b: Optional[String]) -> Bool:
    """Whether two optional texts are both absent or both present and equal."""
    if a and b:
        return a.value() == b.value()
    return (not a) and (not b)


@fieldwise_init
struct InvalidId(Copyable, Movable, Equatable, Writable):
    """Text that is not an id. It names the longest length the id kind
    allows."""

    # The longest length of the kind of id refused.
    var max: Int

    def __eq__(self, other: Self) -> Bool:
        return self.max == other.max

    def __ne__(self, other: Self) -> Bool:
        return self.max != other.max

    def write_to(self, mut writer: Some[Writer]):
        """Writes the error's message."""
        writer.write(
            "an id is 1 to ",
            self.max,
            " letters, digits, '.', '_' or '-'",
        )


def _valid_id(text: String, max: Int) raises InvalidId -> String:
    """`text` when it is 1 to `max` bytes of letters, digits, `.`, `_` and
    `-`, else `InvalidId`."""
    var n = text.byte_length()
    if n < 1 or n > max:
        raise InvalidId(max)
    for b in text.as_bytes():
        var ok = (
            (b >= 0x30 and b <= 0x39)
            or (b >= 0x41 and b <= 0x5A)
            or (b >= 0x61 and b <= 0x7A)
            or b == 0x2E
            or b == 0x5F
            or b == 0x2D
        )
        if not ok:
            raise InvalidId(max)
    return text


def _hex_digit(d: UInt8) -> UInt8:
    if d < 10:
        return 0x30 + d
    return 0x57 + d  # `a` is 0x61


def _short_hash(text: String) -> String:
    """The first `_HASH_CHARS` lower-case hex digits of SHA-256 of `text`."""
    var digest = sha256(Span(text.as_bytes()))
    var out = List[UInt8]()
    for i in range(_HASH_CHARS // 2):
        out.append(_hex_digit(digest[i] >> 4))
        out.append(_hex_digit(digest[i] & 0xF))
    return String(unsafe_from_utf8=Span(out))


struct SchedulerId(Copyable, Movable, Equatable, Comparable, Writable):
    """The id of a scheduler: 1 to 64 letters, digits, `.`, `_` or `-`."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def new(text: String) raises InvalidId -> Self:
        """The id `text`. Raises `InvalidId` when `text` is not an id."""
        return Self(_checked=_valid_id(text, _MAX_SCHEDULER))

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
        """Writes the id's text."""
        writer.write(self._v)


struct AcquireId(Copyable, Movable, Equatable, Comparable, Writable):
    """The id of an acquire: 1 to 128 letters, digits, `.`, `_` or `-`."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def new(text: String) raises InvalidId -> Self:
        """The id `text`. Raises `InvalidId` when `text` is not an id."""
        return Self(_checked=_valid_id(text, _MAX_ACQUIRE))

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
        """Writes the id's text."""
        writer.write(self._v)


struct HostName(Copyable, Movable, Equatable, Comparable, Writable):
    """The name of a host, chosen before it is launched. It is derived from
    the scheduler id and the acquire id, so the same acquire always gets the
    same name, and it starts with a prefix that only this scheduler's hosts
    carry: a provider that marks what it launches by name recognises its own
    by `HostName.prefix`."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def prefix(scheduler: SchedulerId) -> String:
        """The prefix of every host name of `scheduler`: `js-` and a short
        hash of its id."""
        return String("js-", _short_hash(scheduler.as_str()), "-")

    @staticmethod
    def parse(scheduler: SchedulerId, text: String) -> Optional[HostName]:
        """The name `text` if it is one `scheduler` derives: its prefix and 12
        lower-case hexadecimal digits. A name read back from a record or a
        provider, never a way to make one up."""
        var prefix = Self.prefix(scheduler)
        var head = prefix.byte_length()
        var bytes = text.as_bytes()
        if len(bytes) != head + _HASH_CHARS:
            return None
        var want = prefix.as_bytes()
        for i in range(head):
            if bytes[i] != want[i]:
                return None
        for i in range(head, len(bytes)):
            var b = bytes[i]
            if not ((b >= 0x30 and b <= 0x39) or (b >= 0x61 and b <= 0x66)):
                return None
        return Self(_checked=text)

    @staticmethod
    def derive(scheduler: SchedulerId, acquire: AcquireId) -> HostName:
        """The name of the host launched for `acquire` by `scheduler`: the
        prefix and a short hash of the acquire id."""
        return Self(
            _checked=String(Self.prefix(scheduler), _short_hash(acquire.as_str()))
        )

    def as_str(self) -> String:
        """The name as text."""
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
        """Writes the name's text."""
        writer.write(self._v)


struct HostRef(Copyable, Movable, Equatable, Comparable, Writable):
    """The provider's own id for a machine, opaque to the core."""

    var _v: String

    def __init__(out self, text: String):
        self._v = text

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
        """Writes the id's text."""
        writer.write(self._v)


@fieldwise_init
struct SignedIdentity(Copyable, Movable, Equatable, Writable):
    """The identity document a cloud's metadata service serves to the
    machine, and its signature, as served. It is public data, not a secret:
    anyone may read it, and only the cloud's key can make a signature that
    verifies."""

    # The document, as served.
    var document: String
    # The signature over the document, base64 text, as served.
    var signature: String

    def __eq__(self, other: Self) -> Bool:
        return self.document == other.document and self.signature == other.signature

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the identity as Rust's `Debug` does."""
        writer.write(
            "SignedIdentity { document: ",
            debug_quoted(self.document),
            ", signature: ",
            debug_quoted(self.signature),
            " }",
        )


@fieldwise_init
struct Hello(Copyable, Movable, Equatable, Writable):
    """What a machine's agent says in its first hello that a provider can
    match to one of its launches: the host name it was given, when it read one
    its instance id as its cloud spells it, and when it sent one the cloud's
    signed identity of the machine. The join token and every other secret of
    the hello are not part of it."""

    # The host name the agent was launched with.
    var name: String
    # The cloud's id of the machine, when the agent knows it.
    var instance_id: Optional[String]
    # The cloud's signed identity of the machine, when the agent sent one (an
    # agent sends one when started with `--identity-source`).
    var identity: Optional[SignedIdentity]

    def __eq__(self, other: Self) -> Bool:
        if self.name != other.name:
            return False
        if not _opt_str_eq(self.instance_id, other.instance_id):
            return False
        if self.identity is not None and other.identity is not None:
            return self.identity.value() == other.identity.value()
        return self.identity is None and other.identity is None

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the hello as Rust's `Debug` does."""
        writer.write("Hello { name: ", debug_quoted(self.name), ", instance_id: ")
        _write_opt_str(self.instance_id, writer)
        writer.write(", identity: ")
        if self.identity:
            writer.write("Some(", self.identity.value(), ")")
        else:
            writer.write("None")
        writer.write(" }")
