# =============================================================================
# test_room_more.mojo: the memory and open-file refusals of the ledger for hosts it
# does not know, hosts with no open-file budget and hosts full by memory.
#
# Covers `memory_capacity`, `booked_memory_refusal`, `open_files_refusal` and
# `full_refusal` of js_placer/room.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked, Capacity
from js_placer import OpenHost, Room
from js_placer.testing import host
from js_sched import Refusal, RefusalKind
from js_sched.ordered import OrderedMap
from js_types import HostId

comptime GIB: UInt64 = 1 << 30


# A booking of 1000 m and `memory` bytes that names no disk and no open files.
def _shape(memory: UInt64) -> Booked:
    return Booked.shape(1_000, memory, 0, 0, 0)


# A room of host `a`, which can book 8 cores and 16 GiB and holds `held` bytes of memory
# booked, and host `b`, which has no capacity.
def _room(held: UInt64) raises -> Room:
    var offered = OpenHost()
    offered.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=8_000,
            memory_bytes=16 * GIB,
            disk_bytes=0,
            accelerators=0,
            open_files=None,
        )
    )
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offered^)
    open.insert(host("b"), OpenHost())
    var room = Room.of(open, List[AllocationRecord]())
    room.add(host("a"), _shape(held))
    return room^


# Asserts that the memory a host can book is its capacity's, and that a host with no capacity
# and one the ledger does not know have none, and no booked-memory refusal either. Catches a
# capacity read for a host with no line.
def test_a_host_with_no_line_has_no_memory_capacity_and_no_booked_memory_refusal() raises:
    var room = _room(4 * GIB)
    var capacity = room.memory_capacity(host("a"))
    assert_true(Bool(capacity))
    assert_equal(capacity.value(), 16 * GIB)
    assert_false(Bool(room.memory_capacity(host("b"))))
    assert_false(Bool(room.memory_capacity(host("c"))))
    assert_false(Bool(room.booked_memory_refusal(host("b"), _shape(UInt64.MAX))))
    assert_false(Bool(room.booked_memory_refusal(host("c"), _shape(UInt64.MAX))))


# Asserts that a host whose capacity names no open-file budget has no open-file refusal, however
# large the charge. Catches an open-file limit of zero applied to a host that has no budget.
def test_a_host_with_no_open_file_budget_has_no_open_files_refusal() raises:
    var room = _room(0)
    var booked = Booked.shape(1_000, GIB, 0, 0, UInt64.MAX)
    assert_false(Bool(room.open_files_refusal(host("a"), booked)))


# Asserts that a host full by memory has the booked-memory refusal as its full refusal: 12 GiB
# booked, a job of 5 GiB and the 16 GiB the host can book. Catches a full refusal that reports
# nothing for a host the memory test refuses.
def test_a_host_full_by_memory_has_that_refusal_as_its_full_refusal() raises:
    var room = _room(12 * GIB)
    var got = room.full_refusal(host("a"), _shape(5 * GIB))
    assert_true(Bool(got))
    assert_true(got.value() == Refusal.of(RefusalKind.BookedMemory, 12 * GIB, 5 * GIB, 16 * GIB))
    assert_false(Bool(room.full_refusal(host("a"), _shape(4 * GIB))))


def main() raises:
    test_a_host_with_no_line_has_no_memory_capacity_and_no_booked_memory_refusal()
    test_a_host_with_no_open_file_budget_has_no_open_files_refusal()
    test_a_host_full_by_memory_has_that_refusal_as_its_full_refusal()
    print("test_room_more: PASS")
