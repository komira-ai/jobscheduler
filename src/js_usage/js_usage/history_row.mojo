# =============================================================================
# history_row.mojo: the stored form of an `EndedRow`, and the two writes that
# record one.
#
# The port of crates/js-usage/src/history/row.rs. Layout, version 1, in this
# order: the version byte; the id (text); the profile key (optional text); the
# host (optional text); what was booked (optional: a byte 1 for the whole host or
# 0, then the CPU and the memory as varints); the queue wait, the run time (each
# an optional varint); the ended reason and the drain outcome (each its name as
# text); the give-ups, the estimated end (each an optional varint); the actual end
# (a varint); the estimate error (an optional zigzag varint); what was used
# (optional: the highest CPU, the highest memory and the mean CPU as varints);
# then, only when the row has one or has a later field, the CPU series (a byte 1,
# the granularity in seconds, the run length in microseconds, the partial flag, the
# number of points and each point, or a byte 0); then the class (a byte 1 and the
# text, or a byte 0); then the attempt (a byte 1 and a varint, or a byte 0); then
# the memory series (laid out as the CPU series, a point being MiB); then when the
# attempt started (a byte 1 and a varint of milliseconds, or a byte 0); then the
# placement's prediction (a byte 1, a varint length and that many bytes of
# `Prediction.encode`, or a byte 0); then how the attempt ended (a byte 1, the
# outcome state's name and the outcome reason's name as text, the reason's empty
# for none). A field is written only when the row has it or has a later field, each
# absent one before the last present written as a byte 0; a reader that finds no
# bytes where a field would start reads it as absent, and ignores bytes after the
# fields it knows, so a build reads the rows of an earlier and of a later one. A
# text is a varint length and that many bytes of UTF-8; a varint is little-endian
# base 128; a zigzag varint is the varint of `(n << 1) ^ (n >> 63)`.
#
# Differences from the Rust code:
# - `EndedRowError` is a tagged struct (a kind byte, the version byte and the
#   field's name, each a placeholder when the kind does not use it); build one with
#   the static method named after the variant in snake_case.
# - The reader is `js_usage._varint.ByteReader`, which keeps its first failure; a
#   read here raises it as `EndedRowError` straight after.
# - `ended_writes` is here and not with the keys, as it uses the encoding.
# =============================================================================

from js_types import CpuSeries, HostId, MemorySeries, Prediction

from ._utf8 import text_of
from ._varint import (
    ByteReader,
    READ_RANGE,
    READ_TRUNCATED,
    put_varint,
)
from .history import (
    AllocationId,
    Booked,
    DrainOutcome,
    EndedReason,
    EndedRow,
    JobOutcome,
    OutcomeReason,
    OutcomeState,
    Used,
    ended_id_key,
    ended_key,
)
from .key import ProfileKey

# The version byte this build writes and reads.
comptime ENDED_ROW_VERSION: UInt8 = 1


