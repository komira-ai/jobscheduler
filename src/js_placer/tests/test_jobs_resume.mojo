# =============================================================================
# test_jobs_resume.mojo: a pass that walks only the jobs queued since the last pass, from where that pass's walk ended (`Resume`), against a walk of the whole queue: the same placements, a walk of the new jobs alone, and the whole queue walked again whenever anything else changed. The job tables are on the in-memory fake; two placers built alike stand for the same server with and without the resumed walk.
#
# Covers js_placer/walk_end.mojo (`Resume.matching`), placer_passes.mojo and placer_seen.mojo; the port of crates/js-sched-placer/src/jobs_resume_tests.rs.
#
# Differences from Rust:
#
#   - `Rig` is the one of this file: a placer on a clock it keeps, told of two hosts; the metrics are `testing_seen.Sink`, whose `take_examined` is Rust's `Examined.take`.
#   - A `Rig` method that runs a pass takes `mut self`.
#   - `a_cordon_that_lapses_brings_the_whole_queue_back` runs the same steps on two rigs by a function over a rig (`_start`, `_late`).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock
from js_jobs import ClientName, EndReason, JobId, JobRecord, Needs, NewJob
from js_placer import OpenHost
from js_placer.engine import Settings
from js_placer.pass_sinks import JobHosts
from js_placer.placer import SchedPlacer
from js_placer.placer_passes import place_jobs_if_changed, place_jobs_with
from js_placer.placer_seen import note_inserted
from js_placer.testing import Tables, at, host, spec_of
from js_placer.testing_engine import candidate, capped_shape, occupy, share, whole
from js_placer.testing_seen import Sink, same_ids
from js_placer.walk_end import Resume, WalkEnd
from js_placer.walker import Walker
from js_sched.ordered import OrderedMap
from js_types import HostId, Resources
from js_types.cordon import Asker
from js_whole import WholeNodeConfig


def _cores(millis: UInt64) raises -> Needs:
    """A job asking for `millis` thousandths of a core and 1 GiB."""
    return Needs.shape(Resources.new(millis, UInt64(1) << 30, 0, Optional[String]()))


def _ids(names: List[String]) raises -> List[JobId]:
    var out = List[JobId]()
    for name in names:
        out.append(JobId.parse(name))
    return out^


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _counts(got: List[Int], expected: List[Int], label: String) raises:
    assert_equal(len(got), len(expected), label)
    for i in range(len(got)):
        assert_equal(got[i], expected[i], label)


struct _Rig(Movable):
    """A placer on a clock it keeps, told of two hosts: `big`, of 8 cores, busy with the one-core allocation of the job `held-1`, and `small`, of 4 cores and nothing running; and the job tables, which record that allocation."""

    var placer: SchedPlacer[ManualClock]
    var clock: ManualClock
    var tables: Tables
    var held: JobId
    """The job of the allocation on `big`."""
    var examined: Sink
    var open: OrderedMap[HostId, OpenHost]

    def __init__(out self) raises:
        self.clock = ManualClock()
        self.placer = SchedPlacer[ManualClock](Settings(), self.clock.copy())
        var big = candidate("big", [UInt64(1)])
        self.placer.host_up(big.host.copy(), big.shape.copy())
        self.tables = Tables()
        var rows = List[type_of(big)]()
        rows.append(big^)
        self.held = occupy(self.tables, rows)[0].job.copy()
        self.placer.host_up(host("small"), capped_shape(4000, UInt64(16) << 30))
        self.examined = Sink()
        self.open = OrderedMap[HostId, OpenHost]()
        for name in ["big", "small"]:
            self.open.insert(host(name), OpenHost())

    def _hosts(self) -> JobHosts:
        return JobHosts(self.open.copy(), self.open.keys(), List[HostId](), Optional[WholeNodeConfig]())

    def poked(mut self) raises -> Optional[List[JobId]]:
        """The pass a poke brings: the jobs it placed, or none when it was skipped."""
        return place_jobs_if_changed(self.placer, self.tables.jobs, self._hosts(), self.examined.copy(), self.examined.copy())

    def tick(mut self) raises -> List[JobId]:
        """The tick's pass, a walk of the whole queue: the jobs it placed."""
        return place_jobs_with(self.placer, self.tables.jobs, self._hosts(), self.examined.copy(), self.examined.copy())

    def submit(mut self, name: String, millis: UInt64, priority: Int32, noted: Bool) raises:
        """Records the queued job `name` asking for `millis` thousandths of a core at `priority`, and tells the placer of it as this server's submit does when `noted` (which adds it to the tables kept only when no other write came since they were read)."""
        var new = NewJob(
            id=Optional[JobId](JobId.parse(name)),
            spec=spec_of(_cores(millis), 600),
            priority=priority,
            client=Optional[ClientName](),
        )
        var inserted = self.tables.jobs.insert_queued(new)
        if noted:
            _ = note_inserted(self.placer, inserted)


def _assert_poked(mut rig: _Rig, placed: List[String], label: String) raises:
    var ran = rig.poked()
    assert_true(Bool(ran), label + ": the pass was skipped")
    assert_true(same_ids(ran.value(), _ids(placed)), label + ": placed other jobs")


