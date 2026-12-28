# =============================================================================
# test_secret.mojo: text that must never reach a log, an error message or a
# status page (`Secret`, `BootPayload`).
#
# The port of the tests of crates/js-elastic/src/secret.rs. Rust's `Debug` of a
# secret is its `write_to` here. A Mojo `Secret` has no `Copyable`, so the
# check that Rust has no `Display` or `Clone` for it is the check that its one
# text form is `***`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_elastic import BootPayload, Secret

comptime MARKER: StaticString = "tskey-auth-MARKER-9f3a"


def test_a_secret_never_prints_its_text() raises:
    """A secret writes `***` and not its text, also inside the payload that
    wraps it; catches a text form that shows the secret."""
    var secret = Secret(String(MARKER))
    assert_equal(String(secret), "***")
    var payload = BootPayload("#!/bin/sh\njoin " + String(MARKER) + "\n")
    var shown = String(payload) + " " + String(payload)
    assert_false(String(MARKER) in shown, shown)
    assert_true("***" in shown)
    assert_equal(String(payload), "BootPayload(***)")


def test_a_secret_has_no_display() raises:
    """The one text form of a secret and of a payload shows no part of the
    text, whatever the text is; catches a text form that reads the text."""
    var texts: List[String] = ["", "x", String(MARKER), "héllo"]
    for text in texts:
        var secret = Secret(text.copy())
        var payload = BootPayload(text.copy())
        assert_equal(String(secret), "***")
        assert_equal(String(payload), "BootPayload(***)")


def test_the_text_comes_out_only_through_expose() raises:
    """The text comes out whole through `expose`, and the payload reports its
    size in bytes and whether it is empty; catches a size in characters."""
    var secret = Secret(String(MARKER))
    assert_equal(secret.expose(), String(MARKER))
    var payload = BootPayload("héllo")
    assert_equal(payload.expose(), "héllo")
    # Bytes, not characters.
    assert_equal(payload.byte_length(), 6)
    assert_false(payload.is_empty())
    assert_true(BootPayload("").is_empty())
    assert_equal(BootPayload("").byte_length(), 0)


def main() raises:
    test_a_secret_never_prints_its_text()
    test_a_secret_has_no_display()
    test_the_text_comes_out_only_through_expose()
    print("test_secret: PASS")
