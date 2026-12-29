# =============================================================================
# test_sign.mojo: what a callback carries besides its URL: the
# `webhook-signature` value and the `webhook-id` (sections 5.5 and 5.6 of
# docs/design/job-retry-and-completion-callback.md).
#
# The port of the two inline tests of crates/js-callback/src/sign.rs
# (`signature_matches_the_specifications_test_vector`,
# `the_webhook_id_reveals_nothing_of_the_job`) and of the one test of
# crates/js-callback/tests/sign.rs
# (`signature_matches_the_reference_for_an_empty_body`), every value kept. The
# specification's secret is `whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw`, whose
# 24 key bytes are written here in hex (the base64 decode of its text), since
# `signature` takes the key as bytes (Rust's private form is public in Mojo so
# the vector can run). The re-exports of the key and the answer words that
# Rust's lib.rs makes are held by the last two cases.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_callback import (
    CallbackAnswer,
    FailureClass,
    MAX_SIGNING_KEY_LEN,
    MIN_SIGNING_KEY_LEN,
    SigningKey,
    WEBHOOK_ID_BYTES,
    mint_webhook_id,
    sign,
    signature,
)


def _counting(len: Int) -> List[UInt8]:
    """The bytes 0, 1, 2 and so on, `len` of them."""
    var out = List[UInt8]()
    for i in range(len):
        out.append(UInt8(i))
    return out^


def _bytes_of_hex(hex: String) -> List[UInt8]:
    var digits = hex.as_bytes()
    var out = List[UInt8]()
    for i in range(0, len(digits), 2):
        out.append(UInt8(_nibble(digits[i]) * 16 + _nibble(digits[i + 1])))
    return out^


def _nibble(c: UInt8) -> Int:
    if c >= 0x61:
        return Int(c) - 0x61 + 10
    return Int(c) - 0x30


def _text_bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    var raw = text.as_bytes()
    for i in range(len(raw)):
        out.append(raw[i])
    return out^


def _draw(first: UInt8, step: UInt8) -> InlineArray[UInt8, 16]:
    """Sixteen bytes: `first`, then each one `step` more than the one before."""
    var out = InlineArray[UInt8, 16](fill=UInt8(0))
    var at = first
    for i in range(16):
        out[i] = at
        at = at + step
    return out^


def test_a_webhook_id_is_sixteen_bytes_of_randomness() raises:
    """Asserts `WEBHOOK_ID_BYTES` is 16. Catches an id drawn from another number
    of bytes than the store's id source gives."""
    assert_equal(WEBHOOK_ID_BYTES, 16)


def test_signature_matches_the_specifications_test_vector() raises:
    """Asserts the Standard Webhooks specification's own test vector, whose
    secret is `whsec_MfKQ9r8GKYqrTwjUPD8ILPZIo2LaLaSw` and whose body is not
    empty, against the value the specification publishes. Catches a signed text
    that is not `id.timestamp.body`, a key encoded before it is used, a
    URL-safe alphabet in place of the standard one, and a missing `v1,`."""
    var spec_key = _bytes_of_hex("31f290f6bf06298aab4f08d43c3f082cf648a362da2da4b0")
    assert_equal(len(spec_key), 24)
    assert_equal(
        signature(
            spec_key,
            "msg_p5jXN8AQM9LWM0D4loKWxJek",
            UInt64(1_614_265_330),
            _text_bytes('{"test": 2432232314}'),
        ),
        "v1,g0hM9SsE+OTPJTGt/tmIKtSyZlE3uFJELVlNIOLJ1OE=",
    )


def test_signature_matches_the_reference_for_an_empty_body() raises:
    """Asserts the signature of an empty body under the shortest key (32 bytes)
    and the longest (64 bytes, a whole HMAC block), each against its reference
    value a separate HMAC-SHA256 implementation computed. Catches a signed text
    that does not end at the second dot for an empty body, a key padded or
    hashed otherwise than HMAC does, the URL-safe alphabet in place of the
    standard one, and a missing `v1,`."""
    var shortest = SigningKey.new(_counting(32))
    var longest = SigningKey.new(_counting(64))
    assert_equal(
        sign(shortest, "msg_2KWPBgLlAfxdpx2AI54pPJ85f4W", UInt64(1_798_761_600)),
        "v1,2YmkLa/YKkNC4uexQssZVwnzHzOjtQlyypa8SU0FrjI=",
    )
    assert_equal(
        sign(longest, "AAECAwQFBgcICQoLDA0ODw", UInt64(4_102_444_800)),
        "v1,ug4avuwX87kotpVr757uFh4pnDXf8ideJ6MmAaEKWpI=",
    )


