# Ported from crates/js-sched-placer/src/room_judged_tests.rs (all 7 tests).

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked, Capacity
from js_placer import OpenHost, Room
from js_placer.testing import host
from js_sched import Refusal, RefusalKind
from js_sched.ordered import OrderedMap
from js_types import HostId

comptime GIB: UInt64 = 1 << 30


# A booking of 1000 m and `memory` bytes that names no disk.
def _shape(memory: UInt64) -> Booked:
    return _shape_of(1_000, memory)


# A booking of `cpu_millis` and `memory` bytes that names no disk.
def _shape_of(cpu_millis: UInt64, memory: UInt64) -> Booked:
    return Booked.shape(cpu_millis, memory, 0, 0, 0)


# What the host `a` can book: 8 cores, 16 GiB of memory and no disk.
def _capacity() -> Capacity:
    return Capacity(
        cpu_millis=8_000,
        memory_bytes=16 * GIB,
        disk_bytes=0,
        accelerators=0,
        open_files=None,
    )


# A room of host `a`, which has a capacity, and host `b`, which has none, with 1 core and 4 GiB
# booked on `a` and its memory judged when `judged` is set.
def _room_of(judged: Bool) raises -> Room:
    var with_capacity = OpenHost()
    with_capacity.capacity = Optional[Capacity](_capacity())
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), with_capacity^)
    open.insert(host("b"), OpenHost())
    var room = Room.of(open, List[AllocationRecord]())
    room.add(host("a"), _shape(4 * GIB))
    if judged:
        room.judge_memory(host("a"))
    return room^


# The refusal of `kind` with these figures.
def _refusal(kind: RefusalKind, counted: UInt64, new: UInt64, limit: UInt64) -> Refusal:
    return Refusal.of(kind, counted, new, limit)


def _is_refusal(got: Optional[Refusal], want: Refusal) -> Bool:
    return Bool(got) and got.value() == want


def _is_capacity(got: Optional[Capacity], want: Capacity) -> Bool:
    return Bool(got) and got.value() == want


# Asserts that judging lifts a host's memory from the room's tests and nothing else: with 4 GiB
# booked an unjudged host takes 12 GiB more and not a byte beyond; judged it takes a thousand
# GiB in `fits` and in `fits_without_cpu`, while its CPU still counts (1 core booked of 8, so
# 7000 m fit and 7001 m do not, and without CPU 7001 m fit). Catches a judged host still held to
# its flat memory and a judged host with its other axes lifted too.
def test_judging_a_hosts_memory_lifts_its_memory_test_and_keeps_the_other_axes() raises:
    var a = host("a")
    var unjudged = _room_of(False)
    assert_true(unjudged.fits(a, _shape(12 * GIB)))
    assert_false(unjudged.fits(a, _shape(12 * GIB + 1)))
    assert_false(unjudged.fits_without_cpu(a, _shape(12 * GIB + 1)))
    var judged = _room_of(True)
    assert_true(judged.fits(a, _shape(1_000 * GIB)))
    assert_true(judged.fits_without_cpu(a, _shape(1_000 * GIB)))
    assert_true(judged.fits(a, _shape_of(7_000, GIB)))
    assert_false(judged.fits(a, _shape_of(7_001, GIB)))
    assert_true(judged.fits_without_cpu(a, _shape_of(7_001, GIB)))


# Asserts the capacity the room reports: the host's own for a host not judged, the same with its
# memory lifted to the largest `u64` for one that is (every other axis its own), `None` for a
# host with no capacity and for one the room does not list; and the memory a host can book stays
# its own schedulable memory whether or not it is judged. Catches a judged host reported with its
# own memory, an axis other than memory changed, and a host with no capacity given one.
def test_the_capacity_of_a_host_is_its_own_unless_its_memory_is_judged() raises:
    var unjudged = _room_of(False)
    assert_true(_is_capacity(unjudged.capacity(host("a")), _capacity()))
    var judged = _room_of(True)
    var expected = _capacity()
    expected.memory_bytes = UInt64.MAX
    assert_true(_is_capacity(judged.capacity(host("a")), expected))
    assert_false(Bool(judged.capacity(host("b"))))
    assert_false(Bool(judged.capacity(host("c"))))
    assert_true(Bool(judged.memory_capacity(host("a"))))
    assert_equal(judged.memory_capacity(host("a")).value(), 16 * GIB)
    assert_true(Bool(unjudged.memory_capacity(host("a"))))
    assert_equal(unjudged.memory_capacity(host("a")).value(), 16 * GIB)


