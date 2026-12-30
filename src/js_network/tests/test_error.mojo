# =============================================================================
# test_error.mojo: the failures of a call to a remote API and the errors of a
# network mode, and what a contribution to a launch holds.
#
# The port of the inline test of crates/js-lease-server/src/network/mod.rs
# (only_transport_and_server_failures_are_transient), with the Rust `Debug` of
# a `Duration` that the key-lifetime text writes. Every name is read from the
# package root.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import Secret, SlotName

from js_network import ApiFailure, Contribution, NetworkError, SlotSecret, duration_debug


def _failures() -> List[ApiFailure]:
    """One failure of each kind, with a transport text and statuses."""
    var out = List[ApiFailure]()
    out.append(ApiFailure.transport(String("timed out")))
    out.append(ApiFailure.unavailable(503))
    out.append(ApiFailure.rejected(403))
    out.append(ApiFailure.unexpected(302))
    out.append(ApiFailure.malformed())
    return out^


def test_only_transport_and_server_failures_are_transient() raises:
    """Only a transport failure and a server error are worth repeating, through
    each error kind that wraps a failure; a misconfiguration, a client file
    fault and a refused key lifetime never are."""
    var expected: List[Bool] = [True, True, False, False, False]
    var failures = _failures()
    for i in range(len(failures)):
        var failure = failures[i].copy()
        assert_equal(failure.transient(), expected[i], String(failure))
        assert_equal(NetworkError.credentials(failure.copy()).transient(), expected[i])
        assert_equal(NetworkError.key_mint(failure.copy()).transient(), expected[i])
        assert_equal(NetworkError.device_delete(failure.copy()).transient(), expected[i])
    assert_false(NetworkError.misconfigured(String("x")).transient())
    assert_false(NetworkError.client_file(String("x")).transient())
    assert_false(NetworkError.key_lifetime(UInt64(0), UInt64(1)).transient())


def test_a_failure_is_equal_to_the_same_failure_only() raises:
    """Two failures are equal when their kind and what they carry are, and a
    status of one kind is not the same status of another."""
    assert_true(ApiFailure.rejected(403) == ApiFailure.rejected(403))
    assert_true(ApiFailure.rejected(403) != ApiFailure.rejected(404))
    assert_true(ApiFailure.rejected(503) != ApiFailure.unavailable(503))
    assert_true(ApiFailure.transport(String("a")) != ApiFailure.transport(String("b")))
    assert_true(ApiFailure.malformed() == ApiFailure.malformed())
    assert_equal(ApiFailure.rejected(403).kind, ApiFailure.REJECTED)
    assert_equal(ApiFailure.unavailable(503).status, 503)


def test_a_failure_writes_the_step_and_the_status() raises:
    """The text of each failure kind is the documented one."""
    assert_equal(String(ApiFailure.transport(String("x"))), "the request failed: x")
    assert_equal(String(ApiFailure.rejected(403)), "refused with status 403")
    assert_equal(String(ApiFailure.unavailable(503)), "server error, status 503")
    assert_equal(String(ApiFailure.unexpected(302)), "unexpected status 302")
    assert_equal(String(ApiFailure.malformed()), "the answer is malformed")


def test_error_messages_name_the_step_and_the_status() raises:
    """Each error writes `network:` and the step that failed, then the failure
    it wraps."""
    assert_equal(
        String(NetworkError.key_mint(ApiFailure.rejected(403))),
        "network: key mint failed: refused with status 403",
    )
    assert_equal(
        String(NetworkError.credentials(ApiFailure.unexpected(302))),
        "network: credentials failed: unexpected status 302",
    )
    assert_equal(
        String(NetworkError.device_delete(ApiFailure.unavailable(503))),
        "network: device delete failed: server error, status 503",
    )
    assert_equal(
        String(NetworkError.device_delete(ApiFailure.malformed())),
        "network: device delete failed: the answer is malformed",
    )
    assert_equal(
        String(NetworkError.credentials(ApiFailure.transport(String("x")))),
        "network: credentials failed: the request failed: x",
    )
    assert_equal(String(NetworkError.misconfigured(String("bad"))), "network: bad")
    assert_equal(
        String(NetworkError.client_file(String("/p: not a file"))),
        "network: oauth client file: /p: not a file",
    )


