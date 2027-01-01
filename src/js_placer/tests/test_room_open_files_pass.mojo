# Ported from crates/js-sched-placer/src/room_open_files_tests.rs: what a pass books of the open-file table of a host that reports one (a Mac): each job is charged its ask, else its host's default, it is placed only when its charge fits what the host's budget has left, it waits with the host's refusal named when it does not, and a job that asks for more than one job may hold there is not capable of the host.
#
# a_job_that_asks_for_more_than_a_share_is_placed_and_charged_its_ask,
# a_job_that_asks_for_twenty_thousand_open_files_is_charged_them,
# asks_past_the_budget_wait_with_the_open_files_named,
# a_job_that_asks_for_more_than_one_job_may_hold_has_no_capable_host and
# the_charges_on_a_host_never_pass_its_budget.
# The rig is `RoomRig` of js_placer/testing_room.mojo. The tests that need no pass are in test_room_open_files.mojo.

from std.testing import assert_equal, assert_false, assert_true

from js_caps import HostOpenFiles
from js_jobs import Booked, Capacity, JobRecord, Needs
from js_placer import OpenHost
from js_placer.engine_walk import walk_jobs
from js_placer.testing import at, host
from js_placer.testing_engine import submit_needs
from js_placer.testing_room import GIB, RoomRig, Told
from js_sched.ordered import OrderedMap
from js_types import HostId, JobId, Resources

# The open-file budget of the host: half a `kern.maxfiles` of 491520.
comptime BUDGET: UInt64 = 245_760
# The most one job may hold there.
comptime PER_JOB: UInt64 = 65_536
# What a job that asks for none is charged: today's share of one of 100 slots.
comptime DEFAULT: UInt64 = 2_457


# The open-file table of the host.
def _table() raises -> HostOpenFiles:
    return HostOpenFiles.new(BUDGET, PER_JOB, DEFAULT).value().copy()


# The offer of a host of 16 cores and 16 GiB that reports `_table()`.
def _mac() raises -> OpenHost:
    var offered = OpenHost()
    offered.capacity = Optional[Capacity](
        Capacity(
            cpu_millis=16_000,
            memory_bytes=16 * GIB,
            disk_bytes=0,
            accelerators=0,
            open_files=Optional[UInt64](_table().budget()),
        )
    )
    offered.open_files = Optional[HostOpenFiles](_table())
    return offered^


# The hosts a pass is offered: `a`, the Mac of `_mac()`.
def _open() raises -> OrderedMap[HostId, OpenHost]:
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), _mac())
    return open^


# A booking of a tenth of a core and 64 MiB charged `open_files`.
def _charged(open_files: UInt64) -> Booked:
    return Booked.shape(100, UInt64(64) << 20, 0, 0, open_files)


# The needs of a tenth of a core and 64 MiB that ask for `open_files` (none for 0).
def _asking(open_files: UInt64) raises -> Needs:
    var resources = Resources.new(100, UInt64(64) << 20, 0, Optional[String]())
    return Needs.shape(resources^.with_open_files(open_files))


def _hold_small(rig: RoomRig) raises:
    for n in range(10):
        _ = rig.hold("small-" + String(n), "a", _charged(DEFAULT))


def _has(told: Told, host_name: String, reason: String) raises -> Bool:
    for said in told.pairs():
        if said.host == host(host_name) and said.reason == reason:
            return True
    return False


# Asserts that on a host whose budget is 245760, with ten small jobs running charged 2457
# each, a job that asks for 16384 open files is placed and its allocation is charged 16384,
# the charge its host's agent limits it to; and that a job that asks for none is charged the
# host's default. Catches a job held to an equal per-slot share whatever it asks, which could
# never run a job that needs more than the share.
def test_a_job_that_asks_for_more_than_a_share_is_placed_and_charged_its_ask() raises:
    var rig = RoomRig(16_000)
    _hold_small(rig)
    rig.measure("a", 0)
    _ = submit_needs(rig.tables, "big", _asking(16_384), 600)
    _ = submit_needs(rig.tables, "plain", _asking(0), 600)
    var told = Told()
    assert_equal(len(rig.pass_told(_open(), told)), 2)
    assert_equal(rig.charge_of("big"), UInt64(16_384))
    assert_equal(rig.charge_of("plain"), DEFAULT)
    assert_equal(rig.charged_on_a(), 11 * DEFAULT + 16_384)


# Asserts that a job that needs 20640 open files at once (10240 files and 10400 held
# connections) and asks for exactly that is placed beside ten small jobs and charged 20640,
# more than eight times the default share and under the per-job ceiling of 65536. Catches an
# ask held to a power of two, to the default, or to any ceiling below the host's own.
def test_a_job_that_asks_for_twenty_thousand_open_files_is_charged_them() raises:
    var rig = RoomRig(16_000)
    _hold_small(rig)
    rig.measure("a", 0)
    _ = submit_needs(rig.tables, "check", _asking(20_640), 600)
    assert_equal(len(rig.pass_told(_open(), Told())), 1)
    assert_equal(rig.charge_of("check"), UInt64(20_640))
    assert_equal(rig.charged_on_a(), 10 * DEFAULT + 20_640)


