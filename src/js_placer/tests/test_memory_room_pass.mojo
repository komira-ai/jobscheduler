# =============================================================================
# test_memory_room_pass.mojo: the memory a pass books by the sum of each running
# job's curve, through whole passes over the job tables on the in-memory fake:
# the capacity a placement is committed under, how the walk's own placements and
# what happens in the store beside the pass bear on it.
#
# The port of crates/js-sched-placer/src/memory_room_pass_tests.rs. The class
# `fall` holds 2000 MiB for its first 20 s and 500 MiB until its 60th second, and
# is taught 24 runs, so it is summed by its curve: a queued job is tested by its
# curve from age 0, a job on a host is its curve from its age. A running job of it
# is booked `FLAT` (2000 MiB with the margin of the flat memory booking: 2528
# MiB), a queued one `QUEUED` (that rounded up to 256 MiB: 2560 MiB). Host `a`,
# whose agent reports a cap on its jobs and a swap with zswap on, runs two jobs of
# it, each 30 s old (their terms add to 1000 MiB for 30 s and 0 after), and its
# reading shows 2000 MiB in use, so the host term is 1000 MiB, fading over 62 s,
# and the sum is 2000 MiB now.
#
# Differences from Rust:
#
#   - What a pass told the metrics is `_Told`, a shared cell the pass's copy and
#     the test both reach; the start sink that acts once after the first
#     placement is `_Between`, which acts on a second `JobStore` over the same
#     store.
#   - The log is installed on the engine's `JobSizes` (`PlaceLog.capturing`).
#   - A refusal told to the metrics is `host:reason` text.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_caps import COMPRESSOR
from js_jobs import (
    AllocationRecord,
    Booked,
    Capacity,
    ClientName,
    EndReason,
    JobEnd,
    JobId,
    JobState,
    JobStore,
    NewJob,
    Output,
    RandomIds,
)
from js_placer.curves import CurveSettings
from js_placer.engine import Settings
from js_placer.engine_curve import commit_capacity
from js_placer.engine_hosts import host_up
from js_placer.engine_memory import queued_memory
from js_placer.log import PlaceLog
from js_placer.pass_sinks import JobHosts, JobStarts, NoStarts, PassMetrics
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_with
from js_placer.room import OpenHost
from js_placer.sizes_class import Curves
from js_placer.testing import Tables, at, host
from js_placer.testing_curves import queued_of, teach_memory
from js_placer.testing_engine import capped_shape, unswapped_shape
from js_placer.testing_memory import joined, held_mib, naming, names_of
from js_placer.testing_sizes import booked as booking, needs, of_class
from js_sizing import GIB, MIB
from js_placer.testing_store import TestStore
from js_types import HostId, Resources, Shape, TextMap
from js_types.sched.usage import NodeLoad
from js_sched.ordered import OrderedMap
from js_whole import WholeNodeConfig

comptime NOW_MS: UInt64 = 5_000_000
comptime FLAT: UInt64 = 2_528 * MIB
comptime QUEUED: UInt64 = 2_560 * MIB
comptime TOP: UInt64 = 2_000 * MIB
comptime TAIL: UInt64 = 500 * MIB


struct _Cell(Movable):
    var refused: List[String]
    var failed: UInt64

    def __init__(out self):
        self.refused = List[String]()
        self.failed = 0


# What a pass told the metrics: each host's refusals by kind, and how many writes failed.
struct _Told(PassMetrics, Copyable, Movable):
    var cell: ArcPointer[_Cell]

    def __init__(out self):
        self.cell = ArcPointer[_Cell](_Cell())

    def job_placed(self, waited_ns: UInt64):
        pass

    def store_write_failed(self):
        self.cell[].failed += 1

    def refused(self, host: HostId, reason: String):
        self.cell[].refused.append(String(host.as_str()) + ":" + reason)


struct _Act(Movable):
    var done: Bool

    def __init__(out self):
        self.done = False


def _between(store: ArcPointer[TestStore], mode: Int) raises:
    # What happens in the store beside the pass: `mode` 0 places `other` on `a`, `mode` 1 ends and frees `run-1`.
    var jobs = JobStore[TestStore, RandomIds].new(store, RandomIds())
    if mode == 0:
        _placed_on_a(jobs, JobId.parse("other"))
    else:
        _ = jobs.end_and_free(JobId.parse("run-1"), JobEnd.exited(0, Output()), EndReason.Exited)


