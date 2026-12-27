# =============================================================================
# result.mojo: a job's result and how long an ended job is kept: `JobResult`,
# `Output`, `JobEnd`, the usage and timing records they hold, `Retention`, and
# the cut of a log tail.
#
# The port of the types of crates/js-jobs/src/result.rs. The functions of that
# file that take a job record (`ended`, `past_retention`, `sweep`,
# `floored_at_boot`, `digested_at_boot`, `raised_at_boot`) are in
# result_ops.mojo, which imports the record: this module sits below the record
# (the record holds a `JobResult`), so it cannot import it.
#
# Differences from the Rust code:
# - A `Duration` is a `UInt64` of nanoseconds, and a field that held one gets
#   the suffix `_ns` (`ResourceUsage.cpu_time_ns`, `cpu_pressure_some_ns`,
#   `Retention.window_ns()`); `BOOT_GRACE_NS` is `BOOT_GRACE` and
#   `Retention.MIN_NS` is `Retention.MIN`.
# - `LostCause` and `ResultReason` are in states.mojo, with the other small
#   enums, and are imported from there.
# - `JobEnd` is a struct with a tag and the payload of every variant beside
#   it (a variant leaves the fields it does not use at placeholders), made by
#   a static constructor named after the variant in snake_case. Rust's
#   `JobEnd::output` (which borrows) and `report` (which consumes) answer
#   copies; `report` answers a `Report`.
# - `Retention.DEFAULT` and `Retention.ALLOCATION_DEFAULT` are `comptime`
#   members; `Retention.default()` is Rust's `Default`.
# - `tail_of` answers a `Tail` instead of a tuple, and is public (the tests
#   call it).
# - `SWEEP_BATCH` is an `Int`.
# =============================================================================

from js_state import StoreTime
from js_types import CpuSeries, MemorySeries
from js_wire.limits import MAX_LOG_STREAM_LEN

from ._eq import _opt_eq
from ._time import debug_duration
from .states import JobState, LostCause, ResultReason, StartFailure


# How far past the boot every stored retention end is raised (design section
# 6.7, step 7), in nanoseconds: 120 seconds. It is a constant, not a setting.
comptime BOOT_GRACE_NS: UInt64 = 120_000_000_000

# The most job rows one pass of `JobStore.tick` reads, and so the most it
# deletes, in one transaction.
comptime SWEEP_BATCH: Int = 500


@fieldwise_init
struct JobTiming(Copyable, Equatable, Movable):
    """When a job was recorded, placed, started and ended, by the store's
    clock."""

    # When it was recorded as queued.
    var queued_at: StoreTime
    # When it was last placed; nothing when it never was.
    var placed_at: Optional[StoreTime]
    # When it began running; nothing when it never did.
    var started_at: Optional[StoreTime]
    # When it ended.
    var ended_at: StoreTime

    def __eq__(self, other: Self) -> Bool:
        return (
            self.queued_at == other.queued_at
            and _opt_eq(self.placed_at, other.placed_at)
            and _opt_eq(self.started_at, other.started_at)
            and self.ended_at == other.ended_at
        )


@fieldwise_init
struct CpuThrottle(Copyable, Equatable, Movable):
    """The CPU throttle counters of a job's control group: `nr_periods` and
    `nr_throttled` of its `cpu.stat` when it ended."""

    # The scheduling periods the group lived through; 0 means the group had no
    # `cpu.max`.
    var periods: UInt64
    # The periods among them in which the group was throttled.
    var throttled_periods: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.periods == other.periods
            and self.throttled_periods == other.throttled_periods
        )


@fieldwise_init
struct CpuPeak(Copyable, Equatable, Movable):
    """The most CPU a job's control group used over any window of its run, as
    the agent measured it from its one-second samples of `cpu.stat`."""

    # The peak, in millicores (1000 is one CPU busy for the whole window).
    var millicores: UInt64
    # The window it was measured over, in microseconds; a run shorter than the
    # agent's window reports its whole-run mean with its wall time as the
    # window.
    var window_usec: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.millicores == other.millicores
            and self.window_usec == other.window_usec
        )


