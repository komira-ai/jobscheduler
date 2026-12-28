# =============================================================================
# test_memory_retry.mojo: the rule of a retry for memory: how much the next
# attempt books, and every end of the rule.
#
# The port of crates/js-jobs/src/memory_retry_tests.rs. All ten Rust tests are
# here; none needs the job store.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_state import StoreTime
from js_types import HostId, JobId, Resources

from js_jobs._ordered import OrderedMap
from js_jobs.attempt import AttemptTrail
from js_jobs.class_ import JobClass
from js_jobs.codec.core import Carried
from js_jobs.codec.fixtures import full_spec
from js_jobs.ids import ClientName
from js_jobs.memory_retry import (
    HostMemoryRetry,
    MemoryEnd,
    MemoryRetry,
    after_kill,
    host_memory_retry,
    memory_retry,
)
from js_jobs.queue import QueueTrail
from js_jobs.record import Booked, Needs
from js_jobs.record_rows import JobRecord
from js_jobs.result import JobResult
from js_jobs.states import Exclusion, JobState, LostCause

comptime GIB: UInt64 = 1 << 30


def _none() -> Optional[UInt64]:
    return Optional[UInt64]()


def _some(n: UInt64) -> Optional[UInt64]:
    return Optional[UInt64](n)


def _job(var needs: Needs, asked: Optional[UInt64]) raises -> JobRecord:
    """A running job that needs `needs`, an earlier retry for memory having
    asked for `asked`."""
    var spec = full_spec()
    spec.needs = needs^
    return JobRecord(
        id=JobId.parse("job-a"),
        spec=spec^,
        priority=0,
        state=JobState.Running,
        submitted_at=StoreTime.ZERO,
        placed_at=Optional[StoreTime](),
        started_at=Optional[StoreTime](),
        ended_at=Optional[StoreTime](),
        host=Optional[HostId](),
        cancel_requested=False,
        cancel_requested_at=Optional[StoreTime](),
        result=Optional[JobResult](),
        start_failure_detail=Optional[String](),
        lost_cause=Optional[LostCause](),
        retry_memory_bytes=asked,
        class_=JobClass.Default,
        retention_ends=Optional[StoreTime](),
        deadline_floor=Optional[StoreTime](),
        client=Optional[ClientName](),
        failed_prepares=0,
        prepare_bars=OrderedMap[HostId, Exclusion](),
        held_refusals=List[HostId](),
        capacity_refusals=List[HostId](),
        input_refusals=List[HostId](),
        queue=QueueTrail(),
        attempt=AttemptTrail(),
        carried=Carried(),
    )


def _shape(cpu: UInt64, memory: UInt64) raises -> Needs:
    """What a job that names `cpu` millicores and `memory` bytes needs."""
    return Needs.shape(Resources.new(cpu, memory, 0, Optional[String]()))


def _booking(memory: UInt64) -> Booked:
    """A share of the host that books `memory` bytes."""
    return Booked.shape(
        cpu_millis=1000,
        memory_bytes=memory,
        disk_bytes=0,
        accelerators=0,
        open_files=0,
    )


def _expect_retry(
    job: JobRecord,
    booked: Booked,
    held: Optional[UInt64],
    booked_bytes: UInt64,
    at_least: UInt64,
    what: String,
) raises:
    var got = memory_retry(job, booked, held)
    assert_true(got == MemoryRetry.retry(booked_bytes, at_least), what + ": " + String(got))


def _expect_end(
    job: JobRecord,
    booked: Booked,
    held: Optional[UInt64],
    why: MemoryEnd,
    what: String,
) raises:
    var got = memory_retry(job, booked, held)
    assert_true(got == MemoryRetry.end(why.copy()), what + ": " + String(got))


@fieldwise_init
struct _RetryCase(Copyable, Movable):
    """One host-memory retry case: what the job held, its booking, what an
    earlier retry asked for, and the booking wanted."""

    var held: Optional[UInt64]
    var booking: UInt64
    var asked: Optional[UInt64]
    var want: UInt64


