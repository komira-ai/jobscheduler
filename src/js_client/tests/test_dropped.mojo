# =============================================================================
# test_dropped.mojo: `dropped_policies`: what a submit's answer says the
# server dropped, read from the answers a server that knows `retry` and
# `callback` gives and from the answer of one released before them, which
# skips both fields.
#
# The port of crates/js-client/tests/js_client/dropped.rs. The case that reads
# an older server's bytes off the wire decodes the bytes of a spec without
# the two fields, as an older server writes them.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_proto.job import Callback, Job, JobSpec, RetryPolicy
from js_proto.service import SubmitJobRequest, SubmitJobResponse
from proto_codec import decode_proto, encode_proto

from js_client import DroppedPolicy, dropped_policies


def _policy() raises -> RetryPolicy:
    """A retry policy of three attempts."""
    var retry = decode_proto[RetryPolicy](List[UInt8]())
    retry.max_attempts = UInt32(3)
    retry.initial_backoff_seconds = Optional[UInt32](UInt32(5))
    retry.max_backoff_seconds = Optional[UInt32](UInt32(60))
    return retry^


def _callback() raises -> Callback:
    """A callback with a 32-byte key."""
    var callback = decode_proto[Callback](List[UInt8]())
    callback.url = String("https://hooks.example/js-done/ref")
    callback.signing_key = List[UInt8](length=32, fill=UInt8(7))
    return callback^


def _spec(retry: Bool, callback: Bool) raises -> JobSpec:
    """A spec of job `j-1` carrying the policies asked for."""
    var spec = decode_proto[JobSpec](List[UInt8]())
    spec.job_id = String("j-1")
    spec.image = String("registry.example/app@sha256:0")
    if retry:
        spec.retry = Optional[RetryPolicy](_policy())
    if callback:
        spec.callback = Optional[Callback](_callback())
    return spec^


def _sent(retry: Bool, callback: Bool) raises -> SubmitJobRequest:
    return SubmitJobRequest(Optional[JobSpec](_spec(retry, callback)))


def _answered(echoed: Optional[JobSpec]) raises -> SubmitJobResponse:
    """The answer of a server that recorded job `j-1` with the spec `echoed`."""
    var job = decode_proto[Job](List[UInt8]())
    job.id = String("j-1")
    job.spec = echoed.copy()
    return SubmitJobResponse(Optional[Job](job^))


def _current(retry: Bool, callback: Bool) raises -> Optional[JobSpec]:
    """The spec as a server that knows both fields echoes it: the callback's
    key empty."""
    var spec = _spec(retry, callback)
    if spec.callback:
        spec.callback.value().signing_key = List[UInt8]()
    return Optional[JobSpec](spec^)


def _older(retry: Bool, callback: Bool) raises -> Optional[JobSpec]:
    """The spec as a server released before both fields reads it: the bytes
    of the request's spec decode with neither, since the older message has no
    such fields."""
    var spec = _spec(retry, callback)
    spec.retry = None
    spec.callback = None
    return Optional[JobSpec](spec^)


def _fields(policies: List[DroppedPolicy]) -> String:
    var out = String()
    for i in range(len(policies)):
        out += policies[i].field() + ";"
    return out^


def test_a_dropped_policy_is_reported() raises:
    """A submit whose answer leaves out a retry policy or a callback the
    request set is reported as dropped, the retry policy first, and nothing is
    reported where the answer carries what was sent: an older server's answer
    to a job with both reports both, with one each reports that one, and a
    current server's answer (the callback's key empty) reports nothing; a
    request with neither field reports nothing; an answer with no job or a
    job with no spec reports every policy sent."""
    var retries: List[Bool] = [True, True, False, False]
    var callbacks: List[Bool] = [True, False, True, False]
    var dropped: List[String] = ["retry;callback;", "retry;", "callback;", ""]
    var no_job = SubmitJobResponse(Optional[Job]())
    for i in range(len(retries)):
        var request = _sent(retries[i], callbacks[i])
        assert_equal(
            _fields(dropped_policies(request, _answered(_older(retries[i], callbacks[i])))),
            dropped[i],
            String(i),
        )
        assert_equal(
            _fields(dropped_policies(request, _answered(_current(retries[i], callbacks[i])))),
            "",
            String(i),
        )
        assert_equal(_fields(dropped_policies(request, no_job)), dropped[i], String(i))
        assert_equal(_fields(dropped_policies(request, _answered(Optional[JobSpec]()))), dropped[i], String(i))


def test_a_request_with_no_spec_reports_nothing() raises:
    """A request with no spec set no policy, whatever the answer says."""
    var no_spec = SubmitJobRequest(Optional[JobSpec]())
    var full = _answered(_current(True, True))
    assert_equal(len(dropped_policies(no_spec, full)), 0)
    assert_equal(len(dropped_policies(no_spec, SubmitJobResponse(Optional[Job]()))), 0)


def test_a_server_that_kept_one_and_dropped_the_other_reports_the_one_dropped() raises:
    """With both policies sent, an answer that keeps only the retry policy
    reports the callback, and one that keeps only the callback reports the
    retry policy."""
    var both = _sent(True, True)
    assert_equal(_fields(dropped_policies(both, _answered(_current(True, False)))), "callback;")
    assert_equal(_fields(dropped_policies(both, _answered(_current(False, True)))), "retry;")


def test_each_policy_has_its_field_name() raises:
    """The field names are the gateway's JSON names; a policy writes as it."""
    assert_equal(DroppedPolicy.RETRY.field(), "retry")
    assert_equal(DroppedPolicy.CALLBACK.field(), "callback")
    assert_equal(String(DroppedPolicy.RETRY), "retry")
    assert_true(DroppedPolicy.RETRY == DroppedPolicy.RETRY)
    assert_true(DroppedPolicy.RETRY != DroppedPolicy.CALLBACK)


def test_an_older_servers_answer_on_the_wire_reports_both_dropped() raises:
    """The answer decoded from bytes an older server writes (the spec echoed
    without `retry` and `callback`) is reported as having dropped both."""
    var request = _sent(True, True)
    var wire = encode_proto(_answered(_older(True, True)))
    var answer = decode_proto[SubmitJobResponse](wire^)
    assert_equal(_fields(dropped_policies(request, answer)), "retry;callback;")


def main() raises:
    test_a_dropped_policy_is_reported()
    test_a_request_with_no_spec_reports_nothing()
    test_a_server_that_kept_one_and_dropped_the_other_reports_the_one_dropped()
    test_each_policy_has_its_field_name()
    test_an_older_servers_answer_on_the_wire_reports_both_dropped()
    print("test_dropped: PASS")
