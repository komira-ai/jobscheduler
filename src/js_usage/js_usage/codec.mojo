# =============================================================================
# codec.mojo: the stored form of one key's profile: the ring of runs and the day
# the key was last used. The fit is not stored; it is computed from the ring.
#
# The port of crates/js-usage/src/codec.rs. Layout, version 1: a version byte,
# the last-used day (varint), the run count (one byte), then per run its wall
# minutes (varint), its flag byte, its bucket count (one byte) and per bucket
# either a varint 0 (no record) or a varint `cores_milli + 1` followed by a
# varint of the working set. A varint is little-endian base 128, 7 bits a byte,
# high bit set on all but the last; the reader is the strict one of
# `js_usage._varint`. The flag byte is kept as it is, unknown bits included.
#
# Differences from the Rust code: `RowError` is a tagged struct (build one with
# the static method of its name: `RowError.truncated()`, `RowError.version(found)`,
# `RowError.out_of_range()` for Rust's `Range`); `decode` raises it and takes
# the bytes as a `List`. The reader's failure code is mapped to the error at
# each read, in the order Rust's `?` meets it.
# =============================================================================

from ._varint import (
    ByteReader,
    READ_RANGE,
    READ_TRUNCATED,
    put_varint,
)
from .ring import BUCKETS, Bucket, RING_RUNS, Ring, Run

# The version byte this build writes and reads.
comptime ROW_VERSION: UInt8 = 1


struct RowError(ImplicitlyCopyable, Copyable, Movable, Equatable, Writable):
    """Why a stored value is not a profile row."""

    # The version byte is not `ROW_VERSION`.
    comptime VERSION: UInt8 = 0
    # The value ends inside a field.
    comptime TRUNCATED: UInt8 = 1
    # A number does not fit its field.
    comptime RANGE: UInt8 = 2
    # More runs or buckets than a ring holds.
    comptime TOO_MANY: UInt8 = 3
    # Bytes follow the last run.
    comptime TRAILING: UInt8 = 4

    # Which variant this is.
    var kind: UInt8
    # The version byte found (`VERSION`); 0 for the others.
    var found: UInt8

    def __init__(out self, *, kind: UInt8, found: UInt8):
        """The error of `kind` that found the version byte `found`."""
        self.kind = kind
        self.found = found

    @staticmethod
    def version(found: UInt8) -> Self:
        """The version byte `found` is not `ROW_VERSION`."""
        return Self(kind=Self.VERSION, found=found)

    @staticmethod
    def truncated() -> Self:
        """The value ends inside a field."""
        return Self(kind=Self.TRUNCATED, found=0)

    @staticmethod
    def out_of_range() -> Self:
        """A number does not fit its field."""
        return Self(kind=Self.RANGE, found=0)

    @staticmethod
    def too_many() -> Self:
        """More runs or buckets than a ring holds."""
        return Self(kind=Self.TOO_MANY, found=0)

    @staticmethod
    def trailing() -> Self:
        """Bytes follow the last run."""
        return Self(kind=Self.TRAILING, found=0)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.found == other.found

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant."""
        if self.kind == Self.VERSION:
            writer.write(
                "profile row version ", Int(self.found), " is not supported"
            )
        elif self.kind == Self.TRUNCATED:
            writer.write("profile row is truncated")
        elif self.kind == Self.RANGE:
            writer.write("profile row holds a number out of range")
        elif self.kind == Self.TOO_MANY:
            writer.write("profile row holds more runs or buckets than a ring")
        else:
            writer.write("profile row has bytes after its last run")


@fieldwise_init
struct Row(Copyable, Movable, Equatable):
    """A decoded profile row."""

    # The day (since the Unix epoch) the key was last used.
    var last_used_day: UInt64
    # The key's runs.
    var ring: Ring

    def __eq__(self, other: Self) -> Bool:
        return (
            self.last_used_day == other.last_used_day
            and self.ring == other.ring
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def encode(last_used_day: UInt64, ring: Ring) -> List[UInt8]:
    """The stored form of `ring`, last used on `last_used_day`."""
    var out = List[UInt8]()
    out.append(ROW_VERSION)
    put_varint(out, last_used_day)
    # The ring holds at most RING_RUNS runs, each of at most BUCKETS buckets.
    out.append(UInt8(len(ring)))
    for i in range(len(ring)):
        var run = ring.run_at(i)
        put_varint(out, UInt64(run.wall_minutes))
        out.append(run.flags)
        out.append(UInt8(len(run.buckets)))
        for b in range(len(run.buckets)):
            if run.buckets[b]:
                var bucket = run.buckets[b].value()
                put_varint(out, UInt64(bucket.cores_milli) + 1)
                put_varint(out, bucket.ws_bytes)
            else:
                put_varint(out, 0)
    return out^


def _check(reader: ByteReader) raises RowError:
    """Raises the error of the reader's failure, if it has one."""
    if reader.fault == READ_TRUNCATED:
        raise RowError.truncated()
    if reader.fault == READ_RANGE:
        raise RowError.out_of_range()


def decode(bytes: List[UInt8]) raises RowError -> Row:
    """The row stored in `bytes`. Raises `RowError` when `bytes` is not a
    version-1 row."""
    var r = ByteReader(bytes.copy())
    var version = r.byte()
    _check(r)
    if version != ROW_VERSION:
        raise RowError.version(version)
    var last_used_day = r.varint()
    _check(r)
    var runs = Int(r.byte())
    _check(r)
    if runs > RING_RUNS:
        raise RowError.too_many()
    var ring = Ring()
    for _ in range(runs):
        var wall = r.varint()
        _check(r)
        if wall > UInt64(UInt32.MAX):
            raise RowError.out_of_range()
        var flags = r.byte()
        _check(r)
        var count = Int(r.byte())
        _check(r)
        if count > BUCKETS:
            raise RowError.too_many()
        var buckets = List[Optional[Bucket]]()
        for _ in range(count):
            var cores = r.varint()
            _check(r)
            if cores == 0:
                buckets.append(Optional[Bucket]())
                continue
            if cores - 1 > UInt64(UInt32.MAX):
                raise RowError.out_of_range()
            var ws = r.varint()
            _check(r)
            buckets.append(
                Optional[Bucket](
                    Bucket(cores_milli=UInt32(cores - 1), ws_bytes=ws)
                )
            )
        ring.push_run(
            Run(
                wall_minutes=UInt32(wall),
                flags=flags,
                buckets=buckets^,
            )
        )
    if r.left() != 0:
        raise RowError.trailing()
    return Row(last_used_day=last_used_day, ring=ring^)