# A start sink that acts once, after the first placement the pass committed: what
# happens in the store beside the pass, between two of its commits. `mode` 0 places
# the job `other` on `a` as another instance would; `mode` 1 ends and frees `run-1`.
struct _Between(JobStarts, Copyable, Movable):
    var store: ArcPointer[TestStore]
    var mode: Int
    var act: ArcPointer[_Act]

    def __init__(out self, store: ArcPointer[TestStore], mode: Int):
        self.store = store
        self.mode = mode
        self.act = ArcPointer[_Act](_Act())

    def placed(self, job: JobId, host: HostId):
        if self.act[].done:
            return
        self.act[].done = True
        try:
            _between(self.store, self.mode)
        except:
            pass

    def tainted(self, host: HostId, job: JobId):
        pass


def _uncapped_a() raises -> Shape:
    # Host `a`, of 88 cores and 256 GiB, as its agent's hello reports it with no cap on its jobs and no swap.
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    return Shape.new(Resources.new(88_000, 256 * GIB, 0, Optional[String]()), caps^)


struct _Crowd(Movable):
    var placer: SchedPlacer[ManualClock]
    var clock: ManualClock
    var tables: Tables

    def __init__(out self, var placer: SchedPlacer[ManualClock], clock: ManualClock, var tables: Tables):
        self.placer = placer^
        self.clock = clock.copy()
        self.tables = tables^


def _placed_on_a(jobs: JobStore[TestStore, RandomIds], id: JobId) raises:
    # Records the job `id` of `fall`, which leaves its CPU and memory to its class's history, placed on `a` booked 1000 m and FLAT.
    var new = NewJob(
        id=Optional[JobId](id.copy()),
        spec=of_class("fall", needs(0, 0)),
        priority=0,
        client=Optional[ClientName](),
    )
    _ = jobs.insert_queued(new)
    _ = jobs.place(id, host("a"), booking(1_000, FLAT))


def _running(tables: Tables, ids: List[String]) raises:
    # Places the jobs `ids` of `fall` on `a` and starts them 30 s before NOW_MS.
    tables.set_ms(NOW_MS - 30_000)
    for name in ids:
        var id = JobId.parse(name)
        _placed_on_a(tables.jobs, id)
        _ = tables.jobs.transition(id, JobState.Placed, JobState.Starting)
        _ = tables.jobs.transition(id, JobState.Starting, JobState.Running)
    tables.set_ms(NOW_MS)


# A placer over `curve`, taught `fall`, with host `a` running `run-1` and `run-2`
# (each 30 s old) and `queued` jobs of `fall` queued as `next-1`, `next-2` and so on.
def _crowded(var curve: CurveSettings, queued: Int) raises -> _Crowd:
    var tables = Tables()
    var clock = ManualClock()
    clock.advance_ns(NOW_MS * 1_000_000)
    var settings = Settings()
    settings.curves = Curves.On
    var placer = SchedPlacer[ManualClock](settings^, clock.copy()).with_curve_settings(curve^)
    var `guard` = placer.engine()
    host_up(`guard`.cell[].engine, host("a"), capped_shape(88_000, 256 * GIB), at(NOW_MS))
    var points = held_mib(60, 500)
    for i in range(20):
        points[i] = 2_000
    teach_memory(`guard`.cell[].engine.sizes, tables, "fall", 24, points)
    `guard`.release()
    var ids = List[String]()
    ids.append("run-1")
    ids.append("run-2")
    _running(tables, ids)
    for n in range(1, queued + 1):
        _ = queued_of(tables, "next-" + String(n), "fall")
    return _Crowd(placer^, clock, tables^)


def _bookable(memory_mib: UInt64) -> Capacity:
    return Capacity(
        cpu_millis=88_000,
        memory_bytes=memory_mib * MIB,
        disk_bytes=0,
        accelerators=0,
        open_files=Optional[UInt64](),
    )


def _offering(memory_mib: UInt64) -> OpenHost:
    var open = OpenHost()
    open.capacity = Optional[Capacity](_bookable(memory_mib))
    return open^


