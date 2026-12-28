# =============================================================================
# job_id.mojo: the id of a job.
#
# The port of `js_types::job_id` (crates/js-types/src/job_id.rs). The id is the
# client's (1 to 100 bytes of letters, digits, `.`, `_` and `-`) or 128 bits
# the job store mints, written as 32 lowercase hex digits, which is itself a
# valid job id. It lives here, below every package that names a job, so the
# pure cores (the retry decision among them) take the same id the store keys a
# job's rows by.
#
# `JobId.minted` takes the 128 bits as a `List[UInt8]` (Rust: `[u8; 16]`) and
# writes two hex digits for each byte in it; pass 16 bytes.
# =============================================================================

from ._debug import debug_quoted

# The longest job id, in bytes. It leaves room for a 64-hex-digit key, a
# separator and a platform suffix of up to 35 bytes, and a container named
# `js-<16 hex digits>-<run id>` (the run id is the job id) stays within the 128
# bytes a container name may be here.
comptime MAX_JOB_ID_LEN: Int = 100

# The tags of a `JobIdFault`.
comptime _EMPTY: UInt8 = 0
comptime _TOO_LONG: UInt8 = 1
comptime _BYTE: UInt8 = 2


struct JobIdFault(ImplicitlyCopyable, Copyable, Equatable, Movable, Writable):
    """Why a text is not a job id: `Empty`, `TooLong(len)` or `Byte(at)`. Its
    text never holds the offered text.

    `len` is meaningful only for `TooLong` and `at` only for `Byte`; the other
    variants hold 0 in both."""

    var _tag: UInt8
    # `TooLong`: the length of the text, in bytes.
    var len: Int
    # `Byte`: the offset of the first byte outside the alphabet.
    var at: Int

    def __init__(out self, *, _tag: UInt8, len: Int, at: Int):
        self._tag = _tag
        self.len = len
        self.at = at

    @staticmethod
    def Empty() -> Self:
        """The text is empty."""
        return Self(_tag=_EMPTY, len=0, at=0)

    @staticmethod
    def TooLong(len: Int) -> Self:
        """Every byte is in the alphabet, and there are more than
        `MAX_JOB_ID_LEN` of them; `len` is the length of the text, in bytes."""
        return Self(_tag=_TOO_LONG, len=len, at=0)

    @staticmethod
    def Byte(at: Int) -> Self:
        """The byte at offset `at` (counted from 0, in bytes) is outside the
        alphabet; it is the first such byte, and it is reported before the
        length is judged, so the id of a non-ASCII character is refused at the
        first byte of the character."""
        return Self(_tag=_BYTE, len=0, at=at)

    def is_empty(self) -> Bool:
        """Whether this is `Empty`."""
        return self._tag == _EMPTY

    def is_too_long(self) -> Bool:
        """Whether this is `TooLong`."""
        return self._tag == _TOO_LONG

    def is_byte(self) -> Bool:
        """Whether this is `Byte`."""
        return self._tag == _BYTE

    def __eq__(self, other: Self) -> Bool:
        if self._tag != other._tag:
            return False
        if self._tag == _TOO_LONG:
            return self.len == other.len
        if self._tag == _BYTE:
            return self.at == other.at
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust message of the fault."""
        if self._tag == _EMPTY:
            writer.write("is empty")
        elif self._tag == _TOO_LONG:
            writer.write("is ", self.len, " bytes, more than ", MAX_JOB_ID_LEN)
        else:
            writer.write(
                "has a byte other than a letter, a digit, '.', '_' or '-' at offset ",
                self.at,
            )


@fieldwise_init
struct JobIdError(Copyable, Equatable, Movable, Writable):
    """Text that is not a job id: the text refused and what is wrong with it,
    and where. It writes `job id <text quoted> <fault>`."""

    # The text refused.
    var value: String
    # What is wrong with it, and where.
    var fault: JobIdFault

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value and self.fault == other.fault

    def __ne__(self, other: Self) -> Bool:
        return not self == other

    def write_to(self, mut writer: Some[Writer]):
        writer.write("job id ", debug_quoted(self.value), " ", self.fault)


struct JobId(Copyable, Comparable, Equatable, Movable, Writable):
    """The id of a job: 1 to 100 bytes of ASCII letters, digits, `.`, `_` and
    `-`. It is the key of the job's row and of its allocation's row as it is,
    so it never needs escaping."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked

    @staticmethod
    def parse(text: String) raises JobIdError -> Self:
        """The job id `text`. Raises `JobIdError` when `text` is empty, holds a
        byte outside the id alphabet (a non-ASCII character is such a byte; the
        first one is named by its offset, before the length is judged), or is
        longer than `MAX_JOB_ID_LEN` bytes."""
        var fault = _fault_of(text)
        if fault:
            raise JobIdError(text, fault.value())
        return Self(_checked=text)

    @staticmethod
    def minted(bits: List[UInt8]) -> Self:
        """The id minted from `bits` (16 bytes): 32 lowercase hex digits."""
        return Self(_checked=_hex(bits))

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


def _fault_of(text: String) -> Optional[JobIdFault]:
    """What is wrong with `text` as a job id, if anything: the offset of its
    first byte outside the alphabet, else that it is empty or too long."""
    var bytes = text.as_bytes()
    var n = len(bytes)
    for at in range(n):
        if not _is_id_byte(bytes[at]):
            return Optional[JobIdFault](JobIdFault.Byte(at))
    if n == 0:
        return Optional[JobIdFault](JobIdFault.Empty())
    if n > MAX_JOB_ID_LEN:
        return Optional[JobIdFault](JobIdFault.TooLong(n))
    return Optional[JobIdFault]()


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
    """`bits` as lowercase hex digits, two for each byte."""
    var alphabet = String("0123456789abcdef")
    var digits = alphabet.as_bytes()
    var out = String("")
    for i in range(len(bits)):
        out += chr(Int(digits[Int(bits[i] >> 4)]))
        out += chr(Int(digits[Int(bits[i] & 0x0F)]))
    return out^
