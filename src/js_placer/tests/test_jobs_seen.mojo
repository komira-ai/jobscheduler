# =============================================================================
# test_jobs_seen.mojo: the pass after a heartbeat, which runs only when something it depends on changed, the count of the changes the registry makes to the engine, and the job tables a pass reads again only after a write of the job store. The job tables are on the in-memory fake, the placer on a clock that stands still.
#
# Covers js_placer/placer_seen.mojo, placer_passes.mojo (`place_jobs_if_changed`) and placer.mojo; the port of crates/js-sched-placer/src/jobs_seen_tests.rs.
#
# Differences from Rust:
#
#   - The rig (`Rig`, `Offered`, `Sink`, `reading`) is js_placer.testing_seen.
#   - `the_note_s_lock_takes_a_free_or_poisoned_mutex_and_never_waits_for_a_held_one`:
#     Rust's `lock_if_free` has no Mojo counterpart (a spin lock has no
#     poisoning and the test spawns threads). The behaviour it protects is that a
#     note takes the tables' lock when it is free, never waits for a held one, and
#     is not stopped by a lock a failed read held. The Mojo test asserts the
#     three on the lock `note_inserted` tries: a note is added when the lock is
#     free; a note while the lock is held (as a pass reading the tables holds it)
#     answers `False` at once and adds nothing; and the lock is free again after a
#     read of the tables raised while holding it, so the next note is added.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, Capacity, ClientName, JobState, Needs, NewJob, Placement
from js_placer import OpenHost
from js_placer.engine import Settings
from js_placer.placer_passes import place_jobs_with
from js_placer.placer_seen import note_inserted
from js_placer.testing import Tables, host, spec_of
from js_placer.testing_engine import candidate, settings, submit_needs, whole
from js_placer.testing_seen import Offered, Rig, reading, same_ids
from js_placer.testing_store import Read
from js_sched.ordered import OrderedMap, set_insert, set_remove
from js_sched.queue_status import Outcome
from js_types import HostId, JobId, JobNetwork, Resources
from js_types.sched.usage import NodeLoad
from js_whole import WholeNodeConfig
from js_wire import NetworkCeiling, PortRange


def _names(*names: String) -> List[String]:
    var out = List[String]()
    for name in names:
        out.append(name)
    return out^


def _has(reads: List[Read], wanted: Read) -> Bool:
    for item in reads:
        if item == wanted:
            return True
    return False


def _equal_ints(got: List[Int], expected: List[Int], label: String) raises:
    assert_equal(len(got), len(expected), label)
    for i in range(len(got)):
        assert_equal(got[i], expected[i], label)


def _fails(mut rig: Rig, offered: Offered) -> Bool:
    """Whether a pass over `offered` fails with an error."""
    try:
        _ = rig.beat(offered)
    except:
        return True
    return False


def _cores(millis: UInt64) raises -> Resources:
    return Resources.new(millis, UInt64(1) << 30, 0, Optional[String]())


# Behaviour: the first pass after a heartbeat runs, that one after it runs again when the
# first wrote (its placements), and that the next, with nothing changed, is skipped and reads
# nothing of the store; and that the count of skipped passes says so.
def test_a_pass_with_nothing_changed_since_the_last_is_skipped_and_reads_nothing() raises:
    var rig = Rig()
    var both = Offered.both()
    for id in _names("one", "two", "three"):
        rig.queue_whole_cores(id)
    rig.ran(both, _names("one", "two"))
    rig.ran(both, List[String]())
    rig.skipped(both)
    rig.skipped(both)
    assert_equal(rig.placer.passes_skipped(), UInt64(2))


# Behaviour: each pass that runs tells its metrics once how many queued jobs its tables
# hold, placed or not, and a skipped pass and one whose read failed tell nothing: three
# queued jobs of a host's every core on two hosts, a pass that examines three and places two,
# one that examines the one left, two skipped, a pass whose read fails, and one that examines
# the two then queued. It catches a pass that counts only what it placed, counts once per
# placement, or counts a pass that never examined the queue.
def test_each_pass_that_runs_tells_once_how_many_queued_jobs_it_examined() raises:
    var rig = Rig()
    var both = Offered.both()
    for id in _names("one", "two", "three"):
        rig.queue_whole_cores(id)
    rig.ran(both, _names("one", "two"))
    rig.ran(both, List[String]())
    rig.skipped(both)
    rig.skipped(both)
    _equal_ints(rig.sink.examined(), [3, 1], "after the first four")
    rig.queue_whole_cores("four")
    rig.cordon("c")
    rig.tables.store[].fail_read_after(0)
    assert_true(_fails(rig, both), "the read was to fail")
    _equal_ints(rig.sink.examined(), [3, 1], "after the failed read")
    rig.ran(both, List[String]())
    _equal_ints(rig.sink.examined(), [3, 1, 2], "after the pass that ran")