def _reading(mib: UInt64) -> NodeLoad:
    var load = NodeLoad.default()
    load.seq = 1
    load.mono_usec = 5_000_000
    load.memory_working_set_bytes = mib * MIB
    return load^


# One pass of `placer` over `tables` with `a` open as `offer` says, after `a` was
# heard with a reading of `used_mib` MiB (when it is given): the jobs it placed.
def _pass[
    T: JobStarts
](
    mut crowd: _Crowd, var offer: OpenHost, used_mib: Optional[UInt64], starts: T, told: _Told
) raises -> List[JobId]:
    var load = Optional[NodeLoad]()
    if used_mib:
        load = Optional[NodeLoad](_reading(used_mib.value()))
    crowd.placer.heard(host("a"), load)
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), offer^)
    var hosts = JobHosts(open^, List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
    return place_jobs_with(crowd.placer, crowd.tables.jobs, hosts, starts, told.copy())


def _handed(crowd: _Crowd, offered_mib: UInt64) raises -> Capacity:
    # The capacity a commit on `a` is held to after the last pass, the store offering `offered_mib` MiB of memory.
    var `guard` = crowd.placer.engine()
    var out = commit_capacity(`guard`.cell[].engine, host("a"), Optional[Capacity](_bookable(offered_mib)))
    `guard`.release()
    return out.take()


def _install(crowd: _Crowd, log: PlaceLog):
    var `guard` = crowd.placer.engine()
    `guard`.cell[].engine.sizes.log = log.copy()
    `guard`.release()


def _jobs(*ids: String) raises -> List[String]:
    var out = List[String]()
    for id in ids:
        out.append(id)
    return out^


def _same(done: List[JobId], expected: List[String]) -> Bool:
    if len(done) != len(expected):
        return False
    for i in range(len(done)):
        if String(done[i].as_str()) != expected[i]:
            return False
    return True


def _state(crowd: _Crowd, id: String) raises -> JobState:
    return crowd.tables.jobs.get_job(JobId.parse(id)).value().state


def _allocation(crowd: _Crowd, id: String) raises -> Optional[AllocationRecord]:
    return crowd.tables.jobs.get_allocation(JobId.parse(id))


def _no_refusals(told: _Told) -> Bool:
    return len(told.cell[].refused) == 0


def _refusals_are(told: _Told, expected: String) -> Bool:
    return len(told.cell[].refused) == 1 and told.cell[].refused[0] == expected


def _contains(lines: List[String], needle: String) -> Bool:
    for line in lines:
        if needle in line:
            return True
    return False


def _joined(lines: List[String]) -> String:
    var out = String("")
    for i in range(len(lines)):
        if i > 0:
            out += "\n"
        out += lines[i]
    return out^


# Asserts the figures the other tests of this module rest on: after 24 runs `fall`
# has kept memory runs, so its memory curve is summed (counted among the memory
# curve classes), and a new job's curve is TOP for 20 s, TAIL for the 40 s after and
# nothing from 60 s on, which is where every run ended. Catches a class built here
# that books flat, or figures these tests derive their capacities from that the
# memory sum does not give.
def test_the_class_of_these_tests_is_summed_by_its_curve() raises:
    var crowd = _crowded(naming(names_of("a")), 0)
    var told = _Told()
    var done = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), NoStarts(), told)
    assert_equal(len(done), 0)
    var probe = queued_of(crowd.tables, "probe", "fall")
    var `guard` = crowd.placer.engine()
    var curve = queued_memory(`guard`.cell[].engine, probe, FLAT, at(NOW_MS))
    `guard`.release()
    assert_equal(curve.value_at(0), TOP)
    assert_equal(curve.value_at(19_999), TOP)
    assert_equal(curve.value_at(20_000), TAIL)
    assert_equal(curve.value_at(59_999), TAIL)
    assert_equal(curve.value_at(60_000), UInt64(0))
    assert_equal(curve.end_ms(), UInt64(60_000))
    var view = crowd.placer.curve_view().value().copy()
    assert_equal(view.memory_curve_classes, UInt64(1))
    assert_equal(view.memory_flat_classes, UInt64(0))


