# =============================================================================
# test_vm_image.mojo: the guest image reference of a VM job,
# `<name>@sha256:<64 hex>` (`VmImage`), and the text of each refusal.
#
# The port of the tests of crates/js-types/src/vm_image.rs, with the text of
# each refusal, the bounds of the name and of the digest and the constants
# added.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    MAX_VM_IMAGE_NAME_LEN,
    MAX_VM_OUTPUTS,
    VmImage,
    VmImageError,
)

comptime NONE = 0
comptime NO_DIGEST = 1
comptime BAD_DIGEST = 2
comptime BAD_NAME = 3


def _hex(length: Int) -> String:
    """`length` lower-case hex digits, counting `0123456789abcdef` round: the
    Rust tests' `HEX` for 64."""
    var out = String()
    for i in range(length):
        var d = i % 16
        if d < 10:
            out += String(chr(48 + d))
        else:
            out += String(chr(97 + d - 10))
    return out^


def _verdict(text: String) -> Int:
    """What `VmImage.parse` makes of `text`: `NONE` when it takes it, else the
    code of its refusal."""
    try:
        _ = VmImage.parse(text)
    except e:
        if e == VmImageError.NoDigest:
            return NO_DIGEST
        if e == VmImageError.BadDigest:
            return BAD_DIGEST
        return BAD_NAME
    return NONE


def test_a_reference_gives_its_name_and_digest() raises:
    var hex = _hex(64)
    var image = VmImage.parse("blackbox@sha256:" + hex)
    assert_equal(image.name(), "blackbox")
    assert_equal(image.digest(), "sha256:" + hex)
    assert_equal(image.as_str(), "blackbox@sha256:" + hex)
    assert_equal(String(image), image.as_str())
    var longest = String("a") * MAX_VM_IMAGE_NAME_LEN
    var long = VmImage.of(longest, hex)
    assert_equal(long.as_str().byte_length(), 128)
    var other = VmImage.of("other-name_1.2", hex)
    assert_true(image.same_image(other))
    var differs = VmImage.of("blackbox", hex.replace("0", "f"))
    assert_false(image.same_image(differs))


