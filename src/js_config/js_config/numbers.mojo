# =============================================================================
# numbers.mojo: the small value types and readers of the server's flags and
# keys: the CPU slack, the pack limit, the placement curves, the log level,
# the boot mode, the placement mode, the cold sizes per operating system, the
# host lists of the curves, cents, and the constants the settings default to.
#
# The port of crates/js-lease-server/src/config/{cpu_slack,pack_limit,
# log_level,placement,placement_curves,estimate_feed,retired,agent_setup}.rs,
# `BootMode` of config.rs and `cents` of file/section.rs.
#
# What differs from Rust:
#   - `Curves` is js-sched-placer's enum and `Placement`, `LogLevel` and
#     `BootMode` are clap `ValueEnum`s; each is a small struct over a number
#     here, with `name()` and a reader that takes the exact lowercase name.
#   - The settings types of js-sched (`LoadConfig` and the like) are not
#     ported: `CpuSlack` and `PackLimit` keep the thousandths and nothing else.
#   - A duration is a `UInt64` of milliseconds.
# =============================================================================

from js_config.refusal import BadValue, StartupError
from js_config.text import contains_word, quoted, rust_u64, sorted_words
from js_types.ids import HostId

# ---------------------------------------------------------------------------
# Constants
# ---------------------------------------------------------------------------

comptime DEFAULT_COLD_CPU_MILLIS: UInt64 = 22000
"""The CPU a queued job that names none books while nothing is known of it:
22 cores, in millicores (`--cold-cpu-millis`)."""

comptime DEFAULT_COLD_MEMORY_BYTES: UInt64 = 4294967296
"""The memory a queued job that names none books while nothing is known of it:
4 GiB (`--cold-memory-bytes`)."""

comptime COLD_MEMORY_LEAST: UInt64 = 1073741824
"""The least cold memory of an operating system: 1 GiB."""

comptime COLD_CPU_LEAST: UInt64 = 250
"""The least cold CPU of an operating system: a quarter core, in millicores."""

comptime COLD_CPU_MOST: UInt64 = 4294967295
"""The most cold CPU of an operating system: the most millicores a host can
report."""

comptime DEFAULT_HELLO_BURST: UInt32 = 60
"""The hellos one host may say in a burst (`--agent-hello-burst`)."""

comptime DEFAULT_HELLO_INTERVAL_MS: UInt64 = 1000
"""How often a host that spent its burst may say one more hello, in
milliseconds (`--agent-hello-interval`)."""

comptime MIN_TOKEN_BYTES: Int = 32
"""The fewest bytes of a token."""

comptime DEFAULT_PROFILE_STORE_BYTES: UInt64 = 268435456
"""The default of `--profile-store-bytes`."""

comptime DEFAULT_HISTORY_RETENTION_DAYS: UInt64 = 90
"""The default of `--history-retention-days`."""

comptime DEFAULT_BACKFILL_MARGIN_MS: UInt64 = 60000
"""The margin the backfill keeps spare unless set, in milliseconds."""

comptime DEFAULT_ALERT_REPEAT_MS: UInt64 = 3600000
"""How often an alert that keeps holding is sent again, in milliseconds."""

comptime DEFAULT_UNREACHABLE_AFTER_MS: UInt64 = 60000
"""The default of `--store-unreachable-after`, in milliseconds."""

comptime DEFAULT_SILENCE_LIMIT_MS: UInt64 = 1800000
"""The default of `server.silence_limit`: thirty minutes, in milliseconds."""

comptime MIN_SILENCE_LIMIT_MS: UInt64 = 600000
"""The shortest `server.silence_limit` an agent accepts: ten minutes."""

comptime MAX_SILENCE_LIMIT_MS: UInt64 = 604800000
"""The longest `server.silence_limit` an agent accepts: seven days."""

comptime MAX_BALANCE: UInt64 = 4
"""The largest `--score-balance` (js-sched's `MAX_BALANCE`)."""

comptime MAX_SLACK_TOLERANCE_PPM: UInt64 = 1000000
"""The largest `--score-slack-tolerance-ppm`."""

