# =============================================================================
# ids.mojo: the ids of jobs, allocations and server instances, the names of the
# clients that submit jobs, and where minted ids come from.
#
# The port of crates/js-jobs/src/ids.rs. A job id (`JobId`, defined in js_types
# so that the pure cores name the same type) is the client's (1 to 100 bytes of
# letters, digits, `.`, `_` and `-`) or 128 bits the store mints, written as 32
# lowercase hex digits, which is itself a valid job id. An allocation id is 128
# bits minted at every placement. Minted bits come from an `IdSource` the store
# is given: `RandomIds` in a service, `ScriptedIds` in tests. Nothing here keeps
# a counter, so no id depends on how often a process has started.
#
# Differences from the Rust code:
# - 128 bits are a `List[UInt8]` of 16 bytes (Rust: `[u8; 16]`); a list of
#   another length given to `AllocationId.from_bits` or `ScriptedIds` aborts.
#   An `AllocationId` holds the bits as two big-endian words, so its order is
#   the lexicographic order of the bytes, as Rust's derived order is.
# - `IdSource.mint` takes `self`, as the store holds its source behind a shared
#   handle: `RandomIds` keeps no state and `ScriptedIds` keeps its cursor in a
#   locked cell that every copy of the source shares.
# - Mojo's `system_entropy` raises an `Error` with no operating system code, so
#   a failed draw is a `MintError` whose code is `RANDOM_FAILED_CODE`. The
#   mapping of a draw to a mint is `mint_from_draw`, which a test calls with a
#   chosen code (Rust: `from_draw`).
# - `JobId`, `JobIdError` and `MAX_JOB_ID_LEN` are re-exported from js_types.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort

from crypto import system_entropy
from sync import SpinMutex

from js_types import JobId, JobIdError, MAX_JOB_ID_LEN

# The longest client name, in bytes.
comptime MAX_CLIENT_NAME_LEN: Int = 40

# The name of the client whose token is the server's own (`--token-file`).
comptime DEFAULT_CLIENT_NAME: StaticString = "default"

# The code of the `MintError` of a draw that failed (see the banner).
comptime RANDOM_FAILED_CODE: UInt32 = 1


def _is_id_byte(byte: UInt8) -> Bool:
    """Whether `byte` is in the job id alphabet."""
    return (
        (byte >= 0x61 and byte <= 0x7A)
        or (byte >= 0x41 and byte <= 0x5A)
        or (byte >= 0x30 and byte <= 0x39)
        or byte == 0x2E
        or byte == 0x5F
        or byte == 0x2D
    )


def _hex(bits: List[UInt8]) -> String:
    """`bits` as lowercase hex digits, two for each byte, high nibble first."""
    var alphabet = String("0123456789abcdef")
    var digits = alphabet.as_bytes()
    var out = String("")
    for i in range(len(bits)):
        out += chr(Int(digits[Int(bits[i] >> 4)]))
        out += chr(Int(digits[Int(bits[i] & 0x0F)]))
    return out^


