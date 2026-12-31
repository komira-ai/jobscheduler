# =============================================================================
# minute.mojo: the node minute row and the codec of an hour of them.
#
# The port of crates/js-usage/src/minute.rs. An hour row holds up to 60 minutes
# of one node. Layout (all integers little-endian): a version byte
# (`ROW_VERSION`), a count byte (1 to 60), then `count` entries of `ENTRY_LEN`
# bytes: the minute within the hour (1 byte, below 60, strictly ascending),
# `cpu_millis` (4), `ws_max_bytes` (8), `leases` (4).
#
# Differences from the Rust code: `encode_hour` takes the rows as a `List`
# in ascending minute order (the values of Rust's `BTreeMap` keyed by minute,
# in the order it iterates them); `decode_hour` takes the bytes as a `List`.
# =============================================================================

from .error import CodecError
from .hours import MINUTES_PER_HOUR

# The version byte of an hour row.
comptime ROW_VERSION: UInt8 = 1

# The bytes of one entry of an hour row.
comptime ENTRY_LEN: Int = 17


@fieldwise_init
struct NodeMinute(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """One wall minute of one node."""

    # Wall minutes since the Unix epoch.
    var minute: UInt64
    # Mean CPU the whole host was busy over the readings in the minute, in
    # millicores.
    var cpu_millis: UInt32
    # The largest working set read in the minute, in bytes.
    var ws_max_bytes: UInt64
    # The most leases running at once in any reading of the minute.
    var leases: UInt32

    def __eq__(self, other: Self) -> Bool:
        return (
            self.minute == other.minute
            and self.cpu_millis == other.cpu_millis
            and self.ws_max_bytes == other.ws_max_bytes
            and self.leases == other.leases
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes `NodeMinute { minute: .., cpu_millis: .., ws_max_bytes: ..,
        leases: .. }`."""
        writer.write(
            "NodeMinute { minute: ",
            self.minute,
            ", cpu_millis: ",
            self.cpu_millis,
            ", ws_max_bytes: ",
            self.ws_max_bytes,
            ", leases: ",
            self.leases,
            " }",
        )


def _put_le(mut out: List[UInt8], value: UInt64, width: Int):
    """Appends the low `width` bytes of `value`, least significant first."""
    for i in range(width):
        out.append(UInt8((value >> UInt64(8 * i)) & 0xFF))


def _get_le(bytes: List[UInt8], at: Int, width: Int) -> UInt64:
    """The `width` bytes of `bytes` from `at`, least significant first."""
    var value = UInt64(0)
    for i in range(width):
        value |= UInt64(bytes[at + i]) << UInt64(8 * i)
    return value


def encode_hour(rows: List[NodeMinute]) -> List[UInt8]:
    """The bytes of one hour row for `rows`, which are in ascending minute
    order and all lie in one hour (the caller groups them with `hour_of`)."""
    var count = len(rows)
    if count > Int(UInt8.MAX):
        count = Int(UInt8.MAX)
    var out = List[UInt8]()
    out.append(ROW_VERSION)
    out.append(UInt8(count))
    for i in range(len(rows)):
        _put_le(out, rows[i].minute % MINUTES_PER_HOUR, 1)
        _put_le(out, UInt64(rows[i].cpu_millis), 4)
        _put_le(out, rows[i].ws_max_bytes, 8)
        _put_le(out, UInt64(rows[i].leases), 4)
    return out^


def _saturating_minute(hour: UInt64, within: UInt64) -> UInt64:
    """`hour * 60 + within`, saturating at `UInt64.MAX`."""
    var base = UInt64.MAX
    if hour <= UInt64.MAX // MINUTES_PER_HOUR:
        base = hour * MINUTES_PER_HOUR
    if base > UInt64.MAX - within:
        return UInt64.MAX
    return base + within


def decode_hour(
    hour: UInt64, bytes: List[UInt8]
) raises CodecError -> List[NodeMinute]:
    """The minutes of the hour row `bytes`, which is hour `hour` since the
    epoch. Raises `CodecError` when the version is unknown, the length does not
    match the count, or the minutes are out of range or not ascending."""
    if len(bytes) < 2:
        raise CodecError.short()
    if bytes[0] != ROW_VERSION:
        raise CodecError.version(bytes[0])
    var count = Int(bytes[1])
    if count == 0 or count > 60 or len(bytes) - 2 != count * ENTRY_LEN:
        raise CodecError.length()
    var rows = List[NodeMinute](capacity=count)
    var have_previous = False
    var previous = UInt8(0)
    for i in range(count):
        var at = 2 + i * ENTRY_LEN
        var within = bytes[at]
        if UInt64(within) >= MINUTES_PER_HOUR:
            raise CodecError.minute()
        if have_previous and within <= previous:
            raise CodecError.order()
        have_previous = True
        previous = within
        rows.append(
            NodeMinute(
                minute=_saturating_minute(hour, UInt64(within)),
                cpu_millis=UInt32(_get_le(bytes, at + 1, 4)),
                ws_max_bytes=_get_le(bytes, at + 5, 8),
                leases=UInt32(_get_le(bytes, at + 13, 4)),
            )
        )
    return rows^
