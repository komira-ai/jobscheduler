# =============================================================================
# test_labels.mojo: `Labels`, a validated label set, its `ReservedKey`s and
# the `LabelError` of a label refused.
#
# The ported cases of `caller_labels_are_kept`,
# `reserved_prefix_is_refused_from_callers`,
# `malformed_keys_and_values_are_refused` and `scheduler_sets_reserved_keys`
# (crates/js-types/src/labels.rs), with the message of every `LabelError`,
# every byte of the ASCII range against the value alphabet, the order the
# checks run in and the bounds of a value's length.
#
# `Labels.iter()` of the Rust crate is `keys()` (in key order) with `get(key)`;
# `iter().count()` is `len(labels.keys())`.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_types import (
    LabelError,
    Labels,
    RESERVED_PREFIX,
    ReservedKey,
)
from js_types.text_map import TextMap


def _rep(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def _map1(k: String, v: String) -> TextMap:
    var m = TextMap()
    _ = m.insert(k, v)
    return m^


def _map2(k1: String, v1: String, k2: String, v2: String) -> TextMap:
    var m = TextMap()
    _ = m.insert(k1, v1)
    _ = m.insert(k2, v2)
    return m^


def _caller_error(supplied: TextMap) -> Optional[LabelError]:
    """The error `Labels.from_caller` refuses `supplied` with, or None."""
    try:
        _ = Labels.from_caller(supplied)
    except e:
        return Optional[LabelError](e.copy())
    return Optional[LabelError]()


def _value_error(value: String) -> Optional[LabelError]:
    """The error a caller's label `k` = `value` is refused with, or None."""
    return _caller_error(_map1("k", value))


def _reserved_error(key: ReservedKey, value: String) -> Optional[LabelError]:
    try:
        _ = Labels.default().with_reserved(key, value)
    except e:
        return Optional[LabelError](e.copy())
    return Optional[LabelError]()


def _all_keys() -> List[ReservedKey]:
    return [
        ReservedKey.Tenant,
        ReservedKey.Run,
        ReservedKey.ValidationRun,
        ReservedKey.Definition,
        ReservedKey.Instance,
    ]


def test_caller_labels_are_kept() raises:
    """Ordinary caller labels are kept and readable."""
    var labels = Labels.from_caller(_map2("team", "infra", "env", "test"))
    assert_equal(labels.get("team").value(), "infra")
    assert_false(Bool(labels.get("missing")))
    assert_equal(len(labels.keys()), 2)


def test_reserved_prefix_is_refused_from_callers() raises:
    """A caller key under the reserved prefix is refused, for every reserved
    key and for an unknown key under the prefix."""
    var keys = _all_keys()
    for i in range(len(keys)):
        var err = _caller_error(_map1(keys[i].key(), "x"))
        assert_true(Bool(err), keys[i].key())
        assert_true(err.value() == LabelError.Reserved(keys[i].key()))
    var other = _caller_error(_map1("jobscheduler.dev/other", "x"))
    assert_true(String(other.value()).find("jobscheduler.dev/other").or_else(-1) != -1)


def test_malformed_keys_and_values_are_refused() raises:
    """An empty key, an empty value, an over-long value and a value with an
    uppercase letter are refused, and a 63-character value is accepted."""
    var empty_key = _caller_error(_map1("", "x"))
    assert_true(empty_key.value() == LabelError.EmptyKey())
    var expected = LabelError.BadValue("k")
    assert_true(_value_error("").value() == expected)
    assert_true(_value_error(_rep("a", 64)).value() == expected)
    assert_true(_value_error("Up").value() == expected)
    assert_false(Bool(_value_error(_rep("a", 63))))


def test_scheduler_sets_reserved_keys() raises:
    """The scheduler can set a reserved key, and its value is checked like
    any other."""
    var labels = Labels.default().with_reserved(ReservedKey.ValidationRun, "run-1")
    assert_equal(labels.get("jobscheduler.dev/validation-run").value(), "run-1")
    var err = _reserved_error(ReservedKey.Run, "NO")
    assert_true(err.value() == LabelError.BadValue("jobscheduler.dev/run"))


def test_each_reserved_key_is_the_prefix_and_its_word() raises:
    """The full label key of each reserved key is the reserved prefix and its
    word, and the prefix is `jobscheduler.dev/`."""
    assert_equal(String(RESERVED_PREFIX), "jobscheduler.dev/")
    assert_equal(ReservedKey.Tenant.key(), "jobscheduler.dev/tenant")
    assert_equal(ReservedKey.Run.key(), "jobscheduler.dev/run")
    assert_equal(ReservedKey.ValidationRun.key(), "jobscheduler.dev/validation-run")
    assert_equal(ReservedKey.Definition.key(), "jobscheduler.dev/definition")
    assert_equal(ReservedKey.Instance.key(), "jobscheduler.dev/instance")
    var keys = _all_keys()
    for i in range(len(keys)):
        assert_true(keys[i].key().startswith(RESERVED_PREFIX), keys[i].key())


def test_reserved_keys_order_as_declared_and_are_told_apart() raises:
    """Reserved keys order as they are declared (Tenant first, Instance
    last), and each equals itself alone."""
    var keys = _all_keys()
    for i in range(len(keys)):
        for j in range(len(keys)):
            assert_equal(keys[i] == keys[j], i == j)
            assert_equal(keys[i] < keys[j], i < j)


def test_every_reserved_key_can_be_set_and_read() raises:
    """Each reserved key set by the scheduler is read back under its full
    key, alongside the caller's own labels."""
    var keys = _all_keys()
    for i in range(len(keys)):
        var labels = Labels.from_caller(_map1("team", "infra")).with_reserved(keys[i], "v1")
        assert_equal(labels.get(keys[i].key()).value(), "v1")
        assert_equal(labels.get("team").value(), "infra")
        assert_equal(len(labels.keys()), 2)


def test_a_reserved_key_set_again_replaces_its_value() raises:
    """Setting a reserved key twice leaves one label, with the second
    value."""
    var labels = Labels.default().with_reserved(ReservedKey.Tenant, "a").with_reserved(
        ReservedKey.Tenant, "b"
    )
    assert_equal(labels.get("jobscheduler.dev/tenant").value(), "b")
    assert_equal(len(labels.keys()), 1)


def test_labels_are_read_in_key_order() raises:
    """The keys come out in ascending order, however the labels were
    given, and the reserved ones stand among them by their text."""
    var labels = Labels.from_caller(_map2("zeta", "1", "alpha", "2")).with_reserved(
        ReservedKey.Run, "r"
    )
    var keys = labels.keys()
    assert_equal(len(keys), 3)
    assert_equal(keys[0], "alpha")
    assert_equal(keys[1], "jobscheduler.dev/run")
    assert_equal(keys[2], "zeta")


def test_a_default_label_set_is_empty() raises:
    """The default label set holds no label, equals another default one, and
    differs from a set with a label."""
    var labels = Labels.default()
    assert_equal(len(labels.keys()), 0)
    assert_false(Bool(labels.get("team")))
    assert_true(labels == Labels.default())
    assert_false(labels == Labels.from_caller(_map1("team", "infra")))
    assert_true(
        Labels.from_caller(_map1("team", "infra"))
        == Labels.from_caller(_map1("team", "infra"))
    )


def test_an_empty_caller_map_is_accepted() raises:
    """No labels at all is a valid label set."""
    var labels = Labels.from_caller(TextMap())
    assert_equal(len(labels.keys()), 0)


def test_every_ascii_byte_is_judged_by_the_value_alphabet() raises:
    """Of the 128 ASCII bytes, exactly `a-z`, `0-9`, `.`, `_` and `-` make a
    value of one byte; any other is refused as a bad value of its key, by
    `from_caller` and by `with_reserved`."""
    for c in range(128):
        var value = String(chr(c))
        var ok = (
            (c >= ord("a") and c <= ord("z"))
            or (c >= ord("0") and c <= ord("9"))
            or c == ord(".")
            or c == ord("_")
            or c == ord("-")
        )
        assert_equal(not Bool(_value_error(value)), ok, String(c))
        assert_equal(not Bool(_reserved_error(ReservedKey.Instance, value)), ok, String(c))


def test_a_non_ascii_value_is_refused() raises:
    """A value with a non-ASCII character is refused, even a short one."""
    var e_acute = String(chr(0xE9))
    assert_true(_value_error(e_acute).value() == LabelError.BadValue("k"))
    assert_true(_value_error("caf" + e_acute).value() == LabelError.BadValue("k"))


def test_the_value_length_is_counted_in_bytes() raises:
    """A value of 63 bytes is kept, one of 64 refused; the reserved setter has
    the same bound."""
    assert_false(Bool(_reserved_error(ReservedKey.Tenant, _rep("a", 63))))
    assert_true(
        _reserved_error(ReservedKey.Tenant, _rep("a", 64)).value()
        == LabelError.BadValue("jobscheduler.dev/tenant")
    )
    assert_true(
        _reserved_error(ReservedKey.Tenant, "").value()
        == LabelError.BadValue("jobscheduler.dev/tenant")
    )


def test_the_reserved_prefix_is_matched_as_a_prefix() raises:
    """The prefix itself and a key that starts with it are refused; a key
    that only contains it, or lacks its slash, is kept."""
    assert_true(
        _caller_error(_map1("jobscheduler.dev/", "x")).value()
        == LabelError.Reserved("jobscheduler.dev/")
    )
    assert_false(Bool(_caller_error(_map1("jobscheduler.dev", "x"))))
    assert_false(Bool(_caller_error(_map1("x/jobscheduler.dev/y", "x"))))
    assert_false(Bool(_caller_error(_map1("Jobscheduler.dev/y", "x"))))


def test_the_checks_run_in_key_order_and_empty_key_before_reserved_before_value() raises:
    """The first key in order is the one refused: an empty key (which sorts
    first) is refused before any bad value; a reserved key before the value
    of the same key; and of two bad values the smaller key is named."""
    var empty_first = _caller_error(_map2("", "BAD", "a", "BAD"))
    assert_true(empty_first.value() == LabelError.EmptyKey())
    var reserved_first = _caller_error(_map1("jobscheduler.dev/x", "BAD"))
    assert_true(reserved_first.value() == LabelError.Reserved("jobscheduler.dev/x"))
    var smaller = _caller_error(_map2("b", "BAD", "a", "BAD"))
    assert_true(smaller.value() == LabelError.BadValue("a"))
    var good_then_bad = _caller_error(_map2("a", "ok", "b", "BAD"))
    assert_true(good_then_bad.value() == LabelError.BadValue("b"))


def test_each_label_error_writes_its_message() raises:
    """Each refusal writes its exact message: the reserved key quoted, the
    empty-key rule, and the key whose value was refused, quoted."""
    assert_equal(
        String(LabelError.Reserved("jobscheduler.dev/run")),
        'label key "jobscheduler.dev/run" is under the reserved prefix jobscheduler.dev/',
    )
    assert_equal(String(LabelError.EmptyKey()), "label keys must not be empty")
    assert_equal(
        String(LabelError.BadValue("k")),
        'label "k" has a value that is not 1 to 63 characters of [a-z0-9._-]',
    )
    assert_equal(
        String(LabelError.Reserved('a"b')),
        'label key "a\\"b" is under the reserved prefix jobscheduler.dev/',
    )


def test_label_errors_are_told_apart() raises:
    """Each variant answers to its own test alone, and errors with different
    payloads are not equal."""
    var reserved = LabelError.Reserved("x")
    var empty = LabelError.EmptyKey()
    var bad = LabelError.BadValue("x")
    assert_true(reserved.is_reserved())
    assert_false(reserved.is_empty_key())
    assert_false(reserved.is_bad_value())
    assert_true(empty.is_empty_key())
    assert_false(empty.is_reserved())
    assert_false(empty.is_bad_value())
    assert_true(bad.is_bad_value())
    assert_false(bad.is_reserved())
    assert_false(bad.is_empty_key())
    assert_false(reserved == bad)
    assert_false(reserved == LabelError.Reserved("y"))
    assert_false(bad == LabelError.BadValue("y"))
    assert_true(empty == LabelError.EmptyKey())
    assert_true(reserved == LabelError.Reserved("x"))


def test_reserved_keys_write_their_variant_names() raises:
    """Each reserved key writes its variant name, and `<=`, `>`, `>=` and `!=`
    follow the declared order."""
    assert_equal(String(ReservedKey.Tenant), "Tenant")
    assert_equal(String(ReservedKey.Run), "Run")
    assert_equal(String(ReservedKey.ValidationRun), "ValidationRun")
    assert_equal(String(ReservedKey.Definition), "Definition")
    assert_equal(String(ReservedKey.Instance), "Instance")
    assert_true(ReservedKey.Tenant <= ReservedKey.Tenant)
    assert_true(ReservedKey.Run > ReservedKey.Tenant)
    assert_true(ReservedKey.Run >= ReservedKey.Run)
    assert_true(ReservedKey.Run != ReservedKey.Tenant)


def test_unequal_label_sets_and_errors_differ() raises:
    """`!=` of label sets and of errors is the negation of `==`."""
    var a = Labels.from_caller(_map1("team", "infra"))
    assert_true(a != Labels.default())
    assert_false(a != Labels.from_caller(_map1("team", "infra")))
    assert_true(LabelError.EmptyKey() != LabelError.BadValue("k"))
    assert_false(LabelError.EmptyKey() != LabelError.EmptyKey())


def main() raises:
    test_caller_labels_are_kept()
    test_reserved_prefix_is_refused_from_callers()
    test_malformed_keys_and_values_are_refused()
    test_scheduler_sets_reserved_keys()
    test_each_reserved_key_is_the_prefix_and_its_word()
    test_reserved_keys_order_as_declared_and_are_told_apart()
    test_every_reserved_key_can_be_set_and_read()
    test_a_reserved_key_set_again_replaces_its_value()
    test_labels_are_read_in_key_order()
    test_a_default_label_set_is_empty()
    test_an_empty_caller_map_is_accepted()
    test_every_ascii_byte_is_judged_by_the_value_alphabet()
    test_a_non_ascii_value_is_refused()
    test_the_value_length_is_counted_in_bytes()
    test_the_reserved_prefix_is_matched_as_a_prefix()
    test_the_checks_run_in_key_order_and_empty_key_before_reserved_before_value()
    test_each_label_error_writes_its_message()
    test_label_errors_are_told_apart()
    test_reserved_keys_write_their_variant_names()
    test_unequal_label_sets_and_errors_differ()
    print("test_labels: PASS")