struct EndedRowError(Copyable, Movable, Equatable, Writable):
    """Why stored bytes are not an ended-allocation row."""

    # The version byte is not `ENDED_ROW_VERSION`.
    comptime VERSION: UInt8 = 0
    # The bytes end inside a field.
    comptime TRUNCATED: UInt8 = 1
    # A number does not fit its field.
    comptime RANGE: UInt8 = 2
    # The named field holds a value this build does not read.
    comptime FIELD: UInt8 = 3

    # Which variant this is.
    var kind: UInt8
    # The version byte found (`VERSION`); 0 for the others.
    var found: UInt8
    # The field's name (`FIELD`); empty for the others.
    var name: String

    def __init__(out self, *, kind: UInt8, found: UInt8, name: String):
        """The error of `kind` with its payload."""
        self.kind = kind
        self.found = found
        self.name = name.copy()

    @staticmethod
    def version(found: UInt8) -> Self:
        """The version byte `found` is not read by this build."""
        return Self(kind=Self.VERSION, found=found, name=String())

    @staticmethod
    def truncated() -> Self:
        """The bytes end inside a field."""
        return Self(kind=Self.TRUNCATED, found=0, name=String())

    @staticmethod
    def out_of_range() -> Self:
        """A number does not fit its field."""
        return Self(kind=Self.RANGE, found=0, name=String())

    @staticmethod
    def field(name: String) -> Self:
        """The field `name` holds a value this build does not read."""
        return Self(kind=Self.FIELD, found=0, name=name)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.found == other.found
            and self.name == other.name
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the Rust `Display` text of the variant."""
        if self.kind == Self.VERSION:
            writer.write(
                "ended-allocation row version ",
                Int(self.found),
                " is not read by this build",
            )
        elif self.kind == Self.TRUNCATED:
            writer.write("ended-allocation row is truncated")
        elif self.kind == Self.RANGE:
            writer.write("ended-allocation row holds a number out of range")
        else:
            writer.write("ended-allocation row holds a bad ", self.name)


def _put_text(mut out: List[UInt8], text: String):
    """Appends `text` as a varint length and its bytes."""
    var bytes = text.as_bytes()
    put_varint(out, UInt64(len(bytes)))
    for i in range(len(bytes)):
        out.append(bytes[i])


def _put_opt(mut out: List[UInt8], value: Optional[UInt64]):
    """Appends an optional varint."""
    if value:
        out.append(1)
        put_varint(out, value.value())
    else:
        out.append(0)


def _zigzag(n: Int64) -> UInt64:
    """`(n << 1) ^ (n >> 63)` as an unsigned number."""
    if n >= 0:
        return UInt64(n) * 2
    return UInt64(-(n + 1)) * 2 + 1


def _unzigzag(n: UInt64) -> Int64:
    """The signed number `_zigzag` made `n` of."""
    var half = Int64(n >> 1)
    if n & 1 == 0:
        return half
    return -half - 1


def _put_series(
    mut out: List[UInt8],
    granularity_secs: UInt32,
    run_usec: UInt64,
    partial: Bool,
    points: List[UInt64],
):
    """A series after its presence byte: the granularity, the run length, the
    partial flag, the number of points and each point."""
    put_varint(out, UInt64(granularity_secs))
    put_varint(out, run_usec)
    if partial:
        out.append(1)
    else:
        out.append(0)
    put_varint(out, UInt64(len(points)))
    for i in range(len(points)):
        put_varint(out, points[i])


def _cpu_points(series: CpuSeries) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(series.points)):
        out.append(UInt64(series.points[i]))
    return out^


def _memory_points(series: MemorySeries) -> List[UInt64]:
    var out = List[UInt64]()
    for i in range(len(series.points)):
        out.append(UInt64(series.points[i]))
    return out^


def encode(row: EndedRow) -> List[UInt8]:
    """The stored form of `row`."""
    var out = List[UInt8]()
    out.append(ENDED_ROW_VERSION)
    _put_text(out, row.id.as_str())
    if row.profile:
        out.append(1)
        _put_text(out, row.profile.value().as_str())
    else:
        out.append(0)
    if row.host:
        out.append(1)
        _put_text(out, row.host.value().as_str())
    else:
        out.append(0)
    if row.booked:
        var booked = row.booked.value()
        out.append(1)
        if booked.whole_host:
            out.append(1)
        else:
            out.append(0)
        put_varint(out, booked.cpu_milli)
        put_varint(out, booked.memory_bytes)
    else:
        out.append(0)
    _put_opt(out, row.queued_ms)
    _put_opt(out, row.run_ms)
    _put_text(out, row.ended_reason.name())
    _put_text(out, row.drain_outcome.name())
    if row.give_up_outcome:
        _put_opt(out, Optional[UInt64](UInt64(row.give_up_outcome.value())))
    else:
        out.append(0)
    _put_opt(out, row.estimated_end)
    put_varint(out, row.actual_end)
    if row.error_ms:
        _put_opt(out, Optional[UInt64](_zigzag(row.error_ms.value())))
    else:
        out.append(0)
    if row.used:
        var used = row.used.value()
        out.append(1)
        put_varint(out, used.cpu_milli)
        put_varint(out, used.memory_bytes)
        put_varint(out, used.cpu_mean_milli)
    else:
        out.append(0)
    var series = Optional[CpuSeries]()
    if row.cpu_series and row.cpu_series.value().is_well_formed():
        series = row.cpu_series.copy()
    var memory = Optional[MemorySeries]()
    if row.memory_series and row.memory_series.value().is_well_formed():
        memory = row.memory_series.copy()
    var end_on = Bool(row.end)
    var prediction_on = Bool(row.prediction) or end_on
    var started_on = Bool(row.started_ms) or prediction_on
    var memory_on = Bool(memory) or started_on
    var attempt_on = Bool(row.attempt) or memory_on
    var class_on = Bool(row.class_) or attempt_on
    if Bool(series) or class_on:
        if series:
            var cpu = series.value().copy()
            out.append(1)
            _put_series(
                out,
                cpu.granularity_secs,
                cpu.run_usec,
                cpu.partial,
                _cpu_points(cpu),
            )
        else:
            out.append(0)
    if class_on:
        if row.class_:
            out.append(1)
            _put_text(out, row.class_.value())
        else:
            out.append(0)
    if attempt_on:
        if row.attempt:
            _put_opt(out, Optional[UInt64](UInt64(row.attempt.value())))
        else:
            out.append(0)
    if memory_on:
        if memory:
            var held = memory.value().copy()
            out.append(1)
            _put_series(
                out,
                held.granularity_secs,
                held.run_usec,
                held.partial,
                _memory_points(held),
            )
        else:
            out.append(0)
    if started_on:
        _put_opt(out, row.started_ms)
    if prediction_on:
        if row.prediction:
            var bytes = row.prediction.value().encode()
            out.append(1)
            put_varint(out, UInt64(len(bytes)))
            for i in range(len(bytes)):
                out.append(bytes[i])
        else:
            out.append(0)
    if end_on:
        var end = row.end.value().copy()
        out.append(1)
        _put_text(out, end.state.name())
        if end.reason:
            _put_text(out, end.reason.value().name())
        else:
            _put_text(out, String())
    return out^


def _check(r: ByteReader) raises EndedRowError:
    """Raises the error of the reader's failure, if it has one."""
    if r.fault == READ_TRUNCATED:
        raise EndedRowError.truncated()
    if r.fault == READ_RANGE:
        raise EndedRowError.out_of_range()


