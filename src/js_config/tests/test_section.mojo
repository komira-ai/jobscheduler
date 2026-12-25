# =============================================================================
# test_section.mojo: `Section`, the reader of one table of the configuration
# file, and each refusal of each of its readers.
#
# The Rust code is crates/js-lease-server/src/file/section.rs. Its cases are
# pinned by the tests of the files that use it (the joined pool's
# `a_mixed_class_is_refused_by_name` and the `names` and spend refusals of
# file.rs and budget.rs); they are ported here with the same inputs and the
# same messages, and every reader gets the boundary of each of its ranges, one
# past each end, and each of its type refusals.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from toml import TomlKind, parse_toml
from toml import TomlValue

from js_types import (
    Admission,
    ClassId,
    Dims,
    MEMORY_PERCENT_KEY,
    ResourceClass,
)

from js_config.section import Section

comptime HEAD = 'pool "x": '
comptime ACCEPTED = "accepted"


def _section(text: String) raises -> Section:
    return Section(parse_toml(text.as_bytes()), String(HEAD))


def _words(*items: String) -> List[String]:
    var out = List[String]()
    for item in items:
        out.append(item.copy())
    return out^


def _refusal(text: String, reader: String, key: String) raises -> String:
    """The message of the refusal the reader `reader` gives for `key` of the
    table `text`; `accepted` when it takes the value."""
    var s = _section(text)
    try:
        if reader == "string":
            _ = s.string(key)
        elif reader == "required_string":
            _ = s.required_string(key)
        elif reader == "path":
            _ = s.path(key)
        elif reader == "required_path":
            _ = s.required_path(key)
        elif reader == "integer":
            _ = s.integer(key)
        elif reader == "boolean":
            _ = s.boolean(key)
        elif reader == "duration":
            _ = s.duration(key)
        elif reader == "address":
            _ = s.address(key)
        elif reader == "table":
            _ = s.table(key)
        elif reader == "tables":
            _ = s.tables(key)
        elif reader == "names":
            _ = s.names(key)
        elif reader == "memory_percent":
            _ = s.memory_percent()
        elif reader == "spend":
            _ = s.spend(key)
        elif reader == "bounded_or":
            _ = s.bounded(key, 3, 9, 50)
        elif reader == "duration_or":
            _ = s.duration_or(key, 7)
        else:
            return String("no such reader: ", reader)
    except e:
        return String(e)
    return String(ACCEPTED)


def _bounded_refusal(text: String, low: UInt64, high: UInt64) raises -> String:
    var s = _section(text)
    try:
        _ = s.bounded_given("n", low, high)
    except e:
        return String(e)
    return String(ACCEPTED)


def _only_refusal(text: String, known: List[String]) raises -> String:
    var s = _section(text)
    try:
        s.only(known)
    except e:
        return String(e)
    return String(ACCEPTED)


def _class_refusal(class_: ResourceClass) raises -> String:
    var s = _section("")
    try:
        s.class_served(class_)
    except e:
        return String(e)
    return String(ACCEPTED)


def _section_refusal(mut s: Section, key: String) -> String:
    try:
        _ = s.string(key)
    except e:
        return String(e)
    return String(ACCEPTED)


def test_a_failure_names_the_head_and_the_key() raises:
    var s = _section("")
    assert_equal(
        String(s.fail("max_machines", "must be an integer")),
        'pool "x": max_machines: must be an integer',
    )
    assert_equal(s.fail("k", "r").flag, "--config")
    var server = Section(TomlValue(TomlKind.TABLE), String("server."))
    assert_equal(String(server.fail("listen", "bad")), "server.listen: bad")


def test_a_string_is_read_and_a_missing_key_is_none() raises:
    var s = _section('a = "text"\n')
    assert_true(s.string("missing") is None)
    assert_equal(s.string("a").value(), "text")


def test_a_value_that_is_not_a_string_is_refused() raises:
    var cases = ["a = 5\n", "a = true\n", "a = 1.5\n", "a = [\"x\"]\n", "[a]\nb = 1\n"]
    for text in cases:
        assert_equal(
            _refusal(text, "string", "a"), 'pool "x": a: must be a string'
        )
    assert_equal(_refusal('a = ""\n', "string", "a"), ACCEPTED)


