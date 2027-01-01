# =============================================================================
# test_policy.mojo: the session policy, byte for byte.
#
# The port of crates/js-logmint/tests/logmint/policy.rs (`the_session_policy_allows_only_put_and_delete_under_the_log_prefix`)
# and of the inline test of crates/js-logmint/src/policy.rs (`the_resource_cannot_break_out_of_its_string`). The Rust
# test parses the text back with serde_json; Mojo has no JSON value to parse into here, so each case asserts the WHOLE
# text by equality, which is the stronger check: the text is exactly what serde_json writes, and serde_json (without its
# `preserve_order` feature, which Cargo.lock does not enable) writes the object keys sorted, with no space:
#
#   {"Statement":[{"Action":["s3:PutObject","s3:DeleteObject"],"Effect":"Allow","Resource":"arn:aws:s3:::BUCKET/PREFIX*"}],"Version":"<POLICY_VERSION>"}
#
# The hostile resource's expected text is what serde_json writes for it (a separate implementation, Python's json
# module with the same options, computed it): `"` and `\` as `\"` and `\\`, a newline as `\n`, the other controls as `\b`
# `\f` `\r` `\t` or `\u00XX` with lower-case hex, DEL and non-ASCII bytes as they are. The Rust test's checks of the
# fake store's reading of the policy (`Policy::from_session_policy`) belong to js-logstore's fake store, which is not
# ported; the same text is what the scope tests (test_scope.mojo) and the request tests (test_sts_request.mojo) hold.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_logmint import Bucket, LogPrefix, POLICY_VERSION, policy, policy_document

# The IAM policy language's version identifier, a third-party constant: it is asserted once below against
# `POLICY_VERSION`, and the expected texts are built from it.
comptime _V = "2012-10-17"

def _expected(resource: String) -> String:
    """The text serde_json writes for a document whose resource is `resource`, already escaped."""
    var head = String('{"Statement":[{"Action":["s3:PutObject","s3:DeleteObject"],"Effect":"Allow","Resource":"')
    return head + resource + String('"}],"Version":"') + String(_V) + String('"}')


def _rep(piece: String, count: Int) -> String:
    var out = String("")
    for _ in range(count):
        out += piece
    return out^


def _text(bucket: String, prefix: String) raises -> String:
    return policy(Bucket.new(bucket), LogPrefix.new(prefix))


def test_the_policy_version_is_the_aws_identifier() raises:
    """Asserts the language version is the identifier AWS spells it. Catches a version that is not the one STS takes."""
    assert_equal(POLICY_VERSION, _V)


def test_the_session_policy_text_is_exactly_what_serde_json_writes() raises:
    """Asserts the whole text of the session policy by equality: the bucket `logs` with the log prefix `a/b` is
    `{"Statement":[{"Action":["s3:PutObject","s3:DeleteObject"],"Effect":"Allow","Resource":"arn:aws:s3:::logs/a/b/*"}],"Version":...}`,
    with the keys sorted and no space; for the empty prefix the resource is `arn:aws:s3:::logs/*`; and for the prefixes
    `js` and `A.z_0-9/y.Z-1_` (the nearest legal characters: `.`, `_`, `-`, digits, both cases) the resource is the
    bucket, the prefix with its `/` and `*`. Catches another action, a condition, a second statement, a key out of
    order, a space in the text, or a resource wider than the log prefix."""
    assert_equal(
        _text("logs", "a/b"),
        '{"Statement":[{"Action":["s3:PutObject","s3:DeleteObject"],"Effect":"Allow","Resource":"arn:aws:s3:::logs/a/b/*"}],"Version":"'
        + _V
        + '"}',
    )
    assert_equal(_text("logs", "a/b"), _expected("arn:aws:s3:::logs/a/b/*"))
    assert_equal(_text("logs", ""), _expected("arn:aws:s3:::logs/*"))
    assert_equal(_text("logs", "js"), _expected("arn:aws:s3:::logs/js/*"))
    assert_equal(_text("logs", "A.z_0-9/y.Z-1_"), _expected("arn:aws:s3:::logs/A.z_0-9/y.Z-1_/*"))
    assert_equal(_text("l0.g-s", "a"), _expected("arn:aws:s3:::l0.g-s/a/*"))


