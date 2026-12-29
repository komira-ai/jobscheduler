# Ported from the inline tests of crates/js-registry/src/session.rs, with
# Mojo-only cases for the session sources.

from std.testing import assert_equal, assert_false, assert_true

from js_registry import SequentialSessions, session_digest
from js_registry.session import SECRET_BYTES, OsSessions, SessionDigest, secret_text


# (ported)
def test_a_digest_is_redacted_and_matches_only_its_secret() raises:
    var digest = SessionDigest.of("secret")
    assert_equal(String(digest), "SessionDigest(..)")
    assert_true(digest.matches("secret"))
    assert_false(digest.matches("secreT"))
    assert_false(digest.matches(""))


# (ported)
def test_the_exported_digest_round_trips_through_its_bytes() raises:
    var rebuilt = SessionDigest.from_bytes(session_digest("secret"))
    assert_true(rebuilt.matches("secret"))
    assert_false(rebuilt.matches("other"))


def test_sequential_secrets_count_from_one_in_the_last_bytes() raises:
    var sessions = SequentialSessions()
    var first = sessions.fresh().value().copy()
    var second = sessions.fresh().value().copy()
    assert_equal(len(first), SECRET_BYTES)
    assert_equal(Int(first[SECRET_BYTES - 1]), 1)
    assert_equal(Int(second[SECRET_BYTES - 1]), 2)
    assert_equal(Int(first[0]), 0)
    assert_equal(secret_text(first).byte_length(), 64)


def test_a_copy_of_a_sequential_source_shares_its_count() raises:
    var sessions = SequentialSessions()
    var other = sessions.copy()
    _ = sessions.fresh()
    var next = other.fresh().value().copy()
    assert_equal(Int(next[SECRET_BYTES - 1]), 2)


def test_the_os_source_issues_distinct_wire_valid_secrets() raises:
    var sessions = OsSessions()
    var a = secret_text(sessions.fresh().value())
    var b = secret_text(sessions.fresh().value())
    assert_true(a != b)
    assert_equal(a.byte_length(), 64)
    for byte in a.as_bytes():
        var c = Int(byte)
        assert_true((c >= 48 and c <= 57) or (c >= 97 and c <= 102))


def main() raises:
    test_a_digest_is_redacted_and_matches_only_its_secret()
    test_the_exported_digest_round_trips_through_its_bytes()
    test_sequential_secrets_count_from_one_in_the_last_bytes()
    test_a_copy_of_a_sequential_source_shares_its_count()
    test_the_os_source_issues_distinct_wire_valid_secrets()
    print("test_session: PASS")