def test_a_required_string_that_is_missing_is_refused() raises:
    assert_equal(
        _refusal("", "required_string", "provider"),
        'pool "x": provider: required',
    )
    assert_equal(
        _refusal("provider = 3\n", "required_string", "provider"),
        'pool "x": provider: must be a string',
    )
    var s = _section('provider = "lambda"\n')
    assert_equal(s.required_string("provider"), "lambda")


def test_a_path_is_taken_as_written_and_a_required_one_must_be_given() raises:
    var s = _section('f = "relative/../x"\n')
    assert_true(s.path("none") is None)
    assert_equal(s.path("f").value(), "relative/../x")
    assert_equal(
        _refusal("", "required_path", "key_file"),
        'pool "x": key_file: required',
    )
    assert_equal(
        _refusal("key_file = 1\n", "path", "key_file"),
        'pool "x": key_file: must be a string',
    )
    assert_equal(
        _refusal("key_file = 1\n", "required_path", "key_file"),
        'pool "x": key_file: must be a string',
    )
    var t = _section('key_file = "/run/key"\n')
    assert_equal(t.required_path("key_file"), "/run/key")


def test_an_integer_is_read_and_zero_is_one() raises:
    var s = _section("a = 0\nb = 7\nc = 9223372036854775807\n")
    assert_equal(s.integer("a").value(), UInt64(0))
    assert_equal(s.integer("b").value(), UInt64(7))
    assert_equal(s.integer("c").value(), UInt64(9223372036854775807))
    assert_true(s.integer("d") is None)


def test_a_negative_integer_is_refused_as_negative() raises:
    assert_equal(
        _refusal("a = -1\n", "integer", "a"),
        'pool "x": a: must not be negative',
    )
    assert_equal(
        _refusal("a = -9223372036854775808\n", "integer", "a"),
        'pool "x": a: must not be negative',
    )


def test_a_value_that_is_not_an_integer_is_refused() raises:
    var cases = ['a = "5"\n', "a = 1.5\n", "a = true\n", "a = [1]\n"]
    for text in cases:
        assert_equal(
            _refusal(text, "integer", "a"), 'pool "x": a: must be an integer'
        )


def test_a_bounded_integer_accepts_both_ends() raises:
    var s = _section("n = 3\n")
    assert_equal(s.bounded_given("n", 3, 9).value(), UInt64(3))
    var t = _section("n = 9\n")
    assert_equal(t.bounded_given("n", 3, 9).value(), UInt64(9))


def test_a_bounded_integer_one_past_either_end_is_refused() raises:
    assert_equal(
        _bounded_refusal("n = 2\n", 3, 9),
        'pool "x": n: must be from 3 to 9',
    )
    assert_equal(
        _bounded_refusal("n = 10\n", 3, 9),
        'pool "x": n: must be from 3 to 9',
    )
    assert_equal(
        _bounded_refusal("n = 0\n", 1, 4), 'pool "x": n: must be from 1 to 4'
    )


def test_a_bounded_integer_keeps_the_integer_refusals() raises:
    assert_equal(
        _bounded_refusal("n = -1\n", 0, 9), 'pool "x": n: must not be negative'
    )
    assert_equal(
        _bounded_refusal('n = "4"\n', 0, 9), 'pool "x": n: must be an integer'
    )
    var s = _section("")
    assert_true(s.bounded_given("n", 3, 9) is None)


def test_a_bounded_integer_falls_back_to_a_default_that_is_not_checked() raises:
    var s = _section("")
    assert_equal(s.bounded("n", 3, 9, 50), UInt64(50))
    var t = _section("n = 4\n")
    assert_equal(t.bounded("n", 3, 9, 50), UInt64(4))
    assert_equal(
        _refusal("n = 10\n", "bounded_or", "n"),
        'pool "x": n: must be from 3 to 9',
    )


def test_a_boolean_is_read_and_anything_else_is_refused() raises:
    var s = _section("a = true\nb = false\n")
    assert_true(s.boolean("a").value())
    assert_false(s.boolean("b").value())
    assert_true(s.boolean("c") is None)
    var cases = ['a = "true"\n', "a = 1\n", "a = 0\n"]
    for text in cases:
        assert_equal(
            _refusal(text, "boolean", "a"),
            'pool "x": a: must be true or false',
        )


