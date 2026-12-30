# Ported from crates/js-sched-placer/src/sizes_at_booking_tests.rs (all five of its tests are here).
#
# A success whose group's `memory.peak` came within 5% of its booking and stayed within it
# reached its booking (a host that holds a job at its booking held it there), so its class
# books a step above the booking next (`1.2 x` the booking plus 128 MiB, rounded up to
# 256 MiB), up to the whole host, whatever its lower non-file peak. The runs here report a
# non-file series peak of their own below the `memory.peak`, as a job whose page cache filled
# the rest of its limit does. The host is 16 GiB.

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, CpuPeak, CpuThrottle, JobEnd, JobRecord, ResourceUsage
from js_sizing import Bounds
from js_types import MemorySeries

from js_placer import JobSizes, observe, set_bounds
from js_placer.sizes_base import reached
from js_placer.testing import Tables
from js_placer.testing_sizes import (
    GIB,
    MIB,
    MODULE_COLD,
    booked,
    bounds,
    exited,
    needs,
    of_class,
    queued,
    ran,
    size,
)


def _secs(n: UInt64) -> UInt64:
    """A duration of `n` seconds, in nanoseconds."""
    return n * 1_000_000_000


# A success whose group peaked at `group` bytes (`memory.peak`) and whose non-file series
# peaked at `series_mib` MiB.
def _held(group: UInt64, series_mib: UInt32) raises -> JobEnd:
    var end = exited(0, group, _secs(30))
    var out = end.output().value().copy()
    out.memory_series = Optional[MemorySeries](
        MemorySeries.new(
            1, [UInt32(100), UInt32(series_mib), UInt32(200)], 3_000_000, False
        ).value().copy()
    )
    return JobEnd.exited(0, out^)


@fieldwise_init
struct _Run(Copyable, Movable):
    """One run of the class: the ended job and the booking it ran under."""

    var job: JobRecord
    var at: Booked


# The runs of one class, each with the booking it ran under, and the class's next booking.
struct _Class(Movable):
    var tables: Tables
    var history: List[_Run]

    def __init__(out self) raises:
        self.tables = Tables()
        self.history = List[_Run]()

    # `n` runs booked `memory` bytes that each end as `end` gives.
    def run(mut self, n: Int, memory: UInt64, end: JobEnd) raises:
        for _ in range(n):
            var id = String("run-", len(self.history))
            var at = booked(2000, memory)
            var job = ran(
                self.tables,
                id,
                Optional[String](),
                of_class("compile", needs(0, 0)),
                at,
                end.copy(),
            )
            self.history.append(_Run(job^, at))

    # The memory the next job of the class books, taught every run so far.
    def next(self) raises -> UInt64:
        var sizes = JobSizes.with_cold(MODULE_COLD)
        set_bounds(sizes, Optional[Bounds](bounds()))
        for i in range(len(self.history)):
            assert_true(
                observe(sizes, self.history[i].job, self.history[i].at),
                String(self.history[i].job.id.as_str(), " teaches a run"),
            )
        var next = size(sizes, queued("next", of_class("compile", needs(0, 0))))
        return next[1]


# Asserts that a run held at its booking books its class one step above that booking: five
# runs of 6450 MiB book 7.75 GiB; a run under 7.75 GiB whose group peaked at the whole
# booking while its non-file series peaked at 6450 MiB books the next job 9.5 GiB
# (`1.2 x 7.75 GiB + 128 MiB`). Catches the class booked from the non-file peak of a run its
# booking held (7.75 GiB again), which keeps it at the limit that holds it, run after run.
def test_a_run_held_at_its_booking_books_the_class_a_step_above_it() raises:
    var class_ = _Class()
    class_.run(5, 12 * GIB, exited(0, 6450 * MIB, _secs(30)))
    assert_equal(class_.next(), 7936 * MIB)
    class_.run(1, 7936 * MIB, _held(7936 * MIB, 6450))
    assert_equal(class_.next(), 9728 * MIB, "a step above the booking")


