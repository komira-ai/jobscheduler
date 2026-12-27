# =============================================================================
# test_store_written.mojo: `Written`, where a job store's writes of the job
# tables stood when it was asked, and `Step`, what one commit moved them by.
#
# The ported tests of the `tests` module of crates/js-jobs/src/store/written.rs,
# under their Rust names, on a `_Core` over the in-memory fake.
#
# Deferred (it needs the suite's `Interfere` hooks, which this package's tests
# cannot import; it is in the `js_jobs_suite` package):
#   - a_head_that_cannot_be_read_fails_the_reading_with_the_stores_error
#     (`fail_with` and `fail_next_head`).
#
# Differences from the Rust code:
#   - The job store is a `_Core`, and each `JobStore` method the Rust test
#     calls is the free function of its topic module (`insert_queued`,
#     `hello_node`, `write_stepped`, `written`).
#   - Rust's `Written { head: None, ..before }` and `Step { revision, rows,
#     ..step }` are built field by field.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, Revision, Store, Txn
from js_types import HostId, JobId
from js_wire import Phase

from js_jobs._ordered import OrderedMap
from js_jobs.codec.fixtures import full_spec
from js_jobs.ids import RandomIds
from js_jobs.node import NodeHello
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.jobs import NewJob
from js_jobs.store.jobs_insert import insert_queued
from js_jobs.store.nodes import hello_node
from js_jobs.store.written import FEED_PAGE, Step, Written
from js_jobs.store.written_write import write_stepped, written

comptime Core = _Core[Fake, RandomIds]


def _opened() -> Core:
    """A core over the in-memory fake."""
    var fake = ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE))
    return Core(fake^, RandomIds(), SCHEMA_VERSION)


def _second(core: Core) -> Core:
    """Another job store over the same store (another server)."""
    return Core(core.store.copy(), RandomIds(), SCHEMA_VERSION)


def _job(id: Optional[String]) raises -> NewJob:
    """A job to queue, with the id `id` or none (the store mints one)."""
    var named = Optional[JobId]()
    if id:
        named = Optional[JobId](JobId.parse(id.value()))
    return NewJob(id=named^, spec=full_spec(), priority=0, client=None)


def _recorded(core: Core, var job: NewJob) raises -> Step:
    """The step of the commit that recorded `job` in `core`."""
    var inserted = insert_queued(core, job^)
    assert_true(
        Bool(inserted.step),
        "a call that records the job gives its step",
    )
    return inserted.step.value().copy()


def _reading(core: Core) raises -> Written:
    return written(core)


def test_a_step_follows_the_reading_just_before_its_commit_and_answers_the_one_after() raises:
    """The step of the commit that recorded a job, with an id or a minted one,
    follows the reading taken just before it and answers exactly the reading
    taken just after it, and follows no reading taken after it. Catches a step
    that names the wrong head or the wrong count of writes: a placer would then
    add a job to tables that missed another write, or never add it."""
    var core = _opened()
    var ids = List[Optional[String]]()
    ids.append(Optional[String]("named"))
    ids.append(Optional[String]())
    for i in range(len(ids)):
        var before = _reading(core)
        var step = _recorded(core, _job(ids[i].copy()))
        var after = _reading(core)
        assert_true(before != after, "the commit moved the reading")
        var followed = step.after(before)
        assert_true(Bool(followed), "the step follows the reading before it")
        assert_true(followed.value() == after, "and answers the one after")
        assert_false(Bool(step.after(after)), "and follows no later reading")


def test_readings_tell_whether_they_are_of_the_same_job_store() raises:
    """Two readings of one job store are of the same job store, before and
    after a write, and a reading of another job store over the same store is
    not. Catches a reader that follows tables read from one job store with
    another's changes."""
    var core = _opened()
    var other = _second(core)
    var before = _reading(core)
    _ = _recorded(core, _job(Optional[String]("written")))
    assert_true(before.same_job_store(_reading(core)))
    assert_false(before.same_job_store(_reading(other)))


def test_a_step_follows_no_reading_with_another_commit_between() raises:
    """A step follows no reading with another commit between it and the step's:
    one of another job store over the same store (another server), or one of
    the same job store (another call of this server). Catches a step judged by
    the write count alone, which misses another server's commit, or by the head
    alone, which a store that tells none cannot judge."""
    var core = _opened()
    var other = _second(core)
    var before = _reading(core)
    _ = insert_queued(other, _job(Optional[String]("there")))
    var step = _recorded(core, _job(Optional[String]("here")))
    assert_false(
        Bool(step.after(before)), "another server's commit came between"
    )
    before = _reading(core)
    _ = _recorded(core, _job(Optional[String]("first")))
    step = _recorded(core, _job(Optional[String]("second")))
    assert_false(
        Bool(step.after(before)), "a commit of this job store came between"
    )


def test_a_retry_that_records_nothing_gives_no_step() raises:
    """A call that records no job, a retry of a job already recorded, gives no
    step: it committed nothing that could be added to tables read before it."""
    var core = _opened()
    _ = _recorded(core, _job(Optional[String]("once")))
    var again = insert_queued(core, _job(Optional[String]("once")))
    assert_false(again.created)
    assert_false(Bool(again.step))


