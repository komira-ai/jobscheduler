# =============================================================================
# test_own_host.mojo: the values of the lease server's own-host routes
# (js_agent_admin.own_host).
#
# Ports the unit-level cases of crates/js-agent/src/own_host.rs and the range test of
# `RequestLimit` in crates/js-agent/tests/agent/update_hook/lease_port_transport.rs: a request
# limit is more than zero and at most an hour, in words that name the range; the four ways a
# lease call fails read as the Rust `Display` writes them; a host reading starts as a live host
# that holds nothing and is set aside by nothing. The routes over HTTP are in
# test_own_host_http.mojo.
#
# Differences from Rust, each tested here: the limit is counted in whole milliseconds (the
# transport's unit), so the smallest limit is 1 ms and not 1 ns.
#
# Catches: a limit that reaches the transport unchecked (zero fails every call unsent, a huge
# one overflows the deadline arithmetic), a range error that hides the value or the range, an
# unknown host worded as a refusal (which would send an operator to the wrong place), a refusal
# that loses the server's code, and a default limit that is not the agent's own.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_agent_core.transport import REQUEST_LIMIT_MS
from js_agent_admin.own_host import (
    HostReading,
    LeaseError,
    MAX_CORDON_SECS,
    MAX_REQUEST_LIMIT_MS,
    RequestLimit,
)

comptime UNKNOWN = "unknown host (409 unknown-host): the lease server has not heard this host say hello since it started"


def _refused_with(millis: UInt64) -> String:
    """The text of the refusal of the limit `millis`, or `accepted`."""
    try:
        _ = RequestLimit.new(millis)
    except e:
        return String(e)
    return String("accepted")


def test_the_longest_cordon_a_request_asks_for_is_an_hour() raises:
    """The server cuts a longer ask to an hour, and the verb's `--lease-secs` bound is the same
    number.

    Catches: a bound changed on one side only."""
    assert_equal(MAX_CORDON_SECS, UInt64(3600))
    assert_equal(MAX_REQUEST_LIMIT_MS, UInt64(3_600_000))


def test_a_request_limit_of_zero_or_past_the_maximum_is_refused_by_name() raises:
    """Zero, a millisecond past the maximum and the largest number are each refused with the
    value given, in words that name the range.

    Catches: a limit that reaches the transport unchecked."""
    for bad in [UInt64(0), MAX_REQUEST_LIMIT_MS + 1, UInt64.MAX]:
        var found = UInt64(1)
        try:
            _ = RequestLimit.new(bad)
        except e:
            found = e.millis
        assert_equal(found, bad)
    assert_equal(
        _refused_with(0),
        "a request limit must be more than zero and at most 3600s, not 0ns",
    )
    assert_equal(
        _refused_with(3_600_001),
        "a request limit must be more than zero and at most 3600s, not 3600.001s",
    )
    assert_equal(
        _refused_with(3_600_500),
        "a request limit must be more than zero and at most 3600s, not 3600.5s",
    )
    assert_equal(
        _refused_with(7_200_000),
        "a request limit must be more than zero and at most 3600s, not 7200s",
    )
    assert_equal(
        _refused_with(UInt64.MAX),
        "a request limit must be more than zero and at most 3600s, not 18446744073709551.615s",
    )


def test_a_request_limit_inside_the_range_is_kept_as_given() raises:
    """One millisecond, a second and the maximum are kept as given.

    Catches: an off-by-one at either end of the range."""
    for good in [UInt64(1), UInt64(1000), MAX_REQUEST_LIMIT_MS]:
        assert_equal(RequestLimit.new(good).millis(), good)


def test_the_default_limit_is_the_agents_own() raises:
    """The default is the limit the agent waits for one answer.

    Catches: a verb that waits for a different time than the agent."""
    assert_equal(RequestLimit.default().millis(), REQUEST_LIMIT_MS)
    assert_true(RequestLimit.default() == RequestLimit.new(REQUEST_LIMIT_MS))
    assert_false(RequestLimit.default() == RequestLimit.new(1))


def test_each_lease_error_reads_as_the_rust_display_writes_it() raises:
    """An unknown host, a refusal (by the server's code), an unreachable server and an answer
    that is not understood each read with their own words; the code and the text stay in
    `text` for a caller that decides by them.

    Catches: an unknown host worded as a refusal, and a refusal that loses its code."""
    assert_equal(String(LeaseError.unknown_host()), UNKNOWN)
    assert_equal(String(LeaseError.refused("invalid-cordon")), "refused: invalid-cordon")
    assert_equal(LeaseError.refused("invalid-cordon").text, "invalid-cordon")
    assert_equal(String(LeaseError.unreachable("cannot talk to x: down")), "cannot talk to x: down")
    assert_equal(String(LeaseError.unusable("the answer is not understood: x")), "the answer is not understood: x")
    assert_true(LeaseError.unknown_host().is_unknown_host())
    assert_true(LeaseError.refused("a").is_refused())
    assert_true(LeaseError.unreachable("a").is_unreachable())
    assert_true(LeaseError.unusable("a").is_unusable())
    assert_false(LeaseError.unusable("a").is_unreachable())


def test_lease_errors_compare_by_kind_and_text() raises:
    """Two errors are equal when their kind and text are.

    Catches: a refusal of one code taken for a refusal of another."""
    assert_true(LeaseError.refused("a") == LeaseError.refused("a"))
    assert_false(LeaseError.refused("a") == LeaseError.refused("b"))
    assert_false(LeaseError.refused("a") == LeaseError.unusable("a"))
    assert_true(LeaseError.unknown_host() == LeaseError.unknown_host())


def test_a_new_reading_is_a_live_host_that_holds_nothing() raises:
    """A reading made for an id is live, holds no lease, is not releasing, is not set aside and
    has no cordon, taint, version or runtime.

    Catches: a reading that starts busy, which every window of the verb would wait out."""
    var reading = HostReading.new("h-1")
    assert_equal(reading.id, "h-1")
    assert_equal(reading.state, "live")
    assert_equal(reading.epoch, UInt64(1))
    assert_equal(reading.leases, UInt64(0))
    assert_false(Bool(reading.lease))
    assert_false(reading.releasing)
    assert_false(Bool(reading.mark))
    assert_false(Bool(reading.cordon))
    assert_false(Bool(reading.taint))
    assert_false(Bool(reading.agent_version))
    assert_false(Bool(reading.runtime))


def main() raises:
    test_the_longest_cordon_a_request_asks_for_is_an_hour()
    test_a_request_limit_of_zero_or_past_the_maximum_is_refused_by_name()
    test_a_request_limit_inside_the_range_is_kept_as_given()
    test_the_default_limit_is_the_agents_own()
    test_each_lease_error_reads_as_the_rust_display_writes_it()
    test_lease_errors_compare_by_kind_and_text()
    test_a_new_reading_is_a_live_host_that_holds_nothing()
    print("test_own_host: PASS")
