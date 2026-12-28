# =============================================================================
# result_fields.mojo: the result fields of a job row.
#
# The port of crates/js-jobs/src/codec/result_fields.rs: tags 31 (the reason) to
# 40 (the usage), 43 (the stream lengths), 58 (the code of an input that failed,
# `rootfs_fields`), 60 to 62 (the CPU throttle counters, the CPU pressure and the
# CPU peak of the usage), 64 (the CPU series), 65 (the memory series), 74 (the
# swap peak of the usage), 85 (the open-file peak) and 86 (whether the memory
# series counts swap). They are written only when the job has a result, and the
# reason is what says it has one: a row without it, as every row written before
# results were stored, reads with no result.
#
# Tags 60 to 62, 74 and 85 are written only for a usage that has the value, and
# read only beside tag 40: a row with one of them and no tag 40 reads with no
# usage (the tag is still consumed). A build from before a tag keeps it as a
# field it does not know and writes it back unchanged.
#
# Tag 64 is the job's CPU series as its host reported it: written when the
# result has a well-formed one, whether or not it has a usage, and read whenever
# the row holds it. Its value is the granularity in seconds (`u16`), the run
# length in microseconds (`u64`), the partial flag (a byte, 0 or 1), then each
# point (`u16`), all big-endian: 11 bytes and two for each point, so 267 bytes
# for the most a series holds (128 points). Tag 65 is the memory series, written
# and read as tag 64 is, with the same 11-byte head and each point a `u32` (523
# bytes for 128 points). Tag 86 says the memory series counts the job's pages in
# swap: a byte 1, written only beside such a series and read only beside tag 65.
#
# The reason is a byte: 0 an exit, 1 the wall limit, 2 the job's memory, 3 a
# cancel, 4 a failed input and 5 its host's memory. A build from before a code
# reads a row with it as a later build's (`DecodeError.newer()`).
#
# Differences from the Rust code:
# - A `Duration` of the result (the usage's CPU time and CPU pressure) is a
#   `UInt64` of nanoseconds (`cpu_time_ns`, `cpu_pressure_some_ns`) and is
#   written and read through `StoreTime`, so a time of more than a `UInt64` of
#   nanoseconds reads as `BadValue` (see core.mojo).
# - The job-row tags 31 to 43 are those of `tags.mojo`; the tags of Rust's
#   `job_result_tag` are public `JOB_RESULT_*` constants of this module.
# - `put_result` and `take_result` are public (the job row module imports them);
#   `Fields.opt` closures are the typed methods of core.mojo or a private reader
#   over `take_raw`. The reads keep the Rust order, so the tags consumed and the
#   error that wins are the same.
# - `as_chunks` is an index loop.
# =============================================================================

from js_state import StoreTime
from js_types import CpuSeries, MemorySeries

from ..result import (
    CpuPeak,
    CpuThrottle,
    JobResult,
    JobTiming,
    LogLengths,
    ResourceUsage,
)
from ..states import ResultReason
from .core import (
    Fields,
    Writer,
    be_u64,
    bool_of,
    byte_of,
    push_be,
    time_bytes,
    time_of,
    u64_of,
)
from .error import DecodeError
from .rootfs_fields import JOB_ROOTFS_RESULT_INPUT_FAILURE
from .tags import (
    JOB_RESULT_ENDED_AT,
    JOB_RESULT_EXIT_CODE,
    JOB_RESULT_LOGS,
    JOB_RESULT_PLACED_AT,
    JOB_RESULT_QUEUED_AT,
    JOB_RESULT_REASON,
    JOB_RESULT_STARTED_AT,
    JOB_RESULT_STDERR,
    JOB_RESULT_STDOUT,
    JOB_RESULT_TRUNCATED,
    JOB_RESULT_USAGE,
)

# ---- the tags --------------------------------------------------------------

