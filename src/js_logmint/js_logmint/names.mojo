# =============================================================================
# names.mojo: the names a mint is made of, each checked once: the bucket, the log prefix and the role; and the name a
# host is known by in the store, `host_segment`, with the host's own prefix under the log prefix, `host_prefix`.
#
# The port of crates/js-logmint/src/names.rs, with the layout's log prefix rule of crates/js-logstore/src/layout.rs
# (`JobPrefix::new(prefix, "job")`, which `LogPrefix::new` applies to a prefix alone). The bucket and the prefix go into
# the session policy's resource pattern, so neither may hold a character that would widen it (`*`, `?`, `$`, `{`) or
# break out of the JSON string (`"`, `\`, a control character): the bucket is `[a-z0-9.-]` and the prefix is
# `/`-separated segments of `[A-Za-z0-9._-]`.
# =============================================================================

from crypto import hex_lower, sha256

from ._rules import MAX_PREFIX_LEN, bucket_ok, segments_ok
from .error import LayoutError, NameError

comptime HOST_SEGMENT_PREFIX: String = "js-"
"""What every host segment begins with."""

comptime HOST_SEGMENT_DIGITS: Int = 32
"""The hex digits of the agent id's SHA-256 a host segment keeps."""

comptime MAX_ROLE_ARN_LEN: Int = 2048
"""The longest role ARN, in bytes."""


struct Bucket(Copyable, Equatable, Movable):
    """The bucket of the log store: 3 to 63 bytes of `[a-z0-9.-]`."""

    var _name: String

    def __init__(out self, *, var _checked: String):
        self._name = _checked^

    @staticmethod
    def new(name: String) raises NameError -> Bucket:
        """The bucket `name`. Raises `NameError.Bucket` when `name` is not 3 to 63 bytes of `[a-z0-9.-]`."""
        if not bucket_ok(name):
            raise NameError.Bucket
        return Bucket(_checked=name.copy())

    def as_str(self) -> String:
        """The bucket's name."""
        return self._name.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether both name the same bucket."""
        return self._name == other._name

    def __ne__(self, other: Self) -> Bool:
        """Whether they name different buckets."""
        return self._name != other._name


struct LogPrefix(Copyable, Equatable, Movable):
    """The configured log prefix `L`, with its trailing `/` (empty when there is none): every job's log objects have keys
    that begin with it."""

    var _text: String

    def __init__(out self, *, var _checked: String):
        self._text = _checked^

    @staticmethod
    def new(prefix: String) raises NameError -> LogPrefix:
        """The log prefix configured as `prefix` (without a leading or trailing `/`; empty for none), held to the
        object layout's rules. Raises `NameError.prefix` with the layout's reason when `prefix` breaks them: it is longer
        than 512 bytes, or has an empty, `.` or `..` segment or a byte outside `[A-Za-z0-9._-]`."""
        if prefix.byte_length() > MAX_PREFIX_LEN:
            raise NameError.prefix(LayoutError.PrefixTooLong)
        if prefix.byte_length() == 0:
            return LogPrefix(_checked=String(""))
        if not segments_ok(prefix):
            raise NameError.prefix(LayoutError.Prefix)
        return LogPrefix(_checked=prefix + "/")

    def as_str(self) -> String:
        """`L`: the prefix with its trailing `/`, or empty."""
        return self._text.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same prefix."""
        return self._text == other._text

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different prefixes."""
        return self._text != other._text


struct RoleArn(Copyable, Equatable, Movable):
    """The role `AssumeRole` assumes: an `arn:` value of printable ASCII, at most 2048 bytes."""

    var _arn: String

    def __init__(out self, *, var _checked: String):
        self._arn = _checked^

    @staticmethod
    def new(arn: String) raises NameError -> RoleArn:
        """The role `arn`. Raises `NameError.RoleArn` when it does not begin with `arn:`, is longer than 2048 bytes, or
        holds a byte that is not printable ASCII."""
        var bytes = arn.as_bytes()
        var valid = len(bytes) <= MAX_ROLE_ARN_LEN and arn.startswith("arn:")
        if valid:
            for i in range(len(bytes)):
                if bytes[i] <= UInt8(32) or bytes[i] >= UInt8(127):
                    valid = False
        if not valid:
            raise NameError.RoleArn
        return RoleArn(_checked=arn.copy())

    def as_str(self) -> String:
        """The ARN."""
        return self._arn.copy()

    def __eq__(self, other: Self) -> Bool:
        """Whether both are the same role."""
        return self._arn == other._arn

    def __ne__(self, other: Self) -> Bool:
        """Whether they are different roles."""
        return self._arn != other._arn


def host_segment(host: String) -> String:
    """The name a host is known by in the store: `js-` and the first 32 hex digits of the SHA-256 of its agent id. An
    agent id may be longer than a name the store takes, or hold characters it refuses; this name never does. The STS
    minter names the host's session with it, and `host_prefix` the host's own prefix."""
    var digest = sha256(host.as_bytes())
    var hex = hex_lower(Span(digest))
    return HOST_SEGMENT_PREFIX + String(hex[byte=0:HOST_SEGMENT_DIGITS])


def host_prefix(prefix: LogPrefix, host: String) raises NameError -> LogPrefix:
    """The host's own prefix under the log prefix `prefix`: `prefix`, `host_segment` and `/`. Two hosts' prefixes have the
    same length and differ, so neither is a prefix of the other. Raises `NameError.prefix` when `prefix` with the segment
    added is longer than the object layout allows."""
    return LogPrefix.new(prefix.as_str() + host_segment(host))
