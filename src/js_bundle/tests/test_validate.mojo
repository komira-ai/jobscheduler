# =============================================================================
# test_validate.mojo: the hostile-input table for `BundleConfig.validate` and
# `parse`: each row edits the golden document and names the field and the
# defect that must be reported.
#
# Ports crates/js-bundle/tests/validate.rs:
#   hostile_table_is_refused_with_field_and_defect, counts_are_bounded,
#   long_entrypoint_name_is_refused, counts_at_the_limit_are_accepted,
#   validate_checks_a_config_built_in_memory, errors_name_the_field and
#   layer_sizes_and_entry_counts_are_capped.
# The tests that read the document's text (placeholders, schema, repeated keys,
# size, JSON errors) are in test_config_read.mojo.
#
# What differs from Rust: a row edits the text of the golden document (the
# Rust test edits a `serde_json::Value`), and a defect compares by value with
# `Defect.<kind>(...)`.
# =============================================================================

from std.testing import assert_equal, assert_true

from js_bundle import (
    BundleConfig,
    ConfigError,
    Defect,
    EnvNameError,
    MAX_ENTRIES,
    MAX_ENV_RULES,
    MAX_LAYERS,
    MAX_TOTAL_BYTES,
    MAX_VALUES_PER_RULE,
)
from js_bundle._testing import (
    golden,
    hex_id,
    layers_text,
    minimal,
    parse_text,
    rep,
    replace_between,
    replace_first,
    rule_text,
    two_tree_text,
    values_text,
    with_layers,
)

comptime NAME_RULE = "lowercase letters, digits and . _ -"
comptime VERSION_RULE = "letters, digits and . _ - +"
comptime URL_RULE = "an https URL without spaces or control characters"
comptime ENTRY_NAME_RULE = "a name of letters, digits and . _ - +"
comptime ENTRY_PATH_RULE = "${tree:NAME}/path below a tree"

comptime ENTRYPOINT_MEMBERS = '"kbf-job":{"path":"${tree:job}/bin/kbf-job"},"zig":{"path":"${tree:zig}/zig"}'
comptime ZIG_ENTRY = '"zig":{"path":"${tree:zig}/zig"}'
comptime JOB_VALUES = '"values":["${tree:job}/bin","${tree:zig}"]'
comptime ZIG_VALUES = '"values":["${tree:zig}/lib"]'


def invalid_text(text: String) raises -> ConfigError:
    """The refusal of `parse` for `text`; raises `Error` when it is accepted."""
    try:
        _ = parse_text(text)
    except e:
        return e.copy()
    raise Error("accepted")


def invalid(old: String, new: String) raises -> ConfigError:
    """The refusal of the golden document with `old` replaced by `new`."""
    return invalid_text(replace_first(two_tree_text(), old, new))


struct Row(Copyable, Movable):
    var label: String
    var old: String
    var new: String
    var field: String
    var defect: Defect

    def __init__(out self, label: String, old: String, new: String, field: String, var defect: Defect):
        self.label = label
        self.old = old
        self.new = new
        self.field = field
        self.defect = defect^


def _layers_member() raises -> String:
    """The golden document's `layers` array, as written."""
    var text = two_tree_text()
    var start = text.find('"layers":').or_else(-1) + 9
    var rest = String(text[byte=start:])
    return String(rest[byte=0 : rest.find(',"env"').or_else(-1)])


