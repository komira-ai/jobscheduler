# =============================================================================
# test_store_marks.mojo: the mark table of the job store (`store/marks.mojo`),
# on the in-memory `Fake` store.
#
# The Rust code has no unit tests for `store/marks.rs` of its own: its
# behaviour is pinned by the suite (`js_jobs_suite`), whose cases need the
# suite's rig and are not ported here. These tests state what each function
# reads and writes, with the rows put straight into the store.
#
# Differences from the Rust code: none (new tests); the store is a `Fake` over
# a `ManualClock`, and the job rows are written with `encode_job`.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort
from std.testing import assert_equal, assert_false, assert_true

from clock import ManualClock

from js_state import Cond, Fake, Flaw, Store, StoreTime, Txn, Version
from js_types import HostId, JobId

from js_jobs._log import LogSink
from js_jobs.codec.core import Carried
from js_jobs.codec.error import DecodeError
from js_jobs.codec.fixtures import plain_job
from js_jobs.codec.job_row import encode_job
from js_jobs.codec.mark_fields import encode_mark
from js_jobs.error import JobStoreError
from js_jobs.ids import RandomIds
from js_jobs.keys import job as job_key
from js_jobs.keys import mark as mark_key
from js_jobs.record import Needs
from js_jobs.record_rows import JobRecord, MarkRecord
from js_jobs.result import BOOT_GRACE_NS
from js_jobs.states import JobState
from js_jobs.store._io import get_row
from js_jobs.store.core import SCHEMA_VERSION, _Core
from js_jobs.store.marks import (
    delete_mark,
    get_mark,
    mark_at,
    marked_at_boot,
    marks,
    put_mark,
    wait_for_hello,
    without_mark,
)

comptime Core = _Core[Fake, RandomIds]


def _core() -> Core:
    return Core(
        ArcPointer[Fake](Fake.with_flaw(ManualClock(), Flaw.NONE)),
        RandomIds(),
        SCHEMA_VERSION,
    )


def _job_id(text: String) -> JobId:
    try:
        return JobId.parse(text)
    except:
        abort("a job id")


def _host(text: String) -> HostId:
    try:
        return HostId.new(text)
    except:
        abort("a host id")


def _at(secs: UInt64) -> StoreTime:
    return StoreTime(secs * 1_000_000_000)


def _mark(job: String, host: String) -> MarkRecord:
    return MarkRecord.new(_job_id(job), _host(host), _at(1), _at(10))


def _put_job(core: Core, id: String, state: JobState, whole_host: Bool) raises:
    """Writes a job row for `id`."""
    var job = plain_job()
    job.id = _job_id(id)
    job.state = state
    if whole_host:
        job.spec.needs = Needs.whole_host()
    var key = job_key(job.id)
    var row = encode_job(job)
    try:
        var outcome = core.store[].txn(Txn().put(key, row^, Cond.any()))
        if not outcome.is_ok():
            abort("a row was refused")
    except:
        abort("a job row")


def _put_mark_row(core: Core, mark: MarkRecord) raises:
    """Writes the row of `mark` as it is."""
    var key = mark_key(mark.job)
    var row = encode_mark(mark)
    try:
        var outcome = core.store[].txn(Txn().put(key, row^, Cond.any()))
        if not outcome.is_ok():
            abort("a row was refused")
    except:
        abort("a mark row")


def _put_raw(core: Core, key: String, value: List[UInt8]):
    try:
        var outcome = core.store[].txn(Txn().put(key, value.copy(), Cond.any()))
        if not outcome.is_ok():
            abort("a row was refused")
    except:
        abort("a row")


def _put_error(core: Core, mark: MarkRecord) -> Optional[JobStoreError]:
    try:
        _ = put_mark(core, mark.copy())
        return Optional[JobStoreError]()
    except e:
        return Optional[JobStoreError](e^)


def _writes(core: Core) -> UInt64:
    return core.writes_load()


def test_marked_at_boot_raises_an_earlier_deadline_to_the_boot_plus_the_grace() raises:
    """A mark due before the boot plus the grace is raised to exactly that,
    and nothing else of it changes. Catches a raise that adds the grace to the
    stored deadline, or drops the exclusions."""
    var mark = _mark("job-a", "host-a")
    var raised = marked_at_boot(mark, _at(100))
    assert_true(Bool(raised))
    var floor = _at(100).saturating_add(BOOT_GRACE_NS)
    assert_equal(raised.value().deadline.ns, floor.ns)
    var expect = mark.copy()
    expect.deadline = floor
    assert_true(raised.value() == expect)


