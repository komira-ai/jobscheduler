# =============================================================================
# admission/config.mojo: the settings of the load predicate and the flags that
# set some of them.
#
# The port of crates/js-sched/src/admission/config.rs. Departures from Rust,
# all of form and none of behaviour:
#
# - The window is `window_ns`, a duration in nanoseconds (Rust `Duration`).
#   Its milliseconds truncate as `Duration::as_millis` does, and are at least 1.
# - `apply_flag` raises `FlagError` where Rust returns `Err(FlagError)`.
# - Integers parse as Rust's `str::parse::<u32>` and `parse::<u64>` do: one
#   optional leading `+`, then one or more ASCII digits and nothing else, and
#   a value past the width of the field is refused.
# - `FlagError` quotes a value as Rust's `{:?}` of a `&str` does.
# - `window_usec`, `window_index`, `floor_of`, `cpu_limit`, `mem_limit`,
#   `cold_cap`, `scale` and `scale_up` are crate-private in Rust and public
#   here: Mojo has no crate privacy.
# =============================================================================

from js_types.sched import FarmTime, Resources

from ..load import DEFAULT_PACK_LIMIT_PERMILLE, MAX_BALANCE, MAX_PACK_LIMIT_PERMILLE

# The most CPU slack `--placement-cpu-slack` accepts, in thousandths: 2.0x of
# the cores.
comptime MAX_CPU_SLACK_PERMILLE: UInt32 = 1000

# ASCII `-`, `%`, `+`, `0` and `9`.
comptime _DASH: UInt8 = 45
comptime _PERCENT: UInt8 = 37
comptime _PLUS: UInt8 = 43
comptime _ZERO: UInt8 = 48
comptime _NINE: UInt8 = 57

# A millisecond, in nanoseconds.
comptime _NS_PER_MS: UInt64 = 1_000_000