def test_a_duration_is_read_in_milliseconds() raises:
    var s = _section('a = "600s"\nb = "250ms"\nc = "10m"\nd = "1h"\ne = "600"\n')
    assert_equal(s.duration("a").value(), UInt64(600000))
    assert_equal(s.duration("b").value(), UInt64(250))
    assert_equal(s.duration("c").value(), UInt64(600000))
    assert_equal(s.duration("d").value(), UInt64(3600000))
    assert_equal(s.duration("e").value(), UInt64(600000))
    assert_true(s.duration("f") is None)


def test_a_duration_that_is_not_positive_or_not_a_duration_is_refused() raises:
    var cases = ['a = "0"\n', 'a = "0s"\n', 'a = "soon"\n', 'a = ""\n', 'a = "10x"\n', 'a = "-5s"\n', 'a = " 5s"\n']
    for text in cases:
        assert_equal(
            _refusal(text, "duration", "a"),
            'pool "x": a: must be a positive duration such as 600s, 10m or 1h',
        )


def test_a_duration_that_is_not_a_string_is_refused_as_a_type() raises:
    assert_equal(
        _refusal("a = 600\n", "duration", "a"),
        'pool "x": a: must be a string',
    )


def test_a_duration_falls_back_to_its_default() raises:
    var s = _section('a = "2s"\n')
    assert_equal(s.duration_or("a", 7), UInt64(2000))
    assert_equal(s.duration_or("b", 7), UInt64(7))
    assert_equal(
        _refusal('a = "0s"\n', "duration_or", "a"),
        'pool "x": a: must be a positive duration such as 600s, 10m or 1h',
    )


def test_an_address_is_read_and_a_bad_one_is_refused() raises:
    var s = _section('a = "127.0.0.1:7300"\nb = "[::1]:80"\n')
    assert_equal(s.address("a").value().port(), UInt16(7300))
    assert_equal(String(s.address("b").value()), "[::1]:80")
    assert_true(s.address("c") is None)
    var cases = ['a = "127.0.0.1"\n', 'a = "localhost:7300"\n', 'a = ""\n', 'a = "1.2.3.4:65536"\n']
    for text in cases:
        assert_equal(
            _refusal(text, "address", "a"),
            'pool "x": a: must be an address such as 127.0.0.1:7300',
        )
    assert_equal(
        _refusal("a = 7300\n", "address", "a"), 'pool "x": a: must be a string'
    )


def test_a_table_is_read_and_a_value_of_another_kind_is_refused() raises:
    var s = _section("[a]\nb = 1\n")
    var t = s.table("a").value().copy()
    assert_true(t.has("b"))
    assert_true(s.table("c") is None)
    assert_equal(
        _refusal("a = 1\n", "table", "a"), 'pool "x": a: must be a table'
    )
    assert_equal(
        _refusal("[[a]]\nb = 1\n", "table", "a"), 'pool "x": a: must be a table'
    )


def test_an_array_of_tables_is_read_in_the_files_order() raises:
    var s = _section('[[pool]]\nn = "first"\n[[pool]]\nn = "second"\n')
    var tables = s.tables("pool")
    assert_equal(len(tables), 2)
    assert_equal(tables[0].get("n").as_string(), "first")
    assert_equal(tables[1].get("n").as_string(), "second")
    var u = _section("")
    assert_equal(len(u.tables("pool")), 0)
    var e = _section("pool = []\n")
    assert_equal(len(e.tables("pool")), 0)


def test_an_array_of_tables_that_holds_another_kind_is_refused() raises:
    var must = 'pool "x": pool: must be an array of tables, written [[pool]]'
    assert_equal(_refusal("pool = 1\n", "tables", "pool"), must)
    assert_equal(_refusal("[pool]\na = 1\n", "tables", "pool"), must)
    assert_equal(_refusal("pool = [1]\n", "tables", "pool"), must)
    assert_equal(_refusal("pool = [{a = 1}, 2]\n", "tables", "pool"), must)
    assert_equal(
        _refusal("agent = [\"x\"]\n", "tables", "agent"),
        'pool "x": agent: must be an array of tables, written [[agent]]',
    )


