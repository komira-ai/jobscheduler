# =============================================================================
# test_seen.mojo: what a pass saw, the job tables it read and what it records on
# each queued job's queue status.
#
# Covers js_placer/seen.mojo, the data of crates/js-sched-placer/src/jobs_seen.rs
# (`Seen`, `Tables.apply`, `Kept`, `noted_only`, `cordons_from`, `Watched`) and of
# jobs_noted.rs (`Noted`).
#
# The port of the test the_pass_wrapper_passes_each_placement_on_as_it_was_told of
# jobs_seen_class_tests.rs. The other tests of jobs_seen_tests.rs,
# jobs_seen_class_tests.rs and jobs_seen_submit_tests.rs run passes of a `SchedPlacer`
# and are not ported here; the_note_s_lock_takes_a_free_or_poisoned_mutex_and_never_waits_for_a_held_one
# tests a mutex helper the Mojo placer does not have (its lock is a spin lock).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from js_jobs import AllocationRecord, Booked, JobClass, JobRecord, JobSpec, MarkRecord, Needs, TableChanges
from js_jobs._ordered import OrderedMap as JobMap
from js_placer import OpenHost
from js_placer.oldest import OldestQueued
from js_placer.pass_sinks import PassMetrics
from js_placer.seen import Applied, Kept, Noted, Seen, Tables, Watched, cordons_from, noted_only
from js_placer.testing import Tables as Rig
from js_placer.testing import host, spec_of, store
from js_sched.ordered import OrderedMap
from js_sched.queue_status import Outcome
from js_state import Revision
from js_types import HostId, JobId, QueueCode, Resources, Timestamp
from js_types.cordon import Cordon, CordonHolder
from js_whole import WholeNodeConfig


struct _Told(Movable):
    var plain: Int
    var classes: List[JobClass]
    var failed: Int

    def __init__(out self):
        self.plain = 0
        self.classes = List[JobClass]()
        self.failed = 0


struct _Sink(PassMetrics, Copyable, Movable):
    var told: ArcPointer[_Told]

    def __init__(out self):
        self.told = ArcPointer[_Told](_Told())

    def job_placed(self, waited_ns: UInt64):
        self.told[].plain += 1

    def job_placed_as(self, waited_ns: UInt64, class_: JobClass):
        self.told[].classes.append(class_)

    def store_write_failed(self):
        self.told[].failed += 1


# Behaviour: the wrapper a pass reports through passes each placement on to the metrics it wraps as it
# was told: without a class as such, and with one with that class. Catches a wrapper that drops either
# kind of call, or turns one into the other.
def test_the_pass_wrapper_passes_each_placement_on_as_it_was_told() raises:
    var sink = _Sink()
    var watched = Watched[_Sink](sink.copy())
    watched.job_placed(1_000_000_000)
    watched.job_placed_as(1_000_000_000, JobClass.PrCheck)
    assert_equal(sink.told[].plain, 1)
    assert_equal(len(sink.told[].classes), 1)
    assert_true(sink.told[].classes[0] == JobClass.PrCheck)


# Behaviour: the wrapper notes that a write failed and passes the failure on; the other tells pass
# through and tell nothing of a failure. Catches a failure that is not noted, one that is not passed on
# and a failure noted on a pass that had none.
def test_the_wrapper_notes_a_failed_write_and_passes_it_on() raises:
    var sink = _Sink()
    var watched = Watched[_Sink](sink.copy())
    assert_false(watched.failed())
    watched.jobs_examined(4)
    watched.refused(host("a"), "cpu")
    watched.queue_status_written()
    watched.oldest_queued(OldestQueued(1, False))
    assert_false(watched.failed())
    watched.store_write_failed()
    assert_true(watched.failed())
    assert_equal(sink.told[].failed, 1)
    var other = Watched[_Sink](sink.copy())
    assert_false(other.failed())