def test_marked_at_boot_leaves_a_deadline_at_or_past_the_floor() raises:
    """A deadline equal to the floor, or later, is not raised. Catches a
    comparison that raises on equality, or that lowers a later deadline."""
    var floor = _at(100).saturating_add(BOOT_GRACE_NS)
    var mark = _mark("job-a", "host-a")
    mark.deadline = floor
    assert_false(Bool(marked_at_boot(mark, _at(100))))
    mark.deadline = floor.saturating_add(1)
    assert_false(Bool(marked_at_boot(mark, _at(100))))


def test_a_mark_row_under_another_jobs_key_is_corrupt_and_a_later_builds_is_unknown() raises:
    """`mark_at` names the row it cannot read: a record under another job's
    key is `Corrupt` of `WrongKey`; a row of a later format is `UnknownRow`.
    Catches a row accepted under the wrong key, or a later build's row read as
    corrupt."""
    var mark = _mark("job-a", "host-a")
    var bytes = encode_mark(mark)
    assert_true(mark_at(mark_key(mark.job), bytes) == mark)
    try:
        _ = mark_at(String("mark/job-b"), bytes)
        abort("expected a corrupt row")
    except e:
        assert_equal(e, JobStoreError.corrupt("mark/job-b", DecodeError.wrong_key()))
    var later = bytes.copy()
    later[0] = 3
    try:
        _ = mark_at(mark_key(mark.job), later)
        abort("expected an unknown row")
    except e:
        assert_equal(e, JobStoreError.unknown_row(mark_key(mark.job)))


def test_get_mark_and_marks_read_the_rows_in_job_order() raises:
    """`get_mark` reads one row or nothing, and `marks` reads every row in job
    id order. Catches a listing out of order, or one that stops at a missing
    row."""
    var core = _core()
    assert_false(Bool(get_mark(core, _job_id("job-a"))))
    _put_mark_row(core, _mark("job-b", "host-a"))
    _put_mark_row(core, _mark("job-a", "host-b"))
    assert_equal(get_mark(core, _job_id("job-a")).value().host.as_str(), "host-b")
    var all = marks(core)
    assert_equal(len(all), 2)
    assert_equal(all[0].job.as_str(), "job-a")
    assert_equal(all[1].job.as_str(), "job-b")


def test_marks_leaves_out_and_logs_a_row_a_later_build_wrote_and_fails_on_a_corrupt_one() raises:
    """A later build's row is left out of the list with a warning that names
    its key; a row that does not parse fails the call. Catches a listing that
    aborts on a later build's row, or that hides a corrupt one."""
    var sink = LogSink.capturing()
    var core = _core().with_log(sink.copy())
    _put_mark_row(core, _mark("job-a", "host-a"))
    var later = encode_mark(_mark("job-later", "host-a"))
    later[0] = 3
    _put_raw(core, mark_key(_job_id("job-later")), later)
    var listed = marks(core)
    assert_equal(len(listed), 1)
    var lines = sink.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0],
        "WARN a mark row a later build wrote is left out of the list key=mark/job-later",
    )
    _put_raw(core, String("mark/job-bad"), List[UInt8]())
    var failed = False
    try:
        _ = marks(core)
    except e:
        failed = e.is_corrupt()
    assert_true(failed)


def test_put_mark_writes_the_row_for_a_queued_whole_host_job() raises:
    """`put_mark` puts `mark/<id>` for a queued job that needs the whole host,
    and returns what it wrote. Catches a mark that is not stored."""
    var core = _core()
    _put_job(core, "job-a", JobState.Queued, True)
    var mark = _mark("job-a", "host-a")
    var written = put_mark(core, mark.copy())
    assert_true(written == mark)
    assert_true(get_mark(core, mark.job).value() == mark)


def test_put_mark_refuses_a_job_that_is_missing_not_queued_or_not_whole_host() raises:
    """A job with no row is `NotFound`, one that is not queued is
    `UnexpectedState`, one that does not need the whole host is
    `NotWholeHost`; nothing is written. Catches a mark put for a job that
    cannot hold one."""
    var core = _core()
    var mark = _mark("job-a", "host-a")
    assert_equal(_put_error(core, mark).value(), JobStoreError.not_found(mark.job))
    _put_job(core, "job-a", JobState.Placed, True)
    assert_equal(
        _put_error(core, mark).value(),
        JobStoreError.unexpected_state(mark.job, JobState.Queued, JobState.Placed),
    )
    _put_job(core, "job-a", JobState.Queued, False)
    assert_equal(_put_error(core, mark).value(), JobStoreError.not_whole_host(mark.job))
    assert_false(Bool(get_mark(core, mark.job)))


