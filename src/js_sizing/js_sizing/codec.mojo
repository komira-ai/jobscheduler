# =============================================================================
# codec.mojo: the stored form of a `Summary`: one version byte, fixed
# little-endian fields and an FNV-1a checksum.
#
# The port of `crates/js-sizing/src/codec.rs`. Version 2 adds the 32 bytes of
# `minute_ring` before the checksum; a version 1 record (without it) still
# decodes, with every run taken as under a minute. Version 3 adds the 128 bytes
# of `cpu_peak_ring` after `minute_ring`; a version 1 or 2 record (without it)
# still decodes, with no run's peak measured, so its key books the median of
# its means. The same summary always encodes to the same bytes; anything that is
# not exactly such a record decodes to None and the key starts cold.
#
# What the port does differently from Rust: `Summary.encode` and
# `Summary.decode` are the free functions `encode_summary` and `decode_summary`
# (a Mojo struct cannot take methods from another module, and the record format
# is a module of its own), and the checksum is komira's `fnv1a_64`.
# =============================================================================

from hashing import fnv1a_64

from .key import Basis, Day
from .summary import MAX_DAY, MAX_SAMPLES, RAISE_ONLY_DAYS, Summary

comptime VERSION: UInt8 = 3
comptime SLOTS: Int = 9
comptime RING: Int = 32
comptime DAYS: Int = 8

# The length of a version 1 record: `SUMMARY_LEN` without `minute_ring` and
# `cpu_peak_ring`.
comptime SUMMARY_LEN_V1: Int = (
    1 + 1 + 8 + 8 + 4 + 8 + 8 + 4 + 8 + 4 + 8 * SLOTS + 8 * SLOTS + 8 * RING + 4 * DAYS + 8 * DAYS + 4 * RING + 8
)
# The length of a version 2 record: `SUMMARY_LEN` without `cpu_peak_ring`.
comptime SUMMARY_LEN_V2: Int = SUMMARY_LEN_V1 + RING
# The length of the stored form: version, basis, n_total, cpu_n, last_seen,
# oom_floor, floor_anchor, floor_day, last_kill_n, raise_only_until, chunk_max,
# chunk_held, ring, day_stamp, day_max, cpu_ring, minute_ring, cpu_peak_ring,
# checksum.
comptime SUMMARY_LEN: Int = SUMMARY_LEN_V2 + 4 * RING


def checksum(bytes: List[UInt8], length: Int) -> UInt64:
    """The FNV-1a 64-bit hash of the first `length` bytes of `bytes`."""
    var head = List[UInt8](capacity=length)
    for i in range(length):
        head.append(bytes[i])
    return fnv1a_64(Span(head))


def _put(mut out: List[UInt8], value: UInt64, width: Int):
    """`value` as `width` little-endian bytes."""
    for i in range(width):
        out.append(UInt8((value >> UInt64(8 * i)) & 0xFF))


struct _Cursor(Movable):
    """A position in a record whose length is known to hold every read."""

    var bytes: List[UInt8]
    var at: Int

    def __init__(out self, bytes: List[UInt8]):
        self.bytes = bytes.copy()
        self.at = 0

    def take(mut self, width: Int) -> UInt64:
        """The next `width` bytes as a little-endian number."""
        var value = UInt64(0)
        for i in range(width):
            value |= UInt64(self.bytes[self.at + i]) << UInt64(8 * i)
        self.at += width
        return value

    def u8(mut self) -> UInt8:
        return UInt8(self.take(1))

    def u32(mut self) -> UInt32:
        return UInt32(self.take(4))

    def u64(mut self) -> UInt64:
        return self.take(8)