def _seen(tables: UInt64) raises -> Seen:
    var open = OrderedMap[HostId, OpenHost]()
    open.insert(host("a"), OpenHost())
    var hello = List[HostId]()
    hello.append(host("a"))
    return Seen(tables, 0, 0, open^, hello^, List[HostId](), Optional[WholeNodeConfig]())


# Behaviour: a pass saw the same as another only when every input is the same; `but_added` ignores
# the count of the tables alone. Catches an input left out of the comparison, and an added job that
# reads as a change of anything else.
def test_a_pass_saw_the_same_only_when_every_input_is_the_same() raises:
    assert_true(_seen(1) == _seen(1))
    assert_false(_seen(1) == _seen(2))
    assert_true(_seen(1).but_added(_seen(2)))
    var reshaped = _seen(2)
    reshaped.reshaped = 1
    assert_false(_seen(1).but_added(reshaped))
    var engine = _seen(2)
    engine.engine = 1
    assert_false(_seen(1).but_added(engine))
    var hello = _seen(2)
    _ = hello.hello.pop()
    assert_false(_seen(1).but_added(hello))
    assert_true(_seen(1) != hello)
    var tainted = _seen(1)
    tainted.tainted.append(host("a"))
    assert_true(tainted != _seen(1))
    var open = _seen(1)
    open.open.value_mut(0).host_jobs = True
    assert_true(open != _seen(1))
    var whole = _seen(1)
    whole.whole = Optional[WholeNodeConfig](WholeNodeConfig.dedicated(Optional[UInt64](2)))
    assert_true(whole != _seen(1))
    assert_true(whole == whole.copy())


def _spec() raises -> JobSpec:
    return spec_of(Needs.shape(Resources.new(1000, 1 << 30, 0, Optional[String]())), 600)


def _changes() -> TableChanges:
    return TableChanges(Revision(1))