# Asserts the memory refusal of the room: a host not judged with 4 GiB booked refuses a job
# adding 13 GiB as booked memory (4 GiB counted, 13 GiB new, 16 GiB limit) and not one adding 12
# GiB; the same host judged refuses neither, nor a job adding a thousand GiB, because the walk
# refuses a judged host itself. Catches a judged host refused by the room's flat memory and an
# unjudged host that is not.
def test_a_judged_host_is_not_refused_by_the_room_for_memory_and_an_unjudged_one_is() raises:
    var a = host("a")
    var unjudged = _room_of(False)
    var booked = _refusal(RefusalKind.BookedMemory, 4 * GIB, 13 * GIB, 16 * GIB)
    assert_true(_is_refusal(unjudged.memory_refusal(a, _shape(13 * GIB)), booked))
    assert_false(Bool(unjudged.memory_refusal(a, _shape(12 * GIB))))
    var judged = _room_of(True)
    assert_false(Bool(judged.memory_refusal(a, _shape(13 * GIB))))
    assert_false(Bool(judged.memory_refusal(a, _shape(1_000 * GIB))))


# Asserts that the booked-memory refusal ignores judging: on the judged host with a 2 GiB
# placement added, a job adding 11 GiB is refused as booked memory by the flat bookings (6 GiB:
# the 4 GiB held and the 2 GiB placement, 16 GiB limit), and one adding 10 GiB is not, while
# `memory_refusal` of the same job is `None`. Catches a booked-memory refusal that is lifted with
# the host's memory.
def test_the_booked_memory_refusal_reads_the_flat_bookings_whether_or_not_the_host_is_judged() raises:
    var a = host("a")
    var room = _room_of(True)
    room.add(a, _shape(2 * GIB))
    var booked = _refusal(RefusalKind.BookedMemory, 6 * GIB, 11 * GIB, 16 * GIB)
    assert_true(_is_refusal(room.booked_memory_refusal(a, _shape(11 * GIB)), booked))
    assert_false(Bool(room.booked_memory_refusal(a, _shape(10 * GIB))))
    assert_false(Bool(room.memory_refusal(a, _shape(11 * GIB))))


# Asserts that a judged host stays lifted as placements are added: after 100 GiB of flat
# bookings (far above its 16 GiB) a job of a thousand GiB still fits and has no memory refusal,
# the capacity still reports the largest `u64`, and the booked-memory refusal counts the 104 GiB
# held. Catches a lift that a placement undoes and a sum that wraps.
def test_a_judged_host_stays_lifted_however_much_is_booked_on_it() raises:
    var a = host("a")
    var room = _room_of(True)
    room.add(a, _shape(100 * GIB))
    assert_true(room.fits(a, _shape(1_000 * GIB)))
    assert_false(Bool(room.memory_refusal(a, _shape(1_000 * GIB))))
    assert_equal(room.capacity(a).value().memory_bytes, UInt64.MAX)
    var expected = _refusal(RefusalKind.BookedMemory, 104 * GIB, 1, 16 * GIB)
    assert_true(_is_refusal(room.booked_memory_refusal(a, _shape(1)), expected))


# Asserts that judging a host the room has no line of does nothing: host `b` has no capacity and
# `c` is not listed, so neither is held to anything (a job of any size fits and is not refused)
# and the judged host `a` is as it was. Catches a line made for a host with no capacity.
def test_judging_a_host_with_no_line_changes_nothing() raises:
    var room = _room_of(True)
    var before = room.capacity(host("a"))
    room.judge_memory(host("b"))
    room.judge_memory(host("c"))
    assert_true(Bool(before))
    assert_true(_is_capacity(room.capacity(host("a")), before.value()))
    var nones = List[HostId]()
    nones.append(host("b"))
    nones.append(host("c"))
    for none in nones:
        assert_false(Bool(room.capacity(none)))
        assert_true(room.fits(none, _shape(1_000 * GIB)))
        assert_false(Bool(room.memory_refusal(none, _shape(1_000 * GIB))))


# Asserts that a whole-host booking has no memory refusal, on a judged host and on one not judged:
# it books no memory, so neither the memory nor the booked-memory refusal applies. Catches a whole
# host refused as memory.
def test_a_whole_host_booking_has_no_memory_refusal_on_a_judged_host() raises:
    var a = host("a")
    var states = List[Bool]()
    states.append(False)
    states.append(True)
    for judged in states:
        var room = _room_of(judged)
        assert_false(Bool(room.memory_refusal(a, Booked.whole_host())))
        assert_false(Bool(room.booked_memory_refusal(a, Booked.whole_host())))


def main() raises:
    test_judging_a_hosts_memory_lifts_its_memory_test_and_keeps_the_other_axes()
    test_the_capacity_of_a_host_is_its_own_unless_its_memory_is_judged()
    test_a_judged_host_is_not_refused_by_the_room_for_memory_and_an_unjudged_one_is()
    test_the_booked_memory_refusal_reads_the_flat_bookings_whether_or_not_the_host_is_judged()
    test_a_judged_host_stays_lifted_however_much_is_booked_on_it()
    test_judging_a_host_with_no_line_changes_nothing()
    test_a_whole_host_booking_has_no_memory_refusal_on_a_judged_host()
    print("test_room_judged: PASS")