# Asserts the commit capacity of a named host that has a fresh reading: with 6000
# MiB bookable, two running jobs that book 5056 MiB flat and a sum of 2000 MiB now, a
# queued job booking 2560 MiB is placed although the flat bookings (7616 MiB) are
# above 6000 MiB (it fits at every offset: 2000 + 2000 = 4000 MiB at the first, the
# fullest); its allocation books QUEUED, and it is committed under a capacity with
# its memory and its CPU both lifted (the walk judged the memory), and no write
# failed and no host refused. Catches a commit held to the store's own memory (which
# would refuse the job), and a host judged by its flat bookings.
def test_a_judged_host_commits_with_its_memory_left_to_the_walk() raises:
    var crowd = _crowded(naming(names_of("a")), 1)
    var told = _Told()
    var done = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), NoStarts(), told)
    assert_true(_same(done, _jobs("next-1")))
    assert_true(_state(crowd, "next-1") == JobState.Placed)
    assert_equal(_allocation(crowd, "next-1").value().booked.memory_bytes, QUEUED)
    var capacity = _handed(crowd, 6_000)
    assert_equal(capacity.memory_bytes, UInt64.MAX)
    assert_equal(capacity.cpu_millis, UInt64.MAX)
    assert_equal(told.cell[].failed, UInt64(0))
    assert_true(_no_refusals(told))


# Asserts the line that logs a placement on a judged host says what the placement
# did to the host's memory sum: `next-1`, whose curve is TOP from age 0, placed
# beside the two running jobs and the reading (2000 MiB now, the sum's largest),
# took the sum's largest to 4000 MiB of the 6000 MiB the host books, the walk
# judging the host's memory. Catches a placement line that carries no memory
# figures, from which a host booked past its memory by its own sum could not be told
# from one whose jobs outgrew what they were charged.
def test_the_placement_line_says_what_the_placement_did_to_the_hosts_memory_sum() raises:
    var crowd = _crowded(naming(names_of("a")), 1)
    var lines = PlaceLog.capturing()
    _install(crowd, lines)
    var told = _Told()
    var done = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), NoStarts(), told)
    assert_true(_same(done, _jobs("next-1")))
    var logged = List[String]()
    for line in lines.taken():
        if "a job the history sized was placed" in line:
            logged.append(line)
    var expected = (
        String(" INFO a job the history sized was placed job=next-1 host=a class=fall sized_from=\"class\" memory_peak_bytes=")
        + String(TOP)
        + " memory_peak_offset_ms=0 booked_max_before_bytes="
        + String(2_000 * MIB)
        + " booked_max_after_bytes="
        + String(4_000 * MIB)
        + " memory_capacity_bytes="
        + String(6_000 * MIB)
        + " memory_judged=true"
    )
    assert_equal(len(logged), 1)
    assert_equal(logged[0], expected)


# Asserts that a second placement of one pass on a judged host is tested at the
# first's curve at every offset: with the two running jobs and the reading's host
# term summing to 2000 MiB now (1000 MiB fading over 62 s), and two jobs queued, each
# tested at 2000 MiB for 20 s, 500 MiB for 40 and nothing after (the first placement,
# once placed, is added to the sum by the same curve from age 0), the sum at offset 0
# is, with the first placement, 2000 + 2000 = 4000 MiB and the second needs 4000 +
# 2000 = 6000 MiB there (its fullest offset). A host of 6000 MiB takes both and one
# of 5999 MiB takes the first only. The second stays queued with no allocation, the
# host is refused as `memory-curve` with the figures `counted 4000MiB + new 2000MiB >
# limit 5999MiB s=0.000s correction=+1000MiB` (the host's sum with the first
# placement, the second's term at that offset, the host's own memory, the offset and
# the host term there), and no write failed: the engine never chose it, so the store
# never refused it. Catches a second placement tested without the first's curve,
# tested by the flat sum alone (its 7616 MiB would refuse both), or chosen and then
# refused by the store.
def test_a_second_placement_in_a_pass_is_tested_at_the_first_ones_curve() raises:
    for trial in range(2):
        var memory_mib = UInt64(6_000) if trial == 0 else UInt64(5_999)
        var placed = 2 if trial == 0 else 1
        var crowd = _crowded(naming(names_of("a")), 2)
        var lines = PlaceLog.capturing_debug_targets()
        _install(crowd, lines)
        var told = _Told()
        var done = _pass(crowd, _offering(memory_mib), Optional[UInt64](2_000), NoStarts(), told)
        var wanted = _jobs("next-1", "next-2")
        var expected = List[String]()
        for i in range(placed):
            expected.append(wanted[i])
        assert_true(_same(done, expected), String(memory_mib))
        assert_equal(told.cell[].failed, UInt64(0), String(memory_mib))
        assert_true(_state(crowd, "next-1") == JobState.Placed)
        if placed == 2:
            assert_true(_state(crowd, "next-2") == JobState.Placed)
            assert_true(_no_refusals(told))
            continue
        assert_true(_state(crowd, "next-2") == JobState.Queued)
        assert_false(Bool(_allocation(crowd, "next-2")))
        assert_true(_refusals_are(told, "a:memory-curve"))
        var said = _joined(lines.taken())
        var figures = "counted 4000MiB + new 2000MiB > limit 5999MiB s=0.000s correction=+1000MiB"
        assert_true(figures in said, said)


