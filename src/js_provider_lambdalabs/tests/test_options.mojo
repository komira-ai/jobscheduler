# =============================================================================
# test_options.mojo: the `[[option]]` table: the allow list of instance types.
#
# The port of crates/js-provider-lambdalabs/tests/offline/options.rs (the nine
# tests). The Rust tests read the warning of an old-shape row from a captured
# `tracing` sink; here `OptionTable.parse_with_warnings` returns the warnings
# as data (`Parsed.warnings`, one text per old-shape row, the words of the
# Rust warning), and `OptionTable.parse` is the same table with each warning
# logged, so that its table is compared with the other's. The words of a TOML
# syntax error differ from the Rust `toml` crate's: the tests assert the kind
# and the bound on its length, never the words.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from js_provider_lambdalabs.options import (
    OptionRow,
    OptionTable,
    OptionsError,
    Parsed,
    instance_type_name,
)

comptime _GOOD = (
    'unrelated = "left to another reader"\n'
    "\n"
    "[provider]\n"
    "anything = 1\n"
    "\n"
    "[[option]]\n"
    'instance_type = "gpu_1x_h100_sxm5"\n'
    "\n"
    "[[option]]\n"
    'instance_type = "gpu_8x_h100_sxm5"\n'
)

comptime _WARNING = (
    "option row gpu_1x_a10: gpu_class and gpus are ignored; the GPU facts of an "
    "instance type come from js-provider-lambdalabs, so remove them from the row"
)


def _row(extra: String) -> String:
    return "[[option]]\n" + extra + "\n"


def _refused(text: String) raises -> OptionsError:
    """The error `OptionTable.parse` raises for `text`; fails when it parses."""
    try:
        _ = OptionTable.parse(text)
    except e:
        return e^
    raise Error("the table was accepted: " + text)


def _refused_with_warnings(text: String) raises -> OptionsError:
    """The error `parse_with_warnings` raises for `text`."""
    try:
        _ = OptionTable.parse_with_warnings(text)
    except e:
        return e^
    raise Error("the table was accepted: " + text)


def _names(table: OptionTable) -> List[String]:
    var out = List[String]()
    for row in table.rows():
        out.append(row.instance_type)
    return out^


def _repeat(text: String, n: Int) -> String:
    var out = String("")
    for _ in range(n):
        out += text
    return out^


def test_rows_are_read_in_file_order_and_other_keys_are_left_alone() raises:
    """The two rows of a file with other keys come back in file order, each
    the instance type alone; a type is found by name and another is not; a
    row with no gpu field warns of nothing."""
    var parsed = OptionTable.parse_with_warnings(_GOOD)
    var names = _names(parsed.table)
    assert_equal(len(names), 2)
    assert_equal(names[0], "gpu_1x_h100_sxm5")
    assert_equal(names[1], "gpu_8x_h100_sxm5")
    var found = parsed.table.get("gpu_8x_h100_sxm5")
    assert_true(Bool(found))
    assert_true(found.value() == OptionRow("gpu_8x_h100_sxm5"))
    assert_false(Bool(parsed.table.get("gpu_2x_other")))
    assert_equal(len(parsed.warnings), 0)


def test_an_old_row_parses_whatever_its_gpu_fields_hold_and_warns_once() raises:
    """A row written for an earlier release, with `gpu_class` and `gpus` (one
    or both, of any value), parses as the row without them, and each such row
    gives one warning naming its instance type while the row beside it, which
    has none, gives no warning."""
    var extras: List[String] = [
        'gpu_class = "nvidia-a10"\ngpus = 1',
        'gpu_class = "NVIDIA A10"',
        'gpu_class = ""\ngpus = 0',
        "gpus = -1",
        'gpus = "1"',
        "gpu_class = 3\ngpus = [1]",
    ]
    for extra in extras:
        var text = _row('instance_type = "gpu_1x_a10"\n' + extra) + _row('instance_type = "gpu_1x_a100"')
        var parsed = OptionTable.parse_with_warnings(text)
        var names = _names(parsed.table)
        assert_equal(len(names), 2, extra)
        assert_equal(names[0], "gpu_1x_a10", extra)
        assert_equal(names[1], "gpu_1x_a100", extra)
        assert_equal(len(parsed.warnings), 1, extra)
        assert_equal(parsed.warnings[0], String(_WARNING), extra)


def test_a_refused_table_warns_of_nothing() raises:
    """A bad second row after an old-shape first row refuses the table as
    `Row` 2, and no warning comes of it: the warnings are of a table that is
    used."""
    var text = _row('instance_type = "gpu_1x_a10"\ngpus = 1') + _row('instance_type = "Bad"')
    var err = _refused_with_warnings(text)
    assert_equal(err.kind, OptionsError.ROW)
    assert_equal(err.row, 2)


def test_a_document_with_no_row_is_refused() raises:
    """An empty document, and one with keys but no `[[option]]`, are `NoRows`."""
    assert_true(_refused("") == OptionsError.NoRows())
    assert_true(_refused("[provider]\nx = 1\n") == OptionsError.NoRows())


def test_text_that_is_not_the_shape_is_a_syntax_error() raises:
    """Broken TOML, a misspelt `gpu_class`, another key no row has, a row with
    no `instance_type`, an instance type that is not a string and `option`
    that is not an array of tables are each `Syntax`."""
    var texts: List[String] = [
        "[[option",
        _row('instance_type = "gpu_1x_a"\ngpu_clas = "x"\ngpus = 1'),
        _row('instance_type = "gpu_1x_a"\ncolour = "red"'),
        _row('gpu_class = "x"\ngpus = 1'),
        _row("instance_type = 5"),
        "option = 3",
    ]
    for text in texts:
        assert_equal(_refused(text).kind, OptionsError.SYNTAX, text)