# Behaviour: a job newly queued is put in the tables in queue order and counted as added, not as a
# change of anything else; a job gone from the queue, or changed other than in its queue status, is
# counted as reshaping. Catches an added job counted as a reshaping, one put out of order, and a
# change that goes uncounted.
def test_a_job_newly_queued_is_added_in_queue_order() raises:
    var rig = Rig()
    rig.set_ms(1)
    var first = rig.submit_with("j1", _spec())
    rig.set_ms(3)
    var second = rig.submit_with("j2", _spec())
    rig.set_ms(5)
    var third = rig.submit_with("j3", _spec())
    var tables = Tables()
    tables.queued.append(first.copy())
    tables.queued.append(third.copy())
    var changes = _changes()
    _ = changes.queued.insert(second.id.copy(), Optional[JobRecord](second.copy()))
    var applied = tables.apply(changes, Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(applied == Applied(True, False))
    assert_equal(len(tables.queued), 3)
    assert_equal(tables.queued[0].id, first.id)
    assert_equal(tables.queued[1].id, second.id)
    assert_equal(tables.queued[2].id, third.id)
    var gone = _changes()
    _ = gone.queued.insert(second.id.copy(), Optional[JobRecord]())
    var removed = tables.apply(gone, Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(removed == Applied(False, True))
    assert_equal(len(tables.queued), 2)
    var none = tables.apply(_changes(), Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(none == Applied())


# Behaviour: a queued job whose record changed in its queue status alone is kept in its new form and
# counts as no change; a change of its priority counts. Catches a queue note counted as a reshaping,
# which would walk the whole queue after every note, and a real change left uncounted.
def test_a_queue_note_alone_is_no_change_to_the_tables() raises:
    var rig = Rig()
    var job = rig.submit_with("j1", _spec())
    var tables = Tables()
    tables.queued.append(job.copy())
    var noted = job.copy()
    var holder = Noted()
    var notes = holder.waiting(job.id, Optional[Outcome](Outcome.Waiting(True)))
    assert_true(noted.queue.apply_all(notes, store(9)))
    assert_true(noted_only(job, noted))
    assert_true(noted_only(job, job))
    var changes = _changes()
    _ = changes.queued.insert(job.id.copy(), Optional[JobRecord](noted.copy()))
    var applied = tables.apply(changes, Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(applied == Applied())
    assert_true(tables.queued[0] == noted)
    var raised = job.copy()
    raised.priority = 5
    assert_false(noted_only(job, raised))
    var more = _changes()
    _ = more.queued.insert(job.id.copy(), Optional[JobRecord](raised.copy()))
    var changed = tables.apply(more, Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(changed == Applied(False, True))
    assert_equal(tables.queued[0].priority, Int32(5))


# Behaviour: the live allocations follow the feed in job order: an allocation told replaces the earlier
# one of its job or is put in its place, one told gone is taken out, and an allocation the feed tells
# unchanged counts as no change. Catches an allocation put out of order and a freed one kept.
def test_the_live_allocations_follow_the_feed_in_job_order() raises:
    var rig = Rig()
    var b = rig.hold("b", host("a"), Booked.shape(1000, 1 << 30, 0, 0, 0))
    var d = rig.hold("d", host("a"), Booked.shape(1000, 1 << 30, 0, 0, 0))
    var c = rig.hold("c", host("a"), Booked.shape(1000, 1 << 30, 0, 0, 0))
    var tables = Tables()
    tables.live.append(b.copy())
    tables.live.append(d.copy())
    var changes = _changes()
    _ = changes.live.insert(c.job.copy(), Optional[AllocationRecord](c.copy()))
    var applied = tables.apply(changes, Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(applied == Applied(False, True))
    assert_equal(len(tables.live), 3)
    assert_equal(tables.live[0].job, b.job)
    assert_equal(tables.live[1].job, c.job)
    assert_equal(tables.live[2].job, d.job)
    var same = _changes()
    _ = same.live.insert(c.job.copy(), Optional[AllocationRecord](c.copy()))
    assert_true(tables.apply(same, Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]]()) == Applied())
    var freed = _changes()
    _ = freed.live.insert(b.job.copy(), Optional[AllocationRecord]())
    _ = freed.live.insert(c.job.copy(), Optional[AllocationRecord]())
    var gone = tables.apply(freed, Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(gone == Applied(False, True))
    assert_equal(len(tables.live), 1)
    assert_equal(tables.live[0].job, d.job)


# Behaviour: marks and cordons read again replace the tables': marks that read the same change
# nothing and marks that differ count; cordons read again always count, as their lapse is the time
# left when they were read. Catches a mark read again that reshapes with no change, and a cordon
# read again that goes uncounted.
def test_marks_and_cordons_read_again_replace_those_the_tables_hold() raises:
    var rig = Rig()
    var job = rig.submit_with("j1", _spec())
    var mark = MarkRecord.new(job.id.copy(), host("a"), store(1), store(2))
    var tables = Tables()
    tables.marks.append(mark.copy())
    var same = List[MarkRecord]()
    same.append(mark.copy())
    var applied = tables.apply(_changes(), Optional[List[MarkRecord]](same^), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(applied == Applied())
    var other = List[MarkRecord]()
    other.append(MarkRecord.new(job.id.copy(), host("b"), store(1), store(2)))
    var moved = tables.apply(_changes(), Optional[List[MarkRecord]](other^), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(moved == Applied(False, True))
    assert_equal(tables.marks[0].host, host("b"))
    var emptied = tables.apply(_changes(), Optional[List[MarkRecord]](List[MarkRecord]()), Optional[OrderedMap[HostId, Timestamp]]())
    assert_true(emptied == Applied(False, True))
    assert_equal(len(tables.marks), 0)
    var cordons = OrderedMap[HostId, Timestamp]()
    cordons.insert(host("a"), Timestamp.from_millis(5_000))
    var read = tables.apply(_changes(), Optional[List[MarkRecord]](), Optional[OrderedMap[HostId, Timestamp]](cordons^))
    assert_true(read == Applied(False, True))
    assert_equal(tables.cordons.get(host("a")).value().millis(), UInt64(5_000))


# Behaviour: a cordon lapses at the time the pass read it plus what it had left. Catches the time left
# read as a time of day.
def test_a_cordon_lapses_at_the_time_read_plus_what_it_had_left() raises:
    var held = JobMap[HostId, Cordon[UInt64]]()
    _ = held.insert(host("a"), Cordon[UInt64](until=2_000_000_000, holder=Optional[CordonHolder]()))
    var lapses = cordons_from(held, Timestamp.from_millis(1_000))
    assert_equal(len(lapses), 1)
    assert_equal(lapses.get(host("a")).value().millis(), UInt64(3_000))


# Behaviour: tables kept after a read hold what they were given and where the store stood; a copy that is
# made mutable no longer shares what a pass holding the old handle sees. Catches a change that reaches
# the tables a pass holds.
def test_kept_tables_are_copied_before_they_change() raises:
    var rig = Rig()
    var job = rig.submit_with("j1", _spec())
    var tables = Tables()
    tables.queued.append(job.copy())
    var kept = Kept(rig.jobs.written(), Optional[Revision](Revision(4)), tables^, False)
    var held = kept.tables.copy()
    kept.make_mut()
    kept.tables[].queued.clear()
    assert_equal(len(held[].queued), 1)
    assert_equal(len(kept.tables[].queued), 0)
    assert_equal(kept.head.value(), Revision(4))
    assert_false(kept.added)


# Behaviour: what pass 2 told of a job is the first of its notes and the pass's own outcome the last,
# the notes are decided against the code the job showed, a told outcome is taken once, and what was
# taken is given back when its write did not land. Catches a note taken twice and one lost with its
# write.
def test_the_notes_of_a_job_are_what_pass_two_told_then_the_pass_own_outcome() raises:
    var noted = Noted()
    var job = JobId.parse("j1")
    var wait = noted.waiting(job, Optional[Outcome](Outcome.Waiting(True)))
    assert_equal(len(wait), 1)
    assert_true(wait[0].code != QueueCode.Unspecified)
    var told = List[Outcome]()
    told.append(Outcome.Waiting(False))
    noted.outcomes.insert(job.copy(), told^)
    var placed = noted.placed(job, host("a"))
    assert_equal(len(placed), 2)
    assert_equal(len(noted.outcomes), 0)
    assert_equal(len(noted.taken.get(job).value()), 1)
    noted.unwritten(job)
    assert_equal(len(noted.outcomes.get(job).value()), 1)
    assert_false(Bool(noted.taken.get(job)))
    noted.unwritten(job)
    assert_equal(len(noted.outcomes.get(job).value()), 0)
    noted.codes.insert(job.copy(), QueueCode.WaitingForMachine)
    var explained = noted.waiting(job, Optional[Outcome](Outcome.Waiting(False)))
    assert_equal(len(explained), 0)
    var none = noted.waiting(JobId.parse("j2"), Optional[Outcome]())
    assert_equal(len(none), 0)


def main() raises:
    test_the_pass_wrapper_passes_each_placement_on_as_it_was_told()
    test_the_wrapper_notes_a_failed_write_and_passes_it_on()
    test_a_pass_saw_the_same_only_when_every_input_is_the_same()
    test_a_job_newly_queued_is_added_in_queue_order()
    test_a_queue_note_alone_is_no_change_to_the_tables()
    test_the_live_allocations_follow_the_feed_in_job_order()
    test_marks_and_cordons_read_again_replace_those_the_tables_hold()
    test_a_cordon_lapses_at_the_time_read_plus_what_it_had_left()
    test_kept_tables_are_copied_before_they_change()
    test_the_notes_of_a_job_are_what_pass_two_told_then_the_pass_own_outcome()
    print("test_seen: PASS")
