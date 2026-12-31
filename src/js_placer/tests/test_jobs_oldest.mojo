# =============================================================================
# test_jobs_oldest.mojo: what a pass tells of the oldest queued job: its wait by its submit on the store's clock, read before the pass places anything, and whether an open host had room on its booked CPU for it; nothing for an empty queue, a clock that cannot be read or a pass that is skipped.
#
# Covers js_placer/placer_passes.mojo and js_placer/oldest.mojo; the port of the four pass tests of crates/js-sched-placer/src/jobs_oldest_tests.rs (the fifth, the room on the booked CPU, is `test_oldest.mojo`).
#
# Differences from Rust:
#
#   - `testing_jobs.Recorder` keeps what a pass told of the oldest job (`told_oldest`).
#   - `Oldest.told` answers the `OldestQueued` instead of telling a sink, so the room of a curve host is asserted on its answer.
#   - The pass of the rig is `Rig.pass_over(open)`: a pass with no whole-node settings over the open hosts given.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked, Capacity, ClientName, JobId, JobRecord, JobState, Needs, NewJob
from js_placer.oldest import Oldest, OldestQueued, OldestRoom, oldest_of, read
from js_placer.pass_sinks import JobHosts
from js_placer.placer_passes import place_jobs, place_jobs_if_changed
from js_placer.room import OpenHost
from js_placer.testing import Tables, host, spec_of, store
from js_placer.testing_jobs import Recorder, Rig
from js_sched.ordered import OrderedMap
from js_state import StoreTime
from js_types import HostId, Resources
from js_whole import WholeNodeConfig

comptime GIB: UInt64 = UInt64(1) << 30


def _rig() raises -> Rig:
    # A placer whose engine knows the hosts `a` and `b`, of 8 cores and 16 GiB each, over job tables on a store clock at 5 s.
    var rig = Rig.quiet()
    rig.tables.set_ms(5_000)
    return rig^


def _submit(rig: Rig, id: String, cpu: UInt64, priority: Int32) raises -> JobRecord:
    var resources = Resources.new(cpu, GIB, 0, Optional[String]())
    var new = NewJob(
        id=Optional[JobId](JobId.parse(id)),
        spec=spec_of(Needs.shape(resources^), 600),
        priority=priority,
        client=Optional[ClientName](),
    )
    return rig.tables.jobs.insert_queued(new).record.copy()


def _hold(rig: Rig, id: String, on: String, booked: Booked) raises -> AllocationRecord:
    _ = _submit(rig, id, 1000, 0)
    return rig.tables.jobs.place(JobId.parse(id), host(on), booked)[1].copy()


def _share(cpu: UInt64) -> Booked:
    return Booked.shape(cpu, GIB, 0, 0, 0)


def _offer(cpu: UInt64) -> OpenHost:
    var offered = OpenHost()
    offered.capacity = Optional[Capacity](Capacity(cpu, 16 * GIB, 0, 0, Optional[UInt64]()))
    return offered^


def _open(*offers: Tuple[String, Int]) raises -> OrderedMap[HostId, OpenHost]:
    var open = OrderedMap[HostId, OpenHost]()
    for entry in offers:
        open.insert(host(entry[0]), _offer(UInt64(entry[1])))
    return open^


def _room(open: OrderedMap[HostId, OpenHost], live: List[AllocationRecord], curved: Optional[OldestRoom], one_core: Needs) raises -> Bool:
    var oldest = Oldest(9_000_000_000, JobId.parse("oldest"), one_core.copy())
    return oldest.told(open, live, curved).cpu_room


def _curved(fits: Bool, hosts: List[String]) raises -> Optional[OldestRoom]:
    var named = List[HostId]()
    for name in hosts:
        named.append(host(name))
    return Optional[OldestRoom](OldestRoom(fits, named^))


def _state(rig: Rig, id: String) raises -> JobState:
    return rig.tables.jobs.get_job(JobId.parse(id)).value().state


def test_a_pass_tells_the_wait_of_the_job_submitted_first_before_it_places_it() raises:
    var rig = _rig()
    var old = _submit(rig, "old", 1000, 0)
    rig.tables.set_ms(65_000)
    _ = _submit(rig, "young", 1000, 10)
    rig.tables.set_ms(705_000)
    assert_true(old.submitted_at == store(5_000))
    var told = Recorder()
    var placed = place_jobs(rig.placer, rig.tables.jobs, _open(("a", 8000)), told.copy(), told.copy())
    assert_equal(len(placed), 2)
    assert_true(placed[0] == JobId.parse("young") and placed[1] == JobId.parse("old"))
    var got = told.told_oldest()
    assert_equal(len(got), 1)
    assert_true(got[0] == OldestQueued(700_000_000_000, True))