def test_names_are_read_in_the_files_order() raises:
    var s = _section('n = ["b", "a", "c"]\n')
    var names = s.names("n").value().copy()
    assert_equal(len(names), 3)
    assert_equal(names[0], "b")
    assert_equal(names[1], "a")
    assert_equal(names[2], "c")
    assert_true(s.names("m") is None)


def test_names_that_are_not_an_array_of_strings_are_refused() raises:
    var must = 'pool "x": n: must be an array of strings'
    assert_equal(_refusal('n = "a"\n', "names", "n"), must)
    assert_equal(_refusal("n = 3\n", "names", "n"), must)
    assert_equal(_refusal('n = ["a", 3]\n', "names", "n"), must)
    assert_equal(_refusal("[n]\na = 1\n", "names", "n"), must)


def test_an_empty_name_is_refused() raises:
    assert_equal(
        _refusal('n = ["a", ""]\n', "names", "n"),
        'pool "x": n: holds an empty name',
    )


def test_a_name_given_twice_is_refused_and_named() raises:
    assert_equal(
        _refusal('n = ["a", "b", "a"]\n', "names", "n"),
        'pool "x": n: names "a" twice',
    )
    assert_equal(
        _refusal('n = ["a\\"b", "a\\"b"]\n', "names", "n"),
        'pool "x": n: names "a\\"b" twice',
    )


def test_a_list_of_no_names_is_refused() raises:
    assert_equal(
        _refusal("n = []\n", "names", "n"),
        'pool "x": n: must name at least one',
    )


def test_names_are_checked_in_order_so_an_empty_name_beats_a_repeat() raises:
    assert_equal(
        _refusal('n = ["a", "a", ""]\n', "names", "n"),
        'pool "x": n: names "a" twice',
    )
    assert_equal(
        _refusal('n = ["", "", 3]\n', "names", "n"),
        'pool "x": n: holds an empty name',
    )


def test_the_memory_percent_takes_one_to_a_hundred() raises:
    var s = _section("memory_schedulable_percent = 1\n")
    assert_equal(s.memory_percent().value().get(), UInt8(1))
    var t = _section("memory_schedulable_percent = 100\n")
    assert_equal(t.memory_percent().value().get(), UInt8(100))
    var u = _section("")
    assert_true(u.memory_percent() is None)
    assert_equal(String(MEMORY_PERCENT_KEY), "memory_schedulable_percent")


def test_a_memory_percent_outside_one_to_a_hundred_is_refused() raises:
    for text in ["0", "101", "256", "9223372036854775807"]:
        assert_equal(
            _refusal(
                "memory_schedulable_percent = " + text + "\n",
                "memory_percent",
                "",
            ),
            'pool "x": memory_schedulable_percent: must be from 1 to 100',
        )


def test_a_memory_percent_keeps_the_integer_refusals() raises:
    assert_equal(
        _refusal("memory_schedulable_percent = -5\n", "memory_percent", ""),
        'pool "x": memory_schedulable_percent: must not be negative',
    )
    assert_equal(
        _refusal('memory_schedulable_percent = "50"\n', "memory_percent", ""),
        'pool "x": memory_schedulable_percent: must be an integer',
    )


def test_a_spend_is_read_in_cents() raises:
    var s = _section(
        'a = "12.00"\nb = "5"\nc = "12.5"\nd = "0.01"\ne = "007.10"\nf = "5.05"\n'
    )
    assert_equal(s.spend("a").value(), UInt64(1200))
    assert_equal(s.spend("b").value(), UInt64(500))
    assert_equal(s.spend("c").value(), UInt64(1250))
    assert_equal(s.spend("d").value(), UInt64(1))
    assert_equal(s.spend("e").value(), UInt64(710))
    assert_equal(s.spend("f").value(), UInt64(505))
    assert_true(s.spend("g") is None)


def test_a_spend_that_is_not_a_decimal_of_two_places_is_refused() raises:
    var must = 'pool "x": a: must be a decimal with at most two places, such as "12.00"'
    var cases = [
        'a = ""\n',
        'a = "."\n',
        'a = ".5"\n',
        'a = "5."\n',
        'a = "+5"\n',
        'a = "-5"\n',
        'a = "1e3"\n',
        'a = "1.234"\n',
        'a = "1.2.3"\n',
        'a = " 5"\n',
        'a = "5 "\n',
        'a = "twelve"\n',
        'a = "1,5"\n',
    ]
    for text in cases:
        assert_equal(_refusal(text, "spend", "a"), must)


