# =============================================================================
# session.mojo: where a session secret comes from, and what the registry keeps
# of it.
#
# The port of crates/js-registry/src/session.rs. The registry never keeps a
# session secret: it keeps the SHA-256 of it (`SessionDigest`) and compares the
# digest of the secret a heartbeat presents with it in constant time.
#
# Differences from Rust:
#   - A secret is a `List[UInt8]` of `SECRET_BYTES` bytes, where Rust has a
#     `[u8; 32]`; `fresh` answers an `Optional` of it, as Rust answers an
#     `Option`.
#   - The constant-time comparison is komira's `constant_time_eq_n` in place of
#     `subtle`, the digest is komira's `sha256` in place of `sha2` and the
#     random bytes come from komira's `system_entropy` in place of `getrandom`.
#   - `SequentialSessions` counts in a cell behind an `ArcPointer` guarded by a
#     `SpinMutex`, where Rust uses an `AtomicU64`; its count stops at the
#     largest `UInt64` where Rust's counter would wrap (2^64 sessions).
#   - A `SessionDigest` is `Writable` as `SessionDigest(..)`.
# =============================================================================

from std.memory import ArcPointer

from crypto import constant_time_eq_n, hex_lower, sha256, system_entropy
from sync import SpinMutex

# The bytes of a session secret.
comptime SECRET_BYTES: Int = 32


trait SessionSource(Movable, Deinitable):
    """Where the registry gets the secret of a session. A fresh secret is
    unguessable; `None` says none could be made."""

    def fresh(self) -> Optional[List[UInt8]]:
        """A new secret of `SECRET_BYTES` bytes, or `None` when none can be
        made."""
        ...


struct OsSessions(SessionSource, Copyable, Movable):
    """Secrets from the operating system's random source."""

    def __init__(out self):
        """The source."""
        pass

    def fresh(self) -> Optional[List[UInt8]]:
        """`SECRET_BYTES` random bytes, or `None` when the system's source
        fails."""
        var bytes = List[UInt8](length=SECRET_BYTES, fill=0)
        try:
            system_entropy(Span(bytes))
        except:
            return Optional[List[UInt8]]()
        return Optional[List[UInt8]](bytes^)


struct _Counter(Movable):
    """The count of a `SequentialSessions`, with the lock that guards it."""

    var mutex: SpinMutex
    var n: UInt64

    def __init__(out self):
        self.mutex = SpinMutex()
        self.n = 0


struct SequentialSessions(SessionSource, Copyable, Movable):
    """A deterministic source for tests: the n-th secret is n as a big-endian
    number in the last 8 bytes, the first of them 1. Not for production: its
    secrets are guessable."""

    var _cell: ArcPointer[_Counter]

    def __init__(out self):
        """A source whose first secret is 1."""
        self._cell = ArcPointer[_Counter](_Counter())

    def fresh(self) -> Optional[List[UInt8]]:
        """The next secret."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var n = cell.n
        if n != UInt64.MAX:
            n += 1
        cell.n = n
        cell.mutex.unlock()
        var bytes = List[UInt8](length=SECRET_BYTES, fill=0)
        for i in range(8):
            bytes[SECRET_BYTES - 1 - i] = UInt8((n >> UInt64(8 * i)) & 0xFF)
        return Optional[List[UInt8]](bytes^)


def secret_text(bytes: List[UInt8]) -> String:
    """The lower-case hexadecimal text of `bytes`: the form a secret has on
    the wire (64 characters for a secret of `SECRET_BYTES`)."""
    return hex_lower(Span(bytes))


def _digest_bytes(secret: String) -> List[UInt8]:
    """The SHA-256 of the text of `secret`, as a list of 32 bytes."""
    var digest = sha256(Span(secret.as_bytes()))
    var out = List[UInt8]()
    for i in range(32):
        out.append(UInt8(digest[i]))
    return out^


struct SessionDigest(Copyable, Movable, Equatable, Writable):
    """The SHA-256 of a session secret: what the registry keeps in place of
    the secret. It writes `SessionDigest(..)`."""

    # The 32 bytes of the digest.
    var _bytes: List[UInt8]

    def __init__(out self, *, _bytes: List[UInt8]):
        self._bytes = _bytes.copy()

    @staticmethod
    def from_bytes(bytes: List[UInt8]) -> Self:
        """The digest that is `bytes`."""
        return Self(_bytes=bytes)

    @staticmethod
    def of(secret: String) -> Self:
        """The digest of `secret`."""
        return Self(_bytes=_digest_bytes(secret))

    def bytes(self) -> List[UInt8]:
        """The 32 bytes of the digest."""
        return self._bytes.copy()

    def matches(self, presented: String) -> Bool:
        """Whether `presented` is the secret this is the digest of, compared
        in constant time."""
        var other = _digest_bytes(presented)
        return constant_time_eq_n(Span(self._bytes), Span(other))

    def __eq__(self, other: Self) -> Bool:
        return constant_time_eq_n(Span(self._bytes), Span(other._bytes))

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `SessionDigest(..)`."""
        writer.write("SessionDigest(..)")


def session_digest(secret: String) -> List[UInt8]:
    """The digest the registry keeps of `secret`: its SHA-256, 32 bytes."""
    return _digest_bytes(secret)
