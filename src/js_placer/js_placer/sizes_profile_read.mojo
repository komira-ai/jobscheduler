# =============================================================================
# sizes_profile_read.mojo: a series as a result records it, with its points in
# the profile's unit, and the two figures the learner reads of it: its seconds
# and its mean.
#
# The port of `crates/js-sched-placer/src/sizes_profile.rs`: the struct `Read`
# and its two methods (lines 294-330).
#
# Differences from Rust:
# - `Read` is a module of its own, below `sizes_profile_demand` and
#   `sizes_profile_part`, which each need its type while the other needs
#   theirs: it imports nothing of the placer.
# - `Read` compares with `==` (the Rust derives `PartialEq`), written out.
# - The mean of a series is `js_sizing.ratio` over its work and its seconds,
#   which is the Rust `(work * 2 + secs).checked_div(secs * 2)` held at the
#   largest `UInt32`.
# =============================================================================

from js_sizing import ratio


@fieldwise_init
struct Read(Copyable, Equatable, Movable):
    """A series as a result records it, with its points in the profile's unit."""

    var granularity_secs: UInt32
    """Seconds one point covers; 0 reads as 1."""
    var points: List[UInt32]
    """The points, oldest first."""
    var run_usec: UInt64
    """The run's wall time in microseconds; it ends the last point."""
    var partial: Bool
    """Whether the series misses the start of the run."""

    def secs(self) -> UInt64:
        """The run's seconds as the learner reads the series
        (`js_sizing.RunSeries`): `granularity_secs` a point, the last point up
        to the run rounded up to a whole second, at least one second and at
        most a point; 0 for a series with no point."""
        var g = UInt64(self.granularity_secs)
        if g == 0:
            g = 1
        var n = UInt64(len(self.points))
        if n == 0:
            return 0
        var rounded = self.run_usec // 1_000_000
        if self.run_usec % 1_000_000 != 0:
            rounded += 1
        var least = (n - 1) * g + 1
        var most = n * g
        if rounded < least:
            return least
        if rounded > most:
            return most
        return rounded

    def mean(self) -> Optional[UInt32]:
        """The series' mean as the learner reads it (`js_sizing.Checked`'s
        `actual_mean`): its work over its seconds (`Read.secs`), rounded half
        up, in its unit; None for a series with no point."""
        var secs = self.secs()
        var g = UInt64(self.granularity_secs)
        if g == 0:
            g = 1
        var work = UInt128(0)
        for i in range(len(self.points)):
            var start = UInt64(i) * g
            var span = UInt64(0)
            if secs > start:
                span = secs - start
            if span > g:
                span = g
            work += UInt128(self.points[i]) * UInt128(span)
        return ratio(work, UInt128(secs))

    def __eq__(self, other: Self) -> Bool:
        if self.granularity_secs != other.granularity_secs:
            return False
        if self.run_usec != other.run_usec or self.partial != other.partial:
            return False
        if len(self.points) != len(other.points):
            return False
        for i in range(len(self.points)):
            if self.points[i] != other.points[i]:
                return False
        return True

    def __ne__(self, other: Self) -> Bool:
        return not self == other