@fieldwise_init
struct ResourceUsage(Copyable, Equatable, Movable):
    """What a job used, as the agent reported it."""

    # The CPU time it used, in nanoseconds.
    var cpu_time_ns: UInt64
    # The most memory it held at once, in bytes.
    var peak_memory_bytes: UInt64
    # The CPU throttle counters of its control group when it ended. Nothing
    # when the agent did not report them.
    var cpu_throttle: Optional[CpuThrottle]
    # The time some task of its group waited for a CPU (the `some` total of
    # `cpu.pressure`), in nanoseconds. Nothing when the agent did not report
    # it.
    var cpu_pressure_some_ns: Optional[UInt64]
    # The most CPU its group used over a window of its run. Nothing when the
    # agent did not report it.
    var cpu_peak: Optional[CpuPeak]
    # The most swap its group held at once, in bytes (`memory.swap.peak`).
    # Nothing when the agent did not report it.
    var peak_swap_bytes: Optional[UInt64]
    # The most open files its processes held together at one sample (a Mac's
    # native job). Nothing when the agent did not report it.
    var peak_open_files: Optional[UInt64]

    def __eq__(self, other: Self) -> Bool:
        return (
            self.cpu_time_ns == other.cpu_time_ns
            and self.peak_memory_bytes == other.peak_memory_bytes
            and _opt_eq(self.cpu_throttle, other.cpu_throttle)
            and _opt_eq(self.cpu_pressure_some_ns, other.cpu_pressure_some_ns)
            and _opt_eq(self.cpu_peak, other.cpu_peak)
            and _opt_eq(self.peak_swap_bytes, other.peak_swap_bytes)
            and _opt_eq(self.peak_open_files, other.peak_open_files)
        )


@fieldwise_init
struct LogLengths(Copyable, Equatable, Movable):
    """The length of each output stream of a job and the bytes of each that the
    host's capture could not keep, as the agent reported them in the job's
    result. The log bytes themselves are never stored here."""

    # Every byte the job printed to standard output.
    var stdout_bytes: UInt64
    # Every byte the job printed to standard error.
    var stderr_bytes: UInt64
    # The bytes of standard output the capture could not keep.
    var stdout_dropped: UInt64
    # The bytes of standard error the capture could not keep.
    var stderr_dropped: UInt64

    def __eq__(self, other: Self) -> Bool:
        return (
            self.stdout_bytes == other.stdout_bytes
            and self.stderr_bytes == other.stderr_bytes
            and self.stdout_dropped == other.stdout_dropped
            and self.stderr_dropped == other.stderr_dropped
        )


@fieldwise_init
struct JobResult(Copyable, Equatable, Movable):
    """What a client reads of a job that ended with a result. A job that was
    lost or failed to start has none."""

    # The exit code, when the process gave one.
    var exit_code: Optional[Int32]
    # Why it ended.
    var reason: ResultReason
    # The end of what it wrote to standard output: at most
    # `MAX_LOG_STREAM_LEN` bytes of UTF-8.
    var stdout_tail: String
    # The end of what it wrote to standard error, as `stdout_tail`.
    var stderr_tail: String
    # Whether it wrote more than the two tails hold.
    var truncated: Bool
    # When it was queued, placed, started and ended.
    var timing: JobTiming
    # What it used; nothing when the agent reported nothing.
    var usage: Optional[ResourceUsage]
    # The lengths of its output streams; nothing when the agent reported none.
    var logs: Optional[LogLengths]
    # Its CPU second by second over its run, when the agent reported it.
    var cpu_series: Optional[CpuSeries]
    # Its non-file memory second by second over its run, when the agent
    # reported it.
    var memory_series: Optional[MemorySeries]
    # With `ResultReason.InputFailed`, the agent's code of the input that
    # failed; nothing otherwise.
    var input_failure: Optional[String]

    def most_memory_bytes(self) -> Optional[UInt64]:
        """The most memory the job held, in bytes, by either measure its host
        reported (`most_memory`); nothing when the host reported neither."""
        return most_memory(self.usage, self.memory_series)

    def __eq__(self, other: Self) -> Bool:
        return (
            _opt_eq(self.exit_code, other.exit_code)
            and self.reason == other.reason
            and self.stdout_tail == other.stdout_tail
            and self.stderr_tail == other.stderr_tail
            and self.truncated == other.truncated
            and self.timing == other.timing
            and _opt_eq(self.usage, other.usage)
            and _opt_eq(self.logs, other.logs)
            and _opt_eq(self.cpu_series, other.cpu_series)
            and _opt_eq(self.memory_series, other.memory_series)
            and _opt_eq(self.input_failure, other.input_failure)
        )


