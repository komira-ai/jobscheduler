# =============================================================================
# test_fake.mojo: the fake minter and the scripted transport that tests of code that mints use.
#
# The port of crates/js-logmint/tests/logmint/fake.rs (`a_fake_minter_can_be_scripted`) and of the minter-side
# behaviour of crates/js-logmint/src/fake.rs. The Rust fake issues credentials from js-logstore's fake store, which is
# not ported; the Mojo fake issues credentials of its own that carry the policy text, which is what a test of a
# credential's scope reads (test_scope.mojo): access key id `FAKEMINT<n>` and secret `fake-secret-<n>` for the n-th
# credential issued (from 1; a failed mint does not count), the session token the policy `policy()` builds for the
# request's host prefix, and the expiry the clock's now plus the lifetime. `ScriptedTransport` stands for the STS: it
# answers what it was given, in order, and records what it was sent.
#
# Cases not ported, with the reason: `block`, `release` and `wait_for_held` (the Rust fake holds a mint on a thread
# until it is released; the Mojo fake has no blocking mint, as komira has no detached thread to hold one on),
# `expire_all` and `store` (they act on js-logstore's fake store), and the puts of the minted credentials against it
# (the store side).
# =============================================================================

from std.testing import assert_equal, assert_true

from aws_core import Header
from clock import ManualClock

from js_logmint import (
    Bucket,
    LogPrefix,
    MintError,
    MintRequest,
    Minter,
    Refusal,
    StsRequest,
    TransportError,
    Unavailable,
    policy,
)
from js_logmint.fake import FakeMinter, ScriptedTransport

comptime _SEC: UInt64 = 1_000_000_000
comptime _START: UInt64 = 1_800_000_000


def _request(prefix: String, host: String, ttl: UInt64 = 3600) raises -> MintRequest:
    return MintRequest(Bucket.new("logs"), LogPrefix.new(prefix), host, ttl)


def _down() -> MintError:
    return MintError.unavailable(Unavailable.transport(TransportError.Timeout))


def test_a_fake_minter_can_be_scripted() raises:
    """Asserts the script: `fail_next(2, error)` answers the next two mints with that error and the third mints; calls are
    counted per host, failed ones included, and every request is recorded in order; a credential carries the policy
    text of the host's prefix as its session token, expires at the clock's now plus the lifetime, and is named by its
    place among the credentials issued. Catches a script that does not take effect and a count shared between hosts."""
    var clock = ManualClock(start_ns=_START * _SEC)
    var minter = FakeMinter[ManualClock](clock.copy())
    minter.fail_next(2, _down())
    var first = _request("a/b", "host-1")
    var errors = 0
    for _ in range(2):
        try:
            _ = minter.mint(first.copy())
        except e:
            errors += 1
            assert_true(e == _down(), String(e))
    assert_equal(errors, 2)
    var credential = minter.mint(first.copy())
    assert_equal(minter.calls("host-1"), 3)
    assert_equal(minter.calls("host-2"), 0)
    assert_equal(credential.access_key_id, "FAKEMINT1")
    assert_equal(credential.secret_access_key, "fake-secret-1")
    assert_equal(credential.session_token.value(), policy(first.bucket, first.host_prefix()))
    assert_equal(credential.expires_at_ns, (_START + 3600) * _SEC)

    clock.advance_ns(30 * _SEC)
    var second = _request("a/b", "host-2", ttl=900)
    var later = minter.mint(second.copy())
    assert_equal(later.access_key_id, "FAKEMINT2")
    assert_equal(later.secret_access_key, "fake-secret-2")
    assert_equal(later.expires_at_ns, (_START + 930) * _SEC)
    assert_equal(later.session_token.value(), policy(second.bucket, second.host_prefix()))
    assert_true(credential != later)
    assert_equal(minter.calls("host-1"), 3)
    assert_equal(minter.calls("host-2"), 1)
    var seen = minter.requests()
    assert_equal(len(seen), 4)
    assert_true(seen[0] == first and seen[1] == first and seen[2] == first and seen[3] == second)


