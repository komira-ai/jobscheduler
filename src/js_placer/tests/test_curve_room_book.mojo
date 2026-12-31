# =============================================================================
# test_curve_room_book.mojo: what the live curve mode keeps beside the
# scheduler: the live jobs, how each ended, which jobs leave their CPU or memory
# at 0, where a job's CPU fits a host, and a fill.
#
# The port of the tests a_job_leaves_its_cpu_at_0_unless_it_names_it_or_books_the_whole_host
# and a_job_leaves_its_memory_at_0_unless_it_names_it_or_books_the_whole_host of
# crates/js-sched-placer/src/curve_room_tests.rs. The other tests of that file,
# and of curve_room_sum_tests.rs, build an `Engine` and its scheduler and are not
# ported; the fill tests of curve_fill_tests.rs are in test_curve_fill.mojo.
#
# Differences from the Rust tests: the tests of `Ended.of`, `CpuStart`,
# `Granted`, `LiveJob`, `Shaped`, `KindCurve`, `Curved`, `CurveBook` and `Fill` are
# new, of behaviour the Rust engine tests reach through the engine.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationId, JobRecord, JobState, Needs
from js_placer.curve_room_book import (
    CpuStart,
    CurveBook,
    Curved,
    Ended,
    Granted,
    KindCurve,
    LiveJob,
    Shaped,
    leaves_cpu,
    leaves_memory,
)
from js_placer.sizes_base import key_of
from js_placer.sizes_mean import MeanKeys, mean_keys_of
from js_placer.testing import Tables, host, spec_of
from js_placer.testing_sizes import booked, exited, needs as no_needs, of_class, ran
from js_sched.ordered import OrderedMap
from js_sizing import JobCurve, Key
from js_state import StoreTime
from js_types import HostId, JobId, Resources, Slots
from js_types.sched import FarmTime, LeaseId, WorkerId

comptime MIB: UInt64 = 1 << 20


def _shape(tables: Tables, cpu: UInt64, memory: UInt64) raises -> JobRecord:
    var needs = Needs.shape(Resources.new(cpu, memory, 0, Optional[String]()))
    return tables.submit_with("job-" + String(cpu) + "-" + String(memory), spec_of(needs, 600))


def _whole(tables: Tables, id: String) raises -> JobRecord:
    return tables.submit_with(id, spec_of(Needs.whole_host(), 600))


# Asserts which jobs leave their CPU at 0: one that names no CPU (sized from its
# class), also when it names its memory; not one that names its CPU, nor one that
# books the whole host. Catches a named CPU read as a request to be sized.
def test_a_job_leaves_its_cpu_at_0_unless_it_names_it_or_books_the_whole_host() raises:
    var tables = Tables()
    assert_true(leaves_cpu(_shape(tables, 0, 0)))
    assert_true(leaves_cpu(_shape(tables, 0, MIB)))
    assert_false(leaves_cpu(_shape(tables, 1, 0)))
    assert_false(leaves_cpu(_whole(tables, "whole")))


# Asserts which jobs leave their memory at 0, to be charged by their class's memory
# history: one that names no memory, also when it names its CPU; not one that names
# its memory, nor one that books the whole host. Catches a named memory charged by
# its class.
def test_a_job_leaves_its_memory_at_0_unless_it_names_it_or_books_the_whole_host() raises:
    var tables = Tables()
    assert_true(leaves_memory(_shape(tables, 0, 0)))
    assert_true(leaves_memory(_shape(tables, 1_000, 0)))
    assert_false(leaves_memory(_shape(tables, 0, MIB)))
    assert_false(leaves_memory(_whole(tables, "whole")))


