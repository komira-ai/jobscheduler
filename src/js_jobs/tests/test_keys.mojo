# =============================================================================
# test_keys.mojo: the keys of the job store's rows and of its index entries.
#
# The ported tests of the test module of crates/js-jobs/src/keys.rs, under
# their Rust names (`every_entry_names_its_row_and_nothing_else_is_taken_for_one`,
# `dispatch_keys_sort_by_queue_time_then_start_before_stop`), and three tests
# of the keys the Rust tests reach only through the store (the plain keys, the
# attempt keys and the index layout text). Differences from the Rust code: a
# time is `StoreTime` of nanoseconds, so the time of `u64::MAX` seconds is
# `StoreTime(UInt64.MAX)`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_state import StoreTime
from js_types import HostId, JobId

from js_jobs import keys
from js_jobs.ids import AllocationId
from js_jobs.states import DispatchKind


def _id(text: String) raises -> JobId:
    return JobId.parse(text)


def _host(text: String) raises -> HostId:
    return HostId.new(text)


def _row_is(found: Optional[String], want: String) -> Bool:
    return Bool(found) and found.value() == want


def _bits(fill: UInt8) -> List[UInt8]:
    return List[UInt8](length=16, fill=fill)


def test_every_entry_names_its_row_and_nothing_else_is_taken_for_one() raises:
    """Each index entry names the row it points at, a stamp is fixed-width, and a
    key of an unnamed space or a malformed stamp is not taken for an entry.
    Catches an entry mapped back to the wrong row, a stamp that is not
    fixed-width (which would sort 10 before 9), and a key of an unnamed space or
    a malformed stamp taken as one of this build's entries."""
    var at = StoreTime(9)
    var host = _host("host-a")
    var job = _id("j-1")
    var entries: List[String] = [
        keys.active(job),
        keys.queued(job),
        keys.due(at, job),
        keys.unread("job/j-1").value(),
        keys.on_host(host, job),
        keys.freed(at, job),
        keys.unread("alloc/j-1").value(),
    ]
    var rows: List[String] = [
        "job/j-1",
        "job/j-1",
        "job/j-1",
        "job/j-1",
        "alloc/j-1",
        "alloc/j-1",
        "alloc/j-1",
    ]
    for i in range(len(entries)):
        assert_true(_row_is(keys.indexed_row(entries[i]), rows[i]), entries[i])
    assert_equal(keys.due(at, job), String("idx/job/due/00000000000000000009/j-1"))
    assert_equal(keys.queued(job), String("idx/job/queued/j-1"))
    assert_true(keys.stamp(at) < keys.stamp(StoreTime(10)))
    assert_true(keys.due(at, job) < keys.due_below(at.saturating_add(1)))
    assert_true(keys.due_below(at) < keys.due(at, job))
    assert_true(keys.freed_below(at) < keys.freed(at, job))
    assert_equal(keys.on_host_prefix(host), String("idx/alloc/host/host-a/"))
    assert_equal(
        keys.stamp(StoreTime(UInt64.MAX)), String("18446744073709551615")
    )
    var others: List[String] = [
        "idx/later/x",
        "idx/job/active/",
        "idx/job/queued/",
        "idx/job/due/123/j-1",
        "idx/job/due/0000000000000000000x/j-1",
        "idx/job/due/00000000000000000009j-1",
        "idx/alloc/host/host-a",
        "job/j-1",
        "mark/j-1",
        "taint/host-a",
        "cordon/host-a",
        "node/host-a",
    ]
    for i in range(len(others)):
        assert_false(Bool(keys.indexed_row(others[i])), others[i])
    assert_false(Bool(keys.unread("meta/jobs/schema")))
    assert_equal(keys.mark(job), String("mark/j-1"))
    assert_equal(keys.taint(host), String("taint/host-a"))
    assert_false(Bool(keys.indexed_row(keys.taint(host))))
    assert_false(Bool(keys.unread(keys.taint(host))), "a taint row has no unread entry")
    assert_false(Bool(keys.unread(keys.mark(job))), "a mark row has no unread entry")
    assert_equal(keys.cordon(host), String("cordon/host-a"))
    assert_false(Bool(keys.indexed_row(keys.cordon(host))))
    assert_false(
        Bool(keys.unread(keys.cordon(host))), "a cordon row has no unread entry"
    )
    assert_equal(keys.node(host), String("node/host-a"))
    assert_false(
        Bool(keys.unread(keys.node(host))), "a node row has no unread entry"
    )


