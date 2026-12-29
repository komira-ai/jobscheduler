# Ported from crates/js-sched-placer/src/room_tests.rs.
#
# Not ported, because each needs a pass of the placer (`Engine`, `SchedPlacer`) to choose a host
# and the Mojo `js_sched` has no `Scheduler`: a_host_whose_bookings_sum_to_its_cores_takes_no_job_by_its_low_load,
# a_job_goes_to_the_host_that_reports_load_admission_when_the_other_is_full_by_bookings,
# a_host_whose_bookings_fill_its_memory_gets_no_job_that_books_memory and
# jobs_that_name_no_disk_book_the_quota_default_and_stop_at_the_disk.
# The Rust `Rig` is reduced to what the five tests use of it: job tables (`Tables`) with the clock
# at 5 s, and `hold`.

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked, Capacity, EndReason, JobId
from js_placer import OpenHost, Room, booked_on, on_host
from js_placer.testing import Tables, host
from js_sched import Refusal, RefusalKind
from js_sched.ordered import OrderedMap
from js_types import HostId

comptime GIB: UInt64 = 1 << 30


# A booking of `cpu` millicores and `memory` bytes with the disk `disk`.
def _shape(cpu: UInt64, memory: UInt64, disk: UInt64) -> Booked:
    return Booked.shape(cpu, memory, disk, 0, 0)


# A capacity of `cpu` millicores, `memory` bytes and `disk` bytes.
def _capacity(cpu: UInt64, memory: UInt64, disk: UInt64) -> Capacity:
    return Capacity(
        cpu_millis=cpu,
        memory_bytes=memory,
        disk_bytes=disk,
        accelerators=0,
        open_files=None,
    )


# The offer of a host that books up to `capacity`, reporting load admission or not.
def _offer(var capacity: Capacity, load_admission: Bool) -> OpenHost:
    var offered = OpenHost()
    offered.load_admission = load_admission
    offered.capacity = Optional[Capacity](capacity^)
    return offered^


# Job tables on a clock at 5 s: what `Rig::new()` gave the tests that use its `hold`.
def _rig() raises -> Tables:
    var tables = Tables()
    tables.set_ms(5_000)
    return tables^


def _refusal(kind: RefusalKind, counted: UInt64, new: UInt64, limit: UInt64) -> Refusal:
    return Refusal.of(kind, counted, new, limit)


def _is_refusal(got: Optional[Refusal], want: Refusal) -> Bool:
    return Bool(got) and got.value() == want


def _one(held: AllocationRecord) -> List[AllocationRecord]:
    var live = List[AllocationRecord]()
    live.append(held.copy())
    return live^


# Asserts that a share that names no disk books the host's quota default, and nothing else
# changes: a share that names its disk, a host with no quota default and a whole host book
# as they are. Catches a booking that leaves the agent's default disk out.
def test_a_share_that_names_no_disk_books_the_hosts_quota_default() raises:
    assert_true(on_host(_shape(1, 2, 0), Optional[UInt64](3 * GIB), None) == _shape(1, 2, 3 * GIB))
    assert_true(on_host(_shape(1, 2, 5), Optional[UInt64](3 * GIB), None) == _shape(1, 2, 5))
    assert_true(on_host(_shape(1, 2, 0), None, None) == _shape(1, 2, 0))
    assert_true(on_host(Booked.whole_host(), Optional[UInt64](3 * GIB), None) == Booked.whole_host())
    var quota = OpenHost()
    quota.quota_disk_bytes = Optional[UInt64](GIB)
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), quota^)
    assert_true(booked_on(open, host("a"), _shape(1, 2, 0)) == _shape(1, 2, GIB))
    assert_true(booked_on(open, host("b"), _shape(1, 2, 0)) == _shape(1, 2, 0))


# Asserts the ledger: a host has room for a placement until the live allocations and the
# placements added fill it, on CPU and on disk (a placement that names none books the quota
# default); a freed allocation does not count, and one on a host the pass does not offer
# changes nothing. Catches a ledger that forgets a placement or keeps a freed allocation.
def test_the_ledger_sums_live_allocations_and_each_placement_added() raises:
    var tables = _rig()
    var one = tables.hold("one", host("a"), _shape(2000, 2 * GIB, 0))
    var two = tables.hold("two", host("a"), _shape(5000, 2 * GIB, 0))
    _ = tables.hold("gone", host("a"), _shape(4000, 2 * GIB, 0))
    var freed = tables.jobs.free(JobId.parse("gone"), EndReason.Exited)
    var elsewhere = tables.hold("elsewhere", host("b"), _shape(8000, 16 * GIB, 0))
    var live = List[AllocationRecord]()
    live.append(one^)
    live.append(two^)
    live.append(freed^)
    live.append(elsewhere^)
    var offered = _offer(_capacity(8000, 16 * GIB, 3 * GIB), False)
    offered.quota_disk_bytes = Optional[UInt64](GIB)
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offered^)
    var room = Room.of(open, live)
    assert_true(room.fits(host("a"), _shape(1000, GIB, 0)))
    assert_false(room.fits(host("a"), _shape(1001, GIB, 0)), "7000 booked")
    room.add(host("a"), _shape(1000, GIB, 0))
    assert_false(room.fits(host("a"), _shape(1, 0, 0)), "8000 booked")

    var by_disk = Room.of(open, List[AllocationRecord]())
    for _ in range(3):
        assert_true(by_disk.fits(host("a"), _shape(1, 1, 0)))
        by_disk.add(host("a"), _shape(1, 1, 0))
    assert_false(by_disk.fits(host("a"), _shape(1, 1, 0)), "3 GiB booked")