def _table() raises -> List[Row]:
    var rows = List[Row]()
    var name_bad = Defect.malformed(NAME_RULE)
    var version_bad = Defect.malformed(VERSION_RULE)
    var url_bad = Defect.malformed(URL_RULE)
    var entry_name_bad = Defect.malformed(ENTRY_NAME_RULE)
    var entry_path_bad = Defect.malformed(ENTRY_PATH_RULE)
    var forbidden = Defect.env_name(EnvNameError.forbidden())
    var env_malformed = Defect.env_name(EnvNameError.malformed())
    var layers_old = _layers_member()
    var url_from = '"source_url":"https://example.invalid/job-source"'
    rows.append(Row("schema 2", '"schema":1', '"schema":2', "schema", Defect.unsupported("1")))
    rows.append(Row("os linux", '"os":"darwin"', '"os":"linux"', "os", Defect.unsupported("darwin")))
    rows.append(Row("arch x86", '"architecture":"arm64"', '"architecture":"x86_64"', "architecture", Defect.unsupported("arm64")))
    rows.append(Row("empty name", '"name":"toolchain"', '"name":""', "name", Defect.empty()))
    rows.append(Row("long name", '"name":"toolchain"', '"name":"' + rep("a", 65) + '"', "name", Defect.too_long(64)))
    rows.append(Row("upper name", '"name":"toolchain"', '"name":"Tool"', "name", name_bad.copy()))
    rows.append(Row("slash name", '"name":"toolchain"', '"name":"a/b"', "name", name_bad.copy()))
    rows.append(Row("dash first name", '"name":"toolchain"', '"name":"-a"', "name", name_bad.copy()))
    rows.append(Row("space version", '"version":"2026.11.0"', '"version":"1 2"', "version", version_bad.copy()))
    rows.append(Row("plus first version", '"version":"2026.11.0"', '"version":"+1"', "version", version_bad.copy()))
    rows.append(Row("no layers", layers_old, "[]", "layers", Defect.empty()))
    rows.append(Row("33 layers", layers_old, layers_text(MAX_LAYERS + 1), "layers", Defect.too_many(32)))
    rows.append(Row("duplicate tree", '"tree":"zig"', '"tree":"job"', "layers[1].tree", Defect.duplicate()))
    rows.append(Row("duplicate diff id", '"diff_id":"' + hex_id("b") + '"', '"diff_id":"' + hex_id("a") + '"', "layers[1].diff_id", Defect.duplicate()))
    rows.append(Row("zero bytes", '"uncompressed_bytes":88214331', '"uncompressed_bytes":0', "layers[0].uncompressed_bytes", Defect.zero()))
    rows.append(Row("zero entries", '"entries":412', '"entries":0', "layers[0].entries", Defect.zero()))
    rows.append(Row("empty licence", '"license":"Apache-2.0"', '"license":""', "layers[0].license", Defect.empty()))
    rows.append(Row("long licence", '"license":"Apache-2.0"', '"license":"' + rep("a", 257) + '"', "layers[0].license", Defect.too_long(256)))
    rows.append(Row("licence shell", '"license":"Apache-2.0"', '"license":"MIT; rm"', "layers[0].license", Defect.malformed("an SPDX expression")))
    rows.append(Row("empty url", url_from, '"source_url":""', "layers[0].source_url", Defect.empty()))
    rows.append(Row("long url", url_from, '"source_url":"https://' + rep("a", 2048) + '"', "layers[0].source_url", Defect.too_long(2048)))
    rows.append(Row("http url", url_from, '"source_url":"http://example.invalid/s"', "layers[0].source_url", url_bad.copy()))
    rows.append(Row("url with space", url_from, '"source_url":"https://example.invalid/a b"', "layers[0].source_url", url_bad.copy()))
    rows.append(Row("url with newline", url_from, '"source_url":"https://example.invalid/a\\nb"', "layers[0].source_url", url_bad.copy()))
    rows.append(Row("env dyld", '"name":"PATH"', '"name":"DYLD_INSERT_LIBRARIES"', "env[0].name", forbidden.copy()))
    rows.append(Row("env ld", '"name":"PATH"', '"name":"LD_LIBRARY_PATH"', "env[0].name", forbidden.copy()))
    rows.append(Row("env sandbox", '"name":"PATH"', '"name":"SANDBOX_X"', "env[0].name", forbidden.copy()))
    rows.append(Row("env reserved prefix", '"name":"PATH"', '"name":"JS_TOKEN"', "env[0].name", forbidden.copy()))
    rows.append(Row("env home", '"name":"PATH"', '"name":"HOME"', "env[0].name", forbidden.copy()))
    rows.append(Row("env developer dir", '"name":"PATH"', '"name":"DEVELOPER_DIR"', "env[0].name", forbidden.copy()))
    rows.append(Row("env empty name", '"name":"PATH"', '"name":""', "env[0].name", env_malformed.copy()))
    rows.append(Row("env digit first", '"name":"PATH"', '"name":"1X"', "env[0].name", env_malformed.copy()))
    rows.append(Row("env dash", '"name":"PATH"', '"name":"A-B"', "env[0].name", env_malformed.copy()))
    rows.append(Row("env duplicate name", '"name":"ZIG_LIB_DIR"', '"name":"PATH"', "env[1].name", Defect.duplicate()))
    rows.append(Row("set with no value", ZIG_VALUES, '"values":[]', "env[1].values", Defect.arity()))
    rows.append(Row("set with two values", ZIG_VALUES, '"values":["/a","/b"]', "env[1].values", Defect.arity()))
    rows.append(Row("prepend with no value", JOB_VALUES, '"values":[]', "env[0].values", Defect.arity()))
    rows.append(Row("prepend with 65 values", JOB_VALUES, '"values":[' + values_text(MAX_VALUES_PER_RULE + 1) + "]", "env[0].values", Defect.arity()))
    rows.append(Row("undeclared tree", ZIG_VALUES, '"values":["${tree:nope}/lib"]', "env[1].values[0]", Defect.undeclared("nope")))
    rows.append(Row("colon in a joined value", '"${tree:job}/bin","${tree:zig}"', '"${tree:job}/bin","${tree:zig}/a:b"', "env[0].values[1]", Defect.malformed("free of ':' (the values are joined with it)")))
    rows.append(Row("entry name empty", ENTRYPOINT_MEMBERS, '"":{"path":"${tree:zig}/zig"}', "entrypoints.", Defect.empty()))
    rows.append(Row("entry name slash", ENTRYPOINT_MEMBERS, '"a/b":{"path":"${tree:zig}/zig"}', "entrypoints.a/b", entry_name_bad.copy()))
    rows.append(Row("entry name dot first", ENTRYPOINT_MEMBERS, '".x":{"path":"${tree:zig}/zig"}', "entrypoints..x", entry_name_bad.copy()))
    rows.append(Row("entry absolute path", ZIG_ENTRY, '"zig":{"path":"/usr/bin/zig"}', "entrypoints.zig.path", entry_path_bad.copy()))
    rows.append(Row("entry the tree itself", ZIG_ENTRY, '"zig":{"path":"${tree:zig}"}', "entrypoints.zig.path", entry_path_bad.copy()))
    rows.append(Row("entry developer dir", ZIG_ENTRY, '"zig":{"path":"${developer_dir}/x"}', "entrypoints.zig.path", entry_path_bad.copy()))
    rows.append(Row("entry undeclared tree", ZIG_ENTRY, '"zig":{"path":"${tree:nope}/x"}', "entrypoints.zig.path", Defect.undeclared("nope")))
    rows.append(Row("writable undeclared", '"writable_trees":[]', '"writable_trees":["nope"]', "writable_trees[0]", Defect.undeclared("nope")))
    rows.append(Row("writable twice", '"writable_trees":[]', '"writable_trees":["zig","zig"]', "writable_trees", Defect.duplicate()))
    rows.append(Row("reads twice", '"reads":["system-certs","timezone"]', '"reads":["timezone","timezone"]', "seatbelt.reads", Defect.duplicate()))
    rows.append(Row("components twice", '"components":["clang","swift"]', '"components":["clang","clang"]', "xcode.components", Defect.duplicate()))
    rows.append(Row("empty tool", '"tool":"js-bundle 0.1.0"', '"tool":""', "built.tool", Defect.empty()))
    rows.append(Row("long tool", '"tool":"js-bundle 0.1.0"', '"tool":"' + rep("a", 129) + '"', "built.tool", Defect.too_long(128)))
    rows.append(Row("non-ascii tool", '"tool":"js-bundle 0.1.0"', '"tool":"t\u00e9"', "built.tool", Defect.malformed("printable ASCII")))
    return rows^


