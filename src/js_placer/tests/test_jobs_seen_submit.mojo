# =============================================================================
# test_jobs_seen_submit.mojo: a job a submit of this server just recorded, added to the job tables the last pass read (`note_inserted`) when its commit is the only write of the job store since: the next pass then reads none of the four tables. The reads are counted on the in-memory fake (`TestStore.take_reads`), and where each pass took the tables from is what the pass tells its metrics (`TablesFrom`).
#
# Covers js_placer/placer_seen.mojo (`note_inserted`, `tables_of`, `follow`); the port of crates/js-sched-placer/src/jobs_seen_submit_tests.rs.
#
# Differences from Rust:
#
#   - The rig is js_placer.testing_seen; `Rig.tick`, `submit`, `submit_on`, `kept`, `taken` and `table_reads` are Rust's methods of the same names.
#   - `a_job_the_read_already_holds_is_held_once` puts the kept tables in `PlacerCell.tables` (Rust's `placer.tables`).
#   - `a_note_made_while_a_pass_reads_the_tables_is_skipped_at_once_and_the_job_is_placed`: the Rust test holds a pass on a gate of the store on one thread and notes the submit on another. Mojo has no gate to block a pass on, and the test runs no thread, so it is two parts: (a) the pass's lock held by the test (a pass reading the tables holds it): the note answers `False` at once, which a note that waited would never do on one thread, and adds nothing; (b) a job another server records while the pass reads (`TestStore.submit_before_next_scan`, before the scan of the queued jobs or of the cordons) is placed all the same, by that pass when its read of the queue came after the commit, else by the next pass, with the tables read in full by the first and followed from the feed by the next.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import Booked, ClientName, EndReason, JobRecord, JobState, MarkRecord, MOST_TABLE_CHANGES, Needs, NewJob
from js_placer.pass_sinks import TablesFrom
from js_placer.placer_seen import note_inserted
from js_placer.seen import Kept, Tables as KeptTables
from js_placer.testing import host, spec_of
from js_placer.testing_engine import whole
from js_placer.testing_seen import Offered, Rig, same_ids
from js_placer.testing_store import Read
from js_state import Cond, Revision, Txn
from js_types import JobId, Resources
from js_types.cordon import Asker

comptime _NEVER: UInt64 = 64_000
comptime _LEASE_NS: UInt64 = 600_000_000_000


def _id(text: String) raises -> JobId:
    return JobId.parse(text)


def _ids(*names: String) raises -> List[JobId]:
    var out = List[JobId]()
    for name in names:
        out.append(JobId.parse(name))
    return out^


def _from_is(got: List[TablesFrom], expected: List[TablesFrom], label: String) raises:
    assert_equal(len(got), len(expected), label + ": " + String(len(got)) + " sources")
    for i in range(len(got)):
        assert_true(got[i] == expected[i], label + ": source " + String(i))


def _jobs_eq(a: List[JobRecord], b: List[JobRecord]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _one_core() -> Booked:
    return Booked.shape(1000, UInt64(1) << 30, 0, 0, 0)


def _holds_what_a_read_gives(rig: Rig, tables: KeptTables) raises:
    """Asserts that `tables` hold what a read of the four tables gives now: the queued jobs, the live allocations and the marks as read, and a cordon for each host the store holds one for."""
    assert_true(_jobs_eq(tables.queued, rig.tables.jobs.queued()), "the queued jobs")
    var live = rig.tables.jobs.live_allocations()
    assert_equal(len(tables.live), len(live), "the live allocations")
    for i in range(len(live)):
        assert_true(tables.live[i] == live[i], "the live allocations")
    var marks = rig.tables.jobs.marks()
    assert_equal(len(tables.marks), len(marks), "the marks")
    for i in range(len(marks)):
        assert_true(tables.marks[i] == marks[i], "the marks")
    var cordoned = rig.tables.jobs.cordons()
    assert_equal(len(tables.cordons), len(cordoned), "the cordons")
    for i in range(len(cordoned)):
        assert_true(tables.cordons.key_at(i) == cordoned.key_at(i), "the cordons")


# Behaviour: the change itself: a pass has read the tables with an empty queue and written
# nothing; a submit records a job, which is added to the tables kept; the next pass places
# it and reads none of the four tables, telling its metrics it took them as kept with a
# submit's job added. A pass after the placement, the pass's own write, brings them up to
# date from the store's feed.
# It catches a submit whose job is not added (the pass reads all four tables again) and a
# pass that misses the job added (it places nothing).
def test_a_submit_into_an_empty_queue_is_placed_with_no_read_of_the_tables() raises:
    var rig = Rig()
    var both = Offered.both()
    assert_equal(len(rig.tick(both)), 0)
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Store], "the first pass")
    var fresh = rig.submit("fresh", 1000, 0)
    _ = rig.table_reads()
    assert_true(note_inserted(rig.placer, fresh), "the job was not added")
    assert_true(same_ids(rig.tick(both), _ids("fresh")))
    assert_equal(len(rig.table_reads()), 0, "the pass read the tables again")
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Submitted], "the pass that places it")
    assert_equal(len(rig.tick(both)), 0)
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Changed], "after the placement's write")
    assert_equal(len(rig.table_reads()), 0, "the feed told the placement")
    assert_equal(len(rig.tick(both)), 0)
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Kept], "with no write since")