# Asserts that a job another instance committed after the pass read the store makes
# the store refuse what the engine chose: on a host of 6000 MiB the engine places
# both queued jobs, but a third job booking 2528 MiB lands on the host between the
# two commits, so the second is refused by the store (its host holds an allocation
# the pass did not see, which every placement of a judged host carries as it does on
# a CPU curve host, the store's memory test being lifted): the pass places the first,
# counts one failed write, tells no refusal (the engine chose the second), and leaves
# it queued with no allocation, while the other job's allocation stands. Catches a
# placement committed over an allocation it did not see, and a refused commit that is
# not left queued for the next pass.
def test_a_job_committed_by_another_instance_after_the_read_makes_the_store_refuse_the_second() raises:
    var crowd = _crowded(naming(names_of("a")), 2)
    var between = _Between(crowd.tables.store, 0)
    var told = _Told()
    var done = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), between, told)
    assert_true(_same(done, _jobs("next-1")))
    assert_true(_state(crowd, "next-1") == JobState.Placed)
    assert_true(_state(crowd, "next-2") == JobState.Queued)
    assert_false(Bool(_allocation(crowd, "next-2")))
    assert_equal(_allocation(crowd, "other").value().booked.memory_bytes, FLAT)
    assert_equal(told.cell[].failed, UInt64(1))
    assert_true(_no_refusals(told))


# Asserts that a job that ended after the pass read the store does not make the store
# refuse what the engine chose: on a host of 6000 MiB, with `run-1` ended and freed
# between the two commits, both queued jobs are committed (a gone allocation is not
# another one the pass did not see) and no write failed. Catches a placement refused
# for the booking of a job that is gone.
def test_a_job_that_ended_after_the_read_leaves_the_store_looser() raises:
    var crowd = _crowded(naming(names_of("a")), 2)
    var between = _Between(crowd.tables.store, 1)
    var told = _Told()
    var done = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), between, told)
    assert_true(_same(done, _jobs("next-1", "next-2")))
    assert_true(_state(crowd, "next-1") == JobState.Placed)
    assert_true(_state(crowd, "next-2") == JobState.Placed)
    assert_equal(told.cell[].failed, UInt64(0))
    assert_true(_no_refusals(told))


