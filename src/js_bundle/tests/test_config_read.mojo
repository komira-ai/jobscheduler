# =============================================================================
# test_config_read.mojo: what is refused while the config document is read.
#
# Ports crates/js-bundle/tests/validate.rs:
#   placeholder_violations_are_refused_at_read,
#   schema_violations_are_refused_at_read, repeated_key_is_refused,
#   over_long_config_is_refused_and_the_limit_reads,
#   repeated_entrypoint_name_is_refused,
#   json_errors_escape_control_characters_and_stay_bounded and
#   entrypoints_must_be_a_map.
#
# What differs from Rust: the reader walks komira's JSON by hand, so the words
# of a parse refusal are this package's own; the tests hold the words the Rust
# tests hold (`unknown field`, `unknown variant`, `invalid tree name`,
# `invalid diff id`, `invalid version`, `invalid value`, `duplicate field`,
# `duplicate entrypoint`, `a map of entrypoints`, `EOF`, `expected`) and the
# escaping and bound of the message by exact comparison.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_bundle import BundleConfig, ConfigError, MAX_CONFIG_BYTES, MAX_JSON_ERROR_BYTES
from js_bundle._testing import b, parse_text, rep, replace_first, two_tree_text


def _json_message(text: String) raises -> String:
    """The message of the `Json` refusal of `text`; raises `Error` for any
    other outcome."""
    try:
        _ = parse_text(text)
    except e:
        if e.kind != ConfigError.JSON:
            raise Error("not a Json refusal: " + String(e))
        return e.message
    raise Error("accepted")


def _json_message_of_bytes(bytes: List[UInt8]) raises -> String:
    try:
        _ = BundleConfig.parse(Span(bytes))
    except e:
        if e.kind != ConfigError.JSON:
            raise Error("not a Json refusal: " + String(e))
        return e.message
    raise Error("accepted")


def _edit_message(old: String, new: String) raises -> String:
    return _json_message(replace_first(two_tree_text(), old, new))


def test_placeholder_violations_are_refused_at_read() raises:
    var values = '"values":["${tree:zig}/lib"]'
    var reasons = List[Tuple[String, String]]()
    reasons.append(("${HOME}/x", "unknown placeholder ${HOME}"))
    reasons.append(("${tree:a/../b}", "placeholder names no valid tree"))
    reasons.append(("${tree:zig}/../x", "'..'"))
    reasons.append(("${tree:zig}//x", "empty component"))
    reasons.append(("${tree:zig}x", "attached"))
    reasons.append(("${tree:zig", "not closed"))
    reasons.append(("a\\nb", "newline"))
    reasons.append(("a\\u0000b", "NUL"))
    for row in reasons:
        var message = _edit_message(values, '"values":["' + row[0] + '"]')
        assert_true(row[1] in message, row[0] + ": " + message)


def test_schema_violations_are_refused_at_read() raises:
    var rows = List[Tuple[String, String, String, String]]()
    rows.append(("unknown top field", '{"schema":1,', '{"extra":1,"schema":1,', "unknown field"))
    rows.append(("unknown nested field", '"tree":"job",', '"extra":1,"tree":"job",', "unknown field"))
    rows.append(("unknown read", '"reads":["system-certs"', '"reads":["everything"', "unknown variant"))
    rows.append(("unknown network level", '"network_max":"on"', '"network_max":"all"', "unknown variant"))
    rows.append(("unknown component", '"components":["clang"', '"components":["ld"', "unknown variant"))
    rows.append(("unknown op", '"op":"prepend"', '"op":"remove"', "unknown variant"))
    rows.append(("bad tree name", '"tree":"job"', '"tree":"Job"', "invalid tree name"))
    rows.append(("long tree name", '"tree":"job"', '"tree":"' + rep("a", 33) + '"', "invalid tree name"))
    rows.append(("bad diff id", '"diff_id":"sha256:' + rep("a", 64) + '"', '"diff_id":"sha256:ABC"', "invalid diff id"))
    rows.append(("bad os version", '"os.version":"14.0"', '"os.version":"14"', "invalid version"))
    rows.append(("bad xcode version", '"min":"27.1"', '"min":"27.01"', "invalid version"))
    rows.append(("negative bytes", '"entries":412', '"entries":-1', "invalid value"))
    for row in rows:
        var message = _edit_message(row[1], row[2])
        assert_true(row[3] in message, row[0] + ": " + message)
    assert_true("EOF" in _json_message("{"))
    var bad_utf8 = List[UInt8]()
    bad_utf8.append(0xFF)
    bad_utf8.append(0xFE)
    assert_true("expected" in _json_message_of_bytes(bad_utf8))


