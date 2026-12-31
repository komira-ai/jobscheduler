# =============================================================================
# test_oldest.mojo: the oldest queued job a pass watches, how long it had waited
# and whether an open host had room on its CPU for it.
#
# The port of the test room_on_the_booked_cpu_is_judged_per_host_at_the_capacity_and_for_the_whole_host
# of crates/js-sched-placer/src/jobs_oldest_tests.rs, which reads the room alone.
# The tests that run a pass of a `SchedPlacer` through `PassMetrics`
# (a_pass_tells_the_wait_of_the_job_submitted_first_before_it_places_it,
# nothing_is_told_of_an_empty_queue_or_without_the_stores_clock_and_the_oldest_is_told_once,
# the_room_of_a_curve_host_is_its_sum_and_that_of_any_other_its_booked_cpu,
# a_full_host_is_told_as_no_room_and_a_skipped_pass_tells_nothing) and the three tests of
# curve_oldest_tests.rs need the engine and its scheduler: they are not ported.
#
# Differences from the Rust tests: `Oldest.told` answers the `OldestQueued` it
# tells, so the tests below assert it directly; `oldest_of` and `read` take the
# queued jobs as a list. The other tests are new, of the same behaviour.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked, Capacity, JobRecord, Needs
from js_placer import OpenHost, Room
from js_placer.oldest import OldestQueued, OldestRoom, OldestWatch, oldest_of, read
from js_placer.testing import Tables, host, spec_of
from js_sched.ordered import OrderedMap
from js_state import StoreTime
from js_types import HostId, JobId, Resources

comptime GIB: UInt64 = 1 << 30


def _share(cpu: UInt64) -> Booked:
    """A share of `cpu` millicores and 1 GiB."""
    return Booked.shape(cpu, GIB, 0, 0, 0)


def _offer(cpu: UInt64) -> OpenHost:
    """The offer of a host that books up to `cpu` millicores and 16 GiB."""
    var offered = OpenHost()
    offered.capacity = Optional[Capacity](
        Capacity(cpu_millis=cpu, memory_bytes=16 * GIB, disk_bytes=0, accelerators=0, open_files=None)
    )
    return offered^


def _one_core() raises -> Needs:
    return Needs.shape(Resources.new(1000, GIB, 0, Optional[String]()))


def _open(names: List[String], cpu: UInt64) raises -> OrderedMap[HostId, OpenHost]:
    var open = OrderedMap[HostId, OpenHost]()
    for i in range(len(names)):
        open.insert(host(names[i]), _offer(cpu))
    return open^


def _submit(tables: Tables, id: String, needs: Needs) raises -> JobRecord:
    return tables.submit_with(id, spec_of(needs, 600))


# Asserts which hosts have room on their booked CPU for a job: a share fits a host
# whose bookings leave exactly its CPU and not one whose capacity is a millicore
# less; a host booked whole has none for a share; a whole-host job has room only
# on a host that books nothing; and a host with no capacity is never counted.
# Catches an off-by-one at the capacity, a whole-host booking read as free CPU,
# and a whole-host job told room on a busy host.
def test_room_on_the_booked_cpu_is_judged_per_host_at_the_capacity_and_for_the_whole_host() raises:
    var tables = Tables()
    tables.set_ms(5_000)
    var live = List[AllocationRecord]()
    for n in range(7):
        live.append(tables.hold("held-" + String(n), host("a"), _share(1000)))
    var one_core = _one_core()
    var a_alone = List[String]()
    a_alone.append("a")
    var a_and_b = List[String]()
    a_and_b.append("a")
    a_and_b.append("b")
    assert_true(Room.of(_open(a_alone, 8000), live).cpu_free_for(one_core))
    assert_false(Room.of(_open(a_alone, 7999), live).cpu_free_for(one_core))
    var plain = OrderedMap[HostId, OpenHost]()
    plain.insert(host("a"), OpenHost())
    assert_false(Room.of(plain, List[AllocationRecord]()).cpu_free_for(one_core))
    assert_false(Room.of(_open(a_alone, 8000), live).cpu_free_for(Needs.whole_host()))
    assert_true(Room.of(_open(a_and_b, 8000), live).cpu_free_for(Needs.whole_host()))
    var whole = List[AllocationRecord]()
    whole.append(tables.hold("whole", host("b"), Booked.whole_host()))
    var b_alone = List[String]()
    b_alone.append("b")
    assert_false(Room.of(_open(b_alone, 8000), whole).cpu_free_for(one_core))


# Asserts the oldest job of the queue is the one submitted first, whatever its
# place in the list, with the wait since its submit by the store's clock it is
# asked at, and that an empty queue or no reading of the clock has none. Catches
# the oldest taken from the head of the list, a wait counted from the wrong
# submit and a wait told without a clock.
def test_the_oldest_job_is_the_one_submitted_first_and_waits_by_the_stores_clock() raises:
    var tables = Tables()
    tables.set_ms(5_000)
    var old = _submit(tables, "job-old", _one_core())
    tables.set_ms(605_000)
    var young = _submit(tables, "job-young", _one_core())
    var queued = List[JobRecord]()
    queued.append(young.copy())
    queued.append(old.copy())
    var now = Optional[StoreTime](old.submitted_at.saturating_add(700_000_000_000))
    var oldest = oldest_of(queued, now)
    assert_true(Bool(oldest))
    assert_equal(oldest.value().job().as_str(), "job-old")
    assert_equal(oldest.value().waited_ns(), UInt64(700_000_000_000))
    assert_false(Bool(oldest_of(List[JobRecord](), now)))
    assert_false(Bool(oldest_of(queued, Optional[StoreTime]())))
    var first = List[JobRecord]()
    first.append(old.copy())
    first.append(young.copy())
    assert_equal(oldest_of(first, now).value().job().as_str(), "job-old")


