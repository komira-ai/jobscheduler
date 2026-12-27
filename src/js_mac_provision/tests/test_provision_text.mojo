# =============================================================================
# test_provision_text.mojo: the readers of what `pfctl` prints (the token, the status, the anchor references of
# the main ruleset) and the message of each `ProvisionError`.
#
# Ports these tests of crates/js-mac-provision/src/provision.rs, in its order:
# the_token_is_the_digits_after_the_token_label_on_either_stream,
# info_says_enabled_only_on_the_status_line and
# the_main_ruleset_reaches_the_anchor_by_name_or_by_its_parents_wildcard.
#
# Tests with no Rust counterpart (the Rust tests match on the error's text or variant; here each message is held by
# exact equality): every_provision_error_writes_its_whole_message,
# a_token_line_with_carriage_returns_and_capitals_is_read and
# a_main_rule_with_no_closing_quote_names_the_rest_of_the_line.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_mac_provision import AnchorName, IoError, ProvisionError, is_enabled, parse_token, references


def test_the_token_is_the_digits_after_the_token_label_on_either_stream() raises:
    """The token is the digits after `Token :`, found on any line; text without such a line has none."""
    assert_equal(parse_token("pf enabled\nToken : 8379817265\n").value(), "8379817265")
    assert_equal(parse_token("\ntoken:42").value(), "42")
    assert_equal(parse_token("pfctl: pf already enabled\nToken : 7").value(), "7")
    var texts: List[String] = ["", "pf enabled", "Token : ", "Token : abc", "Other : 12", "Token 12"]
    for i in range(len(texts)):
        assert_false(Bool(parse_token(texts[i])), texts[i])


def test_info_says_enabled_only_on_the_status_line() raises:
    """Only a `Status:` line that says `Enabled` makes pf enabled."""
    assert_true(is_enabled("Status: Enabled for 0 days 00:00:05           Debug: Urgent\n"))
    assert_true(is_enabled("Foo\n  Status:   Enabled\n"))
    var texts: List[String] = ["", "Status: Disabled\n", "Status: Disabled  Enabled\n", "Debug: Enabled\n"]
    for i in range(len(texts)):
        assert_false(is_enabled(texts[i]), texts[i])


def test_the_main_ruleset_reaches_the_anchor_by_name_or_by_its_parents_wildcard() raises:
    """The main ruleset reaches an anchor by its own name or by `parent/*`; nothing else counts, the wildcard
    reaches children and not grandchildren, and an anchor with no parent is reached by its name alone."""
    var a = AnchorName.new("com.apple/com.komira.js.pool")
    assert_true(references('anchor "com.apple/*" all\n', a))
    assert_true(references('  anchor "com.apple/com.komira.js.pool" all', a))
    assert_true(references('scrub-anchor "x/*" all\nanchor "com.apple/*" all', a))
    var texts: List[String] = [
        "",
        "block drop all",
        'anchor "com.other/*" all',
        'anchor "com.apple" all',
        'anchor "com.apple/com.komira.js/*" all',
        'anchor "*" all',
    ]
    for i in range(len(texts)):
        assert_false(references(texts[i], a), texts[i])
    # The wildcard reaches the children, not their own children.
    var deep = AnchorName.new("com.apple/a/b")
    assert_false(references('anchor "com.apple/*" all', deep))
    assert_true(references('anchor "com.apple/a/*" all', deep))
    # An anchor with no parent is reached only by its own name.
    var top = AnchorName.new("com.komira.js")
    assert_true(references('anchor "com.komira.js" all', top))
    assert_false(references('anchor "com.apple/*" all', top))


def test_a_token_line_with_carriage_returns_and_capitals_is_read() raises:
    """A `TOKEN :` line ended by a carriage return is read; a value with a space or sign in it is not a token."""
    assert_equal(parse_token("pf enabled\r\nTOKEN : 123\r\n").value(), "123")
    assert_false(Bool(parse_token("Token : 12 3")))
    assert_false(Bool(parse_token("Token : -5")))
    assert_equal(parse_token("a: b\nToken : 5\nToken : 6").value(), "5")


def test_a_main_rule_with_no_closing_quote_names_the_rest_of_the_line() raises:
    """An `anchor "` rule with no closing quote names the rest of the line, as the Rust reader does."""
    var a = AnchorName.new("com.apple/x")
    assert_true(references('anchor "com.apple/x', a))
    assert_true(references('anchor "com.apple/*', a))
    assert_false(references('anchor "com.apple/y', a))


def test_every_provision_error_writes_its_whole_message() raises:
    """Each failure of a provisioning step writes the message of its variant, byte for byte."""
    assert_equal(
        String(ProvisionError.run("-sr", IoError(IoError.NOT_FOUND, "no pfctl"))),
        "could not run pfctl -sr: no pfctl",
    )
    assert_equal(
        String(ProvisionError.failed("-a x -f /p", "1", "pfctl: nope")),
        "pfctl -a x -f /p exited with 1: pfctl: nope",
    )
    assert_equal(
        String(ProvisionError.state("/s/pool.pf", IoError(IoError.OTHER, "disk full"))),
        "/s/pool.pf: disk full",
    )
    assert_equal(String(ProvisionError.no_token("pf enabled")), "pfctl -E printed no token: pf enabled")
    assert_equal(
        String(ProvisionError.pf_disabled()),
        "pf is not enabled (pfctl -s info does not say Status: Enabled)",
    )
    assert_equal(
        String(ProvisionError.bad_readback(1, 5)),
        "the anchor reads back 1 rules, fewer than the 5 the policy renders",
    )
    assert_equal(
        String(ProvisionError.not_referenced("a/b")),
        'the main ruleset has no anchor rule that reaches a/b: add `anchor "a/b"` (or a wildcard of its parent,'
        + ' as `anchor "com.apple/*"`) to /etc/pf.conf and load it',
    )
    assert_equal(
        String(ProvisionError.drift("one", "two")),
        "the loaded rules differ from the rendered ones\nexpected:\none\nloaded:\ntwo",
    )


def main() raises:
    test_the_token_is_the_digits_after_the_token_label_on_either_stream()
    test_info_says_enabled_only_on_the_status_line()
    test_the_main_ruleset_reaches_the_anchor_by_name_or_by_its_parents_wildcard()
    test_a_token_line_with_carriage_returns_and_capitals_is_read()
    test_a_main_rule_with_no_closing_quote_names_the_rest_of_the_line()
    test_every_provision_error_writes_its_whole_message()
    print("test_provision_text: PASS")
