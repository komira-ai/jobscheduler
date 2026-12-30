# =============================================================================
# test_room_queries.mojo: whether a host of the ledger has CPU free for a job, whether a
# host's open-file table takes one job, and the position and provider of a provider rank.
#
# Covers `Room.cpu_free_for`, `Room.cpu_free_among`, `OpenHost.takes_open_files`,
# `ProviderRank.position` and `ProviderRank.provider` of js_placer/room.mojo.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_caps import HostOpenFiles
from js_jobs import AllocationRecord, Booked, Capacity, Needs
from js_placer import OpenHost, ProviderRank, Room
from js_placer.testing import host
from js_sched.ordered import OrderedMap, set_insert
from js_types import HostId, ProviderId, Resources

# The open-file budget of the host, the most one job may hold there and what a job that asks
# for none is charged.
comptime BUDGET: UInt64 = 245_760
comptime PER_JOB: UInt64 = 65_536
comptime DEFAULT: UInt64 = 2_457


# The offer of a host that can book 8 cores.
def _offer() -> OpenHost:
    var offered = OpenHost()
    offered.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=8_000,
            memory_bytes=UInt64(16) << 30,
            disk_bytes=0,
            accelerators=0,
            open_files=None,
        )
    )
    return offered^


# A room of the hosts `names`, each able to book 8 cores and booking nothing.
def _room(names: List[String]) raises -> Room:
    var open = OrderedMap[HostId, OpenHost]()
    for name in names:
        open.insert(host(name), _offer())
    return Room.of(open, List[AllocationRecord]())


# The need of a share of `cpu` millicores.
def _share(cpu: UInt64) raises -> Needs:
    return Needs.shape(Resources.new(cpu, 0, 0, None))


# A booking of `cpu` millicores that names nothing else.
def _booked(cpu: UInt64) -> Booked:
    return Booked.shape(cpu, 0, 0, 0, 0)


# The sorted set of the hosts `names`.
def _set(names: List[String]) raises -> List[HostId]:
    var out = List[HostId]()
    for name in names:
        _ = set_insert(out, host(name))
    return out^


# Asserts that a share has room when the host's booked CPU plus the ask is at most its CPU
# capacity and not when it is one millicore more, that a ledger of no host has room for
# nothing, and that a host with no capacity is not counted. Catches a comparison that is off
# by one at the capacity, and a host with no capacity taken for one with room.
def test_a_share_has_cpu_free_up_to_the_capacity_of_a_host() raises:
    var room = _room(["a"])
    assert_true(room.cpu_free_for(_share(8_000)))
    assert_false(room.cpu_free_for(_share(8_001)))
    room.add(host("a"), _booked(3_000))
    assert_true(room.cpu_free_for(_share(5_000)))
    assert_false(room.cpu_free_for(_share(5_001)))
    assert_true(room.cpu_free_for(_share(0)))
    assert_false(Room().cpu_free_for(_share(0)))
    assert_false(Room().cpu_free_for(Needs.whole_host()))
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("b"), OpenHost())
    var none = Room.of(open, List[AllocationRecord]())
    assert_false(none.cpu_free_for(_share(0)))
    assert_false(none.cpu_free_for(Needs.whole_host()))


# Asserts that a host an allocation books whole has no CPU free for a share, even for one that
# asks for none, and that the CPU is judged on the host that is not full. Catches a whole-host
# booking read as its CPU sum alone (zero).
def test_a_host_booked_whole_has_no_cpu_free_for_a_share() raises:
    var room = _room(["a", "b"])
    room.add(host("a"), Booked.whole_host())
    assert_true(room.cpu_free_for(_share(8_000)))
    assert_false(room.cpu_free_among(_share(0), _set(["b"])))
    assert_false(room.cpu_free_among(_share(8_000), _set(["b"])))
    room.add(host("b"), Booked.whole_host())
    assert_false(room.cpu_free_for(_share(0)))
    assert_false(room.cpu_free_for(Needs.whole_host()))


# Asserts that the whole host has room only on a host that books nothing, a share that books
# no CPU counting as a booking. Catches a whole host placed on a host with a job already on it.
def test_the_whole_host_has_cpu_free_only_on_a_host_that_books_nothing() raises:
    var room = _room(["a", "b"])
    assert_true(room.cpu_free_for(Needs.whole_host()))
    room.add(host("a"), _booked(0))
    assert_true(room.cpu_free_for(Needs.whole_host()))
    assert_true(room.cpu_free_among(Needs.whole_host(), _set(["a"])))
    room.add(host("b"), _booked(1))
    assert_false(room.cpu_free_for(Needs.whole_host()))
    assert_true(room.cpu_free_for(_share(7_999)))


# Asserts that a share asking for the most a count holds has no room on a host that books
# anything, and that the sum is not allowed to wrap. Catches a CPU sum that overflows into a
# small number.
def test_a_share_that_would_overflow_the_booked_cpu_has_none_free() raises:
    var room = _room(["a"])
    room.add(host("a"), _booked(1_000))
    assert_false(room.cpu_free_for(_share(UInt64.MAX)))
    assert_false(room.cpu_free_for(_share(UInt64.MAX - 999)))
    assert_true(room.cpu_free_for(_share(7_000)))


