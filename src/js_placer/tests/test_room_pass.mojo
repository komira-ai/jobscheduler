# Ported from crates/js-sched-placer/src/room_tests.rs: the tests that run a pass of the placer over the job tables.
#
# a_host_whose_bookings_sum_to_its_cores_takes_no_job_by_its_low_load,
# a_job_goes_to_the_host_that_reports_load_admission_when_the_other_is_full_by_bookings,
# a_host_whose_bookings_fill_its_memory_gets_no_job_that_books_memory and
# jobs_that_name_no_disk_book_the_quota_default_and_stop_at_the_disk.
# The rig is `RoomRig` of js_placer/testing_room.mojo.

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, Capacity
from js_placer import OpenHost
from js_placer.placer_passes import job_rounds
from js_placer.testing import host
from js_placer.testing_engine import share
from js_placer.testing_room import RoomRig
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId

comptime GIB: UInt64 = 1 << 30


# A booking of `cpu` millicores and `memory` bytes with the disk `disk`.
def _shape(cpu: UInt64, memory: UInt64, disk: UInt64) -> Booked:
    return Booked.shape(cpu, memory, disk, 0, 0)


# The offer of a host that books up to `cpu`, `memory` and `disk`, reporting load admission or not.
def _offer(cpu: UInt64, memory: UInt64, disk: UInt64, load_admission: Bool) -> OpenHost:
    var offered = OpenHost()
    offered.load_admission = load_admission
    offered.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=cpu,
            memory_bytes=memory,
            disk_bytes=disk,
            accelerators=0,
            open_files=None,
        )
    )
    return offered^


# Asserts that a host whose agent sums bookings, with live allocations booking all its 8000
# millicores although its measured load is low, takes no job while it is the only host: the
# job stays queued and the walk runs no round for it. Catches a walk that chooses the host and
# leaves the store to answer that it is full, on every pass.
def test_a_host_whose_bookings_sum_to_its_cores_takes_no_job_by_its_low_load() raises:
    var rig = RoomRig.new()
    for n in range(8):
        _ = rig.hold("held-" + String(n), "a", _shape(1000, GIB, 0))
    rig.measure("a", 500)
    _ = share(rig.tables, "j")
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), _offer(8000, 16 * GIB, 0, False))
    assert_equal(len(rig.pass_(open)), 0)
    assert_true(rig.queued("j"))
    assert_equal(job_rounds(rig.placer), UInt64(0), "no host was tried")


# Asserts that, of two hosts, the one that reports load admission takes the job (packed by
# its load, within the slack) when the other, the one the scheduler packs first, offers only 6
# cores and its live allocations book all six: that host has no room by its agent's sum.
# Catches a job sent to the fuller host, refused there by the store, and left queued while
# the other host has room.
def test_a_job_goes_to_the_host_that_reports_load_admission_when_the_other_is_full_by_bookings() raises:
    var rig = RoomRig.new()
    for n in range(6):
        _ = rig.hold("a-" + String(n), "a", _shape(1000, GIB, 0))
    for n in range(2):
        _ = rig.hold("b-" + String(n), "b", _shape(1000, GIB, 0))
    rig.measure("a", 500)
    rig.measure("b", 500)
    _ = share(rig.tables, "j")
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), _offer(6000, 16 * GIB, 0, False))
    open.insert(host("b"), _offer(8800, 16 * GIB, 0, True))
    var placed = rig.pass_(open)
    assert_equal(len(placed), 1)
    assert_equal(placed[0], JobId.parse("j"))
    assert_true(rig.host_of("j").value() == host("b"))


# Asserts that a host whose live allocations book all the memory it offers gets no job that
# books memory, though its CPU is free and its pool shape is larger: the job goes to the other
# host. Catches a walk that sizes the host by its shape and not by what its agent offers.
def test_a_host_whose_bookings_fill_its_memory_gets_no_job_that_books_memory() raises:
    var rig = RoomRig.new()
    _ = rig.hold("big", "a", _shape(1000, 4 * GIB, 0))
    rig.measure("a", 100)
    rig.measure("b", 3000)
    _ = share(rig.tables, "j")
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), _offer(8000, 4 * GIB, 0, False))
    open.insert(host("b"), _offer(8000, 16 * GIB, 0, False))
    assert_equal(len(rig.pass_(open)), 1)
    assert_true(rig.host_of("j").value() == host("b"))


# Asserts that jobs that name no disk book the host's quota default: on a host with 10 GiB of
# disk and a default of 3 GiB the pass places three and not a fourth, and the allocation the
# store records for each books 3 GiB. The engine's host has 16 cores, so the CPU of the
# four jobs of 1000 m leaves the disk the limit. Catches a booking of no disk, which
# lets every job on.
def test_jobs_that_name_no_disk_book_the_quota_default_and_stop_at_the_disk() raises:
    var rig = RoomRig(16_000)
    rig.measure("a", 0)
    for id in ["j1", "j2", "j3", "j4"]:
        _ = share(rig.tables, id)
    var offered = _offer(8000, 16 * GIB, 10 * GIB, False)
    offered.quota_disk_bytes = Optional[UInt64](3 * GIB)
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offered^)
    assert_equal(len(rig.pass_(open)), 3)
    assert_true(rig.queued("j4"))
    var live = rig.tables.jobs.live_allocations()
    assert_equal(len(live), 3)
    for allocation in live:
        assert_true(allocation.booked == _shape(1000, GIB, 3 * GIB))


def main() raises:
    test_a_host_whose_bookings_sum_to_its_cores_takes_no_job_by_its_low_load()
    test_a_job_goes_to_the_host_that_reports_load_admission_when_the_other_is_full_by_bookings()
    test_a_host_whose_bookings_fill_its_memory_gets_no_job_that_books_memory()
    test_jobs_that_name_no_disk_book_the_quota_default_and_stop_at_the_disk()
    print("test_room_pass: PASS")