def test_a_scripted_error_is_taken_before_the_request_is_looked_at() raises:
    """Asserts that a request whose host prefix cannot be built is answered `Refused` (`the host's prefix is longer than the
    object layout allows`) and is still counted and recorded, that a scripted failure is answered in its place, and that
    the next mint is the first credential issued. Catches a fake that skips its count on a refusal, or that issues a
    credential for a prefix the layout refuses."""
    var minter = FakeMinter[ManualClock](ManualClock(start_ns=_START * _SEC))
    var long_prefix = String("")
    for _ in range(500):
        long_prefix += "p"
    var crowded = MintRequest(Bucket.new("logs"), LogPrefix.new(long_prefix), "host-1", UInt64(3600))
    var refused = False
    try:
        _ = minter.mint(crowded.copy())
    except e:
        refused = True
        assert_true(
            e == MintError.refused(Refusal.answer("the host's prefix is longer than the object layout allows")),
            String(e),
        )
    assert_true(refused)
    assert_equal(minter.calls("host-1"), 1)
    minter.fail_next(1, _down())
    var scripted = False
    try:
        _ = minter.mint(crowded.copy())
    except e:
        scripted = True
        assert_true(e == _down(), String(e))
    assert_true(scripted)
    assert_equal(minter.calls("host-1"), 2)
    var first = minter.mint(_request("a/b", "host-1"))
    assert_equal(first.access_key_id, "FAKEMINT1")
    assert_equal(len(minter.requests()), 3)


def test_a_copy_of_the_fake_shares_what_it_keeps() raises:
    """Asserts that the handle a test keeps and the copy it hands to code under test see the same record, the same
    counts, the same script and the same numbering. Catches a copy that records on its own."""
    var kept = FakeMinter[ManualClock](ManualClock(start_ns=_START * _SEC))
    var handed = kept.copy()
    kept.fail_next(1, _down())
    var failed = False
    try:
        _ = handed.mint(_request("a/b", "host-1"))
    except e:
        failed = True
    assert_true(failed)
    _ = handed.mint(_request("a/b", "host-1"))
    var third = kept.mint(_request("a/b", "host-2"))
    assert_equal(third.access_key_id, "FAKEMINT2")
    assert_equal(kept.calls("host-1"), 2)
    assert_equal(handed.calls("host-2"), 1)
    assert_equal(len(handed.requests()), 3)


def test_the_scripted_transport_answers_in_order_and_records_what_it_is_sent() raises:
    """Asserts that the scripted transport answers its scripted answers in the order given (text, bytes, then a failure),
    that every request sent is recorded in order with its method, URL, headers and body, and that a copy shares the
    script and the record. Catches a transport that answers out of order or loses a request."""
    var transport = ScriptedTransport()
    transport.push_text(200, "one")
    transport.push_bytes(503, [UInt8(0xFF), UInt8(0x41)])
    transport.push_failure(TransportError.Timeout)
    var copy = transport.copy()
    var request = StsRequest("POST", "https://store.example.com/", List[Header](), "body")
    var a = copy.send(request.copy())
    assert_equal(a.status, 200)
    assert_equal(String(StringSlice(unsafe_from_utf8=Span(a.body))), "one")
    var b = transport.send(request.copy())
    assert_equal(b.status, 503)
    assert_equal(len(b.body), 2)
    assert_equal(Int(b.body[0]), 0xFF)
    var timed_out = False
    try:
        _ = copy.send(request.copy())
    except e:
        timed_out = True
        assert_true(e == TransportError.Timeout, String(e))
    assert_true(timed_out)
    assert_equal(len(transport.sent()), 3)
    assert_equal(transport.sent()[2].url, "https://store.example.com/")
    assert_equal(transport.sent()[0].body, "body")
    assert_equal(transport.sent()[0].method, "POST")


def test_a_transport_with_no_answer_left_fails_its_exchange() raises:
    """Asserts that a scripted transport asked for more than it was given raises `TransportError.Exchange` (and still
    records the request), rather than answering something invented. Catches a test that passes on an answer nobody
    wrote."""
    var transport = ScriptedTransport()
    var request = StsRequest("POST", "https://store.example.com/", List[Header](), "")
    var failed = False
    try:
        _ = transport.send(request.copy())
    except e:
        failed = True
        assert_true(e == TransportError.Exchange, String(e))
    assert_true(failed)
    assert_equal(len(transport.sent()), 1)


def main() raises:
    test_a_fake_minter_can_be_scripted()
    test_a_scripted_error_is_taken_before_the_request_is_looked_at()
    test_a_copy_of_the_fake_shares_what_it_keeps()
    test_the_scripted_transport_answers_in_order_and_records_what_it_is_sent()
    test_a_transport_with_no_answer_left_fails_its_exchange()
    print("test_fak: PASS")