def _byte(mut r: ByteReader) raises EndedRowError -> UInt8:
    """The next byte."""
    var b = r.byte()
    _check(r)
    return b


def _varint(mut r: ByteReader) raises EndedRowError -> UInt64:
    """The next varint."""
    var v = r.varint()
    _check(r)
    return v


def _u32(mut r: ByteReader) raises EndedRowError -> UInt32:
    """The next varint, which must fit 32 bits."""
    var v = _varint(r)
    if v > UInt64(UInt32.MAX):
        raise EndedRowError.out_of_range()
    return UInt32(v)


def _taken(mut r: ByteReader, n: UInt64) raises EndedRowError -> List[UInt8]:
    """The next `n` bytes, or `truncated` when fewer are left."""
    if n > UInt64(r.left()):
        raise EndedRowError.truncated()
    var out = List[UInt8]()
    for i in range(Int(n)):
        out.append(r.bytes[r.at + i])
    r.at += Int(n)
    return out^


def _text(mut r: ByteReader, field: String) raises EndedRowError -> String:
    """The next text, or `field` when it is not UTF-8."""
    var bytes = _taken(r, _varint(r))
    var text = text_of(bytes)
    if not text:
        raise EndedRowError.field(field)
    return text.value()


def _present(mut r: ByteReader, field: String) raises EndedRowError -> Bool:
    """Whether the optional field `field` is present: its presence byte."""
    var b = _byte(r)
    if b == 0:
        return False
    if b == 1:
        return True
    raise EndedRowError.field(field)


