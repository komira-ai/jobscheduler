# =============================================================================
# test_digest.mojo: the references that pin their content, `name[:tag]@sha256:
# <hex>` (`DigestRef`, `BundleRef`) and the image reference of the job module
# that shares their parser (`ImageDigestRef`).
#
# The port of the tests of crates/js-types/src/digest.rs, with the text of each
# refusal, the accessors and the boundaries of the digest added. The table test
# uses `ImageDigestRef.parse` and `ImageRefError` of the job module.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    BundleRef,
    BundleRefError,
    DigestRef,
    DigestRefError,
    ImageDigestRef,
    ImageRefError,
)

comptime PINNED = 0
comptime NO_DIGEST = 1
comptime BAD_DIGEST = 2
comptime BAD_NAME = 3


def _hex(length: Int, upper: Bool = False) -> String:
    """`length` hex digits, counting `0123456789abcdef` round (in upper case
    when `upper`): the Rust tests' `HEX` for 64."""
    var letters = 65 if upper else 97
    var out = String()
    for i in range(length):
        var d = i % 16
        if d < 10:
            out += String(chr(48 + d))
        else:
            out += String(chr(letters + d - 10))
    return out^


def _core(text: String) -> Int:
    try:
        _ = DigestRef.parse(text)
    except e:
        if e == DigestRefError.NoDigest:
            return NO_DIGEST
        if e == DigestRefError.BadDigest:
            return BAD_DIGEST
        return BAD_NAME
    return PINNED


def _image(text: String) -> Int:
    try:
        _ = ImageDigestRef.parse(text)
    except e:
        if e == ImageRefError.NoDigest:
            return NO_DIGEST
        if e == ImageRefError.BadDigest:
            return BAD_DIGEST
        return BAD_NAME
    return PINNED


def _bundle(text: String) -> Int:
    try:
        _ = BundleRef.parse(text)
    except e:
        if e == BundleRefError.NoDigest:
            return NO_DIGEST
        if e == BundleRefError.BadDigest:
            return BAD_DIGEST
        return BAD_NAME
    return PINNED


@fieldwise_init
struct _Row(Copyable, Movable):
    var text: String
    var want: Int


def _table() -> List[_Row]:
    var hex = _hex(64)
    var short = "t@sha256:" + _hex(63)
    var long = "t@sha256:" + hex + "0"
    var upper = "t@sha256:" + _hex(64, True)
    var sha512 = "t@sha512:" + hex + hex
    var algorithm_case = "t@SHA256:" + hex
    var no_algorithm = "t@" + hex
    var trailing_newline = "t@sha256:" + hex + "\n"
    var leading_space = "t@ sha256:" + hex
    var second_at = "t@x@sha256:" + hex
    var rows = List[_Row]()
    rows.append(_Row("toolchain@sha256:" + hex, PINNED))
    rows.append(_Row("toolchain:1.2@sha256:" + hex, PINNED))
    rows.append(_Row("ghcr.io/o/p/toolchain:v1@sha256:" + hex, PINNED))
    rows.append(
        _Row("localhost:5000/x:1@sha256:" + String("f") * 64, PINNED)
    )
    rows.append(_Row("toolchain", NO_DIGEST))
    rows.append(_Row("toolchain:latest", NO_DIGEST))
    rows.append(_Row("", NO_DIGEST))
    rows.append(_Row("toolchain@", BAD_DIGEST))
    rows.append(_Row("toolchain@sha256:", BAD_DIGEST))
    rows.append(_Row("toolchain@sha256:abcd", BAD_DIGEST))
    rows.append(_Row(short, BAD_DIGEST))
    rows.append(_Row(long, BAD_DIGEST))
    rows.append(_Row(upper, BAD_DIGEST))
    rows.append(_Row(sha512, BAD_DIGEST))
    rows.append(_Row(algorithm_case, BAD_DIGEST))
    rows.append(_Row(no_algorithm, BAD_DIGEST))
    rows.append(_Row(trailing_newline, BAD_DIGEST))
    rows.append(_Row(leading_space, BAD_DIGEST))
    rows.append(_Row(second_at, BAD_DIGEST))
    rows.append(_Row("@sha256:" + hex, BAD_NAME))
    rows.append(_Row("two words@sha256:" + hex, BAD_NAME))
    rows.append(_Row("tab\t@sha256:" + hex, BAD_NAME))
    rows.append(_Row("caf" + String(chr(0xE9)) + "@sha256:" + hex, BAD_NAME))
    rows.append(_Row("nul" + String(chr(0)) + "@sha256:" + hex, BAD_NAME))
    return rows^


def test_images_and_bundles_accept_and_refuse_the_same_pins() raises:
    var table = _table()
    assert_equal(len(table), 24)
    for row in table:
        assert_equal(_core(row.text), row.want, msg="core: " + row.text)
        assert_equal(_image(row.text), row.want, msg="image: " + row.text)
        assert_equal(_bundle(row.text), row.want, msg="bundle: " + row.text)


def test_a_bundle_keeps_its_tag_and_its_digest_apart() raises:
    var hex = _hex(64)
    var tagged = BundleRef.parse("reg.example/b/tool:1.2@sha256:" + hex)
    assert_equal(tagged.name(), "reg.example/b/tool:1.2")
    assert_equal(tagged.digest(), "sha256:" + hex)
    var bare = BundleRef.parse("reg.example/b/tool@sha256:" + hex)
    assert_equal(bare.digest(), tagged.digest())
    assert_true(bare != tagged)