# Behaviour: a head of 8 cores that waits for `big` (where one core is taken), and jobs
# submitted one at a time behind it, each followed by the pass its submit's poke brings.
# The first pass walks the head; each pass after a submit walks the one job submitted alone
# (one job examined), whether the submit told the placer of it or the pass read it from the
# store's feed, and places what a walk of the whole queue places: nothing, since `big` is held
# for the head and `small` is too small for each. It catches a pass that walks the whole
# queue after every submit (it examines 2, 3, 4, 5, 6).
def test_each_pass_after_a_submit_behind_a_waiting_head_walks_the_submitted_job_alone() raises:
    var rig = _Rig()
    rig.submit("head", 8000, 0, False)
    _assert_poked(rig, List[String](), "head")
    var millis = List[UInt64]()
    for value in [5000, 6000, 7000, 7500, 6500]:
        millis.append(UInt64(value))
    for k in range(len(millis)):
        rig.submit("late-" + String(k), millis[k], 0, k % 2 == 0)
        _assert_poked(rig, List[String](), "late-" + String(k))
    _counts(rig.examined.take_examined(), [1, 1, 1, 1, 1, 1], "after the pokes")
    assert_equal(len(rig.tick()), 0)
    _counts(rig.examined.take_examined(), [6], "after the tick")


# Behaviour: a change in free room brings a walk of the whole queue back, which places the
# head: `held-1` ends after two jobs were walked alone behind the head, and the pass after it
# examines all three queued jobs and places the head on `big`. It catches a resumed walk that
# misses the room a freed allocation leaves.
def test_room_freed_after_resumed_walks_brings_the_whole_queue_back_and_places_the_head() raises:
    var rig = _Rig()
    rig.submit("head", 8000, 0, False)
    _assert_poked(rig, List[String](), "head")
    rig.submit("late-a", 6000, 0, True)
    _assert_poked(rig, List[String](), "late-a")
    rig.submit("late-b", 7000, 0, False)
    _assert_poked(rig, List[String](), "late-b")
    _ = rig.tables.jobs.free(rig.held, EndReason.Exited)
    _assert_poked(rig, _names("head"), "after the free")
    _counts(rig.examined.take_examined(), [1, 1, 1, 3], "the passes")


# Behaviour: a resumed walk places a submitted job a walk of the whole queue places, on the
# host the waiting head does not hold (`small`), and refuses one it refuses (a job `big` alone
# could run, held for the head): each step on a placer that resumes and on one built alike that
# walks the whole queue every time, with the same answers; and that after the placement the
# pass walks the whole queue again (the tables changed). It catches a resumed walk that drops
# the holds of the jobs ahead (it places `late-big` on `big`) and one that never places.
def test_a_resumed_walk_places_what_a_walk_of_the_whole_queue_places() raises:
    var resumed = _Rig()
    var whole_rig = _Rig()
    var names = _names("head", "late-big", "late-small", "late-two")
    var millis = List[UInt64]()
    for value in [8000, 6000, 1000, 2000]:
        millis.append(UInt64(value))
    for k in range(4):
        var placed = List[String]()
        if k >= 2:
            placed.append(names[k])
        resumed.submit(names[k], millis[k], 0, True)
        whole_rig.submit(names[k], millis[k], 0, True)
        _assert_poked(resumed, placed, names[k] + " resumed")
        assert_true(same_ids(whole_rig.tick(), _ids(placed)), names[k] + " whole")
    _counts(resumed.examined.take_examined(), [1, 1, 1, 3], "resumed")
    _counts(whole_rig.examined.take_examined(), [1, 2, 3, 3], "whole")


# Behaviour: a job submitted ahead of the jobs the last pass walked (a higher priority, more
# than `big` has room for under its CPU slack) brings a walk of the whole queue, which places
# nothing as a whole walk does, and so does a job that needs the whole host; a job behind them
# all after that is walked alone again. It catches a resumed walk that walks a job queued ahead
# of the jobs it holds hosts for after them, and one that walks a whole-host job as a shape.
def test_a_job_queued_ahead_or_one_that_needs_the_whole_host_brings_the_whole_queue_back() raises:
    var rig = _Rig()
    rig.submit("head", 8000, 0, False)
    _assert_poked(rig, List[String](), "head")
    rig.submit("urgent", 7900, 10, True)
    _assert_poked(rig, List[String](), "urgent")
    _ = whole(rig.tables, "whole")
    _assert_poked(rig, List[String](), "whole")
    rig.submit("x-late", 6000, 0, False)
    _assert_poked(rig, List[String](), "x-late")
    _counts(rig.examined.take_examined(), [1, 2, 3, 1], "the passes")


def _start(mut rig: _Rig) raises:
    """A cordon of 10 s on `small` and the head, which a pass then walks."""
    _ = rig.tables.jobs.cordon_host(host("small"), UInt64(10) * 1_000_000_000, Asker.Unnamed())
    rig.submit("head", 8000, 0, False)


def _late(mut rig: _Rig) raises:
    """The clock 20 s on and a job submitted."""
    rig.clock.advance_ns(UInt64(20) * 1_000_000_000)
    rig.submit("late", 1000, 0, True)


