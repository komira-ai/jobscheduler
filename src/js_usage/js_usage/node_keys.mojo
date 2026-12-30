# =============================================================================
# node_keys.mojo: the keys of the node series: the pack row of a node's hour
# and the rows beside it that each server instance writes.
#
# The port of the key half of crates/js-usage/src/store.rs: `NODE_PREFIX`,
# `MAX_NODE_HOUR`, `MAX_NODE_MINUTE`, `MAX_BUFFERED_PER_HOST`, `node_key`,
# `instance_key`, `InstanceTag` and `hour_of_key`. Unit of storage: one row per
# node per hour, key `usage/node/<host>/<hour>` with the hour since the epoch
# zero-padded to 10 digits (so a bytewise scan is in time order); beside it,
# `usage/node/<host>/<hour>/<instance>` holds what an instance wrote of a minute
# the pack held already with other figures. `js_usage.store` holds the series.
#
# Differences from the Rust code: the file is split from the series so that
# `js_usage.prune` can read the keys without the series; `hour_of_key` is public.
# =============================================================================

from js_types import HostId

from ._text import zero_padded
from .hours import MINUTES_PER_HOUR

# The key prefix of every node row.
comptime NODE_PREFIX: String = "usage/node/"

# The last hour a key can name (10 digits).
comptime MAX_NODE_HOUR: UInt64 = 9_999_999_999

# The last wall minute a series can hold: the last minute of `MAX_NODE_HOUR`.
comptime MAX_NODE_MINUTE: UInt64 = MAX_NODE_HOUR * MINUTES_PER_HOUR + 59

# The most minutes a `NodeBuffer` keeps per node while the store is down: one
# day.
comptime MAX_BUFFERED_PER_HOST: Int = 24 * 60

# The byte `/`.
comptime _SLASH: UInt8 = 0x2F

# The byte `-`.
comptime _DASH: UInt8 = 0x2D


struct InstanceTag(Copyable, Movable, Equatable, Comparable, Writable):
    """The name of one server instance's own rows of the node series: its start
    (wall milliseconds since the epoch), its process id, and which instance of
    that process it is, joined by `-`, so it is never a 10-digit hour and holds
    no `/`."""

    var _v: String

    def __init__(out self, *, _checked: String):
        self._v = _checked.copy()

    @staticmethod
    def started(started_ms: UInt64, pid: UInt32, nth: UInt32) -> Self:
        """The tag of the instance started at `started_ms` in process `pid`,
        the `nth` the process started (0 for the first)."""
        return Self(
            _checked=String(started_ms) + "-" + String(pid) + "-" + String(nth)
        )

    def as_str(self) -> String:
        """The tag as text."""
        return self._v.copy()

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
        """Writes the tag."""
        writer.write(self._v)


def host_prefix(host: HostId) -> String:
    """The key prefix of one node's rows."""
    return NODE_PREFIX + host.as_str() + "/"


def node_key(host: HostId, hour: UInt64) -> String:
    """The key of `host`'s row for `hour`."""
    return host_prefix(host) + zero_padded(hour, 10)


def instance_key(host: HostId, hour: UInt64, instance: InstanceTag) -> String:
    """The key of the row of `instance`'s own minutes of `host` in `hour`,
    beside the hour's pack (`node_key`)."""
    return node_key(host, hour) + "/" + instance.as_str()


def _is_hour(bytes: Span[Byte, _], start: Int, end: Int) -> Bool:
    """Whether the component `start` to `end` is an hour of a key: 10
    digits."""
    if end - start != 10:
        return False
    for i in range(start, end):
        if bytes[i] < 0x30 or bytes[i] > 0x39:
            return False
    return True


def _is_tag(bytes: Span[Byte, _], start: Int, end: Int) -> Bool:
    """Whether the component `start` to `end` is an `InstanceTag`: digits and
    at least one `-`."""
    var dashes = 0
    for i in range(start, end):
        if bytes[i] == _DASH:
            dashes += 1
        elif bytes[i] < 0x30 or bytes[i] > 0x39:
            return False
    return dashes > 0


def hour_of_key(key: String) -> Optional[UInt64]:
    """The hour a key under `NODE_PREFIX` names, a pack's (`<host>/<hour>`) or
    an instance row's (`<host>/<hour>/<instance>`), or empty for a key that is
    neither."""
    var bytes = key.as_bytes()
    var n = len(bytes)
    var last_start = 0
    for i in range(n):
        if bytes[i] == _SLASH:
            last_start = i + 1
    var hour_start = last_start
    var hour_end = n
    if _is_tag(bytes, last_start, n):
        # The hour is the component before the tag; with no `/` before it there
        # is none.
        if last_start == 0:
            return Optional[UInt64]()
        hour_end = last_start - 1
        hour_start = 0
        for i in range(hour_end):
            if bytes[i] == _SLASH:
                hour_start = i + 1
    if not _is_hour(bytes, hour_start, hour_end):
        return Optional[UInt64]()
    var hour = UInt64(0)
    for i in range(hour_start, hour_end):
        hour = hour * 10 + UInt64(bytes[i] - 0x30)
    return Optional[UInt64](hour)
