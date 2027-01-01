# =============================================================================
# test_work.mojo: the families of the server's own work and of the build
# (js_server_metrics.work and js_server_metrics.build).
#
# Ported from the test of crates/js-lease-server/src/metrics/work.rs
# (`the_work_is_written_with_the_store_families_only_over_postgres`) and
# build_tests.rs (`the_build_is_one_sample_of_1_with_its_version_and_commit` and
# `this_program_names_a_commit_that_is_never_empty`, the latter over the commit a
# build that knows none names: Rust fixes the program's own commit when it is
# compiled, and the Mojo program gives the text it was started with).
# =============================================================================

from std.testing import assert_equal, assert_true

from js_server_metrics import (
    Build,
    HeadHoldBucket,
    HeadHolds,
    StoreTally,
    UNKNOWN_COMMIT,
    Work,
    write_build,
    write_work,
)

comptime _TASKS = "# HELP js_blocking_tasks_total Tasks the server ran on the runtime's pool for blocking calls: its store calls, file writes and syncs, each a hand-off to a thread of that pool and back.\n# TYPE js_blocking_tasks_total counter\njs_blocking_tasks_total 7\n# HELP js_queue_status_writes_total Queue statuses of jobs a pass did not place that the pass wrote, each a read and a transaction of its own: a job's status changed (it waits for another reason, or the detail of its wait changed). A rate near the rate of passes times the queued jobs means every pass rewrites every queued job.\n# TYPE js_queue_status_writes_total counter\njs_queue_status_writes_total 5\n"


def _hold(name: String, count: UInt64) -> HeadHolds:
    """Holds of 1.5 s each: at or below the bounds from 2.5 s up."""
    var bounds = List[UInt64]()
    bounds.append(5_000_000)
    bounds.append(10_000_000)
    bounds.append(25_000_000)
    bounds.append(50_000_000)
    bounds.append(100_000_000)
    bounds.append(250_000_000)
    bounds.append(500_000_000)
    bounds.append(1_000_000_000)
    bounds.append(2_500_000_000)
    bounds.append(5_000_000_000)
    bounds.append(10_000_000_000)
    var buckets = List[HeadHoldBucket]()
    for i in range(len(bounds)):
        buckets.append(HeadHoldBucket(bounds[i], count if bounds[i] >= 2_000_000_000 else 0))
    return HeadHolds(name, buckets^, count, 1_500_000_000 * count)


def _series(txn: String, above: String, count: String, total: String) -> String:
    var les = List[String]()
    for le in ["0.005", "0.01", "0.025", "0.05", "0.1", "0.25", "0.5", "1", "2.5", "5", "10"]:
        les.append(String(le))
    var text = String()
    for n in range(len(les)):
        var seen = above if n >= 8 else String("0")
        text += 'js_store_head_hold_seconds_bucket{txn="' + txn + '",le="' + les[n] + '"} ' + seen + "\n"
    text += 'js_store_head_hold_seconds_bucket{txn="' + txn + '",le="+Inf"} ' + count + "\n"
    text += 'js_store_head_hold_seconds_sum{txn="' + txn + '"} ' + total + "\n"
    text += 'js_store_head_hold_seconds_count{txn="' + txn + '"} ' + count + "\n"
    return text^


def test_the_work_is_written_with_the_store_families_only_over_postgres() raises:
    """The tasks and the queue statuses are written for every server, and the
    statements, the threads and the holds of the commit head only when the
    store's tally is given, each name's holds a series of its own."""
    var alone = String()
    write_work(alone, Work(7, 5, Optional[StoreTally](), List[HeadHolds]()))
    assert_equal(alone, _TASKS)
    var holds = List[HeadHolds]()
    holds.append(_hold("dispatch-claim", 1))
    holds.append(_hold("unnamed", 2))
    var over = String()
    write_work(over, Work(7, 5, Optional[StoreTally](StoreTally(41, 3)), holds^))
    var statements = "# HELP js_store_statements_total Messages carrying statements the server's Postgres store sent, each a round trip: a read is one, a transaction one for each of its statements.\n# TYPE js_store_statements_total counter\njs_store_statements_total 41\n"
    var threads = "# HELP js_store_call_threads_total Threads the server's Postgres store started to make a call away from the runtime; none while every call is made on the runtime's pool for blocking calls. A rise means each call starts and ends a thread.\n# TYPE js_store_call_threads_total counter\njs_store_call_threads_total 3\n"
    var head = "# HELP js_store_head_hold_seconds How long each transaction of the server's Postgres store that took the commit head held it, from the lock's grant to the end of its commit or rollback, by the name the server opened it under (txn; unnamed for work the server does not name). Every writer queues on that lock, so a long hold makes every other writer wait; a hold over a second is also logged.\n# TYPE js_store_head_hold_seconds histogram\n"
    assert_equal(
        over,
        _TASKS + statements + threads + head + _series("dispatch-claim", "1", "1", "1.5") + _series("unnamed", "2", "2", "3"),
    )


def test_the_build_is_one_sample_of_1_with_its_version_and_commit() raises:
    """The family is written whole, its labels escaped: a build of version
    `1.2.3` from the commit `0123abc` writes its HELP and TYPE lines and one
    sample of 1 with both labels, and a label holding a double quote, a
    backslash and a line feed is escaped as the format requires."""
    var out = String()
    write_build(out, Build("1.2.3", "0123abc"))
    var help = "# HELP js_build_info The server program answering: its version and the commit it was built from (unknown for a build outside the release workflow), as labels of a sample of 1.\n"
    assert_equal(
        out,
        help + "# TYPE js_build_info gauge\n" + 'js_build_info{version="1.2.3",commit="0123abc"} 1\n',
    )
    var odd = String()
    write_build(odd, Build('a"b', "c\\d\ne"))
    assert_true(odd.endswith('js_build_info{version="a\\"b",commit="c\\\\d\\ne"} 1\n'))
    assert_true(Build("1", UNKNOWN_COMMIT) == Build("1", "unknown"))
    assert_true(not (Build("1", "a") == Build("2", "a")))


def test_this_program_names_a_commit_that_is_never_empty() raises:
    """The commit a build that knows none names is not empty, so a sample of the
    build never has an empty `commit` label."""
    assert_true(len(UNKNOWN_COMMIT.as_bytes()) > 0)
    var out = String()
    write_build(out, Build("1.2.3", UNKNOWN_COMMIT))
    assert_true(out.endswith('js_build_info{version="1.2.3",commit="unknown"} 1\n'))


def main() raises:
    test_the_work_is_written_with_the_store_families_only_over_postgres()
    test_the_build_is_one_sample_of_1_with_its_version_and_commit()
    test_this_program_names_a_commit_that_is_never_empty()
    print("test_work: PASS")