def test_an_error_keeps_its_kind_and_what_it_wraps() raises:
    """The kind, the text and the failure of an error are those it was made
    with, and the kinds differ."""
    var mint = NetworkError.key_mint(ApiFailure.rejected(403))
    assert_equal(mint.kind, NetworkError.KEY_MINT)
    assert_true(mint.failure == ApiFailure.rejected(403))
    assert_equal(NetworkError.credentials(ApiFailure.malformed()).kind, NetworkError.CREDENTIALS)
    assert_equal(NetworkError.device_delete(ApiFailure.malformed()).kind, NetworkError.DEVICE_DELETE)
    var plain = NetworkError.misconfigured(String("why"))
    assert_equal(plain.kind, NetworkError.MISCONFIGURED)
    assert_equal(plain.text, "why")
    assert_equal(NetworkError.client_file(String("why")).kind, NetworkError.CLIENT_FILE)
    var lifetime = NetworkError.key_lifetime(UInt64(1_500_000_000), UInt64(3600))
    assert_equal(lifetime.kind, NetworkError.KEY_LIFETIME)
    assert_equal(lifetime.asked_ns, UInt64(1_500_000_000))
    assert_equal(lifetime.max_secs, UInt64(3600))
    assert_true(NetworkError.misconfigured(String("a")) == NetworkError.misconfigured(String("a")))
    assert_true(NetworkError.misconfigured(String("a")) != NetworkError.client_file(String("a")))
    assert_true(NetworkError.misconfigured(String("a")) != NetworkError.misconfigured(String("b")))


def test_key_lifetime_message_writes_the_duration_like_rust() raises:
    """The key-lifetime text names the longest lifetime in seconds and the one
    asked for as Rust's `Debug` of a `Duration` writes it."""
    var asked: List[UInt64] = [
        UInt64(0),
        UInt64(999_000_000),
        UInt64(3601) * UInt64(1_000_000_000),
        UInt64(1_500_000_000),
    ]
    var shown: List[String] = ["0ns", "999ms", "3601s", "1.5s"]
    for i in range(len(asked)):
        assert_equal(
            String(NetworkError.key_lifetime(asked[i], UInt64(3600))),
            "network: a key may be valid for 1 to 3600 seconds, not " + shown[i],
        )


def test_a_duration_is_written_in_the_unit_rust_picks() raises:
    """`duration_debug` is the `{:?}` of a `Duration`: whole seconds, then
    milliseconds, microseconds and nanoseconds, with a fraction only when
    the value has one."""
    assert_equal(duration_debug(UInt64(0)), "0ns")
    assert_equal(duration_debug(UInt64(1)), "1ns")
    assert_equal(duration_debug(UInt64(999)), "999ns")
    assert_equal(duration_debug(UInt64(1_500)), "1.5µs")
    assert_equal(duration_debug(UInt64(1_000_000)), "1ms")
    assert_equal(duration_debug(UInt64(999_000_000)), "999ms")
    assert_equal(duration_debug(UInt64(1_000_000_000)), "1s")
    assert_equal(duration_debug(UInt64(1_500_000_000)), "1.5s")
    assert_equal(duration_debug(UInt64(3601) * UInt64(1_000_000_000)), "3601s")


def test_an_empty_contribution_has_no_step_and_no_secret() raises:
    """`Contribution.empty()` holds no boot step and no secret."""
    var empty = Contribution.empty()
    assert_equal(len(empty.steps), 0)
    assert_equal(len(empty.secrets), 0)


def test_a_contribution_writes_its_secret_as_stars() raises:
    """A contribution that holds a secret writes `***` for it and never its
    text."""
    var contribution = Contribution.empty()
    contribution.secrets.append(SlotSecret(SlotName(String("slot-a")), Secret(String("topsecret-value"))))
    var shown = String(contribution)
    assert_true(shown.find("***") >= 0, shown)
    assert_true(shown.find("topsecret-value") < 0, shown)
    assert_true(shown.find("slot-a") >= 0, shown)


def test_a_contribution_with_two_secrets_writes_both_slots() raises:
    """Each secret of a contribution is written by its slot with `***`, the
    slots told apart by a comma."""
    var contribution = Contribution.empty()
    contribution.secrets.append(SlotSecret(SlotName(String("slot-a")), Secret(String("first-secret"))))
    contribution.secrets.append(SlotSecret(SlotName(String("slot-b")), Secret(String("second-secret"))))
    assert_equal(
        String(contribution),
        'Contribution { steps: [], secrets: [(SlotName("slot-a"), ***), (SlotName("slot-b"), ***)] }',
    )


def main() raises:
    test_only_transport_and_server_failures_are_transient()
    test_a_failure_is_equal_to_the_same_failure_only()
    test_a_failure_writes_the_step_and_the_status()
    test_error_messages_name_the_step_and_the_status()
    test_an_error_keeps_its_kind_and_what_it_wraps()
    test_key_lifetime_message_writes_the_duration_like_rust()
    test_a_duration_is_written_in_the_unit_rust_picks()
    test_an_empty_contribution_has_no_step_and_no_secret()
    test_a_contribution_writes_its_secret_as_stars()
    test_a_contribution_with_two_secrets_writes_both_slots()
    print("test_error: PASS")
