# =============================================================================
# test_ids.mojo: the name ids (`ClassId`, `HostId`, `ProviderId`,
# `CordonHolder`), `RequestId` with its input-free error, and `LeaseId`.
#
# The ported cases of `accepts_a_valid_id`,
# `refuses_empty_long_and_out_of_alphabet_ids`,
# `a_named_provider_id_is_the_parsed_one`,
# `a_named_provider_id_that_is_not_an_id_is_refused`,
# `request_ids_are_checked_and_the_error_keeps_no_input` and
# `lease_ids_order_and_print` (crates/js-types/src/ids.rs), with the message
# of every id kind, every byte of the ASCII range against the alphabet, and
# the bounds of the length.
#
# `ProviderId.known` is the Rust `const fn` that fails the build on text that
# is not an id; the port raises `IdError` for such text, and the tests call it
# at run time as the Rust test calls it through `catch_unwind`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    ClassId,
    CordonHolder,
    HostId,
    IdError,
    LeaseId,
    ProviderId,
    RequestId,
    RequestIdError,
)

comptime SHAPE_TEXT = " must be 1 to 63 characters of [a-z0-9._-]"


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _is_alphabet(c: Int) -> Bool:
    """Whether the ASCII byte `c` is in `[a-z0-9._-]`."""
    return (
        (c >= ord("a") and c <= ord("z"))
        or (c >= ord("0") and c <= ord("9"))
        or c == ord(".")
        or c == ord("_")
        or c == ord("-")
    )


def _class_refusal(text: String) -> String:
    """The message `ClassId.new` refuses `text` with; empty when accepted."""
    try:
        _ = ClassId.new(text)
    except e:
        return String(e)
    return String("")


def _host_refusal(text: String) -> String:
    try:
        _ = HostId.new(text)
    except e:
        return String(e)
    return String("")


def _provider_refusal(text: String) -> String:
    try:
        _ = ProviderId.new(text)
    except e:
        return String(e)
    return String("")


def _holder_refusal(text: String) -> String:
    try:
        _ = CordonHolder.new(text)
    except e:
        return String(e)
    return String("")


def _request_refused(text: String) -> Bool:
    try:
        _ = RequestId.new(text)
    except e:
        return True
    return False


def _request_error(text: String) -> Optional[RequestIdError]:
    """The error `RequestId.new` refuses `text` with, or None when accepted."""
    try:
        _ = RequestId.new(text)
    except e:
        return Optional[RequestIdError](e.copy())
    return Optional[RequestIdError]()


def _known_refused(text: String) -> Bool:
    try:
        _ = ProviderId.known(text)
    except e:
        return True
    return False


def test_accepts_a_valid_id() raises:
    """A well-formed id is accepted and read back unchanged, by `as_str` and
    by its text form."""
    var id = HostId.new("gpu-01.a_b")
    assert_equal(id.as_str(), "gpu-01.a_b")
    assert_equal(String(id), "gpu-01.a_b")


def test_refuses_empty_long_and_out_of_alphabet_ids() raises:
    """An empty id, a 64-character id and an uppercase id are refused, and a
    63-character id is accepted; the refusal of an uppercase provider id names
    the kind and quotes the text."""
    assert_true(_class_refusal("") != "")
    assert_true(_class_refusal(_rep("a", 64)) != "")
    assert_equal(_class_refusal(_rep("a", 63)), "")
    assert_true(_provider_refusal("Pool").startswith('provider id "Pool"'))


def test_a_refusal_escapes_hidden_characters_as_rust_writes_them() raises:
    """The refusal quotes the text as Rust's `{:?}` does: a right-to-left
    override and a C1 control are written as `\\u{..}`, so the message
    cannot reorder or hide the log line, and a printable accented letter is
    copied."""
    assert_equal(
        _provider_refusal("a" + chr(0x202E) + "b" + chr(0x85) + chr(0xE9)),
        'provider id "a\\u{202e}b\\u{85}' + chr(0xE9) + '" must be 1 to 63'
        " characters of [a-z0-9._-]",
    )


