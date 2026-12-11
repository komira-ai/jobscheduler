# =============================================================================
# test_calls.mojo: `calls()`, the calls of `jobscheduler.v1.JobService` the
# Rust generator js-job-surface wrote as a Mojo table (calls.mojo).
#
# The table is the generator's rendering of the job service; its freshness is
# held by the Rust test `mojo_tables_are_fresh` (crates/js-job-surface). These
# tests hold what a Mojo client reads from it: each call's gRPC path and
# messages, in the definition's order, and the one retry key.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_job_surface import Idempotency, calls

# The calls of the job service, in the order service.proto names them.
comptime CALLS = "SubmitJob GetJob ListJobs CancelJob GetResult GetLogs ListHosts CordonHost UncordonHost ClearHostTaint RetireHost ListPools ListProviders GetUsage"


def _joined(words: List[String]) -> String:
    var out = String()
    for i in range(len(words)):
        if i > 0:
            out += " "
        out += words[i]
    return out^


def test_every_call_is_in_the_table_in_the_definitions_order() raises:
    var table = calls()
    var names = List[String]()
    for i in range(len(table)):
        names.append(table[i].rpc)
    assert_equal(_joined(names), CALLS)


def test_each_call_has_its_grpc_path_and_its_messages() raises:
    var table = calls()
    for i in range(len(table)):
        var rpc = table[i].rpc
        assert_equal(table[i].path, String("/jobscheduler.v1.JobService/") + rpc)
        assert_equal(table[i].request, String("jobscheduler.v1.") + rpc + "Request")
        assert_equal(table[i].response, String("jobscheduler.v1.") + rpc + "Response")
        # No call of the job service streams its answers or states an
        # idempotency level.
        assert_false(table[i].streaming, rpc)
        assert_equal(table[i].idempotency, Idempotency.UNKNOWN, rpc)


def test_only_submit_job_has_a_retry_key_and_it_is_the_job_id() raises:
    var table = calls()
    var keyed = List[String]()
    for i in range(len(table)):
        if table[i].retry_key:
            keyed.append(table[i].rpc + " " + _joined(table[i].retry_key.value()))
    assert_equal(len(keyed), 1)
    assert_equal(keyed[0], "SubmitJob spec job_id")


def main() raises:
    test_every_call_is_in_the_table_in_the_definitions_order()
    test_each_call_has_its_grpc_path_and_its_messages()
    test_only_submit_job_has_a_retry_key_and_it_is_the_job_id()
    print("test_calls: PASS")