# Asserts the pass reads the store's clock once with the queue's oldest job: the
# reading is the store's time and the oldest job is the one submitted first, and
# a queue with none has a clock and no job. Catches a read that leaves the clock
# out and a read of the queue's head.
def test_a_read_has_the_stores_clock_and_the_oldest_job_by_it() raises:
    var tables = Tables()
    tables.set_ms(5_000)
    var old = _submit(tables, "job-old", _one_core())
    tables.set_ms(60_000)
    var young = _submit(tables, "job-young", _one_core())
    var queued = List[JobRecord]()
    queued.append(young^)
    queued.append(old.copy())
    var found = read(tables.jobs, queued)
    assert_true(Bool(found.now))
    assert_true(found.now.value() >= old.submitted_at)
    assert_equal(found.oldest.value().job().as_str(), "job-old")
    assert_equal(found.oldest.value().waited_ns(), found.now.value().since(old.submitted_at))
    var empty = read(tables.jobs, List[JobRecord]())
    assert_true(Bool(empty.now))
    assert_false(Bool(empty.oldest))


# Asserts what the pass tells of the oldest job: without what the walk found of the
# curve hosts the booked CPU of every host decides; with it, room on a curve host
# is the job's curve fitting its sum and the booked CPU of the hosts it judged says
# nothing, while a host it did not judge decides by its booked CPU. Catches room on
# a curve host read by its booked CPU, a fit that is dropped and a host left out
# that is counted.
def test_the_oldest_job_is_told_with_room_by_the_curve_where_the_walk_judged_a_host_and_by_the_booked_cpu_elsewhere() raises:
    var tables = Tables()
    tables.set_ms(5_000)
    _ = _submit(tables, "job-old", _one_core())
    var queued = List[JobRecord]()
    queued.append(tables.jobs.get_job(JobId.parse("job-old")).value().copy())
    var now = Optional[StoreTime](queued[0].submitted_at.saturating_add(120_000_000_000))
    var oldest = oldest_of(queued, now).value().copy()
    var a_and_b = List[String]()
    a_and_b.append("a")
    a_and_b.append("b")
    var live = List[AllocationRecord]()
    for n in range(8):
        live.append(tables.hold("held-" + String(n), host("a"), _share(1000)))
    var offers = _open(a_and_b, 8000)
    # Host `a` is full by its bookings, `b` is free.
    var plain = oldest.told(offers, live, Optional[OldestRoom]())
    assert_true(plain == OldestQueued(120_000_000_000, True))
    # The walk judged `b` and the curve does not fit it; `a` is full: no room.
    var judged_b = List[HostId]()
    judged_b.append(host("b"))
    var none_fits = oldest.told(offers, live, Optional[OldestRoom](OldestRoom(False, judged_b.copy())))
    assert_true(none_fits == OldestQueued(120_000_000_000, False))
    # The curve fits a host the walk judged: room, whatever the bookings.
    var fits = oldest.told(offers, live, Optional[OldestRoom](OldestRoom(True, judged_b.copy())))
    assert_true(fits == OldestQueued(120_000_000_000, True))
    # The walk judged `a` alone and the curve fits none: `b` is not judged, and its
    # booked CPU has room.
    var judged_a = List[HostId]()
    judged_a.append(host("a"))
    var beside = oldest.told(offers, live, Optional[OldestRoom](OldestRoom(False, judged_a^)))
    assert_true(beside == OldestQueued(120_000_000_000, True))
    assert_true(beside != none_fits)


# Asserts a watch starts with no job and no room and holds what it was given, and
# that two findings are equal by their fit and their hosts. Catches a watch that
# starts watching and a finding whose equality leaves the hosts out.
def test_a_watch_starts_with_nothing_and_a_finding_is_equal_by_its_fit_and_hosts() raises:
    var empty = OldestWatch()
    assert_false(Bool(empty.job))
    assert_false(Bool(empty.room))
    var hosts = List[HostId]()
    hosts.append(host("a"))
    var watch = OldestWatch(Optional[JobId](JobId.parse("job-a")), Optional[OldestRoom](OldestRoom(True, hosts.copy())))
    assert_equal(watch.job.value().as_str(), "job-a")
    assert_true(watch.room.value() == OldestRoom(True, hosts.copy()))
    assert_true(watch.room.value() != OldestRoom(False, hosts.copy()))
    assert_true(watch.room.value() != OldestRoom(True, List[HostId]()))
    var other = List[HostId]()
    other.append(host("b"))
    assert_true(watch.room.value() != OldestRoom(True, other^))


def main() raises:
    test_room_on_the_booked_cpu_is_judged_per_host_at_the_capacity_and_for_the_whole_host()
    test_the_oldest_job_is_the_one_submitted_first_and_waits_by_the_stores_clock()
    test_a_read_has_the_stores_clock_and_the_oldest_job_by_it()
    test_the_oldest_job_is_told_with_room_by_the_curve_where_the_walk_judged_a_host_and_by_the_booked_cpu_elsewhere()
    test_a_watch_starts_with_nothing_and_a_finding_is_equal_by_its_fit_and_hosts()
    print("test_oldest: PASS")