def test_a_named_provider_id_is_the_parsed_one() raises:
    """A provider id written in code equals the same text read at run time,
    and is checked as `new` checks: every kind of alphabet character and the
    longest length pass."""
    var lambda_id = ProviderId.known("lambdalabs")
    assert_true(lambda_id == ProviderId.new("lambdalabs"))
    assert_equal(ProviderId.known("fake").as_str(), "fake")
    var every: List[String] = ["a-z.0_9", _rep("a", 63)]
    for i in range(len(every)):
        assert_true(ProviderId.known(every[i]) == ProviderId.new(every[i]))


def test_a_named_provider_id_that_is_not_an_id_is_refused() raises:
    """A provider id written in code that is not an id is refused, as `new`
    refuses it: too long, empty, or out of the alphabet."""
    var bad: List[String] = ["", "Pool", "a b", _rep("a", 64)]
    for i in range(len(bad)):
        assert_true(_known_refused(bad[i]), bad[i])
        assert_true(_provider_refusal(bad[i]) != "", bad[i])


def test_request_ids_are_checked_and_the_error_keeps_no_input() raises:
    """A request id takes the id alphabet and length, and the error for a
    refused one does not carry the text it refused."""
    var id = RequestId.new("req-1.a_b")
    assert_equal(id.as_str(), "req-1.a_b")
    assert_equal(String(id), "req-1.a_b")
    _ = RequestId.new(_rep("a", 63))
    var empty = _request_error("")
    assert_true(Bool(empty))
    assert_true(empty.value() == RequestIdError())
    var bad: List[String] = ["BAD ID", "x y z", "q/q", _rep("a", 64)]
    for i in range(len(bad)):
        var err = _request_error(bad[i])
        assert_true(Bool(err), bad[i])
        assert_true(err.value() == RequestIdError())
        var shown = String(err.value())
        assert_equal(shown.find(bad[i]).or_else(-1), -1, shown)


def test_lease_ids_order_and_print() raises:
    """Lease ids order by term and then sequence and print as
    `term-sequence`."""
    var a = LeaseId.new(1, 9)
    var b = LeaseId.new(2, 0)
    assert_true(a < b)
    assert_equal(b.term(), 2)
    assert_equal(a.sequence(), 9)
    assert_equal(String(a), "1-9")


def test_a_lease_id_with_the_same_term_orders_by_sequence() raises:
    """Within one term a lease with the smaller sequence is the smaller one;
    two leases with the same pair are equal and neither is smaller."""
    var a = LeaseId.new(3, 1)
    var b = LeaseId.new(3, 2)
    assert_true(a < b)
    assert_false(b < a)
    assert_true(a == LeaseId.new(3, 1))
    assert_false(a == b)
    assert_false(a < LeaseId.new(3, 1))
    assert_true(LeaseId.new(4, 0) > LeaseId.new(3, 99))


def test_a_lease_id_holds_the_largest_term_and_sequence() raises:
    """The largest u64 term and sequence are kept and printed whole."""
    var top = LeaseId.new(UInt64.MAX, UInt64.MAX)
    assert_equal(top.term(), UInt64.MAX)
    assert_equal(top.sequence(), UInt64.MAX)
    assert_equal(String(top), "18446744073709551615-18446744073709551615")
    assert_equal(String(LeaseId.new(0, 0)), "0-0")


def test_every_ascii_byte_is_judged_by_the_alphabet() raises:
    """Of the 128 ASCII bytes, exactly `a-z`, `0-9`, `.`, `_` and `-` make an
    id of one byte, for every kind of id."""
    for c in range(128):
        var text = String(chr(c))
        var want = _is_alphabet(c)
        assert_equal(_class_refusal(text) == "", want, "class " + String(c))
        assert_equal(_host_refusal(text) == "", want, "host " + String(c))
        assert_equal(_provider_refusal(text) == "", want, "provider " + String(c))
        assert_equal(_holder_refusal(text) == "", want, "holder " + String(c))
        assert_equal(not _request_refused(text), want, "request " + String(c))
        assert_equal(not _known_refused(text), want, "known " + String(c))