# Behaviour: the tables with a submit's job added are exactly those a read would give: the
# job in queue order (after a job of a higher priority, after one of its priority submitted
# at the same time with a lower id, before one of a lower priority), and the record as the
# store decodes it. It catches a job appended at the end of the queue, and a record that
# differs from the stored row.
def test_the_tables_with_a_job_added_are_those_a_read_gives() raises:
    var rig = Rig()
    _ = rig.submit("first", _NEVER, 1)
    _ = rig.submit("alpha", _NEVER, 0)
    _ = rig.submit("last", _NEVER, -1)
    _ = rig.kept()
    var middle = rig.submit("middle", _NEVER, 0)
    assert_true(note_inserted(rig.placer, middle))
    var added = rig.kept()
    var read = rig.tables.jobs.queued()
    assert_true(_jobs_eq(added.queued, read))
    var order = List[String]()
    for job in added.queued:
        order.append(String(job.id.as_str()))
    assert_equal(len(order), 4)
    assert_equal(order[0], "first")
    assert_equal(order[1], "alpha")
    assert_equal(order[2], "middle")
    assert_equal(order[3], "last")
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Store, TablesFrom.Submitted], "the reads")


# Behaviour: a write of the job store between the read of the tables and a submit's commit
# keeps the job from being added, whether it is a write of this server (another job queued)
# or of another server over the same store: the next pass brings the tables up to date from
# the store's feed, reading none of the four, and places both jobs. It catches tables kept
# past a write that is not the submit's, which would leave the other job out of the pass
# (and, for a placement, its booking).
def test_a_write_between_the_read_and_the_submit_brings_the_read_back() raises:
    for elsewhere in [False, True]:
        var rig = Rig()
        var both = Offered.both()
        assert_equal(len(rig.tick(both)), 0)
        if elsewhere:
            _ = rig.submit_on(rig.other_store(), "between", 1000, 0)
        else:
            _ = rig.submit("between", 1000, 0)
        var fresh = rig.submit("fresh", 1000, 0)
        assert_false(note_inserted(rig.placer, fresh), "elsewhere: " + String(elsewhere))
        _ = rig.table_reads()
        assert_true(same_ids(rig.tick(both), _ids("between", "fresh")))
        assert_equal(len(rig.table_reads()), 0, String(elsewhere))
        _from_is(rig.sink.take_tables_from(), [TablesFrom.Store, TablesFrom.Changed], "the reads")


# Behaviour: a write after a submit's job was added brings the tables up to date too: the
# kept tables, at the reading just after the submit's commit, no longer match, so the pass
# follows the store's feed (which tells the added job again, and the later one) and places
# both jobs, each once. It catches kept tables that stop judging later writes once a job was
# added to them.
def test_a_write_after_a_job_was_added_brings_the_read_back() raises:
    var rig = Rig()
    var both = Offered.both()
    assert_equal(len(rig.tick(both)), 0)
    var fresh = rig.submit("fresh", 1000, 0)
    assert_true(note_inserted(rig.placer, fresh))
    _ = rig.submit("later", 1000, 0)
    _ = rig.table_reads()
    assert_true(same_ids(rig.tick(both), _ids("fresh", "later")))
    assert_equal(len(rig.table_reads()), 0)
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Store, TablesFrom.Changed], "the reads")