def test_nothing_is_told_of_an_empty_queue_or_without_the_stores_clock_and_the_oldest_is_told_once() raises:
    var rig = _rig()
    var open = _open(("a", 8000))
    var told = Recorder()
    assert_equal(len(place_jobs(rig.placer, rig.tables.jobs, open.copy(), told.copy(), told.copy())), 0)
    assert_equal(len(told.told_oldest()), 0)
    var empty = read(rig.tables.jobs, List[JobRecord]())
    assert_true(Bool(empty.now))
    assert_false(Bool(empty.oldest))
    var queued = List[JobRecord]()
    queued.append(_submit(rig, "waits", 1000, 0))
    assert_false(Bool(oldest_of(queued, Optional[StoreTime]())))
    rig.tables.set_ms(65_000)
    var got = read(rig.tables.jobs, queued)
    assert_true(got.now.value() == store(65_000))
    var oldest = got.oldest.value().copy()
    assert_true(oldest.job() == JobId.parse("waits"))
    var said = oldest.told(open, List[AllocationRecord](), Optional[OldestRoom]())
    assert_true(said == OldestQueued(60_000_000_000, True))


def test_the_room_of_a_curve_host_is_its_sum_and_that_of_any_other_its_booked_cpu() raises:
    var rig = _rig()
    var full = List[AllocationRecord]()
    for n in range(8):
        full.append(_hold(rig, "held-" + String(n), "a", _share(1000)))
    var both = _open(("a", 8000), ("b", 8000))
    var only_a = _open(("a", 8000))
    var one_core = Needs.shape(Resources.new(1000, GIB, 0, Optional[String]()))
    var none = List[AllocationRecord]()

    var a = List[String]()
    a.append("a")
    var ab = List[String]()
    ab.append("a")
    ab.append("b")
    assert_true(_room(only_a, full, _curved(True, a), one_core))
    assert_false(_room(only_a, none, _curved(False, a), one_core))
    assert_true(_room(both, full, _curved(False, a), one_core))
    assert_false(_room(both, none, _curved(False, ab), one_core))
    assert_true(_room(both, full, Optional[OldestRoom](), one_core))
    assert_false(_room(only_a, full, Optional[OldestRoom](), one_core))


def test_a_full_host_is_told_as_no_room_and_a_skipped_pass_tells_nothing() raises:
    var rig = _rig()
    for n in range(8):
        _ = _hold(rig, "held-" + String(n), "a", _share(1000))
    var waits = _submit(rig, "waits", 1000, 0)
    rig.tables.set_ms(65_000)
    var open = _open(("a", 8000))
    var told = Recorder()
    assert_equal(len(place_jobs(rig.placer, rig.tables.jobs, open.copy(), told.copy(), told.copy())), 0)
    assert_true(_state(rig, "waits") == JobState.Queued)
    var hosts = JobHosts(open.copy(), List[HostId](), List[HostId](), Optional[WholeNodeConfig]())
    # The first pass's own write of the job's queue status may make one more pass run.
    var ran = 0
    while Bool(place_jobs_if_changed(rig.placer, rig.tables.jobs, hosts, told.copy(), told.copy())):
        ran += 1
        assert_true(ran < 3)
    assert_equal(len(told.told_oldest()), 1 + ran)
    rig.tables.set_ms(125_000)
    assert_equal(len(place_jobs(rig.placer, rig.tables.jobs, open.copy(), told.copy(), told.copy())), 0)
    var all = told.told_oldest()
    var last = all[len(all) - 1]
    var waited = store(125_000).since(waits.submitted_at)
    assert_true(last == OldestQueued(waited, False))
    assert_true(waited > 119_000_000_000)


def main() raises:
    test_a_pass_tells_the_wait_of_the_job_submitted_first_before_it_places_it()
    test_nothing_is_told_of_an_empty_queue_or_without_the_stores_clock_and_the_oldest_is_told_once()
    test_the_room_of_a_curve_host_is_its_sum_and_that_of_any_other_its_booked_cpu()
    test_a_full_host_is_told_as_no_room_and_a_skipped_pass_tells_nothing()