def _opt_varint(
    mut r: ByteReader, field: String
) raises EndedRowError -> Optional[UInt64]:
    """An optional varint."""
    if _present(r, field):
        return Optional[UInt64](_varint(r))
    return Optional[UInt64]()


@fieldwise_init
struct _Parts(Copyable, Movable):
    """A series as read: granularity, run length, partial flag, points."""

    var granularity: UInt32
    var run_usec: UInt64
    var partial: Bool
    var points: List[UInt64]


def _series_parts(
    mut r: ByteReader, field: String, largest_point: UInt64
) raises EndedRowError -> _Parts:
    """A series at the reader as its parts; `field` names it in a refusal of its
    flag, and a point above `largest_point` is out of range."""
    var granularity = _u32(r)
    var run_usec = _varint(r)
    var flag = _byte(r)
    if flag > 1:
        raise EndedRowError.field(field)
    var count = _varint(r)
    var points = List[UInt64]()
    var read = UInt64(0)
    while read < count:
        var point = _varint(r)
        if point > largest_point:
            raise EndedRowError.out_of_range()
        points.append(point)
        read += 1
    return _Parts(
        granularity=granularity,
        run_usec=run_usec,
        partial=flag == 1,
        points=points^,
    )


def _cpu_series(mut r: ByteReader) raises EndedRowError -> CpuSeries:
    """The CPU series at the reader, its points in sixteenths of a core."""
    var parts = _series_parts(r, "cpu_series", UInt64(UInt16.MAX))
    var points = List[UInt16]()
    for i in range(len(parts.points)):
        points.append(UInt16(parts.points[i]))
    var series = CpuSeries.new(
        parts.granularity, points^, parts.run_usec, parts.partial
    )
    if not series:
        raise EndedRowError.field("cpu_series")
    return series.value().copy()


def _memory_series(mut r: ByteReader) raises EndedRowError -> MemorySeries:
    """The memory series at the reader, its points in MiB."""
    var parts = _series_parts(r, "memory_series", UInt64(UInt32.MAX))
    var points = List[UInt32]()
    for i in range(len(parts.points)):
        points.append(UInt32(parts.points[i]))
    var series = MemorySeries.new(
        parts.granularity, points^, parts.run_usec, parts.partial
    )
    if not series:
        raise EndedRowError.field("memory_series")
    return series.value().copy()