# Behaviour: two submits in a row are both added, the second to the tables the first left,
# and the pass places both reading no table. It catches a second job judged against the
# reading before the first, which is never added.
def test_two_submits_in_a_row_are_both_added() raises:
    var rig = Rig()
    var both = Offered.both()
    assert_equal(len(rig.tick(both)), 0)
    for name in ["one", "two"]:
        var inserted = rig.submit(name, 1000, 0)
        assert_true(note_inserted(rig.placer, inserted), name)
    _ = rig.table_reads()
    assert_true(same_ids(rig.tick(both), _ids("one", "two")))
    assert_equal(len(rig.table_reads()), 0)
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Store, TablesFrom.Submitted], "the reads")


# Behaviour: the boundaries where nothing is added: a submit before any pass read the tables,
# and a retry that recorded nothing (the job was already queued). Neither changes the kept
# tables: the pass after the retry takes them as kept, with no job added twice.
def test_a_submit_before_any_read_or_a_retry_adds_nothing() raises:
    var rig = Rig()
    var first = rig.submit("queued", _NEVER, 0)
    assert_false(note_inserted(rig.placer, first), "no tables were read yet")
    _ = rig.kept()
    var again = rig.submit("queued", _NEVER, 0)
    assert_false(again.created)
    assert_false(note_inserted(rig.placer, again), "a retry recorded nothing")
    var kept = rig.kept()
    assert_true(_jobs_eq(kept.queued, rig.tables.jobs.queued()))
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Store, TablesFrom.Kept], "the reads")


# Behaviour: a job the tables already hold is held once: the pass read where the writes
# stood before the submit's commit and the tables after it (the reads are not one snapshot),
# so the job is in them when the submit adds it. It catches a job added twice, which a pass
# would try to place twice. Tables kept with no head of the store to follow are read in full
# after the next write.
def test_a_job_the_read_already_holds_is_held_once() raises:
    var rig = Rig()
    var at = rig.tables.jobs.written()
    var fresh = rig.submit("fresh", _NEVER, 0)
    var tables = KeptTables()
    tables.queued = rig.tables.jobs.queued()
    rig.placer.cell[].tables = Optional[Kept](Kept(at^, Optional[Revision](), tables^, False))
    assert_true(note_inserted(rig.placer, fresh))
    var added = rig.kept()
    assert_true(_jobs_eq(added.queued, rig.tables.jobs.queued()))
    assert_equal(len(added.queued), 1)
    # Those tables follow no head of the store: after the next write they are read in full.
    _ = rig.submit("unfollowed", _NEVER, 0)
    var read = rig.kept()
    assert_true(_jobs_eq(read.queued, rig.tables.jobs.queued()))
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Submitted, TablesFrom.Store], "the reads")


# Behaviour: the change itself: tables read once and then brought up to date from the store's
# feed, through submits at three priorities, a placement and the free of another, a cancel, a
# whole-host job's mark and a cordon, hold what a read of the four tables gives, and only the
# marks and the cordons were read again, once each, after a mark or a cordon changed. It
# catches tables followed from the feed that miss a job that entered or left the queue, keep a
# freed allocation's room, or keep a mark or a cordon past its change.
def test_the_tables_followed_from_the_feed_are_those_a_read_gives() raises:
    var rig = Rig()
    _ = rig.submit("placed", _NEVER, 0)
    _ = rig.submit("freed", _NEVER, 0)
    _ = rig.tables.jobs.place(_id("freed"), host("a"), _one_core())
    _ = rig.taken()
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Store], "the first read")
    _ = rig.table_reads()

    _ = rig.submit("low", _NEVER, -1)
    _ = rig.submit("high", _NEVER, 2)
    _ = rig.submit("cancelled", _NEVER, 0)
    _ = rig.tables.jobs.request_cancel(_id("cancelled"))
    _ = rig.tables.jobs.place(_id("placed"), host("b"), _one_core())
    _ = rig.tables.jobs.free(_id("freed"), EndReason.Exited)
    var followed = rig.taken()[0].copy()
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Changed], "the second read")
    assert_equal(len(rig.table_reads()), 0, "no table was read again")
    _holds_what_a_read_gives(rig, followed)
    assert_equal(len(followed.queued), 2)
    assert_equal(String(followed.queued[0].id.as_str()), "high")
    assert_equal(String(followed.queued[1].id.as_str()), "low")

    var queued_whole = whole(rig.tables, "whole")
    var at = rig.tables.jobs.now()
    var mark = MarkRecord.new(queued_whole.id.copy(), host("a"), at, at)
    rig.tables.jobs.put_mark(mark^)
    _ = rig.tables.jobs.cordon_host(host("b"), _LEASE_NS, Asker.Unnamed())
    _ = rig.table_reads()
    var again = rig.taken()[0].copy()
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Changed], "the third read")
    var reads = rig.table_reads()
    assert_equal(len(reads), 2, "the marks and the cordons, read again")
    assert_true(reads[0] == Read.scan("mark/"))
    assert_true(reads[1] == Read.scan("cordon/"))
    _holds_what_a_read_gives(rig, again)