def test_a_spend_of_zero_is_refused_as_not_above_zero() raises:
    for text in ["0", "0.0", "0.00", "000"]:
        assert_equal(
            _refusal('a = "' + text + '"\n', "spend", "a"),
            'pool "x": a: must be above zero',
        )


def test_a_spend_at_the_edge_of_a_u64_of_cents() raises:
    var s = _section('a = "184467440737095516.15"\n')
    assert_equal(s.spend("a").value(), UInt64(18446744073709551615))
    assert_equal(
        _refusal('a = "184467440737095516.16"\n', "spend", "a"),
        'pool "x": a: must be a decimal with at most two places, such as "12.00"',
    )


def test_a_spend_that_is_not_a_string_is_refused_as_a_type() raises:
    assert_equal(
        _refusal("a = 12\n", "spend", "a"), 'pool "x": a: must be a string'
    )


def test_a_class_that_books_part_of_a_host_is_refused_by_name() raises:
    var mixed = ResourceClass.new(
        ClassId.from_trusted("small"), Admission.Book(Dims()), 0
    )
    assert_equal(
        _class_refusal(mixed),
        'pool "x": class: a mixed pool (a class that books part of a host) is not served by this server yet',
    )


def test_a_class_that_holds_a_whole_host_is_served() raises:
    assert_equal(_class_refusal(ResourceClass.whole_node()), ACCEPTED)
    assert_equal(_class_refusal(ResourceClass.gpu_host()), ACCEPTED)
    var all = ResourceClass.new(
        ClassId.from_trusted("all"), Admission.BookAll(), 0
    )
    assert_equal(_class_refusal(all), ACCEPTED)


def test_the_first_unknown_field_in_sorted_order_is_refused() raises:
    assert_equal(
        _only_refusal(
            "zeta = 1\nalpha = 2\nname = 3\nbeta = 4\n",
            _words("name", "size"),
        ),
        'pool "x": alpha: unknown field; known: name, size',
    )


def test_a_table_of_known_fields_only_is_accepted() raises:
    assert_equal(
        _only_refusal("name = 1\nsize = 2\n", _words("size", "name", "other")),
        ACCEPTED,
    )
    assert_equal(_only_refusal("", _words("name")), ACCEPTED)
    assert_equal(_only_refusal("", List[String]()), ACCEPTED)


def test_an_unknown_field_is_refused_with_an_empty_known_list() raises:
    assert_equal(
        _only_refusal("a = 1\n", List[String]()),
        'pool "x": a: unknown field; known: ',
    )


def test_a_known_field_that_was_taken_is_not_checked_again() raises:
    var s = _section("name = 1\nextra = 2\n")
    _ = s.integer("extra")
    s.only(_words("name"))


def test_a_key_that_was_read_reads_as_absent_afterwards() raises:
    var s = _section('a = "x"\nb = 1\n')
    assert_true(s.has("a"))
    assert_equal(s.string("a").value(), "x")
    assert_false(s.has("a"))
    assert_true(s.string("a") is None)
    assert_true(s.integer("a") is None)
    assert_true(s.has("b"))
    assert_equal(s.integer("b").value(), UInt64(1))
    assert_false(s.has("b"))


def test_a_key_that_was_refused_is_taken_too() raises:
    var s = _section("a = 1\n")
    assert_equal(_section_refusal(s, "a"), 'pool "x": a: must be a string')
    assert_false(s.has("a"))
    assert_true(s.string("a") is None)


def test_the_keys_are_sorted_in_byte_order_and_leave_as_they_are_taken() raises:
    var s = _section("b = 1\nB = 2\na = 3\n_c = 4\n[z]\nk = 1\n")
    var keys = s.keys()
    assert_equal(len(keys), 5)
    assert_equal(keys[0], "B")
    assert_equal(keys[1], "_c")
    assert_equal(keys[2], "a")
    assert_equal(keys[3], "b")
    assert_equal(keys[4], "z")
    _ = s.integer("a")
    _ = s.table("z")
    var left = s.keys()
    assert_equal(len(left), 3)
    assert_equal(left[0], "B")
    assert_equal(left[1], "_c")
    assert_equal(left[2], "b")