def test_put_mark_keeps_the_carried_fields_of_the_mark_it_replaces_on_the_same_host() raises:
    """A mark that replaces one on the same host keeps the fields the stored
    row carries (the new mark's win); one on another host keeps none. Catches
    a rewrite that drops a later build's fields, or carries them to another
    host."""
    var core = _core()
    _put_job(core, "job-a", JobState.Queued, True)
    var stored = _mark("job-a", "host-a")
    stored.carried.insert(900, [UInt8(1)])
    stored.carried.insert(901, [UInt8(2)])
    _put_mark_row(core, stored)
    var again = _mark("job-a", "host-a")
    again.carried.insert(901, [UInt8(9)])
    var written = put_mark(core, again^)
    assert_equal(len(written.carried), 2)
    assert_equal(written.carried.get(900).value()[0], 1)
    assert_equal(written.carried.get(901).value()[0], 9)
    var moved = put_mark(core, _mark("job-a", "host-b"))
    assert_true(moved.carried.is_empty())
    assert_true(get_mark(core, moved.job).value().carried.is_empty())


def test_wait_for_hello_writes_the_time_once_and_only_for_the_marked_host() raises:
    """`wait_for_hello` sets `hello_by` of a mark on that host that has none,
    and nothing else; it writes nothing for no mark, another host, or a mark
    that already waits. Catches a second pass that moves the wait later."""
    var core = _core()
    var id = _job_id("job-a")
    assert_false(wait_for_hello(core, id, _host("host-a"), _at(5)))
    _put_mark_row(core, _mark("job-a", "host-a"))
    var before = _writes(core)
    assert_false(wait_for_hello(core, id, _host("host-b"), _at(5)))
    assert_true(wait_for_hello(core, id, _host("host-a"), _at(5)))
    var waiting = get_mark(core, id).value().copy()
    assert_equal(waiting.hello_by.value().ns, _at(5).ns)
    var expect = _mark("job-a", "host-a")
    expect.hello_by = Optional[StoreTime](_at(5))
    assert_true(waiting == expect)
    assert_false(wait_for_hello(core, id, _host("host-a"), _at(9)))
    assert_equal(get_mark(core, id).value().hello_by.value().ns, _at(5).ns)
    assert_equal(_writes(core), before + 1)


def test_delete_mark_deletes_the_row_and_says_whether_there_was_one() raises:
    """`delete_mark` deletes the row at the version read, a later build's row
    included, and writes nothing when there is none. Catches a delete that
    leaves a later build's row, or one that writes with no row."""
    var core = _core()
    var id = _job_id("job-a")
    var before = _writes(core)
    assert_false(delete_mark(core, id))
    assert_equal(_writes(core), before)
    var later = encode_mark(_mark("job-a", "host-a"))
    later[0] = 3
    _put_raw(core, mark_key(id), later)
    assert_true(delete_mark(core, id))
    assert_false(Bool(get_row(core, mark_key(id))))


def test_without_mark_deletes_the_row_at_its_version_or_makes_its_absence_a_precondition() raises:
    """With a mark, `without_mark` adds a delete of the row at its version;
    with none, a check that the row is absent, and no delete. Catches a
    transaction that does not stop a mark written in between."""
    var core = _core()
    var id = _job_id("job-a")
    var absent = without_mark(core, Txn(), id)
    assert_equal(len(absent.ops), 1)
    assert_false(absent.ops[0].is_put() or absent.ops[0].is_delete())
    assert_equal(absent.ops[0].key, mark_key(id))
    _put_mark_row(core, _mark("job-a", "host-a"))
    var present = without_mark(core, Txn(), id)
    assert_equal(len(present.ops), 1)
    assert_true(present.ops[0].is_delete())
    assert_equal(present.ops[0].key, mark_key(id))


def main() raises:
    test_marked_at_boot_raises_an_earlier_deadline_to_the_boot_plus_the_grace()
    test_marked_at_boot_leaves_a_deadline_at_or_past_the_floor()
    test_a_mark_row_under_another_jobs_key_is_corrupt_and_a_later_builds_is_unknown()
    test_get_mark_and_marks_read_the_rows_in_job_order()
    test_marks_leaves_out_and_logs_a_row_a_later_build_wrote_and_fails_on_a_corrupt_one()
    test_put_mark_writes_the_row_for_a_queued_whole_host_job()
    test_put_mark_refuses_a_job_that_is_missing_not_queued_or_not_whole_host()
    test_put_mark_keeps_the_carried_fields_of_the_mark_it_replaces_on_the_same_host()
    test_wait_for_hello_writes_the_time_once_and_only_for_the_marked_host()
    test_delete_mark_deletes_the_row_and_says_whether_there_was_one()
    test_without_mark_deletes_the_row_at_its_version_or_makes_its_absence_a_precondition()
    print("test_store_marks: PASS")
