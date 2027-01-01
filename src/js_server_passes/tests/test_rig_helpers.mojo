# =============================================================================
# test_rig_helpers.mojo: the helpers of the rigs the tests of the passes share
# (`testing_pass`, `testing_per_job`, `testing_start`), held to what the tests
# that use them rely on when what they look for is not there: a read that does
# not fail, a request that is answered, a start that is built.
#
# New tests: the Rust rigs are plain functions the tests of the crate use
# without tests of their own; here each helper that answers by raising is shown
# to raise when its premise does not hold.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import HostId
from js_wire import HeldJob

from js_server_passes.limits import JobLimits
from js_server_passes.loss import RowRead, Seen
from js_server_passes.metrics import PassMetrics
from js_server_passes.testing import exited, run
from js_server_passes.testing_pass import (
    Provider,
    refused_job,
    refused_logs,
    refused_result,
    stale,
)
from js_server_passes.testing_per_job import beat_context, failure_of
from js_server_passes.testing_rig import PassRig
from js_server_passes.testing_start import allow_list, context, records, refused_with


def test_a_provider_reads_a_host_present_unless_it_is_set_or_told_to_fail() raises:
    """A provider reads a host it holds no reading of as present, a host it is
    set to as its reading, and fails the read of each host it is told to fail
    until that host is set again, whatever it is told of the others."""
    var provider = Provider()
    provider.fail("host-a")
    provider.fail("host-b")
    provider.set("host-b", Seen.Absent)
    var row = RowRead(None, False)
    var host_a = HostId.new("host-a")
    var host_b = HostId.new("host-b")
    var host_c = HostId.new("host-c")
    var failed = False
    try:
        _ = provider.observe(host_a, row.copy())
    except:
        failed = True
    assert_true(failed, "host-a is still told to fail")
    assert_true(provider.observe(host_b, row.copy()) == Seen.Absent)
    assert_true(provider.observe(host_c, row.copy()) == Seen.Present)


def test_the_error_a_beat_answers_with_is_none_for_a_beat_that_is_served() raises:
    """The error of a beat served on the job tables is none when it is
    served."""
    var r = PassRig.clocked(JobLimits.default())
    var context = beat_context(PassMetrics(), JobLimits.default(), None)
    var found = failure_of(r.jobs[], context, List[HeldJob](), List[String](), 8)
    assert_true(not found)


def test_a_request_that_is_answered_is_not_a_refusal() raises:
    """The refusal helpers of the service raise when the request is answered:
    the job of an ended job's `GetJob`, `GetResult` and `GetLogs` is."""
    var r = PassRig.clocked(JobLimits.default())
    var id = r.place("job-a", "host-a")
    _ = run(r.jobs[], id)
    _ = r.jobs[].end_job(id, exited(0))
    var job = False
    try:
        _ = refused_job(r, id)
    except:
        job = True
    assert_true(job, "GetJob was answered")
    var result = False
    try:
        _ = refused_result(r, id)
    except:
        result = True
    assert_true(result, "GetResult was answered")
    var logs = False
    try:
        _ = refused_logs(r, id)
    except:
        logs = True
    assert_true(logs, "GetLogs was answered")


def test_a_feed_that_is_served_is_not_a_stale_cursor() raises:
    """A feed read from the start of a store whose feed was never trimmed is
    served, so its cursor is not stale."""
    var r = PassRig.clocked(JobLimits.default())
    _ = r.place("job-a", "host-a")
    assert_true(not stale(r, 0))


def test_a_start_that_is_built_is_not_a_refusal() raises:
    """The refusal helper of the starts raises when the start is built."""
    var made = records()
    var built = False
    try:
        _ = refused_with(made[0], made[1], context(allow_list()))
    except:
        built = True
    assert_true(built, "the start of the job was built")
    assert_equal(String(made[0].id.as_str()), "job-a")


def main() raises:
    test_a_provider_reads_a_host_present_unless_it_is_set_or_told_to_fail()
    test_the_error_a_beat_answers_with_is_none_for_a_beat_that_is_served()
    test_a_request_that_is_answered_is_not_a_refusal()
    test_a_feed_that_is_served_is_not_a_stale_cursor()
    test_a_start_that_is_built_is_not_a_refusal()
    print("test_rig_helpers: PASS")