def decode(bytes: List[UInt8]) raises EndedRowError -> EndedRow:
    """The row stored in `bytes`. Raises `EndedRowError` when `bytes` is not a
    version-1 row."""
    var r = ByteReader(bytes.copy())
    var version = _byte(r)
    if version != ENDED_ROW_VERSION:
        raise EndedRowError.version(version)
    var id_text = _text(r, "id")
    var id: AllocationId
    try:
        id = AllocationId.parse(id_text)
    except:
        raise EndedRowError.field("id")
    var profile = Optional[ProfileKey]()
    if _present(r, "profile"):
        var text = _text(r, "profile")
        try:
            profile = Optional[ProfileKey](ProfileKey.parse(text))
        except:
            raise EndedRowError.field("profile")
    var host = Optional[HostId]()
    if _present(r, "host"):
        var text = _text(r, "host")
        try:
            host = Optional[HostId](HostId.new(text))
        except:
            raise EndedRowError.field("host")
    var booked = Optional[Booked]()
    if _present(r, "booked"):
        var whole = _byte(r)
        if whole > 1:
            raise EndedRowError.field("booked")
        var cpu_milli = _varint(r)
        var memory_bytes = _varint(r)
        booked = Optional[Booked](
            Booked(
                whole_host=whole == 1,
                cpu_milli=cpu_milli,
                memory_bytes=memory_bytes,
            )
        )
    var queued_ms = _opt_varint(r, "queued_ms")
    var run_ms = _opt_varint(r, "run_ms")
    var reason = EndedReason.from_name(_text(r, "ended_reason"))
    if not reason:
        raise EndedRowError.field("ended_reason")
    var drain = DrainOutcome.from_name(_text(r, "drain_outcome"))
    if not drain:
        raise EndedRowError.field("drain_outcome")
    var give_up_outcome = Optional[UInt32]()
    if _present(r, "give_up_outcome"):
        give_up_outcome = Optional[UInt32](_u32(r))
    var estimated_end = _opt_varint(r, "estimated_end")
    var actual_end = _varint(r)
    var error_ms = Optional[Int64]()
    if _present(r, "error_ms"):
        error_ms = Optional[Int64](_unzigzag(_varint(r)))
    var used = Optional[Used]()
    if _present(r, "used"):
        var cpu_milli = _varint(r)
        var memory_bytes = _varint(r)
        var cpu_mean_milli = _varint(r)
        used = Optional[Used](
            Used(
                cpu_milli=cpu_milli,
                memory_bytes=memory_bytes,
                cpu_mean_milli=cpu_mean_milli,
            )
        )
    # A row from before a field ends where the field would start; bytes after the
    # fields this build knows are fields a later build added.
    var cpu_series = Optional[CpuSeries]()
    if r.left() != 0 and _present(r, "cpu_series"):
        cpu_series = Optional[CpuSeries](_cpu_series(r))
    var class_ = Optional[String]()
    if r.left() != 0 and _present(r, "class"):
        class_ = Optional[String](_text(r, "class"))
    var attempt = Optional[UInt32]()
    if r.left() != 0 and _present(r, "attempt"):
        attempt = Optional[UInt32](_u32(r))
    var memory_series = Optional[MemorySeries]()
    if r.left() != 0 and _present(r, "memory_series"):
        memory_series = Optional[MemorySeries](_memory_series(r))
    var started_ms = Optional[UInt64]()
    if r.left() != 0:
        started_ms = _opt_varint(r, "started_ms")
    # Bytes that are not a prediction read as none.
    var prediction = Optional[Prediction]()
    if r.left() != 0 and _present(r, "prediction"):
        prediction = Prediction.decode(_taken(r, _varint(r)))
    # A state name this build does not know reads as no outcome, a reason name it
    # does not know as no reason.
    var end = Optional[JobOutcome]()
    if r.left() != 0 and _present(r, "end"):
        var state = OutcomeState.from_name(_text(r, "end"))
        var named = OutcomeReason.from_name(_text(r, "end"))
        if state:
            end = Optional[JobOutcome](
                JobOutcome(state=state.value(), reason=named^)
            )
    return EndedRow(
        id=id^,
        profile=profile^,
        host=host^,
        booked=booked^,
        queued_ms=queued_ms^,
        run_ms=run_ms^,
        ended_reason=reason.value(),
        drain_outcome=drain.value(),
        give_up_outcome=give_up_outcome^,
        estimated_end=estimated_end^,
        actual_end=actual_end,
        error_ms=error_ms^,
        used=used^,
        cpu_series=cpu_series^,
        class_=class_^,
        attempt=attempt,
        memory_series=memory_series^,
        started_ms=started_ms^,
        prediction=prediction^,
        end=end^,
    )


@fieldwise_init
struct KeyedBytes(Copyable, Movable, Equatable):
    """A state-store key and the bytes to write under it."""

    # The key.
    var key: String
    # The bytes.
    var value: List[UInt8]

    def __eq__(self, other: Self) -> Bool:
        return self.key == other.key and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


def ended_writes(row: EndedRow) -> List[KeyedBytes]:
    """The two rows that record `row`: its index entry (`ended_id_key`, whose
    value is the row's key) and then the row itself (`ended_key`). They are what
    `EndedHistory.put` writes, for a writer that records the end in the same
    transaction as the change that ended the allocation."""
    var key = ended_key(row.actual_end, row.id)
    var out = List[KeyedBytes]()
    out.append(
        KeyedBytes(key=ended_id_key(row.id), value=List[UInt8](key.as_bytes()))
    )
    out.append(KeyedBytes(key=key^, value=encode(row)))
    return out^