def test_a_bundle_refusal_names_the_bundle() raises:
    assert_true("bundle" in String(BundleRefError.NoDigest))
    assert_true("bundle" in String(BundleRefError.BadName))
    assert_true("sha256" in String(BundleRefError.BadDigest))
    assert_true("digest" in String(DigestRefError.NoDigest))
    assert_true("name" in String(DigestRefError.BadName))
    assert_true("sha256" in String(DigestRefError.BadDigest))


# ---- the cases the ported tests leave out -----------------------------------


def test_each_digest_refusal_says_its_whole_text() raises:
    assert_equal(
        String(DigestRefError.NoDigest),
        "a reference needs a digest: name@sha256:<64 hex digits>",
    )
    assert_equal(
        String(DigestRefError.BadDigest),
        "the digest must be sha256: followed by 64 lower case hex digits",
    )
    assert_equal(
        String(DigestRefError.BadName),
        "the name must be non-empty printable ASCII without spaces",
    )


def test_each_bundle_refusal_says_its_whole_text() raises:
    assert_equal(
        String(BundleRefError.NoDigest),
        "a bundle reference needs a digest: name@sha256:<64 hex digits>",
    )
    assert_equal(
        String(BundleRefError.BadDigest),
        "the digest must be sha256: followed by 64 lower case hex digits",
    )
    assert_equal(
        String(BundleRefError.BadName),
        "the bundle name must be non-empty printable ASCII without spaces",
    )


def test_the_refusals_are_told_apart() raises:
    assert_true(DigestRefError.NoDigest == DigestRefError.NoDigest)
    assert_true(DigestRefError.NoDigest != DigestRefError.BadDigest)
    assert_true(DigestRefError.BadDigest != DigestRefError.BadName)
    assert_true(BundleRefError.NoDigest != BundleRefError.BadName)
    assert_true(BundleRefError.BadDigest == BundleRefError.BadDigest)


def test_a_digest_reference_gives_its_name_and_digest() raises:
    var hex = _hex(64)
    var parsed = DigestRef.parse("localhost:5000/x:1@sha256:" + hex)
    assert_equal(parsed.name(), "localhost:5000/x:1")
    assert_equal(parsed.digest(), "sha256:" + hex)
    var same = DigestRef.parse("localhost:5000/x:1@sha256:" + hex)
    assert_true(parsed == same)
    var other = DigestRef.parse("localhost:5000/x:2@sha256:" + hex)
    assert_true(parsed != other)


def test_a_digest_of_64_lower_case_hex_digits_is_the_only_one_taken() raises:
    var name = "n@sha256:"
    assert_equal(_core(name + _hex(64)), PINNED)
    assert_equal(_core(name + _hex(63)), BAD_DIGEST)
    assert_equal(_core(name + _hex(65)), BAD_DIGEST)
    assert_equal(_core(name + String("g") + _hex(63)), BAD_DIGEST)
    assert_equal(_core(name + String("f") * 64), PINNED)
    assert_equal(_core(name + String("F") * 64), BAD_DIGEST)
    assert_equal(_core(name + String("9") * 64), PINNED)


def test_the_digest_is_judged_before_the_name() raises:
    # An empty name with a bad digest is a bad digest; with a good digest, a
    # bad name.
    assert_equal(_core("@x"), BAD_DIGEST)
    assert_equal(_core("@sha256:" + _hex(64)), BAD_NAME)
    assert_equal(_bundle("@x"), BAD_DIGEST)
    assert_equal(_image("@x"), BAD_DIGEST)


def test_the_name_is_split_at_the_first_at_sign() raises:
    # `a@b@sha256:..`: the digest is everything after the first `@`, so it
    # does not start with `sha256:`.
    assert_equal(_core("a@b@sha256:" + _hex(64)), BAD_DIGEST)
    assert_equal(_core("a@"), BAD_DIGEST)


def test_the_name_may_hold_every_printable_ascii_character_but_a_space() raises:
    assert_equal(_core("!~}{|@sha256:" + _hex(64)), PINNED)
    assert_equal(_core("a b@sha256:" + _hex(64)), BAD_NAME)
    assert_equal(_core(String(chr(0x7F)) + "@sha256:" + _hex(64)), BAD_NAME)
    assert_equal(_core(String(chr(0x1F)) + "@sha256:" + _hex(64)), BAD_NAME)
    assert_equal(_core("a\n@sha256:" + _hex(64)), BAD_NAME)


def test_a_reference_is_written_as_name_at_digest() raises:
    var hex = _hex(64)
    var text = "reg.example/b/tool:1.2@sha256:" + hex
    assert_equal(String(DigestRef.parse(text)), text)
    assert_equal(String(BundleRef.parse(text)), text)


def main() raises:
    test_images_and_bundles_accept_and_refuse_the_same_pins()
    test_a_bundle_keeps_its_tag_and_its_digest_apart()
    test_a_bundle_refusal_names_the_bundle()
    test_each_digest_refusal_says_its_whole_text()
    test_each_bundle_refusal_says_its_whole_text()
    test_the_refusals_are_told_apart()
    test_a_digest_reference_gives_its_name_and_digest()
    test_a_digest_of_64_lower_case_hex_digits_is_the_only_one_taken()
    test_the_digest_is_judged_before_the_name()
    test_the_name_is_split_at_the_first_at_sign()
    test_the_name_may_hold_every_printable_ascii_character_but_a_space()
    test_a_reference_is_written_as_name_at_digest()
    print("test_digest: PASS")