# The CPU throttle counters of the job's control group (16 bytes: the periods, then the throttled periods).
comptime JOB_RESULT_CPU_THROTTLE: UInt16 = 60
# The time some task of the group waited for a CPU (time).
comptime JOB_RESULT_CPU_PRESSURE_SOME: UInt16 = 61
# The most CPU the group used over a window of its run (16 bytes: the millicores, then the window in microseconds).
comptime JOB_RESULT_CPU_PEAK: UInt16 = 62
# The job's CPU series.
comptime JOB_RESULT_CPU_SERIES: UInt16 = 64
# The job's non-file memory series.
comptime JOB_RESULT_MEMORY_SERIES: UInt16 = 65
# The most swap the group held at once, in bytes (u64).
comptime JOB_RESULT_SWAP_PEAK: UInt16 = 74
# The most open files the job's processes held together (u64).
comptime JOB_RESULT_OPEN_FILES_PEAK: UInt16 = 85
# Whether the memory series counts the job's pages in swap (a byte 1).
comptime JOB_RESULT_MEMORY_SERIES_SWAP: UInt16 = 86

# The bytes of a time value: whole seconds (`u64`) and nanoseconds (`u32`).
comptime _TIME_LEN: Int = 12
# The bytes of a lengths value: four `u64`.
comptime _LOGS_LEN: Int = 32
# The bytes of a series value before its points.
comptime _SERIES_HEAD_LEN: Int = 11


# ---- writing ---------------------------------------------------------------


def put_result(mut row: Writer, result: Optional[JobResult]):
    """Puts the fields of `result`, when there is one, in `row`."""
    if not result:
        return
    var r = result.value().copy()
    row.put_u8(JOB_RESULT_REASON, reason_code(r.reason))
    if r.exit_code:
        row.put_i32(JOB_RESULT_EXIT_CODE, r.exit_code.value())
    row.put_text(JOB_RESULT_STDOUT, r.stdout_tail)
    row.put_text(JOB_RESULT_STDERR, r.stderr_tail)
    row.put_bool(JOB_RESULT_TRUNCATED, r.truncated)
    row.put_time(JOB_RESULT_QUEUED_AT, r.timing.queued_at)
    row.put_opt_time(JOB_RESULT_PLACED_AT, r.timing.placed_at)
    row.put_opt_time(JOB_RESULT_STARTED_AT, r.timing.started_at)
    row.put_time(JOB_RESULT_ENDED_AT, r.timing.ended_at)
    if r.usage:
        var used = r.usage.value().copy()
        row.put(JOB_RESULT_USAGE, _usage(used))
        if used.cpu_throttle:
            row.put(JOB_RESULT_CPU_THROTTLE, _throttle(used.cpu_throttle.value()))
        if used.cpu_pressure_some_ns:
            row.put_time(
                JOB_RESULT_CPU_PRESSURE_SOME,
                StoreTime(used.cpu_pressure_some_ns.value()),
            )
        if used.cpu_peak:
            row.put(JOB_RESULT_CPU_PEAK, _peak(used.cpu_peak.value()))
        row.put_opt_u64(JOB_RESULT_SWAP_PEAK, used.peak_swap_bytes)
        row.put_opt_u64(JOB_RESULT_OPEN_FILES_PEAK, used.peak_open_files)
    if r.logs:
        row.put(JOB_RESULT_LOGS, _lengths(r.logs.value()))
    if r.cpu_series:
        if r.cpu_series.value().is_well_formed():
            row.put(JOB_RESULT_CPU_SERIES, _series(r.cpu_series.value()))
    row.put_opt(JOB_RESULT_MEMORY_SERIES, memory_series_value(r.memory_series))
    row.put_opt(
        JOB_RESULT_MEMORY_SERIES_SWAP, memory_series_swap_value(r.memory_series)
    )
    row.put_opt_text(JOB_ROOTFS_RESULT_INPUT_FAILURE, r.input_failure)


# ---- reading ---------------------------------------------------------------


def _read_usage(mut fields: Fields) raises DecodeError -> Optional[ResourceUsage]:
    var raw = fields.take_raw(JOB_RESULT_USAGE)
    if not raw:
        return None
    return Optional[ResourceUsage](_usage_of(JOB_RESULT_USAGE, raw.value()))