# Behaviour: each input of a pass brings the next pass after a heartbeat back, and with that
# input as it was again after it, the one after is skipped: a change of the job tables, the hosts
# open to jobs or what one of them offers, the hosts that said hello, the hosts a taint closes,
# the pool's whole-node settings, and what pass 2 told. A heartbeat with no reading changes
# nothing, and neither does one with a load reading alone.
def test_each_input_of_a_pass_brings_the_next_one_back() raises:
    var rig = Rig()
    var both = Offered.both()
    rig.queue_whole_cores("one")
    rig.queue_whole_cores("two")
    rig.queue_whole_cores("three")
    rig.ran(both, _names("one", "two"))
    rig.ran(both, List[String]())
    rig.skipped(both)

    # The pass that reads the new job writes its queue status, a write of its own that
    # changes nothing a placement reads: the next pass is skipped.
    rig.queue_whole_cores("four")
    rig.ran(both, List[String]())
    rig.skipped(both)

    rig.placer.heard(host("a"), Optional[NodeLoad]())
    rig.skipped(both)
    rig.placer.heard(host("a"), Optional[NodeLoad](reading(1)))
    rig.skipped(both)

    var changed = both.copy()
    _ = changed.open.remove(host("b"))
    rig.ran(changed, List[String]())
    rig.skipped(changed)
    var offered = changed.copy()
    var open_host = OpenHost()
    open_host.ceiling = NetworkCeiling(JobNetwork.Open, List[PortRange]())
    open_host.host_jobs = True
    offered.open.insert(host("b"), open_host^)
    rig.ran(offered, List[String]())
    rig.ran(both, List[String]())
    rig.skipped(both)

    var hello = both.copy()
    _ = set_remove(hello.hello, host("a"))
    rig.ran(hello, List[String]())
    var tainted = both.copy()
    _ = set_insert(tainted.tainted, host("c"))
    rig.ran(tainted, List[String]())
    rig.skipped(tainted)
    rig.ran(both, List[String]())
    var whole_node = both.copy()
    whole_node.whole = Optional[WholeNodeConfig](settings())
    rig.ran(whole_node, List[String]())
    rig.ran(both, List[String]())
    rig.skipped(both)

    var three = JobId.parse("three")
    var told = List[Tuple[JobId, Outcome]]()
    told.append((three^, Outcome.Launched(String("m-1"))))
    rig.placer.note_outcomes(told^)
    rig.ran(both, List[String]())
    rig.skipped(both)


# Behaviour: a pass whose read of the tables failed, or whose placement did not commit, is not
# taken as what the next pass after a heartbeat may skip on: the next one runs, and places the job
# whose commit failed. The read that fails is of the cordons, which a cordon placed since brings.
def test_a_pass_that_failed_a_read_or_a_write_is_run_again() raises:
    var rig = Rig()
    var both = Offered.both()
    rig.ran(both, List[String]())
    rig.skipped(both)
    rig.queue_whole_cores("one")
    rig.cordon("c")
    rig.tables.store[].fail_read_after(0)
    assert_true(_fails(rig, both), "the read was to fail")
    rig.tables.store[].fail_next()
    rig.ran(both, List[String]())
    assert_equal(rig.sink.failed(), 1, "the failed commit is counted")
    rig.ran(both, _names("one"))
    rig.ran(both, List[String]())
    rig.skipped(both)


# Behaviour: a pass whose read failed is not kept as what the next pass may skip on: a job is
# submitted and a host cordoned, the pass that sees the writes fails its read of the cordons, and
# the next pass, which finds the job store, the engine and the hosts as the failed pass found them
# (a failed read writes nothing), runs and places the job. Were the failed pass kept, the next
# would be skipped.
def test_a_pass_whose_read_failed_is_run_again_with_nothing_else_changed() raises:
    var rig = Rig()
    var both = Offered.both()
    rig.ran(both, List[String]())
    rig.skipped(both)
    rig.queue_whole_cores("one")
    rig.cordon("c")
    rig.tables.store[].fail_read_after(0)
    var written = rig.tables.jobs.written()
    assert_true(_fails(rig, both), "the read was to fail")
    assert_true(rig.tables.jobs.written() == written, "a failed read writes nothing")
    rig.ran(both, _names("one"))
    rig.ran(both, List[String]())
    rig.skipped(both)


