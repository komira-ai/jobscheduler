# =============================================================================
# test_digest.mojo: the one digest algorithm artifacts are pinned by, and the
# tags a publish names them by.
#
# The ported tests of crates/js-oci/src/digest.rs
# (`only_sha256_with_64_lowercase_hex_digits_is_a_digest`,
# `the_digest_of_bytes_is_their_sha256`) and of crates/js-oci/src/push.rs
# (`a_tag_is_what_the_distribution_spec_allows`).
#
# Differences from the Rust tests: a refusal is a raised `OciError`, whose kind
# (`OciErrorKind.DIGEST`, `OciErrorKind.TAG`) stands for the Rust variant; the
# text of both refusals is asserted whole, which the Rust unit tests do not.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_oci import Digest, OciError, OciErrorKind, Tag

comptime _EMPTY: String = "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _digest_refusal(text: String) -> OciError:
    """What `Digest.parse(text)` raises; `NONE` when it accepted the text."""
    try:
        _ = Digest.parse(text)
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def _tag_refusal(text: String) -> OciError:
    """What `Tag.parse(text)` raises; `NONE` when it accepted the text."""
    try:
        _ = Tag.parse(text)
    except e:
        return e^
    return OciError(OciErrorKind.NONE, String(""))


def _repeat(text: String, times: Int) -> String:
    var out = String()
    for _ in range(times):
        out += text
    return out^


def test_only_sha256_with_64_lowercase_hex_digits_is_a_digest() raises:
    var parsed = Digest.parse(_EMPTY)
    assert_equal(parsed.as_str(), _EMPTY)
    assert_equal(String(parsed), _EMPTY)
    assert_equal(parsed.hex(), String(_EMPTY[byte=7:]))
    assert_true(parsed == Digest.parse(_EMPTY))
    var bad = List[String]()
    bad.append("")
    bad.append("sha256:")
    bad.append(_EMPTY.upper().replace("SHA256", "sha256"))
    bad.append(String(_EMPTY[byte = 0 : _EMPTY.byte_length() - 1]))
    bad.append(_EMPTY + "0")
    bad.append(_EMPTY.replace("sha256", "sha512"))
    bad.append("sha256:" + String(_repeat("../", 22)[byte=0:64]))
    bad.append("e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855")
    for text in bad:
        var refused = _digest_refusal(text)
        assert_equal(refused.kind, OciErrorKind.DIGEST, text + " was accepted")


def test_a_refused_digest_is_quoted_in_the_error() raises:
    var refused = _digest_refusal("sha256:XYZ")
    assert_equal(refused.kind, OciErrorKind.DIGEST)
    assert_equal(String(refused), '"sha256:XYZ" is not sha256: and 64 lowercase hex digits')
    var long = _digest_refusal(_repeat("a", 200))
    assert_equal(
        String(long),
        '"' + _repeat("a", 128) + chr(0x2026) + '" is not sha256: and 64 lowercase hex digits',
    )


def test_the_digest_of_bytes_is_their_sha256() raises:
    assert_equal(Digest.of(_bytes("")).as_str(), _EMPTY)
    assert_equal(
        Digest.of(_bytes("abc")).as_str(),
        "sha256:ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
    )


def test_a_tag_is_what_the_distribution_spec_allows() raises:
    var good = List[String]()
    good.append("1")
    good.append("_x")
    good.append("v1.2.3_rc-1")
    good.append("A")
    good.append(_repeat("a", 128))
    for text in good:
        assert_equal(Tag.parse(text).as_str(), text)
    var bad = List[String]()
    bad.append("")
    bad.append(".x")
    bad.append("-x")
    bad.append("a/b")
    bad.append("a:b")
    bad.append("a b")
    bad.append(chr(0xE9))
    bad.append(_repeat("a", 129))
    for text in bad:
        assert_equal(_tag_refusal(text).kind, OciErrorKind.TAG, "'" + text + "' was taken")
    assert_equal(
        String(_tag_refusal("a/b")),
        '"a/b" is not a tag: ASCII letters, digits, `_`, `.` and `-`, not starting with `.` or `-`, at most 128 characters',
    )
    assert_equal(String(Tag.parse("v1")), "v1")
    assert_true(Tag.parse("v1") == Tag.parse("v1"))
    assert_false(Tag.parse("v1") == Tag.parse("v2"))


def main() raises:
    test_only_sha256_with_64_lowercase_hex_digits_is_a_digest()
    test_a_refused_digest_is_quoted_in_the_error()
    test_the_digest_of_bytes_is_their_sha256()
    test_a_tag_is_what_the_distribution_spec_allows()
    print("test_digest: PASS")
