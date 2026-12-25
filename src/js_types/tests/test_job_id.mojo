# =============================================================================
# test_job_id.mojo: `JobId`, the id of a job, and the faults of a text that is
# not one.
#
# The ported cases of `job_id_grammar_is_enforced`,
# `an_empty_or_over_long_id_is_refused_with_its_fault`,
# `a_bad_byte_is_refused_with_its_offset`,
# `the_fault_texts_never_hold_the_value` and
# `minted_ids_are_32_lowercase_hex_digits` (crates/js-types/src/job_id.rs),
# with every byte of the ASCII range against the alphabet, the first-bad-byte
# rule and the boundaries of the length.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    MAX_JOB_ID_LEN,
    JobId,
    JobIdError,
    JobIdFault,
)

comptime ALLOWED = "abcxyzABCXYZ0189._-"
comptime BAD_BYTE = "has a byte other than a letter, a digit, '.', '_' or '-' at offset "


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _refusal(text: String) -> Optional[JobIdError]:
    """The error `JobId.parse` refuses `text` with, or None when accepted."""
    try:
        _ = JobId.parse(text)
    except e:
        return Optional[JobIdError](e.copy())
    return Optional[JobIdError]()


def _accepted_text(text: String) -> String:
    """The text of the id `text` parses to; `<refused>` when it is refused."""
    try:
        return String(JobId.parse(text))
    except e:
        return String("<refused>")


def _bits() -> List[UInt8]:
    return [
        0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF,
        0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10,
    ]


def test_job_id_grammar_is_enforced() raises:
    """An id of 1 byte, of the longest length, of mixed letters and of a
    build key with a platform suffix is accepted and reads back as it was
    given; the longest length is 100."""
    var one = String("a")
    var longest = String("")
    var allowed = String(ALLOWED)
    var allowed_bytes = allowed.as_bytes()
    for i in range(MAX_JOB_ID_LEN):
        longest += chr(Int(allowed_bytes[i % len(allowed_bytes)]))
    var key_id = _rep("0123456789abcdef", 4) + "-linux-x86_64"
    var good: List[String] = [one, longest, "Job.1_a-Z", key_id]
    for i in range(len(good)):
        assert_equal(_accepted_text(good[i]), good[i])
        assert_equal(JobId.parse(good[i]).as_str(), good[i])
    assert_equal(MAX_JOB_ID_LEN, 100)
    assert_equal(longest.byte_length(), 100)


def test_an_empty_or_over_long_id_is_refused_with_its_fault() raises:
    """An empty id is refused as `Empty`; ids of 101 and of 5000 bytes are
    refused as `TooLong` with the text's own length, and the error keeps the
    text refused."""
    var over = _rep("a", MAX_JOB_ID_LEN + 1)
    var far_over = _rep("b", 5000)
    var texts: List[String] = ["", over, far_over]
    var faults: List[JobIdFault] = [
        JobIdFault.Empty(),
        JobIdFault.TooLong(101),
        JobIdFault.TooLong(5000),
    ]
    for i in range(len(texts)):
        var got = _refusal(texts[i])
        assert_true(Bool(got), String(texts[i].byte_length()) + " bytes must be refused")
        assert_true(
            got.value() == JobIdError(value=texts[i], fault=faults[i]),
            String(texts[i].byte_length()) + " bytes must be refused",
        )


def test_a_bad_byte_is_refused_with_its_offset() raises:
    """The first bad byte is the one named, counted in bytes: a separator, a
    space or a byte of a multi-byte character, and a bad byte is reported
    before a length refusal."""
    var e_acute = String(chr(0xE9))
    var long_with_bad = _rep("a", 120) + "/" + _rep("c", 10)
    var texts: List[String] = [
        "a/b", "a b", "/", "ab/c", "ab/c d", "caf" + e_acute, e_acute, long_with_bad,
    ]
    var ats: List[Int] = [1, 1, 0, 2, 2, 3, 0, 120]
    for i in range(len(texts)):
        var got = _refusal(texts[i])
        assert_true(Bool(got), texts[i])
        assert_true(
            got.value() == JobIdError(value=texts[i], fault=JobIdFault.Byte(ats[i])),
            texts[i],
        )


def test_the_fault_texts_never_hold_the_value() raises:
    """The fault texts are fixed words with a length or an offset, never the
    offered text; the error quotes the text once, before the fault."""
    assert_equal(String(JobIdFault.Empty()), "is empty")
    assert_equal(String(JobIdFault.TooLong(101)), "is 101 bytes, more than 100")
    assert_equal(String(JobIdFault.Byte(4)), String(BAD_BYTE) + "4")
    var said = String(_refusal("a b").value())
    assert_equal(said, 'job id "a b" ' + String(BAD_BYTE) + "1")


def test_minted_ids_are_32_lowercase_hex_digits() raises:
    """128 bits minted into an id are 32 lowercase hex digits in byte order,
    and that text is itself a job id."""
    var id = JobId.minted(_bits())
    assert_equal(id.as_str(), "0123456789abcdeffedcba9876543210")
    assert_equal(id.as_str().byte_length(), 32)
    assert_true(JobId.parse(id.as_str()) == id)