# Behaviour: a pass reads the job tables again only after a write of the job store: a second
# pass with none between reads nothing, whether the tick's (which always runs) or one after a
# heartbeat with a reading (skipped); and that the rows read from one job store never stand for
# another's, though both stores are fresh and neither has written since it opened: the other's are
# read in full, not followed from the first's feed.
def test_the_tables_are_read_again_only_after_a_write_and_never_for_another_job_store() raises:
    var rig = Rig()
    var both = Offered.both()
    var first_placed = rig.tick(both)
    var first = rig.tables.store[].take_reads()
    _ = first_placed
    assert_true(_has(first, Read.scan("idx/job/queued/")), "the first pass read the queue")
    var again = rig.tick(both)
    assert_equal(len(again), 0)
    assert_equal(len(rig.tables.store[].take_reads()), 0)
    rig.placer.heard(host("a"), Optional[NodeLoad](reading(1)))
    assert_true(not Bool(rig.beat(both)))
    assert_equal(len(rig.tables.store[].take_reads()), 0)
    var other = Tables()
    _ = whole(other, "elsewhere")
    _ = submit_needs(other, "other", Needs.shape(_cores(1000)), 600)
    var placed = place_jobs_with(rig.placer, other.jobs, both.hosts(), rig.sink.copy(), rig.sink.copy())
    var reads = other.store[].take_reads()
    assert_true(same_ids(placed, [JobId.parse("other")]))
    assert_true(_has(reads, Read.scan("idx/job/queued/")), "the other store's queue was read in full")


# Behaviour: a job another server submits to the store they share is read by the next pass after
# a heartbeat, which is not skipped for it and places the job, and the tables a pass cached are
# read again for it. The first server has run its passes to rest (the next is skipped and reads
# nothing); a second server's job store over the same store submits a job; the first server's next
# pass runs and places it. It catches a pass that counts only its own server's writes, which leaves
# a job submitted elsewhere queued until something of this server's own changes.
def test_a_job_another_server_submitted_is_read_by_the_next_pass_and_placed() raises:
    var rig = Rig()
    var both = Offered.both()
    rig.queue_whole_cores("here")
    rig.ran(both, _names("here"))
    rig.ran(both, List[String]())
    rig.skipped(both)

    var other = rig.other_store()
    var there = NewJob(
        id=Optional[JobId](JobId.parse("there")),
        spec=spec_of(Needs.shape(_cores(8000)), 600),
        priority=0,
        client=Optional[ClientName](),
    )
    _ = other.insert_queued(there)
    rig.ran(both, _names("there"))
    var state = rig.tables.jobs.get_job(JobId.parse("there")).value().state
    assert_true(state == JobState.Placed)


# Behaviour: which calls of the registry count as changes of the engine: a hello and a removed
# host do; a heartbeat with no reading, and one with a load reading alone, do not.
def test_only_a_call_that_changes_the_engine_counts() raises:
    var rig = Rig()
    var before = rig.placer.engine_changes()
    rig.placer.heard(host("a"), Optional[NodeLoad]())
    assert_equal(rig.placer.engine_changes() - before, UInt64(0), "a heartbeat with no reading")
    before = rig.placer.engine_changes()
    rig.placer.heard(host("a"), Optional[NodeLoad](reading(1)))
    assert_equal(rig.placer.engine_changes() - before, UInt64(0), "a reading")
    before = rig.placer.engine_changes()
    rig.placer.host_up(host("c"), candidate("c", List[UInt64]()).shape)
    assert_equal(rig.placer.engine_changes() - before, UInt64(1), "a hello")
    before = rig.placer.engine_changes()
    rig.placer.host_gone(host("c"))
    assert_equal(rig.placer.engine_changes() - before, UInt64(1), "a removed host")