def test_a_raw_value_is_taken_as_it_is() raises:
    var s = _section('a = [1, "x"]\nb = 2.5\n')
    var a = s.raw("a").value().copy()
    assert_true(a.kind() == TomlKind.ARRAY)
    assert_equal(len(a), 2)
    assert_true(s.raw("a") is None)
    var b = s.raw("b").value().copy()
    assert_true(b.kind() == TomlKind.FLOAT)
    assert_true(s.raw("zzz") is None)


def test_a_section_of_a_value_that_is_not_a_table_holds_no_keys() raises:
    var s = Section(TomlValue(integer=3), String("x."))
    assert_equal(len(s.keys()), 0)
    assert_false(s.has("a"))
    assert_true(s.string("a") is None)


def test_a_copy_of_a_section_keeps_what_was_taken() raises:
    var s = _section("a = 1\nb = 2\n")
    _ = s.integer("a")
    var t = s.copy()
    assert_false(t.has("a"))
    assert_true(t.has("b"))
    assert_equal(t.head, 'pool "x": ')


def main() raises:
    test_a_failure_names_the_head_and_the_key()
    test_a_string_is_read_and_a_missing_key_is_none()
    test_a_value_that_is_not_a_string_is_refused()
    test_a_required_string_that_is_missing_is_refused()
    test_a_path_is_taken_as_written_and_a_required_one_must_be_given()
    test_an_integer_is_read_and_zero_is_one()
    test_a_negative_integer_is_refused_as_negative()
    test_a_value_that_is_not_an_integer_is_refused()
    test_a_bounded_integer_accepts_both_ends()
    test_a_bounded_integer_one_past_either_end_is_refused()
    test_a_bounded_integer_keeps_the_integer_refusals()
    test_a_bounded_integer_falls_back_to_a_default_that_is_not_checked()
    test_a_boolean_is_read_and_anything_else_is_refused()
    test_a_duration_is_read_in_milliseconds()
    test_a_duration_that_is_not_positive_or_not_a_duration_is_refused()
    test_a_duration_that_is_not_a_string_is_refused_as_a_type()
    test_a_duration_falls_back_to_its_default()
    test_an_address_is_read_and_a_bad_one_is_refused()
    test_a_table_is_read_and_a_value_of_another_kind_is_refused()
    test_an_array_of_tables_is_read_in_the_files_order()
    test_an_array_of_tables_that_holds_another_kind_is_refused()
    test_names_are_read_in_the_files_order()
    test_names_that_are_not_an_array_of_strings_are_refused()
    test_an_empty_name_is_refused()
    test_a_name_given_twice_is_refused_and_named()
    test_a_list_of_no_names_is_refused()
    test_names_are_checked_in_order_so_an_empty_name_beats_a_repeat()
    test_the_memory_percent_takes_one_to_a_hundred()
    test_a_memory_percent_outside_one_to_a_hundred_is_refused()
    test_a_memory_percent_keeps_the_integer_refusals()
    test_a_spend_is_read_in_cents()
    test_a_spend_that_is_not_a_decimal_of_two_places_is_refused()
    test_a_spend_of_zero_is_refused_as_not_above_zero()
    test_a_spend_at_the_edge_of_a_u64_of_cents()
    test_a_spend_that_is_not_a_string_is_refused_as_a_type()
    test_a_class_that_books_part_of_a_host_is_refused_by_name()
    test_a_class_that_holds_a_whole_host_is_served()
    test_the_first_unknown_field_in_sorted_order_is_refused()
    test_a_table_of_known_fields_only_is_accepted()
    test_an_unknown_field_is_refused_with_an_empty_known_list()
    test_a_known_field_that_was_taken_is_not_checked_again()
    test_a_key_that_was_read_reads_as_absent_afterwards()
    test_a_key_that_was_refused_is_taken_too()
    test_the_keys_are_sorted_in_byte_order_and_leave_as_they_are_taken()
    test_a_raw_value_is_taken_as_it_is()
    test_a_section_of_a_value_that_is_not_a_table_holds_no_keys()
    test_a_copy_of_a_section_keeps_what_was_taken()
    print("test_section: PASS")
