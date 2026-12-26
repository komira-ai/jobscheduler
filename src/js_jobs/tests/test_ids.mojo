# =============================================================================
# test_ids.mojo: client names, instance and allocation ids, and the sources of
# minted ids.
#
# The ported tests of crates/js-jobs/src/ids.rs (`client_name_grammar_is_enforced`,
# `minted_ids_are_32_lowercase_hex_digits`, `an_instance_id_keeps_its_name`,
# `random_ids_differ_from_draw_to_draw`, `a_failed_draw_is_an_error_with_its_code`,
# `a_script_repeats_from_its_start`), with every ASCII byte against the client
# name alphabet, the length boundaries and the order of allocation ids.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_jobs.ids import (
    AllocationId,
    ClientName,
    ClientNameError,
    DEFAULT_CLIENT_NAME,
    IdSource,
    InstanceId,
    JobId,
    MAX_CLIENT_NAME_LEN,
    MAX_JOB_ID_LEN,
    MintError,
    RANDOM_FAILED_CODE,
    RandomIds,
    ScriptedIds,
    mint_from_draw,
)

comptime ALLOWED = "abcxyzABCXYZ0189._-"
comptime CLIENT_NAME_TEXT = "a client name must be 1 to 40 bytes of letters, digits, '.', '_' and '-'"


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _refusal(text: String) -> Optional[ClientNameError]:
    """The error `ClientName.parse` refuses `text` with, or None when accepted."""
    try:
        _ = ClientName.parse(text)
    except e:
        return Optional[ClientNameError](e)
    return Optional[ClientNameError]()


def _bits() -> List[UInt8]:
    return [
        0x01, 0x23, 0x45, 0x67, 0x89, 0xAB, 0xCD, 0xEF,
        0xFE, 0xDC, 0xBA, 0x98, 0x76, 0x54, 0x32, 0x10,
    ]


def _fill(byte: UInt8) -> List[UInt8]:
    return List[UInt8](length=16, fill=byte)


def _mint_failure[I: IdSource](source: I) -> Optional[MintError]:
    """The error `source` mints, or None when it mints bits."""
    try:
        _ = source.mint()
    except e:
        return Optional[MintError](e)
    return Optional[MintError]()


def test_client_name_grammar_is_enforced() raises:
    """A name of one byte, one of exactly 40 bytes over the whole alphabet, a
    dotted one and `default` are accepted and read back as given; the empty
    text, 41 bytes, `/`, a space, `=` and a byte of a multi-byte character are
    refused with a constant message; `default` parses to the default client.
    Catches a client name bound off by one at either end, an alphabet that
    admits a separator, a space, `=` or a byte of a multi-byte character, and a
    refusal that repeats the text (which may be a token written where the name
    belongs)."""
    var allowed = String(ALLOWED)
    var allowed_bytes = allowed.as_bytes()
    var longest = String("")
    for i in range(MAX_CLIENT_NAME_LEN):
        longest += chr(Int(allowed_bytes[i % len(allowed_bytes)]))
    assert_equal(longest.byte_length(), 40)
    var good: List[String] = ["a", longest, "ci.Build_1-a", "default"]
    for i in range(len(good)):
        var name = ClientName.parse(good[i])
        assert_equal(name.as_str(), good[i])
        assert_equal(String(name), good[i])
    var e_acute = String(chr(0xE9))
    var bad: List[String] = [
        "",
        _rep("a", MAX_CLIENT_NAME_LEN + 1),
        "a/b",
        "a b",
        "a=b",
        "caf" + e_acute,
    ]
    for i in range(len(bad)):
        assert_true(Bool(_refusal(bad[i])), bad[i])
    assert_true(
        ClientName.parse(String(DEFAULT_CLIENT_NAME))
        == ClientName.default_client()
    )
    assert_equal(ClientName.default_client().as_str(), "default")
    assert_equal(String(ClientNameError()), CLIENT_NAME_TEXT)
    var said = String(_refusal("secret token=1").value())
    assert_equal(said, CLIENT_NAME_TEXT)


def test_every_ascii_byte_is_judged_by_the_client_name_alphabet() raises:
    """Of the 128 ASCII bytes, exactly the letters of both cases, the digits,
    `.`, `_` and `-` make a client name of one byte.
    Catches an alphabet that differs from the job id alphabet in one byte."""
    for c in range(128):
        var is_letter = (c >= ord("a") and c <= ord("z")) or (
            c >= ord("A") and c <= ord("Z")
        )
        var is_digit = c >= ord("0") and c <= ord("9")
        var want = (
            is_letter
            or is_digit
            or c == ord(".")
            or c == ord("_")
            or c == ord("-")
        )
        assert_equal(not Bool(_refusal(String(chr(c)))), want, String(c))


def test_client_name_length_bounds_are_1_and_40() raises:
    """One byte and 40 bytes are accepted; 0 and 41 are refused, and a name
    keeps its order as text.
    Catches a limit read as 100 (the job id limit) or as 39."""
    assert_false(Bool(_refusal("a")))
    assert_false(Bool(_refusal(_rep("a", 40))))
    assert_true(Bool(_refusal("")))
    assert_true(Bool(_refusal(_rep("a", 41))))
    assert_equal(MAX_CLIENT_NAME_LEN, 40)
    assert_equal(MAX_JOB_ID_LEN, 100)
    var low = ClientName.parse("alpha")
    var high = ClientName.parse("beta")
    assert_true(low < high)
    assert_true(high > low)
    assert_false(low == high)
    assert_true(low == ClientName.parse("alpha"))