# Asserts a reading that fills the host at its first offset: with 6000 MiB bookable,
# a reading of 4000 MiB makes the sum 4000 MiB at offset 0 (the host term is 4000 -
# 1000 = 3000 MiB), where the queued job's 2000 MiB just fit (6000 MiB, exactly) and
# it is placed; at 4001 MiB, or 20 000 MiB (far above what the host can book), it does
# not fit: it stays queued with no allocation, the host is refused as `memory-curve`
# with the sum at that offset as the counted figure, 2000 MiB as the new term, 6000
# MiB as the limit, offset 0 and the host term, and no write failed. The memory
# capacity handed to the store is lifted in all three, the walk having judged it.
# Catches a host that takes a job though its sum fills it, a boundary read off by one,
# and a refusal that does not name the offset it found full.
def test_a_host_whose_reading_fills_its_first_offset_takes_nothing() raises:
    var useds = List[UInt64]()
    useds.append(4_000)
    useds.append(4_001)
    useds.append(20_000)
    for trial in range(3):
        var used = useds[trial]
        var crowd = _crowded(naming(names_of("a")), 1)
        var lines = PlaceLog.capturing_debug_targets()
        _install(crowd, lines)
        var told = _Told()
        var done = _pass(crowd, _offering(6_000), Optional[UInt64](used), NoStarts(), told)
        assert_equal(told.cell[].failed, UInt64(0), String(used))
        assert_equal(_handed(crowd, 6_000).memory_bytes, UInt64.MAX, String(used))
        if trial == 0:
            assert_true(_same(done, _jobs("next-1")))
            assert_true(_state(crowd, "next-1") == JobState.Placed)
            assert_true(_no_refusals(told))
            continue
        assert_equal(len(done), 0, String(used))
        assert_true(_state(crowd, "next-1") == JobState.Queued)
        assert_false(Bool(_allocation(crowd, "next-1")))
        assert_true(_refusals_are(told, "a:memory-curve"))
        var said = _joined(lines.taken())
        var host_term = used - 1_000
        var figures = (
            "counted " + String(used) + "MiB + new 2000MiB > limit 6000MiB s=0.000s correction=+" + String(host_term) + "MiB"
        )
        assert_true(figures in said, said)


# Asserts that the memory cap and the swap are read at each pass from what the host's
# last hello reported, with no restart of the placer: host `a`, its agent reporting no
# cap, keeps the flat test (with 6000 MiB bookable the flat sum, 7616 MiB, refuses the
# job as `booked-memory` and the capacity handed is the store's 6000 MiB); once its
# agent says hello again with a cap of its 256 GiB and a swap with zswap on (an agent
# update), the next pass judges it by curve and places the first job (the sum of 2000
# MiB plus its 2000 MiB fits 5999 MiB) with the memory of the capacity lifted, and not
# the second (4000 + 2000 = 6000 MiB > 5999 MiB under the first placement's curve,
# which takes both at 6000 MiB); and once a hello reports no cap again, the pass after
# keeps the flat test, and the second queued job stays queued. Catches a cap read once
# when the placer starts, and one kept after the agent stopped reporting it.
def test_a_host_whose_agent_reports_a_cap_after_an_update_is_judged_at_the_next_pass() raises:
    var crowd = _crowded(naming(names_of("a")), 2)
    crowd.placer.host_up(host("a"), _uncapped_a())
    var told = _Told()
    var done = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), NoStarts(), told)
    assert_equal(len(done), 0)
    assert_true(_refusals_are(told, "a:booked-memory"))
    assert_equal(_handed(crowd, 6_000).memory_bytes, 6_000 * MIB)
    crowd.placer.host_up(host("a"), capped_shape(88_000, 256 * GIB))
    var second = _Told()
    var done_2 = _pass(crowd, _offering(5_999), Optional[UInt64](2_000), NoStarts(), second)
    assert_true(_same(done_2, _jobs("next-1")))
    assert_equal(_handed(crowd, 6_000).memory_bytes, UInt64.MAX)
    crowd.placer.host_up(host("a"), _uncapped_a())
    var third = _Told()
    var done_3 = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), NoStarts(), third)
    assert_equal(len(done_3), 0)
    assert_true(_state(crowd, "next-2") == JobState.Queued)
    assert_equal(_handed(crowd, 6_000).memory_bytes, 6_000 * MIB)