# Behaviour: a cordon that lapses by the clock alone between two passes brings a walk of the
# whole queue, which places what the tick's walk of the whole queue places: the host the cordon
# kept out is offered again. Two rigs alike, a cordon of 10 s on `small` in each, a pass that
# walks the head, the clock 20 s on and a job submitted; one rig runs the poke's pass, the
# other the tick's. The poke's pass examines both jobs, and places what the tick's places. It
# catches a resumed walk that keeps the hosts the last walk was offered when the cordons the
# store holds lapse, which examines `late` alone.
def test_a_cordon_that_lapses_brings_the_whole_queue_back() raises:
    var rig = _Rig()
    var whole_rig = _Rig()
    _start(rig)
    _start(whole_rig)
    _assert_poked(rig, List[String](), "the head")
    assert_equal(len(whole_rig.tick()), 0)
    _late(rig)
    _late(whole_rig)
    var placed = rig.poked()
    _counts(rig.examined.take_examined(), [1, 2], "the whole queue walked again")
    assert_true(Bool(placed), "the pass was skipped")
    assert_true(same_ids(placed.value(), whole_rig.tick()), "placed apart from the tick's walk")


def _records(tables: Tables, names: List[String]) raises -> List[JobRecord]:
    """The queued job records of `names`, as `tables` hold them, in queue order."""
    for name in names:
        _ = share(tables, name)
    return tables.jobs.queued()


# Behaviour: which queues a walk may resume on (`Resume.matching`): the jobs it walked first,
# in order, with shapes behind them, on the same hosts, 1.999 s after it (how many it walked,
# with its end); not a queue missing one of them or holding them in another order, not one
# with a whole-host job behind them, not on other hosts, and not 2 s after it. It catches a
# resumed walk on a queue it never walked, and one a window or more after it.
def test_a_walk_resumes_only_on_the_queue_it_walked_with_shapes_behind_it() raises:
    var tables = Tables()
    var walked = _records(tables, _names("a-first", "b-second"))
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("h"), OpenHost())
    var end = WalkEnd[Walker].start(open.keys(), at(0))
    var resume = Resume[Walker](walked, open, end^)
    var now = _records(tables, _names("c-third"))
    var matched = resume.matching(open, at(1_999), now)
    assert_true(Bool(matched))
    assert_equal(matched.value().ahead, 2)
    var short = List[JobRecord]()
    short.append(now[0].copy())
    assert_false(Bool(resume.matching(open, at(1_999), short)))
    var swapped = List[JobRecord]()
    swapped.append(now[1].copy())
    swapped.append(now[0].copy())
    swapped.append(now[2].copy())
    assert_false(Bool(resume.matching(open, at(1_999), swapped)))
    var with_whole = now.copy()
    with_whole.append(whole(tables, "d-fourth"))
    assert_false(Bool(resume.matching(open, at(1_999), with_whole)))
    var other = OrderedMap[HostId, OpenHost]()
    other.insert(host("g"), OpenHost())
    assert_false(Bool(resume.matching(other, at(1_999), now)))
    assert_false(Bool(resume.matching(open, at(2_000), now)))


# Behaviour: a walk resumes only within the window of the walk of the whole queue it began
# from, and a resumed walk keeps that walk's time: a pass that walks the head at 0 s, a
# job submitted at 1.5 s (walked alone, from where the head's walk ended), one at 2.5 s (the
# whole queue walked again: the window is over, though the resumed walk ran 1 s before), and one
# at 3 s (walked alone again, from the walk at 2.5 s). It catches resumed walks one after
# another that hold the starts of a walk many windows old.
def test_a_walk_resumes_only_within_the_window_of_the_whole_walk_it_began_from() raises:
    var rig = _Rig()
    rig.submit("head", 8000, 0, False)
    _assert_poked(rig, List[String](), "head")
    var steps = List[Tuple[UInt64, String]]()
    steps.append((UInt64(1_500), String("late-1")))
    steps.append((UInt64(1_000), String("late-2")))
    steps.append((UInt64(500), String("late-3")))
    for step in steps:
        rig.clock.advance_ns(step[0] * 1_000_000)
        rig.submit(step[1], 7900, 0, True)
        _assert_poked(rig, List[String](), step[1])
    _counts(rig.examined.take_examined(), [1, 1, 3, 1], "the passes")


def main() raises:
    test_each_pass_after_a_submit_behind_a_waiting_head_walks_the_submitted_job_alone()
    test_room_freed_after_resumed_walks_brings_the_whole_queue_back_and_places_the_head()
    test_a_resumed_walk_places_what_a_walk_of_the_whole_queue_places()
    test_a_job_queued_ahead_or_one_that_needs_the_whole_host_brings_the_whole_queue_back()
    test_a_cordon_that_lapses_brings_the_whole_queue_back()
    test_a_walk_resumes_only_on_the_queue_it_walked_with_shapes_behind_it()
    test_a_walk_resumes_only_within_the_window_of_the_whole_walk_it_began_from()
    print("test_jobs_resume: PASS")
