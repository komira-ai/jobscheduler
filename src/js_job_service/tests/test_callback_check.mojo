# =============================================================================
# test_callback_check.mojo: the check of a submitted job's completion callback
# (js_job_service.callback_check), called directly and through the job's
# validation.
#
# The port of the callback cases of crates/js-lease-server/src/job_api/
# callback_tests.rs and submit_retry_tests.rs that the check alone decides:
# each callback it refuses is answered `field: <field>: <code>`, and each one it
# admits is recorded as given.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_callback import AddressRule, IpAddr
from js_jobs import CallbackKey, JobCallback
from js_proto.job import Callback as CallbackMsg
from js_proto.job import JobSpec as JobSpecMsg
from js_proto.job import RetryPolicy as RetryPolicyMsg
from js_types import SigningKey

from js_job_service.callback_check import callback
from js_job_service.validate import Fault, job
from js_job_service.validate_rig import CEILING_NS, repeat, wire


def _given(url: String, key_length: Int, deadline: Optional[UInt32]) -> CallbackMsg:
    var key = List[UInt8]()
    for _ in range(key_length):
        key.append(7)
    return CallbackMsg(url.copy(), key^, deadline.copy())


def _url(host: String) -> String:
    return String("https://", host, "/js-done/receiver-ref?token=receiver-secret")


def _cluster() -> AddressRule:
    return AddressRule([IpAddr.v4(10, 1, 2, 3)])


def _fault(given: CallbackMsg, rule: AddressRule) raises -> Fault:
    try:
        _ = callback(Optional[CallbackMsg](given.copy()), rule)
    except e:
        return e^
    raise Error("the callback is taken")


def _url_fault(url: String, code: String) raises:
    var got = _fault(_given(url, 32, None), _cluster())
    assert_equal(got, Fault.wire("spec.callback.url", code))
    assert_equal(got.status().message, String("field: spec.callback.url: ", code))


def test_no_callback_is_no_callback() raises:
    assert_false(Bool(callback(None, AddressRule.default())))


def test_each_bad_url_is_refused_with_its_code() raises:
    var longest = String("https://h.example/", repeat("p", 2048 - 18))
    _url_fault(_url("hooks.example").replace("https", "http"), "not-https")
    _url_fault(_url("user:pass@hooks.example"), "userinfo")
    _url_fault(String(_url("hooks.example"), "#frag"), "fragment")
    _url_fault("https:///x", "no-host")
    _url_fault(_url("hooks.example:0"), "bad-port")
    _url_fault(String(_url("hooks.example"), " x"), "not-printable-ascii")
    _url_fault(String(longest, "p"), "too-long")


def test_a_host_literal_the_address_rule_denies_is_refused() raises:
    var hosts: List[String] = [
        "127.0.0.1",
        "[::1]",
        "2130706433",
        "0x7f.1",
        "[::ffff:127.0.0.1]",
        "169.254.169.254",
        "168.63.129.16",
        "[fd00:ec2::254]",
        "100.100.100.200",
        "10.1.2.3",
    ]
    for host in hosts:
        _url_fault(_url(host), "refused-address")


def test_a_signing_key_of_the_wrong_length_is_refused() raises:
    var lengths: List[Int] = [0, 31, 65]
    for length in lengths:
        var got = _fault(
            _given(_url("hooks.example"), length, None), AddressRule.default()
        )
        assert_equal(got, Fault.wire("spec.callback.signingKey", "bad-length"))
        assert_equal(
            got.status().message, "field: spec.callback.signingKey: bad-length"
        )


def test_an_empty_callback_is_refused_for_its_url_first() raises:
    var empty = CallbackMsg(String(), List[UInt8](), None)
    assert_equal(
        _fault(empty, AddressRule.default()),
        Fault.wire("spec.callback.url", "not-https"),
    )


def test_the_url_is_judged_before_the_key() raises:
    var both = _given("http://hooks.example/x", 0, None)
    assert_equal(
        _fault(both, AddressRule.default()),
        Fault.wire("spec.callback.url", "not-https"),
    )


def test_a_refusal_repeats_nothing_of_the_callback() raises:
    var url = _url("127.0.0.1")
    var got = _fault(_given(url, 31, None), AddressRule.default())
    assert_equal(got.status().message, "field: spec.callback.url: refused-address")
    assert_false(got.status().message.find("receiver").or_else(-1) >= 0)