def test_the_signature_of_the_senders_tests_matches_its_reference() raises:
    """Asserts the signature the sender's tests send (id
    `AAECAwQFBgcICQoLDA0ODw`, timestamp 1798761600, the key of the bytes 0 to
    31) against its reference value, which test_sender_https.mojo reads off the
    wire. Catches a signature over another text than the one the request
    carries."""
    var key = SigningKey.new(_counting(32))
    assert_equal(
        sign(key, "AAECAwQFBgcICQoLDA0ODw", UInt64(1_798_761_600)),
        "v1,LnmnFoYopwXHnsZ0Wh/Xiu8raPGSGuBjRcb43YsTs6M=",
    )


def test_the_signature_follows_the_id_the_timestamp_and_the_body() raises:
    """Asserts that a signature with an empty body is `sign`'s, and that
    changing the id, the timestamp, the body or one byte of the key gives
    another signature. Catches a signature that leaves one of them out of the
    signed text."""
    var bytes = _counting(32)
    var key = SigningKey.new(_counting(32))
    var base = sign(key, "id-1", UInt64(100))
    assert_equal(signature(bytes, "id-1", UInt64(100), List[UInt8]()), base)
    assert_false(sign(key, "id-2", UInt64(100)) == base)
    assert_false(sign(key, "id-1", UInt64(101)) == base)
    assert_false(signature(bytes, "id-1", UInt64(100), _text_bytes("x")) == base)
    var other = _counting(32)
    other[31] = UInt8(99)
    assert_false(signature(other, "id-1", UInt64(100), List[UInt8]()) == base)
    assert_true(base.startswith("v1,"))
    # v1, plus the 44 characters of the base64 of 32 bytes.
    assert_equal(base.byte_length(), 3 + 44)


def test_the_webhook_id_reveals_nothing_of_the_job() raises:
    """Asserts the whole `webhook-id` minted from two draws, the bytes 0 to 15
    and sixteen 0xff bytes (which use the two URL-safe letters and no padding),
    and that two draws for one job id give two ids, neither holding the job id.
    Catches an id derived from the job, the standard alphabet (whose `+` and `/`
    a receiver's path or log could mangle), and padding."""
    var first = _draw(0, 1)
    assert_equal(mint_webhook_id(first), "AAECAwQFBgcICQoLDA0ODw")
    assert_equal(mint_webhook_id(_draw(0xFF, 0)), "_____________________w")
    # The same job id, submitted again after its retention ended: a new draw.
    var job = "job-7"
    var before = mint_webhook_id(first)
    var again = mint_webhook_id(_draw(7, 0))
    assert_false(before == again)
    assert_false(job in before)
    assert_false(job in again)


def test_the_key_words_are_re_exported() raises:
    """Asserts that `MIN_SIGNING_KEY_LEN` and `MAX_SIGNING_KEY_LEN` are 32 and
    64 here as in js_types, and that a key of either length is accepted and one
    byte outside is refused with the length it had. Catches a re-export of other
    bounds."""
    assert_equal(MIN_SIGNING_KEY_LEN, 32)
    assert_equal(MAX_SIGNING_KEY_LEN, 64)
    _ = SigningKey.new(_counting(32))
    _ = SigningKey.new(_counting(64))
    var refused = String("")
    try:
        _ = SigningKey.new(_counting(31))
    except e:
        refused = String(e)
    assert_equal(refused, "a callback signing key is 32 to 64 bytes, not 31")
    var refused_long = String("")
    try:
        _ = SigningKey.new(_counting(65))
    except e:
        refused_long = String(e)
    assert_equal(refused_long, "a callback signing key is 32 to 64 bytes, not 65")


def test_the_answer_words_are_re_exported() raises:
    """Asserts the words of `FailureClass` (`failed`, `refused-address`) and
    that the three answers are distinct. Catches an answer or class lost in the
    re-export."""
    assert_equal(String(FailureClass.Failed.as_str()), "failed")
    assert_equal(String(FailureClass.RefusedAddress.as_str()), "refused-address")
    assert_false(CallbackAnswer.Delivered() == CallbackAnswer.Abandoned())
    assert_false(
        CallbackAnswer.Failed(FailureClass.Failed)
        == CallbackAnswer.Failed(FailureClass.RefusedAddress)
    )


def main() raises:
    test_a_webhook_id_is_sixteen_bytes_of_randomness()
    test_signature_matches_the_specifications_test_vector()
    test_signature_matches_the_reference_for_an_empty_body()
    test_the_signature_of_the_senders_tests_matches_its_reference()
    test_the_signature_follows_the_id_the_timestamp_and_the_body()
    test_the_webhook_id_reveals_nothing_of_the_job()
    test_the_key_words_are_re_exported()
    test_the_answer_words_are_re_exported()
    print("test_sign: PASS")