# Behaviour: what counts as a change of the tables, which brings back a pass after a heartbeat:
# a commit that changes no row the tables hold (a host's node row, a duty's row, a placed
# job's move to starting) is followed from the feed and counts none, and a queued job's write
# counts one; the tables kept with no commit since count none either. It catches a pass after
# every heartbeat of a busy farm, whose running jobs' rows change all the time, and a pass
# skipped after a queued job changed.
def test_a_commit_that_changes_no_row_the_tables_hold_counts_no_change() raises:
    var rig = Rig()
    _ = rig.submit("running", _NEVER, 0)
    _ = rig.tables.jobs.place(_id("running"), host("a"), _one_core())
    var read = rig.taken()[1]
    var node = Txn().put("node/a", String("row"), Cond.any())
    _ = rig.tables.store[].txn(node^)
    _ = rig.tables.jobs.claim_duty("job-pass", UInt64(5) * 1_000_000_000)
    _ = rig.tables.jobs.transition(_id("running"), JobState.Placed, JobState.Starting)
    var quiet = rig.taken()[1]
    assert_equal(quiet, read, "no row the tables hold changed")
    var kept = rig.taken()[1]
    assert_equal(kept, read, "nothing was written")
    _from_is(
        rig.sink.take_tables_from(),
        [TablesFrom.Store, TablesFrom.Changed, TablesFrom.Kept],
        "the reads",
    )
    _ = rig.submit("queued", _NEVER, 0)
    var changed = rig.taken()[1]
    assert_equal(changed, read + 1, "a queued job's write")


# Behaviour: where the store's feed cannot tell what changed (it was trimmed past the head
# the tables follow), the four tables are read in full, and hold the job submitted since. It
# catches tables followed over a gap in the feed, which would miss what the gap held.
def test_where_the_feed_cannot_tell_the_tables_are_read_in_full() raises:
    var rig = Rig()
    var both = Offered.both()
    assert_equal(len(rig.tick(both)), 0)
    _ = rig.submit("after-the-gap", 1000, 0)
    var head = rig.tables.jobs.feed_head().value()
    _ = rig.tables.store[].trim_feed(head)
    _ = rig.table_reads()
    assert_true(same_ids(rig.tick(both), _ids("after-the-gap")))
    assert_equal(len(rig.table_reads()), 4)
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Store, TablesFrom.Store], "the reads")


# Behaviour: a pass whose follow of the store's feed fails a read (of the cordons, after a
# cordon changed) keeps nothing: the error is answered, and the next take reads the four
# tables in full. It catches tables kept half brought up to date.
def test_a_failed_read_while_following_the_feed_keeps_nothing() raises:
    var rig = Rig()
    _ = rig.taken()
    _ = rig.tables.jobs.cordon_host(host("c"), _LEASE_NS, Asker.Unnamed())
    rig.tables.store[].fail_read_after(0)
    var raised = False
    try:
        _ = rig.taken()
    except:
        raised = True
    assert_true(raised, "the read was to fail")
    assert_false(Bool(rig.placer.cell[].tables), "kept nothing")
    _ = rig.table_reads()
    _ = rig.taken()
    assert_equal(len(rig.table_reads()), 4)
    _from_is(rig.sink.take_tables_from(), [TablesFrom.Store, TablesFrom.Store], "the reads")


# Behaviour: tables kept while only the hosts' node rows are written follow the store's head
# as it moves: after more node rows than one bringing up to date may read, taken a few hundred
# at a time with the tables taken between (as heartbeats come between passes), a submit is
# still taken from the feed, not by reading the tables in full. It catches kept tables whose
# head stays where they were read, which after a quiet spell of heartbeats read the whole
# queue again for the next change.
def test_kept_tables_follow_the_head_past_the_hosts_node_rows() raises:
    var rig = Rig()
    _ = rig.taken()
    var batches = MOST_TABLE_CHANGES // 400 + 1
    for batch in range(batches):
        var txn = Txn()
        for n in range(400):
            txn = txn^.put("node/host-" + String(batch) + "-" + String(n), String("row"), Cond.any())
        _ = rig.tables.store[].txn(txn^)
        _ = rig.taken()
    _ = rig.submit("after-the-beats", 1000, 0)
    _ = rig.table_reads()
    var followed = rig.taken()[0].copy()
    assert_equal(len(rig.table_reads()), 0, "the tables were read in full")
    assert_equal(len(followed.queued), 1)
    var expected = List[TablesFrom]()
    expected.append(TablesFrom.Store)
    for _ in range(batches):
        expected.append(TablesFrom.Kept)
    expected.append(TablesFrom.Changed)
    _from_is(rig.sink.take_tables_from(), expected, "the reads")