def test_a_syntax_error_quotes_a_bounded_amount_of_the_text() raises:
    """The text a syntax error carries is at most 400 bytes, whatever the
    length of the input."""
    var long = _repeat(" ", 2000) + "[[option"
    var err = _refused(long)
    assert_equal(err.kind, OptionsError.SYNTAX)
    assert_true(err.text.byte_length() <= 400, String(err.text.byte_length()))


def test_an_instance_type_is_lower_case_letters_digits_and_underscores() raises:
    """An empty name, upper case, a dash, a space, a dot, a non-ASCII letter
    and a name of 65 bytes are each `Row` 1; one of 64 bytes parses."""
    var bad: List[String] = ["", "GPU_1x", "gpu-1x", "gpu 1x", "gpu.1x", "gpu_1xé", _repeat("a", 65)]
    for name in bad:
        var err = _refused(_row('instance_type = "' + name + '"'))
        assert_equal(err.kind, OptionsError.ROW, name)
        assert_equal(err.row, 1, name)
    var edge = _repeat("a", 64)
    var table = OptionTable.parse(_row('instance_type = "' + edge + '"'))
    assert_equal(len(table.rows()), 1)
    assert_equal(table.rows()[0].instance_type, edge)


def test_instance_type_name_is_the_rule_the_rows_are_held_to() raises:
    """The rule on its own: letters, digits and underscores of one to 64
    bytes."""
    assert_true(instance_type_name("gpu_1x_a10"))
    assert_true(instance_type_name("a"))
    assert_true(instance_type_name(_repeat("a", 64)))
    assert_false(instance_type_name(""))
    assert_false(instance_type_name(_repeat("a", 65)))
    assert_false(instance_type_name("Gpu"))
    assert_false(instance_type_name("gpu-1x"))


def test_an_instance_type_listed_twice_is_refused() raises:
    """Two rows of one type are `Duplicate` of that type."""
    var one = 'instance_type = "gpu_1x_a"'
    var err = _refused(_row(one) + _row(one))
    assert_true(err == OptionsError.Duplicate("gpu_1x_a"))
    assert_equal(err.text, "gpu_1x_a")


def test_every_error_reads_as_a_sentence_that_names_the_table() raises:
    """Each of the four errors is written as a sentence that starts with
    `option table`, with the words of the Rust crate."""
    assert_equal(String(OptionsError.NoRows()), "option table: no [[option]] row")
    assert_equal(String(OptionsError.Syntax("x")), "option table: x")
    assert_equal(String(OptionsError.Row(2, "y")), "option table: row 2: y")
    assert_equal(String(OptionsError.Duplicate("z")), "option table: instance type z is listed twice")
    var all = List[OptionsError]()
    all.append(OptionsError.NoRows())
    all.append(OptionsError.Syntax("x"))
    all.append(OptionsError.Row(2, "y"))
    all.append(OptionsError.Duplicate("z"))
    for err in all:
        assert_true(String(err).startswith("option table"), String(err))


def test_a_row_that_is_not_the_instance_type_text_says_why() raises:
    """A bad name is refused with the rule in the words of the Rust crate."""
    var err = _refused(_row('instance_type = "Bad"'))
    assert_equal(err.why, "instance_type must be 1 to 64 lower case letters, digits or '_'")
    assert_equal(
        String(err),
        "option table: row 1: instance_type must be 1 to 64 lower case letters, digits or '_'",
    )


def test_parse_and_parse_with_warnings_give_the_same_table() raises:
    """The table `parse` returns (which logs the warnings) is the one
    `parse_with_warnings` returns, rows in file order; `empty` has no row and
    `from_rows` keeps what it is given."""
    var text = _row('instance_type = "gpu_1x_a10"\ngpus = 1') + _row('instance_type = "gpu_1x_a100"')
    var plain = OptionTable.parse(text)
    var checked = OptionTable.parse_with_warnings(text)
    assert_equal(len(plain.rows()), len(checked.table.rows()))
    for i in range(len(plain.rows())):
        assert_true(plain.rows()[i] == checked.table.rows()[i])
    assert_equal(len(OptionTable.empty().rows()), 0)
    var rows = List[OptionRow]()
    rows.append(OptionRow("gpu_1x_a10"))
    var made = OptionTable.from_rows(rows^)
    assert_true(Bool(made.get("gpu_1x_a10")))
    assert_false(Bool(made.get("gpu_1x_a100")))


def main() raises:
    test_rows_are_read_in_file_order_and_other_keys_are_left_alone()
    test_an_old_row_parses_whatever_its_gpu_fields_hold_and_warns_once()
    test_a_refused_table_warns_of_nothing()
    test_a_document_with_no_row_is_refused()
    test_text_that_is_not_the_shape_is_a_syntax_error()
    test_a_syntax_error_quotes_a_bounded_amount_of_the_text()
    test_an_instance_type_is_lower_case_letters_digits_and_underscores()
    test_instance_type_name_is_the_rule_the_rows_are_held_to()
    test_an_instance_type_listed_twice_is_refused()
    test_every_error_reads_as_a_sentence_that_names_the_table()
    test_a_row_that_is_not_the_instance_type_text_says_why()
    test_parse_and_parse_with_warnings_give_the_same_table()
    print("test_options: PASS")