# Behaviour: a placement decided from a picture of the tables that another server has since
# changed does not book the host twice. Two servers share one job store; the first has read the
# tables with job `late` queued and nothing on host `a`, and the second then places job `early` (all
# 8 cores) on `a`. The first's pass, which is told by its own count of writes that nothing changed
# and so decides from that picture, tries to place `late` on `a` too: the host's live allocations,
# read in the placement's own transaction, leave no room (the host has 8 cores), so `late` stays
# queued and `a` books `early` alone. It catches a placement that does not check its host's
# capacity in its own transaction, which books `a` for 16 cores.
def test_a_placement_from_a_picture_another_server_changed_does_not_book_the_host() raises:
    var rig = Rig()
    var nowhere = Offered.both()
    nowhere.open = OrderedMap[HostId, OpenHost]()
    var only_a = Offered.both()
    _ = only_a.open.remove(host("b"))
    # The host's capacity: the 8 cores and the memory it was told of.
    var capacity = Capacity(
        cpu_millis=8000, memory_bytes=UInt64(8) << 30, disk_bytes=0, accelerators=0, open_files=Optional[UInt64]()
    )
    only_a.open.value_mut(only_a.open.index_of(host("a"))).capacity = Optional[Capacity](capacity^)
    rig.queue_whole_cores("late")
    # The first pass writes the job's queue status; the second reads the tables as they stand after
    # that write (from the store's feed) and is skipped, a queue status changing nothing a placement
    # reads, so what this server keeps is current.
    rig.ran(nowhere, List[String]())
    rig.skipped(nowhere)

    var other = rig.other_store()
    var early_new = NewJob(
        id=Optional[JobId](JobId.parse("early")),
        spec=spec_of(Needs.shape(_cores(8000)), 600),
        priority=0,
        client=Optional[ClientName](),
    )
    var early = other.insert_queued(early_new).record.copy()
    var booked = Booked.shape(8000, UInt64(1) << 30, 0, 0, 0)
    _ = other.place_claimed(early.id, host("a"), booked, Placement(), Optional[Capacity]())

    rig.ran(only_a, List[String]())
    var late = JobId.parse("late")
    assert_true(rig.tables.jobs.get_job(late).value().state == JobState.Queued, "the stale placement stood")
    var booking = rig.tables.jobs.booked_on(host("a"))
    assert_equal(booking.cpu_millis, UInt64(8000), "host a is booked beyond its cores")
    assert_equal(booking.allocations, UInt64(1), "host a is booked beyond its cores")
    # The next pass the poller brings is skipped (the failed claim wrote nothing); the tick's, which
    # runs whatever changed, reads the tables again and finds no room either.
    rig.skipped(only_a)
    var ticked = rig.tick(only_a)
    assert_equal(len(ticked), 0)
    assert_true(rig.tables.jobs.get_job(late).value().state == JobState.Queued, "late was placed with no room")
    assert_equal(rig.tables.jobs.booked_on(host("a")).allocations, UInt64(1))


# Behaviour: the three answers of the lock a note takes without waiting: a note finds the lock
# free and is added, one while the lock is held is not waited for (the answer is `False` at once, the
# tables as they were), and the lock a failed read held is free again, so a failed pass does not stop
# every note after it. It catches a note that waits for a held lock, and a lock a raising read leaves
# held. (The Rust test takes a mutex, and a mutex another thread holds and one a panic poisoned.)
def test_the_note_s_lock_takes_a_free_or_poisoned_mutex_and_never_waits_for_a_held_one() raises:
    var rig = Rig()
    var both = Offered.both()
    _ = rig.kept()
    var first = rig.submit("first", 64_000, 0)
    assert_true(note_inserted(rig.placer, first), "a free lock is taken")
    # A pass reading the tables holds the lock: the note answers at once and adds nothing.
    rig.placer.cell[].tables_lock.lock()
    var second = rig.submit("second", 64_000, 0)
    assert_false(note_inserted(rig.placer, second), "a held lock was waited for or taken")
    rig.placer.cell[].tables_lock.unlock()
    # A read that raises while it holds the lock lets it go.
    rig.cordon("c")
    rig.tables.store[].fail_read_after(0)
    var raised = False
    try:
        _ = rig.kept()
    except:
        raised = True
    assert_true(raised, "the read was to fail")
    assert_true(rig.placer.cell[].tables_lock.try_lock(), "a failed read left the lock held")
    rig.placer.cell[].tables_lock.unlock()
    _ = rig.kept()
    var third = rig.submit("third", 64_000, 0)
    assert_true(note_inserted(rig.placer, third), "the note after a failed read was added")
    _ = both


def main() raises:
    test_a_pass_with_nothing_changed_since_the_last_is_skipped_and_reads_nothing()
    test_each_pass_that_runs_tells_once_how_many_queued_jobs_it_examined()
    test_each_input_of_a_pass_brings_the_next_one_back()
    test_a_pass_that_failed_a_read_or_a_write_is_run_again()
    test_a_pass_whose_read_failed_is_run_again_with_nothing_else_changed()
    test_the_tables_are_read_again_only_after_a_write_and_never_for_another_job_store()
    test_a_job_another_server_submitted_is_read_by_the_next_pass_and_placed()
    test_only_a_call_that_changes_the_engine_counts()
    test_a_placement_from_a_picture_another_server_changed_does_not_book_the_host()
    test_the_note_s_lock_takes_a_free_or_poisoned_mutex_and_never_waits_for_a_held_one()
    print("test_jobs_seen: PASS")