struct ClientNameError(
    Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """Text that is not a client name. It does not repeat the text, which could
    be a secret written in the wrong place."""

    # Structs without a field are awkward to compare and copy; this one holds a
    # byte that is always 0.
    var _unit: UInt8

    def __init__(out self):
        """The error."""
        self._unit = 0

    def __eq__(self, other: Self) -> Bool:
        return True

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust message of the error."""
        writer.write(
            "a client name must be 1 to 40 bytes of letters, digits, '.', '_'"
            " and '-'"
        )


struct ClientName(Comparable, Copyable, Equatable, Movable, Writable):
    """The name of a client of the job service, as the server's configuration
    names it: 1 to 40 bytes of ASCII letters, digits, `.`, `_` and `-`. A job's
    record keeps the name of the client that submitted it."""

    var _v: String

    def __init__(out self, *, _checked: String):
        """The client name `_checked`, which the caller has checked."""
        self._v = _checked

    @staticmethod
    def parse(text: String) raises ClientNameError -> Self:
        """The client name `text`. Raises `ClientNameError` when `text` is
        empty, longer than `MAX_CLIENT_NAME_LEN` bytes, or holds a byte outside
        the alphabet of a job id."""
        var bytes = text.as_bytes()
        var n = len(bytes)
        if n < 1 or n > MAX_CLIENT_NAME_LEN:
            raise ClientNameError()
        for i in range(n):
            if not _is_id_byte(bytes[i]):
                raise ClientNameError()
        return Self(_checked=text)

    @staticmethod
    def default_client() -> Self:
        """The client named `DEFAULT_CLIENT_NAME`."""
        return Self(_checked=String(DEFAULT_CLIENT_NAME))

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
        """Writes the name."""
        writer.write(self._v)


struct InstanceId(Comparable, Copyable, Equatable, Movable, Writable):
    """The name of one server instance among those that share a store, as a
    claim it holds records it: the same text the dispatch queue records as a
    message's `claimed_by`. Two instances over one store are given two names."""

    var _v: String

    def __init__(out self, name: String):
        """The instance named `name`."""
        self._v = name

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
        """Writes the name."""
        writer.write(self._v)


def _word(bits: List[UInt8], at: Int) -> UInt64:
    """The 8 bytes of `bits` from `at`, as one big-endian word."""
    var word = UInt64(0)
    for i in range(8):
        word = (word << 8) | UInt64(bits[at + i])
    return word


struct AllocationId(
    Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """The id of one allocation: 128 bits minted when the job is placed. A job
    placed again after a requeue gets a new one, so the job id with the
    allocation id names one placement and a late report about an earlier one
    cannot be taken for the current one."""

    # The first 8 bytes, big-endian.
    var _hi: UInt64
    # The last 8 bytes, big-endian.
    var _lo: UInt64

    def __init__(out self, *, _hi: UInt64, _lo: UInt64):
        """The id of the two words."""
        self._hi = _hi
        self._lo = _lo

    @staticmethod
    def from_bits(bits: List[UInt8]) -> Self:
        """The allocation id of `bits`, which must be 16 bytes (anything else
        aborts: Rust's type holds exactly 16)."""
        if len(bits) != 16:
            abort("AllocationId.from_bits: an allocation id is 16 bytes")
        return Self(_hi=_word(bits, 0), _lo=_word(bits, 8))

    def bits(self) -> List[UInt8]:
        """The 128 bits, 16 bytes."""
        var out = List[UInt8]()
        for i in range(8):
            out.append(UInt8((self._hi >> UInt64(56 - 8 * i)) & 0xFF))
        for i in range(8):
            out.append(UInt8((self._lo >> UInt64(56 - 8 * i)) & 0xFF))
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self._hi == other._hi and self._lo == other._lo

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def __lt__(self, other: Self) -> Bool:
        if self._hi != other._hi:
            return self._hi < other._hi
        return self._lo < other._lo

    def __le__(self, other: Self) -> Bool:
        return not other < self

    def __gt__(self, other: Self) -> Bool:
        return other < self

    def __ge__(self, other: Self) -> Bool:
        return not self < other

    def write_to(self, mut writer: Some[Writer]):
        """Writes 32 lowercase hex digits."""
        writer.write(_hex(self.bits()))


@fieldwise_init
struct MintError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The system's random source failed to give bits."""

    # The source's error code (never 0).
    var code: UInt32

    def __eq__(self, other: Self) -> Bool:
        return self.code == other.code

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust message of the error."""
        writer.write("the system random source failed (code ", self.code, ")")


trait IdSource(Copyable, Movable, Deinitable):
    """Where the store's minted ids come from."""

    def mint(self) raises MintError -> List[UInt8]:
        """128 bits (16 bytes) no earlier call of any source has returned, as
        far as the source can tell. Raises `MintError` when the source cannot
        give them."""
        ...


def mint_from_draw(
    drawn: Optional[List[UInt8]], code: UInt32
) raises MintError -> List[UInt8]:
    """A draw as the source answers it: the bits when `drawn` holds them, else
    a `MintError` of `code`."""
    if drawn:
        return drawn.value().copy()
    raise MintError(code=code)


def _draw() -> Optional[List[UInt8]]:
    """16 bytes from the operating system; nothing when it fails."""
    var bits = List[UInt8](length=16, fill=0)
    try:
        system_entropy(Span(bits))
    except:
        return Optional[List[UInt8]]()
    return Optional[List[UInt8]](bits^)


struct RandomIds(Copyable, IdSource, ImplicitlyCopyable, Movable):
    """128 bits from the operating system's random source per id: two stores,
    two processes or two boots of one service mint the same id with odds of
    about one in 2^64 after 2^32 ids."""

    def __init__(out self):
        """The source."""
        pass

    def mint(self) raises MintError -> List[UInt8]:
        """16 random bytes; `MintError` of `RANDOM_FAILED_CODE` when the
        system's source fails."""
        return mint_from_draw(_draw(), RANDOM_FAILED_CODE)


struct _ScriptCell(Movable):
    """The script of a `ScriptedIds` and its cursor, under a lock, shared by
    every copy of the source."""

    var mutex: SpinMutex
    var script: List[List[UInt8]]
    var next: Int

    def __init__(out self, var script: List[List[UInt8]]):
        self.mutex = SpinMutex()
        self.script = script^
        self.next = 0


struct ScriptedIds(Copyable, IdSource, Movable):
    """A source that returns the ids it was given, in order, starting over
    after the last, so a test decides which mint collides. Every copy of a
    source shares one cursor. Test support, public because the tests of other
    packages use it."""

    var _cell: ArcPointer[_ScriptCell]

    def __init__(out self, first: List[UInt8], var rest: List[List[UInt8]]):
        """A source that returns `first`, then each of `rest`, then starts
        over. Every id must be 16 bytes (anything else aborts)."""
        if len(first) != 16:
            abort("ScriptedIds: an id is 16 bytes")
        var script = List[List[UInt8]]()
        script.append(first.copy())
        for i in range(len(rest)):
            if len(rest[i]) != 16:
                abort("ScriptedIds: an id is 16 bytes")
            script.append(rest[i].copy())
        self._cell = ArcPointer[_ScriptCell](_ScriptCell(script^))

    def mint(self) raises MintError -> List[UInt8]:
        """The next id of the script, starting over after the last."""
        ref cell = self._cell[]
        cell.mutex.lock()
        var bits = cell.script[cell.next % len(cell.script)].copy()
        cell.next += 1
        cell.mutex.unlock()
        return bits^