struct Output(Copyable, Equatable, Movable):
    """What the host reported of a job that stopped: the tails of its output,
    its usage and the lengths of its streams."""

    # The end of its standard output. A tail longer than `MAX_LOG_STREAM_LEN`
    # bytes is cut to its last bytes on a character boundary when stored.
    var stdout: String
    # The end of its standard error, as `stdout`.
    var stderr: String
    # Whether the host already cut either tail.
    var truncated: Bool
    # What it used, when the agent reported it.
    var usage: Optional[ResourceUsage]
    # The lengths of its output streams, when the agent reported them.
    var logs: Optional[LogLengths]
    # Its CPU over its run, when the agent reported a well-formed series.
    var cpu_series: Optional[CpuSeries]
    # Its non-file memory over its run, when the agent reported a well-formed
    # series.
    var memory_series: Optional[MemorySeries]

    def __init__(out self):
        """The empty output: no text, nothing reported (Rust's `Default`)."""
        self.stdout = String("")
        self.stderr = String("")
        self.truncated = False
        self.usage = Optional[ResourceUsage]()
        self.logs = Optional[LogLengths]()
        self.cpu_series = Optional[CpuSeries]()
        self.memory_series = Optional[MemorySeries]()

    def __init__(
        out self,
        *,
        var stdout: String,
        var stderr: String,
        truncated: Bool,
        var usage: Optional[ResourceUsage],
        var logs: Optional[LogLengths],
        var cpu_series: Optional[CpuSeries],
        var memory_series: Optional[MemorySeries],
    ):
        """An output with every field given."""
        self.stdout = stdout^
        self.stderr = stderr^
        self.truncated = truncated
        self.usage = usage^
        self.logs = logs^
        self.cpu_series = cpu_series^
        self.memory_series = memory_series^

    def most_memory_bytes(self) -> Optional[UInt64]:
        """The most memory the job held, in bytes, by either measure its host
        reported (`most_memory`); nothing when the host reported neither."""
        return most_memory(self.usage, self.memory_series)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.stdout == other.stdout
            and self.stderr == other.stderr
            and self.truncated == other.truncated
            and _opt_eq(self.usage, other.usage)
            and _opt_eq(self.logs, other.logs)
            and _opt_eq(self.cpu_series, other.cpu_series)
            and _opt_eq(self.memory_series, other.memory_series)
        )


def most_memory(
    usage: Optional[ResourceUsage], series: Optional[MemorySeries]
) -> Optional[UInt64]:
    """The larger of the group's `memory.peak` in `usage` (page cache
    included, as a memory limit counts it) and the peak of the non-file memory
    `series`, each when reported. Nothing is not 0: with one reported, that one
    is the answer."""
    var group = Optional[UInt64]()
    if usage:
        group = Optional[UInt64](usage.value().peak_memory_bytes)
    var peak = Optional[UInt64]()
    if series:
        peak = series.value().peak_bytes()
    if group is not None and peak is not None:
        if peak.value() > group.value():
            return peak
        return group
    if group:
        return group
    return peak


struct Report(Copyable, Movable):
    """What `JobEnd.report` answers for an end that has a result: the reason,
    the exit code, the output and the failed input's code."""

    # Why the job ended.
    var reason: ResultReason
    # The exit code, when the process gave one.
    var exit_code: Optional[Int32]
    # What the host reported.
    var output: Output
    # The agent's code of the failed input, for `InputFailed` only.
    var input_failure: Optional[String]

    def __init__(
        out self,
        reason: ResultReason,
        exit_code: Optional[Int32],
        var output: Output,
        var input_failure: Optional[String],
    ):
        """A report of its four parts."""
        self.reason = reason
        self.exit_code = exit_code
        self.output = output^
        self.input_failure = input_failure^