def test_dispatch_keys_sort_by_queue_time_then_start_before_stop() raises:
    """Dispatch keys sort by the time they were queued (fixed-width, so 10 after
    9), then a start before the stop of the same allocation, and stay in their
    host's prefix and out of the index spaces.
    Catches dispatch keys that do not sort in the order a host's agent must take
    them, and a key that strays out of its host's prefix or into an index
    space."""
    var host = _host("host-a")
    var one = AllocationId.from_bits(_bits(1))
    var nine = StoreTime(9)
    var ten = StoreTime(10)
    var start = keys.dispatch(host, nine, one, DispatchKind.Start)
    assert_equal(
        start,
        String("dispatch/host-a/00000000000000000009-") + String(one) + "-start",
    )
    var stop = keys.dispatch(host, nine, one, DispatchKind.Stop)
    assert_true(start < stop, "a start sorts before its stop")
    assert_true(
        stop
        < keys.dispatch(
            host, ten, AllocationId.from_bits(_bits(0)), DispatchKind.Start
        )
    )
    assert_equal(keys.dispatch_prefix(host), String("dispatch/host-a/"))
    assert_true(start.startswith(keys.dispatch_prefix(host)))
    assert_false(Bool(keys.indexed_row(start)))
    assert_false(Bool(keys.unread(start)), "a dispatch row has no unread entry")


def test_the_plain_keys_are_their_prefix_and_the_id() raises:
    """Each plain key is its table's prefix and the id or host, and the
    constants keep the texts the rows were written under.
    Catches a prefix that changed (every row written under the old one would be
    lost) and a key built from the wrong id."""
    var job = _id("j-1")
    var host = _host("host-a")
    assert_equal(keys.job(job), String("job/j-1"))
    assert_equal(keys.allocation(job), String("alloc/j-1"))
    assert_equal(keys.callback(job), String("callback/j-1"))
    assert_equal(keys.hostmark(host), String("hostmark/host-a"))
    assert_equal(keys.binding(host), String("hosts/binding/host-a"))
    assert_equal(keys.hostbook(host), String("hostbook/host-a"))
    assert_equal(keys.pool("farm"), String("pool/farm"))
    assert_equal(keys.duty("sweep"), String("periodic/sweep"))
    assert_equal(
        keys.callback_due(StoreTime(9), job),
        String("idx/callback/due/00000000000000000009/j-1"),
    )
    assert_true(keys.callback_due_below(StoreTime(9)) < keys.callback_due(StoreTime(9), job))
    assert_equal(String(keys.SIZES_HEAD), String("sizes/head"))
    assert_equal(String(keys.SIZES_ROW), String("sizes/row/"))
    assert_equal(String(keys.SCHEMA), String("meta/jobs/schema"))
    assert_equal(String(keys.INDEXED), String("meta/jobs/indexes"))
    assert_equal(String(keys.CORDONS_RESTORED), String("meta/cordons/restored"))


def test_attempt_keys_sort_by_number_and_name_their_job() raises:
    """An attempt key is the job and the number as ten digits, so a job's
    attempts sort in order and `job-1` attempt 12 stays apart from `job-11`
    attempt 2; the job of a key is read back, and a key that is no attempt's
    names none.
    Catches a number not zero-padded (12 sorting before 2) and a job read from
    a key of another table, one without its `/`, or with an id that is not a job
    id."""
    var job = _id("job-1")
    assert_equal(keys.attempt(job, 2), String("attempt/job-1/0000000002"))
    assert_true(keys.attempt(job, 2) < keys.attempt(job, 12))
    assert_equal(
        keys.attempt(job, UInt32.MAX), String("attempt/job-1/4294967295")
    )
    assert_equal(keys.attempt_prefix(job), String("attempt/job-1/"))
    assert_true(keys.attempt(job, 12) < keys.attempt(_id("job-11"), 2))
    var named = keys.attempt_job(keys.attempt(job, 3))
    assert_true(Bool(named) and named.value() == job)
    assert_false(Bool(keys.attempt_job("job/job-1")))
    assert_false(Bool(keys.attempt_job("attempt/job-1")))
    assert_false(Bool(keys.attempt_job("attempt//0000000001")))
    assert_false(Bool(keys.attempt_job("attempt/a b/0000000001")))


def test_the_index_layout_names_its_version_and_every_backfilled_space() raises:
    """The layout text is its version, then each backfilled space's prefix, one
    to a line, in key order.
    Catches a layout that does not change when a space is added (a store would
    never be backfilled for it) and spaces in another order."""
    assert_equal(
        keys.index_layout(),
        String(
            "1\nidx/alloc/freed/\nidx/alloc/host/\nidx/alloc/unread/\n"
            "idx/job/active/\nidx/job/due/\nidx/job/queued/\nidx/job/unread/"
        ),
    )


def main() raises:
    test_every_entry_names_its_row_and_nothing_else_is_taken_for_one()
    test_dispatch_keys_sort_by_queue_time_then_start_before_stop()
    test_the_plain_keys_are_their_prefix_and_the_id()
    test_attempt_keys_sort_by_number_and_name_their_job()
    test_the_index_layout_names_its_version_and_every_backfilled_space()
    print("test_keys: PASS")