def test_a_malformed_reference_is_refused_naming_the_part() raises:
    var hex = _hex(64)
    var upper = String()
    for i in range(64):
        var d = i % 16
        if d < 10:
            upper += String(chr(48 + d))
        else:
            upper += String(chr(65 + d - 10))
    assert_equal(_verdict("blackbox"), NO_DIGEST)
    assert_equal(_verdict("blackbox@sha512:" + hex), NO_DIGEST)
    assert_equal(_verdict("blackbox@sha256:" + _hex(63)), BAD_DIGEST)
    assert_equal(_verdict("blackbox@sha256:" + hex + "0"), BAD_DIGEST)
    assert_equal(_verdict("blackbox@sha256:" + upper), BAD_DIGEST)
    assert_equal(_verdict("@sha256:" + hex), BAD_NAME)
    assert_equal(
        _verdict(
            String("a") * (MAX_VM_IMAGE_NAME_LEN + 1) + "@sha256:" + hex
        ),
        BAD_NAME,
    )
    assert_equal(_verdict("-box@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("Box@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("a,b@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("a b@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("box:1@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("a@b@sha256:" + hex), BAD_NAME)
    assert_equal(
        _verdict("box@sha256:" + hex + "@sha256:" + hex), BAD_DIGEST
    )


# ---- the cases the ported tests leave out -----------------------------------


def test_the_constants_are_the_documented_bounds() raises:
    assert_equal(MAX_VM_IMAGE_NAME_LEN, 56)
    assert_equal(MAX_VM_OUTPUTS, 64)


def test_each_refusal_says_its_whole_text() raises:
    assert_equal(
        String(VmImageError.NoDigest),
        "a guest image needs a digest: <name>@sha256:<64 lower-case hex digits>",
    )
    assert_equal(
        String(VmImageError.BadDigest),
        "the digest of a guest image must be 64 lower-case hex digits",
    )
    assert_equal(
        String(VmImageError.BadName),
        "the name of a guest image must be 1 to 56 bytes of a-z, 0-9, dot,"
        " underscore and dash, starting with a letter or digit",
    )


def test_the_refusals_are_told_apart() raises:
    assert_true(VmImageError.NoDigest == VmImageError.NoDigest)
    assert_true(VmImageError.NoDigest != VmImageError.BadDigest)
    assert_true(VmImageError.BadDigest != VmImageError.BadName)


def test_a_name_of_56_bytes_is_taken_and_one_of_57_is_not() raises:
    var hex = _hex(64)
    var at_the_cap = String("b") * MAX_VM_IMAGE_NAME_LEN
    assert_equal(_verdict(at_the_cap + "@sha256:" + hex), NONE)
    assert_equal(_verdict(at_the_cap + "b@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("a@sha256:" + hex), NONE)


def test_a_name_starts_with_a_letter_or_digit_and_goes_on_with_dot_underscore_dash() raises:
    var hex = _hex(64)
    assert_equal(_verdict("0a._-@sha256:" + hex), NONE)
    assert_equal(_verdict("9@sha256:" + hex), NONE)
    assert_equal(_verdict(".a@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("_a@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("a/b@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("a+b@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("a" + String(chr(0xE9)) + "@sha256:" + hex), BAD_NAME)
    assert_equal(_verdict("a\n@sha256:" + hex), BAD_NAME)


def test_a_digest_is_64_lower_case_hex_digits_of_0_to_9_and_a_to_f() raises:
    assert_equal(_verdict("a@sha256:" + String("f") * 64), NONE)
    assert_equal(_verdict("a@sha256:" + String("9") * 64), NONE)
    assert_equal(_verdict("a@sha256:" + String("g") * 64), BAD_DIGEST)
    assert_equal(_verdict("a@sha256:"), BAD_DIGEST)
    assert_equal(_verdict("a@sha256:" + _hex(64) + "\n"), BAD_DIGEST)
    assert_equal(_verdict("a@sha256"), NO_DIGEST)
    assert_equal(_verdict(""), NO_DIGEST)


def test_of_builds_the_reference_and_refuses_as_parse_does() raises:
    var hex = _hex(64)
    var built = VmImage.of("img", hex)
    assert_true(built == VmImage.parse("img@sha256:" + hex))
    assert_equal(built.name(), "img")
    var refused = False
    try:
        _ = VmImage.of("Img", hex)
    except e:
        refused = e == VmImageError.BadName
    assert_true(refused)
    var short = False
    try:
        _ = VmImage.of("img", _hex(10))
    except e:
        short = e == VmImageError.BadDigest
    assert_true(short)


def test_references_with_one_name_and_two_digests_are_two_images() raises:
    var a = VmImage.of("same", _hex(64))
    var b = VmImage.of("same", String("e") * 64)
    assert_false(a.same_image(b))
    assert_true(a != b)
    var renamed = VmImage.of("other", _hex(64))
    assert_true(a != renamed)
    assert_true(a.same_image(renamed))


def test_references_are_ordered_by_their_text() raises:
    var a = VmImage.of("a", _hex(64))
    var b = VmImage.of("b", _hex(64))
    assert_true(a < b)
    assert_true(a <= b)
    assert_true(b > a)
    assert_true(b >= a)
    assert_false(b < a)
    assert_false(a > b)
    assert_true(a <= a)
    assert_true(a >= a)
    assert_false(a < a)


def main() raises:
    test_a_reference_gives_its_name_and_digest()
    test_a_malformed_reference_is_refused_naming_the_part()
    test_the_constants_are_the_documented_bounds()
    test_each_refusal_says_its_whole_text()
    test_the_refusals_are_told_apart()
    test_a_name_of_56_bytes_is_taken_and_one_of_57_is_not()
    test_a_name_starts_with_a_letter_or_digit_and_goes_on_with_dot_underscore_dash()
    test_a_digest_is_64_lower_case_hex_digits_of_0_to_9_and_a_to_f()
    test_of_builds_the_reference_and_refuses_as_parse_does()
    test_references_with_one_name_and_two_digests_are_two_images()
    test_references_are_ordered_by_their_text()
    print("test_vm_image: PASS")