def test_hostile_table_is_refused_with_field_and_defect() raises:
    var rows = _table()
    assert_true(len(rows) == 54)
    for i in range(len(rows)):
        var got = invalid(rows[i].old, rows[i].new)
        assert_true(got == ConfigError.invalid(rows[i].field, rows[i].defect), rows[i].label + ": " + String(got))


def test_an_empty_or_a_too_long_layer_list_is_refused() raises:
    var none = invalid_text(replace_between(two_tree_text(), '"layers":', ',"env"', "[]"))
    assert_true(none == ConfigError.invalid("layers", Defect.empty()), String(none))
    var many = invalid_text(with_layers(MAX_LAYERS + 1))
    assert_true(many == ConfigError.invalid("layers", Defect.too_many(32)), String(many))


def test_counts_are_bounded() raises:
    var rules = String("[")
    for i in range(MAX_ENV_RULES + 1):
        if i > 0:
            rules += ","
        rules += rule_text("N" + String(i), "set", '["x"]')
    rules += "]"
    var env = invalid_text(replace_between(two_tree_text(), '"env":', ',"system_path"', rules))
    assert_true(env == ConfigError.invalid("env", Defect.too_many(64)), String(env))

    var members = String("")
    for i in range(65):
        if i > 0:
            members += ","
        members += '"e' + String(i) + '":{"path":"${tree:zig}/zig"}'
    var entries = invalid(ENTRYPOINT_MEMBERS, members)
    assert_true(entries == ConfigError.invalid("entrypoints", Defect.too_many(64)), String(entries))