def test_a_non_ascii_character_is_refused() raises:
    """A letter outside ASCII is refused even when the id is short, and one
    inside an otherwise valid id is refused."""
    var e_acute = String(chr(0xE9))
    assert_true(_host_refusal(e_acute) != "")
    assert_true(_host_refusal("caf" + e_acute) != "")
    assert_true(_request_refused("caf" + e_acute))
    assert_true(_known_refused("caf" + e_acute))


def test_the_length_bound_is_63_for_every_kind() raises:
    """63 characters pass and 64 are refused, for every kind of id, and one
    character passes."""
    assert_equal(_class_refusal(_rep("a", 63)), "")
    assert_equal(_host_refusal(_rep("a", 63)), "")
    assert_equal(_provider_refusal(_rep("a", 63)), "")
    assert_equal(_holder_refusal(_rep("a", 63)), "")
    assert_false(_request_refused(_rep("a", 63)))
    assert_true(_host_refusal(_rep("a", 64)) != "")
    assert_true(_provider_refusal(_rep("a", 64)) != "")
    assert_true(_holder_refusal(_rep("a", 64)) != "")
    assert_true(_request_refused(_rep("a", 64)))
    assert_equal(_host_refusal("a"), "")
    assert_true(_request_refused(""))
    assert_true(_host_refusal("") != "")
    assert_true(_holder_refusal("") != "")


def test_each_kind_of_id_names_itself_in_its_refusal() raises:
    """The message of a refusal is the kind, `id`, the refused text quoted as
    Rust quotes it, and the rule, for every kind (`class`, `host`,
    `provider`, `cordon holder`)."""
    assert_equal(_class_refusal("A"), 'class id "A"' + SHAPE_TEXT)
    assert_equal(_host_refusal("b c"), 'host id "b c"' + SHAPE_TEXT)
    assert_equal(_provider_refusal(""), 'provider id ""' + SHAPE_TEXT)
    assert_equal(_holder_refusal("x/y"), 'cordon holder id "x/y"' + SHAPE_TEXT)
    # A quote and a backslash are escaped as Rust's `{:?}` escapes them.
    assert_equal(_host_refusal('a"b\\c'), 'host id "a\\"b\\\\c"' + SHAPE_TEXT)


def test_a_request_id_error_writes_its_fixed_message() raises:
    """The request id error writes a fixed text that holds no input."""
    assert_equal(
        String(RequestIdError()),
        "a request id must be 1 to 63 characters of [a-z0-9._-]",
    )
    assert_true(RequestIdError() == RequestIdError())


def test_ids_of_one_kind_compare_by_text() raises:
    """Two ids with the same text are equal, two with different text are not,
    and ids order by their text."""
    assert_true(ClassId.new("a") == ClassId.new("a"))
    assert_false(ClassId.new("a") == ClassId.new("b"))
    assert_true(HostId.new("a") < HostId.new("b"))
    assert_false(HostId.new("b") < HostId.new("a"))
    assert_true(CordonHolder.new("x") == CordonHolder.new("x"))
    assert_true(RequestId.new("r1") < RequestId.new("r2"))
    assert_true(RequestId.new("r1") == RequestId.new("r1"))
    assert_equal(String(ClassId.new("gpu-host")), "gpu-host")
    assert_equal(String(CordonHolder.new("holder.1")), "holder.1")
    assert_equal(ProviderId.new("p").as_str(), "p")
    assert_equal(ClassId.new("c").as_str(), "c")
    assert_equal(CordonHolder.new("h").as_str(), "h")


