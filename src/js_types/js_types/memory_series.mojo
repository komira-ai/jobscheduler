# =============================================================================
# memory_series.mojo: a job's memory over its run, second by second and
# coarsened as it ran, as the server keeps it: the form a host reports in a
# job's result.
#
# The port of `js_types::memory_series`
# (crates/js-types/src/memory_series.rs).
#
# `MemorySeries.peak_bytes` multiplies without the Rust code's saturation: the
# largest point is at most 32 bits and a point is 2^20 bytes, so the product
# fits 64 bits.
# =============================================================================

# The most points a `MemorySeries` holds.
comptime MEMORY_SERIES_MAX_POINTS: Int = 128

# The bytes of one unit of a `MemorySeries` point: one MiB.
comptime MEMORY_SERIES_BYTES_PER_POINT: UInt64 = UInt64(1) << 20


@fieldwise_init
struct MemorySeries(Copyable, Equatable, Movable):
    """A job's non-file memory over its run: at most
    `MEMORY_SERIES_MAX_POINTS` points, each the most the job held over
    `granularity_secs` seconds of its run, in order from its start, in MiB
    rounded up (`MEMORY_SERIES_BYTES_PER_POINT`).

    Non-file memory is what the job's control group holds less its file pages
    that are not shared memory and less its reclaimable slab
    (`memory.current - (file - shmem) - slab_reclaimable` of its
    `memory.stat`): its anonymous memory, the kernel memory the kernel cannot
    free and its shared memory and tmpfs pages, which the kernel cannot drop,
    and none of the page cache of the files it read or of the slab it can
    free, which it can (an agent of an earlier release counts the reclaimable
    slab as held). A series that counts swap (`counts_swap`) adds the group's
    pages in swap to it, which its `memory.current` leaves out and the job
    still holds.

    The series starts at one second a point; each time a run outlasts its
    points, neighbouring points are combined in pairs by their maximum and the
    granularity doubles, so the largest point is the most the job was seen to
    hold at any sample.

    A series is well formed when its granularity is a power of two that fits
    16 bits and it has at most `MEMORY_SERIES_MAX_POINTS` points
    (`MemorySeries.new`); the server keeps only well-formed ones.
    """

    # The seconds each point covers: 1, 2, 4, 8 and so on.
    var granularity_secs: UInt32
    # The most non-file memory of each span of the run, in MiB rounded up.
    var points: List[UInt32]
    # The job's run as its host measured it, in microseconds.
    var run_usec: UInt64
    # Whether the series misses the start of the run (a run its host adopted
    # after a restart of its own).
    var partial: Bool
    # Whether each point counts the job's pages in swap as well (on Linux the
    # group's `memory.swap.current`, a page in zswap at its whole size and
    # once), so its largest point is the most the job held in memory and in
    # swap together, and the run's swap peak is not added to it. False for a
    # series of an agent from before the field and a Mac's, which count no
    # swap, and for every series `MemorySeries.new` makes.
    var counts_swap: Bool

    @staticmethod
    def new(
        granularity_secs: UInt32,
        var points: List[UInt32],
        run_usec: UInt64,
        partial: Bool,
    ) -> Optional[Self]:
        """The series of `points` at `granularity_secs` seconds a point over a
        run of `run_usec` microseconds, when it is well formed: a granularity
        that is a power of two and fits 16 bits, and at most
        `MEMORY_SERIES_MAX_POINTS` points. None otherwise."""
        var series = Self(
            granularity_secs=granularity_secs,
            points=points^,
            run_usec=run_usec,
            partial=partial,
            counts_swap=False,
        )
        if series.is_well_formed():
            return Optional[Self](series^)
        return None

    def is_well_formed(self) -> Bool:
        """Whether the series is well formed: a granularity that is a power of
        two and fits 16 bits, and at most `MEMORY_SERIES_MAX_POINTS`
        points."""
        var g = self.granularity_secs
        var power_of_two = g != 0 and g <= 65535 and (g & (g - 1)) == 0
        return power_of_two and len(self.points) <= MEMORY_SERIES_MAX_POINTS

    def peak_bytes(self) -> Optional[UInt64]:
        """The most memory the series saw, in bytes: its largest point times
        `MEMORY_SERIES_BYTES_PER_POINT`. None for a series with no point."""
        if len(self.points) == 0:
            return None
        var most = self.points[0]
        for i in range(1, len(self.points)):
            if self.points[i] > most:
                most = self.points[i]
        return Optional[UInt64](UInt64(most) * MEMORY_SERIES_BYTES_PER_POINT)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.granularity_secs == other.granularity_secs
            and self.points == other.points
            and self.run_usec == other.run_usec
            and self.partial == other.partial
            and self.counts_swap == other.counts_swap
        )