def test_long_entrypoint_name_is_refused() raises:
    var name = rep("a", 65)
    var got = invalid(ENTRYPOINT_MEMBERS, '"' + name + '":{"path":"${tree:zig}/zig"}')
    assert_true(got == ConfigError.invalid("entrypoints." + name, Defect.too_long(64)), String(got))


def test_counts_at_the_limit_are_accepted() raises:
    var text = replace_between(two_tree_text(), '"layers":', ',"env"', layers_text(MAX_LAYERS))
    text = replace_between(text, '"env":', ',"system_path"', "[" + rule_text("P", "prepend", "[" + values_text(MAX_VALUES_PER_RULE) + "]") + "]")
    text = replace_first(text, ENTRYPOINT_MEMBERS, "")
    var config = parse_text(text)
    assert_equal(len(config.layers), MAX_LAYERS)
    assert_equal(len(config.env[0].values), MAX_VALUES_PER_RULE)
    assert_equal(len(config.entrypoints), 0)


def test_validate_checks_a_config_built_in_memory() raises:
    var config = golden()
    config.validate()
    config.os = "ios"
    var refused = False
    try:
        config.validate()
    except e:
        refused = e == ConfigError.invalid("os", Defect.unsupported("darwin"))
    assert_true(refused)
    minimal().validate()


def test_errors_name_the_field() raises:
    var got = invalid('"entries":412', '"entries":0')
    assert_equal(String(got), "layers[0].entries: must be at least 1")