def test_minted_ids_are_32_lowercase_hex_digits() raises:
    """A job id and an allocation id minted from the same 16 bytes spell them
    as 32 lowercase hex digits in byte order, and the allocation id gives the
    bits back.
    Catches an allocation id written other than as 32 lowercase hex digits in
    byte order, and minted job ids and allocation ids that spell the same bits
    differently."""
    var bits = _bits()
    var id = JobId.minted(bits)
    assert_equal(id.as_str(), "0123456789abcdeffedcba9876543210")
    assert_true(JobId.parse(id.as_str()) == id)
    var allocation = AllocationId.from_bits(bits)
    assert_equal(allocation.bits(), bits)
    assert_equal(String(allocation), "0123456789abcdeffedcba9876543210")
    assert_equal(String(allocation), id.as_str())


def test_allocation_ids_order_as_their_bytes_do() raises:
    """Allocation ids compare as the 16 bytes read left to right: the first
    byte decides before the last, and a difference in the low word decides only
    between ids of the same high word.
    Catches an order that reads the bytes backwards or compares the words
    unsigned in the wrong sense."""
    var low = _fill(0)
    var high_first = _fill(0)
    high_first[0] = 1
    var high_last = _fill(0)
    high_last[15] = 1
    var top = _fill(0xFF)
    var a = AllocationId.from_bits(low)
    var b = AllocationId.from_bits(high_last)
    var c = AllocationId.from_bits(high_first)
    var d = AllocationId.from_bits(top)
    assert_true(a < b)
    assert_true(b < c)
    assert_true(c < d)
    assert_true(d > c)
    assert_true(a <= a)
    assert_true(a >= a)
    assert_false(b < a)
    assert_false(a == b)
    assert_true(a == AllocationId.from_bits(_fill(0)))
    assert_equal(d.bits(), top)
    assert_equal(String(d), _rep("ff", 16))
    assert_equal(String(a), _rep("00", 16))


def test_an_instance_id_keeps_its_name() raises:
    """An instance id reads back as the name it was made with, in text and in
    its written form, and instance ids order as their names do.
    Catches an instance name that is changed on the way in or out."""
    var instance = InstanceId("server-a")
    assert_equal(instance.as_str(), "server-a")
    assert_equal(String(instance), "server-a")
    assert_true(instance == InstanceId(String("server-a")))
    assert_true(instance < InstanceId("server-b"))
    assert_false(instance == InstanceId("server-b"))


def test_random_ids_differ_from_draw_to_draw() raises:
    """Two draws of the system source are 16 bytes each and differ.
    Catches a source that hands out the same bits twice, or bits of the wrong
    length."""
    var source = RandomIds()
    var first = source.mint()
    var second = source.mint()
    assert_equal(len(first), 16)
    assert_equal(len(second), 16)
    assert_true(first != second)


def test_a_failed_draw_is_an_error_with_its_code() raises:
    """A draw that gave no bits is a `MintError` of the code it was given, with
    the Rust message; a draw that gave bits is those bits.
    Catches a failed draw turned into bits (all zeros, say) instead of an
    error."""
    var failed = String("")
    var code = UInt32(0)
    try:
        _ = mint_from_draw(Optional[List[UInt8]](), 7)
    except e:
        failed = String(e)
        code = e.code
    assert_equal(code, 7)
    assert_equal(failed, "the system random source failed (code 7)")
    assert_true(
        failed.startswith("the system random source failed (code ")
    )
    assert_equal(
        String(MintError(code=RANDOM_FAILED_CODE)),
        "the system random source failed (code 1)",
    )
    assert_true(MintError(code=3) == MintError(code=3))
    assert_false(MintError(code=3) == MintError(code=4))
    var bits = _bits()
    assert_equal(mint_from_draw(Optional[List[UInt8]](bits.copy()), 7), bits)


def test_a_script_repeats_from_its_start() raises:
    """A script of two ids gives the first, the second, then the first again,
    and every copy of the source shares the cursor.
    Catches a script that does not start over after its last id, and a copy
    that starts from the beginning."""
    var script = ScriptedIds(_fill(1), [_fill(2)])
    assert_equal(script.mint(), _fill(1))
    var copy = script.copy()
    assert_equal(copy.mint(), _fill(2))
    assert_equal(script.mint(), _fill(1))
    assert_equal(copy.mint(), _fill(2))
    assert_false(Bool(_mint_failure(script)))
    var single = ScriptedIds(_fill(9), List[List[UInt8]]())
    assert_equal(single.mint(), _fill(9))
    assert_equal(single.mint(), _fill(9))


def main() raises:
    test_client_name_grammar_is_enforced()
    test_every_ascii_byte_is_judged_by_the_client_name_alphabet()
    test_client_name_length_bounds_are_1_and_40()
    test_minted_ids_are_32_lowercase_hex_digits()
    test_allocation_ids_order_as_their_bytes_do()
    test_an_instance_id_keeps_its_name()
    test_random_ids_differ_from_draw_to_draw()
    test_a_failed_draw_is_an_error_with_its_code()
    test_a_script_repeats_from_its_start()
    print("test_ids: PASS")