def test_a_step_of_a_delete_or_from_a_reading_with_no_head_follows_nothing() raises:
    """The boundaries of a step: a commit whose transaction holds a delete
    follows no reading, as a delete of an absent key may take a revision and
    write no row, so the head before it is not known; a reading of a store that
    tells no head is never followed; and a step whose rows outnumber its
    revision, which no store gives, follows nothing. The same commit of puts
    alone, from the same reading, is followed."""
    var core = _opened()
    var before = _reading(core)
    var txn = (
        Txn()
        .put("test/a", String("1"), Cond.any())
        .delete("test/b", Cond.any())
    )
    var first = write_stepped(core, txn^)
    assert_true(first.is_ok(), "commits")
    assert_false(
        Bool(first.step.value().after(before)), "a delete came with the puts"
    )
    before = _reading(core)
    var puts = Txn().put("test/c", String("1"), Cond.any())
    var second = write_stepped(core, puts^)
    assert_true(second.is_ok(), "commits")
    var step = second.step.value().copy()
    var headless = Written(before.instance, before.writes, Optional[Revision]())
    assert_false(Bool(step.after(headless)), "a reading with no head")
    var followed = step.after(before)
    assert_true(Bool(followed), "puts alone")
    assert_true(followed.value() == _reading(core), "puts alone")
    var short = Step(
        step.instance, step.writes, Revision(1), Optional[UInt64](UInt64(2))
    )
    assert_false(Bool(short.after(before)), "more rows than revisions")


def _hello() -> NodeHello:
    return NodeHello(
        session=None,
        pool=String("pool"),
        claim=None,
        shape=None,
        labels=OrderedMap[String, String](),
        phase=Phase.Serving,
        agent_process=None,
        agent_version=None,
        swap_bytes=None,
        agent_start_secs=None,
        silence_limit_ms=None,
    )


def _put(core: Core, names: List[String]) raises:
    """Commits a put of each of `names`, in one transaction."""
    var txn = Txn()
    for i in range(len(names)):
        txn = txn^.put(names[i].copy(), String("v"), Cond.any())
    assert_true(core.store[].txn(txn^).is_ok(), "no conflict")


def test_node_rows_leave_the_reading_and_a_job_table_moves_it() raises:
    """A reading does not move with every heartbeat (each writes its host's node
    row), so a pass after a quiet beat reads the tables again and runs every
    round, and it does move when a job table changes: node rows written
    directly or through the job store leave the reading as it was, and a job
    row moves it. Catches both."""
    var core = _opened()
    var before = _reading(core)
    assert_true(_reading(core) == before, "nothing was written")
    var node_a = List[String]()
    node_a.append(String("node/host-a"))
    _put(core, node_a)
    assert_true(_reading(core) == before, "a node row moved the reading")
    _ = hello_node(core, HostId.new("host-b"), _hello())
    assert_true(
        _reading(core) == before, "the job store's node write moved it"
    )
    var mixed = List[String]()
    mixed.append(String("node/host-c"))
    mixed.append(String("job/x"))
    _put(core, mixed)
    var after = _reading(core)
    assert_true(after != before, "a job row did not move the reading")
    assert_true(_reading(core) == after)


def test_more_rows_than_a_page_move_the_reading() raises:
    """A reading judges the whole feed since the last reading, not only its
    first page: more node rows since the last reading than one page holds moves
    it, since what lies past the page is not known."""
    var core = _opened()
    var before = _reading(core)
    var names = List[String]()
    for n in range(FEED_PAGE + 1):
        names.append("node/host-" + String(n))
    _put(core, names)
    assert_true(_reading(core) != before)


def test_a_feed_trimmed_past_the_last_reading_moves_it() raises:
    """A reading does not answer "unchanged" when the feed since the last
    reading cannot be read (it was trimmed): a job table may have changed in
    the rows it lost."""
    var core = _opened()
    var before = _reading(core)
    var node_a = List[String]()
    node_a.append(String("node/host-a"))
    _put(core, node_a)
    var head = core.store[].head()
    assert_true(Bool(head), "a head")
    _ = core.store[].trim_feed(head.value())
    assert_true(_reading(core) != before)


def test_a_reading_writes_as_rusts_debug_does() raises:
    """A reading writes as Rust's derived `Debug`, with its head or `None`.
    Catches a field left out of the text, or a missing head written as a
    revision."""
    assert_equal(
        String(Written(1, 2, Optional[Revision](Revision(3)))),
        String("Written { instance: 1, writes: 2, head: Some(Revision(3)) }"),
    )
    assert_equal(
        String(Written(4, 0, Optional[Revision]())),
        String("Written { instance: 4, writes: 0, head: None }"),
    )


def main() raises:
    test_a_step_follows_the_reading_just_before_its_commit_and_answers_the_one_after()
    test_readings_tell_whether_they_are_of_the_same_job_store()
    test_a_step_follows_no_reading_with_another_commit_between()
    test_a_retry_that_records_nothing_gives_no_step()
    test_a_step_of_a_delete_or_from_a_reading_with_no_head_follows_nothing()
    test_node_rows_leave_the_reading_and_a_job_table_moves_it()
    test_more_rows_than_a_page_move_the_reading()
    test_a_feed_trimmed_past_the_last_reading_moves_it()
    test_a_reading_writes_as_rusts_debug_does()
    print("test_store_written.mojo: PASS")
