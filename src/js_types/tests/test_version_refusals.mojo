# =============================================================================
# test_version_refusals.mojo: the `--version --json` reports `Version.parse`
# refuses, each by its code word and its exact message, and the words of
# every `VersionFault`.
#
# The ported cases of `the_version_object_is_read_by_its_fields` (its bad
# documents), `a_tolerant_version_object_still_refuses_a_repeated_or_missing_
# field`, `a_version_object_is_read_up_to_four_kib` and
# `each_fault_has_its_own_word` (crates/js-types/src/sched/version.rs), with
# each kind of number serde does not read as a u64.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_types import (
    VERSION_CAP,
    VERSION_FAILED,
    VERSION_MAX_DEPTH,
    VERSION_OVERSIZE,
    VERSION_UNREADABLE,
    Version,
    VersionFault,
)

comptime SHAPE = '{"admin_protocol":1,"commit":"0123456789ab","meta_log":4,"min_protocol":3,"profile":"release","protocol":4,"state_schema":7,"version":"0.1.0"}'
comptime UNREADABLE = "it printed no JSON object of the fields a build reports: "


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(Span(text.as_bytes()))
    return out^


def _fault(text: String) -> VersionFault:
    """The fault `text` is refused with; the code `accepted` when it is read."""
    try:
        _ = Version.parse(_bytes(text))
    except e:
        return e.copy()
    return VersionFault("accepted", String(""))


def _unreadable(text: String, detail: String) raises:
    """`text` is refused as unreadable, with `detail` after the fixed start."""
    var fault = _fault(text)
    assert_equal(fault.code, String(VERSION_UNREADABLE), text)
    assert_equal(fault.message, String(UNREADABLE) + detail, text)