def take_result(mut fields: Fields) raises DecodeError -> Optional[JobResult]:
    """The result the row holds: nothing when it holds no reason, and then no
    other field is consumed."""
    var reason_raw = fields.take_raw(JOB_RESULT_REASON)
    if not reason_raw:
        return None
    var reason = reason_of(JOB_RESULT_REASON, reason_raw.value())
    var usage = _read_usage(fields)
    var cpu_throttle: Optional[CpuThrottle] = None
    var throttle_raw = fields.take_raw(JOB_RESULT_CPU_THROTTLE)
    if throttle_raw:
        cpu_throttle = Optional[CpuThrottle](
            _throttle_of(JOB_RESULT_CPU_THROTTLE, throttle_raw.value())
        )
    var cpu_peak: Optional[CpuPeak] = None
    var peak_raw = fields.take_raw(JOB_RESULT_CPU_PEAK)
    if peak_raw:
        cpu_peak = Optional[CpuPeak](_peak_of(JOB_RESULT_CPU_PEAK, peak_raw.value()))
    var peak_swap_bytes = fields.opt_u64(JOB_RESULT_SWAP_PEAK)
    var peak_open_files = fields.opt_u64(JOB_RESULT_OPEN_FILES_PEAK)
    var cpu_pressure_some_ns: Optional[UInt64] = None
    var pressure = fields.opt_time(JOB_RESULT_CPU_PRESSURE_SOME)
    if pressure:
        cpu_pressure_some_ns = Optional[UInt64](pressure.value().ns)
    var exit_code = fields.opt_i32(JOB_RESULT_EXIT_CODE)
    var stdout_tail = String()
    var read_stdout = fields.opt_text(JOB_RESULT_STDOUT)
    if read_stdout:
        stdout_tail = read_stdout.take()
    var stderr_tail = String()
    var read_stderr = fields.opt_text(JOB_RESULT_STDERR)
    if read_stderr:
        stderr_tail = read_stderr.take()
    var truncated = False
    var read_truncated = fields.opt_bool(JOB_RESULT_TRUNCATED)
    if read_truncated:
        truncated = read_truncated.value()
    var queued_at = fields.need_time(JOB_RESULT_QUEUED_AT)
    var placed_at = fields.opt_time(JOB_RESULT_PLACED_AT)
    var started_at = fields.opt_time(JOB_RESULT_STARTED_AT)
    var ended_at = fields.need_time(JOB_RESULT_ENDED_AT)
    var merged: Optional[ResourceUsage] = None
    if usage:
        var used = usage.take()
        used.cpu_throttle = cpu_throttle^
        used.cpu_pressure_some_ns = cpu_pressure_some_ns
        used.cpu_peak = cpu_peak^
        used.peak_swap_bytes = peak_swap_bytes
        used.peak_open_files = peak_open_files
        merged = Optional[ResourceUsage](used^)
    var logs: Optional[LogLengths] = None
    var logs_raw = fields.take_raw(JOB_RESULT_LOGS)
    if logs_raw:
        logs = Optional[LogLengths](_lengths_of(JOB_RESULT_LOGS, logs_raw.value()))
    var cpu_series: Optional[CpuSeries] = None
    var series_raw = fields.take_raw(JOB_RESULT_CPU_SERIES)
    if series_raw:
        cpu_series = Optional[CpuSeries](
            _series_of(JOB_RESULT_CPU_SERIES, series_raw.value())
        )
    var memory: Optional[MemorySeries] = None
    var memory_raw = fields.take_raw(JOB_RESULT_MEMORY_SERIES)
    if memory_raw:
        memory = Optional[MemorySeries](
            memory_series_of(JOB_RESULT_MEMORY_SERIES, memory_raw.value())
        )
    var counts_swap = fields.opt_bool(JOB_RESULT_MEMORY_SERIES_SWAP)
    var input_failure = fields.opt_text(JOB_ROOTFS_RESULT_INPUT_FAILURE)
    return Optional[JobResult](
        JobResult(
            exit_code=exit_code,
            reason=reason,
            stdout_tail=stdout_tail^,
            stderr_tail=stderr_tail^,
            truncated=truncated,
            timing=JobTiming(
                queued_at=queued_at,
                placed_at=placed_at,
                started_at=started_at,
                ended_at=ended_at,
            ),
            usage=merged^,
            logs=logs^,
            cpu_series=cpu_series^,
            memory_series=counting_swap(memory^, counts_swap),
            input_failure=input_failure^,
        )
    )


# ---- the stream lengths ----------------------------------------------------