# Asserts that a judged host whose agent reports a cap on its jobs and no swap takes
# no job: with 6000 MiB bookable and two jobs queued, whether the host has a fresh
# reading or none, both stay queued with no allocation, and the host is refused as
# `memory-no-swap` (the second job, of the same size as the first, waits behind it and
# is not offered the host, so the refusal is booked once and told to the metrics
# once). The pass line says `memory-no-swap x1`, the job and the facts its hello
# stated (`none` for each: no swap, no zswap, no compressor), and the memory of the
# capacity handed is lifted (the walk judged it, refusing it) with no write failed.
# Catches a host with no swap charged and filled as a swap-backed one, a refusal that
# waits for a reading, and a refusal told to the metrics under another name.
def test_a_judged_host_that_reports_no_swap_refuses_every_queued_job_with_or_without_a_reading() raises:
    for trial in range(2):
        var used = Optional[UInt64](2_000) if trial == 0 else Optional[UInt64]()
        var crowd = _crowded(naming(names_of("a")), 2)
        crowd.placer.host_up(host("a"), unswapped_shape(88_000, 256 * GIB))
        var lines = PlaceLog.capturing_debug_targets()
        _install(crowd, lines)
        var told = _Told()
        var done = _pass(crowd, _offering(6_000), used, NoStarts(), told)
        assert_equal(len(done), 0, String(trial))
        var ids = _jobs("next-1", "next-2")
        for id in ids:
            assert_true(_state(crowd, id) == JobState.Queued)
            assert_false(Bool(_allocation(crowd, id)))
        assert_true(_refusals_are(told, "a:memory-no-swap"), String(trial))
        var said = _joined(lines.taken())
        var line = (
            "memory-no-swap x1 (latest job next-1: not schedulable for memory: its agent reported no swap to take what"
            " its jobs hold beyond their charge (swap-bytes=none zswap=none compressor=none))"
        )
        assert_true(line in said, said)
        assert_equal(_handed(crowd, 6_000).memory_bytes, UInt64.MAX)
        assert_equal(told.cell[].failed, UInt64(0))


def _mac(compressor: Optional[String]) raises -> Shape:
    var caps = TextMap()
    _ = caps.insert("arch", "x86_64")
    if compressor:
        _ = caps.insert(String(COMPRESSOR), compressor.value())
    return Shape.new(Resources.new(88_000, 256 * GIB, 0, Optional[String]()), caps^)


# Asserts a Mac is judged by its compressor, not by a memory cap: host `a` reporting
# no cap and the compressor `true` is summed by its curves and takes the queued job
# with 6000 MiB bookable (the sum of 2000 MiB plus 2000 MiB), its memory lifted from
# the capacity handed; reporting the compressor `false`, it is refused the job as
# `memory-no-swap` with `compressor=false` in the facts; reporting no compressor and
# no cap, it keeps the flat test and refuses it as `booked-memory`. Catches a Mac left
# on the flat test for want of a cap, a Mac whose compressor is off charged, and a
# host that reports no compressor taken for one.
def test_a_mac_is_judged_by_its_compressor_and_charged_only_while_it_is_on() raises:
    for trial in range(3):
        var compressor = Optional[String]()
        var outcome = String("booked-memory")
        if trial == 0:
            compressor = Optional[String](String("true"))
            outcome = "placed"
        elif trial == 1:
            compressor = Optional[String](String("false"))
            outcome = "memory-no-swap"
        var crowd = _crowded(naming(names_of("a")), 1)
        crowd.placer.host_up(host("a"), _mac(compressor))
        var lines = PlaceLog.capturing_debug_targets()
        _install(crowd, lines)
        var told = _Told()
        var done = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), NoStarts(), told)
        var said = _joined(lines.taken())
        if outcome == "placed":
            assert_true(_same(done, _jobs("next-1")))
            assert_true(_no_refusals(told))
            assert_equal(_handed(crowd, 6_000).memory_bytes, UInt64.MAX)
            continue
        assert_equal(len(done), 0, outcome)
        assert_true(_state(crowd, "next-1") == JobState.Queued)
        assert_true(_refusals_are(told, "a:" + outcome), outcome)
        if outcome == "memory-no-swap":
            var facts = "(swap-bytes=none zswap=none compressor=false)"
            assert_true(facts in said, said)
            assert_equal(_handed(crowd, 6_000).memory_bytes, UInt64.MAX)
        else:
            assert_equal(_handed(crowd, 6_000).memory_bytes, 6_000 * MIB)


# Asserts that a host is judged when the settings name no memory host: with the list
# empty (every curve host books memory by curve), 6000 MiB bookable and a sum of 2000
# MiB, the job is placed though the flat sum (7616 MiB) is above 6000 MiB, the
# capacity handed has its memory and CPU lifted, and no write failed and no host
# refused. Catches an absent list that names no host and leaves the flat test on every
# one.
def test_a_host_is_judged_when_no_memory_host_is_named() raises:
    var crowd = _crowded(naming(List[String]()), 1)
    var told = _Told()
    var done = _pass(crowd, _offering(6_000), Optional[UInt64](2_000), NoStarts(), told)
    assert_true(_same(done, _jobs("next-1")))
    assert_true(_state(crowd, "next-1") == JobState.Placed)
    var capacity = _handed(crowd, 6_000)
    assert_equal(capacity.memory_bytes, UInt64.MAX)
    assert_equal(capacity.cpu_millis, UInt64.MAX)
    assert_equal(told.cell[].failed, UInt64(0))
    assert_true(_no_refusals(told))


