# =============================================================================
# memory_checks.mojo: the six checks of a class's memory curve: scored, shaped,
# held out, an exact peak, whole series and a bounded spread.
#
# The port of `crates/js-sizing/src/memory_checks.rs`. They gate nothing: a
# class is charged its remaining maximum from its first kept run whatever they
# say, and they measure how well its curve fits, for tuning. All arithmetic is
# integer.
#
# What the port does differently from Rust:
#
#   - `MemoryChecks.pass` is `MemoryChecks.pass_all`, because `pass` is a
#     keyword.
#   - `HeldOutWindow.write` and `read` are public (Mojo has no crate-private
#     visibility); `heap_bytes` counts two bytes a run the window holds and not
#     the capacity of its list.
# =============================================================================

from .curve import SeriesWindow
from .profile_base import (
    CHECK_RUNS,
)
from .profile import (
    Profile,
)
from .record import RecordReader, RecordWriter

# Check 5: at least this many of the last 16 runs carried a whole memory
# series.
comptime MIN_WHOLE_MEMORY_SERIES: Int = 12
# Check 6: the 95th percentile of the kept runs' peaks is at most this many
# times their median.
comptime MAX_SPREAD: UInt64 = 2


@fieldwise_init
struct _HeldRun(Copyable, ImplicitlyCopyable, Movable):
    """One run of a `HeldOutWindow`: its two flags."""

    var held: Bool
    var under_peak: Bool


struct HeldOutWindow(Copyable, Equatable, Movable):
    """For each of a class's last `CHECK_RUNS` runs: whether the curve before
    the run held it (the run never held more than the remaining maximum
    charged from any age) and whether its peak was within the maximum it would
    have been booked at its start. It is the window of checks 3 and 4."""

    var runs_seen: List[_HeldRun]
    """Each run's two flags, oldest first."""

    def __init__(out self):
        """An empty window."""
        self.runs_seen = List[_HeldRun]()

    def push(mut self, held: Bool, under_peak: Bool):
        """Records one run; the window keeps the last `CHECK_RUNS`."""
        self.runs_seen.append(_HeldRun(held, under_peak))
        if len(self.runs_seen) > CHECK_RUNS:
            _ = self.runs_seen.pop(0)

    def write(self, mut out: RecordWriter):
        """Writes the window's stored form (`StoredMemoryChecks`): each run's
        two flags, oldest first."""
        out.list_len(len(self.runs_seen))
        for i in range(len(self.runs_seen)):
            out.flag(self.runs_seen[i].held)
            out.flag(self.runs_seen[i].under_peak)

    @staticmethod
    def read(mut input: RecordReader) -> Optional[Self]:
        """Reads a window `HeldOutWindow.write` wrote: at most `CHECK_RUNS`
        runs; None when the reader could not."""
        var out = Self()
        var count = input.list_len(CHECK_RUNS)
        for _ in range(count):
            var held = input.flag()
            var under_peak = input.flag()
            out.runs_seen.append(_HeldRun(held, under_peak))
        if not input.ok():
            return None
        return Optional[Self](out^)

    def heap_bytes(self) -> Int:
        """The bytes the window holds: two a run."""
        return len(self.runs_seen) * 2

    def runs(self) -> Int:
        """Runs in the window."""
        return len(self.runs_seen)

    def misses(self) -> Int:
        """Runs in the window that held more than the curve charged them."""
        var count = 0
        for i in range(len(self.runs_seen)):
            if not self.runs_seen[i].held:
                count += 1
        return count

    def over_peaks(self) -> Int:
        """Runs in the window whose peak was above the maximum they would have
        been booked."""
        var count = 0
        for i in range(len(self.runs_seen)):
            if not self.runs_seen[i].under_peak:
                count += 1
        return count

    def __eq__(self, other: Self) -> Bool:
        if len(self.runs_seen) != len(other.runs_seen):
            return False
        for i in range(len(self.runs_seen)):
            if (
                self.runs_seen[i].held != other.runs_seen[i].held
                or self.runs_seen[i].under_peak != other.runs_seen[i].under_peak
            ):
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other


def spread_within(peaks: List[UInt32]) -> Bool:
    """Whether the 95th percentile of `peaks` is at most `MAX_SPREAD` times
    their median, both nearest-rank (rank `ceil(0.95 n)` and `ceil(0.5 n)`,
    1-based, of the sorted peaks); False for no peak."""
    var n = len(peaks)
    if n == 0:
        return False
    var sorted = peaks.copy()
    for i in range(1, n):
        var item = sorted[i]
        var j = i
        while j > 0 and sorted[j - 1] > item:
            sorted[j] = sorted[j - 1]
            j -= 1
        sorted[j] = item
    var p95 = sorted[(19 * n + 19) // 20 - 1]
    var median = sorted[(n + 1) // 2 - 1]
    return UInt64(p95) <= MAX_SPREAD * UInt64(median)


@fieldwise_init
struct MemoryChecks(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """The six checks a class passes to be booked its remaining maximum; while
    any fails it books flat."""

    var scored: Bool
    """Check 1: the profile scored `CHECK_RUNS` runs."""
    var shaped: Bool
    """Check 2: the profile is shaped."""
    var held_out: Bool
    """Check 3: none of the last `CHECK_RUNS` runs held more than the curve
    charged it."""
    var exact_peak: Bool
    """Check 4: none of the last `CHECK_RUNS` runs had a peak above the
    maximum it would have been booked."""
    var series_whole: Bool
    """Check 5: at least `MIN_WHOLE_MEMORY_SERIES` of the last `CHECK_RUNS`
    runs carried a whole memory series."""
    var spread: Bool
    """Check 6: the 95th percentile of the kept runs' peaks is within
    `MAX_SPREAD` times their median."""

    @staticmethod
    def of(profile: Profile, series: SeriesWindow, held: HeldOutWindow) -> Self:
        """The checks of `profile`, its series window and its held-out
        window."""
        return Self(
            profile.window().runs == CHECK_RUNS,
            profile.shaped(),
            held.misses() == 0,
            held.over_peaks() == 0,
            series.usable() >= MIN_WHOLE_MEMORY_SERIES,
            spread_within(profile.peaks()),
        )

    def pass_all(self) -> Bool:
        """Whether every check passes. Rust's `pass`."""
        return (
            self.scored
            and self.shaped
            and self.held_out
            and self.exact_peak
            and self.series_whole
            and self.spread
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.scored == other.scored
            and self.shaped == other.shaped
            and self.held_out == other.held_out
            and self.exact_peak == other.exact_peak
            and self.series_whole == other.series_whole
            and self.spread == other.spread
        )

    def __ne__(self, other: Self) -> Bool:
        return not self == other
