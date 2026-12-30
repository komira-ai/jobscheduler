# =============================================================================
# test_names.mojo: the names a mint is made of, each checked once.
#
# The port of crates/js-logmint/tests/logmint/names.rs (`a_bucket_is_three_to_sixty_three_bytes_of_its_alphabet`,
# `a_log_prefix_is_held_to_the_layout_and_ends_in_a_slash`, `a_role_is_an_arn_of_printable_ascii`), every input and
# every expected text kept, with the layout's two refusal texts (js-logstore's layout_errors_name_the_rule, the two
# the log prefix uses) and the host's segment and prefix (names.rs `host_segment`, `host_prefix`) added. The expected
# host segments are the first 32 hex digits of the SHA-256 of the host, computed by a separate implementation (Python's
# hashlib), not by the code under test.
#
# Cases not ported: none of names.rs's.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_logmint import (
    Bucket,
    HOST_SEGMENT_DIGITS,
    HOST_SEGMENT_PREFIX,
    LayoutError,
    LogPrefix,
    MAX_ROLE_ARN_LEN,
    NameError,
    RoleArn,
    host_prefix,
    host_segment,
)


def _rep(piece: String, count: Int) -> String:
    var out = String("")
    for _ in range(count):
        out += piece
    return out^


def _bucket_refused(name: String) raises:
    try:
        _ = Bucket.new(name)
    except e:
        assert_true(e == NameError.Bucket, "wrong refusal of bucket '" + name + "': " + String(e))
        return
    raise Error("accepted bucket: " + name)


def _prefix_refused(prefix: String, why: LayoutError) raises:
    try:
        _ = LogPrefix.new(prefix)
    except e:
        assert_true(e == NameError.prefix(why), "wrong refusal of prefix '" + prefix + "': " + String(e))
        return
    raise Error("accepted prefix: " + prefix)


def _role_refused(arn: String) raises:
    try:
        _ = RoleArn.new(arn)
    except e:
        assert_true(e == NameError.RoleArn, "wrong refusal of role '" + arn + "': " + String(e))
        return
    raise Error("accepted role: " + arn)


def test_a_bucket_is_three_to_sixty_three_bytes_of_its_alphabet() raises:
    """Asserts the bucket rule at its bounds: 3 and 63 bytes of `[a-z0-9.-]` are taken; 2 and 64 bytes, an upper-case
    letter, a `_`, a `*`, a `/` and the empty name are refused, and the refusal does not repeat the name. Catches a
    bucket that could widen the resource pattern or add a path."""
    for good in ["abc", _rep("b", 63), "logs.example-1"]:
        assert_equal(Bucket.new(good).as_str(), good)
    for bad in ["ab", _rep("b", 64), "Logs", "lo_gs", "logs*", "lo/gs", ""]:
        _bucket_refused(bad)
    assert_equal(String(NameError.Bucket), "the bucket must be 3 to 63 bytes of [a-z0-9.-]")
    try:
        _ = Bucket.new("SECRET_NAME")
    except e:
        assert_true("SECRET" not in String(e), "the refusal repeats the name")


def test_a_log_prefix_is_held_to_the_layout_and_ends_in_a_slash() raises:
    """Asserts that a log prefix gets its trailing `/` (the empty prefix stays empty, `a/b` becomes `a/b/`), that a prefix
    of exactly 512 bytes is taken and 513 is refused as too long, and that a leading, trailing or double `/`, a `.` or
    `..` segment, each of `*`, `?`, `$`, `{`, a quote, a backslash, a space, a control character and a non-ASCII
    character is refused with the layout's reason. Catches a prefix that could widen the session policy (`a/b` without
    its `/` would match `a/bc/...`) or break out of its JSON string."""
    assert_equal(LogPrefix.new("").as_str(), "")
    assert_equal(LogPrefix.new("a/b").as_str(), "a/b/")
    assert_equal(LogPrefix.new("A.z_0-9").as_str(), "A.z_0-9/")
    var longest = _rep("a", 255) + "/" + _rep("b", 256)
    assert_equal(longest.byte_length(), 512)
    assert_equal(LogPrefix.new(longest).as_str(), longest + "/")
    _prefix_refused(longest + "c", LayoutError.PrefixTooLong)
    var bad: List[String] = [
        "/a", "a/", "a//b", ".", "..", "a/./b", "a/../b", "a*", "a?", "a$", "a{b}", 'a"b', "a\\b", "a b",
        "a" + chr(1) + "b", "a" + chr(127) + "b", "a/b\n", "a\u00e9b",
    ]
    for prefix in bad:
        _prefix_refused(prefix, LayoutError.Prefix)