def test_every_ascii_byte_is_judged_by_the_job_id_alphabet() raises:
    """Of the 128 ASCII bytes, exactly the letters of both cases, the digits,
    `.`, `_` and `-` make an id of one byte; any other is refused as a `Byte`
    fault at offset 0."""
    for c in range(128):
        var text = String(chr(c))
        var is_letter = (c >= ord("a") and c <= ord("z")) or (c >= ord("A") and c <= ord("Z"))
        var is_digit = c >= ord("0") and c <= ord("9")
        var want = is_letter or is_digit or c == ord(".") or c == ord("_") or c == ord("-")
        var got = _refusal(text)
        assert_equal(not Bool(got), want, String(c))
        if not want:
            assert_true(got.value().fault == JobIdFault.Byte(0), String(c))


def test_the_length_bounds_are_1_and_100() raises:
    """One byte and 100 bytes are accepted; 0 and 101 are refused with the
    fault for their length."""
    assert_false(Bool(_refusal("a")))
    assert_false(Bool(_refusal(_rep("a", 100))))
    assert_true(_refusal("").value().fault == JobIdFault.Empty())
    assert_true(_refusal(_rep("a", 101)).value().fault == JobIdFault.TooLong(101))


def test_job_id_faults_are_told_apart() raises:
    """Each fault is its own variant: the test for a variant holds for it
    alone, and faults with different payloads are not equal."""
    assert_true(JobIdFault.Empty().is_empty())
    assert_false(JobIdFault.Empty().is_too_long())
    assert_false(JobIdFault.Empty().is_byte())
    assert_true(JobIdFault.TooLong(101).is_too_long())
    assert_false(JobIdFault.TooLong(101).is_empty())
    assert_false(JobIdFault.TooLong(101).is_byte())
    assert_true(JobIdFault.Byte(0).is_byte())
    assert_false(JobIdFault.Byte(0).is_empty())
    assert_false(JobIdFault.Byte(0).is_too_long())
    assert_false(JobIdFault.TooLong(101) == JobIdFault.TooLong(102))
    assert_false(JobIdFault.Byte(1) == JobIdFault.Byte(2))
    assert_true(JobIdFault.Byte(1) == JobIdFault.Byte(1))
    assert_false(JobIdFault.Empty() == JobIdFault.Byte(0))


def test_job_id_errors_compare_by_value_and_fault() raises:
    """Two errors are equal only when both the text and the fault are."""
    var a = JobIdError(value="x y", fault=JobIdFault.Byte(1))
    assert_true(a == JobIdError(value="x y", fault=JobIdFault.Byte(1)))
    assert_false(a == JobIdError(value="x z", fault=JobIdFault.Byte(1)))
    assert_false(a == JobIdError(value="x y", fault=JobIdFault.Byte(2)))
    assert_equal(a.value, "x y")
    assert_true(a.fault == JobIdFault.Byte(1))


def test_job_ids_compare_and_order_by_text() raises:
    """Ids with the same text are equal, and ids order by their text."""
    assert_true(JobId.parse("a") == JobId.parse("a"))
    assert_false(JobId.parse("a") == JobId.parse("b"))
    assert_true(JobId.parse("a") < JobId.parse("b"))
    assert_true(JobId.parse("A") < JobId.parse("a"))


def test_a_minted_id_of_all_zero_and_all_one_bits() raises:
    """The extreme bit patterns mint 32 `0` digits and 32 `f` digits."""
    var zeros = List[UInt8]()
    var ones = List[UInt8]()
    for _ in range(16):
        zeros.append(0x00)
        ones.append(0xFF)
    assert_equal(JobId.minted(zeros).as_str(), _rep("0", 32))
    assert_equal(JobId.minted(ones).as_str(), _rep("f", 32))


def test_every_comparison_operator_of_a_job_id_follows_its_text() raises:
    """`!=`, `<=`, `>` and `>=` of job ids agree with the order of the text."""
    assert_true(JobId.parse("a") != JobId.parse("b"))
    assert_true(JobId.parse("a") <= JobId.parse("b"))
    assert_true(JobId.parse("b") > JobId.parse("a"))
    assert_true(JobId.parse("b") >= JobId.parse("b"))
    assert_false(JobId.parse("a") >= JobId.parse("b"))


def test_faults_and_errors_that_differ_are_not_equal() raises:
    """`!=` of faults and of errors is the negation of `==`."""
    assert_true(JobIdFault.Empty() != JobIdFault.TooLong(101))
    assert_false(JobIdFault.Byte(1) != JobIdFault.Byte(1))
    var a = JobIdError(value="x", fault=JobIdFault.Empty())
    assert_true(a != JobIdError(value="y", fault=JobIdFault.Empty()))
    assert_false(a != JobIdError(value="x", fault=JobIdFault.Empty()))


def main() raises:
    test_job_id_grammar_is_enforced()
    test_an_empty_or_over_long_id_is_refused_with_its_fault()
    test_a_bad_byte_is_refused_with_its_offset()
    test_the_fault_texts_never_hold_the_value()
    test_minted_ids_are_32_lowercase_hex_digits()
    test_every_ascii_byte_is_judged_by_the_job_id_alphabet()
    test_the_length_bounds_are_1_and_100()
    test_job_id_faults_are_told_apart()
    test_job_id_errors_compare_by_value_and_fault()
    test_job_ids_compare_and_order_by_text()
    test_a_minted_id_of_all_zero_and_all_one_bits()
    test_every_comparison_operator_of_a_job_id_follows_its_text()
    test_faults_and_errors_that_differ_are_not_equal()
    print("test_job_id: PASS")
