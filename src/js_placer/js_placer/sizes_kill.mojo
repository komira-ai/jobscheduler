# =============================================================================
# sizes_kill.mojo: the runs the kernel ended because their host ran short of
# memory (`docs/design/memory-over-time.md`, build step 1b). A job so ended is
# retried on another host, and its attempt keeps what it used up to the kill
# (`js_jobs.AttemptUsage`); the reason of such an attempt is
# `ResultReason.HostMemory`.
#
# - Its class is taught it as a held sample, as a run that swapped is
#   (`Outcome.NodePressureKill`): its peak (its memory series' when the series
#   is whole, else its group's `memory.peak`) plus its swap peak, none when its
#   series counts its pages in swap already. The run is taught to the keys any
#   other run of the job is.
# - With profiles kept, it is scored in its class's check 3: a miss when what it
#   held up to the kill, by its memory series or by its exact peak, whichever is
#   larger, was above what it was charged. The profile does not learn the run.
#
# Each such attempt teaches once. A reading of the history (the ended jobs a
# start's teaching reads, `Kills.Every`) teaches every one the job's record
# holds, before the job's result. A pass that frees a job's allocation
# (`Kills.Freed`) teaches the attempt that freed it: the job's last, while the
# job waits for its next attempt.
#
# The port of crates/js-sched-placer/src/sizes_kill.rs: `Kills`, `Kill`,
# `peak_of`, `_kill_run` (Rust's `kill_run`), `kill_of` and `kills_of`. `JobSizes::teach_kills` is in
# sizes_kill_on.mojo.
#
# Differences from Rust:
#
#   - `Kill` holds a copy of the memory series, not a borrow.
#   - `peak_of` is defined in sizes_base.mojo (`run_of` calls it) and imported
#     here, which re-exports it.
#   - `Option::max` of `Kill.held` is written out: none is below any number.
# =============================================================================

from js_jobs import Attempt, Booked, JobRecord, ResultReason
from js_sizing import Day, MIN_WALL_US, Outcome, Run
from js_types import MemorySeries

from .sizes_base import day_of_millis, micros, millis, peak_of


struct Kills(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """Which kills of a job's attempt history a pass teaches: `Every` one its
    record holds, or the last, which `Freed` the allocation being freed."""

    var _v: UInt8

    # Every attempt the history holds.
    comptime Every = Kills(0)
    # The attempt whose allocation was freed: the history's last, while it is
    # the job's current attempt.
    comptime Freed = Kills(1)

    def __init__(out self, v: UInt8):
        """The variant numbered `v` (the constants name the valid ones)."""
        self._v = v

    @staticmethod
    def of(freed: Bool) -> Self:
        """`Freed` for a run freed while serving, `Every` for one read from the
        history."""
        if freed:
            return Self.Freed
        return Self.Every

    def __eq__(self, other: Self) -> Bool:
        return self._v == other._v

    def __ne__(self, other: Self) -> Bool:
        return self._v != other._v


@fieldwise_init
struct Kill(Copyable, Movable):
    """One attempt of a job that its host's memory ended, as the estimator and
    the profile take it."""

    var run: Run
    """The run taught to the history."""
    var day: Day
    """The day the attempt ended."""
    var ended_ms: UInt64
    """When the attempt ended, in milliseconds on the store's clock."""
    var series: Optional[MemorySeries]
    """The memory series the attempt kept, up to the kill."""
    var exact_peak: Optional[UInt64]
    """The group's `memory.peak` the attempt kept."""

    def held(self) -> Optional[UInt64]:
        """What the attempt held up to the kill: the larger of its series' peak
        and its exact peak, none when it has neither."""
        var from_series = Optional[UInt64]()
        if self.series:
            from_series = self.series.value().peak_bytes()
        if not from_series:
            return self.exact_peak.copy()
        if self.exact_peak and self.exact_peak.value() > from_series.value():
            return self.exact_peak.copy()
        return from_series^


def _kill_run(peak: Optional[UInt64], swap: UInt64, wall_us: UInt64, memory_bytes: UInt64) -> Run:
    """The run of a kill: a node-pressure kill held at `peak` plus `swap`,
    booked `memory_bytes`, that ran `wall_us` at least a second."""
    var wall = wall_us
    if wall < MIN_WALL_US:
        wall = MIN_WALL_US
    return Run(
        outcome=Outcome.NodePressureKill,
        wall_us=wall,
        peak_memory_bytes=peak.copy(),
        booked_memory_bytes=memory_bytes,
        raised_memory_bytes=Optional[UInt64](),
        limit_hits=0,
        swap_peak_bytes=swap,
        cpu_usage_us=0,
        cpu_peak_millis=Optional[UInt32](),
        node_cpu_pressure_permille=Optional[UInt16](),
        cpu_held=False,
    )


def kill_of(attempt: Attempt, memory_bytes: UInt64) -> Optional[Kill]:
    """The kill `attempt` was, booked `memory_bytes`: an attempt that ran, was
    retried, ended for its host's memory and kept what it used. None for any
    other attempt."""
    if not attempt.end.usage:
        return Optional[Kill]()
    ref usage = attempt.end.usage.value()
    var host_memory = Bool(attempt.end.reason) and attempt.end.reason.value() == ResultReason.HostMemory
    if not (host_memory and attempt.retried) or not attempt.started_at:
        return Optional[Kill]()
    var started = attempt.started_at.value()
    var peaked = peak_of(usage.memory_series, usage.peak_memory_bytes, usage.peak_swap_bytes)
    var wall_us = micros(attempt.ended_at.since(started))
    var ended_ms = millis(attempt.ended_at.ns)
    return Optional[Kill](
        Kill(
            run=_kill_run(peaked[0], peaked[1], wall_us, memory_bytes),
            day=day_of_millis(ended_ms),
            ended_ms=ended_ms,
            series=usage.memory_series.copy(),
            exact_peak=usage.peak_memory_bytes.copy(),
        )
    )


def kills_of(job: JobRecord, booked: Booked, which: Kills) -> List[Kill]:
    """The kills of `job`'s attempts that `which` reads, booked as `booked`: all
    of them for `Every`, the last for `Freed` when it is the job's current
    attempt. None for a job that booked the whole host."""
    var out = List[Kill]()
    if not booked.is_shape():
        return out^
    var memory_bytes = booked.memory_bytes
    var history = job.attempt.history()
    var first = 0
    if which == Kills.Freed:
        var last = len(history) - 1
        if last < 0 or history[last].number != job.attempt.number():
            return out^
        first = last
    for i in range(first, len(history)):
        var found = kill_of(history[i], memory_bytes)
        if found:
            out.append(found.take())
    return out^
