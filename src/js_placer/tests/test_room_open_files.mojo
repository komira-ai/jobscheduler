# Ported from crates/js-sched-placer/src/room_open_files_tests.rs.
#
# Not ported, because each needs a pass of the placer (`pass_told`, `walk_jobs`: `Engine` and
# `SchedPlacer`) and the Mojo `js_sched` has no `Scheduler`:
# a_job_that_asks_for_more_than_a_share_is_placed_and_charged_its_ask,
# a_job_that_asks_for_twenty_thousand_open_files_is_charged_them,
# asks_past_the_budget_wait_with_the_open_files_named,
# a_job_that_asks_for_more_than_one_job_may_hold_has_no_capable_host and
# the_charges_on_a_host_never_pass_its_budget.
# The Rust `Rig::with_cores(16_000)` is reduced to what this test uses of it: job tables (`Tables`)
# on a clock at 5 s, and `hold`.

from std.testing import assert_equal, assert_false, assert_true

from js_caps import HostOpenFiles
from js_jobs import AllocationRecord, Booked, Capacity
from js_placer import OpenHost, Room
from js_placer.testing import Tables, host
from js_sched import Refusal, RefusalKind
from js_sched.ordered import OrderedMap
from js_types import HostId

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
            memory_bytes=16 * (UInt64(1) << 30),
            disk_bytes=0,
            accelerators=0,
            open_files=Optional[UInt64](_table().budget()),
        )
    )
    offered.open_files = Optional[HostOpenFiles](_table())
    return offered^


# A booking of a tenth of a core and 64 MiB charged `open_files`.
def _charged(open_files: UInt64) -> Booked:
    return Booked.shape(100, UInt64(64) << 20, 0, 0, open_files)


def _is_refusal(got: Optional[Refusal], want: Refusal) -> Bool:
    return Bool(got) and got.value() == want


# Asserts that the ledger names a host full by open files with what its allocations are
# charged, the job's charge there (its ask, else the host's default) and the host's budget:
# a share of one file more than is left is refused as `booked-open-files`, a share of exactly
# what is left is not, and a whole host, a host with no open-file budget and one the ledger
# does not know have no open-file refusal. Catches a host full by open files refused with
# nothing said, a refusal that counts the ask where the host charges its default, and a whole
# host refused for the open files it books none of.
def test_a_host_full_by_open_files_has_a_booked_open_files_refusal_and_no_other_does() raises:
    var tables = Tables()
    tables.set_ms(5_000)
    var held = tables.hold("held", host("a"), _charged(BUDGET - 2_000))
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), _mac())
    open.insert(host("b"), OpenHost())
    var live = List[AllocationRecord]()
    live.append(held^)
    var room = Room.of(open, live)
    var a = host("a")
    assert_true(
        _is_refusal(
            room.open_files_refusal(a, _charged(2_001)),
            Refusal.of(RefusalKind.BookedOpenFiles, BUDGET - 2_000, 2_001, BUDGET),
        )
    )
    assert_false(Bool(room.open_files_refusal(a, _charged(2_000))))
    assert_true(
        _is_refusal(
            room.open_files_refusal(a, _charged(0)),
            Refusal.of(RefusalKind.BookedOpenFiles, BUDGET - 2_000, DEFAULT, BUDGET),
        )
    )
    assert_true(
        _is_refusal(
            room.full_refusal(a, _charged(2_001)),
            Refusal.of(RefusalKind.BookedOpenFiles, BUDGET - 2_000, 2_001, BUDGET),
        )
    )
    assert_false(Bool(room.open_files_refusal(a, Booked.whole_host())))
    assert_false(Bool(room.open_files_refusal(host("b"), _charged(UInt64.MAX))))
    assert_false(Bool(room.open_files_refusal(host("c"), _charged(UInt64.MAX))))


def main() raises:
    test_a_host_full_by_open_files_has_a_booked_open_files_refusal_and_no_other_does()
    print("test_room_open_files: PASS")
