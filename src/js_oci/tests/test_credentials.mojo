# =============================================================================
# test_credentials.mojo: the user name and password a registry's token realm
# takes as HTTP basic auth.
#
# The ported tests of crates/js-oci/src/credentials.rs
# (`the_header_is_basic_auth_of_user_and_password`,
# `a_user_or_password_that_cannot_be_sent_is_refused`,
# `debug_prints_nothing_of_the_secret`).
#
# Differences from the Rust tests: `Credentials(user, password)` is the
# constructor (Rust `Credentials::new`); the redacted form is what `String(...)`
# and `repr(...)` give, the two ways a Mojo value is printed; and the error text
# holding none of the input is asserted for each refusal (the Rust test asserts
# the text whole, which holds none of it either).
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import Credentials, OciError, OciErrorKind


def _refusal(user: String, password: String) -> OciError:
    """What `Credentials(user, password)` raises; `NONE` when it accepted them."""
    try:
        _ = Credentials(user, password)
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def test_the_header_is_basic_auth_of_user_and_password() raises:
    var made = Credentials("Aladdin", "open sesame")
    assert_equal(made.header(), "Basic QWxhZGRpbjpvcGVuIHNlc2FtZQ==")
    var colon = Credentials("u", "a:b")
    assert_equal(colon.header(), "Basic dTphOmI=")
    assert_true(made == Credentials("Aladdin", "open sesame"))
    assert_false(made == colon)


def test_a_user_or_password_that_cannot_be_sent_is_refused() raises:
    var user = "registry credentials: the user name is empty or holds a colon or a control character"
    var password = "registry credentials: the password is empty or holds a control character"
    var users = List[String]()
    users.append("")
    users.append("a:b")
    users.append("a" + chr(0x0A) + "b")
    for u in users:
        var refused = _refusal(u, "secret-1")
        assert_equal(refused.kind, OciErrorKind.CREDENTIALS, "'" + u + "'")
        assert_equal(String(refused), user)
    var passwords = List[String]()
    passwords.append("")
    passwords.append("secret" + chr(0x0D) + chr(0x0A) + "1")
    for p in passwords:
        var refused = _refusal("name", p)
        assert_equal(refused.kind, OciErrorKind.CREDENTIALS)
        assert_equal(String(refused), password)
        assert_true(String(refused).find("secret").or_else(-1) < 0)


def test_printing_shows_nothing_of_the_secret() raises:
    var made = Credentials("name", "secret-1")
    assert_equal(String(made), "Credentials(<redacted>)")
    assert_equal(repr(made), "Credentials(<redacted>)")


def main() raises:
    test_the_header_is_basic_auth_of_user_and_password()
    test_a_user_or_password_that_cannot_be_sent_is_refused()
    test_printing_shows_nothing_of_the_secret()
    print("test_credentials: PASS")