def _taken(given: CallbackMsg, rule: AddressRule) raises -> JobCallback:
    return callback(Optional[CallbackMsg](given.copy()), rule).value().copy()


def test_each_good_callback_is_recorded_as_given() raises:
    var urls: List[String] = [
        "https://hooks.example/js-done/7",
        "https://10.0.0.5:8443/x",
        "https://93.184.216.34/x",
        "https://[2606:4700::1111]/x",
        String("https://h.example/", repeat("p", 2048 - 18)),
    ]
    var lengths: List[Int] = [32, 64, 40, 33, 63]
    var deadlines = List[Optional[UInt32]]()
    deadlines.append(None)
    deadlines.append(Optional[UInt32](0))
    deadlines.append(Optional[UInt32](60))
    deadlines.append(None)
    deadlines.append(Optional[UInt32](86_400))
    for i in range(len(urls)):
        var given = _given(urls[i], lengths[i], deadlines[i])
        var kept = _taken(given, AddressRule.default())
        var expected = JobCallback(
            url=urls[i].copy(),
            key=CallbackKey.Key(SigningKey.new(given.signing_key.copy())),
            deadline_seconds=deadlines[i].copy(),
        )
        assert_true(kept == expected)
        assert_true(kept.key.is_key())


def test_the_cluster_rule_admits_a_name_and_denies_its_own_address_only() raises:
    var kept = _taken(_given("https://hooks.example/x", 32, None), _cluster())
    assert_equal(kept.url, "https://hooks.example/x")
    _url_fault(_url("10.1.2.3"), "refused-address")
    var other = _taken(_given("https://10.1.2.4/x", 32, None), _cluster())
    assert_equal(other.url, "https://10.1.2.4/x")


def test_a_job_with_a_callback_records_it_and_is_refused_for_a_bad_one() raises:
    var spec = wire("job-1")
    spec.callback = Optional[CallbackMsg](
        _given("https://hooks.example/js-done/secret-ref", 33, Optional[UInt32](60))
    )
    var checked = job(Optional[JobSpecMsg](spec.copy()), CEILING_NS, AddressRule.default())
    assert_equal(checked.spec.callback.value().url, "https://hooks.example/js-done/secret-ref")
    assert_true(Bool(checked.spec.callback.value().deadline_seconds))
    var bad = wire("job-1")
    bad.callback = Optional[CallbackMsg](
        _given("https://127.0.0.1/js-done/secret-ref", 33, None)
    )
    var refused: Optional[Fault] = None
    try:
        _ = job(Optional[JobSpecMsg](bad.copy()), CEILING_NS, AddressRule.default())
    except e:
        refused = Optional[Fault](e^)
    assert_equal(refused.value(), Fault.wire("spec.callback.url", "refused-address"))
    # The retry policy is judged before the callback.
    var both = wire("job-1")
    both.retry = Optional[RetryPolicyMsg](
        RetryPolicyMsg(3, Optional[UInt32](5), Optional[UInt32](4))
    )
    both.callback = Optional[CallbackMsg](_given("https://hooks.example/x", 31, None))
    var first: Optional[Fault] = None
    try:
        _ = job(Optional[JobSpecMsg](both.copy()), CEILING_NS, AddressRule.default())
    except e:
        first = Optional[Fault](e^)
    assert_equal(first.value(), Fault.field("spec.retry.maxBackoffSeconds"))


def main() raises:
    test_no_callback_is_no_callback()
    test_each_bad_url_is_refused_with_its_code()
    test_a_host_literal_the_address_rule_denies_is_refused()
    test_a_signing_key_of_the_wrong_length_is_refused()
    test_an_empty_callback_is_refused_for_its_url_first()
    test_the_url_is_judged_before_the_key()
    test_a_refusal_repeats_nothing_of_the_callback()
    test_each_good_callback_is_recorded_as_given()
    test_the_cluster_rule_admits_a_name_and_denies_its_own_address_only()
    test_a_job_with_a_callback_records_it_and_is_refused_for_a_bad_one()
    print("test_callback_check: PASS")