def test_the_resources_only_wildcard_is_its_last_byte() raises:
    """Asserts that in the resource of each policy the trailing `*` is the only `*`, `?` or `$`, and that the pattern of the
    prefix `a/b` matches `a/b/job-1/stdout.log` and does not match `a/bc/job-1/stdout.log`, because the prefix keeps its
    `/`. Catches a pattern that widens to a sibling prefix."""
    for prefix in ["a/b", "", "js", "A.z_0-9/y.Z-1_"]:
        var text = _text("logs", prefix)
        var resource_at = text.find('"Resource":"').or_else(-1) + 12
        var resource = String(text[byte=resource_at : text.find('"}]', resource_at).or_else(-1)])
        assert_true(resource.endswith("*"))
        var stars = 0
        for byte in resource.as_bytes():
            if byte == UInt8(ord("*")) or byte == UInt8(ord("?")) or byte == UInt8(ord("$")):
                stars += 1
        assert_equal(stars, 1)
    var pattern = String("arn:aws:s3:::logs/a/b/")
    assert_true(String("arn:aws:s3:::logs/a/b/job-1/stdout.log").startswith(pattern))
    assert_true(not String("arn:aws:s3:::logs/a/bc/job-1/stdout.log").startswith(pattern))


def test_the_longest_policy_is_under_what_sts_takes() raises:
    """Asserts that for a 63-byte bucket and a 512-byte prefix the policy is the expected text and is under the 2048
    characters STS takes. Catches a policy STS would refuse for its length."""
    var bucket = _rep("b", 63)
    var prefix = _rep("a", 255) + "/" + _rep("b", 256)
    assert_equal(prefix.byte_length(), 512)
    var text = _text(bucket, prefix)
    assert_equal(text, _expected("arn:aws:s3:::" + bucket + "/" + prefix + "/*"))
    assert_true(text.byte_length() < 2048, String(text.byte_length()))


def test_the_resource_cannot_break_out_of_its_string() raises:
    """Asserts that a resource holding a quote, a backslash, a brace and a control character is written as JSON escapes
    exactly as serde_json writes them (`\\"`, `\\\\`, `\\n`), so the document keeps its one statement and its two
    members whatever the resource held. The names never let such a character reach the builder; this shows the text cannot
    be broken even if one did. Catches a policy built by pasting text into a template."""
    var hostile = String('arn:aws:s3:::b/"},{"Effect":"Allow","Resource":"*\\\n{x}*')
    assert_equal(
        policy_document(hostile),
        _expected('arn:aws:s3:::b/\\"},{\\"Effect\\":\\"Allow\\",\\"Resource\\":\\"*\\\\\\n{x}*'),
    )


def test_every_control_character_is_escaped_as_serde_json_writes_it() raises:
    """Asserts the escapes of the other controls: tab, carriage return, backspace and form feed as `\\t` `\\r` `\\b`
    `\\f`, and the rest below 0x20 as `\\u00XX` with lower-case hex; DEL (0x7f) and a non-ASCII character as they are.
    Catches an escape written in upper-case hex or as a raw control byte."""
    var resource = (
        String("x") + chr(1) + chr(31) + chr(9) + chr(13) + chr(8) + chr(12) + chr(10) + chr(127) + "\u00e9"
    )
    assert_equal(
        policy_document(resource),
        _expected("x\\u0001\\u001f\\t\\r\\b\\f\\n" + chr(127) + "\u00e9"),
    )
    assert_equal(policy_document(chr(27)), _expected("\\u001b"))
    assert_equal(policy_document(""), _expected(""))


def main() raises:
    test_the_policy_version_is_the_aws_identifier()
    test_the_session_policy_text_is_exactly_what_serde_json_writes()
    test_the_resources_only_wildcard_is_its_last_byte()
    test_the_longest_policy_is_under_what_sts_takes()
    test_the_resource_cannot_break_out_of_its_string()
    test_every_control_character_is_escaped_as_serde_json_writes_it()
    print("test_polic: PASS")
