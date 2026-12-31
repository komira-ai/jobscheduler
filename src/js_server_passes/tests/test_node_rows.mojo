# =============================================================================
# test_node_rows.mojo: what a server reads of the `node/` rows: lost past the
# longest grace, the pools it serves, the marks and taints of the hosts, and a
# store that cannot be read. Every clock is manual.
#
# The port of crates/js-lease-server/src/node_rows_tests.rs:
# a_row_is_lost_only_past_the_longest_grace,
# a_row_silent_past_the_forgetting_time_is_left_out,
# rows_of_unserved_pools_and_without_a_booked_shape_are_left_out,
# a_row_carries_the_mark_and_the_taint_of_its_host and
# a_failed_read_of_the_store_is_an_error_at_each_step.
#
# Differences from the Rust tests: the rig is a registry over the job tables
# (`testing_rows`); a read that fails is a `raises`, caught by the test; the
# clock is moved in nanoseconds.
#
# Catches: a row judged lost at the grace itself, and one never judged lost; a
# host the registry forgot still listed from the row that outlives it; a host of
# another pool offered to this server's jobs, and a host with nothing booked
# judged on a shape it does not have; a mark or taint attached to another host's
# row, and one dropped; a read that treats a failed scan as an empty table.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs import JobId, Isolation, ScaleMark
from js_server_passes.node_rows import Seen, read
from js_server_passes.testing import booked_share, spec
from js_server_passes.testing import placed
from js_server_passes.testing_rows import (
    Jobs,
    Pool,
    Row,
    clocked_tables,
    host_id,
    join,
    pool_registry,
    write_row,
)
from js_state import StoreTime
from js_types import RetryPolicy
from js_wire import Phase


def _seen(registry: Pool, jobs: Jobs) raises -> List[Seen]:
    return read(registry, jobs)


def _fails(registry: Pool, jobs: Jobs) -> Bool:
    try:
        _ = read(registry, jobs)
    except:
        return True
    return False


def test_a_row_is_lost_only_past_the_longest_grace() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    join(registry, rig.jobs, "host-a")
    var first = _seen(registry, rig.jobs)[0].copy()
    assert_false(first.lost)
    var silent_until = first.row.record.heard_at.saturating_add(registry.longest_grace())
    rig.clock.advance_ns(silent_until.since(StoreTime.of(rig.clock)))
    assert_false(_seen(registry, rig.jobs)[0].lost)
    rig.clock.advance_ns(1_000_000)
    assert_true(_seen(registry, rig.jobs)[0].lost)


def test_a_row_silent_past_the_forgetting_time_is_left_out() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    join(registry, rig.jobs, "host-a")
    var heard = _seen(registry, rig.jobs)[0].row.record.heard_at
    var until = heard.saturating_add(registry.forget_after())
    rig.clock.advance_ns(until.since(StoreTime.of(rig.clock)))
    assert_equal(len(_seen(registry, rig.jobs)), 1)
    rig.clock.advance_ns(1_000_000)
    assert_equal(len(_seen(registry, rig.jobs)), 0)


def test_rows_of_unserved_pools_and_without_a_booked_shape_are_left_out() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    write_row(rig.jobs, Row("host-x", "elsewhere", Optional[Bool](), True), Phase.Serving)
    write_row(rig.jobs, Row("host-y", "burst", Optional[Bool](), False), Phase.Serving)
    write_row(rig.jobs, Row("host-z", "burst", Optional[Bool](), True), Phase.Draining)
    var seen = _seen(registry, rig.jobs)
    assert_equal(len(seen), 1)
    assert_true(seen[0].host() == host_id("host-z"))
    assert_true(seen[0].row.record.state.phase == Phase.Draining)
    assert_equal(seen[0].placed.resources().cpu_millis(), 8000)
    assert_false(seen[0].reports_host_jobs())


def _by_host(seen: List[Seen], name: String) raises -> Seen:
    for i in range(len(seen)):
        if seen[i].host() == host_id(name):
            return seen[i].copy()
    raise Error("no row of " + name)


def test_a_row_carries_the_mark_and_the_taint_of_its_host() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    join(registry, rig.jobs, "host-a")
    join(registry, rig.jobs, "host-b")
    join(registry, rig.jobs, "host-c")
    assert_true(rig.jobs.mark_host(host_id("host-a"), ScaleMark.Releasing, None))
    var host_job = spec(Optional[RetryPolicy]())
    host_job.constraints.isolation = Isolation.Host
    _ = placed(rig.jobs, "job-t", "host-b", host_job^, booked_share())
    var seen = _seen(registry, rig.jobs)
    var a = _by_host(seen, "host-a")
    assert_true(a.mark.value() == ScaleMark.Releasing)
    assert_false(Bool(a.taint))
    var b = _by_host(seen, "host-b")
    assert_false(Bool(b.mark))
    assert_true(b.taint.value().job == JobId.parse("job-t"))
    var c = _by_host(seen, "host-c")
    assert_false(Bool(c.mark))
    assert_false(Bool(c.taint))


def test_a_failed_read_of_the_store_is_an_error_at_each_step() raises:
    var rig = clocked_tables()
    var registry = pool_registry(rig.clock)
    join(registry, rig.jobs, "host-a")
    assert_equal(len(_seen(registry, rig.jobs)), 1)
    rig.store[].fail_clock(True)
    assert_true(_fails(registry, rig.jobs))
    rig.store[].fail_clock(False)
    for reads_let_through in range(3):
        rig.store[].fail_read_after(reads_let_through)
        assert_true(_fails(registry, rig.jobs), String(reads_let_through))
    assert_equal(len(_seen(registry, rig.jobs)), 1)


def main() raises:
    test_a_row_is_lost_only_past_the_longest_grace()
    test_a_row_silent_past_the_forgetting_time_is_left_out()
    test_rows_of_unserved_pools_and_without_a_booked_shape_are_left_out()
    test_a_row_carries_the_mark_and_the_taint_of_its_host()
    test_a_failed_read_of_the_store_is_an_error_at_each_step()
    print("test_node_rows: PASS")