# Asserts that when the charges running on the host leave 16383 open files of its budget, a
# job that asks for 16384 is not placed: it stays queued and the pass tells the host's
# refusal as `booked-open-files`, and, as a job that waits for memory does, it holds the host,
# so a job queued behind it that would fit waits too; and that on a host with the same 16383
# left a job that asks for exactly that is placed, bringing the charges to the budget and no
# further. Catches a host overbooked by one file, a job that waits for open files with no
# reason given, and a big ask passed over for ever by smaller jobs queued after it.
def test_asks_past_the_budget_wait_with_the_open_files_named() raises:
    var rig = RoomRig(16_000)
    _ = rig.hold("held", "a", _charged(BUDGET - 16_383))
    rig.measure("a", 0)
    _ = submit_needs(rig.tables, "late", _asking(16_384), 600)
    var told = Told()
    assert_equal(len(rig.pass_told(_open(), told)), 0)
    assert_true(rig.queued("late"))
    assert_true(_has(told, "a", "booked-open-files"))
    _ = submit_needs(rig.tables, "behind", _asking(16_383), 600)
    assert_equal(len(rig.pass_told(_open(), Told())), 0)
    assert_true(rig.queued("late"))
    assert_true(rig.queued("behind"))
    assert_equal(rig.charged_on_a(), BUDGET - 16_383)

    var other = RoomRig(16_000)
    _ = other.hold("held", "a", _charged(BUDGET - 16_383))
    other.measure("a", 0)
    _ = submit_needs(other.tables, "exact", _asking(16_383), 600)
    var placed = other.pass_told(_open(), Told())
    assert_equal(len(placed), 1)
    assert_equal(placed[0], JobId.parse("exact"))
    assert_equal(other.charge_of("exact"), UInt64(16_383))
    assert_equal(other.charged_on_a(), BUDGET)


# Asserts that a job that asks for more open files than one job may hold on the only host
# offered is not capable of it (the walk names it waiting with no capable host), and one that
# asks for exactly that much is. Catches a job queued as if a host could free room for it,
# which none ever can.
def test_a_job_that_asks_for_more_than_one_job_may_hold_has_no_capable_host() raises:
    var rig = RoomRig(16_000)
    rig.measure("a", 0)
    var over = submit_needs(rig.tables, "over", _asking(PER_JOB + 1), 600)
    var most = submit_needs(rig.tables, "most", _asking(PER_JOB), 600)
    var `guard` = rig.placer.engine()
    var first = List[JobRecord]()
    first.append(over^)
    var walked = walk_jobs(`guard`.cell[].engine, first, _open(), at(10_000))
    assert_equal(len(walked[0]), 0)
    assert_equal(len(walked[1]), 1)
    assert_equal(walked[1][0].job, JobId.parse("over"))
    assert_false(walked[1][0].capable)
    var second = List[JobRecord]()
    second.append(most^)
    var again = walk_jobs(`guard`.cell[].engine, second, _open(), at(10_000))
    assert_equal(len(again[0]), 1)
    `guard`.release()


# Asserts that over passes of jobs of many asks (none, small, large, the most one job may
# hold), the open files the host's live allocations are charged never pass its budget, and
# that the passes place the jobs in queue order until the first whose charge does not fit what
# the budget has left: the twelve ahead of it are placed, their charges summed exactly, and it
# waits holding the host, so none behind it is placed. Catches a walk that books a pass's
# placements against the charges it read and not against what it placed since, which
# overbooks within one pass, and a walk that stops placing while the next job still fits.
def test_the_charges_on_a_host_never_pass_its_budget() raises:
    var rig = RoomRig(16_000)
    rig.measure("a", 0)
    var asks = List[UInt64]()
    for ask in [0, 16_384, 65_536, 300, 0, 40_000, 65_536, 1_000, 0, 20_000]:
        asks.append(UInt64(ask))
    var jobs = List[UInt64]()
    for n in range(40):
        jobs.append(asks[n % len(asks)])
    for n in range(len(jobs)):
        var id = "j" + ("0" if n < 10 else "") + String(n)
        _ = submit_needs(rig.tables, id, _asking(jobs[n]), 600)
    var placed = 0
    for _ in range(4):
        placed += len(rig.pass_told(_open(), Told()))
        assert_true(rig.charged_on_a() <= BUDGET, String(rig.charged_on_a()))
    var ahead = UInt64(0)
    for n in range(12):
        ahead += DEFAULT if jobs[n] == 0 else jobs[n]
    assert_equal(placed, 12)
    assert_equal(rig.charged_on_a(), ahead)
    var next = DEFAULT if jobs[12] == 0 else jobs[12]
    assert_true(next > BUDGET - ahead)
    for n in range(40):
        var id = "j" + ("0" if n < 10 else "") + String(n)
        assert_equal(rig.queued(id), n >= 12, id)


def main() raises:
    test_a_job_that_asks_for_more_than_a_share_is_placed_and_charged_its_ask()
    test_a_job_that_asks_for_twenty_thousand_open_files_is_charged_them()
    test_asks_past_the_budget_wait_with_the_open_files_named()
    test_a_job_that_asks_for_more_than_one_job_may_hold_has_no_capable_host()
    test_the_charges_on_a_host_never_pass_its_budget()
    print("test_room_open_files_pass: PASS")