# Asserts that a host the settings do not name commits with its own capacity, its CPU
# lifted as on any curve host, though it has a fresh reading: with `a` unnamed (`z`
# named), 8000 MiB bookable, the job is placed by the flat sum (5056 + 2560 = 7616
# MiB) and the capacity handed is 8000 MiB; with 6000 MiB the flat sum refuses it as
# `booked-memory` and the job stays queued. Catches a charge judged on a host not
# named, and a lift of the CPU lost with it.
def test_a_host_not_named_commits_with_its_own_capacity_and_its_cpu_lifted() raises:
    for trial in range(2):
        var memory_mib = UInt64(8_000) if trial == 0 else UInt64(6_000)
        var placed = trial == 0
        var crowd = _crowded(naming(names_of("z")), 1)
        var told = _Told()
        var done = _pass(crowd, _offering(memory_mib), Optional[UInt64](2_000), NoStarts(), told)
        if placed:
            assert_true(_same(done, _jobs("next-1")))
            assert_true(_state(crowd, "next-1") == JobState.Placed)
            assert_true(_no_refusals(told))
        else:
            assert_equal(len(done), 0)
            assert_true(_state(crowd, "next-1") == JobState.Queued)
            assert_true(_refusals_are(told, "a:booked-memory"))
        var capacity = _handed(crowd, memory_mib)
        assert_equal(capacity.memory_bytes, memory_mib * MIB)
        assert_equal(capacity.cpu_millis, UInt64.MAX)
        assert_equal(told.cell[].failed, UInt64(0))


# Asserts that a named host whose reading is late is still judged by it through the
# pass: heard with a reading and walked 15 000 ms later, or 15 001 ms later (past the
# 15 s a reading is fresh for), the host is judged by the reading (the job is placed
# on 6000 MiB, no `booked-memory` refusal, and the capacity handed has its memory
# lifted). Catches a late reading that puts a judged host back on the flat sum of its
# bookings.
def test_a_named_host_whose_reading_is_past_the_fresh_limit_is_judged_by_it() raises:
    for trial in range(2):
        var later_ms = UInt64(15_000) if trial == 0 else UInt64(15_001)
        var crowd = _crowded(naming(names_of("a")), 1)
        crowd.placer.heard(host("a"), Optional[NodeLoad](_reading(2_000)))
        crowd.clock.advance_ns(later_ms * 1_000_000)
        var told = _Told()
        var done = _pass(crowd, _offering(6_000), Optional[UInt64](), NoStarts(), told)
        assert_true(_same(done, _jobs("next-1")), String(later_ms))
        assert_true(_no_refusals(told), String(later_ms))
        assert_equal(_handed(crowd, 6_000).memory_bytes, UInt64.MAX, String(later_ms))


def main() raises:
    test_the_class_of_these_tests_is_summed_by_its_curve()
    test_a_judged_host_commits_with_its_memory_left_to_the_walk()
    test_the_placement_line_says_what_the_placement_did_to_the_hosts_memory_sum()
    test_a_second_placement_in_a_pass_is_tested_at_the_first_ones_curve()
    test_a_job_committed_by_another_instance_after_the_read_makes_the_store_refuse_the_second()
    test_a_job_that_ended_after_the_read_leaves_the_store_looser()
    test_a_host_whose_reading_fills_its_first_offset_takes_nothing()
    test_a_host_whose_agent_reports_a_cap_after_an_update_is_judged_at_the_next_pass()
    test_a_judged_host_that_reports_no_swap_refuses_every_queued_job_with_or_without_a_reading()
    test_a_mac_is_judged_by_its_compressor_and_charged_only_while_it_is_on()
    test_a_host_is_judged_when_no_memory_host_is_named()
    test_a_host_not_named_commits_with_its_own_capacity_and_its_cpu_lifted()
    test_a_named_host_whose_reading_is_past_the_fresh_limit_is_judged_by_it()
    print("test_memory_room_pass: PASS")