@fieldwise_init
struct PlacementLoad(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """Whether placement reads the load."""

    var _v: UInt8

    # Admit and rank by measured and predicted load. The placement.
    comptime On = PlacementLoad(_v=0)
    # Admit by the booked rule: free booked CPUs, memory never summed. Not a
    # supported mode: an emergency switch for rollback, set through the
    # scheduler's `with_load_config`.
    comptime Off = PlacementLoad(_v=1)

    @staticmethod
    def default() -> Self:
        """`On`, the default."""
        return Self.On

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct LoadConfig(ImplicitlyCopyable, Copyable, Movable, Equatable):
    """The settings of the load predicate."""

    # Whether placement reads the load. Default `On`; `Off` is for rollback
    # only.
    var mode: PlacementLoad
    # The heartbeat interval `W`, in nanoseconds; readings are stale after
    # three of them and the cold cap counts per window. Default 5 s.
    var window_ns: UInt64
    # `f`, in thousandths: the covered leases are charged at least this share
    # of their predicted cores. Default 1000 (a constant-duty lease is charged
    # all of them); kept within 500 to 1000.
    var cpu_floor_permille: UInt32
    # `s_cpu`, in thousandths: the CPU the predicate lets a worker be charged
    # above its capacity (`--placement-cpu-slack`). Default 100 (1.1x); 0 is
    # 1.0x. At most 1000.
    var s_cpu_permille: UInt32
    # `s_mem`, in thousandths. Default 0.
    var s_mem_permille: UInt32
    # The most cold leases admitted per worker per window; empty is one per 32
    # cores of the worker, rounded up. At least 1.
    var cold_per_window: Optional[UInt32]
    # How much of a worker's memory, in thousandths, its active file pages may
    # count for in the working set (see `WorkerLoad.working_set_counted`).
    # Default 250; at most 1000.
    var file_share_permille: UInt32
    # Profile admission in CPU: a key with a learned curve is charged its cores
    # per minute and the predicate is checked over the next 30 minutes. The
    # operator's off switch for CPU, apart from the one for memory
    # (`profile_memory`): a switch that is off charges that resource flat, and
    # with both off the flat rule applies. Default on.
    var profile: Bool
    # Profile admission in memory: a key with a learned curve is charged the
    # curve's remaining maximum. Independent of `profile`. Default on.
    var profile_memory: Bool
    # `g`, in thousandths: a curve charges a lease at least this share of its
    # flat cores. Default 750; kept within 500 and `f`.
    var profile_floor_permille: UInt32
    # The node guard on flat memory (`d`, in thousandths): an action lease,
    # charged by a curve or flat, or a VM, whose booked memory is its flat
    # cost, is admitted only if the flat memory costs of every lease on the
    # worker (VMs at their bookings), its own included, stay within
    # `(1 + d) * C_mem`. Never applies to a whole-machine lease; a whole-host
    # lease runs alone and passes on its own cost; a VM also keeps the
    # booked-capacity rule. Empty turns it off. Default `0`: the sum of flat
    # costs stays within the worker's memory.
    var flat_memory_slack_permille: Optional[UInt32]
    # End a new lease's charge at its expected life: the P90 of its key's wall
    # minutes (read through `CurveSource.wall_minutes_p90`) plus this many
    # minutes, instead of charging it for the whole horizon. The lease's own
    # present minute is always charged. Empty turns it off. Default 2.
    var expected_life_delta_minutes: Optional[UInt32]
    # `--placement-score-balance`: how much of the other resource's leftover
    # the fit counts, as `b/2` of the binding term (the scorer's key 5).
    # Default 1; kept within 0 to 4.
    var score_balance: UInt32
    # `--placement-score-slack-tol-ppm`: the overshoot of a worker's capacity,
    # in parts per million of it, that key 1 ignores. Default 10,000 (1%).
    var score_slack_tol_ppm: UInt64
    # `--placement-key-share`: the share of a worker's CPU, in percent, that
    # one action key may take before key 4 prefers another worker. Default 25;
    # at most 100.
    var key_share_percent: UInt32
    # `--placement-pack-limit`: the share of a worker's capacity, in
    # thousandths, its bookings may reach with a new lease before the score
    # prefers another worker (after keys 1 and 2, before key 3). A worker
    # within it is packed (the fit, key 5, prefers the fullest); when no
    # candidate stays within it the lease goes to the least full by booked
    # share. Default 500 (0.5x); at most `MAX_PACK_LIMIT_PERMILLE` (1.0x).
    var pack_limit_permille: UInt32

    def __init__(out self):
        """The default settings."""
        self.mode = PlacementLoad.On
        self.window_ns = 5_000_000_000
        self.cpu_floor_permille = 1000
        self.s_cpu_permille = 100
        self.s_mem_permille = 0
        self.cold_per_window = None
        self.file_share_permille = 250
        self.profile = True
        self.profile_memory = True
        self.profile_floor_permille = 750
        self.flat_memory_slack_permille = Optional[UInt32](UInt32(0))
        self.expected_life_delta_minutes = Optional[UInt32](UInt32(2))
        self.score_balance = 1
        self.score_slack_tol_ppm = 10_000
        self.key_share_percent = 25
        self.pack_limit_permille = DEFAULT_PACK_LIMIT_PERMILLE

    @staticmethod
    def default() -> Self:
        """The default settings."""
        return Self()

    def __eq__(self, other: Self) -> Bool:
        return (
            self.mode == other.mode
            and self.window_ns == other.window_ns
            and self.cpu_floor_permille == other.cpu_floor_permille
            and self.s_cpu_permille == other.s_cpu_permille
            and self.s_mem_permille == other.s_mem_permille
            and self.cold_per_window == other.cold_per_window
            and self.file_share_permille == other.file_share_permille
            and self.profile == other.profile
            and self.profile_memory == other.profile_memory
            and self.profile_floor_permille == other.profile_floor_permille
            and self.flat_memory_slack_permille == other.flat_memory_slack_permille
            and self.expected_life_delta_minutes == other.expected_life_delta_minutes
            and self.score_balance == other.score_balance
            and self.score_slack_tol_ppm == other.score_slack_tol_ppm
            and self.key_share_percent == other.key_share_percent
            and self.pack_limit_permille == other.pack_limit_permille
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def normalised(self) -> Self:
        """These settings with each value brought into its range."""
        var out = self
        var floor = min(max(self.cpu_floor_permille, UInt32(500)), UInt32(1000))
        out.window_ns = max(self.window_ns, _NS_PER_MS)
        out.cpu_floor_permille = floor
        if self.cold_per_window:
            out.cold_per_window = Optional[UInt32](
                max(self.cold_per_window.value(), UInt32(1))
            )
        out.file_share_permille = min(self.file_share_permille, UInt32(1000))
        out.s_cpu_permille = min(self.s_cpu_permille, MAX_CPU_SLACK_PERMILLE)
        out.profile_floor_permille = min(
            max(self.profile_floor_permille, UInt32(500)), floor
        )
        out.score_balance = min(self.score_balance, MAX_BALANCE)
        out.key_share_percent = min(self.key_share_percent, UInt32(100))
        out.pack_limit_permille = min(
            self.pack_limit_permille, MAX_PACK_LIMIT_PERMILLE
        )
        return out

    def apply_flag(mut self, name: String, value: String) raises FlagError:
        """Sets the placement flag `name` (`--placement-score-balance`,
        `--placement-score-slack-tol-ppm`, `--placement-key-share`,
        `--placement-cpu-slack` or `--placement-pack-limit`, with or without
        the leading dashes) to `value`. Nothing changes on an error. The
        balance is 0 to 4, the key share 0 to 100 (a trailing `%` is allowed),
        the CPU slack 0 to 1000 thousandths (0 is 1.0x of the cores) and the
        pack limit 0 to 1000 thousandths of the capacity (500 is 0.5x); a
        value outside is refused rather than clamped, so a typo is not run.

        Raises:
            `FlagError` for another flag or a value out of range.
        """
        var nb = name.as_bytes()
        var start = 0
        while start < len(nb) and nb[start] == _DASH:
            start += 1
        var vb = value.as_bytes()
        if _tail_is(name, start, "placement-score-balance"):
            var n = _parse_uint(value, len(vb), UInt64(UInt32.MAX))
            if not n or UInt32(n.value()) > MAX_BALANCE:
                raise _invalid(name, value)
            self.score_balance = UInt32(n.value())
        elif _tail_is(name, start, "placement-score-slack-tol-ppm"):
            var n = _parse_uint(value, len(vb), UInt64.MAX)
            if not n:
                raise _invalid(name, value)
            self.score_slack_tol_ppm = n.value()
        elif _tail_is(name, start, "placement-cpu-slack"):
            var n = _parse_uint(value, len(vb), UInt64(UInt32.MAX))
            if not n or UInt32(n.value()) > MAX_CPU_SLACK_PERMILLE:
                raise _invalid(name, value)
            self.s_cpu_permille = UInt32(n.value())
        elif _tail_is(name, start, "placement-pack-limit"):
            var n = _parse_uint(value, len(vb), UInt64(UInt32.MAX))
            if not n or UInt32(n.value()) > MAX_PACK_LIMIT_PERMILLE:
                raise _invalid(name, value)
            self.pack_limit_permille = UInt32(n.value())
        elif _tail_is(name, start, "placement-key-share"):
            var end = len(vb)
            if end > 0 and vb[end - 1] == _PERCENT:
                end -= 1
            var n = _parse_uint(value, end, UInt64(UInt32.MAX))
            if not n or UInt32(n.value()) > 100:
                raise _invalid(name, value)
            self.key_share_percent = UInt32(n.value())
        else:
            raise FlagError.Unknown(name)

    def _window_millis(self) -> UInt64:
        return max(self.window_ns // _NS_PER_MS, UInt64(1))

    def window_usec(self) -> UInt64:
        """The window in microseconds: its milliseconds (at least 1) times a
        thousand. The milliseconds are at most `UInt64.MAX` over a million, so
        the product cannot pass `UInt64.MAX` and Rust's saturating multiply
        never saturates."""
        return self._window_millis() * 1000

    def window_index(self, now: FarmTime) -> UInt64:
        """The number of the window `now` falls in."""
        return now.as_millis() // self._window_millis()

    def floor_of(self, cores: UInt64) -> UInt64:
        """`f * cores`, rounded up."""
        return scale_up(cores, UInt64(self.cpu_floor_permille), 1000)

    def cpu_limit(self, capacity: Resources) -> UInt64:
        """`C_cpu * (1 + s_cpu)`."""
        return scale(
            capacity.cpu_millis, 1000 + UInt64(self.s_cpu_permille), 1000
        )

    def mem_limit(self, capacity: Resources) -> UInt64:
        """`C_mem * (1 + s_mem)`."""
        return scale(
            capacity.memory_bytes, 1000 + UInt64(self.s_mem_permille), 1000
        )

    def cold_cap(self, capacity: Resources) -> UInt32:
        """The cold leases a worker of `capacity` admits per window."""
        if self.cold_per_window:
            return max(self.cold_per_window.value(), UInt32(1))
        var cpu = capacity.cpu_millis
        var cap = cpu // 32_000
        if cpu % 32_000 != 0:
            cap += 1
        if cap > UInt64(UInt32.MAX):
            return UInt32.MAX
        return max(UInt32(cap), UInt32(1))


struct FlagError(Copyable, Movable, Equatable, Writable):
    """Why `LoadConfig.apply_flag` refused a flag: it is not a placement flag
    (`Unknown`), or the value is not a number in the flag's range
    (`Invalid`). It writes its message, as the Rust `Display` does."""

    # Whether the flag is not a placement flag.
    var _unknown: Bool
    # The flag.
    var flag: String
    # The value as given; empty for an unknown flag.
    var value: String

    def __init__(
        out self, *, unknown: Bool, var flag: String, var value: String
    ):
        self._unknown = unknown
        self.flag = flag^
        self.value = value^

    @staticmethod
    def Unknown(flag: String) -> Self:
        """Not a placement flag."""
        return Self(unknown=True, flag=flag, value=String())

    @staticmethod
    def Invalid(flag: String, value: String) -> Self:
        """The value is not a number in the flag's range."""
        return Self(unknown=False, flag=flag, value=value)

    def is_unknown(self) -> Bool:
        """Whether the flag is not a placement flag."""
        return self._unknown

    def __eq__(self, other: Self) -> Bool:
        return (
            self._unknown == other._unknown
            and self.flag == other.flag
            and self.value == other.value
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `unknown placement flag {flag}` or `{flag}: invalid value
        "{value}"`, the value quoted and escaped as Rust's `{:?}` of a `&str`
        does for ASCII: a backslash, a double quote, `\\n`, `\\r`, `\\t`, NUL
        as `\\0` and any other control character as `\\u{..}`. Other
        characters are written as they are."""
        if self._unknown:
            writer.write("unknown placement flag ", self.flag)
            return
        writer.write(self.flag, ": invalid value \"")
        for ch in self.value.codepoint_slices():
            if ch == "\\":
                writer.write("\\\\")
            elif ch == "\"":
                writer.write("\\\"")
            elif ch == "\n":
                writer.write("\\n")
            elif ch == "\r":
                writer.write("\\r")
            elif ch == "\t":
                writer.write("\\t")
            elif ch.byte_length() == 1 and _is_control(ch.as_bytes()[0]):
                _write_control(writer, ch.as_bytes()[0])
            else:
                writer.write(ch)
        writer.write("\"")


def _is_control(b: Byte) -> Bool:
    """Whether `b` is an ASCII control character (below 0x20, or 0x7f)."""
    return b < 0x20 or b == 0x7F


def _write_control(mut writer: Some[Writer], b: Byte):
    """Writes the ASCII control character `b` as Rust's `{:?}` does: `\\0`
    for NUL, else `\\u{..}` with its code in lowercase hex."""
    if b == 0:
        writer.write("\\0")
        return
    writer.write("\\u{")
    if b >= 16:
        writer.write(_hex_digit(Int(b >> 4)))
    writer.write(_hex_digit(Int(b & 15)), "}")


def _hex_digit(d: Int) -> String:
    """The lowercase hex digit of `d`, from 0 to 15."""
    if d < 10:
        return chr(d + 48)
    return chr(d + 87)


def _invalid(name: String, value: String) -> FlagError:
    return FlagError.Invalid(name, value)


def _tail_is(name: String, start: Int, literal: StaticString) -> Bool:
    """Whether `name` from byte `start` on is exactly `literal`."""
    var nb = name.as_bytes()
    var lb = literal.as_bytes()
    if len(nb) - start != len(lb):
        return False
    for i in range(len(lb)):
        if nb[start + i] != lb[i]:
            return False
    return True


def _parse_uint(
    text: String, end: Int, max_value: UInt64
) -> Optional[UInt64]:
    """The number in the first `end` bytes of `text` as Rust's `str::parse` reads an unsigned
    integer: one optional `+`, then one or more ASCII digits, and a value of at
    most `max_value`; empty when it is not."""
    var bytes = text.as_bytes()
    var i = 0
    if end > 0 and bytes[0] == _PLUS:
        i = 1
    if i >= end:
        return None
    var acc = UInt128(0)
    while i < end:
        var b = bytes[i]
        if b < _ZERO or b > _NINE:
            return None
        acc = acc * 10 + UInt128(b - _ZERO)
        if acc > UInt128(max_value):
            return None
        i += 1
    return Optional[UInt64](UInt64(acc))


def scale(value: UInt64, num: UInt64, den: UInt64) -> UInt64:
    """`value * num / den`, rounded down, computed in 128 bits and saturating
    at the largest `UInt64`."""
    var q = UInt128(value) * UInt128(num) // UInt128(den)
    if q > UInt128(UInt64.MAX):
        return UInt64.MAX
    return UInt64(q)


def scale_up(value: UInt64, num: UInt64, den: UInt64) -> UInt64:
    """`value * num / den`, rounded up, computed in 128 bits and saturating at
    the largest `UInt64`."""
    var p = UInt128(value) * UInt128(num)
    var d = UInt128(den)
    var q = p // d
    if p % d != 0:
        q += 1
    if q > UInt128(UInt64.MAX):
        return UInt64.MAX
    return UInt64(q)