def _lengths(logs: LogLengths) -> List[UInt8]:
    """A lengths value: the bytes of standard output and of standard error, then
    the bytes each dropped, each a `u64`."""
    var out = List[UInt8]()
    push_be(out, logs.stdout_bytes, 8)
    push_be(out, logs.stderr_bytes, 8)
    push_be(out, logs.stdout_dropped, 8)
    push_be(out, logs.stderr_dropped, 8)
    return out^


def _lengths_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> LogLengths:
    if len(value) != _LOGS_LEN:
        raise DecodeError.bad_length(tag)
    return LogLengths(
        stdout_bytes=u64_of(tag, List[UInt8](value[0:8])),
        stderr_bytes=u64_of(tag, List[UInt8](value[8:16])),
        stdout_dropped=u64_of(tag, List[UInt8](value[16:24])),
        stderr_dropped=u64_of(tag, List[UInt8](value[24:32])),
    )


# ---- the series ------------------------------------------------------------


def _series_head(granularity_secs: UInt32, run_usec: UInt64, partial: Bool) -> List[UInt8]:
    """The 11-byte head of a series value. A granularity over 16 bits writes 0
    (a well-formed series never has one)."""
    var g = UInt64(granularity_secs)
    if g > 65535:
        g = 0
    var out = List[UInt8]()
    push_be(out, g, 2)
    push_be(out, run_usec, 8)
    out.append(UInt8(1) if partial else UInt8(0))
    return out^


def _series(series: CpuSeries) -> List[UInt8]:
    """A CPU series value: the granularity (`u16`), the run length (`u64`), the
    partial flag (a byte), then each point (`u16`), all big-endian."""
    var out = _series_head(series.granularity_secs, series.run_usec, series.partial)
    for i in range(len(series.points)):
        push_be(out, UInt64(series.points[i]), 2)
    return out^


def _head_partial(tag: UInt16, value: List[UInt8]) raises DecodeError -> Bool:
    var one = List[UInt8]()
    one.append(value[10])
    return bool_of(tag, one)


def _series_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> CpuSeries:
    """The CPU series of a value. `BadLength` for a value under 11 bytes or with
    half a point, `BadValue` for a partial flag that is not 0 or 1 or a series
    that is not well formed."""
    if len(value) < _SERIES_HEAD_LEN:
        raise DecodeError.bad_length(tag)
    if (len(value) - _SERIES_HEAD_LEN) % 2 != 0:
        raise DecodeError.bad_length(tag)
    var points = List[UInt16]()
    var i = _SERIES_HEAD_LEN
    while i < len(value):
        points.append((UInt16(value[i]) << 8) | UInt16(value[i + 1]))
        i += 2
    var granularity = UInt32((UInt32(value[0]) << 8) | UInt32(value[1]))
    var run_usec = u64_of(tag, List[UInt8](value[2:10]))
    var partial = _head_partial(tag, value)
    var made = CpuSeries.new(granularity, points^, run_usec, partial)
    if not made:
        raise DecodeError.bad_value(tag)
    return made.take()


def memory_series_value(series: Optional[MemorySeries]) -> Optional[List[UInt8]]:
    """The value of `series` when it is well formed: a series that is not is not
    written."""
    if not series:
        return None
    if not series.value().is_well_formed():
        return None
    return Optional[List[UInt8]](_memory_series(series.value()))


def memory_series_swap_value(series: Optional[MemorySeries]) -> Optional[List[UInt8]]:
    """The value of the swap flag of `series`: a byte 1 when the series is
    written (`memory_series_value`) and counts swap, else nothing."""
    if not series:
        return None
    if series.value().is_well_formed() and series.value().counts_swap:
        var one = List[UInt8]()
        one.append(1)
        return Optional[List[UInt8]](one^)
    return None


def counting_swap(
    var series: Optional[MemorySeries], counts_swap: Optional[Bool]
) -> Optional[MemorySeries]:
    """`series` as read with its swap flag `counts_swap`: a flag that is absent
    counts no swap, and a flag without a series is nothing."""
    if not series:
        return None
    var out = series.take()
    out.counts_swap = counts_swap.value() if counts_swap else False
    return Optional[MemorySeries](out^)