struct JobEnd(Copyable, Equatable, Movable):
    """How a job ended: what `JobStore.end_job` records. Made by the static
    constructor named after the variant; a variant leaves the fields it does
    not use at placeholders."""

    # Its process exited by itself: succeeded with code 0, failed with any other.
    comptime EXITED: UInt8 = 0
    # It was stopped at its wall limit: failed.
    comptime WALL_LIMIT: UInt8 = 1
    # It was stopped for memory: failed.
    comptime MEMORY: UInt8 = 2
    # The client cancelled it.
    comptime CANCELLED: UInt8 = 3
    # Its container is gone and no result exists.
    comptime LOST: UInt8 = 4
    # Its host was silent for longer than the server's `silence_limit`: lost,
    # with the cause `LostCause.HostSilent` and no result.
    comptime HOST_SILENT: UInt8 = 5
    # It did not get to run.
    comptime FAILED_TO_START: UInt8 = 6
    # Its host's agent refused the start, or failed it while preparing, with
    # its own code.
    comptime REFUSED: UInt8 = 7
    # The kernel's OOM killer ended it because its host ran short of memory.
    comptime HOST_MEMORY: UInt8 = 8
    # It ran, did not succeed, and an input its host provides failed while it
    # ran.
    comptime INPUT_FAILED: UInt8 = 9

    var _tag: UInt8
    var _exit_code: Optional[Int32]
    var _output: Output
    var _failure: StartFailure
    var _detail: String
    var _input_failure: String

    def __init__(
        out self,
        *,
        _tag: UInt8,
        var _exit_code: Optional[Int32],
        var _output: Output,
        _failure: StartFailure,
        var _detail: String,
        var _input_failure: String,
    ):
        """An end of all its parts (use the named constructors)."""
        self._tag = _tag
        self._exit_code = _exit_code^
        self._output = _output^
        self._failure = _failure
        self._detail = _detail^
        self._input_failure = _input_failure^

    @staticmethod
    def exited(exit_code: Int32, var output: Output) -> Self:
        """Its process exited by itself with `exit_code`."""
        return Self(
            _tag=Self.EXITED,
            _exit_code=Optional[Int32](exit_code),
            _output=output^,
            _failure=StartFailure.NoCapacity,
            _detail=String(""),
            _input_failure=String(""),
        )

    @staticmethod
    def wall_limit(exit_code: Optional[Int32], var output: Output) -> Self:
        """It was stopped at its wall limit."""
        return Self(
            _tag=Self.WALL_LIMIT,
            _exit_code=exit_code,
            _output=output^,
            _failure=StartFailure.NoCapacity,
            _detail=String(""),
            _input_failure=String(""),
        )

    @staticmethod
    def memory(exit_code: Optional[Int32], var output: Output) -> Self:
        """It was stopped for memory."""
        return Self(
            _tag=Self.MEMORY,
            _exit_code=exit_code,
            _output=output^,
            _failure=StartFailure.NoCapacity,
            _detail=String(""),
            _input_failure=String(""),
        )

    @staticmethod
    def cancelled(exit_code: Optional[Int32], var output: Output) -> Self:
        """The client cancelled it."""
        return Self(
            _tag=Self.CANCELLED,
            _exit_code=exit_code,
            _output=output^,
            _failure=StartFailure.NoCapacity,
            _detail=String(""),
            _input_failure=String(""),
        )

    @staticmethod
    def lost() -> Self:
        """Its container is gone and no result exists."""
        return Self(
            _tag=Self.LOST,
            _exit_code=Optional[Int32](),
            _output=Output(),
            _failure=StartFailure.NoCapacity,
            _detail=String(""),
            _input_failure=String(""),
        )

    @staticmethod
    def host_silent() -> Self:
        """Its host was silent for longer than the server's `silence_limit`."""
        return Self(
            _tag=Self.HOST_SILENT,
            _exit_code=Optional[Int32](),
            _output=Output(),
            _failure=StartFailure.NoCapacity,
            _detail=String(""),
            _input_failure=String(""),
        )

    @staticmethod
    def failed_to_start(failure: StartFailure) -> Self:
        """It did not get to run, for `failure`."""
        return Self(
            _tag=Self.FAILED_TO_START,
            _exit_code=Optional[Int32](),
            _output=Output(),
            _failure=failure,
            _detail=String(""),
            _input_failure=String(""),
        )

    @staticmethod
    def refused(failure: StartFailure, var detail: String) -> Self:
        """Its host's agent refused the start, or failed it while preparing:
        `failure` is `StartFailure.InputUnavailable` for `input-unavailable`
        and `StartFailure.AgentRefused` for any other code; `detail`, the code
        (or the code, `: ` and text after it), is kept whole as the job's
        start failure detail."""
        return Self(
            _tag=Self.REFUSED,
            _exit_code=Optional[Int32](),
            _output=Output(),
            _failure=failure,
            _detail=detail^,
            _input_failure=String(""),
        )

    @staticmethod
    def host_memory(exit_code: Optional[Int32], var output: Output) -> Self:
        """The kernel's OOM killer ended it because its host ran short of
        memory: failed, its exit status kept."""
        return Self(
            _tag=Self.HOST_MEMORY,
            _exit_code=exit_code,
            _output=output^,
            _failure=StartFailure.NoCapacity,
            _detail=String(""),
            _input_failure=String(""),
        )

    @staticmethod
    def input_failed(
        exit_code: Optional[Int32],
        var input_failure: String,
        var output: Output,
    ) -> Self:
        """It ran, did not succeed, and an input its host provides failed
        while it ran: failed, whatever its process did."""
        return Self(
            _tag=Self.INPUT_FAILED,
            _exit_code=exit_code,
            _output=output^,
            _failure=StartFailure.NoCapacity,
            _detail=String(""),
            _input_failure=input_failure^,
        )

    def tag(self) -> UInt8:
        """The variant, one of the `EXITED`... constants."""
        return self._tag

    def name(self) -> String:
        """The name of the variant: the start of Rust's `Debug` text."""
        if self._tag == Self.EXITED:
            return String("Exited")
        if self._tag == Self.WALL_LIMIT:
            return String("WallLimit")
        if self._tag == Self.MEMORY:
            return String("Memory")
        if self._tag == Self.CANCELLED:
            return String("Cancelled")
        if self._tag == Self.LOST:
            return String("Lost")
        if self._tag == Self.HOST_SILENT:
            return String("HostSilent")
        if self._tag == Self.FAILED_TO_START:
            return String("FailedToStart")
        if self._tag == Self.REFUSED:
            return String("Refused")
        if self._tag == Self.HOST_MEMORY:
            return String("HostMemory")
        return String("InputFailed")

    def is_host_silent(self) -> Bool:
        """Whether this is `HostSilent`."""
        return self._tag == Self.HOST_SILENT

    def state(self) -> JobState:
        """The state the job ends in."""
        if self._tag == Self.EXITED:
            if self._exit_code.value() == 0:
                return JobState.Succeeded
            return JobState.Failed
        if (
            self._tag == Self.WALL_LIMIT
            or self._tag == Self.MEMORY
            or self._tag == Self.HOST_MEMORY
            or self._tag == Self.INPUT_FAILED
        ):
            return JobState.Failed
        if self._tag == Self.CANCELLED:
            return JobState.Cancelled
        if self._tag == Self.LOST or self._tag == Self.HOST_SILENT:
            return JobState.Lost
        return JobState.failed_to_start(self._failure)

    def has_output(self) -> Bool:
        """Whether this end has a result: the host reported what it stopped."""
        return (
            self._tag == Self.EXITED
            or self._tag == Self.WALL_LIMIT
            or self._tag == Self.MEMORY
            or self._tag == Self.HOST_MEMORY
            or self._tag == Self.CANCELLED
            or self._tag == Self.INPUT_FAILED
        )

    def output(self) -> Optional[Output]:
        """What the host reported of the stopped job, for an end that has a
        result; nothing for every other end."""
        if self.has_output():
            return Optional[Output](self._output.copy())
        return Optional[Output]()

    def exit_code(self) -> Optional[Int32]:
        """The exit code of an end that has a result, when the process gave
        one; nothing for every other end."""
        if self.has_output():
            return self._exit_code
        return Optional[Int32]()

    def result_reason(self) -> Optional[ResultReason]:
        """The reason of the result of an end that has one; nothing for every
        other end."""
        if self._tag == Self.EXITED:
            return Optional[ResultReason](ResultReason.Exit)
        if self._tag == Self.WALL_LIMIT:
            return Optional[ResultReason](ResultReason.WallLimit)
        if self._tag == Self.MEMORY:
            return Optional[ResultReason](ResultReason.Memory)
        if self._tag == Self.HOST_MEMORY:
            return Optional[ResultReason](ResultReason.HostMemory)
        if self._tag == Self.CANCELLED:
            return Optional[ResultReason](ResultReason.Cancelled)
        if self._tag == Self.INPUT_FAILED:
            return Optional[ResultReason](ResultReason.InputFailed)
        return Optional[ResultReason]()

    def detail(self) -> Optional[String]:
        """The agent's code a refused start keeps; nothing for every other
        end."""
        if self._tag == Self.REFUSED:
            return Optional[String](self._detail.copy())
        return Optional[String]()

    def lost_cause(self) -> Optional[LostCause]:
        """Why the job was lost, for an end that records a cause; nothing for
        every other end."""
        if self._tag == Self.HOST_SILENT:
            return Optional[LostCause](LostCause.HostSilent)
        return Optional[LostCause]()

    def report(self) -> Optional[Report]:
        """The reason, the exit code, the output and the failed input's code,
        for an end that has a result."""
        var reason = self.result_reason()
        if not reason:
            return Optional[Report]()
        var input_failure = Optional[String]()
        if self._tag == Self.INPUT_FAILED:
            input_failure = Optional[String](self._input_failure.copy())
        return Optional[Report](
            Report(
                reason.value(),
                self._exit_code,
                self._output.copy(),
                input_failure^,
            )
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self._tag == other._tag
            and _opt_eq(self._exit_code, other._exit_code)
            and self._output == other._output
            and self._failure == other._failure
            and self._detail == other._detail
            and self._input_failure == other._input_failure
        )


