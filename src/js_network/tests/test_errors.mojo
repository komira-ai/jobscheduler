# =============================================================================
# test_errors.mojo: the failures of the network layer, their words and which of
# them are worth repeating (js_network.mode).
#
# The port of the inline test of crates/js-lease-server/src/network/mod.rs
# (`only_transport_and_server_failures_are_transient`), every assertion kept:
# the transient rule through each error kind that wraps a failure, and the
# text of the errors and of the failures. Added: the key-lifetime error, whose
# text prints the duration asked as Rust's `Debug` of a `Duration` does (the
# Rust tests reach that text through the lifetime case of tailscale_mint.rs),
# and the texts of the errors that have no wrapped failure.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_network import ApiFailure, Contribution, NetworkError
from js_network.mode import debug_duration


def _failures() -> List[ApiFailure]:
    var out = List[ApiFailure]()
    out.append(ApiFailure.Transport("timed out"))
    out.append(ApiFailure.Unavailable(503))
    out.append(ApiFailure.Rejected(403))
    out.append(ApiFailure.Unexpected(302))
    out.append(ApiFailure.Malformed())
    return out^


def test_only_transport_and_server_failures_are_transient() raises:
    """Asserts that only a transport failure and a server error are worth
    repeating, and that each error kind that wraps a failure answers as its
    failure does. Catches a refusal or a malformed answer that would be retried,
    and a kind that forgets to ask its failure."""
    var transient = List[Bool]()
    transient.append(True)
    transient.append(True)
    transient.append(False)
    transient.append(False)
    transient.append(False)
    var failures = _failures()
    for i in range(len(failures)):
        var failure = failures[i].copy()
        assert_equal(failure.transient(), transient[i], String(failure))
        assert_equal(NetworkError.Credentials(failure.copy()).transient(), transient[i])
        assert_equal(NetworkError.KeyMint(failure.copy()).transient(), transient[i])
        assert_equal(NetworkError.DeviceDelete(failure.copy()).transient(), transient[i])


def test_the_other_errors_are_never_transient() raises:
    """Asserts that a misconfiguration, an unusable client file and a key lifetime
    out of range are never worth repeating. Catches a retry loop over an error
    that only a change of configuration can fix."""
    assert_false(NetworkError.Misconfigured("x").transient())
    assert_false(NetworkError.ClientFile("x").transient())
    assert_false(NetworkError.KeyLifetime(0, 1).transient())


def test_the_failures_read_as_their_words() raises:
    """Asserts the text of each failure, none of which holds an answer's body.
    Catches a failure whose text gained a body or lost its status."""
    assert_equal(String(ApiFailure.Transport("x")), "the request failed: x")
    assert_equal(String(ApiFailure.Rejected(403)), "refused with status 403")
    assert_equal(String(ApiFailure.Unavailable(503)), "server error, status 503")
    assert_equal(String(ApiFailure.Unexpected(302)), "unexpected status 302")
    assert_equal(String(ApiFailure.Malformed()), "the answer is malformed")


def test_an_error_names_the_step_and_the_status() raises:
    """Asserts the whole text of each error that wraps a failure, which is the
    text of the status page. Catches an error that names the wrong step."""
    assert_equal(
        String(NetworkError.KeyMint(ApiFailure.Rejected(403))),
        "network: key mint failed: refused with status 403",
    )
    assert_equal(
        String(NetworkError.Credentials(ApiFailure.Unexpected(302))),
        "network: credentials failed: unexpected status 302",
    )
    assert_equal(
        String(NetworkError.DeviceDelete(ApiFailure.Unavailable(503))),
        "network: device delete failed: server error, status 503",
    )
    assert_equal(
        String(NetworkError.DeviceDelete(ApiFailure.Malformed())),
        "network: device delete failed: the answer is malformed",
    )
    assert_equal(
        String(NetworkError.Credentials(ApiFailure.Transport("x"))),
        "network: credentials failed: the request failed: x",
    )


def test_the_errors_without_a_failure_read_as_their_words() raises:
    """Asserts the text of the misconfiguration and of the client-file error.
    Catches a prefix that moved."""
    assert_equal(String(NetworkError.Misconfigured("bad tag")), "network: bad tag")
    assert_equal(String(NetworkError.ClientFile("why")), "network: oauth client file: why")


def test_a_key_lifetime_error_prints_the_duration_asked_as_rust_does() raises:
    """Asserts the text of the key-lifetime error for a zero, a sub-second and an
    over-the-limit duration, whole and fractional: a duration prints in the
    largest unit it fills, with its fraction and without trailing zeros. Catches
    a duration printed in one unit or with a trailing zero."""
    assert_equal(
        String(NetworkError.KeyLifetime(0, 3600)),
        "network: a key may be valid for 1 to 3600 seconds, not 0ns",
    )
    assert_equal(
        String(NetworkError.KeyLifetime(999_000_000, 3600)),
        "network: a key may be valid for 1 to 3600 seconds, not 999ms",
    )
    assert_equal(
        String(NetworkError.KeyLifetime(3_601_000_000_000, 3600)),
        "network: a key may be valid for 1 to 3600 seconds, not 3601s",
    )
    assert_equal(
        String(NetworkError.KeyLifetime(1_500_000_000, 3600)),
        "network: a key may be valid for 1 to 3600 seconds, not 1.5s",
    )


def test_a_duration_prints_in_the_largest_unit_it_fills() raises:
    """Asserts `debug_duration` at each unit's edges: nanoseconds under a
    microsecond, microseconds under a millisecond, milliseconds under a second,
    seconds above, with the fraction of the unit and no trailing zero. Catches a
    unit boundary off by one and a fraction that keeps its zeros."""
    assert_equal(debug_duration(0), "0ns")
    assert_equal(debug_duration(1), "1ns")
    assert_equal(debug_duration(999), "999ns")
    assert_equal(debug_duration(1_000), "1µs")
    assert_equal(debug_duration(1_500), "1.5µs")
    assert_equal(debug_duration(999_999), "999.999µs")
    assert_equal(debug_duration(1_000_000), "1ms")
    assert_equal(debug_duration(1_000_001), "1.000001ms")
    assert_equal(debug_duration(999_000_000), "999ms")
    assert_equal(debug_duration(1_000_000_000), "1s")
    assert_equal(debug_duration(1_500_000_000), "1.5s")
    assert_equal(debug_duration(100_000_000_001), "100.000000001s")
    assert_equal(debug_duration(3_601_000_000_000), "3601s")
    assert_equal(debug_duration(UInt64.MAX), "18446744073.709551615s")


def test_an_empty_contribution_holds_nothing() raises:
    """Asserts that `Contribution.empty()` has no step and no secret. Catches a
    default mode that adds a step."""
    var empty = Contribution.empty()
    assert_equal(len(empty.steps), 0)
    assert_equal(len(empty.secrets), 0)


def main() raises:
    test_only_transport_and_server_failures_are_transient()
    test_the_other_errors_are_never_transient()
    test_the_failures_read_as_their_words()
    test_an_error_names_the_step_and_the_status()
    test_the_errors_without_a_failure_read_as_their_words()
    test_a_key_lifetime_error_prints_the_duration_asked_as_rust_does()
    test_a_duration_prints_in_the_largest_unit_it_fills()
    test_an_empty_contribution_holds_nothing()
    print("test_errors: PASS")