def encode_summary(summary: Summary) -> List[UInt8]:
    """The stored form: `SUMMARY_LEN` bytes, deterministic."""
    var out = List[UInt8](capacity=SUMMARY_LEN)
    out.append(VERSION)
    if summary._basis == Basis.Cgroup:
        out.append(1)
    else:
        out.append(2)
    _put(out, summary.n_total, 8)
    _put(out, summary.cpu_n, 8)
    _put(out, UInt64(summary._last_seen.value), 4)
    _put(out, summary._oom_floor, 8)
    _put(out, summary.floor_anchor, 8)
    _put(out, UInt64(summary.floor_day.value), 4)
    # A kill is counted after its own sample, so the index is never 0.
    if summary.last_kill_n:
        _put(out, summary.last_kill_n.value(), 8)
    else:
        _put(out, 0, 8)
    _put(out, UInt64(summary.raise_only_until.value), 4)
    for i in range(SLOTS):
        _put(out, summary.chunk_max[i], 8)
    for i in range(SLOTS):
        _put(out, summary.chunk_held[i], 8)
    for i in range(RING):
        _put(out, summary.ring[i], 8)
    for i in range(DAYS):
        _put(out, UInt64(summary.day_stamp[i]), 4)
    for i in range(DAYS):
        _put(out, summary.day_max[i], 8)
    for i in range(RING):
        _put(out, UInt64(summary.cpu_ring[i]), 4)
    for i in range(RING):
        out.append(summary.minute_ring[i])
    for i in range(RING):
        _put(out, UInt64(summary.cpu_peak_ring[i]), 4)
    _put(out, checksum(out, len(out)), 8)
    return out^


def decode_summary(bytes: List[UInt8]) -> Optional[Summary]:
    """The summary stored in `bytes`, or None if they are not exactly one valid
    record: wrong length, unknown version or basis, bad checksum, or counters
    that contradict each other."""
    # The version a record of this length must carry.
    var expected: UInt8
    if len(bytes) == SUMMARY_LEN:
        expected = VERSION
    elif len(bytes) == SUMMARY_LEN_V2:
        expected = 2
    elif len(bytes) == SUMMARY_LEN_V1:
        expected = 1
    else:
        return None
    var reader = _Cursor(bytes)
    var version = reader.u8()
    var basis: Basis
    var basis_byte = reader.u8()
    if basis_byte == 1:
        basis = Basis.Cgroup
    elif basis_byte == 2:
        basis = Basis.MacFootprint
    else:
        return None
    var n_total = reader.u64()
    var cpu_n = reader.u64()
    var last_seen = Day(reader.u32())
    var oom_floor = reader.u64()
    var floor_anchor = reader.u64()
    var floor_day = Day(reader.u32())
    var last_kill = reader.u64()
    var raise_only_until = Day(reader.u32())
    var summary = Summary(basis, last_seen)
    for i in range(SLOTS):
        summary.chunk_max[i] = reader.u64()
    for i in range(SLOTS):
        summary.chunk_held[i] = reader.u64()
    for i in range(RING):
        summary.ring[i] = reader.u64()
    for i in range(DAYS):
        summary.day_stamp[i] = reader.u32()
    for i in range(DAYS):
        summary.day_max[i] = reader.u64()
    for i in range(RING):
        summary.cpu_ring[i] = reader.u32()
    if expected >= 2:
        for i in range(RING):
            summary.minute_ring[i] = reader.u8()
    if expected >= 3:
        for i in range(RING):
            summary.cpu_peak_ring[i] = reader.u32()
    var stored = reader.u64()
    var days = (
        last_seen.value <= MAX_DAY
        and floor_day.value <= MAX_DAY
        and raise_only_until.value <= MAX_DAY + RAISE_ONLY_DAYS
    )
    for i in range(DAYS):
        if summary.day_stamp[i] > MAX_DAY:
            days = False
    var sound = (
        version == expected
        and days
        and n_total <= MAX_SAMPLES
        and cpu_n <= MAX_SAMPLES
        and stored == checksum(bytes, len(bytes) - 8)
        and floor_anchor <= n_total
        and last_kill <= n_total
    )
    if not sound:
        return None
    summary.n_total = n_total
    summary.cpu_n = cpu_n
    summary._oom_floor = oom_floor
    summary.floor_anchor = floor_anchor
    summary.floor_day = floor_day
    if last_kill != 0:
        summary.last_kill_n = last_kill
    summary.raise_only_until = raise_only_until
    return summary^
