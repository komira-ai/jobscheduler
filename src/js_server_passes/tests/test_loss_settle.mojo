# =============================================================================
# test_loss_settle.mojo: an operator's settlement of one host by name
# (`settle_absent`), whatever the brake reads.
#
# The port of the tests `an_operator_settles_one_absent_host_and_never_a_
# present_one`, `an_operator_settlement_that_meets_a_hello_ends_nothing` and
# `an_operator_settlement_whose_read_fails_ends_nothing` of
# crates/js-lease-server/src/job_loss_brake_tests.rs. (`ten_of_ten_absent_ends_
# nothing_and_counts_the_pass` and the rest of that file are in
# test_loss.mojo.)
#
# Differences from the Rust tests: the loss counter Rust reads in the
# rendered metrics text (`js_jobs_lost_total`) is `PassMetrics.lost()`, and
# the pair `Recorder.absent_brakes()` is `(brake_passes(), brake_hosts())`;
# the writer whose hello lands meanwhile is a `Hook` of the rig's store.
#
# Catches a settlement that ends a present host's jobs, one that answers a
# settled host as if it settled it again, one that ends the other hosts' jobs,
# one whose commits do not check the row, and one that answers a failed read
# as nothing held, or settles on what it did not read.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_jobs import AllocationStep, EndReason, JobId, JobState
from js_jobs_suite.hooks import Hook
from js_types import HostId

from js_server_passes.loss_more import Settlement, settle_absent
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import Tables, booked_share, placed, spec, tables
from js_server_passes.testing_loss import node_hello, once


def _farm(r: Tables, count: Int, mut hosts: List[HostId], mut ids: List[JobId]) raises:
    """`count` hosts, `host-0` to `host-<count - 1>`, each holding one placed
    job named after it, over the job tables of `r`: the hosts and their jobs,
    in the same order."""
    for at in range(count):
        var host = "host-" + String(at)
        var job = placed(r.jobs, "job-" + String(at), host, once(), booked_share())[0].id.copy()
        hosts.append(HostId.new(host))
        ids.append(job^)


def _lost_of(r: Tables, ids: List[JobId]) raises -> List[JobId]:
    """The jobs of `ids` that are lost with their allocation freed for the
    host's absence, and asserts that every other is placed with its allocation
    booked."""
    var lost = List[JobId]()
    for i in range(len(ids)):
        var job = r.jobs.get_job(ids[i]).value().copy()
        var allocation = r.jobs.get_allocation(ids[i]).value().copy()
        if job.state == JobState.Lost:
            assert_true(allocation.step == AllocationStep.Freed)
            assert_true(allocation.end_reason.value() == EndReason.HostAbsent)
            lost.append(ids[i].copy())
        else:
            assert_true(job.state == JobState.Placed, String(ids[i].as_str()))
            assert_true(allocation.step == AllocationStep.Booked, String(ids[i].as_str()))
    return lost^


def _is(found: List[JobId], expected: JobId, what: String) raises:
    """`found` is the one id `expected`."""
    assert_equal(len(found), 1, what)
    assert_true(found[0] == expected, what)


def test_an_operator_settles_one_absent_host_and_never_a_present_one() raises:
    """A host with no row has its job lost and its allocation freed, the loss
    counted; settling it again finds nothing held; a host with a row is
    present and nothing of it is written; a name no host holds work under is
    nothing held."""
    var r = tables()
    var hosts = List[HostId]()
    var ids = List[JobId]()
    _farm(r, 3, hosts, ids)
    _ = r.jobs.hello_node(hosts[1], node_hello(None))
    var metrics = PassMetrics()
    var settled = settle_absent(r.jobs, hosts[0], metrics)
    assert_true(settled.is_lost(), String(settled))
    _is(settled.lost_ids(), ids[0], "the settled job")
    _is(_lost_of(r, ids), ids[0], "the jobs lost")
    assert_true(settle_absent(r.jobs, hosts[0], metrics) == Settlement.nothing_held())
    assert_true(settle_absent(r.jobs, hosts[1], metrics) == Settlement.present())
    assert_true(
        settle_absent(r.jobs, HostId.new("host-none"), metrics)
        == Settlement.nothing_held()
    )
    _is(_lost_of(r, ids), ids[0], "the jobs lost after the others")
    assert_equal(metrics.brake_passes(), 0)
    assert_equal(metrics.brake_hosts(), 0)
    assert_equal(metrics.lost(), 1)


def test_an_operator_settlement_that_meets_a_hello_ends_nothing() raises:
    """An operator's settlement whose host says hello between the read of its
    row and the first commit: the commit checks the row still absent, so it
    conflicts, nothing of the host is written, and the settlement answers the
    moved row."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].id.copy()
    var host = HostId.new("host-a")
    r.store[].before_next(Hook.hello_node(host, node_hello(None)))
    var moved = False
    try:
        _ = settle_absent(r.jobs, host, PassMetrics())
    except e:
        moved = e.is_node_moved()
    assert_true(moved, "the settlement did not answer the moved row")
    var ids = List[JobId]()
    ids.append(job^)
    assert_equal(len(_lost_of(r, ids)), 0)


def test_an_operator_settlement_whose_read_fails_ends_nothing() raises:
    """An operator's settlement whose read of the host's allocations fails,
    after the read of its row found none: the error is the store's, and the
    host's job keeps its state."""
    var r = tables()
    var job = placed(r.jobs, "job-a", "host-a", spec(None), booked_share())[0].id.copy()
    r.store[].fail_read_after(1)
    var host = HostId.new("host-a")
    var failed = False
    var moved = False
    try:
        _ = settle_absent(r.jobs, host, PassMetrics())
    except e:
        failed = True
        moved = e.is_node_moved()
    assert_true(failed, "the failed read was not answered")
    assert_true(not moved, "the failed read was answered as a moved row")
    var ids = List[JobId]()
    ids.append(job^)
    assert_equal(len(_lost_of(r, ids)), 0)


def main() raises:
    test_an_operator_settles_one_absent_host_and_never_a_present_one()
    test_an_operator_settlement_that_meets_a_hello_ends_nothing()
    test_an_operator_settlement_whose_read_fails_ends_nothing()
    print("test_loss_settle: PASS")