comptime MAX_KEY_SHARE_PERCENT: UInt64 = 100
"""The largest `--key-share-percent`."""

comptime WAIT_BOUND_REMOVED: StaticString = "the curve wait bound was removed: a job whose class books by its curve now waits until its curve fits a host, and is never booked by its flat number instead (drop the setting)"
"""Why `--curve-max-wait-seconds` is refused."""

comptime AGENTLESS_REMOVED: StaticString = "the agentless hosts-file pool was removed: run js-agent on each listed host and use --agent-pool-config, or a [[pool]] of kind = \"joined\" (with its shape and max_machines)"
"""Why `--pool-config` and an agentless pool are refused."""

comptime MIXED_UNSERVED: StaticString = "a mixed pool (a class that books part of a host) is not served by this server yet"
"""Why a pool of a class that books part of a host is refused."""

comptime LOG_LEVEL_MUST: StaticString = "must be error, warn, info, debug or trace"
"""What `server.log_level` must be; the whole reason of a refusal."""


# ---------------------------------------------------------------------------
# Decimals in thousandths: the CPU slack and the pack limit
# ---------------------------------------------------------------------------


def _decimal_thousandths(text: String) -> Optional[UInt64]:
    """`text` as a decimal of digits, then optionally a point and up to three
    digits, in thousandths; none for any other shape (an empty text, a sign, a
    space, an exponent, a trailing point, a second point, more than three
    decimals) and for a whole part above a million, which both users refuse."""
    var b = text.as_bytes()
    var n = len(b)
    var dot = -1
    for i in range(n):
        if b[i] == UInt8(ord(".")):
            dot = i
            break
    var whole_end = n
    var fraction_start = n
    if dot >= 0:
        whole_end = dot
        fraction_start = dot + 1
    if whole_end == 0:
        return None
    if n > 0 and b[n - 1] == UInt8(ord(".")):
        return None
    if n - fraction_start > 3:
        return None
    var whole = UInt64(0)
    for i in range(whole_end):
        if b[i] < UInt8(ord("0")) or b[i] > UInt8(ord("9")):
            return None
        whole = whole * 10 + UInt64(b[i] - UInt8(ord("0")))
        if whole > 1000000:
            # Keep reading to judge the shape; the value is refused anyway.
            whole = 1000001
    var thousandths = UInt64(0)
    var places = 0
    for i in range(fraction_start, n):
        if b[i] < UInt8(ord("0")) or b[i] > UInt8(ord("9")):
            return None
        thousandths = thousandths * 10 + UInt64(b[i] - UInt8(ord("0")))
        places += 1
    while places < 3:
        thousandths *= 10
        places += 1
    if whole > 1000000:
        return None
    return whole * 1000 + thousandths