def _job_named(name: String, millis: UInt64) raises -> NewJob:
    var cores = Resources.new(millis, UInt64(1) << 30, 0, Optional[String]())
    return NewJob(
        id=Optional[JobId](JobId.parse(name)),
        spec=spec_of(Needs.shape(cores^), 600),
        priority=0,
        client=Optional[ClientName](),
    )


# Behaviour: a submit's note made while a pass reads the four tables again answers `False` at
# once and adds nothing; the job is placed all the same, by the held pass when its read of the
# queue came after the commit, else by the next pass, which reads the tables from the store as the
# submit's write makes it. Before, the note waited on the pass for the whole read, and the submit
# that made it answered only then. It catches a note that waits for a pass, and a job left out
# once its note was skipped.
def test_a_note_made_while_a_pass_reads_the_tables_is_skipped_at_once_and_the_job_is_placed() raises:
    # (a) A pass reading the tables holds their lock: the note never waits for it.
    var held = Rig()
    _ = held.kept()
    held.placer.cell[].tables_lock.lock()
    var inserted = held.submit("fresh", 1000, 0)
    assert_false(note_inserted(held.placer, inserted), "the note waited for the pass or took the tables")
    held.placer.cell[].tables_lock.unlock()
    # (b) A job recorded while a pass reads is placed by that pass or the next.
    var gates = List[String]()
    gates.append("idx/job/queued/")
    gates.append("cordon/")
    for gate in gates:
        var held_places = gate == "idx/job/queued/"
        var rig = Rig()
        var both = Offered.both()
        assert_equal(len(rig.tick(both)), 0)
        # A write since that read, so the next pass reads the tables again; it never fits.
        _ = rig.submit("never", _NEVER, 0)
        # The feed trimmed past that write, so the next pass reads the four tables in full
        # rather than taking the write from the feed.
        var head = rig.tables.jobs.feed_head().value()
        _ = rig.tables.store[].trim_feed(head)
        rig.tables.store[].submit_before_next_scan(gate, _job_named("fresh", 1000))
        var held_pass = rig.tick(both)
        assert_true(Bool(rig.tables.store[].take_submitted()), gate + ": the job was recorded during the pass")
        assert_equal(same_ids(held_pass, _ids("fresh")), held_places, gate + ": the held pass")
        var next = rig.tick(both)
        assert_equal(same_ids(next, _ids("fresh")), not held_places, gate + ": the next pass")
        var expected = List[TablesFrom]()
        expected.append(TablesFrom.Store)
        expected.append(TablesFrom.Store)
        expected.append(TablesFrom.Changed)
        _from_is(rig.sink.take_tables_from(), expected, gate + ": nothing was added")
        assert_equal(len(rig.tables.jobs.queued()), 1, gate)


def main() raises:
    test_a_submit_into_an_empty_queue_is_placed_with_no_read_of_the_tables()
    test_the_tables_with_a_job_added_are_those_a_read_gives()
    test_a_write_between_the_read_and_the_submit_brings_the_read_back()
    test_a_write_after_a_job_was_added_brings_the_read_back()
    test_two_submits_in_a_row_are_both_added()
    test_a_submit_before_any_read_or_a_retry_adds_nothing()
    test_a_job_the_read_already_holds_is_held_once()
    test_the_tables_followed_from_the_feed_are_those_a_read_gives()
    test_a_commit_that_changes_no_row_the_tables_hold_counts_no_change()
    test_where_the_feed_cannot_tell_the_tables_are_read_in_full()
    test_a_failed_read_while_following_the_feed_keeps_nothing()
    test_kept_tables_follow_the_head_past_the_hosts_node_rows()
    test_a_note_made_while_a_pass_reads_the_tables_is_skipped_at_once_and_the_job_is_placed()
    print("test_jobs_seen_submit: PASS")