struct RetentionError(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A retention window shorter than `Retention.MIN_NS`."""

    # The window asked for, in nanoseconds.
    var window_ns: UInt64

    def __init__(out self, window_ns: UInt64):
        """The error of the window `window_ns`."""
        self.window_ns = window_ns

    def __eq__(self, other: Self) -> Bool:
        return self.window_ns == other.window_ns

    def __ne__(self, other: Self) -> Bool:
        return self.window_ns != other.window_ns

    def write_to(self, mut writer: Some[Writer]):
        """Writes Rust's `Display` text of the error."""
        writer.write(
            "a retention window of ",
            debug_duration(self.window_ns),
            " is shorter than the minimum of one minute",
        )


struct Retention(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """How long an ended job's record and result are kept: at least
    `Retention.MIN_NS`, and `Retention.DEFAULT` unless the operator sets
    another."""

    # The shortest window, in nanoseconds: one minute.
    comptime MIN_NS: UInt64 = 60_000_000_000

    # The window unless the operator sets another: seven days.
    comptime DEFAULT = Retention(_window_ns=604_800_000_000_000)

    # The window a freed allocation's row is kept for unless the operator sets
    # another: fourteen days, twice `Retention.DEFAULT`.
    comptime ALLOCATION_DEFAULT = Retention(_window_ns=1_209_600_000_000_000)

    var _window_ns: UInt64

    def __init__(out self, *, _window_ns: UInt64):
        """The window `_window_ns` (not checked: use `new`)."""
        self._window_ns = _window_ns

    @staticmethod
    def new(window_ns: UInt64) raises RetentionError -> Self:
        """The window `window_ns` nanoseconds long. Raises `RetentionError`
        when it is shorter than `MIN_NS` (zero included)."""
        if window_ns < Self.MIN_NS:
            raise RetentionError(window_ns)
        return Self(_window_ns=window_ns)

    @staticmethod
    def default() -> Self:
        """The default window: `Retention.DEFAULT`."""
        return Self.DEFAULT

    def window_ns(self) -> UInt64:
        """The window's length in nanoseconds."""
        return self._window_ns

    def __eq__(self, other: Self) -> Bool:
        return self._window_ns == other._window_ns


struct Tail(Copyable, Movable):
    """A log tail cut to its cap, and whether it was cut."""

    # The kept text.
    var text: String
    # Whether bytes were cut off.
    var cut: Bool

    def __init__(out self, var text: String, cut: Bool):
        """A tail of `text`, cut or not."""
        self.text = text^
        self.cut = cut


def tail_of(var text: String) -> Tail:
    """`text` cut to its last `MAX_LOG_STREAM_LEN` bytes, the cut moved forward
    to the next character boundary so that no character is split, and whether
    it was cut."""
    var n = text.byte_length()
    if n <= MAX_LOG_STREAM_LEN:
        return Tail(text^, False)
    var bytes = text.as_bytes()
    var start = n - MAX_LOG_STREAM_LEN
    while start < n and (bytes[start] & 0xC0) == 0x80:
        start += 1
    var kept = String(unsafe_from_utf8=bytes[start:n])
    return Tail(kept^, start > 0)