def _expect_host_retry(
    job: JobRecord,
    booked: Booked,
    held: Optional[UInt64],
    at_least: Optional[UInt64],
    what: String,
) raises:
    var got = host_memory_retry(job, booked, held)
    assert_true(got == HostMemoryRetry.retry(at_least), what + ": " + String(got))


def _expect_host_end(
    job: JobRecord,
    booked: Booked,
    held: Optional[UInt64],
    why: MemoryEnd,
    what: String,
) raises:
    var got = host_memory_retry(job, booked, held)
    assert_true(got == HostMemoryRetry.end(why.copy()), what + ": " + String(got))


def test_the_next_booking_is_twice_the_larger_of_the_booking_and_what_it_held() raises:
    """The next booking is twice the larger of the booking and what was held,
    saturating at the largest booking. Catches a step other than twice the
    larger of the booking and what was held, one that ignores what was held,
    and one that overflows at the largest booking."""
    assert_equal(after_kill(GIB, _none()), 2 * GIB)
    assert_equal(after_kill(GIB, _some(GIB // 2)), 2 * GIB)
    assert_equal(after_kill(GIB, _some(3 * GIB // 2)), 3 * GIB)
    assert_equal(after_kill(0, _some(GIB)), 2 * GIB)
    assert_equal(after_kill(0, _none()), 0)
    assert_equal(after_kill(UInt64.MAX, _none()), UInt64.MAX)
    assert_equal(after_kill(UInt64.MAX // 2 + 1, _none()), UInt64.MAX)


def test_a_history_sized_job_killed_at_or_above_its_booking_runs_again_with_more() raises:
    """A job whose memory the history sizes, held at least its booking or
    reporting nothing held, runs again with the doubled booking, never below
    an earlier retry's ask. Catches a kill of a history-sized job that is not
    run again, one run again at no more memory, and a first kill held to an
    earlier floor it never had: the job leaves its memory (and its CPU, or
    names the CPU alone) to the history."""
    _expect_retry(_job(_shape(0, 0), _none()), _booking(4 * GIB), _none(), 4 * GIB, 8 * GIB, "none held")
    _expect_retry(_job(_shape(1500, 0), _none()), _booking(4 * GIB), _some(4 * GIB), 4 * GIB, 8 * GIB, "cpu named")
    _expect_retry(_job(_shape(0, 0), _none()), _booking(4 * GIB), _some(6 * GIB), 4 * GIB, 12 * GIB, "held more")
    _expect_retry(_job(_shape(0, 0), _some(8 * GIB)), _booking(8 * GIB), _some(8 * GIB + 1), 8 * GIB, 16 * GIB + 2, "asked equal")
    _expect_retry(_job(_shape(0, 0), _some(8 * GIB)), _booking(9 * GIB), _none(), 9 * GIB, 18 * GIB, "above asked")
    _expect_retry(_job(_shape(0, 0), _none()), _booking(0), _some(GIB), 0, 2 * GIB, "unbooked but held")


def test_a_job_that_names_its_memory_or_books_the_whole_host_ends_at_its_kill() raises:
    """A job that names its memory (with or without its CPU), or books the
    whole host, ends at its first kill. Catches a booking the client gave
    changed by the service."""
    var held = _some(4 * GIB)
    var named = MemoryEnd.named()
    _expect_end(_job(_shape(0, 2 * GIB), _none()), _booking(2 * GIB), held, named, "memory")
    _expect_end(_job(_shape(1500, 2 * GIB), _none()), _booking(2 * GIB), held, named, "cpu and memory")
    _expect_end(_job(Needs.whole_host(), _none()), Booked.whole_host(), held, named, "whole host")
    _expect_end(_job(Needs.whole_host(), _none()), _booking(2 * GIB), held, named, "whole host, shared booking")
    _expect_end(_job(_shape(0, 0), _none()), Booked.whole_host(), held, named, "whole booking")


def test_a_kill_below_the_booking_ends_the_job() raises:
    """A kill below its booking ends the job; a kill exactly at its booking
    is the booking's. Catches a kill below its booking (a limit the job set
    itself) run again, which would double the booking up to the largest host
    for a limit no booking moves."""
    var job = _job(_shape(0, 0), _none())
    _expect_end(
        job,
        _booking(4 * GIB),
        _some(4 * GIB - 1),
        MemoryEnd.below_booking(4 * GIB, 4 * GIB - 1),
        "below",
    )
    assert_true(memory_retry(job, _booking(4 * GIB), _some(4 * GIB)).is_retry())


def test_an_attempt_booked_less_than_the_last_kill_asked_for_ends_the_job() raises:
    """An attempt booked less than the last kill asked for ends the job; one
    booked exactly what was asked for runs again. Catches the bound: retries
    that go on once the booking stops growing."""
    var job = _job(_shape(0, 0), _some(16 * GIB))
    _expect_end(
        job,
        _booking(12 * GIB),
        _none(),
        MemoryEnd.no_larger_host(12 * GIB, 16 * GIB),
        "less than asked",
    )
    _expect_retry(job, _booking(16 * GIB), _none(), 16 * GIB, 32 * GIB, "as asked")


def test_a_booking_that_cannot_grow_ends_the_job() raises:
    """A booking of nothing with nothing held ends the job as unbooked, and
    one no doubling passes ends it as no larger host. Catches a retry with
    nothing to step up from and one at a booking no doubling passes, either of
    which would run the job again at the same size."""
    var job = _job(_shape(0, 0), _none())
    _expect_end(job, _booking(0), _none(), MemoryEnd.unbooked(), "nothing")
    _expect_end(job, _booking(0), _some(0), MemoryEnd.unbooked(), "held nothing")
    _expect_end(
        job,
        _booking(UInt64.MAX),
        _none(),
        MemoryEnd.no_larger_host(UInt64.MAX, UInt64.MAX),
        "largest booking",
    )


def test_a_job_no_host_fits_ends_after_the_doublings_to_the_largest_host() raises:
    """From a 1 GiB booking on hosts of 256 GiB, a job that every attempt kills
    runs 9 attempts with growing bookings and the 10th kill, at the host's
    whole memory again, ends it. Catches the bound counted wrong."""
    var host = 256 * GIB
    var job = _job(_shape(0, 0), _none())
    var booked = GIB
    var bookings = List[UInt64]()
    while True:
        bookings.append(booked)
        var got = memory_retry(job, _booking(booked), _some(booked))
        if got.is_retry():
            job.retry_memory_bytes = _some(got.at_least)
            booked = got.at_least if got.at_least < host else host
        else:
            assert_true(
                got.why == MemoryEnd.no_larger_host(host, 2 * host),
                String(got),
            )
            break
    var gib = List[UInt64]()
    for i in range(len(bookings)):
        gib.append(bookings[i] // GIB)
    var want: List[UInt64] = [1, 2, 4, 8, 16, 32, 64, 128, 256, 256]
    assert_equal(len(gib), len(want))
    for i in range(len(want)):
        assert_equal(gib[i], want[i])


def test_a_host_memory_kill_of_a_sized_job_runs_again_with_more_and_a_victim_always_runs_again() raises:
    """A job the service sizes, ended for its host's memory, runs again booking
    at least the doubled step and never less than an earlier retry asked for;
    a victim (held less than its booking, or reported nothing) always runs
    again. Catches a host-memory kill that runs again at its old booking, one
    whose step ignores what was held, one that steps below what an earlier
    retry asked for, and one that ends a victim however often its booking was
    already raised."""
    var cases: List[_RetryCase] = [
        _RetryCase(_none(), GIB, _none(), 2 * GIB),
        _RetryCase(_none(), GIB, _some(3 * GIB), 6 * GIB),
        _RetryCase(_none(), GIB, _some(GIB // 2), 2 * GIB),
        _RetryCase(_none(), 0, _some(GIB), 2 * GIB),
        _RetryCase(_some(8 * GIB), 4 * GIB, _some(GIB), 8 * GIB),
        _RetryCase(_some(8 * GIB), 4 * GIB, _none(), 8 * GIB),
        _RetryCase(_some(2 * GIB), 4 * GIB, _some(5 * GIB), 10 * GIB),
        _RetryCase(_some(16 * GIB), 4 * GIB, _some(4 * GIB - 1), 16 * GIB),
    ]
    for i in range(len(cases)):
        _expect_host_retry(
            _job(_shape(1000, 0), cases[i].held),
            _booking(cases[i].booking),
            cases[i].asked,
            _some(cases[i].want),
            "case " + String(i),
        )
    _expect_host_retry(_job(_shape(1000, 0), _none()), _booking(0), _none(), _none(), "unbooked")


def test_a_host_memory_kill_that_filled_a_booking_that_cannot_grow_ends_the_job() raises:
    """An attempt that held all its booking when the booking could not grow ends
    the job; while the booking can grow it runs again. Catches a job held back
    by the largest host that loops for ever once its own memory fills that
    host, and one that ends at the first attempt that filled its booking while
    the booking can grow."""
    var end = MemoryEnd.no_larger_host(4 * GIB, 8 * GIB)
    _expect_host_end(_job(_shape(1000, 0), _some(8 * GIB)), _booking(4 * GIB), _some(4 * GIB), end, "filled")
    _expect_host_end(_job(_shape(1000, 0), _some(8 * GIB)), _booking(4 * GIB), _some(9 * GIB), end, "overfilled")
    _expect_host_retry(
        _job(_shape(1000, 0), _some(4 * GIB)),
        _booking(4 * GIB),
        _some(4 * GIB),
        _some(8 * GIB),
        "grows",
    )


def test_a_job_its_client_sized_runs_again_as_booked_unless_it_held_all_it_named() raises:
    """A job its client sized runs again as booked unless it held all it named.
    Catches a host-memory kill that raises a booking its client gave, one that
    ends a victim that named its memory or booked the whole host, and one that
    runs again for ever a job whose own memory went past what its client
    named."""
    var held_less: List[Optional[UInt64]] = [_none(), _some(GIB), _some(4 * GIB - 1)]
    for i in range(len(held_less)):
        _expect_host_retry(
            _job(_shape(1000, 4 * GIB), _none()), _booking(4 * GIB), held_less[i], _none(), "victim " + String(i)
        )
    _expect_host_end(_job(_shape(1000, 4 * GIB), _none()), _booking(4 * GIB), _some(4 * GIB), MemoryEnd.named(), "filled")
    _expect_host_end(_job(_shape(1000, 4 * GIB), _none()), _booking(4 * GIB), _some(64 * GIB), MemoryEnd.named(), "overfilled")
    _expect_host_retry(_job(Needs.whole_host(), _none()), Booked.whole_host(), _some(512 * GIB), _none(), "whole host")
    _expect_host_retry(_job(_shape(1000, 4 * GIB), _none()), Booked.whole_host(), _some(512 * GIB), _none(), "named, whole booking")


def main() raises:
    test_the_next_booking_is_twice_the_larger_of_the_booking_and_what_it_held()
    test_a_history_sized_job_killed_at_or_above_its_booking_runs_again_with_more()
    test_a_job_that_names_its_memory_or_books_the_whole_host_ends_at_its_kill()
    test_a_kill_below_the_booking_ends_the_job()
    test_an_attempt_booked_less_than_the_last_kill_asked_for_ends_the_job()
    test_a_booking_that_cannot_grow_ends_the_job()
    test_a_job_no_host_fits_ends_after_the_doublings_to_the_largest_host()
    test_a_host_memory_kill_of_a_sized_job_runs_again_with_more_and_a_victim_always_runs_again()
    test_a_host_memory_kill_that_filled_a_booking_that_cannot_grow_ends_the_job()
    test_a_job_its_client_sized_runs_again_as_booked_unless_it_held_all_it_named()
    print("test_memory_retry: PASS")
