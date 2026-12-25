# =============================================================================
# cpu_series.mojo: a job's CPU over its run, second by second and coarsened as
# it ran, as the server keeps it: the form a host reports in a job's result and
# the form the usage history and the usage listing hold.
#
# The port of `js_types::cpu_series` (crates/js-types/src/cpu_series.rs).
# =============================================================================

# The most points a `CpuSeries` holds.
comptime CPU_SERIES_MAX_POINTS: Int = 128


@fieldwise_init
struct CpuSeries(Copyable, Equatable, Movable):
    """A job's CPU over its run: at most `CPU_SERIES_MAX_POINTS` points, each
    the mean CPU of the job over `granularity_secs` seconds of its run, in
    order from its start, in sixteenths of a core (16 is one core busy for the
    whole span).

    The series starts at one second a point; each time a run outlasts its
    points, neighbouring points are combined in pairs by their mean and the
    granularity doubles. The last point covers what is left of the run after
    the others. The server keeps a series as the host reported it and reads
    nothing into it.

    A series is well formed when its granularity is a power of two that fits
    16 bits and it has at most `CPU_SERIES_MAX_POINTS` points
    (`CpuSeries.new`); the server stores and lists only well-formed ones.
    """

    # The seconds each point covers: 1, 2, 4, 8 and so on.
    var granularity_secs: UInt32
    # The mean CPU of each span of the run, in sixteenths of a core.
    var points: List[UInt16]
    # The job's run as its host measured it, in microseconds.
    var run_usec: UInt64
    # Whether the series misses the start of the run (a run its host adopted
    # after a restart of its own).
    var partial: Bool

    @staticmethod
    def new(
        granularity_secs: UInt32,
        var points: List[UInt16],
        run_usec: UInt64,
        partial: Bool,
    ) -> Optional[Self]:
        """The series of `points` at `granularity_secs` seconds a point over a
        run of `run_usec` microseconds, when it is well formed: a granularity
        that is a power of two and fits 16 bits, and at most
        `CPU_SERIES_MAX_POINTS` points. None otherwise."""
        var series = Self(
            granularity_secs=granularity_secs,
            points=points^,
            run_usec=run_usec,
            partial=partial,
        )
        if series.is_well_formed():
            return Optional[Self](series^)
        return None

    def is_well_formed(self) -> Bool:
        """Whether the series is well formed: a granularity that is a power of
        two and fits 16 bits, and at most `CPU_SERIES_MAX_POINTS` points."""
        var g = self.granularity_secs
        var power_of_two = g != 0 and g <= 65535 and (g & (g - 1)) == 0
        return power_of_two and len(self.points) <= CPU_SERIES_MAX_POINTS

    def __eq__(self, other: Self) -> Bool:
        return (
            self.granularity_secs == other.granularity_secs
            and self.points == other.points
            and self.run_usec == other.run_usec
            and self.partial == other.partial
        )