def _memory_series(series: MemorySeries) -> List[UInt8]:
    """A memory series value: the head of a CPU series value, then each point
    (`u32`), all big-endian."""
    var out = _series_head(series.granularity_secs, series.run_usec, series.partial)
    for i in range(len(series.points)):
        push_be(out, UInt64(series.points[i]), 4)
    return out^


def memory_series_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> MemorySeries:
    """The memory series of a value. `BadLength` for a value under 11 bytes or
    with part of a point, `BadValue` for a partial flag that is not 0 or 1 or a
    series that is not well formed. The series counts no swap."""
    if len(value) < _SERIES_HEAD_LEN:
        raise DecodeError.bad_length(tag)
    if (len(value) - _SERIES_HEAD_LEN) % 4 != 0:
        raise DecodeError.bad_length(tag)
    var points = List[UInt32]()
    var i = _SERIES_HEAD_LEN
    while i < len(value):
        var word = (
            (UInt32(value[i]) << 24)
            | (UInt32(value[i + 1]) << 16)
            | (UInt32(value[i + 2]) << 8)
            | UInt32(value[i + 3])
        )
        points.append(word)
        i += 4
    var granularity = UInt32((UInt32(value[0]) << 8) | UInt32(value[1]))
    var run_usec = u64_of(tag, List[UInt8](value[2:10]))
    var partial = _head_partial(tag, value)
    var made = MemorySeries.new(granularity, points^, run_usec, partial)
    if not made:
        raise DecodeError.bad_value(tag)
    return made.take()


# ---- the usage -------------------------------------------------------------


def _usage(usage: ResourceUsage) -> List[UInt8]:
    """A usage value: the CPU time as a time value, then the peak memory as a
    `u64`."""
    var out = time_bytes(StoreTime(usage.cpu_time_ns))
    out.extend(Span(be_u64(usage.peak_memory_bytes)))
    return out^


def _usage_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> ResourceUsage:
    """The usage of a value: `BadLength` unless it is a time and a `u64`. The
    counters of tags 60 to 62, 74 and 85 are not set."""
    if len(value) < _TIME_LEN:
        raise DecodeError.bad_length(tag)
    var cpu = time_of(tag, List[UInt8](value[0:_TIME_LEN]))
    var peak_memory_bytes = u64_of(tag, List[UInt8](value[_TIME_LEN:]))
    return ResourceUsage(
        cpu_time_ns=cpu.ns,
        peak_memory_bytes=peak_memory_bytes,
        cpu_throttle=None,
        cpu_pressure_some_ns=None,
        cpu_peak=None,
        peak_swap_bytes=None,
        peak_open_files=None,
    )


def _throttle(throttle: CpuThrottle) -> List[UInt8]:
    """A throttle value: the periods, then the throttled periods, each a `u64`."""
    var out = be_u64(throttle.periods)
    out.extend(Span(be_u64(throttle.throttled_periods)))
    return out^


def _throttle_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> CpuThrottle:
    if len(value) < 8:
        raise DecodeError.bad_length(tag)
    return CpuThrottle(
        periods=u64_of(tag, List[UInt8](value[0:8])),
        throttled_periods=u64_of(tag, List[UInt8](value[8:])),
    )


def _peak(peak: CpuPeak) -> List[UInt8]:
    """A peak value: the millicores, then the window in microseconds, each a
    `u64`."""
    var out = be_u64(peak.millicores)
    out.extend(Span(be_u64(peak.window_usec)))
    return out^


def _peak_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> CpuPeak:
    if len(value) < 8:
        raise DecodeError.bad_length(tag)
    return CpuPeak(
        millicores=u64_of(tag, List[UInt8](value[0:8])),
        window_usec=u64_of(tag, List[UInt8](value[8:])),
    )


# ---- the reason ------------------------------------------------------------


def reason_code(reason: ResultReason) -> UInt8:
    """The byte of `reason`: 0 an exit, 1 the wall limit, 2 the job's memory, 3 a
    cancel, 4 a failed input, 5 its host's memory."""
    return reason.code()


def reason_of(tag: UInt16, value: List[UInt8]) raises DecodeError -> ResultReason:
    """The reason a value holds. `BadLength` unless it is one byte; a byte that
    is no reason is `Newer`."""
    var found = ResultReason.from_code(byte_of(tag, value))
    if not found:
        raise DecodeError.newer()
    return found.value()