# Asserts that the hosts left out are not looked at: with the only host that has room left
# out there is none free, with another left out there is, and the empty set and a set of hosts
# the ledger does not know leave the ledger as it is. Catches a left-out host counted, and one
# left out that stops the others being read.
def test_the_hosts_left_out_are_not_counted_for_cpu() raises:
    var room = _room(["a", "b", "c"])
    room.add(host("a"), _booked(8_000))
    room.add(host("c"), _booked(8_000))
    assert_true(room.cpu_free_among(_share(1), List[HostId]()))
    assert_false(room.cpu_free_among(_share(1), _set(["b"])))
    assert_true(room.cpu_free_among(_share(1), _set(["a"])))
    assert_true(room.cpu_free_among(_share(1), _set(["a", "c"])))
    assert_true(room.cpu_free_among(_share(1), _set(["x", "y"])))
    assert_false(room.cpu_free_among(_share(1), _set(["a", "b", "c"])))
    assert_equal(room.cpu_free_among(_share(1), List[HostId]()), room.cpu_free_for(_share(1)))


# Asserts that a host with no open-file table takes every job and that a host with one takes
# a share charged at most the most one job may hold, by its ask (else the default), and takes
# the whole host. Catches a share refused for a table the host does not report, an ask of
# exactly the per-job most refused, and one above it taken.
def test_a_host_takes_a_share_by_its_charge_against_the_per_job_most() raises:
    var table = HostOpenFiles.new(BUDGET, PER_JOB, DEFAULT).value().copy()
    var mac = OpenHost()
    mac.open_files = Optional[HostOpenFiles](table^)
    assert_true(mac.takes_open_files(Booked.shape(100, 0, 0, 0, PER_JOB)))
    assert_false(mac.takes_open_files(Booked.shape(100, 0, 0, 0, PER_JOB + 1)))
    assert_true(mac.takes_open_files(Booked.shape(100, 0, 0, 0, 0)))
    assert_true(mac.takes_open_files(Booked.shape(100, 0, 0, 0, 1)))
    assert_false(mac.takes_open_files(Booked.shape(100, 0, 0, 0, UInt64.MAX)))
    assert_true(mac.takes_open_files(Booked.whole_host()))
    var plain = OpenHost()
    assert_true(plain.takes_open_files(Booked.shape(100, 0, 0, 0, UInt64.MAX)))
    assert_true(plain.takes_open_files(Booked.whole_host()))


# Asserts that a table whose default charge equals its per-job most takes a share that asks for
# none and one that asks for exactly that, and refuses one that asks for a file more. Catches the
# charge of a share that asks for none taken as zero or as the budget.
def test_a_share_that_asks_for_none_is_charged_the_default_against_the_per_job_most() raises:
    var table = HostOpenFiles.new(BUDGET, 1_000, 1_000).value().copy()
    var mac = OpenHost()
    mac.open_files = Optional[HostOpenFiles](table^)
    assert_true(mac.takes_open_files(Booked.shape(100, 0, 0, 0, 0)))
    assert_true(mac.takes_open_files(Booked.shape(100, 0, 0, 0, 1_000)))
    assert_false(mac.takes_open_files(Booked.shape(100, 0, 0, 0, 1_001)))


# Asserts that a rank reads back the position and the provider it was built with, and that two
# ranks of the same position are told apart by their provider. Catches the two fields swapped
# or one read for the other.
def test_a_provider_rank_reads_back_its_position_and_provider() raises:
    var rank = ProviderRank.new(ProviderId.new("aws"), 3)
    assert_equal(rank.position(), UInt32(3))
    assert_equal(rank.provider().as_str(), "aws")
    var first = ProviderRank(ProviderId.new("gcp"), 0)
    assert_equal(first.position(), UInt32(0))
    assert_equal(first.provider().as_str(), "gcp")
    var last = ProviderRank.new(ProviderId.new("aws"), UInt32.MAX)
    assert_equal(last.position(), UInt32.MAX)
    assert_true(first < rank)
    assert_true(rank < last)
    assert_true(rank == ProviderRank.new(rank.provider(), rank.position()))
    var same = ProviderRank.new(ProviderId.new("zzz"), 3)
    assert_equal(same.position(), rank.position())
    assert_true(rank < same)
    assert_false(rank == same)


def main() raises:
    test_a_share_has_cpu_free_up_to_the_capacity_of_a_host()
    test_a_host_booked_whole_has_no_cpu_free_for_a_share()
    test_the_whole_host_has_cpu_free_only_on_a_host_that_books_nothing()
    test_a_share_that_would_overflow_the_booked_cpu_has_none_free()
    test_the_hosts_left_out_are_not_counted_for_cpu()
    test_a_host_takes_a_share_by_its_charge_against_the_per_job_most()
    test_a_share_that_asks_for_none_is_charged_the_default_against_the_per_job_most()
    test_a_provider_rank_reads_back_its_position_and_provider()
    print("test_room_queries: PASS")