def test_a_key_repeated_in_a_struct_is_refused() raises:
    var text = replace_first(two_tree_text(), '"os":"darwin"', '"os":"darwin","os":"darwin"')
    assert_true("duplicate field" in _json_message(text))


def test_over_long_config_is_refused_and_the_limit_reads() raises:
    var bytes = b(two_tree_text())
    while len(bytes) < MAX_CONFIG_BYTES:
        bytes.append(UInt8(0x20))
    _ = BundleConfig.parse(Span(bytes))
    bytes.append(UInt8(0x20))
    var refused = False
    try:
        _ = BundleConfig.parse(Span(bytes))
    except e:
        refused = e == ConfigError.too_large(MAX_CONFIG_BYTES + 1, MAX_CONFIG_BYTES)
    assert_true(refused)


def test_a_repeated_entrypoint_name_is_refused() raises:
    var text = replace_first(
        two_tree_text(),
        '"zig":{"path":"${tree:zig}/zig"}',
        '"zig":{"path":"${tree:zig}/zig"},"zig":{"path":"${tree:job}/bin/other"}',
    )
    var message = _json_message(text)
    assert_true("duplicate entrypoint" in message, message)
    assert_true("zig" in message, message)


def test_json_errors_escape_control_characters_and_stay_bounded() raises:
    # a key with a newline, an escape and a right-to-left override
    var key = "x\\ny\\u001b[31m\\u202ez"
    var message = _json_message(replace_first(two_tree_text(), '{"schema":1,', '{"' + key + '":1,"schema":1,'))
    assert_true("unknown field" in message, message)
    var shown = List[UInt8](message.as_bytes())
    for byte in shown:
        assert_true(byte >= UInt8(0x20) and byte != UInt8(0x7F), "a control byte in " + message)
    assert_false("\u202e" in message, message)
    assert_true("x\\ny\\u{1b}" in message, message)

    for unit in ["k", "\u00e9", String(chr(0x1F600))]:
        var big = rep(unit, 900_000 // unit.byte_length())
        var doc = replace_first(two_tree_text(), '{"schema":1,', '{"' + big + '":1,"schema":1,')
        var long_message = _json_message(doc)
        assert_true(long_message.byte_length() <= MAX_JSON_ERROR_BYTES, String(long_message.byte_length()))
        assert_true(long_message.startswith("unknown field"), unit)
        assert_true(long_message.endswith("..."), unit)

    var short = _json_message("{")
    assert_true(short.byte_length() < MAX_JSON_ERROR_BYTES)
    assert_false(short.endswith("..."))


def test_entrypoints_must_be_a_map() raises:
    var members = '"kbf-job":{"path":"${tree:job}/bin/kbf-job"},"zig":{"path":"${tree:zig}/zig"}'
    var text = replace_first(two_tree_text(), '"entrypoints":{' + members + "}", '"entrypoints":[]')
    var message = _json_message(text)
    assert_true("a map of entrypoints" in message, message)


def test_a_document_that_is_not_an_object_or_lacks_a_field_is_refused() raises:
    assert_true("expected" in _json_message("[]") or "invalid type" in _json_message("[]"))
    var missing = _json_message(replace_first(two_tree_text(), '"schema":1,', ""))
    assert_true("missing field" in missing, missing)
    assert_true("schema" in missing, missing)


def main() raises:
    test_placeholder_violations_are_refused_at_read()
    test_schema_violations_are_refused_at_read()
    test_a_key_repeated_in_a_struct_is_refused()
    test_over_long_config_is_refused_and_the_limit_reads()
    test_a_repeated_entrypoint_name_is_refused()
    test_json_errors_escape_control_characters_and_stay_bounded()
    test_entrypoints_must_be_a_map()
    test_a_document_that_is_not_an_object_or_lacks_a_field_is_refused()
    print("test_config_read: PASS")