def test_the_messages_of_the_defects() raises:
    assert_equal(String(Defect.empty()), "must not be empty")
    assert_equal(String(Defect.too_long(64)), "longer than 64")
    assert_equal(String(Defect.too_many(32)), "more than 32 entries")
    assert_equal(String(Defect.malformed("printable ASCII")), "must be printable ASCII")
    assert_equal(String(Defect.unsupported("darwin")), "must be darwin")
    assert_equal(String(Defect.duplicate()), "appears twice")
    assert_equal(String(Defect.over_limit(7)), "over the limit of 7")
    assert_equal(String(Defect.zero()), "must be at least 1")
    assert_equal(String(Defect.undeclared("nope")), "names the undeclared tree nope")
    assert_equal(String(Defect.arity()), "wrong number of values for the operation")
    assert_equal(String(Defect.env_name(EnvNameError.forbidden())), "the name is reserved")
    assert_equal(String(ConfigError.too_large(5, 4)), "config is 5 bytes, over the limit of 4")
    assert_equal(String(ConfigError.json("bad")), "config does not parse: bad")
    assert_equal(String(ConfigError.invalid("a.b", Defect.empty())), "a.b: must not be empty")
    assert_true(Defect.too_long(1) != Defect.too_many(1))
    assert_true(Defect.malformed("a") != Defect.unsupported("a"))
    assert_true(ConfigError.too_large(1, 2) != ConfigError.json("x"))


def _layer_refusal(field: String, value: String) raises -> ConfigError:
    return invalid('"' + field + '":' + (String("88214331") if field == "uncompressed_bytes" else String("412")), '"' + field + '":' + value)


def test_layer_sizes_and_entry_counts_are_capped() raises:
    var over_bytes = _layer_refusal("uncompressed_bytes", String(MAX_TOTAL_BYTES + 1))
    assert_true(over_bytes == ConfigError.invalid("layers[0].uncompressed_bytes", Defect.over_limit(MAX_TOTAL_BYTES)), String(over_bytes))
    var max_u64 = _layer_refusal("uncompressed_bytes", "18446744073709551615")
    assert_true(max_u64 == ConfigError.invalid("layers[0].uncompressed_bytes", Defect.over_limit(MAX_TOTAL_BYTES)), String(max_u64))
    var over_entries = _layer_refusal("entries", String(MAX_ENTRIES + 1))
    assert_true(over_entries == ConfigError.invalid("layers[0].entries", Defect.over_limit(MAX_ENTRIES)), String(over_entries))

    var total = ConfigError.invalid("layers", Defect.over_limit(MAX_TOTAL_BYTES))
    # sized(first, second, entries): the first layer's bytes and entries and the second layer's bytes
    _ = parse_text(_sized(MAX_TOTAL_BYTES - 1, 1, MAX_ENTRIES))
    var at_total = False
    try:
        _ = parse_text(_sized(MAX_TOTAL_BYTES, 0, 1))
    except:
        at_total = True
    assert_true(at_total, "a layer of zero bytes is refused")
    var two = invalid_text(_sized(MAX_TOTAL_BYTES - 1, 2, 1))
    assert_true(two == total, String(two))
    var both = invalid_text(_sized(MAX_TOTAL_BYTES, MAX_TOTAL_BYTES, 1))
    assert_true(both == total, String(both))


def _sized(first: UInt64, second: UInt64, entries: UInt64) raises -> String:
    var text = replace_first(two_tree_text(), '"uncompressed_bytes":88214331', '"uncompressed_bytes":' + String(first))
    text = replace_first(text, '"uncompressed_bytes":701234999', '"uncompressed_bytes":' + String(second))
    return replace_first(text, '"entries":412', '"entries":' + String(entries))


def main() raises:
    test_hostile_table_is_refused_with_field_and_defect()
    test_an_empty_or_a_too_long_layer_list_is_refused()
    test_counts_are_bounded()
    test_long_entrypoint_name_is_refused()
    test_counts_at_the_limit_are_accepted()
    test_validate_checks_a_config_built_in_memory()
    test_errors_name_the_field()
    test_the_messages_of_the_defects()
    test_layer_sizes_and_entry_counts_are_capped()
    print("test_validate: PASS")
