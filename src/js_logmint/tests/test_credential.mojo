# =============================================================================
# test_credential.mojo: the credential, the mint request and the errors of a mint, and the words they write.
#
# The port of the texts and the secret rules of crates/js-logmint/src/lib.rs (`MintError`, `Refusal`, `MintRequest::host_prefix`),
# crates/js-logmint/tests/logmint/sts_answers.rs (the `texts` table of `errors_are_classified_by_code_not_by_message`)
# and of crates/js-logstore/src/credential.rs and error.rs (`Credential`'s Debug, `Unavailable`, `TransportError`'s
# Display) as the mint uses them. The Rust crate writes a Debug and a Display; here `String(x)` is the Display and
# `write_to` of `Credential` is the Debug form, `Credential { access_key_id: "..", .. }`.
#
# Time: a `Credential` carries `expires_at_ns`, nanoseconds since the Unix epoch (Rust's SystemTime), so an expiry with a
# fraction of a second (test_sts_answers.mojo) is kept; a `PrefixGrant` carries whole seconds
# (test_presigned.mojo). A `MintRequest` carries `ttl_secs` (Rust's Duration, of which the mint uses the whole seconds).
#
# Cases not ported: the Rust `Credential::is_expired` (the store side's, js-logstore).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_logmint import (
    Bucket,
    Credential,
    LogPrefix,
    MintError,
    MintRequest,
    Refusal,
    TransportError,
    Unavailable,
)


def _rep(piece: String, count: Int) -> String:
    var out = String("")
    for _ in range(count):
        out += piece
    return out^


def _request(prefix: String, host: String) raises -> MintRequest:
    return MintRequest(Bucket.new("logs"), LogPrefix.new(prefix), host, UInt64(3600))


def test_a_credential_writes_its_key_id_and_never_its_secret_or_token() raises:
    """Asserts that a credential's text is exactly `Credential { access_key_id: "AKIDMINT", .. }`: the secret access key
    and the session token appear nowhere in it, for a credential with a token and one without. Catches a secret printed
    by a log line or an error."""
    var with_token = Credential("AKIDMINT", "mint-secret-access-key", Optional[String]("session-token-value"), UInt64(5))
    var without = Credential("AKIDMINT", "mint-secret-access-key", Optional[String](), UInt64(5))
    var shown = String(with_token)
    assert_equal(shown, 'Credential { access_key_id: "AKIDMINT", .. }')
    assert_equal(String(without), 'Credential { access_key_id: "AKIDMINT", .. }')
    assert_false("mint-secret-access-key" in shown)
    assert_false("session-token-value" in shown)


def test_two_credentials_are_equal_only_when_every_field_is() raises:
    """Asserts that credentials compare on the key id, the secret, the token (present or not) and the expiry. Catches an
    equality that ignores a field, which would make a test of a minted credential pass on the wrong one."""
    var base = Credential("K", "S", Optional[String]("T"), UInt64(9))
    assert_true(base == Credential("K", "S", Optional[String]("T"), UInt64(9)))
    assert_true(base != Credential("K2", "S", Optional[String]("T"), UInt64(9)))
    assert_true(base != Credential("K", "S2", Optional[String]("T"), UInt64(9)))
    assert_true(base != Credential("K", "S", Optional[String]("T2"), UInt64(9)))
    assert_true(base != Credential("K", "S", Optional[String](), UInt64(9)))
    assert_true(base != Credential("K", "S", Optional[String]("T"), UInt64(10)))


def test_a_transport_failure_reads_as_its_kind_only() raises:
    """Asserts the text of each kind of transport failure, as Rust's `TransportError` writes it: a timeout, a connection
    failure naming the kind of error (`ConnectionRefused`), an answer too long, a request that cannot be sent, and a
    failed exchange; and that two failures of one kind but another io kind differ. Catches a text that carries a URL, a
    header or a body."""
    assert_equal(String(TransportError.Timeout), "the store did not answer in time")
    assert_equal(String(TransportError.io("ConnectionRefused")), "the connection failed (ConnectionRefused)")
    assert_equal(String(TransportError.TooLarge), "the answer is longer than the transport reads")
    assert_equal(String(TransportError.Request), "the request cannot be sent as given")
    assert_equal(String(TransportError.Exchange), "the exchange failed")
    assert_true(TransportError.io("ConnectionRefused") == TransportError.io("ConnectionRefused"))
    assert_true(TransportError.io("ConnectionRefused") != TransportError.io("TimedOut"))
    assert_true(TransportError.Timeout != TransportError.Exchange)


