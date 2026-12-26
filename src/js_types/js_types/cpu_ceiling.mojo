# =============================================================================
# cpu_ceiling.mojo: an optional CPU ceiling for a job, as a multiple of its
# booked CPU, as an agent's operator sets it (`--cpu-ceiling`).
#
# The port of `js_types::cpu_ceiling` (crates/js-types/src/cpu_ceiling.rs).
# A job's CPU booking is what placement packs a host by and what the job is
# guaranteed; nothing holds a job below what it needs, and with no ceiling
# (the default) a job also uses every core no other job wants. A ceiling holds
# a job to the booking times the multiple; at a multiple of 1 a job is held to
# its booking.
#
# `CpuCeiling.parse` is Rust's `FromStr`: a plain decimal of digits, with at
# most three after a point.
# =============================================================================

from ._debug import debug_quoted

# The largest multiple a ceiling may be, in thousandths: a ceiling above it
# holds nothing a host has.
comptime _MOST_PERMILLE: UInt32 = 1_000_000

# The largest `UInt64`.
comptime _U64_MAX: UInt64 = UInt64(18446744073709551615)

comptime _NOT_A_MULTIPLE: UInt8 = 0
comptime _OUT_OF_RANGE: UInt8 = 1


struct CpuCeilingError(Copyable, Equatable, Movable, Writable):
    """Why a text is not a `CpuCeiling`. Both variants carry the text in
    `value`.

    `NotAMultiple`: the text is not a decimal number of at most three
    decimals, such as `1`, `1.5` or `2.25`. `OutOfRange`: the multiple is
    below 1, which would hold a job below what it booked and is guaranteed, or
    above 1000.
    """

    var _tag: UInt8
    # The text that was refused.
    var value: String

    def __init__(out self, *, _tag: UInt8, var value: String):
        self._tag = _tag
        self.value = value^

    @staticmethod
    def NotAMultiple(text: String) -> Self:
        """The text is not a decimal number of at most three decimals."""
        return Self(_tag=_NOT_A_MULTIPLE, value=text)

    @staticmethod
    def OutOfRange(text: String) -> Self:
        """The multiple is below 1 or above 1000."""
        return Self(_tag=_OUT_OF_RANGE, value=text)

    def is_not_a_multiple(self) -> Bool:
        """Whether this is `NotAMultiple`."""
        return self._tag == _NOT_A_MULTIPLE

    def is_out_of_range(self) -> Bool:
        """Whether this is `OutOfRange`."""
        return self._tag == _OUT_OF_RANGE

    def __eq__(self, other: Self) -> Bool:
        return self._tag == other._tag and self.value == other.value

    def write_to(self, mut writer: Some[Writer]):
        if self._tag == _NOT_A_MULTIPLE:
            writer.write(
                debug_quoted(self.value),
                " is not a multiple of the booking such as 1, 1.5 or 2.25 (at"
                " most three decimals)",
            )
        else:
            writer.write(
                "a CPU ceiling is a multiple of the booking from 1 to 1000,"
                " not ",
                self.value,
            )


struct CpuCeiling(
    Comparable, Copyable, Equatable, ImplicitlyCopyable, Movable, Writable
):
    """A CPU ceiling of a job as a multiple of its booked CPU, in thousandths:
    `1` (1000) holds a job to its booking, `2.5` (2500) to two and a half
    times it. At least 1, at most 1000, with at most three decimals
    (`CpuCeiling.parse`). It writes the multiple as it parses, with no
    trailing zero of its decimals."""

    var _v: UInt32

    def __init__(out self, *, _v: UInt32):
        """The ceiling of a number of thousandths already known to be in
        range."""
        self._v = _v

    @staticmethod
    def from_permille(permille: UInt32) -> Optional[Self]:
        """The ceiling at `permille` thousandths of the booking, when that is
        from 1 to 1000 times."""
        if permille >= 1000 and permille <= _MOST_PERMILLE:
            return Optional[Self](Self(_v=permille))
        return None

    @staticmethod
    def parse(text: String) raises CpuCeilingError -> Self:
        """The ceiling a text writes: digits, and when there is a point, one to
        three digits after it. Raises `NotAMultiple` for any other text and
        `OutOfRange` for a multiple below 1 or above 1000."""
        var bytes = text.as_bytes()
        var dot = -1
        for i in range(len(bytes)):
            if bytes[i] == UInt8(ord(".")):
                dot = i
                break
        var whole_end = len(bytes) if dot < 0 else dot
        var fraction_start = len(bytes) if dot < 0 else dot + 1
        var fraction_len = len(bytes) - fraction_start
        var shape = whole_end > 0
        for i in range(len(bytes)):
            if i != dot and not (bytes[i] >= 0x30 and bytes[i] <= 0x39):
                shape = False
        if not shape or fraction_len > 3 or (dot >= 0 and fraction_len == 0):
            raise CpuCeilingError.NotAMultiple(text)
        # A whole part past the range is held at a value past it, so that a
        # long run of digits cannot overflow.
        var whole = UInt64(0)
        for i in range(whole_end):
            whole = whole * 10 + UInt64(bytes[i] - 0x30)
            if whole > 1_000_001:
                whole = 1_000_001
        # At most three digits, each checked above, padded with zeros to
        # three.
        var thousandths = UInt64(0)
        for k in range(3):
            var digit = UInt64(0)
            if k < fraction_len:
                digit = UInt64(bytes[fraction_start + k] - 0x30)
            thousandths = thousandths * 10 + digit
        var permille = whole * 1000 + thousandths
        if permille < 1000 or permille > UInt64(_MOST_PERMILLE):
            raise CpuCeilingError.OutOfRange(text)
        return Self(_v=UInt32(permille))

    def permille(self) -> UInt32:
        """The multiple in thousandths of the booking."""
        return self._v

    def millis_of(self, cpu_millis: UInt64) -> Optional[UInt64]:
        """The most CPU a lease that booked `cpu_millis` may use under this
        ceiling, in thousandths of a core, rounded up; None when nothing was
        booked (no ceiling is written)."""
        if cpu_millis == 0:
            return None
        var most = UInt128(cpu_millis) * UInt128(self._v)
        var rounded = (most + 999) // 1000
        if rounded > UInt128(_U64_MAX):
            return Optional[UInt64](_U64_MAX)
        return Optional[UInt64](UInt64(rounded))

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __lt__(self, other: Self) -> Bool:
        return self._v < other._v

    def write_to(self, mut writer: Some[Writer]):
        var whole = self._v // 1000
        var part = self._v % 1000
        writer.write(Int(whole))
        if part != 0:
            var digits = String()
            digits.write(Int(part // 100), Int(part // 10 % 10), Int(part % 10))
            var keep = 3
            while keep > 0 and digits.as_bytes()[keep - 1] == UInt8(ord("0")):
                keep -= 1
            writer.write(".", String(digits[byte=0:keep]))