def _scaled(total: UInt64) -> String:
    """`total` thousandths as a decimal with at least one decimal and no
    trailing zero after it: 1100 is `1.1`, 2000 is `2.0`, 5 is `0.005`."""
    var rest = Int(total % 1000)
    var digits = List[Int]()
    digits.append(rest // 100)
    digits.append((rest // 10) % 10)
    digits.append(rest % 10)
    var keep = 3
    while keep > 1 and digits[keep - 1] == 0:
        keep -= 1
    var out = String(total // 1000) + "."
    for i in range(keep):
        out += String(digits[i])
    return out^


@fieldwise_init
struct CpuSlack(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The CPU slack of the placement engine: the thousandths above a host's
    cores it may be charged, from 0 (1.0x) to 1000 (2.0x). It writes its
    multiplier, `1.1`."""

    var above_permille: UInt32
    """The thousandths above the cores."""

    @staticmethod
    def parse(text: String) raises BadValue -> CpuSlack:
        """The slack `text` writes as a multiplier: digits, and optionally a
        point and up to three more digits, from `1.0` to `2.0`. A sign, a
        space, an exponent or an empty text is refused with `cpu_slack must be
        a multiplier of the cores from 1.0 to 2.0, with at most three
        decimals, such as 1.1; got <text quoted>`."""
        var total = _decimal_thousandths(text)
        if total and total.value() >= 1000 and total.value() - 1000 <= 1000:
            return CpuSlack(UInt32(total.value() - 1000))
        raise BadValue(
            "cpu_slack must be a multiplier of the cores from 1.0 to 2.0, with"
            + " at most three decimals, such as 1.1; got "
            + quoted(text)
        )

    @staticmethod
    def default() -> CpuSlack:
        """The default of js-sched: 1.1x."""
        return CpuSlack(UInt32(100))

    def __eq__(self, other: Self) -> Bool:
        return self.above_permille == other.above_permille

    def __ne__(self, other: Self) -> Bool:
        return self.above_permille != other.above_permille

    def write_to(self, mut writer: Some[Writer]):
        writer.write(_scaled(UInt64(1000) + UInt64(self.above_permille)))


@fieldwise_init
struct PackLimit(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The pack limit of the placement engine: the thousandths of a host's
    capacity up to which it packs the fullest host, from 0 (0.0) to 1000
    (1.0). It writes its fraction, `0.5`."""

    var permille: UInt32
    """The thousandths of capacity."""

    @staticmethod
    def parse(text: String) raises BadValue -> PackLimit:
        """The limit `text` writes as a fraction: digits, and optionally a
        point and up to three more digits, from `0.0` to `1.0`. A sign, a
        space, an exponent or an empty text is refused with `pack_limit must
        be a fraction of the host's capacity from 0.0 to 1.0, with at most
        three decimals, such as 0.5; got <text quoted>`."""
        var total = _decimal_thousandths(text)
        if total and total.value() <= 1000:
            return PackLimit(UInt32(total.value()))
        raise BadValue(
            "pack_limit must be a fraction of the host's capacity from 0.0 to"
            + " 1.0, with at most three decimals, such as 0.5; got "
            + quoted(text)
        )

    @staticmethod
    def default() -> PackLimit:
        """The default of js-sched: 0.5."""
        return PackLimit(UInt32(500))

    def __eq__(self, other: Self) -> Bool:
        return self.permille == other.permille

    def __ne__(self, other: Self) -> Bool:
        return self.permille != other.permille

    def write_to(self, mut writer: Some[Writer]):
        writer.write(_scaled(UInt64(self.permille)))


# ---------------------------------------------------------------------------
# Enumerations of names
# ---------------------------------------------------------------------------


struct Curves(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether the placement books by a job's memory curve: `Off`, `Shadow`
    (judged and logged, not booked by) or `On`."""

    var _v: UInt8

    comptime Off = Curves(UInt8(0))
    comptime Shadow = Curves(UInt8(1))
    comptime On = Curves(UInt8(2))

    def __init__(out self, v: UInt8):
        self._v = v

    def name(self) -> String:
        """The text that names the mode: `off`, `shadow` or `on`."""
        if self._v == 0:
            return String("off")
        if self._v == 1:
            return String("shadow")
        return String("on")

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


def _curves_named(text: String) -> Optional[Curves]:
    if text == "off":
        return Curves.Off
    if text == "shadow":
        return Curves.Shadow
    if text == "on":
        return Curves.On
    return None


def parse_curves(text: String) raises BadValue -> Curves:
    """The mode `off`, `shadow` or `on`, exactly; any other text is refused
    with `placement_curves must be off, shadow or on; got <text quoted>`."""
    var mode = _curves_named(text)
    if mode:
        return mode.value()
    raise BadValue(
        "placement_curves must be off, shadow or on; got " + quoted(text)
    )


def parse_kind_curves(text: String) raises BadValue -> Curves:
    """The kind-curves mode `off`, `shadow` or `on`, exactly; any other text
    is refused with `placement_kind_curves must be off, shadow or on; got
    <text quoted>`. Its default is `on`."""
    var mode = _curves_named(text)
    if mode:
        return mode.value()
    raise BadValue(
        "placement_kind_curves must be off, shadow or on; got " + quoted(text)
    )


struct LogLevel(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The level of the server's log: `Error`, `Warn`, `Info` (the default),
    `Debug` or `Trace`."""

    var _v: UInt8

    comptime Error = LogLevel(UInt8(0))
    comptime Warn = LogLevel(UInt8(1))
    comptime Info = LogLevel(UInt8(2))
    comptime Debug = LogLevel(UInt8(3))
    comptime Trace = LogLevel(UInt8(4))

    def __init__(out self, v: UInt8):
        self._v = v

    @staticmethod
    def named(text: String) -> Optional[LogLevel]:
        """The level `text` names, exactly in lower case; none for any other
        text."""
        if text == "error":
            return LogLevel.Error
        if text == "warn":
            return LogLevel.Warn
        if text == "info":
            return LogLevel.Info
        if text == "debug":
            return LogLevel.Debug
        if text == "trace":
            return LogLevel.Trace
        return None

    def name(self) -> String:
        """The text that names the level."""
        if self._v == 0:
            return String("error")
        if self._v == 1:
            return String("warn")
        if self._v == 2:
            return String("info")
        if self._v == 3:
            return String("debug")
        return String("trace")

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


struct BootMode(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Whether this is a first start (`--boot initialise`) or a later one
    (`--boot resume`)."""

    var _v: UInt8

    comptime Initialise = BootMode(UInt8(0))
    comptime Resume = BootMode(UInt8(1))

    def __init__(out self, v: UInt8):
        self._v = v

    @staticmethod
    def named(text: String) -> Optional[BootMode]:
        """The mode `text` names (`initialise` or `resume`, exactly); none
        for any other text."""
        if text == "initialise":
            return BootMode.Initialise
        if text == "resume":
            return BootMode.Resume
        return None

    def name(self) -> String:
        """The text that names the mode."""
        if self._v == 0:
            return String("initialise")
        return String("resume")

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


struct Placement(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """The placement mode `--placement` and `server.placement` still take:
    `JsSched` (`js-sched`, the only placement) or the removed `Registry`."""

    var _v: UInt8

    comptime JsSched = Placement(UInt8(0))
    comptime Registry = Placement(UInt8(1))

    def __init__(out self, v: UInt8):
        self._v = v

    @staticmethod
    def named(text: String) -> Optional[Placement]:
        """The mode `text` names (`js-sched` or `registry`, exactly); none for
        any other text."""
        if text == "js-sched":
            return Placement.JsSched
        if text == "registry":
            return Placement.Registry
        return None

    def name(self) -> String:
        """The text that names the mode."""
        if self._v == 0:
            return String("js-sched")
        return String("registry")

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


def _drop_word(place: String) -> String:
    if place.startswith("--"):
        return String("flag")
    return String("key")


def placement_given(
    given: Optional[Placement], place: String
) raises StartupError -> Optional[String]:
    """The warning a given placement leaves, or the refusal of the removed
    one. None when none is given; for `js-sched` the warning `<place> is
    deprecated and does nothing: js-sched is the only placement (drop the
    flag)` (`key` when `place` is not a flag); for `registry` a refusal at
    `place`: `the registry placement mode was removed; js-sched is the only
    placement (drop the flag)`."""
    if not given:
        return None
    var drop = _drop_word(place)
    if given.value() == Placement.JsSched:
        return (
            place
            + " is deprecated and does nothing: js-sched is the only placement"
            + " (drop the "
            + drop
            + ")"
        )
    raise StartupError.at(
        place,
        "the registry placement mode was removed; js-sched is the only"
            + " placement (drop the "
        + drop
        + ")",
    )


def estimate_feed_deprecated(on: Bool, place: String) -> Optional[String]:
    """The warning of a turned-on `--estimate-feed` (or key) at `place`,
    naming the flag or key to drop; none when it is off."""
    if not on:
        return None
    return (
        place
        + " is deprecated and does nothing: no lease is costed by an estimate"
            + " any more (drop the "
        + _drop_word(place)
        + ")"
    )


def retired_ignored(item: String) -> String:
    """The line a given `item` (a flag, or a key with the file that holds it)
    that the server still accepts and no longer reads leaves at start."""
    return (
        item
        + " is ignored: agents are admitted by host certificate only (drop it)"
    )


# ---------------------------------------------------------------------------
# Cents
# ---------------------------------------------------------------------------


def cents(text: String) -> Optional[UInt64]:
    """`text` as cents: digits, then optionally a point and one or two
    digits (`5`, `5.5`, `5.25`); none for any other shape and for a number that
    does not fit `UInt64`."""
    var b = text.as_bytes()
    var n = len(b)
    var dot = -1
    for i in range(n):
        if b[i] == UInt8(ord(".")):
            dot = i
            break
    var whole_end = n
    var fraction_start = n
    if dot >= 0:
        whole_end = dot
        fraction_start = dot + 1
    if whole_end == 0:
        return None
    if n - fraction_start > 2:
        return None
    if n > 0 and b[n - 1] == UInt8(ord(".")):
        return None
    var value = UInt64(0)
    var overflow = False
    var places = 0
    for i in range(n):
        if i == dot:
            continue
        if b[i] < UInt8(ord("0")) or b[i] > UInt8(ord("9")):
            return None
        var digit = UInt64(b[i] - UInt8(ord("0")))
        if value > (UInt64.MAX - digit) // 10:
            overflow = True
        else:
            value = value * 10 + digit
        if i >= fraction_start:
            places += 1
    while places < 2:
        if value > UInt64.MAX // 10:
            overflow = True
        else:
            value = value * 10
        places += 1
    if overflow:
        return None
    return value


# ---------------------------------------------------------------------------
# The cold size of an operating system
# ---------------------------------------------------------------------------


@fieldwise_init
struct OsValue(Copyable, Movable, Equatable):
    """The value of one operating system: its name as a job's `os`
    constraint gives it, and its cold memory in bytes or cold CPU in
    millicores."""

    var os: String
    """The name of the operating system."""
    var value: UInt64
    """Bytes of memory or millicores of CPU."""

    def __eq__(self, other: Self) -> Bool:
        return self.os == other.os and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def cold_entry(os: String, bytes: UInt64) raises BadValue -> OsValue:
    """The cold memory `bytes` of the operating system `os`: a name that is
    not empty and bytes from 1073741824 (1 GiB). Refusals: `the operating
    system is empty`, `<os>: <bytes> is below the least, 1073741824 (1 GiB)`."""
    if os.byte_length() == 0:
        raise BadValue(String("the operating system is empty"))
    if bytes < COLD_MEMORY_LEAST:
        raise BadValue(
            os
            + ": "
            + String(bytes)
            + " is below the least, 1073741824 (1 GiB)"
        )
    return OsValue(os.copy(), bytes)


def cold_cpu_entry(os: String, millis: UInt64) raises BadValue -> OsValue:
    """The cold CPU `millis` of the operating system `os`: a name that is not
    empty and millicores from 250 (a quarter core) to 4294967295. Refusals:
    `the operating system is empty`, `<os>: <millis> is not from 250 (a
    quarter core) to 4294967295`."""
    if os.byte_length() == 0:
        raise BadValue(String("the operating system is empty"))
    if millis < COLD_CPU_LEAST or millis > COLD_CPU_MOST:
        raise BadValue(
            os
            + ": "
            + String(millis)
            + " is not from 250 (a quarter core) to 4294967295"
        )
    return OsValue(os.copy(), millis)


def parse_cold_on(text: String) raises BadValue -> OsValue:
    """One value of `--cold-memory-bytes-on`, `OS=BYTES`. Refusals: `must be
    OS=BYTES, such as macos=4294967296` (no `=`), `<bytes quoted> is not a
    whole number of bytes`, and those of `cold_entry`."""
    var at = text.find("=").or_else(-1)
    if at < 0:
        raise BadValue(String("must be OS=BYTES, such as macos=4294967296"))
    var os = String(text[byte=0:at])
    var bytes_text = String(text[byte = at + 1 :])
    var bytes = rust_u64(bytes_text)
    if not bytes:
        raise BadValue(quoted(bytes_text) + " is not a whole number of bytes")
    return cold_entry(os, bytes.value())


def parse_cold_cpu_on(text: String) raises BadValue -> OsValue:
    """One value of `--cold-cpu-millis-on`, `OS=MILLIS`. Refusals: `must be
    OS=MILLIS, such as macos=1000` (no `=`), `<millis quoted> is not a whole
    number of millicores`, and those of `cold_cpu_entry`."""
    var at = text.find("=").or_else(-1)
    if at < 0:
        raise BadValue(String("must be OS=MILLIS, such as macos=1000"))
    var os = String(text[byte=0:at])
    var millis_text = String(text[byte = at + 1 :])
    var millis = rust_u64(millis_text)
    if not millis:
        raise BadValue(
            quoted(millis_text) + " is not a whole number of millicores"
        )
    return cold_cpu_entry(os, millis.value())


def per_os(entries: List[OsValue]) raises BadValue -> List[OsValue]:
    """The value of each operating system `entries` names, sorted by name in
    byte order. An operating system named twice is refused with `<os> is
    given twice`, the first one met in `entries` order."""
    var names = List[String]()
    for entry in entries:
        if contains_word(names, entry.os):
            raise BadValue(entry.os + " is given twice")
        names.append(entry.os.copy())
    var sorted_names = sorted_words(names^)
    var out = List[OsValue]()
    for name in sorted_names:
        for entry in entries:
            if entry.os == name:
                out.append(OsValue(entry.os.copy(), entry.value))
                break
    return out^


# ---------------------------------------------------------------------------
# The placement curves of a server
# ---------------------------------------------------------------------------


@fieldwise_init
struct CurveSetting(Copyable, Movable):
    """The curve settings of a server: the mode, the kind-curves mode, and
    the hosts that book by a curve."""

    var mode: Curves
    """`placement_curves`."""
    var kinds: Curves
    """`placement_kind_curves`."""
    var hosts: List[String]
    """The hosts that book by a curve, sorted; empty means every host."""
    var memory_hosts: Optional[List[String]]
    """The hosts that book memory by a curve, sorted; none means every curve
    host."""

    @staticmethod
    def default() -> CurveSetting:
        """Curves off, kind curves on, every host."""
        return CurveSetting(
            Curves.Off, Curves.On, List[String](), Optional[List[String]]()
        )


def _named_hosts(names: List[String]) raises BadValue -> List[String]:
    """The host ids `names` hold, sorted. Refusals in order of the names:
    `holds an empty name`, the id's own refusal, `names <name quoted> twice`;
    then `must name at least one` for an empty list."""
    var named = List[String]()
    for name in names:
        if name.byte_length() == 0:
            raise BadValue(String("holds an empty name"))
        try:
            _ = HostId.new(name)
        except e:
            raise BadValue(String(e))
        if contains_word(named, name):
            raise BadValue("names " + quoted(name) + " twice")
        named.append(name.copy())
    if len(named) == 0:
        raise BadValue(String("must name at least one"))
    return sorted_words(named^)


def curve_hosts(names: Optional[List[String]]) raises BadValue -> List[String]:
    """The hosts that book by a curve: none given is every host (an empty
    list); a given list is read by `_named_hosts`' rules and returned sorted."""
    if not names:
        return List[String]()
    return _named_hosts(names.value())


def memory_curve_hosts(
    names: Optional[List[String]], hosts: List[String], curve_name: String
) raises BadValue -> Optional[List[String]]:
    """The hosts that book memory by a curve: none given is none (every curve
    host); a given list is read like the curve hosts and must sit inside
    `hosts` (empty `hosts` is every host). The first name outside, in sorted
    order, is refused with `names <host quoted>, which <curve_name> does not
    name`."""
    if not names:
        return None
    var named = _named_hosts(names.value())
    if len(hosts) > 0:
        for host in named:
            if not contains_word(hosts, host):
                raise BadValue(
                    "names "
                    + quoted(host)
                    + ", which "
                    + curve_name
                    + " does not name"
                )
    return Optional[List[String]](named^)