# Asserts that a class that stops reaching its booking stays where it is: after a run held at
# 7.75 GiB books 9.5 GiB, forty runs under 9.5 GiB whose group peaks at 7.8 GiB (82% of the
# booking) keep it at 9.5 GiB: neither back down to 7.75 GiB nor further up. Catches a step
# undone by the next run that fits (the class would be held again on the run after), and a
# class that keeps climbing once its runs fit.
def test_a_class_that_stops_reaching_its_booking_stays_where_it_is() raises:
    var class_ = _Class()
    class_.run(5, 12 * GIB, exited(0, 6450 * MIB, _secs(30)))
    class_.run(1, 7936 * MIB, _held(7936 * MIB, 6450))
    class_.run(40, 9728 * MIB, _held(7800 * MIB, 6450))
    assert_equal(class_.next(), 9728 * MIB)


# Asserts the cap: a class whose runs keep reaching their booking near the host climbs to the
# whole host and no further. Runs of 11 GiB book 13.5 GiB; a run held at 13.5 GiB books the
# whole 16 GiB host (a step above, `1.2 x 13.5 GiB + 128 MiB`, would be 16.5 GiB); runs held
# at the 16 GiB booking keep it at 16 GiB. Catches a step that books past the host, and a
# class held at the host's whole memory dropped back to its non-file peaks.
def test_a_class_held_at_its_booking_near_the_host_stops_at_the_whole_host() raises:
    var class_ = _Class()
    class_.run(5, 16 * GIB, exited(0, 11 * GIB, _secs(30)))
    assert_equal(class_.next(), 13824 * MIB)
    class_.run(1, 13824 * MIB, _held(13824 * MIB, 11 * 1024))
    assert_equal(class_.next(), 16 * GIB, "the whole host")
    class_.run(10, 16 * GIB, _held(16 * GIB - 100 * MIB, 11 * 1024))
    assert_equal(class_.next(), 16 * GIB, "and no further")


def _next_at(booking: UInt64, group: UInt64) raises -> UInt64:
    """The next booking of a class whose five runs booked `booking` and held a group peak of
    `group` against a non-file peak of 6 GiB."""
    var class_ = _Class()
    class_.run(5, booking, _held(group, 6 * 1024))
    return class_.next()


# Asserts where a run reaches its booking, against a 10 GiB booking with a 6 GiB non-file
# peak: a group peak of exactly 95% of the booking reached it (12.25 GiB next, a step above
# it), one byte under did not, and neither did a group peak one byte past the booking (a run
# that used more than it booked, which no host held); both book from the non-file peak
# (7.5 GiB). Catches the 95% edge off by one either way, and a run past its booking taken as
# held there.
def test_a_run_reaches_its_booking_from_95_percent_of_it_to_the_booking_itself() raises:
    var booking = 10 * GIB
    var edge = booking // 20 * 19
    assert_equal(_next_at(booking, edge), 12544 * MIB, "at 95%")
    assert_equal(_next_at(booking, booking), 12544 * MIB, "at the booking")
    assert_equal(_next_at(booking, edge - 1), 7680 * MIB, "just under 95%")
    assert_equal(_next_at(booking, booking + 1), 7680 * MIB, "past the booking")


def _usage(peak: UInt64) -> ResourceUsage:
    return ResourceUsage(
        cpu_time_ns=0,
        peak_memory_bytes=peak,
        cpu_throttle=Optional[CpuThrottle](),
        cpu_pressure_some_ns=Optional[UInt64](),
        cpu_peak=Optional[CpuPeak](),
        peak_swap_bytes=Optional[UInt64](),
        peak_open_files=Optional[UInt64](),
    )


# Asserts that a booking of 0 is never reached, not even by a group peak of 0, while a
# booking is reached by a group peak at it. Catches a run with no booking taken as held at
# it.
def test_a_booking_of_0_is_never_reached() raises:
    assert_false(reached(_usage(0), 0))
    assert_false(reached(_usage(GIB), 0))
    assert_true(reached(_usage(GIB), GIB))


def main() raises:
    test_a_run_held_at_its_booking_books_the_class_a_step_above_it()
    test_a_class_that_stops_reaching_its_booking_stays_where_it_is()
    test_a_class_held_at_its_booking_near_the_host_stops_at_the_whole_host()
    test_a_run_reaches_its_booking_from_95_percent_of_it_to_the_booking_itself()
    test_a_booking_of_0_is_never_reached()
    print("test_sizes_at_booking: PASS")