def _spaces(n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += " "
    return out^


def test_the_base_object_reads() raises:
    """The base of every case below reads, so each refusal is the change's."""
    assert_equal(_fault(SHAPE).code, "accepted")


def test_a_known_field_named_twice_is_refused() raises:
    _unreadable(
        String(SHAPE).replace("}", ',"protocol":4}'),
        "duplicate field `protocol`",
    )
    # Also with a field it does not know between the two, and the second one
    # spelled with an escape: names are compared after unescaping.
    _unreadable(
        String(SHAPE).replace("}", ',"future":1,"\\u0063ommit":"0123456789ab"}'),
        "duplicate field `commit`",
    )
    # An optional field named twice is refused as well.
    _unreadable(
        String(SHAPE).replace("}", ',"seq":1,"seq":1}'),
        "duplicate field `seq`",
    )


def test_each_required_field_missing_is_refused_by_name() raises:
    var members = List[String]()
    members.append('"commit":"0123456789ab"')
    members.append('"min_protocol":3')
    members.append('"profile":"release"')
    members.append('"protocol":4')
    members.append('"state_schema":7')
    members.append('"version":"0.1.0"')
    var names = List[String]()
    names.append("commit")
    names.append("min_protocol")
    names.append("profile")
    names.append("protocol")
    names.append("state_schema")
    names.append("version")
    for left_out in range(len(members)):
        var text = String('{"future":true')
        for i in range(len(members)):
            if i != left_out:
                text += "," + members[i]
        _unreadable(text + "}", String("missing field `") + names[left_out] + "`")


def test_a_renamed_field_is_missing_not_defaulted() raises:
    _unreadable(
        String(SHAPE).replace('"state_schema"', '"schema"'),
        "missing field `state_schema`",
    )


def test_a_text_field_of_another_type_is_refused() raises:
    _unreadable(
        String(SHAPE).replace('"commit":"0123456789ab"', '"commit":12'),
        "field `commit` is not a string",
    )
    # A required field is not optional: `null` is of another type.
    _unreadable(
        String(SHAPE).replace('"profile":"release"', '"profile":null'),
        "field `profile` is not a string",
    )
    _unreadable(
        String(SHAPE).replace('"version":"0.1.0"', '"version":["0.1.0"]'),
        "field `version` is not a string",
    )
    _unreadable(
        String(SHAPE).replace("}", ',"commit_full":12}'),
        "field `commit_full` is not a string",
    )
    _unreadable(
        String(SHAPE).replace("}", ',"platform":{}}'),
        "field `platform` is not a string",
    )


def test_a_number_field_that_is_not_a_u64_is_refused() raises:
    # Each of these is not an integer from 0 to UInt64.MAX to serde: a string,
    # a fraction, an exponent, a negative number, a number past UInt64.MAX,
    # `null` in a required field, and a boolean.
    var cases = List[String]()
    cases.append('"protocol":"4"')
    cases.append('"protocol":4.0')
    cases.append('"protocol":4e0')
    cases.append('"protocol":-4')
    cases.append('"protocol":-0')
    cases.append('"protocol":18446744073709551616')
    cases.append('"protocol":null')
    cases.append('"protocol":true')
    for i in range(len(cases)):
        _unreadable(
            String(SHAPE).replace('"protocol":4', cases[i]),
            "field `protocol` is not an unsigned 64-bit integer",
        )
    _unreadable(
        String(SHAPE).replace("}", ',"seq":"812"}'),
        "field `seq` is not an unsigned 64-bit integer",
    )
    _unreadable(
        String(SHAPE).replace("}", ',"relay":"1"}'),
        "field `relay` is not an unsigned 64-bit integer",
    )
    _unreadable(
        String(SHAPE).replace('"meta_log":4', '"meta_log":4.5'),
        "field `meta_log` is not an unsigned 64-bit integer",
    )


def test_text_that_is_not_one_json_object_is_refused() raises:
    _unreadable("", "JsonError: unexpected end of input at line 1, byte column 1")
    var cases = List[String]()
    cases.append("kbf 0.1.0")
    # Anything after the object.
    cases.append(String(SHAPE) + "{}")
    cases.append(String(SHAPE) + "\n" + SHAPE)
    for i in range(len(cases)):
        var fault = _fault(cases[i])
        assert_equal(fault.code, String(VERSION_UNREADABLE), cases[i])
        assert_true(fault.message.find(String(UNREADABLE) + "JsonError: ").or_else(-1) == 0, fault.message)


def test_a_value_that_is_not_an_object_is_refused() raises:
    var cases = List[String]()
    cases.append("[]")
    cases.append('"0123456789ab"')
    cases.append("null")
    cases.append("4")
    # serde would read the members as a positional array too; no build prints
    # that form, and this reader refuses it.
    cases.append('[1,"0123456789ab",null,4,3,4,"release",null,null,7,"0.1.0",null]')
    for i in range(len(cases)):
        _unreadable(cases[i], "not a JSON object")


def _nested(arrays: Int) -> String:
    """SHAPE with a member it does not know holding `arrays` nested arrays, so
    the report is `arrays + 1` containers deep."""
    var opened = String("")
    var closed = String("")
    for _ in range(arrays):
        opened += "["
        closed += "]"
    return String(SHAPE).replace("}", String(',"future":') + opened + closed + "}")


def test_nesting_is_read_up_to_serdes_recursion_limit() raises:
    assert_equal(VERSION_MAX_DEPTH, 127)
    # 127 containers, the object included, is what serde_json reads; 128 it
    # refuses as past its recursion limit.
    assert_equal(_fault(_nested(126)).code, "accepted")
    var deep = _fault(_nested(127))
    assert_equal(deep.code, String(VERSION_UNREADABLE))
    assert_true(deep.message.find(String(UNREADABLE) + "JsonError: ").or_else(-1) == 0, deep.message)


def test_a_malformed_string_in_a_field_it_does_not_know_is_refused() raises:
    # serde skips the string of a member it does not know unchecked; this
    # reader checks every string (the module header lists it).
    var fault = _fault(String(SHAPE).replace("}", ',"future":"\\ud800"}'))
    assert_equal(fault.code, String(VERSION_UNREADABLE))
    assert_true(fault.message.find(String(UNREADABLE) + "JsonError: ").or_else(-1) == 0, fault.message)


def test_a_report_is_read_up_to_four_kib() raises:
    var text = String(SHAPE)
    var fits = text + _spaces(VERSION_CAP - text.byte_length())
    assert_equal(fits.byte_length(), VERSION_CAP)
    assert_equal(_fault(fits).code, "accepted")
    var over = _fault(fits + " ")
    assert_equal(over.code, String(VERSION_OVERSIZE))
    assert_equal(over.message, "it printed more than 4096 bytes")
    # The size is checked first: what an over-long report holds is not read.
    assert_equal(_fault(_spaces(VERSION_CAP + 1)).code, String(VERSION_OVERSIZE))
    assert_equal(_fault(_spaces(VERSION_CAP)).code, String(VERSION_UNREADABLE))


def test_each_fault_has_its_own_word() raises:
    var failed = VersionFault.failed(Optional[Int32](Int32(1)))
    assert_equal(failed.code, String(VERSION_FAILED))
    assert_equal(failed.message, "it did not exit 0 (status Some(1))")
    var killed = VersionFault.failed(Optional[Int32]())
    assert_equal(killed.code, "version-failed")
    assert_equal(killed.message, "it did not exit 0 (status None)")
    # A fault writes its message, as the Rust fault displays it.
    assert_equal(String(killed), "it did not exit 0 (status None)")
    assert_equal(VersionFault.unreadable("x").code, "version-unreadable")
    assert_equal(VersionFault.wrong_commit("a", "b").code, "version-commit")
    assert_equal(VersionFault.wrong_profile("debug").code, "version-profile")
    assert_equal(VersionFault.oversize(1).code, "version-oversize")


def main() raises:
    test_the_base_object_reads()
    test_a_known_field_named_twice_is_refused()
    test_each_required_field_missing_is_refused_by_name()
    test_a_renamed_field_is_missing_not_defaulted()
    test_a_text_field_of_another_type_is_refused()
    test_a_number_field_that_is_not_a_u64_is_refused()
    test_text_that_is_not_one_json_object_is_refused()
    test_a_value_that_is_not_an_object_is_refused()
    test_nesting_is_read_up_to_serdes_recursion_limit()
    test_a_malformed_string_in_a_field_it_does_not_know_is_refused()
    test_a_report_is_read_up_to_four_kib()
    test_each_fault_has_its_own_word()
    print("test_version_refusals: PASS")