# Asserts how a job ended is read from its record: none while it has not ended; the
# end its host reported (a job that exited) with the time the store recorded and
# the mean CPU of its run, its CPU time over the time from its start to its end,
# in millicores; 0 mean when its host reported no usage; and an end that is not
# confirmed for any other end, or an end with no time. Catches a mean over the
# wrong span, a cancelled job counted as confirmed and a job that has not ended
# counted as ended.
def test_how_a_job_ended_is_read_from_its_record() raises:
    var tables = Tables()
    tables.set_ms(5_000)
    var waiting = tables.submit_with("job-waiting", spec_of(Needs.whole_host(), 600))
    assert_false(Bool(Ended.of(waiting)))
    var job = ran(
        tables,
        "job-ran",
        Optional[String](),
        of_class("batch", no_needs(0, 0)),
        booked(1000, MIB),
        exited(0, 2 * MIB, 30_000_000_000),
    )
    var ended = Ended.of(job)
    assert_true(Bool(ended))
    assert_true(ended.value().is_by_host())
    var at_ms = job.ended_at.value().ns // 1_000_000
    var ran_ms = at_ms - job.started_at.value().ns // 1_000_000
    assert_true(ran_ms >= 10_000)
    assert_equal(ended.value().at_ms, at_ms)
    assert_equal(ended.value().mean_millis, UInt64(30_000_000) // ran_ms)
    assert_true(ended.value() == Ended.ByHost(at_ms, UInt64(30_000_000) // ran_ms))
    var failed = job.copy()
    failed.state = JobState.Failed
    assert_true(Ended.of(failed).value() == ended.value())
    var silent = job.copy()
    silent.result = None
    assert_true(Ended.of(silent).value() == Ended.ByHost(at_ms, 0))
    var unstarted = job.copy()
    unstarted.started_at = None
    assert_true(Ended.of(unstarted).value() == Ended.ByHost(at_ms, 0))
    var cancelled = job.copy()
    cancelled.state = JobState.Cancelled
    assert_true(Ended.of(cancelled).value() == Ended.Unconfirmed())
    assert_false(Ended.of(cancelled).value().is_by_host())
    var untimed = job.copy()
    untimed.ended_at = None
    assert_true(Ended.of(untimed).value() == Ended.Unconfirmed())
    assert_true(Ended.ByHost(1, 2) != Ended.ByHost(1, 3))
    assert_true(Ended.ByHost(1, 2) != Ended.ByHost(2, 2))
    assert_true(Ended.ByHost(0, 0) != Ended.Unconfirmed())


# Asserts a run that took less than a millisecond over its start is divided by 1,
# not 0. Catches a division by the elapsed time alone.
def test_a_run_that_ended_the_millisecond_it_started_has_a_ran_time_of_one() raises:
    var tables = Tables()
    tables.set_ms(5_000)
    var job = ran(
        tables,
        "job-ran",
        Optional[String](),
        of_class("batch", no_needs(0, 0)),
        booked(1000, MIB),
        exited(0, 2 * MIB, 30_000_000_000),
    )
    job.ended_at = job.started_at
    var ended = Ended.of(job)
    assert_equal(ended.value().mean_millis, UInt64(30_000_000))
    job.ended_at = Optional[StoreTime](StoreTime(job.started_at.value().ns - 5_000_000))
    assert_equal(Ended.of(job).value().mean_millis, UInt64(30_000_000))


# Asserts the three answers of where a job's CPU fits a host are told apart, each
# by its predicate, and the start of the one that has it. Catches two answers read
# as one and an `At` that loses its start.
def test_a_cpu_start_is_not_curved_never_or_at_a_start() raises:
    assert_true(CpuStart.NotCurved().is_not_curved())
    assert_false(CpuStart.NotCurved().is_never())
    assert_false(CpuStart.NotCurved().is_at())
    assert_true(CpuStart.Never().is_never())
    assert_false(CpuStart.Never().is_not_curved())
    assert_false(CpuStart.Never().is_at())
    var at = CpuStart.At(12_000)
    assert_true(at.is_at())
    assert_false(at.is_never())
    assert_false(at.is_not_curved())
    assert_equal(at.start_ms, UInt64(12_000))
    assert_true(at == CpuStart.At(12_000))
    assert_true(at != CpuStart.At(0))
    assert_true(CpuStart.At(0) != CpuStart.Never())
    assert_true(CpuStart.Never() != CpuStart.NotCurved())


# Asserts a granted lease is equal to another of the same lease and worker only.
# Catches an equality that leaves the worker or the lease out.
def test_a_granted_lease_is_equal_by_its_lease_and_its_worker() raises:
    var granted = Granted(LeaseId.new(2, 7), WorkerId.new("a"))
    assert_true(granted == Granted(LeaseId.new(2, 7), WorkerId.new("a")))
    assert_true(granted != Granted(LeaseId.new(2, 8), WorkerId.new("a")))
    assert_true(granted != Granted(LeaseId.new(2, 7), WorkerId.new("b")))


# Asserts the records of the curve mode keep what they are given: a live job its
# allocation, host, flat figures and what was read of its job, a shape its curve, a
# kind's curve its name and slots, and the hosts of a round their lists and fullest
# sums. Catches a field left unset.
def test_the_records_of_the_curve_mode_keep_what_they_are_given() raises:
    var tables = Tables()
    var job = _shape(tables, 0, 0)
    var live = LiveJob(
        AllocationId(_hi=1, _lo=2),
        host("a"),
        1_500,
        2 * MIB,
        Optional[MeanKeys](mean_keys_of(job)),
        Optional[Key](key_of(job)),
        Optional[MeanKeys](mean_keys_of(job)),
        Optional[UInt64](7_000),
        Optional[Ended](Ended.Unconfirmed()),
    )
    assert_true(live.allocation == AllocationId(_hi=1, _lo=2))
    assert_equal(live.host.as_str(), "a")
    assert_equal(live.flat_millis, UInt64(1_500))
    assert_equal(live.memory_bytes, 2 * MIB)
    assert_true(live.cpu_keys.value() == mean_keys_of(job))
    assert_true(live.memory_key.value() == key_of(job))
    assert_true(live.mean_keys.value() == mean_keys_of(job))
    assert_equal(live.started_ms.value(), UInt64(7_000))
    assert_true(live.ended.value() == Ended.Unconfirmed())
    var shaped = Shaped(JobCurve.held(1_000, 5_000))
    assert_true(shaped.curve == JobCurve.held(1_000, 5_000))
    var values = List[UInt64]()
    for _ in range(65):
        values.append(250)
    var kind = KindCurve(String("small"), Slots.new(values^).value().copy())
    assert_equal(kind.name, "small")
    assert_equal(kind.slots.get(64), UInt64(250))
    var hosts = List[HostId]()
    hosts.append(host("a"))
    var rest = List[HostId]()
    rest.append(host("b"))
    var judged = OrderedMap[WorkerId, UInt64]()
    judged.insert(WorkerId.new("a"), UInt64(900))
    var curved = Curved(hosts^, rest^, judged^)
    assert_equal(curved.hosts[0].as_str(), "a")
    assert_equal(curved.rest[0].as_str(), "b")
    assert_equal(curved.judged.get(WorkerId.new("a")).value(), UInt64(900))


# Asserts a new book holds no live job, table, sum, term, shadowed job, watch or
# prediction, and that it walked no host. Catches a book that starts with
# something in it.
def test_a_new_curve_book_holds_nothing() raises:
    var book = CurveBook()
    assert_equal(len(book.live), 0)
    assert_equal(len(book.tables), 0)
    assert_equal(len(book.held), 0)
    assert_equal(len(book.walked_hosts), 0)
    assert_true(book.walked_at == FarmTime.default())
    assert_equal(len(book.sums), 0)
    assert_equal(len(book.terms), 0)
    assert_equal(len(book.shadowed), 0)
    assert_false(Bool(book.oldest.job))
    assert_false(Bool(book.oldest.room))
    assert_equal(len(book.predictions), 0)


def main() raises:
    test_a_job_leaves_its_cpu_at_0_unless_it_names_it_or_books_the_whole_host()
    test_a_job_leaves_its_memory_at_0_unless_it_names_it_or_books_the_whole_host()
    test_how_a_job_ended_is_read_from_its_record()
    test_a_run_that_ended_the_millisecond_it_started_has_a_ran_time_of_one()
    test_a_cpu_start_is_not_curved_never_or_at_a_start()
    test_a_granted_lease_is_equal_by_its_lease_and_its_worker()
    test_the_records_of_the_curve_mode_keep_what_they_are_given()
    test_a_new_curve_book_holds_nothing()
    print("test_curve_room_book: PASS")