def test_a_trusted_class_id_is_the_id_of_its_text() raises:
    """`from_trusted` builds the class id of a constant without checking it,
    equal to the one `new` builds from the same text."""
    assert_true(ClassId.from_trusted("whole-node") == ClassId.new("whole-node"))
    assert_equal(ClassId.from_trusted("gpu-host").as_str(), "gpu-host")


def test_id_errors_compare_by_kind_and_text() raises:
    """Two refusals are equal when the kind and the refused text are."""
    var a = IdError("host", "A")
    assert_true(a == IdError("host", "A"))
    assert_false(a == IdError("class", "A"))
    assert_false(a == IdError("host", "B"))
    assert_true(a != IdError("host", "B"))
    assert_false(RequestIdError() != RequestIdError())


def test_every_ordering_operator_of_every_id_kind_follows_the_text() raises:
    """`<=`, `>`, `>=` and `!=` of each id kind and of lease ids agree with
    the order of the text (of the term and then the sequence)."""
    assert_true(ClassId.new("a") <= ClassId.new("a"))
    assert_true(ClassId.new("b") > ClassId.new("a"))
    assert_true(ClassId.new("b") >= ClassId.new("b"))
    assert_true(ClassId.new("a") != ClassId.new("b"))
    assert_true(HostId.new("a") <= HostId.new("b"))
    assert_true(HostId.new("b") > HostId.new("a"))
    assert_true(HostId.new("b") >= HostId.new("a"))
    assert_true(HostId.new("a") != HostId.new("b"))
    assert_true(ProviderId.new("a") <= ProviderId.new("b"))
    assert_true(ProviderId.new("b") > ProviderId.new("a"))
    assert_true(ProviderId.new("b") >= ProviderId.new("a"))
    assert_true(ProviderId.new("a") != ProviderId.new("b"))
    assert_true(CordonHolder.new("a") <= CordonHolder.new("b"))
    assert_true(CordonHolder.new("b") > CordonHolder.new("a"))
    assert_true(CordonHolder.new("b") >= CordonHolder.new("a"))
    assert_true(CordonHolder.new("a") != CordonHolder.new("b"))
    assert_true(RequestId.new("a") <= RequestId.new("b"))
    assert_true(RequestId.new("b") > RequestId.new("a"))
    assert_true(RequestId.new("b") >= RequestId.new("a"))
    assert_true(RequestId.new("a") != RequestId.new("b"))
    assert_true(LeaseId.new(1, 2) <= LeaseId.new(1, 2))
    assert_true(LeaseId.new(1, 3) >= LeaseId.new(1, 2))
    assert_false(LeaseId.new(1, 1) >= LeaseId.new(1, 2))
    assert_true(LeaseId.new(1, 1) != LeaseId.new(1, 2))


def main() raises:
    test_accepts_a_valid_id()
    test_refuses_empty_long_and_out_of_alphabet_ids()
    test_a_named_provider_id_is_the_parsed_one()
    test_a_refusal_escapes_hidden_characters_as_rust_writes_them()
    test_a_named_provider_id_that_is_not_an_id_is_refused()
    test_request_ids_are_checked_and_the_error_keeps_no_input()
    test_lease_ids_order_and_print()
    test_a_lease_id_with_the_same_term_orders_by_sequence()
    test_a_lease_id_holds_the_largest_term_and_sequence()
    test_every_ascii_byte_is_judged_by_the_alphabet()
    test_a_non_ascii_character_is_refused()
    test_the_length_bound_is_63_for_every_kind()
    test_each_kind_of_id_names_itself_in_its_refusal()
    test_a_request_id_error_writes_its_fixed_message()
    test_ids_of_one_kind_compare_by_text()
    test_a_trusted_class_id_is_the_id_of_its_text()
    test_id_errors_compare_by_kind_and_text()
    test_every_ordering_operator_of_every_id_kind_follows_the_text()
    print("test_ids: PASS")