# Asserts that a host with no capacity always has room, one unknown to the ledger too, and
# that a whole-host booking fits only a host with nothing live on it and shuts it to shares.
# Catches a whole-host job put beside live jobs, or shares placed on a host a whole job holds.
def test_a_host_with_no_capacity_always_fits_and_a_whole_host_fits_an_empty_host_only() raises:
    var tables = _rig()
    var held = tables.hold("held", host("a"), Booked.whole_host())
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), _offer(_capacity(8000, 16 * GIB, 0), False))
    open.insert(host("b"), OpenHost())
    var room = Room.of(open, _one(held))
    assert_false(room.fits(host("a"), _shape(1, 1, 0)), "a whole host is booked")
    assert_false(room.fits(host("a"), Booked.whole_host()))
    assert_true(room.fits(host("b"), _shape(UInt64.MAX, UInt64.MAX, 0)))
    assert_true(room.fits(host("c"), _shape(UInt64.MAX, UInt64.MAX, 0)))
    var empty = Room.of(open, List[AllocationRecord]())
    assert_true(empty.fits(host("a"), Booked.whole_host()))
    empty.add(host("a"), Booked.whole_host())
    assert_false(empty.fits(host("a"), _shape(1, 1, 0)))
    empty.add(host("c"), _shape(1, 1, 0))


# Asserts what the ledger says of a host that has no room by memory: with 6 of 8 GiB booked, a
# share of 3 GiB is refused for booked memory with the figures 6 GiB counted, 3 GiB new and
# 8 GiB allowed, and a share of exactly the 2 GiB left is not; a share refused for CPU alone, a
# whole host, a host with no capacity and one the ledger does not know have no memory refusal,
# and a share whose memory would overflow the sum is refused for memory. Catches a
# host full by memory refused with nothing said, and a host refused for CPU said to be full of
# memory.
def test_a_host_out_of_memory_by_its_bookings_has_a_booked_memory_refusal_and_no_other_does() raises:
    var tables = _rig()
    var held = tables.hold("held", host("a"), _shape(7000, 6 * GIB, 0))
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), _offer(_capacity(8000, 8 * GIB, 0), False))
    open.insert(host("b"), OpenHost())
    var room = Room.of(open, _one(held))
    assert_true(
        _is_refusal(
            room.memory_refusal(host("a"), _shape(1, 3 * GIB, 0)),
            _refusal(RefusalKind.BookedMemory, 6 * GIB, 3 * GIB, 8 * GIB),
        )
    )
    assert_false(Bool(room.memory_refusal(host("a"), _shape(1, 2 * GIB, 0))))
    assert_false(room.fits(host("a"), _shape(2000, GIB, 0)), "full of CPU")
    assert_false(Bool(room.memory_refusal(host("a"), _shape(2000, GIB, 0))))
    assert_false(Bool(room.memory_refusal(host("a"), Booked.whole_host())))
    assert_false(Bool(room.memory_refusal(host("b"), _shape(1, UInt64.MAX, 0))))
    assert_false(Bool(room.memory_refusal(host("c"), _shape(1, UInt64.MAX, 0))))
    assert_true(
        _is_refusal(
            room.memory_refusal(host("a"), _shape(1, UInt64.MAX, 0)),
            _refusal(RefusalKind.BookedMemory, 6 * GIB, UInt64.MAX, 8 * GIB),
        )
    )


# Asserts that a host offered with a start limit takes that many placements and then no more,
# whatever room it has, on each way a walk asks (with and without its CPU, and without its
# memory, as the memory shadow asks), while a host
# offered with none takes as many as its room holds; a host with a limit and no capacity is
# held to its limit too. Catches a held-back host offered for one probe job that a pass fills
# with every job that fits.
def test_a_host_offered_with_a_start_limit_takes_that_many_jobs() raises:
    var roomy = _capacity(64_000, 64 * GIB, 64 * GIB)
    var limited = _offer(roomy.copy(), False)
    limited.start_limit = Optional[UInt32](1)
    var bare = OpenHost()
    bare.start_limit = Optional[UInt32](1)
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), limited^)
    open.insert(host("b"), _offer(roomy^, False))
    open.insert(host("c"), bare^)
    var room = Room.of(open, List[AllocationRecord]())
    var job = _shape(1000, GIB, GIB)
    var names = List[String]()
    names.append("a")
    names.append("b")
    names.append("c")
    for name in names:
        assert_true(room.fits(host(name), job), name + " before a placement")
        assert_true(room.fits_without_cpu(host(name), job), name)
        assert_true(room.fits_without_memory(host(name), job), name)
        room.add(host(name), job)
    assert_false(room.fits(host("a"), job))
    assert_false(room.fits_without_cpu(host("a"), job))
    assert_false(room.fits_without_memory(host("a"), job))
    assert_false(room.fits(host("c"), job))
    assert_true(room.fits(host("b"), job))
    room.add(host("a"), job)
    assert_false(room.fits(host("a"), job), "a limit spent stays spent")


def main() raises:
    test_a_share_that_names_no_disk_books_the_hosts_quota_default()
    test_the_ledger_sums_live_allocations_and_each_placement_added()
    test_a_host_with_no_capacity_always_fits_and_a_whole_host_fits_an_empty_host_only()
    test_a_host_out_of_memory_by_its_bookings_has_a_booked_memory_refusal_and_no_other_does()
    test_a_host_offered_with_a_start_limit_takes_that_many_jobs()
    print("test_room: PASS")
