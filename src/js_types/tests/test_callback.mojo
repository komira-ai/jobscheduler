# =============================================================================
# test_callback.mojo: the key a job's completion callback is signed with
# (`SigningKey`), the refusal of a key of the wrong length, and what one try's
# answer meant (`CallbackAnswer`, `FailureClass`).
#
# The port of the tests of crates/js-types/src/callback.rs. Rust's `Debug` of a
# key, which hides it, is the key's `write_to` here. The check of the `Debug`
# of an `Option` holding a key is not ported: Mojo has no `Option` text form
# this package defines.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    MAX_SIGNING_KEY_LEN,
    MIN_SIGNING_KEY_LEN,
    CallbackAnswer,
    FailureClass,
    SigningKey,
    SigningKeyError,
)


def _counted(length: Int) -> List[UInt8]:
    """`length` bytes counting up from 0, as the Rust test's `byte as u8`."""
    var out = List[UInt8]()
    for i in range(length):
        out.append(UInt8(i % 256))
    return out^


def _filled(length: Int) -> List[UInt8]:
    var out = List[UInt8]()
    for _ in range(length):
        out.append(UInt8(ord("s")))
    return out^


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _refused_len(bytes: List[UInt8]) -> Int:
    """The length `SigningKey.new` names in its refusal; -1 when it takes the
    bytes."""
    try:
        _ = SigningKey.new(bytes.copy())
    except e:
        return e.len
    return -1


def test_a_key_is_32_to_64_bytes() raises:
    var lengths: List[Int] = [MIN_SIGNING_KEY_LEN, MAX_SIGNING_KEY_LEN]
    for length in lengths:
        var bytes = _counted(length)
        var key = SigningKey.new(bytes.copy())
        assert_true(key.as_bytes() == bytes)
    var refused: List[Int] = [
        0,
        MIN_SIGNING_KEY_LEN - 1,
        MAX_SIGNING_KEY_LEN + 1,
    ]
    for length in refused:
        assert_equal(_refused_len(_filled(length)), length)
    assert_equal(
        String(SigningKeyError(len=65)),
        "a callback signing key is 32 to 64 bytes, not 65",
    )


def test_a_keys_debug_shows_nothing_of_it() raises:
    var short = SigningKey.new(_bytes("0123456789abcdef0123456789abcdef"))
    var long = SigningKey.new(_filled(MAX_SIGNING_KEY_LEN))
    assert_equal(String(short), "SigningKey(..)")
    assert_equal(String(long), "SigningKey(..)")


def test_each_failure_class_has_its_word() raises:
    assert_equal(FailureClass.RefusedAddress.as_str(), "refused-address")
    assert_equal(FailureClass.Failed.as_str(), "failed")
    assert_true(
        CallbackAnswer.Failed(FailureClass.RefusedAddress)
        != CallbackAnswer.Failed(FailureClass.Failed)
    )
    assert_true(CallbackAnswer.Delivered() != CallbackAnswer.Abandoned())


# ---- the cases the ported tests leave out -----------------------------------


def test_the_key_bounds_are_32_and_64() raises:
    assert_equal(MIN_SIGNING_KEY_LEN, 32)
    assert_equal(MAX_SIGNING_KEY_LEN, 64)


def test_a_key_just_inside_each_bound_is_taken_and_just_outside_is_refused() raises:
    assert_equal(_refused_len(_filled(31)), 31)
    assert_equal(_refused_len(_filled(32)), -1)
    assert_equal(_refused_len(_filled(33)), -1)
    assert_equal(_refused_len(_filled(63)), -1)
    assert_equal(_refused_len(_filled(64)), -1)
    assert_equal(_refused_len(_filled(65)), 65)
    assert_equal(_refused_len(_filled(1000)), 1000)


def test_a_refusal_names_the_length_it_was_given() raises:
    assert_equal(
        String(SigningKeyError(len=0)),
        "a callback signing key is 32 to 64 bytes, not 0",
    )
    assert_equal(
        String(SigningKeyError(len=31)),
        "a callback signing key is 32 to 64 bytes, not 31",
    )
    assert_true(SigningKeyError(len=3) == SigningKeyError(len=3))
    assert_true(SigningKeyError(len=3) != SigningKeyError(len=4))


def test_keys_are_equal_when_their_bytes_are() raises:
    var a = SigningKey.new(_filled(32))
    var b = SigningKey.new(_filled(32))
    var c = SigningKey.new(_filled(33))
    assert_true(a == b)
    assert_true(a != c)


def test_a_key_hides_itself_in_every_text_form() raises:
    var key = SigningKey.new(_filled(40))
    var text = String(key)
    assert_equal(text, "SigningKey(..)")
    assert_false("sss" in text)
    assert_equal(String(key.copy()), "SigningKey(..)")


def test_each_answer_is_built_and_told_by_its_variant() raises:
    var delivered = CallbackAnswer.Delivered()
    var abandoned = CallbackAnswer.Abandoned()
    var refused = CallbackAnswer.Failed(FailureClass.RefusedAddress)
    var failed = CallbackAnswer.Failed(FailureClass.Failed)
    assert_true(delivered.is_delivered())
    assert_false(delivered.is_abandoned())
    assert_false(delivered.is_failed())
    assert_true(abandoned.is_abandoned())
    assert_false(abandoned.is_delivered())
    assert_false(abandoned.is_failed())
    assert_true(refused.is_failed())
    assert_false(refused.is_delivered())
    assert_false(refused.is_abandoned())
    assert_true(refused.value == FailureClass.RefusedAddress)
    assert_true(failed.value == FailureClass.Failed)
    assert_true(delivered == CallbackAnswer.Delivered())
    assert_true(abandoned == CallbackAnswer.Abandoned())
    assert_true(refused == CallbackAnswer.Failed(FailureClass.RefusedAddress))
    assert_true(failed == CallbackAnswer.Failed(FailureClass.Failed))
    assert_true(delivered != refused)
    assert_true(abandoned != failed)


def test_each_answer_is_written_as_rust_debugs_it() raises:
    assert_equal(String(CallbackAnswer.Delivered()), "Delivered")
    assert_equal(String(CallbackAnswer.Abandoned()), "Abandoned")
    assert_equal(
        String(CallbackAnswer.Failed(FailureClass.RefusedAddress)),
        "Failed(RefusedAddress)",
    )
    assert_equal(
        String(CallbackAnswer.Failed(FailureClass.Failed)), "Failed(Failed)"
    )


def test_each_failure_class_is_written_as_its_variant() raises:
    assert_equal(String(FailureClass.RefusedAddress), "RefusedAddress")
    assert_equal(String(FailureClass.Failed), "Failed")
    assert_true(FailureClass.RefusedAddress != FailureClass.Failed)
    assert_true(FailureClass.Failed == FailureClass.Failed)


def main() raises:
    test_a_key_is_32_to_64_bytes()
    test_a_keys_debug_shows_nothing_of_it()
    test_each_failure_class_has_its_word()
    test_the_key_bounds_are_32_and_64()
    test_a_key_just_inside_each_bound_is_taken_and_just_outside_is_refused()
    test_a_refusal_names_the_length_it_was_given()
    test_keys_are_equal_when_their_bytes_are()
    test_a_key_hides_itself_in_every_text_form()
    test_each_answer_is_built_and_told_by_its_variant()
    test_each_answer_is_written_as_rust_debugs_it()
    test_each_failure_class_is_written_as_its_variant()
    print("test_callback: PASS")