def test_a_layout_refusal_reads_as_its_words() raises:
    """Asserts the two texts the log prefix's refusals carry, as the Rust error writes them, and that a name error wraps
    the layout's text unchanged. Catches a refusal that reads differently from the operator's documentation."""
    assert_equal(String(LayoutError.PrefixTooLong), "the log prefix is longer than 512 bytes")
    assert_equal(
        String(LayoutError.Prefix),
        "the log prefix must be `/`-separated segments of [A-Za-z0-9._-], none empty, `.` or `..`",
    )
    assert_equal(String(NameError.prefix(LayoutError.PrefixTooLong)), "the log prefix is longer than 512 bytes")
    assert_true(NameError.prefix(LayoutError.Prefix) != NameError.prefix(LayoutError.PrefixTooLong))
    assert_true(NameError.prefix(LayoutError.Prefix) != NameError.Bucket)


def test_a_role_is_an_arn_of_printable_ascii() raises:
    """Asserts the role rule: an `arn:` value of printable ASCII of up to 2048 bytes is taken, and one without `arn:`,
    the empty one, one of 2049 bytes, or one holding a space or a control character is refused without repeating it.
    Catches a role that would be sent as something other than the ARN the operator wrote."""
    assert_equal(MAX_ROLE_ARN_LEN, 2048)
    var longest = "arn:" + _rep("r", 2044)
    for good in ["arn:aws:iam::example:role/js-logs", longest]:
        assert_equal(RoleArn.new(good).as_str(), good)
    var too_long = longest + "r"
    for bad in [
        "role/js-logs", "", too_long, "arn:aws:iam::example:role/js logs", "arn:aws:iam::example:role/js\tlogs",
        "arn:aws:iam::example:role/js\u00e9",
    ]:
        _role_refused(bad)
    assert_equal(
        String(NameError.RoleArn), "the role must be an arn: value of printable ASCII, at most 2048 bytes"
    )


def test_a_host_is_known_by_the_digest_of_its_agent_id() raises:
    """Asserts that the host segment is `js-` and the first 32 hex digits of the SHA-256 of the agent id, 35 bytes whatever
    the id (empty, long, spaces, a star, non-ASCII), with the values a separate implementation computed. Catches a
    segment that depends on anything but the id, or that carries a character a store name refuses."""
    assert_equal(HOST_SEGMENT_PREFIX, "js-")
    assert_equal(HOST_SEGMENT_DIGITS, 32)
    assert_equal(host_segment("host-1"), "js-4a1796ac493525ff45c4e74eef19d7a3")
    assert_equal(host_segment("host-a"), "js-c151e392ca52d573f45b9de84af4e5a1")
    assert_equal(host_segment("host-b"), "js-86947d14af56749fd78468458cc3c987")
    assert_equal(host_segment(""), "js-e3b0c44298fc1c149afbf4c8996fb924")
    var odd = "host-1.example/with spaces:and*stars and far more than sixty-four bytes in all"
    assert_equal(host_segment(odd), "js-a343331483781e01c6f34fa99f95d4ca")
    for host in ["host-1", "", odd, "h\u00e9\u00e9"]:
        assert_equal(host_segment(host).byte_length(), 35)
    assert_true(host_segment("host-a") != host_segment("host-b"))


def test_a_hosts_prefix_is_the_log_prefix_and_its_segment() raises:
    """Asserts the host's own prefix: the log prefix with its `/`, the segment and a `/`; the segment and a `/` for the
    empty log prefix; the same length for two hosts, neither a prefix of the other; and the layout's limit at its edge:
    a log prefix of 476 bytes leaves room for the 36 bytes of the segment and its `/` (512 in all), one more byte is
    refused as too long. Catches a host prefix that is another host's or longer than a job's prefix may be."""
    var a = host_prefix(LogPrefix.new("a/b"), "host-1")
    assert_equal(a.as_str(), "a/b/js-4a1796ac493525ff45c4e74eef19d7a3/")
    assert_equal(host_prefix(LogPrefix.new(""), "host-1").as_str(), "js-4a1796ac493525ff45c4e74eef19d7a3/")
    var b = host_prefix(LogPrefix.new("a/b"), "host-b")
    assert_equal(a.as_str().byte_length(), b.as_str().byte_length())
    assert_true(a.as_str() != b.as_str())
    assert_true(not a.as_str().startswith(b.as_str()) and not b.as_str().startswith(a.as_str()))
    var fits = host_prefix(LogPrefix.new(_rep("p", 476)), "host-1")
    assert_equal(fits.as_str().byte_length(), 513)
    var refused = False
    try:
        _ = host_prefix(LogPrefix.new(_rep("p", 477)), "host-1")
    except e:
        refused = True
        assert_true(e == NameError.prefix(LayoutError.PrefixTooLong), String(e))
    assert_true(refused, "a host prefix of 513 bytes before its slash was taken")


def main() raises:
    test_a_bucket_is_three_to_sixty_three_bytes_of_its_alphabet()
    test_a_log_prefix_is_held_to_the_layout_and_ends_in_a_slash()
    test_a_layout_refusal_reads_as_its_words()
    test_a_role_is_an_arn_of_printable_ascii()
    test_a_host_is_known_by_the_digest_of_its_agent_id()
    test_a_hosts_prefix_is_the_log_prefix_and_its_segment()
    print("test_name: PASS")