def test_each_mint_error_reads_as_its_words() raises:
    """Asserts the exact text of every error a mint answers: `the STS is unavailable: status 503, code
    `ServiceUnavailable``, `the STS is unavailable: the store did not answer in time`, `the STS refused the mint: status
    403, code `AccessDenied``, and `the STS refused the mint: why`; that a status answered as unavailable and the same
    status answered as refused are different errors; and that the texts name the class, the status and the code only.
    Catches a text that changed under a caller who tells errors apart by their words in the operator's log."""
    var unavailable = MintError.unavailable(Unavailable.status(503, "ServiceUnavailable"))
    assert_equal(String(unavailable), "the STS is unavailable: status 503, code `ServiceUnavailable`")
    assert_equal(
        String(MintError.unavailable(Unavailable.transport(TransportError.Timeout))),
        "the STS is unavailable: the store did not answer in time",
    )
    var refused = MintError.refused(Refusal.status(403, "AccessDenied"))
    assert_equal(String(refused), "the STS refused the mint: status 403, code `AccessDenied`")
    assert_equal(String(MintError.refused(Refusal.answer("why"))), "the STS refused the mint: why")
    assert_equal(String(Unavailable.status(429, "")), "status 429, code ``")
    assert_equal(String(Refusal.status(302, "")), "status 302, code ``")
    assert_equal(String(Refusal.answer("why")), "why")
    assert_true(unavailable != MintError.refused(Refusal.status(503, "ServiceUnavailable")))
    assert_true(refused == MintError.refused(Refusal.status(403, "AccessDenied")))
    assert_true(refused != MintError.refused(Refusal.status(403, "Other")))
    assert_true(refused != MintError.refused(Refusal.status(400, "AccessDenied")))
    assert_true(MintError.refused(Refusal.answer("a")) != MintError.refused(Refusal.answer("b")))
    assert_true(
        MintError.unavailable(Unavailable.transport(TransportError.Timeout))
        != MintError.unavailable(Unavailable.status(500, ""))
    )


def test_the_hosts_prefix_of_a_request_is_the_log_prefix_and_the_hosts_segment() raises:
    """Asserts that a request's host prefix is the log prefix and `js-<32 hex>/` of its host (`a/b/js-4a17.../`, and
    `js-4a17.../` for no log prefix), and that a log prefix with no room for the segment is a `Refused` answer with the
    text `the host's prefix is longer than the object layout allows`, not an `Unavailable` one: retrying cannot help.
    Catches a prefix that is not the host's own, and a configuration mistake answered as a transient failure."""
    assert_equal(_request("a/b", "host-1").host_prefix().as_str(), "a/b/js-4a1796ac493525ff45c4e74eef19d7a3/")
    assert_equal(_request("", "host-1").host_prefix().as_str(), "js-4a1796ac493525ff45c4e74eef19d7a3/")
    var crowded = MintRequest(Bucket.new("logs"), LogPrefix.new(_rep("p", 500)), "host-1", UInt64(3600))
    var refused = False
    try:
        _ = crowded.host_prefix()
    except e:
        refused = True
        assert_true(
            e == MintError.refused(Refusal.answer("the host's prefix is longer than the object layout allows")),
            String(e),
        )
        assert_equal(String(e), "the STS refused the mint: the host's prefix is longer than the object layout allows")
    assert_true(refused, "a prefix with no room for the host's segment was taken")


def test_a_request_compares_on_every_field() raises:
    """Asserts that two requests are equal only when the bucket, the log prefix, the host and the lifetime are. Catches a
    request equality that ignores a field, on which the fake minter's record would be checked."""
    var base = _request("a/b", "host-1")
    assert_true(base == _request("a/b", "host-1"))
    assert_true(base != _request("a/c", "host-1"))
    assert_true(base != _request("a/b", "host-2"))
    assert_true(base != MintRequest(Bucket.new("other"), LogPrefix.new("a/b"), "host-1", UInt64(3600)))
    assert_true(base != MintRequest(Bucket.new("logs"), LogPrefix.new("a/b"), "host-1", UInt64(3601)))


def main() raises:
    test_a_credential_writes_its_key_id_and_never_its_secret_or_token()
    test_two_credentials_are_equal_only_when_every_field_is()
    test_a_transport_failure_reads_as_its_kind_only()
    test_each_mint_error_reads_as_its_words()
    test_the_hosts_prefix_of_a_request_is_the_log_prefix_and_the_hosts_segment()
    test_a_request_compares_on_every_field()
    print("test_credentia: PASS")
